//! Structured decisions resolved in-place by a waiting ask_user call.
//! All operations run under the store mutex and allocate into a request arena.
const std = @import("std");
const zqlite = @import("zqlite");
const decisions = @import("companion_decisions.zig");
const chat_private = @import("chat_private.zig");
const delegation = @import("companion_delegation.zig");
const companions = @import("companions.zig");
const form = @import("question_form.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const String = []const u8;
const HOME = companions.HOME_WORKSPACE_ID;

pub const Card = struct {
    id: String,
    thread_id: String,
    workspace_id: String,
    turn_id: String,
    title: String,
    status: String,
    questions: Value,
    answers: ?Value = null,
    ask: ?String = null,
    why: ?String = null,
    companion_id: ?String = null,
    companion_name: ?String = null,
    companion_thread_id: ?String = null,
    context_message_id: ?String = null,
    actions: ?[]const String = null,
    // What a list of cards says about each (`card_details.fill`). Absent on the
    // reply to the agent that asks.
    created_at_ms: ?i64 = null,
    updated_at_ms: ?i64 = null,
    /// "companion" | "crew" | "chat": who asks.
    origin: ?String = null,
    /// The chat that waits for the answer. Absent when it is private.
    source: ?Source = null,
    decision_type: ?String = null,
    escalation_reason: ?String = null,
    /// The card itself still counts; only cues and pushes stay silent.
    quiet: ?bool = null,
    /// What "remember for similar decisions" would remember.
    remember: ?RememberOffer = null,
    /// "user" | "companion", once it is resolved.
    decided_by: ?String = null,
};

pub const Source = struct {
    workspace_id: String,
    workspace_label: String,
    thread_id: String,
    title: String,
    /// Of a chat on a paired machine.
    runtime_id: ?String = null,
};

pub const RememberOffer = struct {
    companion_id: String,
    /// "" is this machine.
    runtime_id: String,
    workspace_id: String,
    workspace_label: String,
    decision_type: String,
    label: String,
    preview: String,
};

// Structured decisions use topic_key for the respondent. Never clear the owner
// or change the original target on escalation. Only the wire card is projected.
pub const Route = enum { human, crew, escalated, delegated };

pub const Entry = struct {
    card: Card,
    source_thread: String,
    source_workspace: String,
    route: Route,
    snoozed_until_ms: i64,
    delivery_due_ms: ?i64,
    turn_running: bool = false,
    turn_stopped: bool = false,
    /// A supervised companion saved an answer that Verde doesn't send.
    not_sent: bool = false,
    /// An answer waits for word whether it was received (`HOLD_MS`).
    held: bool = false,
    notify: bool = false,
    dispatch_continuation: bool = false,
    /// How often the companion was asked again to look at an open form.
    reminders: i64 = 0,

    fn human(self: Entry) bool {
        return self.route == .human or self.route == .escalated;
    }
};

// Keep closed history and open forms even after their originating turn finishes
// (e.g. an MCP tool timeout) until answered, dismissed, or retired. Only an
// explicitly aborted/cancelled turn, archived thread/workspace, or cleared crew
// link hides an open form. A companion's own question outlives its conversation:
// its owner is still there to get the answer.
const select =
    \\select d.id,d.thread_id,d.workspace_id,d.turn_id,d.title,d.status,d.question,d.resolution_answer,d.companion_id,
    \\ d.topic_key,d.waiting_on,d.relevance,
    \\ coalesce(nullif(d.source_message_id,''),(select ct.user_message_id from chat_turns ct where ct.turn_id='child-event:question:review:' || d.id)),
    \\ coalesce(d.snoozed_until_ms,0),c.name,c.thread_id,
    \\ case when d.continuation_state='pending' then coalesce(d.continuation_next_retry_at_ms,0) end,
    \\ t.status,exists(select 1 from chat_turns a where a.turn_id='child-event:question:delegate:' || d.id),
    \\ d.status='resolved' and d.continuation_state='not_sent',d.continuation_attempts
    \\from companion_decisions d join chat_turns t on t.turn_id=d.turn_id and t.local_thread_id=d.thread_id and t.workspace_id=d.workspace_id
    \\join workspaces w on w.workspace_id=d.workspace_id join threads h on h.workspace_id=w.id and h.local_thread_id=d.thread_id
    \\left join companions c on c.id=d.companion_id
    \\where d.origin_kind='question' and (d.status in ('resolved','dismissed') or
    \\ (d.status='open' and t.status<>'aborted' and (h.archived=0 or (d.workspace_id='
++ HOME ++
    \\' and c.id is not null)) and w.archived=0
    \\ and not exists(select 1 from chat_turn_recovery r where r.turn_id=t.turn_id and r.cancelled=1)))
;

fn decode(arena: Allocator, bytes: String) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
}

fn decodeAnswers(arena: Allocator, questions: Value, raw: String) !Value {
    if (decode(arena, raw)) |parsed| {
        if (parsed == .array) return parsed;
    } else |_| {}
    // Prose resolution via `resolve_decision` stores plain text.
    const qid: String = if (questions == .array and questions.array.items.len > 0 and questions.array.items[0] == .object)
        if (questions.array.items[0].object.get("id")) |v| (if (v == .string) v.string else "answer") else "answer"
    else
        "answer";
    const encoded = try std.json.Stringify.valueAlloc(arena, .{.{
        .id = qid,
        .selected = @as([]const String, &.{}),
        .text = raw,
    }}, .{});
    return decode(arena, encoded);
}

fn read(conn: zqlite.Conn, arena: Allocator, row: anytype) !?Entry {
    const thread = try arena.dupe(u8, row.text(1));
    const workspace = try arena.dupe(u8, row.text(2));
    const owner = row.text(8);
    // Older rows used an empty owner to indicate human delivery. Never infer
    // explicit escalation for these when the target is a crew thread.
    const route = std.meta.stringToEnum(Route, row.text(9)) orelse if (owner.len > 0) Route.crew else Route.human;
    const crew = !std.mem.eql(u8, workspace, HOME) and owner.len > 0;
    const open = std.mem.eql(u8, row.text(5), "open");
    if (owner.len > 0) {
        const current = row.nullableText(15) orelse return null;
        if (crew) {
            const parent = (try crewOwner(conn, arena, workspace, thread)) orelse return null;
            if (!std.mem.eql(u8, owner, parent.id)) return null;
        } else if (current.len == 0) return null;
    } else if (open and row.text(9).len == 0 and try hasLink(conn, workspace, thread)) return null;

    const questions = try decode(arena, row.text(6));
    const ask = if (row.text(10).len > 0) try arena.dupe(u8, row.text(10)) else questions.array.items[0].object.get("question").?.string;
    // A companion may rewrite the user-facing prompt without changing option
    // ids or the validation contract of the waiting tool.
    if (crew and questions.array.items.len == 1 and row.text(10).len > 0)
        try questions.array.items[0].object.put(arena, "question", .{ .string = ask });
    const companion_thread = if (row.nullableText(15)) |id| try arena.dupe(u8, id) else null;
    const turn_status = row.text(17);
    const turn_running = std.mem.eql(u8, turn_status, "running") or std.mem.eql(u8, turn_status, "waiting_approval");
    var card: Card = .{
        .id = try arena.dupe(u8, row.text(0)),
        .thread_id = companion_thread orelse thread,
        .workspace_id = if (companion_thread != null) HOME else workspace,
        .turn_id = try arena.dupe(u8, row.text(3)),
        .title = try arena.dupe(u8, row.text(4)),
        .status = try arena.dupe(u8, row.text(5)),
        .questions = questions,
        .answers = if (row.nullableText(7)) |bytes| try decodeAnswers(arena, questions, bytes) else null,
        .ask = ask,
        .why = if (row.text(11).len > 0) try arena.dupe(u8, row.text(11)) else "Your answer is needed to continue this task.",
        .companion_id = if (owner.len > 0) try arena.dupe(u8, owner) else null,
        .companion_name = if (row.nullableText(14)) |name| try arena.dupe(u8, name) else null,
        .companion_thread_id = companion_thread,
        .context_message_id = if (row.nullableText(12)) |id| try arena.dupe(u8, id) else null,
    };
    if (open and (route == .human or route == .escalated))
        // A companion that was asked to decide and gave it back isn't asked again.
        card.actions = if (companion_thread != null and row.int(18) == 0) &.{ "snooze", "dismiss", "delegate" } else &.{ "snooze", "dismiss" };
    return .{
        .card = card,
        .source_thread = thread,
        .source_workspace = workspace,
        .route = route,
        .snoozed_until_ms = row.int(13),
        .delivery_due_ms = row.nullableInt(16),
        .turn_running = turn_running,
        .turn_stopped = std.mem.eql(u8, turn_status, "aborted"),
        .not_sent = row.int(19) != 0,
        .reminders = if (open) row.int(20) else 0,
    };
}

pub fn list(conn: zqlite.Conn, arena: Allocator, thread: ?String) ![]Card {
    const now = @import("platform_runtime").unixTimestampMs();
    var rows = if (thread) |id|
        try conn.rows(select ++ " and coalesce(c.thread_id,d.thread_id)=? and d.status in ('open','resolved') order by d.rowid", .{id})
    else
        try conn.rows(select ++ " and d.status='open' order by d.rowid desc", .{});
    defer rows.deinit();
    var cards: std.ArrayList(Card) = .empty;
    while (rows.next()) |row| {
        const entry = (try read(conn, arena, row)) orelse continue;
        // What was settled in an older conversation is history of that one.
        const elsewhere = std.mem.eql(u8, entry.source_workspace, HOME) and !std.mem.eql(u8, entry.source_thread, entry.card.thread_id);
        if (elsewhere and !std.mem.eql(u8, entry.card.status, "open")) continue;
        if (entry.human() and entry.snoozed_until_ms <= now) try cards.append(arena, entry.card);
    }
    if (rows.err) |err| return err;
    return cards.items;
}

fn find(conn: zqlite.Conn, arena: Allocator, id: String) !Entry {
    var row = (try conn.row(select ++ " and d.id=?", .{id})) orelse return error.ResourceNotFound;
    defer row.deinit();
    return (try read(conn, arena, row)) orelse error.ResourceNotFound;
}

/// Recheck a queued notification immediately before sealed delivery.
pub fn needsHuman(conn: zqlite.Conn, arena: Allocator, id: String, now: i64) !bool {
    const entry = find(conn, arena, id) catch |err| switch (err) {
        error.ResourceNotFound => return false,
        else => return err,
    };
    return entry.human() and entry.snoozed_until_ms <= now and std.mem.eql(u8, entry.card.status, "open");
}

pub fn required(params: Value, key: String) !String {
    const v = params.object.get(key) orelse return error.InvalidParams;
    if (v != .string or v.string.len == 0) return error.InvalidParams;
    return v.string;
}

pub fn text(params: Value, key: String, limit: usize) !?String {
    if ((params.object.get(key) orelse .null) == .null) return null;
    const value = std.mem.trim(u8, try required(params, key), &std.ascii.whitespace);
    if (value.len == 0 or value.len > limit or std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return error.InvalidParams;
    return value;
}

pub fn get(conn: zqlite.Conn, arena: Allocator, params: Value, now: i64) !Entry {
    var entry = try find(conn, arena, try required(params, "id"));
    if (!std.mem.eql(u8, entry.source_thread, try required(params, "thread_id")) or
        !std.mem.eql(u8, entry.card.turn_id, try required(params, "turn_id"))) return error.ResourceNotFound;
    // Stop an orphaned MCP ask_user poll once its originating turn is no longer
    // active, while keeping the open decision visible for the user to answer.
    if (std.mem.eql(u8, entry.card.status, "open") and !entry.turn_running) return error.ResourceNotFound;
    // The tool that asks says afterwards whether its agent got the answer
    // (`received`, `release`). Until then the end of the turn leaves it alone.
    // An older tool only reads, and has the answer with that.
    const hold = params.object.get("hold") orelse Value{ .bool = false };
    if (hold != .bool) return error.InvalidParams;
    if (hold.bool) {
        if (std.mem.eql(u8, entry.card.status, "resolved") and entry.turn_running) {
            try conn.exec(
                \\update companion_decisions set continuation_state='held',continuation_next_retry_at_ms=?
                \\where id=? and status='resolved' and continuation_state in ('none','held') and continuation_dispatched_at_ms is null
            , .{ now + HOLD_MS, entry.card.id });
            entry.held = true;
        }
    } else try markRead(conn, &entry, now, false);
    // A directly asking companion is already waiting in this call. Returning
    // delegation to that same turn avoids waiting for a second idle turn.
    if (entry.route == .delegated and entry.card.answers == null and std.mem.eql(u8, entry.source_workspace, HOME)) entry.card.status = "delegated";
    return entry;
}

/// The agent has the answer: no message brings it again. A dismissal counts
/// once too, or the same question asked again later in the turn would be
/// answered by the old card instead of the person. `planned`: also what is
/// waiting to go out as a message.
fn markRead(conn: zqlite.Conn, entry: *const Entry, now: i64, planned: bool) !void {
    try conn.exec(
        \\update companion_decisions set continuation_state='dispatched',continuation_dispatched_at_ms=?,continuation_turn_id=turn_id,continuation_next_retry_at_ms=null
        \\where id=? and status='resolved' and (continuation_state='held' or (?=1 and continuation_state='none') or (?=1 and continuation_state='pending')) and continuation_dispatched_at_ms is null
    , .{ now, entry.card.id, @as(i64, @intFromBool(entry.turn_running)), @as(i64, @intFromBool(planned)) });
    try conn.exec("update companion_decisions set continuation_dispatched_at_ms=? where id=? and status='dismissed' and continuation_dispatched_at_ms is null", .{ now, entry.card.id });
}

/// How long an answer waits for word from the tool that holds it. Longer than
/// that tool tries to send word, so silence means that it is gone.
const HOLD_MS = 2 * std.time.ms_per_min;

fn findForTool(conn: zqlite.Conn, arena: Allocator, params: Value) !Entry {
    const entry = try find(conn, arena, try required(params, "id"));
    if (!std.mem.eql(u8, entry.source_thread, try required(params, "thread_id")) or
        !std.mem.eql(u8, entry.card.turn_id, try required(params, "turn_id"))) return error.ResourceNotFound;
    return entry;
}

/// The reply with the answer reached an agent that was still there.
pub fn received(conn: zqlite.Conn, arena: Allocator, params: Value, now: i64) !Entry {
    const entry = try findForTool(conn, arena, params);
    // Also when a message with it is planned already but hasn't gone out: that
    // happens when the word comes late, or when another call handed it back.
    try markRead(conn, &entry, now, true);
    return entry;
}

/// Hands back an answer whose agent had already gone. `deliver` when it must now
/// go out as a message, because the turn is over; before that, the end of the
/// turn sees to it (promoteUnclaimedResolvedForTurn). Neither happens in a turn
/// the person stopped.
pub fn release(conn: zqlite.Conn, arena: Allocator, params: Value, now: i64) !struct { entry: Entry, deliver: bool } {
    const entry = try findForTool(conn, arena, params);
    try conn.exec("update companion_decisions set continuation_state='none',continuation_next_retry_at_ms=null where id=? and status='resolved' and continuation_state='held'", .{entry.card.id});
    const freed = conn.changes() == 1;
    const over = !entry.turn_running and !entry.turn_stopped;
    return .{ .entry = entry, .deliver = freed and over and try promoteUnclaimedResolvedForTurn(conn, entry.card.turn_id, now) };
}

/// Hands back what tools held that ended without a word, with the daemon or
/// their agent.
pub fn releaseExpired(conn: zqlite.Conn, now: i64) !void {
    try conn.exec(
        \\update companion_decisions set continuation_key='decision:' || id,continuation_state='pending',continuation_attempts=0,
        \\ continuation_last_error=null,continuation_next_retry_at_ms=?1,updated_at_ms=?1
        \\where origin_kind='question' and status='resolved' and continuation_state='held' and continuation_next_retry_at_ms<=?1
        \\ and coalesce((select status from chat_turns t where t.turn_id=companion_decisions.turn_id),'aborted') not in ('running','waiting_approval','aborted')
    , .{now});
    try conn.exec("update companion_decisions set continuation_state='none',continuation_next_retry_at_ms=null where status='resolved' and continuation_state='held' and continuation_next_retry_at_ms<=?", .{now});
}

fn hasLink(conn: zqlite.Conn, workspace: String, thread: String) !bool {
    var row = (try conn.row("select 1 from chat_links where workspace_id=? and local_thread_id=? limit 1", .{ workspace, thread })) orelse return false;
    row.deinit();
    return true;
}

const Owner = struct { id: String, thread_id: String };

/// Follow visible delegation across workspaces. Fail closed when ownership
/// is ambiguous rather than forwarding a private crew form to a human.
pub fn crewOwner(conn: zqlite.Conn, arena: Allocator, workspace: String, thread: String) !?Owner {
    return resolveOwner(conn, arena, workspace, thread) catch |err| switch (err) {
        error.InvalidState => null,
        else => return err,
    };
}

/// `error.InvalidState` when more than one companion could be meant.
pub fn resolveOwner(conn: zqlite.Conn, arena: Allocator, workspace: String, thread: String) !?Owner {
    if (std.mem.eql(u8, workspace, HOME)) return null;
    var row = (try conn.row(
        \\with recursive ancestors(ws,id) as (
        \\  select ?1,?2
        \\  union select coalesce(l.parent_workspace_id,l.workspace_id),l.parent_thread_id
        \\  from chat_links l join ancestors a on l.workspace_id=a.ws and l.local_thread_id=a.id
        \\  where l.hidden=0 and a.ws<>?3
        \\)
        \\select min(c.id),min(c.thread_id),count(*) from ancestors a join companions c on c.thread_id=a.id
        \\where a.ws=?3 having count(*)>0
    , .{ workspace, thread, HOME })) orelse return null;
    defer row.deinit();
    if (row.int(2) != 1) return error.InvalidState;
    return .{ .id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) };
}

pub const Created = struct {
    entry: Entry,
    inserted: bool,
    companion_thread: ?String = null,
};

/// A question as its agent worded it.
const Asked = struct {
    thread: String,
    turn: String,
    workspace: String,
    title: String,
    ask: String,
    why: String,
    /// The normalized form.
    encoded: String,
    key: String,

    fn read(conn: zqlite.Conn, arena: Allocator, params: Value) !Asked {
        const thread = try required(params, "thread_id");
        const turn = try required(params, "turn_id");
        const title = try text(params, "title", decisions.MAX_TITLE_BYTES) orelse return error.InvalidParams;
        const ask = try text(params, "ask", decisions.MAX_QUESTION_BYTES) orelse "";
        const why = try text(params, "why", decisions.MAX_QUESTION_BYTES) orelse "";
        const workspace = blk: {
            var row = (try conn.row("select workspace_id from chat_turns where turn_id=? and local_thread_id=? and status='running'", .{ turn, thread })) orelse return error.ResourceNotFound;
            defer row.deinit();
            break :blk try arena.dupe(u8, row.text(0));
        };
        return .{
            .thread = thread,
            .turn = turn,
            .workspace = workspace,
            .title = title,
            .ask = ask,
            .why = why,
            .encoded = try std.json.Stringify.valueAlloc(arena, try form.normalize(arena, params), .{}),
            .key = try askKeyAlloc(arena, title, ask, why),
        };
    }

    /// The same question is the same card: the tool asks again when it never got
    /// an answer to its first request, and an agent when its call was cut off.
    /// An answer that arrived in between still waits to be read (see `get`).
    /// Title, ask and why belong to it: "Go on?" about another step must not get
    /// the yes that was meant for this one. Only a companion that passes a
    /// question on puts these into words of its own.
    fn inThisTurn(self: Asked, conn: zqlite.Conn, arena: Allocator) !?Entry {
        var row = (try conn.row(select ++
            \\ and d.thread_id=? and d.turn_id=? and d.question=?
            \\ and (d.topic_key='escalated' or (d.title=? and d.waiting_on=? and d.relevance=?))
            \\ and (d.status='open' or (d.continuation_dispatched_at_ms is null
            \\ and (d.status='dismissed' or d.continuation_state in ('none','held')))) order by d.rowid desc limit 1
        , .{ self.thread, self.turn, self.encoded, self.title, self.ask, self.why })) orelse return null;
        defer row.deinit();
        return (try chat_questions.read(conn, arena, row)) orelse error.ResourceNotFound;
    }

    /// The same question from an earlier turn that nobody has settled yet. An
    /// answer is never taken over: it was given to what was going on then.
    fn stillOpen(self: Asked, conn: zqlite.Conn, arena: Allocator) !?Entry {
        var row = (try conn.row(select ++
            \\ and d.thread_id=? and d.workspace_id=? and d.turn_id<>? and d.status='open' and d.question=?
            \\ and (d.ask_key=? or (d.ask_key='' and d.topic_key not in ('escalated','delegated') and d.title=? and d.waiting_on=? and d.relevance=?))
            \\ order by d.rowid desc limit 1
        , .{ self.thread, self.workspace, self.turn, self.encoded, self.key, self.title, self.ask, self.why })) orelse return null;
        defer row.deinit();
        return try chat_questions.read(conn, arena, row);
    }
};

const chat_questions = @This();

/// Tells two questions with the same form apart. The words themselves can't:
/// a companion that passes one on replaces them.
fn askKeyAlloc(arena: Allocator, title: String, ask: String, why: String) !String {
    var hasher = std.hash.Wyhash.init(0);
    for ([_]String{ title, ask, why }) |part| {
        hasher.update(part);
        hasher.update("\x00");
    }
    return std.fmt.allocPrint(arena, "{x:0>16}", .{hasher.final()});
}

/// Whether `create` with these params would find a card instead of adding one.
pub fn isAsked(conn: zqlite.Conn, arena: Allocator, params: Value) !bool {
    const asked = try Asked.read(conn, arena, params);
    return try asked.inThisTurn(conn, arena) != null or try asked.stillOpen(conn, arena) != null;
}

/// What became of the same question from the same chat before, for `judge`.
pub fn decidedBefore(conn: zqlite.Conn, arena: Allocator, companion_id: String, params: Value) !?delegation.Earlier {
    const asked = try Asked.read(conn, arena, params);
    return earlier(conn, arena, companion_id, asked.workspace, asked.thread, asked.encoded, asked.key, "");
}

/// The same for a crew form that its companion wants to pass on.
pub fn cardDecidedBefore(conn: zqlite.Conn, arena: Allocator, companion_id: String, id: String) !?delegation.Earlier {
    var row = (try conn.row("select workspace_id,thread_id,question,ask_key from companion_decisions where id=? and origin_kind='question'", .{id})) orelse return null;
    defer row.deinit();
    return earlier(conn, arena, companion_id, row.text(0), row.text(1), row.text(2), row.text(3), id);
}

fn earlier(conn: zqlite.Conn, arena: Allocator, companion_id: String, workspace: String, thread: String, question: String, key: String, except: String) !?delegation.Earlier {
    if (key.len == 0) return null;
    var row = (try conn.row(
        \\select id,case when status='resolved' then resolution_answer end from companion_decisions
        \\where origin_kind='question' and companion_id=? and workspace_id=? and thread_id=? and question=? and ask_key=? and id<>?
        \\ and (status='resolved' or (status='open' and topic_key='delegated')) order by rowid desc limit 1
    , .{ companion_id, workspace, thread, question, key, except })) orelse return null;
    defer row.deinit();
    const answered = row.nullableText(1);
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .answer = if (answered) |raw| (try decisions.formatQuestionAnswersAlloc(arena, question, raw)) orelse try arena.dupe(u8, raw) else null,
    };
}

/// Keeps what the companion said about the card it made or passed on.
pub fn noteClaim(conn: zqlite.Conn, id: String, claim: delegation.Claim, reason: String) !void {
    try conn.exec(
        "update companion_decisions set decision_type=?,escalation_reason=?,escalation_rule_id=?,about_runtime_id=?,about_workspace_id=? where id=?",
        .{ claim.decision_type, reason, if (claim.rule_id.len > 0) claim.rule_id else null, claim.about_runtime_id, claim.about_workspace_id, id },
    );
}

pub fn create(conn: zqlite.Conn, arena: Allocator, params: Value, now: i64) !Created {
    const asked = try Asked.read(conn, arena, params);
    const thread, const turn, const workspace = .{ asked.thread, asked.turn, asked.workspace };
    if (try asked.inThisTurn(conn, arena)) |entry| return .{ .entry = entry, .inserted = false };
    if (try asked.stillOpen(conn, arena)) |entry| {
        try conn.exec("update companion_decisions set turn_id=?,updated_at_ms=? where id=? and status='open'", .{ turn, now, entry.card.id });
        return .{ .entry = try find(conn, arena, entry.card.id), .inserted = false };
    }
    const linked = try resolveOwner(conn, arena, workspace, thread);
    // A link is not ownership: a private chat asks the person instead.
    const shut_out = if (linked) |parent|
        !chat_private.mayBeTold(conn, arena, .{ .chat = .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = parent.thread_id } }, .{ .workspace_id = workspace, .thread_id = thread })
    else
        false;
    const owner = if (shut_out) null else linked;
    const direct = try companions.idForThread(conn, arena, workspace, thread);
    if (owner == null and direct == null and !shut_out and try hasLink(conn, workspace, thread)) {
        // A detached delegated task cannot implicitly become a human request.
        // A distinct error lets the caller tell the agent to report upward.
        if (try conn.row("select 1 from chat_tasks where task_id=?", .{turn})) |row| {
            row.deinit();
            return error.DelegatedTaskWithoutOwner;
        }
    }
    const id = try decisions.mintId(arena);
    const route: Route = if (owner != null) .crew else .human;
    try conn.exec(
        \\insert into companion_decisions(id,companion_id,origin_kind,title,question,workspace_id,thread_id,turn_id,blocking,created_at_ms,updated_at_ms,
        \\ topic_key,waiting_on,relevance,continuation_state,ask_key,source_message_id)
        \\values (?,?,'question',?,?,?,?,?,1,?,?,?,?,?,?,?,(select user_message_id from chat_turns where turn_id=? and ?='human'))
    , .{ id, if (owner) |parent| parent.id else direct orelse "", asked.title, asked.encoded, workspace, thread, turn, now, now, @tagName(route), asked.ask, asked.why, if (owner != null) "pending" else "none", asked.key, turn, @tagName(route) });
    return .{ .entry = try find(conn, arena, id), .inserted = true, .companion_thread = if (owner) |parent| parent.thread_id else null };
}

/// Who has to answer a form that is still open.
pub fn openRoute(conn: zqlite.Conn, arena: Allocator, params: Value) !?Route {
    const entry = try find(conn, arena, try required(params, "id"));
    return if (std.mem.eql(u8, entry.card.status, "open")) entry.route else null;
}

/// The card a companion wants to pass on, if it may. Otherwise `answer` says
/// what is wrong.
pub fn escalating(conn: zqlite.Conn, arena: Allocator, params: Value, caller: String, now: i64) !?Entry {
    const wants = params.object.get("escalate") orelse return null;
    if (wants != .bool or !wants.bool) return null;
    for ([_]String{ "answers", "action" }) |name| if ((params.object.get(name) orelse .null) != .null) return null;
    const entry = try find(conn, arena, try required(params, "id"));
    if (entry.human() or !std.mem.eql(u8, entry.card.companion_id orelse return null, caller)) return null;
    if (!std.mem.eql(u8, entry.card.status, "open") or entry.snoozed_until_ms > now) return null;
    const returned = entry.route == .delegated and @import("action_gate.zig").isHeld(params);
    return if (entry.route == .crew or returned) entry else null;
}

/// A deferred wake stays private. A paced MCP poll can retry admission after
/// the owning companion becomes available, with the same delivery identity.
pub fn claimDelivery(conn: zqlite.Conn, entry: Entry, now: i64) !bool {
    if (entry.human() or entry.card.answers != null or (entry.delivery_due_ms orelse return false) > now) return false;
    try conn.exec(
        \\update companion_decisions set continuation_next_retry_at_ms=? where id=? and status='open'
        \\and topic_key=? and continuation_state='pending' and coalesce(continuation_next_retry_at_ms,0)<=?
    , .{ now + 30_000, entry.card.id, @tagName(entry.route), now });
    return conn.changes() == 1;
}

pub fn finishDelivery(conn: zqlite.Conn, entry: Entry, turn_id: ?String, now: i64) !void {
    if (turn_id) |turn| {
        try conn.exec(
            \\update companion_decisions set continuation_state='dispatched',continuation_next_retry_at_ms=null,
            \\source_message_id=coalesce(nullif(source_message_id,''),(select user_message_id from chat_turns where turn_id=?),'turn:' || ? || ':user')
            \\where id=? and topic_key=? and continuation_state='pending'
        , .{ turn, turn, entry.card.id, @tagName(entry.route) });
    } else {
        try conn.exec("update companion_decisions set continuation_next_retry_at_ms=? where id=? and topic_key=? and continuation_state='pending'", .{ now + 5_000, entry.card.id, @tagName(entry.route) });
    }
}

/// An older form's chat has long gone on without it.
const REMIND_WITHIN_MS = std.time.ms_per_day;
const REVIEW_TURN = "child-event:question:review:";

/// The companion's turn that looks at a crew form. `again` for the one reminder.
pub fn reviewTurnIdAlloc(arena: Allocator, id: String, again: bool) !String {
    return std.fmt.allocPrint(arena, REVIEW_TURN ++ "{s}{s}", .{ id, if (again) ":2" else "" });
}

/// Crew forms whose companion looked and then neither answered nor asked the
/// user. It is asked once more; after that the form stays with it, since its
/// text is the crew's and not for the user. Returns the ones that nobody looks
/// at any more; `again` says that a delivery is due. Nobody is reminded after
/// the user stopped the turn.
pub fn stalledReviews(conn: zqlite.Conn, arena: Allocator, now: i64, again: *bool) ![]const String {
    const Ended = struct { id: String, reminders: i64, stopped: bool };
    var ended: std.ArrayList(Ended) = .empty;
    {
        var rows = try conn.rows(
            \\select d.id,d.continuation_attempts,t.status='aborted' from companion_decisions d
            \\join chat_turns t on t.turn_id='child-event:question:review:' || d.id || case when d.continuation_attempts>0 then ':2' else '' end
            \\where d.origin_kind='question' and d.status='open' and d.topic_key='crew' and d.continuation_state='dispatched'
            \\ and t.status not in ('running','waiting_approval') and d.created_at_ms>?
        , .{now - REMIND_WITHIN_MS});
        defer rows.deinit();
        while (rows.next()) |row| try ended.append(arena, .{ .id = try arena.dupe(u8, row.text(0)), .reminders = row.int(1), .stopped = row.int(2) != 0 });
        if (rows.err) |err| return err;
    }
    var gone: std.ArrayList(String) = .empty;
    for (ended.items) |one| {
        if (one.reminders == 0 and !one.stopped) {
            try conn.exec("update companion_decisions set continuation_state='pending',continuation_attempts=1,continuation_next_retry_at_ms=? where id=?", .{ now, one.id });
            again.* = true;
        } else {
            try conn.exec("update companion_decisions set continuation_state='none',continuation_next_retry_at_ms=null where id=?", .{one.id});
            try gone.append(arena, one.id);
        }
    }
    return gone.items;
}

pub fn listDuePendingDeliveries(conn: zqlite.Conn, arena: Allocator, now: i64, limit: usize) ![]Entry {
    var rows = try conn.rows(
        select ++ " and d.status='open' and d.continuation_state='pending' and coalesce(d.continuation_next_retry_at_ms,0)<=? order by coalesce(d.continuation_next_retry_at_ms,0) asc, d.rowid asc limit ?",
        .{ now, if (limit == 0) @as(i64, -1) else @as(i64, @intCast(limit)) },
    );
    defer rows.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    while (rows.next()) |row| {
        const entry = (try read(conn, arena, row)) orelse continue;
        if (!entry.human() and entry.card.answers == null) try entries.append(arena, entry);
    }
    if (rows.err) |err| return err;
    return entries.items;
}

/// If a turn finishes after a question was resolved while it was running, but
/// the waiting ask_user tool never read the answer (e.g. MCP client timed out
/// right before the user clicked Submit), queue a durable continuation.
pub fn promoteUnclaimedResolvedForTurn(conn: zqlite.Conn, turn_id: String, now: i64) !bool {
    try conn.exec(
        \\update companion_decisions
        \\set continuation_key='decision:' || id,
        \\    continuation_state='pending',
        \\    continuation_attempts=0,
        \\    continuation_last_error=null,
        \\    continuation_next_retry_at_ms=?,
        \\    updated_at_ms=?
        \\where origin_kind='question' and turn_id=? and status='resolved'
        \\  and continuation_state='none' and continuation_dispatched_at_ms is null
    , .{ now, now, turn_id });
    return conn.changes() > 0;
}

pub fn answer(conn: zqlite.Conn, arena: Allocator, params: Value, caller: ?String, now: i64) !Entry {
    const entry = try find(conn, arena, try required(params, "id"));
    const card = entry.card;
    if (caller) |id| {
        if (entry.human() or !std.mem.eql(u8, card.companion_id orelse return error.AccessDenied, id)) return error.AccessDenied;
    } else if (!entry.human()) return error.AccessDenied;
    if (entry.snoozed_until_ms > now or std.mem.eql(u8, card.status, "dismissed")) return error.InvalidState;
    const escalate = params.object.get("escalate") orelse Value{ .bool = false };
    if (escalate != .bool) return error.InvalidParams;
    const answers = params.object.get("answers") orelse Value.null;
    const action = try text(params, "action", 16);
    if (escalate.bool) {
        // What the user left to a supervised companion goes back when it may not
        // answer it itself.
        const returned = entry.route == .delegated and @import("action_gate.zig").isHeld(params);
        if (caller == null or answers != .null or action != null or (entry.route != .crew and !returned)) return error.InvalidParams;
        const title = try text(params, "title", decisions.MAX_TITLE_BYTES) orelse card.title;
        const ask = try text(params, "ask", decisions.MAX_QUESTION_BYTES) orelse card.ask.?;
        const why = try text(params, "why", decisions.MAX_QUESTION_BYTES) orelse card.why.?;
        try conn.exec(
            \\update companion_decisions set topic_key='escalated',delegated_at_ms=null,title=?,waiting_on=?,relevance=?,updated_at_ms=?,continuation_state='none',
            \\source_message_id=coalesce(nullif(source_message_id,''),(select user_message_id from chat_turns where turn_id='child-event:question:review:' || id),'turn:child-event:question:review:' || id || ':user')
            \\where id=? and status='open' and companion_id=?
        , .{ title, ask, why, now, card.id, caller.? });
        if (conn.changes() != 1) return error.InvalidState;
        var result = try find(conn, arena, card.id);
        result.notify = true;
        return result;
    }
    if (action) |name| {
        if (caller != null or (answers != .null and (answers != .array or answers.array.items.len != 0))) return error.InvalidParams;
        const allowed = card.actions orelse return error.InvalidState;
        for (allowed) |candidate| {
            if (std.mem.eql(u8, candidate, name)) break;
        } else return error.InvalidParams;
        const status: String = if (std.mem.eql(u8, name, "snooze")) blk: {
            try conn.exec("update companion_decisions set snoozed_until_ms=?,updated_at_ms=? where id=? and status='open'", .{ now + decisions.DEFAULT_SNOOZE_MS, now, card.id });
            break :blk "snoozed";
        } else if (std.mem.eql(u8, name, "dismiss")) blk: {
            try conn.exec("update companion_decisions set status='dismissed',resolved_at_ms=?,updated_at_ms=? where id=? and status='open'", .{ now, now, card.id });
            break :blk "dismissed";
        } else blk: {
            const direct_running = entry.turn_running and std.mem.eql(u8, entry.source_workspace, HOME);
            try conn.exec(
                \\update companion_decisions set topic_key='delegated',delegated_at_ms=?,updated_at_ms=?,
                \\ continuation_state=?,continuation_next_retry_at_ms=null
                \\where id=? and status='open' and companion_id<>''
            , .{ now, now, if (direct_running) "none" else "pending", card.id });
            break :blk "delegated";
        };
        if (conn.changes() != 1) return error.InvalidState;
        // Only the action response carries the transient status. The original
        // tool remains open through snoozing or a handoff to the companion.
        var result = try find(conn, arena, card.id);
        result.card.status = status;
        result.card.actions = null;
        return result;
    }
    try form.validateAnswers(arena, card.questions, answers);
    for (answers.array.items) |*item| {
        if (!item.object.contains("selected")) try item.object.put(arena, "selected", .{ .array = .init(arena) });
    }
    const encoded = try std.json.Stringify.valueAlloc(arena, answers, .{});
    // The user's answer takes the place of one that wasn't sent.
    const takes_over = caller == null and entry.not_sent;
    if (card.answers) |previous| if (!takes_over) {
        if (std.mem.eql(u8, encoded, try std.json.Stringify.valueAlloc(arena, previous, .{}))) return entry;
        return error.InvalidState;
    };
    const direct_companion_caller = caller != null and std.mem.eql(u8, entry.source_workspace, HOME);
    const need_continuation = !entry.turn_running and !direct_companion_caller;
    if (need_continuation) {
        const continuation_key = try std.fmt.allocPrint(arena, "decision:{s}", .{card.id});
        try conn.exec(
            \\update companion_decisions set status='resolved',resolution_answer=?,resolved_at_ms=?,updated_at_ms=?,
            \\ snoozed_until_ms=null,continuation_key=?,continuation_state='pending',continuation_attempts=0,
            \\ continuation_last_error=null,continuation_next_retry_at_ms=?
            \\where id=? and (status='open' or ?)
        , .{ encoded, now, now, continuation_key, now, card.id, @as(i64, @intFromBool(takes_over)) });
    } else if (direct_companion_caller) {
        try conn.exec(
            \\update companion_decisions set status='resolved',resolution_answer=?,resolved_at_ms=?,updated_at_ms=?,
            \\ snoozed_until_ms=null,continuation_state='dispatched',continuation_dispatched_at_ms=?
            \\where id=? and status='open'
        , .{ encoded, now, now, now, card.id });
    } else {
        try conn.exec(
            \\update companion_decisions set status='resolved',resolution_answer=?,resolved_at_ms=?,updated_at_ms=?,
            \\ snoozed_until_ms=null,continuation_state='none'
            \\where id=? and (status='open' or ?)
        , .{ encoded, now, now, card.id, @as(i64, @intFromBool(takes_over)) });
    }
    if (conn.changes() != 1) return error.InvalidState;
    var result = try find(conn, arena, card.id);
    result.dispatch_continuation = need_continuation;
    return result;
}
