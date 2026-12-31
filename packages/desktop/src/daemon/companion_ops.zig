//! Companions R2 (contract "R2 daemon API"; the daily budget was removed in
//! R4): needs-you cards, the crew index, routine proposals, workspace-access
//! requests for scope `selected`, and `companion.ask` prompts. All state is
//! in `state.sqlite`; the caller holds the store mutex and publishes the
//! `companions` change topic after every mutation.

const std = @import("std");
const zqlite = @import("zqlite");
const companions = @import("companions.zig");
const caller_token = @import("caller_token.zig");
const access_level = @import("access_level.zig");
const companion_changes = @import("companion_changes.zig");
const companion_decisions = @import("companion_decisions.zig");
const chat_questions = @import("chat_questions.zig");
const companion_log = @import("companion_log.zig");
const companion_skills = @import("companion_skills.zig");
const schedules = @import("schedules.zig");
const push = @import("push.zig");
const remote_hosts_store = @import("remote_hosts_store.zig");

const log = std.log.scoped(.companion_ops);

const Companion = companions.Companion;
const HOME = companions.HOME_WORKSPACE_ID;

pub const METHOD_ACTIVITY_LIST = "companion.activity.list";
pub const METHOD_MEMORY_READ = "companion.memory.read";
pub const METHOD_MEMORY_WRITE = "companion.memory.write";
pub const METHOD_MEMORY_UNDO = "companion.memory.undo";
pub const METHOD_MEMORY_REMEMBER = "companion.memory.remember";
pub const METHOD_MEMORY_FORGET = "companion.memory.forget";
pub const METHOD_JOURNAL_APPEND = "companion.journal.append";
pub const METHOD_ROUTINE_PROPOSE = "companion.routine.propose";
pub const METHOD_ROUTINE_RESOLVE = "companion.routine.resolve";
pub const METHOD_ACCESS_REQUEST = "companion.access.request";
pub const METHOD_ACCESS_RESOLVE = "companion.access.resolve";
pub const METHOD_CREW_LIST = "companion.crew.list";
pub const METHOD_ASK = "companion.ask";
pub const METHOD_NEEDS_YOU_LIST = "companion.needs_you.list";

/// Read-only R2 methods (chat read scope); every other R2 method mutates.
pub const READ_METHODS = [_][]const u8{ METHOD_ACTIVITY_LIST, METHOD_MEMORY_READ, METHOD_CREW_LIST, METHOD_NEEDS_YOU_LIST };
pub const MUTATING_METHODS = [_][]const u8{
    METHOD_MEMORY_WRITE,        METHOD_MEMORY_UNDO,         METHOD_MEMORY_REMEMBER,
    METHOD_MEMORY_FORGET,       METHOD_JOURNAL_APPEND,      METHOD_ROUTINE_PROPOSE,
    METHOD_ROUTINE_RESOLVE,     METHOD_ACCESS_REQUEST,      METHOD_ACCESS_RESOLVE,
    METHOD_ASK,                 METHOD_SELF_UPDATE_SOUL,    METHOD_SELF_UPDATE_USER,
    METHOD_SELF_UPDATE_PROFILE, METHOD_SELF_SET_AUTONOMY,   METHOD_SELF_SET_SCOPE,
    METHOD_SELF_FINISH_SETUP,   METHOD_SELF_CHANGE_RESOLVE,
};

const MAX_REASON_BYTES: usize = 512;
const MAX_SUMMARY_BYTES: usize = 280;

// ---- local time -----------------------------------------------------------------

pub const Stamp = struct {
    day: [10]u8,
    time: [5]u8,
};

/// Host-local `YYYY-MM-DD` and `HH:MM` (tests pin a fixed zone).
pub fn localStamp(zone: schedules.Zone, now_ms: i64) Stamp {
    var out: Stamp = .{ .day = "1970-01-01".*, .time = "00:00".* };
    const local = schedules.toLocal(zone, @divFloor(now_ms, std.time.ms_per_s)) orelse return out;
    _ = std.fmt.bufPrint(&out.day, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(@max(0, local.year))), local.month, local.day }) catch {};
    _ = std.fmt.bufPrint(&out.time, "{d:0>2}:{d:0>2}", .{ local.hour, local.minute }) catch {};
    return out;
}

// ---- view -----------------------------------------------------------------------

/// A pending tool approval on some turn, gathered by the daemon from its
/// in-memory turns (approvals are not durable).
pub const PendingApproval = struct {
    workspace_id: []const u8,
    thread_id: []const u8,
    turn_id: []const u8,
    call_id: []const u8,
    title: []const u8,
    summary: []const u8,
    /// `ApprovalSummary.cut`.
    cut: ?bool = null,
    requested_at_ms: i64,
};

/// What decorating a Companion needs beyond the database.
pub const View = struct {
    day: []const u8,
    approvals: []const PendingApproval = &.{},
    now_ms: i64 = 0,
};

/// Fills `needs_you` and `questions_open` for one companion.
pub fn decorate(conn: zqlite.Conn, arena: std.mem.Allocator, companion: *Companion, view: View) !void {
    return decorateAll(conn, arena, companion[0..1], view);
}

pub fn decorateAll(conn: zqlite.Conn, arena: std.mem.Allocator, list: []Companion, view: View) !void {
    const forms = try chat_questions.list(conn, arena, null);
    for (list) |*companion| {
        companion.needs_you = @intCast((try needsYou(conn, arena, view, companion.id)).len);
        companion.questions_open = @intCast(formsOf(forms, companion.id));
    }
}

fn formsOf(forms: []const chat_questions.Card, companion_id: ?[]const u8) usize {
    const id = companion_id orelse return forms.len;
    var count: usize = 0;
    for (forms) |form| {
        if (std.mem.eql(u8, form.companion_id orelse continue, id)) count += 1;
    }
    return count;
}

/// What waits for the person, by how it is answered. `questions` are forms from
/// `chat.question.list`; the rest are `needsYou` cards.
pub const Counts = struct {
    approvals: usize = 0,
    requests: usize = 0,
    decisions: usize = 0,
    questions: usize = 0,
    total: usize = 0,
};

/// `cards` is what `needsYou` gave for the same companion.
pub fn countsFor(conn: zqlite.Conn, arena: std.mem.Allocator, cards: []const Card, companion_id: ?[]const u8) !Counts {
    var counts: Counts = .{ .questions = formsOf(try chat_questions.list(conn, arena, null), companion_id) };
    for (cards) |card| {
        if (std.mem.eql(u8, card.kind, "approval")) {
            counts.approvals += 1;
        } else if (std.mem.eql(u8, card.kind, "decision")) {
            counts.decisions += 1;
        } else counts.requests += 1;
    }
    counts.total = cards.len + counts.questions;
    return counts;
}

// ---- crew -----------------------------------------------------------------------

pub const CrewEntry = struct {
    companion_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    title: []const u8,
    provider: []const u8 = "",
    status: []const u8,
    attention: []const u8,
    created_at_ms: i64 = 0,
    updated_at_ms: i64,
    /// Present only for remote crew chats (absent for local rows).
    runtime_id: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    /// Remote approval fallback text; not on the wire.
    summary: []const u8 = "",
    /// Latest turn id / approval json for remote needs-you cards; not on the wire.
    turn_id: ?[]const u8 = null,
    approval_json: ?[]const u8 = null,

    pub fn jsonStringify(self: CrewEntry, s: anytype) !void {
        try s.beginObject();
        try s.objectField("companion_id");
        try s.write(self.companion_id);
        try s.objectField("workspace_id");
        try s.write(self.workspace_id);
        try s.objectField("thread_id");
        try s.write(self.thread_id);
        try s.objectField("title");
        try s.write(self.title);
        if (self.provider.len > 0) {
            try s.objectField("provider");
            try s.write(self.provider);
        }
        try s.objectField("status");
        try s.write(self.status);
        try s.objectField("attention");
        try s.write(self.attention);
        if (self.created_at_ms > 0) {
            try s.objectField("created_at_ms");
            try s.write(self.created_at_ms);
        }
        try s.objectField("updated_at_ms");
        try s.write(self.updated_at_ms);
        if (self.runtime_id) |rid| {
            try s.objectField("runtime_id");
            try s.write(rid);
        }
        if (self.host_label) |label| {
            try s.objectField("host_label");
            try s.write(label);
        }
        try s.endObject();
    }
};

fn attentionFor(status: []const u8) []const u8 {
    if (std.mem.eql(u8, status, "waiting_approval")) return "approval";
    if (std.mem.eql(u8, status, "blocked")) return "blocked";
    if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "unreachable") or std.mem.eql(u8, status, "access_revoked") or std.mem.eql(u8, status, "lost")) return "failed";
    if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "accepted") or std.mem.eql(u8, status, "sending")) return "running";
    if (std.mem.eql(u8, status, "completed")) return "done";
    return "idle";
}

fn hasRemoteTables(conn: zqlite.Conn) bool {
    var row = (conn.row("select 1 from sqlite_master where type='table' and name='remote_links'", .{}) catch return false) orelse return false;
    row.deinit();
    return true;
}

/// Visible crew chats under every companion's current thread, newest first.
pub fn crewList(conn: zqlite.Conn, arena: std.mem.Allocator, approvals: []const PendingApproval) ![]CrewEntry {
    const providers = [_][]const u8{ "opencode", "codex", "cursor", "claude", "pi", "fx", "grok", "muse", "custom_acp", "antigravity" };
    var out: std.ArrayList(CrewEntry) = .empty;
    var rows = try conn.rows(
        \\select c.id, l.workspace_id, l.local_thread_id, coalesce(t.title,''),
        \\ (select k.status from chat_tasks k where k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
        \\ (select k.updated_at_ms from chat_tasks k where k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
        \\ coalesce(
        \\  (select min(k.created_at_ms) from chat_tasks k where k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.created_at_ms>0),
        \\  (select min(coalesce(m.created_at_ms, m.updated_at_ms)) from messages m where m.thread_id=t.id and coalesce(m.created_at_ms, m.updated_at_ms)>0),
        \\  0),
        \\ coalesce(t.provider, -1)
        \\from chat_links l
        \\join companions c on c.thread_id=l.parent_thread_id and coalesce(l.parent_workspace_id,l.workspace_id)=?
        \\left join workspaces w on w.workspace_id=l.workspace_id
        \\left join threads t on t.workspace_id=w.id and t.local_thread_id=l.local_thread_id
        \\where l.hidden=0
    , .{HOME});
    defer rows.deinit();
    while (rows.next()) |row| {
        var status: []const u8 = if (row.nullableText(4)) |value| try arena.dupe(u8, value) else "idle";
        for (approvals) |approval| {
            if (std.mem.eql(u8, approval.workspace_id, row.text(1)) and std.mem.eql(u8, approval.thread_id, row.text(2))) status = "waiting_approval";
        }
        const provider_index = row.int(7);
        const provider: []const u8 = if (provider_index >= 0 and @as(usize, @intCast(provider_index)) < providers.len)
            providers[@intCast(provider_index)]
        else
            "";
        try out.append(arena, .{
            .companion_id = try arena.dupe(u8, row.text(0)),
            .workspace_id = try arena.dupe(u8, row.text(1)),
            .thread_id = try arena.dupe(u8, row.text(2)),
            .title = try arena.dupe(u8, row.text(3)),
            .provider = provider,
            .status = status,
            .attention = attentionFor(status),
            .created_at_ms = row.nullableInt(6) orelse 0,
            .updated_at_ms = row.nullableInt(5) orelse 0,
        });
    }
    if (rows.err) |err| return err;

    // Remote crew chats (section 3.6: additive runtime_id and host_label fields).
    if (hasRemoteTables(conn)) {
        var rrows = try conn.rows(
            \\select c.id, l.workspace_id, l.local_thread_id, l.title, l.runtime_id, l.host_label,
            \\ (select k.state from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
            \\ (select k.summary from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
            \\ (select k.updated_at_ms from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
            \\ (select k.turn_id from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
            \\ (select k.approval_json from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id order by k.created_at_ms desc, k.rowid desc limit 1),
            \\ l.updated_at_ms,
            \\ coalesce(
            \\  nullif(l.created_at_ms, 0),
            \\  (select min(k.created_at_ms) from remote_tasks k where k.runtime_id=l.runtime_id and k.workspace_id=l.workspace_id and k.local_thread_id=l.local_thread_id and k.parent_thread_id=l.parent_thread_id and k.created_at_ms>0),
            \\  0),
            \\ l.provider
            \\from remote_links l
            \\join companions c on c.thread_id=l.parent_thread_id and l.parent_workspace_id=?
            \\where l.hidden=0
        , .{HOME});
        defer rrows.deinit();
        while (rrows.next()) |row| {
            const status: []const u8 = if (row.nullableText(6)) |value| try arena.dupe(u8, value) else "idle";
            try out.append(arena, .{
                .companion_id = try arena.dupe(u8, row.text(0)),
                .workspace_id = try arena.dupe(u8, row.text(1)),
                .thread_id = try arena.dupe(u8, row.text(2)),
                .title = try arena.dupe(u8, row.text(3)),
                .provider = try arena.dupe(u8, row.text(13)),
                .status = status,
                .attention = attentionFor(status),
                .created_at_ms = row.nullableInt(12) orelse 0,
                .updated_at_ms = row.nullableInt(8) orelse row.int(11),
                .runtime_id = try arena.dupe(u8, row.text(4)),
                .host_label = try arena.dupe(u8, row.text(5)),
                .summary = if (row.nullableText(7)) |value| try arena.dupe(u8, value) else "",
                .turn_id = if (row.nullableText(9)) |value| try arena.dupe(u8, value) else null,
                .approval_json = if (row.nullableText(10)) |value| try arena.dupe(u8, value) else null,
            });
        }
        if (rrows.err) |err| return err;
    }

    std.mem.sort(CrewEntry, out.items, {}, struct {
        fn lessThan(_: void, a: CrewEntry, b: CrewEntry) bool {
            return a.updated_at_ms > b.updated_at_ms;
        }
    }.lessThan);
    return out.items;
}

// ---- needs you ------------------------------------------------------------------

pub const Card = struct {
    kind: []const u8,
    id: []const u8,
    companion_id: []const u8,
    title: []const u8,
    summary: []const u8,
    /// `approval`: whether `summary` leaves something out. Apps then offer no
    /// Approve here. Null when it isn't known, for an older paired machine.
    cut: ?bool = null,
    created_at_ms: i64,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    schedule_id: ?[]const u8 = null,
    schedule: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    precheck: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    workspace_label: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    /// `self_change`: "autonomy" | "routines_freely" | "scope", and the
    /// requested value ("autonomous", "true", "all").
    change: ?[]const u8 = null,
    value: ?[]const u8 = null,
    /// Present for remote host cards (absent for local cards).
    runtime_id: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    /// `decision`: durable pending user decision fields.
    decision_id: ?[]const u8 = null,
    waiting_on: ?[]const u8 = null,
    relevance: ?[]const u8 = null,
    topic_key: ?[]const u8 = null,
    origin_kind: ?[]const u8 = null,
    blocking: ?bool = null,
    snoozed_until_ms: ?i64 = null,
};

/// Every open card, for one companion or all of them, newest first.
pub fn needsYou(conn: zqlite.Conn, arena: std.mem.Allocator, view: View, companion_id: ?[]const u8) ![]Card {
    var cards: std.ArrayList(Card) = .empty;
    const wanted = struct {
        fn match(filter: ?[]const u8, id: []const u8) bool {
            return if (filter) |value| std.mem.eql(u8, value, id) else true;
        }
    }.match;

    // Approvals on a companion's own thread or a crew chat under it.
    for (view.approvals) |approval| {
        const owner = (try companions.idForThread(conn, arena, approval.workspace_id, approval.thread_id)) orelse
            if (try companions.parentForCrewChild(conn, arena, approval.workspace_id, approval.thread_id)) |parent| parent.id else continue;
        if (!wanted(companion_id, owner)) continue;
        try cards.append(arena, .{
            .kind = "approval",
            .id = try std.fmt.allocPrint(arena, "approval:{s}:{s}", .{ approval.turn_id, approval.call_id }),
            .companion_id = owner,
            .title = approval.title,
            .summary = approval.summary,
            .cut = approval.cut,
            .created_at_ms = approval.requested_at_ms,
            .workspace_id = approval.workspace_id,
            .thread_id = approval.thread_id,
            .turn_id = approval.turn_id,
            .call_id = approval.call_id,
        });
    }

    // Routine proposals.
    {
        var rows = try conn.rows(
            \\select p.companion_id, p.schedule_id, p.schedule_text, p.precheck, p.created_at_ms, s.name, s.prompt, s.target_json
            \\from companion_routine_proposals p join schedules s on s.id=p.schedule_id
        , .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            const owner = try arena.dupe(u8, row.text(0));
            if (!wanted(companion_id, owner)) continue;
            const target_workspace = targetWorkspace(arena, row.text(7));
            try cards.append(arena, .{
                .kind = "routine_proposal",
                .id = try std.fmt.allocPrint(arena, "routine:{s}", .{row.text(1)}),
                .companion_id = owner,
                .title = try arena.dupe(u8, row.text(5)),
                .summary = clip(try arena.dupe(u8, row.text(6)), MAX_SUMMARY_BYTES),
                .created_at_ms = row.int(4),
                .schedule_id = try arena.dupe(u8, row.text(1)),
                .schedule = try arena.dupe(u8, row.text(2)),
                .prompt = try arena.dupe(u8, row.text(6)),
                .precheck = if (row.nullableText(3)) |value| try arena.dupe(u8, value) else null,
                .workspace_id = if (target_workspace) |ws| if (std.mem.eql(u8, ws, HOME)) null else ws else null,
            });
        }
        if (rows.err) |err| return err;
    }

    // Workspace requests.
    {
        const has_runtime_col = blk: {
            var cols = conn.rows("pragma table_info(companion_access_requests)", .{}) catch break :blk false;
            var found = false;
            while (cols.next()) |c| if (std.mem.eql(u8, c.text(1), "runtime_id")) {
                found = true;
            };
            cols.deinit();
            break :blk found;
        };
        var rows = if (has_runtime_col)
            try conn.rows(
                \\select r.companion_id, r.id, r.workspace_id, r.reason, r.created_at_ms, coalesce(w.label, r.workspace_id), c.name, r.runtime_id
                \\from companion_access_requests r join companions c on c.id=r.companion_id
                \\left join workspaces w on w.workspace_id=r.workspace_id where r.status='pending'
            , .{})
        else
            try conn.rows(
                \\select r.companion_id, r.id, r.workspace_id, r.reason, r.created_at_ms, coalesce(w.label, r.workspace_id), c.name, null
                \\from companion_access_requests r join companions c on c.id=r.companion_id
                \\left join workspaces w on w.workspace_id=r.workspace_id where r.status='pending'
            , .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            const owner = try arena.dupe(u8, row.text(0));
            if (!wanted(companion_id, owner)) continue;
            const reason = try arena.dupe(u8, row.text(3));
            const rid: ?[]const u8 = if (row.nullableText(7)) |v| try arena.dupe(u8, v) else null;
            const title = if (rid) |host_id|
                try std.fmt.allocPrint(arena, "{s} wants a workspace on {s}", .{ row.text(6), host_id })
            else
                try std.fmt.allocPrint(arena, "{s} wants a new workspace", .{row.text(6)});
            try cards.append(arena, .{
                .kind = "workspace_request",
                .id = try std.fmt.allocPrint(arena, "access:{s}", .{row.text(1)}),
                .companion_id = owner,
                .title = title,
                .summary = reason,
                .created_at_ms = row.int(4),
                .request_id = try arena.dupe(u8, row.text(1)),
                .workspace_id = try arena.dupe(u8, row.text(2)),
                .workspace_label = try arena.dupe(u8, row.text(5)),
                .reason = reason,
                .runtime_id = rid,
                .host_label = rid,
            });
        }
        if (rows.err) |err| return err;
    }

    // The companion asks to raise its own autonomy or widen its scope.
    {
        var rows = try conn.rows(
            \\select r.companion_id, r.id, r.change, r.value, r.reason, r.created_at_ms, c.name
            \\from companion_self_changes r join companions c on c.id=r.companion_id where r.status='pending'
        , .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            const owner = try arena.dupe(u8, row.text(0));
            if (!wanted(companion_id, owner)) continue;
            const change = try arena.dupe(u8, row.text(2));
            const value = try arena.dupe(u8, row.text(3));
            const reason = try arena.dupe(u8, row.text(4));
            try cards.append(arena, .{
                .kind = "self_change",
                .id = try std.fmt.allocPrint(arena, "self:{s}", .{row.text(1)}),
                .companion_id = owner,
                .title = try selfChangeTitle(arena, row.text(6), change, value),
                .summary = reason,
                .created_at_ms = row.int(5),
                .request_id = try arena.dupe(u8, row.text(1)),
                .change = change,
                .value = value,
                .reason = reason,
            });
        }
        if (rows.err) |err| return err;
    }

    // Durable pending user decisions (active and not currently snoozed).
    {
        const effective_now_ms: i64 = if (view.now_ms > 0) view.now_ms else @intCast(@divTrunc(std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_ms));
        const active_decisions = companion_decisions.activeForNeedsYou(conn, arena, companion_id, null, effective_now_ms) catch &.{};
        for (active_decisions) |decision| {
            // Legacy clients use this address for navigation. Keep the
            // waiting crew target solely in the decision ledger.
            const owner: ?Companion = if (std.mem.eql(u8, decision.origin_kind, "crew"))
                (try companions.find(conn, arena, decision.companion_id)) orelse continue
            else
                null;
            const ws_label: ?[]const u8 = if (decision.workspace_label.len > 0) decision.workspace_label else null;
            const summary_text = if (decision.question.len > 0) decision.question else decision.title;
            const reason_text: ?[]const u8 = if (decision.waiting_on.len > 0 and decision.relevance.len > 0)
                try std.fmt.allocPrint(arena, "Waiting: {s} · {s}", .{ decision.waiting_on, decision.relevance })
            else if (decision.waiting_on.len > 0)
                try std.fmt.allocPrint(arena, "Waiting: {s}", .{decision.waiting_on})
            else if (decision.relevance.len > 0)
                decision.relevance
            else
                null;
            try cards.append(arena, .{
                .kind = "decision",
                .id = decision.id,
                .companion_id = decision.companion_id,
                .title = decision.title,
                .summary = clip(summary_text, MAX_SUMMARY_BYTES),
                .created_at_ms = decision.updated_at_ms,
                .workspace_id = if (owner) |c| c.workspace_id else decision.workspace_id,
                .thread_id = if (owner) |c| c.thread_id else decision.thread_id,
                .turn_id = if (owner != null) null else decision.turn_id,
                .workspace_label = ws_label,
                .reason = reason_text,
                .runtime_id = if (owner != null) null else decision.runtime_id,
                .host_label = if (owner != null) null else decision.runtime_id,
                .decision_id = decision.id,
                .waiting_on = if (decision.waiting_on.len > 0) decision.waiting_on else null,
                .relevance = if (decision.relevance.len > 0) decision.relevance else null,
                .topic_key = if (decision.topic_key.len > 0) decision.topic_key else null,
                .origin_kind = decision.origin_kind,
                .blocking = decision.blocking,
                .snoozed_until_ms = decision.snoozed_until_ms,
            });
        }
    }

    // Crew status belongs to the orchestrator. Only remote provider approvals
    // need a card here. Explicit human decisions are listed separately above.
    for (try crewList(conn, arena, view.approvals)) |entry| {
        const rid = entry.runtime_id orelse continue;
        if (!wanted(companion_id, entry.companion_id) or !std.mem.eql(u8, entry.status, "waiting_approval")) continue;
        const hlabel = entry.host_label orelse rid;
        const chat_title = if (entry.title.len > 0) entry.title else "A crew chat";
        const details = remote_hosts_store.extractApprovalDetails(arena, entry.approval_json);
        const cid = if (details) |d| d.call_id else "";
        const tid = entry.turn_id orelse "";
        const shown = if (details) |d| d.card else null;
        const sent = if (details) |d| (if (d.message.len > 0) d.message else entry.summary) else entry.summary;
        try cards.append(arena, .{
            .kind = "approval",
            .id = try std.fmt.allocPrint(arena, "approval:{s}:{s}", .{ tid, cid }),
            .companion_id = entry.companion_id,
            .title = try std.fmt.allocPrint(arena, "{s} on {s}", .{ if (details) |d| d.title else chat_title, hlabel }),
            .summary = if (shown) |card| clip(card.text, 2 * MAX_SUMMARY_BYTES) else try std.fmt.allocPrint(arena, "{s}{s}\nFrom an older Verde. The text may be incomplete.", .{ clip(sent, MAX_SUMMARY_BYTES), if (sent.len > MAX_SUMMARY_BYTES) " …" else "" }),
            .cut = if (shown) |card| card.cut or card.text.len > 2 * MAX_SUMMARY_BYTES else if (sent.len > MAX_SUMMARY_BYTES) true else null,
            .created_at_ms = entry.updated_at_ms,
            .workspace_id = entry.workspace_id,
            .thread_id = entry.thread_id,
            .turn_id = entry.turn_id,
            .call_id = if (cid.len > 0) cid else null,
            .runtime_id = rid,
            .host_label = hlabel,
        });
    }

    std.mem.sort(Card, cards.items, {}, struct {
        fn lessThan(_: void, a: Card, b: Card) bool {
            return a.created_at_ms > b.created_at_ms;
        }
    }.lessThan);
    return cards.items;
}

fn targetWorkspace(arena: std.mem.Allocator, target_json: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, target_json, .{}) catch return null;
    if (parsed != .object) return null;
    const value = parsed.object.get("workspace_id") orelse return null;
    return if (value == .string) value.string else null;
}

fn clip(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var end = cap;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// ---- companion-only tools -------------------------------------------------------

/// The companion whose current thread is `thread_id`; companion tools work
/// only there.
pub fn requireCompanionThread(conn: zqlite.Conn, arena: std.mem.Allocator, thread_id: []const u8) !Companion {
    return (try companions.findByThread(conn, arena, HOME, thread_id)) orelse error.NotCompanionThread;
}

// ---- routines -------------------------------------------------------------------

/// Parses the supported cron subset (local time) into a schedule repeat.
pub fn parseCron(text: []const u8) !schedules.Repeat {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (std.mem.eql(u8, trimmed, "@hourly")) return .{ .interval = .{ .every_minutes = 60 } };
    if (std.mem.eql(u8, trimmed, "@daily")) return .{ .daily = .{ .hour = 0, .minute = 0 } };
    var fields: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |field| {
        if (count == fields.len) return error.InvalidParams;
        fields[count] = field;
        count += 1;
    }
    if (count != 5) return error.InvalidParams;
    const minute, const hour, const dom, const month, const dow = fields;
    if (!std.mem.eql(u8, dom, "*") or !std.mem.eql(u8, month, "*")) return error.InvalidParams;
    if (std.mem.startsWith(u8, minute, "*/") and std.mem.eql(u8, hour, "*") and std.mem.eql(u8, dow, "*")) {
        const every = std.fmt.parseInt(i64, minute[2..], 10) catch return error.InvalidParams;
        if (every < schedules.MIN_INTERVAL_MINUTES or every > 59) return error.InvalidParams;
        return .{ .interval = .{ .every_minutes = every } };
    }
    if (std.mem.eql(u8, minute, "0") and std.mem.startsWith(u8, hour, "*/") and std.mem.eql(u8, dow, "*")) {
        const every = std.fmt.parseInt(i64, hour[2..], 10) catch return error.InvalidParams;
        if (every < 1 or every > 23) return error.InvalidParams;
        return .{ .interval = .{ .every_minutes = every * 60 } };
    }
    const m = std.fmt.parseInt(u8, minute, 10) catch return error.InvalidParams;
    const h = std.fmt.parseInt(u8, hour, 10) catch return error.InvalidParams;
    if (m > 59 or h > 23) return error.InvalidParams;
    const weekdays: u8 = if (std.mem.eql(u8, dow, "*")) 0 else try parseCronWeekdays(dow);
    return .{ .daily = .{ .hour = h, .minute = m, .weekdays = weekdays } };
}

fn parseCronWeekdays(text: []const u8) !u8 {
    var mask: u8 = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        if (std.mem.indexOfScalar(u8, part, '-')) |dash| {
            const from = try cronDay(part[0..dash]);
            const to = try cronDay(part[dash + 1 ..]);
            if (from > to) return error.InvalidParams;
            var day = from;
            while (day <= to) : (day += 1) mask |= @as(u8, 1) << @intCast(day);
        } else {
            mask |= @as(u8, 1) << @intCast(try cronDay(part));
        }
    }
    if (mask == 0) return error.InvalidParams;
    return mask;
}

fn cronDay(text: []const u8) !u8 {
    const names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
    for (names, 0..) |name, index| if (std.ascii.eqlIgnoreCase(text, name)) return @intCast(index);
    const day = std.fmt.parseInt(u8, text, 10) catch return error.InvalidParams;
    if (day == 7) return 0;
    if (day > 6) return error.InvalidParams;
    return day;
}

pub const ProposeParams = struct {
    title: []const u8,
    schedule: []const u8,
    prompt: []const u8,
    workspace_id: ?[]const u8 = null,
    precheck: ?[]const u8 = null,
    /// The level of the companion's running turn, for the routine's chats.
    access_mode: ?access_level.Level = null,
    /// Set when the companion is proven to propose it herself.
    maker: ?schedules.Maker = null,
};

pub const Proposed = struct {
    schedule_id: []const u8,
    state: []const u8,
};

/// Creates the routine: active right away for autonomous companions or when
/// routines are free, else disabled with a proposal card.
pub fn proposeRoutine(conn: zqlite.Conn, arena: std.mem.Allocator, zone: schedules.Zone, companion: Companion, params: ProposeParams, now_ms: i64, diag: *schedules.Diagnostic) !Proposed {
    const repeat = parseCron(params.schedule) catch return diag.fail("schedule must be cron: M H * * *, M H * * DOW, */N * * * *, 0 */N * * *, @hourly or @daily");
    if (params.precheck) |value| if (value.len > 1024) return diag.fail("precheck must be at most 1024 bytes");
    const active = std.mem.eql(u8, companion.autonomy, "autonomous") or companion.routines_freely;
    const target: schedules.Target = if (params.workspace_id) |workspace_id|
        .{ .new_chat = .{ .workspace_id = workspace_id, .provider = companion.provider, .model = if (companion.model.len > 0) companion.model else null } }
    else
        .{ .thread = .{ .workspace_id = HOME, .thread_id = companion.thread_id } };
    const created = try schedules.create(conn, arena, zone, .{
        .name = params.title,
        .prompt = params.prompt,
        .target = target,
        .repeat = repeat,
        .enabled = active,
        .parent_workspace_id = if (params.workspace_id != null) HOME else null,
        .parent_thread_id = if (params.workspace_id != null) companion.thread_id else null,
        .created_by = "companion",
        .access_mode = params.access_mode,
        .maker = params.maker,
    }, now_ms, diag);
    if (!active) {
        try conn.exec(
            "insert into companion_routine_proposals(schedule_id,companion_id,schedule_text,precheck,created_at_ms) values(?,?,?,?,?)",
            .{ created.id, companion.id, std.mem.trim(u8, params.schedule, " \t"), params.precheck, now_ms },
        );
    }
    return .{ .schedule_id = created.id, .state = if (active) "active" else "proposed" };
}

/// Approve enables the proposed schedule; deny deletes it.
pub fn resolveRoutine(conn: zqlite.Conn, arena: std.mem.Allocator, zone: schedules.Zone, companion_id: []const u8, schedule_id: []const u8, approve: bool, now_ms: i64, diag: *schedules.Diagnostic) ![]const u8 {
    {
        var row = (try conn.row("select 1 from companion_routine_proposals where schedule_id=? and companion_id=?", .{ schedule_id, companion_id })) orelse return error.NotFound;
        row.deinit();
    }
    if (approve) {
        _ = try schedules.update(conn, arena, zone, schedule_id, .{ .enabled = true }, now_ms, diag);
    } else {
        _ = try schedules.delete(conn, schedule_id);
    }
    try conn.exec("delete from companion_routine_proposals where schedule_id=?", .{schedule_id});
    return if (approve) "active" else "denied";
}

// ---- workspace access -----------------------------------------------------------

pub const Blocked = struct {
    companion_id: []const u8,
    name: []const u8,
};

/// Non-null when `parent_thread_id` is a companion with scope `selected`
/// that may not open chats in `workspace_id`. A one-time grant is consumed.
pub fn accessBlock(conn: zqlite.Conn, arena: std.mem.Allocator, parent_workspace_id: []const u8, parent_thread_id: []const u8, workspace_id: []const u8) !?Blocked {
    return accessBlockForCaller(conn, arena, null, parent_workspace_id, parent_thread_id, workspace_id);
}

/// Non-null when the acting companion (proven by `token`, else
/// `parent_thread_id` in `parent_workspace_id` or `HOME`) has scope `selected`
/// and may not open chats in `workspace_id`. A one-time grant is consumed.
pub fn accessBlockForCaller(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    token: ?[]const u8,
    parent_workspace_id: ?[]const u8,
    parent_thread_id: ?[]const u8,
    workspace_id: []const u8,
) !?Blocked {
    if (std.mem.eql(u8, workspace_id, HOME)) return null;
    const companion = (try actingCompanion(conn, arena, token, parent_workspace_id, parent_thread_id)) orelse return null;
    if (!std.mem.eql(u8, companion.scope, "selected")) return null;
    for (companion.scope_workspace_ids) |allowed| if (std.mem.eql(u8, allowed, workspace_id)) return null;
    try conn.exec(
        "update companion_access_requests set consumed=1 where rowid=(select rowid from companion_access_requests where companion_id=? and workspace_id=? and status='allowed_once' and consumed=0 limit 1)",
        .{ companion.id, workspace_id },
    );
    if (conn.changes() > 0) return null;
    return .{ .companion_id = companion.id, .name = companion.name };
}

fn actingCompanion(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    token: ?[]const u8,
    parent_workspace_id: ?[]const u8,
    parent_thread_id: ?[]const u8,
) !?Companion {
    if (token) |raw| if (raw.len > 0) {
        if (try @import("caller_token.zig").verifyAlloc(arena, raw)) |caller| {
            if (try companions.findByThread(conn, arena, caller.workspace_id, caller.thread_id)) |companion| {
                return companion;
            }
        }
    };
    const parent = parent_thread_id orelse return null;
    if (parent.len == 0) return null;
    return try companions.findByThread(conn, arena, parent_workspace_id orelse HOME, parent);
}

/// Records (or refreshes) the pending request for this companion and
/// workspace. `open_params_json` is the blocked open to run on approval.
pub fn requestAccess(conn: zqlite.Conn, arena: std.mem.Allocator, io: std.Io, companion_id: []const u8, workspace_id: []const u8, reason: []const u8, open_params_json: ?[]const u8, now_ms: i64) ![]const u8 {
    if (workspace_id.len == 0 or workspace_id.len > 512) return error.InvalidParams;
    const trimmed = clip(std.mem.trim(u8, reason, " \t\r\n"), MAX_REASON_BYTES);
    if (try conn.row("select id from companion_access_requests where companion_id=? and workspace_id=? and status='pending'", .{ companion_id, workspace_id })) |row| {
        defer row.deinit();
        const id = try arena.dupe(u8, row.text(0));
        try conn.exec(
            "update companion_access_requests set reason=case when ?='' then reason else ? end, open_params_json=coalesce(?,open_params_json), created_at_ms=? where id=?",
            .{ trimmed, trimmed, open_params_json, now_ms, id },
        );
        return id;
    }
    var random_bytes: [6]u8 = undefined;
    io.random(&random_bytes);
    const id = try std.fmt.allocPrint(arena, "req_{s}", .{std.fmt.bytesToHex(random_bytes, .lower)});
    try conn.exec(
        "insert into companion_access_requests(id,companion_id,workspace_id,reason,open_params_json,created_at_ms) values(?,?,?,?,?,?)",
        .{ id, companion_id, workspace_id, trimmed, open_params_json, now_ms },
    );
    return id;
}

/// Records (or refreshes) a host-qualified pending workspace access request
/// for a scope-`selected` companion on `(runtime_id, workspace_id)`.
pub fn requestRemoteAccess(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    io: std.Io,
    companion_id: []const u8,
    runtime_id: []const u8,
    workspace_id: []const u8,
    reason: []const u8,
    open_params_json: ?[]const u8,
    now_ms: i64,
) ![]const u8 {
    if (workspace_id.len == 0 or workspace_id.len > 512 or runtime_id.len == 0) return error.InvalidParams;
    const trimmed = clip(std.mem.trim(u8, reason, " \t\r\n"), MAX_REASON_BYTES);
    if (try conn.row("select id from companion_access_requests where companion_id=? and runtime_id=? and workspace_id=? and status='pending'", .{ companion_id, runtime_id, workspace_id })) |row| {
        defer row.deinit();
        const id = try arena.dupe(u8, row.text(0));
        try conn.exec(
            "update companion_access_requests set reason=case when ?='' then reason else ? end, open_params_json=coalesce(?,open_params_json), created_at_ms=? where id=?",
            .{ trimmed, trimmed, open_params_json, now_ms, id },
        );
        return id;
    }
    var random_bytes: [6]u8 = undefined;
    io.random(&random_bytes);
    const id = try std.fmt.allocPrint(arena, "req_{s}", .{std.fmt.bytesToHex(random_bytes, .lower)});
    try conn.exec(
        "insert into companion_access_requests(id,companion_id,workspace_id,runtime_id,reason,open_params_json,created_at_ms) values(?,?,?,?,?,?,?)",
        .{ id, companion_id, workspace_id, runtime_id, trimmed, open_params_json, now_ms },
    );
    return id;
}

/// True when the companion may already work in the workspace.
pub fn inScope(companion: Companion, workspace_id: []const u8) bool {
    if (!std.mem.eql(u8, companion.scope, "selected") or std.mem.eql(u8, workspace_id, HOME)) return true;
    for (companion.scope_workspace_ids) |allowed| if (std.mem.eql(u8, allowed, workspace_id)) return true;
    return false;
}

pub const AccessResolution = struct {
    status: []const u8,
    workspace_id: []const u8,
    runtime_id: ?[]const u8 = null,
    /// The blocked open to run now (allow_once and add).
    open_params_json: ?[]const u8,
};

pub fn resolveAccess(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, request_id: []const u8, action: []const u8, now_ms: i64) !AccessResolution {
    const has_runtime_col = blk: {
        var cols = conn.rows("pragma table_info(companion_access_requests)", .{}) catch break :blk false;
        defer cols.deinit();
        var found = false;
        while (cols.next()) |c| if (std.mem.eql(u8, c.text(1), "runtime_id")) {
            found = true;
        };
        break :blk found;
    };
    const workspace_id, const open, const runtime_id = if (has_runtime_col) blk: {
        var row = (try conn.row("select workspace_id, open_params_json, runtime_id from companion_access_requests where id=? and companion_id=? and status='pending'", .{ request_id, companion_id })) orelse return error.NotFound;
        defer row.deinit();
        break :blk .{
            try arena.dupe(u8, row.text(0)),
            if (row.nullableText(1)) |value| try arena.dupe(u8, value) else null,
            if (row.nullableText(2)) |value| try arena.dupe(u8, value) else null,
        };
    } else blk: {
        var row = (try conn.row("select workspace_id, open_params_json from companion_access_requests where id=? and companion_id=? and status='pending'", .{ request_id, companion_id })) orelse return error.NotFound;
        defer row.deinit();
        break :blk .{
            try arena.dupe(u8, row.text(0)),
            if (row.nullableText(1)) |value| try arena.dupe(u8, value) else null,
            @as(?[]const u8, null),
        };
    };
    const status: []const u8 = if (std.mem.eql(u8, action, "allow_once"))
        "allowed_once"
    else if (std.mem.eql(u8, action, "add"))
        "added"
    else if (std.mem.eql(u8, action, "deny"))
        "denied"
    else
        return error.InvalidParams;
    if (std.mem.eql(u8, status, "added")) {
        if (runtime_id) |rid| {
            try remote_hosts_store.addRemoteWorkspaceGrant(conn, companion_id, rid, workspace_id);
        } else {
            {
                var exists = (try conn.row("select 1 from workspaces where workspace_id=?", .{workspace_id})) orelse return error.InvalidScope;
                exists.deinit();
            }
            try conn.exec("insert or ignore into companion_scope_workspaces(companion_id,workspace_id) values(?,?)", .{ companion_id, workspace_id });
        }
    }
    // A one-time grant stays unconsumed until an open uses it: the pending
    // open the caller runs now, or the companion's next one.
    const consumed: i64 = if (std.mem.eql(u8, status, "allowed_once")) 0 else 1;
    try conn.exec("update companion_access_requests set status=?, consumed=?, resolved_at_ms=? where id=?", .{ status, consumed, now_ms, request_id });
    return .{ .status = status, .workspace_id = workspace_id, .runtime_id = runtime_id, .open_params_json = if (std.mem.eql(u8, status, "denied")) null else open };
}

// ---- self-modification (R5) -----------------------------------------------------

pub const METHOD_SELF_UPDATE_SOUL = "companion.self.update_soul";
pub const METHOD_SELF_UPDATE_USER = "companion.self.update_user";
pub const METHOD_SELF_UPDATE_PROFILE = "companion.self.update_profile";
pub const METHOD_SELF_SET_AUTONOMY = "companion.self.set_autonomy";
pub const METHOD_SELF_SET_SCOPE = "companion.self.set_scope";
pub const METHOD_SELF_FINISH_SETUP = "companion.self.finish_setup";
pub const METHOD_SELF_CHANGE_RESOLVE = "companion.self_change.resolve";

/// Companion-thread tools (addressed by `thread_id`).
pub const SELF_METHODS = [_][]const u8{
    METHOD_SELF_UPDATE_SOUL,  METHOD_SELF_UPDATE_USER, METHOD_SELF_UPDATE_PROFILE,
    METHOD_SELF_SET_AUTONOMY, METHOD_SELF_SET_SCOPE,   METHOD_SELF_FINISH_SETUP,
};

fn autonomyRank(level: []const u8) u8 {
    if (std.mem.eql(u8, level, "careful")) return 0;
    if (std.mem.eql(u8, level, "autonomous")) return 2;
    return 1;
}

pub const SelfChange = struct {
    /// "applied" when everything took effect now, "pending" when at least one
    /// part waits for the user.
    state: []const u8,
    /// Pending needs-you requests (`self_change` or `workspace_request`).
    request_ids: []const []const u8,
};

fn createSelfChange(conn: zqlite.Conn, arena: std.mem.Allocator, io: std.Io, companion_id: []const u8, change: []const u8, value: []const u8, reason: []const u8, now_ms: i64) ![]const u8 {
    // One open request per kind of change: a newer ask replaces the older.
    try conn.exec("update companion_self_changes set status='superseded', resolved_at_ms=? where companion_id=? and change=? and status='pending'", .{ now_ms, companion_id, change });
    var random_bytes: [6]u8 = undefined;
    io.random(&random_bytes);
    const id = try std.fmt.allocPrint(arena, "chg_{s}", .{std.fmt.bytesToHex(random_bytes, .lower)});
    try conn.exec(
        "insert into companion_self_changes(id,companion_id,change,value,reason,created_at_ms) values(?,?,?,?,?,?)",
        .{ id, companion_id, change, value, clip(std.mem.trim(u8, reason, " \t\r\n"), MAX_REASON_BYTES), now_ms },
    );
    return id;
}

/// `set_autonomy`: lowering (or turning `routines_freely` off) applies now;
/// raising (or turning it on) becomes a `self_change` card.
pub fn setAutonomy(conn: zqlite.Conn, arena: std.mem.Allocator, io: std.Io, companion: Companion, level: ?[]const u8, routines_freely: ?bool, reason: []const u8, now_ms: i64) !SelfChange {
    if (level == null and routines_freely == null) return error.InvalidParams;
    var requests: std.ArrayList([]const u8) = .empty;
    if (level) |raw| {
        const wanted = try companions.normalizeAutonomy(raw);
        if (autonomyRank(wanted) <= autonomyRank(companion.autonomy)) {
            try conn.exec("update companions set autonomy=?, updated_at_ms=? where id=?", .{ wanted, now_ms, companion.id });
        } else {
            try requests.append(arena, try createSelfChange(conn, arena, io, companion.id, "autonomy", wanted, reason, now_ms));
        }
    }
    if (routines_freely) |enabled| {
        if (!enabled or companion.routines_freely) {
            try conn.exec("update companions set routines_freely=?, updated_at_ms=? where id=?", .{ @as(i64, @intFromBool(enabled)), now_ms, companion.id });
        } else {
            try requests.append(arena, try createSelfChange(conn, arena, io, companion.id, "routines_freely", "true", reason, now_ms));
        }
    }
    return .{ .state = if (requests.items.len > 0) "pending" else "applied", .request_ids = requests.items };
}

/// `set_scope`: narrowing applies now; widening asks the user (a workspace
/// request per added workspace, or a `self_change` card for "all").
pub fn setScope(conn: zqlite.Conn, arena: std.mem.Allocator, io: std.Io, companion: Companion, scope: []const u8, workspace_ids: []const []const u8, reason: []const u8, now_ms: i64) !SelfChange {
    return setScopeWithHosts(conn, arena, io, companion, scope, workspace_ids, null, &.{}, reason, now_ms);
}

/// Extended `set_scope` supporting optional `host_access` (`all | selected | none`)
/// and `host_runtime_ids`. Narrowing host access applies immediately; widening
/// creates a `self_change` approval card (`change = "host_access"`).
pub fn setScopeWithHosts(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    io: std.Io,
    companion: Companion,
    scope: ?[]const u8,
    workspace_ids: []const []const u8,
    host_access: ?[]const u8,
    host_runtime_ids: []const []const u8,
    reason: []const u8,
    now_ms: i64,
) !SelfChange {
    if (scope == null and host_access == null) return error.InvalidParams;
    var requests: std.ArrayList([]const u8) = .empty;
    if (scope) |raw_scope| {
        const wanted = try companions.normalizeScope(raw_scope);
        if (std.mem.eql(u8, wanted, "all")) {
            if (!std.mem.eql(u8, companion.scope, "all")) {
                try requests.append(arena, try createSelfChange(conn, arena, io, companion.id, "scope", "all", reason, now_ms));
            }
        } else {
            if (workspace_ids.len == 0) return error.InvalidScope;
            for (workspace_ids) |workspace_id| {
                var row = (try conn.row("select 1 from workspaces where workspace_id=?", .{workspace_id})) orelse return error.InvalidScope;
                row.deinit();
            }
            const was_all = std.mem.eql(u8, companion.scope, "all");
            var keep: std.ArrayList([]const u8) = .empty;
            for (workspace_ids) |workspace_id| {
                if (was_all or inScope(companion, workspace_id)) {
                    try keep.append(arena, workspace_id);
                } else {
                    try requests.append(arena, try requestAccess(conn, arena, io, companion.id, workspace_id, reason, null, now_ms));
                }
            }
            if (keep.items.len > 0) {
                try conn.exec("delete from companion_scope_workspaces where companion_id=?", .{companion.id});
                for (keep.items) |workspace_id| {
                    try conn.exec("insert or ignore into companion_scope_workspaces(companion_id,workspace_id) values(?,?)", .{ companion.id, workspace_id });
                }
                try conn.exec("update companions set scope='selected', updated_at_ms=? where id=?", .{ now_ms, companion.id });
            }
        }
    }
    if (host_access) |raw_host_access| {
        const wanted_mode = remote_hosts_store.HostAccessMode.parse(raw_host_access) orelse return error.InvalidScope;
        if (wanted_mode == .selected and host_runtime_ids.len == 0) return error.InvalidScope;
        const current = try remote_hosts_store.loadHostAccess(conn, arena, companion.id);
        switch (wanted_mode) {
            .none => {
                // Always narrowing or unchanged: applies immediately.
                try remote_hosts_store.setHostAccess(conn, companion.id, .none, &.{}, now_ms);
            },
            .selected => {
                var all_already_allowed = current.mode == .all;
                if (current.mode == .selected) {
                    all_already_allowed = true;
                    for (host_runtime_ids) |rid| {
                        if (!current.allowsHost(rid)) {
                            all_already_allowed = false;
                            break;
                        }
                    }
                }
                if (all_already_allowed) {
                    try remote_hosts_store.setHostAccess(conn, companion.id, .selected, host_runtime_ids, now_ms);
                } else {
                    const value_json = try std.json.Stringify.valueAlloc(arena, .{
                        .mode = "selected",
                        .runtime_ids = host_runtime_ids,
                    }, .{});
                    try requests.append(arena, try createSelfChange(conn, arena, io, companion.id, "host_access", value_json, reason, now_ms));
                }
            },
            .all => {
                if (current.mode != .all) {
                    try requests.append(arena, try createSelfChange(conn, arena, io, companion.id, "host_access", "all", reason, now_ms));
                }
            },
        }
    }
    return .{ .state = if (requests.items.len > 0) "pending" else "applied", .request_ids = requests.items };
}

/// Approve applies the requested change; deny closes the card.
pub fn resolveSelfChange(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, request_id: []const u8, approve: bool, now_ms: i64) ![]const u8 {
    var row = (try conn.row("select change, value from companion_self_changes where id=? and companion_id=? and status='pending'", .{ request_id, companion_id })) orelse return error.NotFound;
    const change = try arena.dupe(u8, row.text(0));
    const value = try arena.dupe(u8, row.text(1));
    row.deinit();
    if (approve) {
        if (std.mem.eql(u8, change, "autonomy")) {
            try conn.exec("update companions set autonomy=?, updated_at_ms=? where id=?", .{ value, now_ms, companion_id });
        } else if (std.mem.eql(u8, change, "routines_freely")) {
            try conn.exec("update companions set routines_freely=1, updated_at_ms=? where id=?", .{ now_ms, companion_id });
        } else if (std.mem.eql(u8, change, "scope")) {
            try conn.exec("delete from companion_scope_workspaces where companion_id=?", .{companion_id});
            try conn.exec("update companions set scope='all', updated_at_ms=? where id=?", .{ now_ms, companion_id });
        } else if (std.mem.eql(u8, change, "host_access")) {
            if (std.mem.eql(u8, value, "all")) {
                try remote_hosts_store.setHostAccess(conn, companion_id, .all, &.{}, now_ms);
            } else if (std.mem.eql(u8, value, "none")) {
                try remote_hosts_store.setHostAccess(conn, companion_id, .none, &.{}, now_ms);
            } else {
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{}) catch return error.InvalidScope;
                if (parsed != .object) return error.InvalidScope;
                const mode_val = parsed.object.get("mode") orelse return error.InvalidScope;
                if (mode_val != .string) return error.InvalidScope;
                const mode = remote_hosts_store.HostAccessMode.parse(mode_val.string) orelse return error.InvalidScope;
                var ids: std.ArrayList([]const u8) = .empty;
                if (parsed.object.get("runtime_ids")) |rids_val| {
                    if (rids_val == .array) {
                        for (rids_val.array.items) |item| {
                            if (item == .string and item.string.len > 0) try ids.append(arena, item.string);
                        }
                    }
                }
                try remote_hosts_store.setHostAccess(conn, companion_id, mode, ids.items, now_ms);
            }
        }
    }
    const status: []const u8 = if (approve) "approved" else "denied";
    try conn.exec("update companion_self_changes set status=?, resolved_at_ms=? where id=?", .{ status, now_ms, request_id });
    return status;
}

fn selfChangeTitle(arena: std.mem.Allocator, name: []const u8, change: []const u8, value: []const u8) ![]const u8 {
    if (std.mem.eql(u8, change, "autonomy")) return std.fmt.allocPrint(arena, "{s} wants to be {s}", .{ name, value });
    if (std.mem.eql(u8, change, "routines_freely")) return std.fmt.allocPrint(arena, "{s} wants to create routines freely", .{name});
    if (std.mem.eql(u8, change, "host_access")) {
        if (std.mem.eql(u8, value, "all")) return std.fmt.allocPrint(arena, "{s} wants to work on all paired hosts", .{name});
        return std.fmt.allocPrint(arena, "{s} wants access to additional paired hosts", .{name});
    }
    return std.fmt.allocPrint(arena, "{s} wants to work in all workspaces", .{name});
}

// ---- proven callers (R6) -------------------------------------------------------

/// The companion behind a verified caller token, as a message sender; null
/// when the token is missing, forged, or names a thread that is not a
/// companion's current thread. A bare `parent_thread_id` is never proof.
pub fn senderForCallerToken(conn: zqlite.Conn, arena: std.mem.Allocator, token: ?[]const u8) !?@import("message_senders.zig").Sender {
    const raw = token orelse return null;
    if (raw.len == 0) return null;
    const caller = (try @import("caller_token.zig").verifyAlloc(arena, raw)) orelse return null;
    const companion = (try companions.findByThread(conn, arena, caller.workspace_id, caller.thread_id)) orelse return null;
    return .{ .companion_id = companion.id, .name = companion.name };
}

/// The companion behind a request's `caller_token`. The token is the only
/// proof: ids sent beside it never pick a companion, and naming another one
/// is refused.
fn requireCaller(conn: zqlite.Conn, arena: std.mem.Allocator, object: std.json.ObjectMap) !Companion {
    const token = (companions.optionalString(object, "caller_token") catch null) orelse return error.NotCompanionThread;
    const caller = (try caller_token.verifyAlloc(arena, token)) orelse return error.NotCompanionThread;
    const companion = (try companions.findByThread(conn, arena, caller.workspace_id, caller.thread_id)) orelse return error.NotCompanionThread;
    const claims = [_][2][]const u8{
        .{ "id", companion.id },
        .{ "companion_id", companion.id },
        .{ "thread_id", companion.thread_id },
        .{ "workspace_id", HOME },
    };
    for (claims) |claim| {
        const value = object.get(claim[0]) orelse continue;
        if (value == .null) continue;
        if (value != .string or !std.mem.eql(u8, value.string, claim[1])) return error.CallerMismatch;
    }
    return companion;
}

// ---- skills --------------------------------------------------------------------

/// One `companion.skill.*` or `companion.self.*_skill` request.
pub const SkillRequest = struct {
    method: []const u8,
    object: std.json.ObjectMap,
    /// Names the bad field when a call fails with `error.InvalidParams`.
    invalid: []const u8 = "invalid companion skill params",

    fn is(self: *const SkillRequest, method: []const u8) bool {
        return std.mem.eql(u8, self.method, method);
    }

    fn string(self: *SkillRequest, comptime name: []const u8) ![]const u8 {
        return (try self.optional(name)) orelse {
            self.invalid = name ++ " is required";
            return error.InvalidParams;
        };
    }

    fn optional(self: *SkillRequest, comptime name: []const u8) !?[]const u8 {
        return companions.optionalString(self.object, name) catch {
            self.invalid = name ++ " must be a string";
            return error.InvalidParams;
        };
    }
};

/// Results as they go on the wire.
pub const SkillResult = union(enum) {
    listing: companion_skills.Listing,
    content: companion_skills.Content,
    written: struct { revision: i64, name: []const u8, fingerprint: []const u8 },
    removed: struct { revision: i64, name: []const u8, legacy_remains: bool },
    self_saved: struct { companion_id: []const u8, name: []const u8, path: []const u8, fingerprint: []const u8, change_id: ?[]const u8 },
    self_removed: struct { companion_id: []const u8, name: []const u8, legacy_remains: bool, change_id: ?[]const u8 },
};

pub const SkillFailure = struct { code: []const u8, message: []const u8 };

/// The wire error for a failed skill request, null for store failures.
pub fn skillFailure(request: *const SkillRequest, err: anyerror) ?SkillFailure {
    if (companion_skills.errorCode(err)) |code| return .{ .code = code, .message = companion_skills.errorMessage(err).? };
    const message: []const u8 = switch (err) {
        error.InvalidParams => request.invalid,
        error.NotFound => "companion not found",
        error.NotCompanionThread => "caller_token did not verify to a companion's thread",
        error.CallerMismatch => return .{ .code = companions.errorCode(error.NotCompanionThread).?, .message = "the request names another companion or thread than its caller_token" },
        else => return null,
    };
    return .{ .code = companions.errorCode(err).?, .message = message };
}

/// Whose skills a request is about: the proven caller for the companion's own
/// tools, `id` for a user client. Caller holds the store mutex.
pub fn skillCompanion(conn: zqlite.Conn, arena: std.mem.Allocator, request: *SkillRequest) !Companion {
    for (companion_skills.SELF_METHODS) |method| if (request.is(method)) return requireCaller(conn, arena, request.object);
    return (try companions.find(conn, arena, try request.string("id"))) orelse error.NotFound;
}

/// `companion.skill.list|read`. Only touches files: no lock needed.
pub fn readSkills(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, companion: Companion, request: *SkillRequest) !SkillResult {
    if (request.is(companion_skills.METHOD_LIST)) return .{ .listing = try companion_skills.list(io, arena, pref_path, companion.id, .{}) };
    if (request.is(companion_skills.METHOD_READ)) return .{ .content = try companion_skills.read(io, arena, pref_path, companion.id, try request.string("name")) };
    return error.InvalidParams;
}

/// A skill edit: changes the files, bumps the companions revision and, for
/// the companion's own tools, records the change and an activity line.
/// Caller holds the store mutex and publishes `companions` on success.
pub fn changeSkills(conn: zqlite.Conn, io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, companion: Companion, request: *SkillRequest, origin: companion_changes.Origin, now_ms: i64) !SkillResult {
    const name = try request.string("name");
    if (request.is(companion_skills.METHOD_WRITE)) {
        const saved = try companion_skills.write(io, arena, pref_path, companion.id, .{
            .name = name,
            .content = try request.string("content"),
            .expected_fingerprint = try request.optional("expected_fingerprint"),
        });
        return .{ .written = .{ .revision = try companions.touch(conn), .name = saved.name, .fingerprint = saved.fingerprint } };
    }
    if (request.is(companion_skills.METHOD_REMOVE)) {
        const removed = try companion_skills.remove(io, arena, pref_path, companion.id, name);
        return .{ .removed = .{ .revision = try companions.touch(conn), .name = removed.name, .legacy_remains = removed.legacy_remains } };
    }

    const self_change: SelfSkillChange = .{ .conn = conn, .io = io, .arena = arena, .pref_path = pref_path, .companion = companion, .origin = origin, .now_ms = now_ms };
    if (request.is(companion_skills.METHOD_SELF_REMOVE)) {
        const removed = try companion_skills.remove(io, arena, pref_path, companion.id, name);
        const change_id = self_change.record("remove_skill", .remove, "Removed", removed.name, removed.file, removed.before, "");
        return .{ .self_removed = .{ .companion_id = companion.id, .name = removed.name, .legacy_remains = removed.legacy_remains, .change_id = change_id } };
    }
    const creating = request.is(companion_skills.METHOD_SELF_CREATE);
    if (!creating and !request.is(companion_skills.METHOD_SELF_UPDATE)) return error.InvalidParams;
    const saved = if (creating)
        try companion_skills.create(io, arena, pref_path, companion.id, .{
            .name = name,
            .description = try request.string("description"),
            .instructions = try request.string("instructions"),
        })
    else
        try companion_skills.write(io, arena, pref_path, companion.id, .{ .name = name, .content = try request.string("content") });
    const change_id = self_change.record(if (creating) "create_skill" else "update_skill", if (creating) .add else .replace, if (creating) "Created" else "Updated", saved.name, saved.file, saved.before, saved.after);
    return .{ .self_saved = .{ .companion_id = companion.id, .name = saved.name, .path = saved.path, .fingerprint = saved.fingerprint, .change_id = change_id } };
}

const SelfSkillChange = struct {
    conn: zqlite.Conn,
    io: std.Io,
    arena: std.mem.Allocator,
    pref_path: []const u8,
    companion: Companion,
    origin: companion_changes.Origin,
    now_ms: i64,

    /// The bookkeeping of a tool call whose files already changed. Never
    /// fails it: a recording error only drops the change id.
    fn record(self: SelfSkillChange, tool: []const u8, op: companion_changes.SkillOp, verb: []const u8, name: []const u8, file: []const u8, before: []const u8, after: []const u8) ?[]const u8 {
        _ = companions.touch(self.conn) catch |err| log.warn("companions revision bump failed: {s}", .{@errorName(err)});
        if (std.fmt.allocPrint(self.arena, "{s} the skill {s}", .{ verb, name })) |summary| {
            companion_log.appendActivity(self.io, self.arena, self.pref_path, self.companion.id, .{ .ts_ms = self.now_ms, .kind = .self_update, .summary = summary, .thread_id = self.companion.thread_id });
        } else |_| {}
        return companion_changes.recordSkill(self.conn, self.arena, self.companion.id, self.origin, tool, op, name, file, before, after, self.now_ms) catch |err| {
            log.warn("companion change record failed: {s}", .{@errorName(err)});
            return null;
        };
    }
};

// ---- push notifications -------------------------------------------------------

/// Gives a push about a companion's thread (or a crew chat under one) its
/// companion avatar fields and title: "<Name>" for its own thread, "<Name> ·
/// <chat title>" for crew chats, never repeating the name. Caller holds the
/// store mutex. Other notifications are left unchanged.
pub fn decoratePush(conn: zqlite.Conn, arena: std.mem.Allocator, payload: *push.Payload) !void {
    if (try companions.findByThread(conn, arena, payload.workspace_id, payload.thread_id)) |companion| {
        payload.companion = pushRef(companion, false);
        payload.target = "companion";
        payload.title = companion.name;
        return;
    }
    const parent = (try companions.parentForCrewChild(conn, arena, payload.workspace_id, payload.thread_id)) orelse return;
    const companion = (try companions.find(conn, arena, parent.id)) orelse return;
    payload.companion = pushRef(companion, true);
    payload.target = "companion";
    payload.title = try crewPushTitle(arena, companion.name, payload.title);
}

/// Decorates a push notification for a remote crew chat event, including the
/// remote host label in the title (`"<Name> · <chat title> on <host_label>"`).
pub fn decorateRemoteCrewPush(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    companion_id: []const u8,
    host_label: []const u8,
    payload: *push.Payload,
) !void {
    const companion = (try companions.find(conn, arena, companion_id)) orelse return;
    payload.companion = pushRef(companion, true);
    payload.target = "companion";
    const base_title = if (payload.title.len > 0) payload.title else "A crew chat";
    const titled_with_host = if (host_label.len > 0)
        try std.fmt.allocPrint(arena, "{s} on {s}", .{ base_title, host_label })
    else
        base_title;
    payload.title = try crewPushTitle(arena, companion.name, titled_with_host);
}

fn pushRef(companion: Companion, crew: bool) push.CompanionRef {
    return .{ .id = companion.id, .name = companion.name, .look = companion.look, .shape = companion.shape, .color = companion.color, .crew = crew, .workspace_id = companion.workspace_id, .thread_id = companion.thread_id };
}

/// "<Name> · <title>", or just "<Name>" when the title is empty or already
/// is (or starts with) the name.
pub fn crewPushTitle(arena: std.mem.Allocator, name: []const u8, title: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, title, " \t");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, name)) return name;
    if (trimmed.len > name.len and std.ascii.startsWithIgnoreCase(trimmed, name)) {
        const rest = std.mem.trimStart(u8, trimmed[name.len..], " ");
        for ([_][]const u8{ "·", ":", "-", "—" }) |separator| {
            if (std.mem.startsWith(u8, rest, separator)) {
                return std.fmt.allocPrint(arena, "{s} · {s}", .{ name, std.mem.trim(u8, rest[separator.len..], " ") });
            }
        }
    }
    return std.fmt.allocPrint(arena, "{s} · {s}", .{ name, trimmed });
}

// ---- ask ------------------------------------------------------------------------

/// The prompt `companion.ask` sends: where it came from, the text, and a link
/// reference to the originating chat.
pub fn askPromptAlloc(conn: zqlite.Conn, arena: std.mem.Allocator, text: []const u8, workspace_id: ?[]const u8, thread_id: ?[]const u8) !struct { prompt: []const u8, origin: []const u8 } {
    const body = std.mem.trim(u8, text, " \t\r\n");
    if (body.len == 0 or body.len > 16 * 1024) return error.InvalidParams;
    const ws = workspace_id orelse return .{ .prompt = try arena.dupe(u8, body), .origin = "" };
    const label = blk: {
        var row = (try conn.row("select label from workspaces where workspace_id=?", .{ws})) orelse break :blk ws;
        defer row.deinit();
        break :blk try arena.dupe(u8, row.text(0));
    };
    const title = blk: {
        const thread = thread_id orelse break :blk "";
        var row = (try conn.row("select t.title from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?", .{ ws, thread })) orelse break :blk thread;
        defer row.deinit();
        break :blk try arena.dupe(u8, row.text(0));
    };
    const origin = if (title.len > 0) try std.fmt.allocPrint(arena, "{s}/{s}", .{ label, title }) else label;
    const prompt = try std.fmt.allocPrint(arena, "(from {s}) {s}\n\n[context: workspace_id={s} thread_id={s}]", .{ origin, body, ws, thread_id orelse "" });
    return .{ .prompt = prompt, .origin = origin };
}

// ---- tests ----------------------------------------------------------------------

test "companion ops: cron subset maps onto schedule repeats" {
    try std.testing.expectEqual(schedules.Repeat{ .daily = .{ .hour = 9, .minute = 30, .weekdays = 0 } }, try parseCron("30 9 * * *"));
    try std.testing.expectEqual(schedules.Repeat{ .daily = .{ .hour = 9, .minute = 0, .weekdays = 0b0111110 } }, try parseCron("0 9 * * 1-5"));
    try std.testing.expectEqual(schedules.Repeat{ .daily = .{ .hour = 18, .minute = 0, .weekdays = 0b1000001 } }, try parseCron("0 18 * * sat,sun"));
    try std.testing.expectEqual(schedules.Repeat{ .interval = .{ .every_minutes = 15 } }, try parseCron("*/15 * * * *"));
    try std.testing.expectEqual(schedules.Repeat{ .interval = .{ .every_minutes = 120 } }, try parseCron("0 */2 * * *"));
    try std.testing.expectEqual(schedules.Repeat{ .interval = .{ .every_minutes = 60 } }, try parseCron("@hourly"));
    for ([_][]const u8{ "", "* * * * *", "0 9 1 * *", "*/2 * * * *", "61 9 * * *", "0 9 * * 8", "0 9 * *" }) |bad| {
        try std.testing.expectError(error.InvalidParams, parseCron(bad));
    }
}

test "companion ops: every R2 method is reachable for paired clients with the right scope" {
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

test "companion ops: crewList populates provider and omits it in JSON when unknown" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try @import("chat_links.zig").initialize(conn);
    try conn.execNoArgs(
        \\create table workspaces(id integer,workspace_id text);
        \\create table threads(id integer,workspace_id integer,local_thread_id text,title text,provider integer);
        \\create table messages(thread_id integer,created_at_ms integer,updated_at_ms integer);
        \\create table companions(id text primary key,thread_id text not null);
        \\insert into workspaces values(1,'ws1');
        \\insert into companions values('cmp_a','comp-thread');
        \\insert into threads values(1,1,'c-claude','Claude task',3),(2,1,'c-codex','Codex task',1),(3,1,'c-none','Unknown task',null);
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id)
        \\values('l1','ws1','comp-thread','c-claude','verde-companions'),
        \\      ('l2','ws1','comp-thread','c-codex','verde-companions'),
        \\      ('l3','ws1','comp-thread','c-none','verde-companions');
        \\insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,created_at_ms,updated_at_ms)
        \\values('t1','ws1','c-claude','mcp','running',100,300),
        \\      ('t2','ws1','c-codex','mcp','running',150,200),
        \\      ('t3','ws1','c-none','mcp','completed',160,100);
    );

    const entries = try crewList(conn, arena, &.{});
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("claude", entries[0].provider);
    try std.testing.expectEqualStrings("codex", entries[1].provider);
    try std.testing.expectEqualStrings("", entries[2].provider);

    const json_claude = try std.json.Stringify.valueAlloc(arena, entries[0], .{});
    const parsed_claude = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_claude, .{});
    try std.testing.expectEqualStrings("claude", parsed_claude.object.get("provider").?.string);

    const json_none = try std.json.Stringify.valueAlloc(arena, entries[2], .{});
    const parsed_none = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_none, .{});
    try std.testing.expect(parsed_none.object.get("provider") == null);
}

const SkillTest = struct {
    const Store = @import("store.zig").Store;
    const FORGED = "vct1.Zm9v.YmFy.00000000000000000000000000000000";

    tmp: std.testing.TmpDir,
    pref: []const u8,
    store: Store,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *SkillTest) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        self.pref = try self.arena().dupe(u8, buffer[0..try self.tmp.dir.realPath(std.testing.io, &buffer)]);
        self.store = try Store.init(std.testing.allocator, try std.fs.path.join(self.arena(), &.{ self.pref, "state.sqlite" }));
    }

    fn deinit(self: *SkillTest) void {
        self.store.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *SkillTest) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn add(self: *SkillTest, name: []const u8) !Companion {
        return (try companions.create(&self.store, std.testing.io, self.arena(), self.pref, .{ .name = name, .provider = "codex", .model = "gpt-5" }, 1_000)).companion;
    }

    fn token(self: *SkillTest, workspace_id: []const u8, thread_id: []const u8) ![]const u8 {
        return caller_token.mintAlloc(self.arena(), workspace_id, thread_id);
    }

    /// Runs one request the way the daemon does.
    fn call(self: *SkillTest, method: []const u8, params: anytype) !SkillResult {
        var request = try self.requestFor(method, params);
        return self.run(&request);
    }

    fn requestFor(self: *SkillTest, method: []const u8, params: anytype) !SkillRequest {
        const json = try std.json.Stringify.valueAlloc(self.arena(), params, .{});
        return .{ .method = method, .object = (try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), json, .{ .allocate = .alloc_always })).object };
    }

    fn run(self: *SkillTest, request: *SkillRequest) !SkillResult {
        const companion = try skillCompanion(self.store.conn, self.arena(), request);
        for (companion_skills.READ_METHODS) |read| if (request.is(read)) return readSkills(std.testing.io, self.arena(), self.pref, companion, request);
        return changeSkills(self.store.conn, std.testing.io, self.arena(), self.pref, companion, request, .{ .workspace_id = HOME, .thread_id = companion.thread_id, .tool_call_id = "call-1" }, 5_000);
    }

    fn expectFailure(self: *SkillTest, code: []const u8, message: ?[]const u8, method: []const u8, params: anytype) !void {
        var request = try self.requestFor(method, params);
        if (self.run(&request)) |_| return error.TestExpectedError else |err| {
            const failure = skillFailure(&request, err) orelse return err;
            try std.testing.expectEqualStrings(code, failure.code);
            if (message) |text| try std.testing.expectEqualStrings(text, failure.message);
        }
    }

    fn revision(self: *SkillTest) !i64 {
        return companions.revision(self.store.conn);
    }
};

test "companion ops: skill client methods list, read, write and remove with stable errors" {
    var t: SkillTest = undefined;
    try t.init();
    defer t.deinit();
    const juniper = try t.add("Juniper");
    const otto = try t.add("Otto");
    const id = juniper.id;
    _ = try t.call(companion_skills.METHOD_SELF_CREATE, .{ .caller_token = try t.token(HOME, juniper.thread_id), .name = "deploy", .description = "Ship it", .instructions = "Step one." });

    const listing = (try t.call(companion_skills.METHOD_LIST, .{ .id = id })).listing;
    try std.testing.expectEqual(@as(usize, 1), listing.total);
    try std.testing.expectEqualStrings("deploy", listing.skills[0].name);
    try std.testing.expectEqual(@as(usize, 0), (try t.call(companion_skills.METHOD_LIST, .{ .id = otto.id })).listing.total);
    const opened = (try t.call(companion_skills.METHOD_READ, .{ .id = id, .name = "deploy" })).content;
    try std.testing.expectEqualStrings(listing.skills[0].fingerprint.?, opened.fingerprint);

    // A save bumps the companions revision; one based on an old copy conflicts.
    const before = try t.revision();
    const edit = "---\nname: deploy\ndescription: Ship it safely\n---\n\nStep two.\n";
    const written = (try t.call(companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy", .content = edit, .expected_fingerprint = opened.fingerprint })).written;
    try std.testing.expectEqual(before + 1, written.revision);
    const reread = (try t.call(companion_skills.METHOD_READ, .{ .id = id, .name = "deploy" })).content;
    try std.testing.expectEqualStrings(edit, reread.content);
    try std.testing.expectEqualStrings(written.fingerprint, reread.fingerprint);
    try t.expectFailure("skill_conflict", companion_skills.errorMessage(error.SkillConflict), companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy", .content = edit, .expected_fingerprint = opened.fingerprint });

    const huge = try t.arena().alloc(u8, companion_skills.MAX_FILE_BYTES + 1);
    @memset(huge, 'x');
    try t.expectFailure("skill_too_large", companion_skills.errorMessage(error.SkillTooLarge), companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy", .content = huge });
    for ([_][]const u8{ "no frontmatter", "---\nname: other\ndescription: x\n---\n", "---\nname: deploy\n---\n" }) |bad| {
        try t.expectFailure("skill_content_invalid", null, companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy", .content = bad });
    }
    // Writing never creates, and another companion's skill is not found.
    try t.expectFailure("skill_not_found", companion_skills.errorMessage(error.SkillNotFound), companion_skills.METHOD_WRITE, .{ .id = id, .name = "ghost", .content = "---\nname: ghost\ndescription: x\n---\n" });
    try t.expectFailure("skill_not_found", null, companion_skills.METHOD_READ, .{ .id = otto.id, .name = "deploy" });
    try t.expectFailure("skill_name_invalid", null, companion_skills.METHOD_READ, .{ .id = id, .name = "../deploy" });
    try t.expectFailure("not_found", "companion not found", companion_skills.METHOD_LIST, .{ .id = "cmp_ghost" });
    try t.expectFailure("invalid_params", "id is required", companion_skills.METHOD_LIST, .{ .companion_id = id });
    try t.expectFailure("invalid_params", "name is required", companion_skills.METHOD_READ, .{ .id = id });
    try t.expectFailure("invalid_params", "content is required", companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy" });
    try t.expectFailure("invalid_params", "expected_fingerprint must be a string", companion_skills.METHOD_WRITE, .{ .id = id, .name = "deploy", .content = edit, .expected_fingerprint = 7 });
    try std.testing.expectEqual(written.revision, try t.revision());

    const removed = (try t.call(companion_skills.METHOD_REMOVE, .{ .id = id, .name = "deploy" })).removed;
    try std.testing.expectEqual(written.revision + 1, removed.revision);
    try std.testing.expect(!removed.legacy_remains);
    try t.expectFailure("skill_not_found", null, companion_skills.METHOD_REMOVE, .{ .id = id, .name = "deploy" });
}

test "companion ops: skill tools act only for the companion their token proves" {
    var t: SkillTest = undefined;
    try t.init();
    defer t.deinit();
    const conn = t.store.conn;
    const juniper = try t.add("Juniper");
    const otto = try t.add("Otto");
    const token = try t.token(HOME, juniper.thread_id);
    const otto_token = try t.token(HOME, otto.thread_id);
    const chat_token = try t.token("ws-1", "plain-chat");
    const lookalike = try t.token("ws-1", juniper.thread_id);

    // No proof, a forged one, or an ordinary chat's: refused, ids or not.
    const start = try t.revision();
    const refused = "not_companion_thread";
    for (companion_skills.SELF_METHODS) |method| {
        try t.expectFailure(refused, null, method, .{ .name = "deploy", .thread_id = juniper.thread_id, .id = juniper.id, .companion_id = juniper.id });
        for ([_][]const u8{ "", SkillTest.FORGED, chat_token, lookalike }) |bad| {
            try t.expectFailure(refused, null, method, .{ .caller_token = bad, .name = "deploy", .thread_id = juniper.thread_id });
        }
        // A real token beside somebody else's id is a contradiction.
        try t.expectFailure(refused, null, method, .{ .caller_token = otto_token, .name = "deploy", .thread_id = juniper.thread_id });
        try t.expectFailure(refused, null, method, .{ .caller_token = otto_token, .name = "deploy", .companion_id = juniper.id });
        try t.expectFailure(refused, null, method, .{ .caller_token = otto_token, .name = "deploy", .id = juniper.id });
        try t.expectFailure(refused, null, method, .{ .caller_token = token, .name = "deploy", .workspace_id = "ws-1" });
    }
    try std.testing.expectEqual(start, try t.revision());
    try std.testing.expectEqual(@as(usize, 0), (try t.call(companion_skills.METHOD_LIST, .{ .id = juniper.id })).listing.total);

    // Create, update, remove: files, revision, change row and activity line.
    const created = (try t.call(companion_skills.METHOD_SELF_CREATE, .{ .caller_token = token, .thread_id = juniper.thread_id, .name = "deploy", .description = "Ship it", .instructions = "Step one." })).self_saved;
    try std.testing.expectEqualStrings(juniper.id, created.companion_id);
    const updated = (try t.call(companion_skills.METHOD_SELF_UPDATE, .{ .caller_token = token, .name = "deploy", .content = "---\nname: \"deploy\"\ndescription: \"Ship it\"\n---\n\nStep two.\n" })).self_saved;
    // Another companion's own token never reaches this skill.
    try t.expectFailure("skill_not_found", null, companion_skills.METHOD_SELF_REMOVE, .{ .caller_token = otto_token, .name = "deploy" });
    const removed = (try t.call(companion_skills.METHOD_SELF_REMOVE, .{ .caller_token = token, .name = "deploy" })).self_removed;
    try std.testing.expectEqual(start + 3, try t.revision());

    const expected = [_]struct { id: []const u8, tool: []const u8, op: []const u8, summary: []const u8 }{
        .{ .id = created.change_id.?, .tool = "create_skill", .op = "add", .summary = "Created the skill deploy" },
        .{ .id = updated.change_id.?, .tool = "update_skill", .op = "replace", .summary = "Changed skills/deploy/SKILL.md (+1 −1)" },
        .{ .id = removed.change_id.?, .tool = "remove_skill", .op = "remove", .summary = "Removed the skill deploy" },
    };
    for (expected) |want| {
        const change = (try companion_changes.get(conn, t.arena(), juniper.id, want.id)).?;
        try std.testing.expectEqualStrings(want.tool, change.tool);
        try std.testing.expectEqualStrings("skill", change.target);
        try std.testing.expectEqualStrings(want.op, change.op);
        try std.testing.expectEqualStrings(want.summary, change.summary);
        try std.testing.expectEqualStrings("skills/deploy/SKILL.md", change.detail.?.object.get("file").?.string);
    }
    const events = try companion_log.listActivity(std.testing.io, t.arena(), t.pref, juniper.id, 10, null);
    try std.testing.expectEqual(@as(usize, 3), events.len);

    // The tools answer with the same codes as the client methods.
    _ = try t.call(companion_skills.METHOD_SELF_CREATE, .{ .caller_token = token, .name = "a", .description = "d", .instructions = "i" });
    try t.expectFailure("skill_exists", null, companion_skills.METHOD_SELF_CREATE, .{ .caller_token = token, .name = "a", .description = "d", .instructions = "i" });
    try t.expectFailure("skill_content_invalid", null, companion_skills.METHOD_SELF_CREATE, .{ .caller_token = token, .name = "b", .description = " ", .instructions = "i" });
    try t.expectFailure("skill_content_invalid", null, companion_skills.METHOD_SELF_UPDATE, .{ .caller_token = token, .name = "a", .content = "text" });
    try t.expectFailure("invalid_params", "description is required", companion_skills.METHOD_SELF_CREATE, .{ .caller_token = token, .name = "b" });
    try std.testing.expectEqual(@as(usize, 1), (try t.call(companion_skills.METHOD_LIST, .{ .id = juniper.id })).listing.total);
}
