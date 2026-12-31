//! Checks a companion's question before it reaches the user, and logs what
//! became of it. `companion_delegation.judge` holds the rules; this gathers
//! what they need. Only what a companion asks in its own name comes here: its
//! `ask_user`, a crew form it passes on, and a recorded decision. Approvals and
//! what it asks for itself (a workspace, a routine, more autonomy) never do.
//! Caller holds the store mutex.
const std = @import("std");
const zqlite = @import("zqlite");
const companions = @import("companions.zig");
const delegation = @import("companion_delegation.zig");
const questions = @import("chat_questions.zig");
const decisions = @import("companion_decisions.zig");
const card_details = @import("card_details.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const HOME = companions.HOME_WORKSPACE_ID;
const eq = std.mem.eql;

pub const Refused = struct { code: []const u8, message: []const u8 };

pub const Outcome = union(enum) {
    /// With the reason to keep on the card.
    allowed: []const u8,
    refused: Refused,
};

const Ask = struct {
    companion: companions.Companion,
    claim: delegation.Claim,
    held: bool,
    /// The chat that waits.
    runtime_id: []const u8 = "",
    workspace_id: []const u8 = HOME,
    thread_id: ?[]const u8 = null,
    decision_id: ?[]const u8 = null,
    title: []const u8,
    earlier: ?delegation.Earlier = null,
};

fn scopeOf(ask: Ask) delegation.Scope {
    const named = ask.claim.about_workspace_id.len > 0;
    return .{
        .companion_id = ask.companion.id,
        .runtime_id = if (named) ask.claim.about_runtime_id else ask.runtime_id,
        .workspace_id = if (named) ask.claim.about_workspace_id else if (eq(u8, ask.workspace_id, HOME)) "" else ask.workspace_id,
        .decision_type = ask.claim.decision_type,
    };
}

fn check(conn: zqlite.Conn, a: Allocator, ask: Ask, now: i64) !Outcome {
    const where = scopeOf(ask);
    const rule_applies = ask.claim.rule_id.len > 0 and for (try card_details.rulesFor(conn, a, ask.companion.id, where, ask.runtime_id, ask.workspace_id, ask.thread_id)) |rule| {
        if (eq(u8, rule.id, ask.claim.rule_id)) break true;
    } else false;
    const preference = try delegation.matching(conn, a, where);
    const verdict = delegation.judge(.{
        .supervised = ask.held,
        .setup_pending = eq(u8, ask.companion.setup_state, "pending"),
        .contract = ask.claim.contract,
        .autonomy = ask.companion.autonomy,
        .reason = ask.claim.reason,
        .evidence = ask.claim.evidence,
        .what_changed = ask.claim.what_changed,
        .rule_applies = rule_applies,
        .decided_before = ask.earlier != null,
        .preference = preference != null,
    });
    const refusal = switch (verdict) {
        .allow => |reason| return .{ .allowed = reason },
        .refuse => |refusal| refusal,
    };
    delegation.note(conn, a, .{
        .companion_id = ask.companion.id,
        .event = .escalation_refused,
        .runtime_id = where.runtime_id,
        .workspace_id = if (where.workspace_id.len > 0) where.workspace_id else HOME,
        .decision_type = where.decision_type,
        .delegation_id = if (preference) |one| one.id else null,
        .decision_id = ask.decision_id,
        .title = ask.title,
        .summary = if (ask.claim.evidence.len > 0) ask.claim.evidence else ask.claim.summary,
        .reason = @tagName(refusal),
        .source_thread_id = if (ask.runtime_id.len == 0 and (where.workspace_id.len == 0 or eq(u8, where.workspace_id, ask.workspace_id))) ask.thread_id else null,
    }, now);
    return .{ .refused = .{ .code = @tagName(refusal), .message = try delegation.refusalAlloc(a, refusal, ask.companion.autonomy, ask.earlier) } };
}

/// `chat.question.create`. Null when it isn't a companion's own question, or
/// when it is on a card already.
pub fn checkQuestion(conn: zqlite.Conn, a: Allocator, params: Value, claim: delegation.Claim, held: bool, now: i64) !?Outcome {
    const thread = try questions.required(params, "thread_id");
    const companion = (try companions.findByThread(conn, a, HOME, thread)) orelse return null;
    if (try questions.isAsked(conn, a, params)) return null;
    return try check(conn, a, .{
        .companion = companion,
        .claim = claim,
        .held = held,
        .thread_id = thread,
        .title = try questions.required(params, "title"),
        .earlier = try questions.decidedBefore(conn, a, companion.id, params),
    }, now);
}

/// `chat.question.answer` with `escalate`, for a crew form the companion holds.
pub fn checkCard(conn: zqlite.Conn, a: Allocator, entry: questions.Entry, claim: delegation.Claim, title: ?[]const u8, held: bool, now: i64) !Outcome {
    const companion = (try companions.find(conn, a, entry.card.companion_id orelse return error.AccessDenied)) orelse return error.AccessDenied;
    return check(conn, a, .{
        .companion = companion,
        .claim = claim,
        .held = held,
        .workspace_id = entry.source_workspace,
        .thread_id = entry.source_thread,
        .decision_id = entry.card.id,
        // The form's own title is the crew's.
        .title = title orelse delegation.CREW_TITLE,
        .earlier = try questions.cardDecidedBefore(conn, a, companion.id, entry.card.id),
    }, now);
}

/// `companion.decision.create` by the companion itself. Null when the same one
/// is open already.
pub fn checkDecision(conn: zqlite.Conn, a: Allocator, companion: companions.Companion, input: decisions.CreateInput, claim: delegation.Claim, held: bool, now: i64) !?Outcome {
    const same = try decisions.sameQuestion(conn, a, companion.id, input);
    if (same.open) return null;
    return try check(conn, a, .{
        .companion = companion,
        .claim = claim,
        .held = held,
        .runtime_id = input.runtime_id orelse "",
        .workspace_id = input.workspace_id orelse HOME,
        .thread_id = if (input.workspace_id == null) companion.thread_id else input.thread_id,
        .title = input.title,
        .earlier = same.earlier,
    }, now);
}

/// The card went to the user.
pub fn noteAsked(conn: zqlite.Conn, a: Allocator, id: []const u8, claim: delegation.Claim, reason: []const u8, title: ?[]const u8, returned: bool, now: i64) !void {
    try questions.noteClaim(conn, id, claim, reason);
    card_details.note(conn, a, id, if (returned) .returned else .escalated, .{
        .title = title orelse if (returned) null else delegation.CREW_TITLE,
        .summary = if (claim.evidence.len > 0) claim.evidence else claim.summary,
        .reason = reason,
    }, now);
}

/// The companion answered a form itself. `route` is whose it was before.
pub fn noteDecided(conn: zqlite.Conn, a: Allocator, id: []const u8, route: questions.Route, claim: delegation.Claim, now: i64) !void {
    const left = route == .delegated;
    var preference: ?delegation.Delegation = null;
    if (claim.decision_type.len > 0) {
        try conn.exec("update companion_decisions set decision_type=? where id=? and decision_type=''", .{ claim.decision_type, id });
        if (!left) if (try card_details.scopeOf(conn, a, id)) |scope| {
            preference = try delegation.matching(conn, a, scope);
        };
    }
    if (preference) |one| try conn.exec("update companion_decisions set delegation_id=? where id=?", .{ one.id, id });
    card_details.note(conn, a, id, if (left) .decided_delegated else if (preference != null) .decided_by_preference else .decided_autonomy, .{
        .summary = claim.summary,
        .reason = claim.reason,
    }, now);
}

/// `companion.decision.audit.record`: what the companion settled without a card.
pub fn recordDecided(conn: zqlite.Conn, a: Allocator, companion: companions.Companion, title: []const u8, claim: delegation.Claim, source_message_id: ?[]const u8, now: i64) !delegation.Event {
    const where = scopeOf(.{ .companion = companion, .claim = claim, .held = false, .title = title });
    const preference = try delegation.matching(conn, a, where);
    const event: delegation.Event = if (preference != null) .decided_by_preference else .decided_autonomy;
    try delegation.record(conn, a, .{
        .companion_id = companion.id,
        .event = event,
        .runtime_id = where.runtime_id,
        .workspace_id = if (where.workspace_id.len > 0) where.workspace_id else HOME,
        .decision_type = where.decision_type,
        .delegation_id = if (preference) |one| one.id else null,
        .title = title,
        .summary = claim.summary,
        .reason = claim.reason,
        .source_thread_id = if (where.workspace_id.len == 0) companion.thread_id else null,
        .source_message_id = if (where.workspace_id.len == 0) source_message_id else null,
    }, now);
    return event;
}
