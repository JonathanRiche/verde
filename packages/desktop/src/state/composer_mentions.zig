//! Companions in workspace chats (Companions v2 R2.2 §5): the companion rows
//! of the composer's @ picker, routing a message that starts with `@Name` to
//! `companion.ask` instead of the chat's agent, the session's "Asked <Name>"
//! chips, the global Needs-you cards, and the small worker-thread RPC runner
//! behind them (the render thread never waits on the daemon).
//!
//! Session data lives in module state like the UI hit caches: it is per
//! process, never persisted, and cleared by `reset` in tests.

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const features = @import("../daemon/features.zig");
const daemon_client = @import("../daemon/client.zig");
const companion_roster = @import("companion_roster.zig");
const companion_controller = @import("companion_controller.zig");
const message_reactions = @import("message_reactions.zig");
const CUT = @import("headless").provider_types.ApprovalSummary.CUT;

const log = std.log.scoped(.composer_mentions);

pub const METHOD_ASK = "companion.ask";
pub const METHOD_APPROVE = "chat.turn.approve";
pub const METHOD_ROUTINE_RESOLVE = "companion.routine.resolve";
pub const METHOD_ACCESS_RESOLVE = "companion.access.resolve";
pub const METHOD_BUDGET_EXTEND = "companion.budget.extend";
pub const METHOD_NEEDS_YOU_LIST = "companion.needs_you.list";
pub const METHOD_CREW_LIST = "companion.crew.list";
pub const METHOD_ACTIVITY_LIST = "companion.activity.list";
pub const METHOD_MEMORY_UNDO = "companion.memory.undo";
pub const METHOD_SELF_CHANGE_RESOLVE = "companion.self_change.resolve";
pub const METHOD_DECISION_UPDATE = "companion.decision.update";
pub const METHOD_REACT = "chat.message.react";

pub const MAX_CANDIDATES: usize = companion_roster.MAX_COMPANIONS;
pub const MAX_ASKED: usize = 24;
pub const MAX_CARDS: usize = 32;
pub const MAX_CREW: usize = 48;
const MAX_OPENED: usize = 64;
const MAX_FORGOTTEN: usize = 32;
const MAX_JOBS: usize = 8;
/// Daemon cap on an ask's text (client_core uses the same 16 KB).
pub const MAX_ASK_TEXT: usize = 16 * 1024;
/// Re-read the global cards this often while the Needs-you list is open.
pub const NEEDS_REFRESH_MS: i64 = 15_000;

// ---- @ picker candidates ---------------------------------------------------------

/// The chat the picker or an ask is for.
pub const Context = struct {
    workspace_id: []const u8,
    /// Empty for a chat that has not been committed yet.
    thread_id: []const u8,
    /// `id` of the companion that started this chat (crew), if any.
    started_by: []const u8 = "",
};

/// One companion row in the @ picker.
pub const Candidate = struct {
    /// Index into the roster.
    index: usize = 0,
    /// Started-this-chat first, then in-scope companions, then greyed ones.
    started: bool = false,
    /// Scope excludes this chat's workspace: greyed and not selectable.
    disabled: bool = false,
    hint_buf: [32]u8 = undefined,
    hint_len: usize = 0,

    pub fn hint(self: *const Candidate) []const u8 {
        return self.hint_buf[0..self.hint_len];
    }

    fn setHint(self: *Candidate, value: []const u8) void {
        const len = @min(value.len, self.hint_buf.len);
        @memcpy(self.hint_buf[0..len], value[0..len]);
        self.hint_len = len;
    }

    fn rank(self: *const Candidate) u8 {
        return if (self.started) 0 else if (self.disabled) 2 else 1;
    }
};

/// A companion's own chat (or anything in the Companions workspace) never
/// offers companions or routes asks.
pub fn isCompanionChat(roster: *const companion_roster, workspace_id: []const u8, thread_id: []const u8) bool {
    if (std.mem.eql(u8, workspace_id, companion_roster.HOME_WORKSPACE_ID)) return true;
    return thread_id.len > 0 and roster.indexForThread(workspace_id, thread_id) != null;
}

/// True when `companion` may work in `workspace_id` (scope `all`, or the
/// workspace is in its selected list).
pub fn inScope(companion: *const companion_roster.Companion, workspace_id: []const u8) bool {
    return companion.scope == .all or companion.scopeIncludes(workspace_id);
}

/// Fills `out` with the companions matching `query` (case-insensitive
/// substring of the name) for the chat in `context`, ordered started-this-
/// chat, in scope, then out of scope; names starting with the query lead each
/// group. Empty in a companion's own chat and for path-like queries.
pub fn buildCandidates(roster: *const companion_roster, context: Context, query: []const u8, out: *[MAX_CANDIDATES]Candidate) usize {
    if (!roster.loaded or roster.count == 0) return 0;
    if (isCompanionChat(roster, context.workspace_id, context.thread_id)) return 0;
    if (std.mem.indexOfScalar(u8, query, '/') != null) return 0;
    var count: usize = 0;
    for (roster.items(), 0..) |*entry, index| {
        const name = entry.name.slice();
        if (name.len == 0) continue;
        if (query.len > 0 and std.ascii.findIgnoreCase(name, query) == null) continue;
        var candidate: Candidate = .{ .index = index };
        candidate.started = context.started_by.len > 0 and entry.id.eql(context.started_by);
        candidate.disabled = !candidate.started and !inScope(entry, context.workspace_id);
        if (candidate.started) {
            candidate.setHint("started this chat");
        } else if (candidate.disabled) {
            candidate.setHint("not in this workspace");
        } else if (entry.scope == .all) {
            candidate.setHint("All workspaces");
        } else {
            const n = entry.scopeWorkspaceIds().len;
            var buf: [32]u8 = undefined;
            candidate.setHint(std.fmt.bufPrint(&buf, "{d} workspace{s}", .{ n, if (n == 1) "" else "s" }) catch "Selected workspaces");
        }
        // Insertion keeps roster order within equal keys.
        var at = count;
        while (at > 0 and candidateBefore(roster, &candidate, &out[at - 1], query)) : (at -= 1) out[at] = out[at - 1];
        out[at] = candidate;
        count += 1;
        if (count == out.len) break;
    }
    return count;
}

fn candidateBefore(roster: *const companion_roster, a: *const Candidate, b: *const Candidate, query: []const u8) bool {
    if (a.rank() != b.rank()) return a.rank() < b.rank();
    if (query.len == 0) return false;
    const a_prefix = std.ascii.startsWithIgnoreCase(roster.entries[a.index].name.slice(), query);
    const b_prefix = std.ascii.startsWithIgnoreCase(roster.entries[b.index].name.slice(), query);
    return a_prefix and !b_prefix;
}

/// The id of the companion whose crew this chat is, from the daemon's crew
/// index (every companion) or the active companion's linked chats.
pub fn startedBy(state: anytype, workspace_id: []const u8, thread_id: []const u8) []const u8 {
    if (thread_id.len == 0) return "";
    const companion = &state.companion_controller;
    for (companion.crew_index[0..companion.crew_index_count]) |*row| {
        if (std.mem.eql(u8, row.workspace_id.slice(), workspace_id) and std.mem.eql(u8, row.thread_id.slice(), thread_id)) {
            return row.companion_id.slice();
        }
    }
    const active = state.companion_roster.activeConst() orelse return "";
    for (companion.crew[0..companion.crew_count]) |*row| {
        if (std.mem.eql(u8, row.workspace_id.slice(), workspace_id) and std.mem.eql(u8, row.thread_id.slice(), thread_id)) return active.id.slice();
    }
    return "";
}

/// Picker context for the focused chat; null without a workspace or with
/// companions off.
pub fn currentContext(state: anytype) ?Context {
    if (!state.isCompanionEnabled()) return null;
    if (state.project_controller.projects.items.len == 0) return null;
    const project = state.currentProject();
    const thread = state.currentThread();
    const thread_id: []const u8 = if (thread.committed) thread.local_thread_id else "";
    return .{ .workspace_id = project.id, .thread_id = thread_id, .started_by = startedBy(state, project.id, thread_id) };
}

// ---- @Name routing ---------------------------------------------------------------

pub const Ask = struct {
    /// Roster index of the companion asked.
    index: usize,
    /// The question without the `@Name` prefix; empty when only the name was typed.
    text: []const u8,
};

/// A draft that starts with `@Name` (the longest matching name, case-
/// insensitive, followed by whitespace, `,`, `:` or the end) is a question
/// for that companion.
pub fn parseAsk(roster: *const companion_roster, draft: []const u8) ?Ask {
    const trimmed = std.mem.trimStart(u8, draft, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '@') return null;
    const body = trimmed[1..];
    var best: ?usize = null;
    var best_len: usize = 0;
    for (roster.items(), 0..) |*entry, index| {
        const name = entry.name.slice();
        if (name.len == 0 or name.len <= best_len or !std.ascii.startsWithIgnoreCase(body, name)) continue;
        if (body.len > name.len and !isNameBoundary(body[name.len])) continue;
        best = index;
        best_len = name.len;
    }
    const index = best orelse return null;
    const rest = std.mem.trim(u8, std.mem.trimStart(u8, body[best_len..], " \t\r\n,:"), " \t\r\n");
    return .{ .index = index, .text = rest };
}

fn isNameBoundary(byte: u8) bool {
    return std.ascii.isWhitespace(byte) or byte == ',' or byte == ':';
}

const AskContextJson = struct { workspace_id: []const u8, thread_id: []const u8 };
const AskParamsJson = struct { id: []const u8, text: []const u8, context: ?AskContextJson = null };

/// `companion.ask` params; `context` only for a committed chat (the daemon
/// takes both ids or neither).
pub fn askParamsAlloc(allocator: std.mem.Allocator, companion_id: []const u8, text: []const u8, context: Context) ![]u8 {
    const params: AskParamsJson = .{
        .id = companion_id,
        .text = text,
        .context = if (context.thread_id.len > 0) .{ .workspace_id = context.workspace_id, .thread_id = context.thread_id } else null,
    };
    return std.json.Stringify.valueAlloc(allocator, params, .{ .emit_null_optional_fields = false });
}

/// What submitting the draft did.
pub const SubmitResult = enum {
    /// Not an ask: send to the chat's agent as usual.
    not_ask,
    /// Sent to `companion.ask`; the composer was cleared.
    asked,
    /// `@Name` with no question: nothing sent, the draft stays.
    needs_text,
    /// Could not queue the request (too many in flight).
    busy,
};

/// Composer submit hook: a draft that starts with `@Name` goes to that
/// companion's thread via `companion.ask` instead of this chat's agent.
pub fn submitDraft(state: anytype) SubmitResult {
    const context = currentContext(state) orelse return .not_ask;
    if (isCompanionChat(&state.companion_roster, context.workspace_id, context.thread_id)) return .not_ask;
    const draft = state.currentDraft();
    const ask = parseAsk(&state.companion_roster, draft) orelse return .not_ask;
    const entry = &state.companion_roster.entries[ask.index];
    if (ask.text.len == 0) {
        state.setSidebarNotice("Type a question after the companion's name.");
        return .needs_text;
    }
    if (ask.text.len > MAX_ASK_TEXT) {
        state.setSidebarNotice("That question is too long for a companion.");
        return .needs_text;
    }
    const page = std.heap.page_allocator;
    const params = askParamsAlloc(page, entry.id.slice(), ask.text, context) catch return .busy;
    defer page.free(params);
    var tag: Tag = .{};
    tag.companion_id.set(entry.id.slice());
    tag.name.set(entry.name.slice());
    tag.workspace_id.set(context.workspace_id);
    tag.thread_id.set(context.thread_id);
    if (!dispatch(state.storage.pref_path, .ask, params, tag, draft)) {
        state.setSidebarNotice("Too many companion requests at once. Try again in a moment.");
        return .busy;
    }
    state.clearDraft();
    state.syncPaletteComposerFromDraft();
    state.clearFileSearch();
    state.markDirty();
    return .asked;
}

// ---- "Asked <Name>" chips ----------------------------------------------------------

pub const Asked = struct {
    companion_id: companion_roster.Text(64) = .{},
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
};

/// Remembers that this chat asked `companion_id` (most recent last; one per
/// companion and chat).
pub fn noteAsked(companion_id: []const u8, workspace_id: []const u8, thread_id: []const u8) void {
    if (thread_id.len == 0) return;
    var write: usize = 0;
    for (session.asked[0..session.asked_count]) |row| {
        if (row.companion_id.eql(companion_id) and row.workspace_id.eql(workspace_id) and row.thread_id.eql(thread_id)) continue;
        session.asked[write] = row;
        write += 1;
    }
    if (write == MAX_ASKED) {
        std.mem.copyForwards(Asked, session.asked[0 .. MAX_ASKED - 1], session.asked[1..MAX_ASKED]);
        write -= 1;
    }
    var row: Asked = .{};
    row.companion_id.set(companion_id);
    row.workspace_id.set(workspace_id);
    row.thread_id.set(thread_id);
    session.asked[write] = row;
    session.asked_count = write + 1;
}

/// Companion ids this chat asked, most recent first.
pub fn askedFrom(workspace_id: []const u8, thread_id: []const u8, out: [][]const u8) usize {
    if (thread_id.len == 0) return 0;
    var count: usize = 0;
    var index = session.asked_count;
    while (index > 0 and count < out.len) {
        index -= 1;
        const row = &session.asked[index];
        if (row.workspace_id.eql(workspace_id) and row.thread_id.eql(thread_id)) {
            out[count] = row.companion_id.slice();
            count += 1;
        }
    }
    return count;
}

// ---- Needs-you cards ---------------------------------------------------------------

pub const CardKind = enum { approval, routine_proposal, workspace_request, budget, blocked, self_change, decision, other };

/// One `companion.needs_you.list {}` card with every field its actions use.
pub const Card = struct {
    kind: CardKind = .other,
    id: companion_roster.Text(96) = .{},
    companion_id: companion_roster.Text(64) = .{},
    title: companion_roster.Text(160) = .{},
    summary: companion_roster.Text(640) = .{},
    /// `approval`: `summary` leaves something out, so it can only be denied here.
    cut: bool = false,
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    turn_id: companion_roster.Ref = .{},
    call_id: companion_roster.Ref = .{},
    schedule_id: companion_roster.Text(96) = .{},
    request_id: companion_roster.Text(96) = .{},
    decision_id: companion_roster.Text(96) = .{},
    workspace_label: companion_roster.Text(96) = .{},
    reason: companion_roster.Text(320) = .{},
    waiting_on: companion_roster.Text(240) = .{},
    relevance: companion_roster.Text(240) = .{},
    schedule: companion_roster.Text(64) = .{},
    prompt: companion_roster.Text(320) = .{},
    used: u32 = 0,
    limit: u32 = 0,
    paused: bool = false,
    created_at_ms: i64 = 0,
};

/// A card button, left to right.
pub const CardAction = enum {
    approve,
    deny,
    open,
    allow_once,
    add,
    extend,
    snooze,
    dismiss,

    pub fn label(self: CardAction) []const u8 {
        return switch (self) {
            .approve => "Approve",
            .deny => "Deny",
            .open => "Open",
            .allow_once => "Allow once",
            .add => "Add to workspaces",
            .extend => "Extend +10",
            .snooze => "Snooze",
            .dismiss => "Dismiss",
        };
    }
};

/// The buttons a card shows, in order.
pub fn cardActions(kind: CardKind) []const CardAction {
    return switch (kind) {
        .approval => &.{ .approve, .deny, .open },
        .routine_proposal => &.{ .approve, .deny },
        .workspace_request => &.{ .allow_once, .add, .deny },
        .budget => &.{},
        .self_change => &.{ .approve, .deny },
        .decision => &.{ .open, .snooze, .dismiss },
        .blocked => &.{.open},
        .other => &.{},
    };
}

pub const CardRequest = struct { kind: JobKind, method: []const u8, params_json: []u8 };

/// `cardActions`, without Approve for a request the card doesn't show whole.
pub fn cardOffers(card: *const Card, action: CardAction) bool {
    if (action == .approve and card.kind == .approval and card.cut) return false;
    return std.mem.indexOfScalar(CardAction, cardActions(card.kind), action) != null;
}

/// Identifies what a card asks: a refresh or an earlier click can put another
/// one at the same index.
pub fn cardKey(card: *const Card) u64 {
    var hash = std.hash.Wyhash.init(@backingInt(card.kind));
    inline for (.{ "id", "companion_id", "turn_id", "call_id", "request_id", "schedule_id", "decision_id", "title", "summary", "reason", "prompt", "schedule", "workspace_label" }) |field| {
        const value = @field(card, field).slice();
        hash.update(std.mem.asBytes(&value.len));
        hash.update(value);
    }
    return hash.final();
}

/// The daemon request behind a card button; null for Open (local navigation)
/// or an action the card does not offer.
pub fn cardRequestAlloc(allocator: std.mem.Allocator, card: *const Card, action: CardAction) !?CardRequest {
    if (!cardOffers(card, action) or action == .open) return null;
    const companion_id = card.companion_id.slice();
    return switch (card.kind) {
        .approval => .{ .kind = .approve, .method = METHOD_APPROVE, .params_json = try std.json.Stringify.valueAlloc(allocator, .{
            .turn_id = card.turn_id.slice(),
            .call_id = card.call_id.slice(),
            .decision = if (action == .approve) "approve" else "deny",
        }, .{}) },
        .routine_proposal => .{ .kind = .routine_resolve, .method = METHOD_ROUTINE_RESOLVE, .params_json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = companion_id,
            .schedule_id = card.schedule_id.slice(),
            .approve = action == .approve,
        }, .{}) },
        .workspace_request => .{ .kind = .access_resolve, .method = METHOD_ACCESS_RESOLVE, .params_json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = companion_id,
            .request_id = card.request_id.slice(),
            .action = switch (action) {
                .allow_once => "allow_once",
                .add => "add",
                else => "deny",
            },
        }, .{}) },
        .budget => .{ .kind = .budget_extend, .method = METHOD_BUDGET_EXTEND, .params_json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = companion_id,
            .amount = @as(u32, 10),
        }, .{}) },
        .self_change => .{ .kind = .self_change_resolve, .method = METHOD_SELF_CHANGE_RESOLVE, .params_json = try std.json.Stringify.valueAlloc(allocator, .{
            .id = companion_id,
            .request_id = if (card.request_id.len > 0) card.request_id.slice() else card.id.slice(),
            .approve = action == .approve,
        }, .{}) },
        .decision => .{ .kind = .decision_update, .method = METHOD_DECISION_UPDATE, .params_json = if (action == .snooze)
            try std.json.Stringify.valueAlloc(allocator, .{
                .companion_id = companion_id,
                .id = if (card.decision_id.len > 0) card.decision_id.slice() else card.id.slice(),
                .action = "snooze",
                .snooze_ms = @as(i64, 2 * std.time.ms_per_hour),
            }, .{})
        else
            try std.json.Stringify.valueAlloc(allocator, .{
                .companion_id = companion_id,
                .id = if (card.decision_id.len > 0) card.decision_id.slice() else card.id.slice(),
                .action = "dismiss",
            }, .{}) },
        .blocked, .other => null,
    };
}

/// Runs a card button: Open selects the chat; the rest go to the daemon.
/// The card hides at once and the list re-reads when the request lands.
pub fn runCardAction(state: anytype, card_index: usize, action: CardAction) void {
    if (card_index >= session.card_count) return;
    const card = session.cards[card_index];
    if (action == .open) {
        // Crew ids address the approval RPC only. Human-facing details
        // always belong to the local owner, never its worker.
        if (state.companion_roster.indexForId(card.companion_id.slice())) |index| {
            if (!state.companion_roster.entries[index].is_remote and state.openCompanionMainView(index)) {
                session.needs_open = false;
                return;
            }
        }
        state.setSidebarNotice("That companion is no longer available.");
        return;
    }
    const page = std.heap.page_allocator;
    const request = (cardRequestAlloc(page, &card, action) catch null) orelse return;
    defer page.free(request.params_json);
    var tag: Tag = .{};
    tag.companion_id.set(card.companion_id.slice());
    tag.card_id.set(card.id.slice());
    if (!dispatch(state.storage.pref_path, request.kind, request.params_json, tag, "")) {
        state.setSidebarNotice("Too many companion requests at once. Try again in a moment.");
        return;
    }
    hideCard(card.id.slice());
    state.markDirty();
}

fn hideCard(card_id: []const u8) void {
    session.extras_revision +%= 1;
    var write: usize = 0;
    for (session.cards[0..session.card_count]) |card| {
        if (card.id.eql(card_id)) continue;
        session.cards[write] = card;
        write += 1;
    }
    session.card_count = write;
}

pub fn cards() []const Card {
    return session.cards[0..session.card_count];
}

pub fn cardsLoaded() bool {
    return session.cards_loaded;
}

/// Asks for the global cards when none are loaded, the roster revision moved
/// (every companions change bumps it), or the refresh interval passed.
pub fn refreshCards(state: anytype, now_ms: i64) void {
    if (session.needs_in_flight) return;
    const revision = state.companion_roster.revision;
    const elapsed = now_ms - session.cards_fetched_ms;
    const due = revision != session.cards_revision or elapsed >= NEEDS_REFRESH_MS or
        (!session.cards_loaded and (session.cards_fetched_ms == 0 or elapsed >= 2000));
    if (!due) return;
    session.cards_revision = revision;
    session.cards_fetched_ms = now_ms;
    if (dispatch(state.storage.pref_path, .needs_list, "{}", .{}, "")) session.needs_in_flight = true;
}

/// Replaces the cards from a `companion.needs_you.list` result.
pub fn applyCardsJson(allocator: std.mem.Allocator, json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    session.card_count = 0;
    session.cards_loaded = true;
    session.extras_revision +%= 1;
    session.card_count = readCards(parsed.value, features.current().questions, &session.cards);
}

/// The human's cards in a `companion.needs_you.list` result, as many as fit.
/// A host with `questions` lists its decisions in `chat.question.list`.
pub fn readCards(result: std.json.Value, questions: bool, out: []Card) usize {
    if (result != .object) return 0;
    const list = result.object.get("cards") orelse return 0;
    if (list != .array) return 0;
    var count: usize = 0;
    for (list.array.items) |item| {
        if (item != .object or count == out.len) continue;
        const object = item.object;
        var card: Card = .{ .kind = std.meta.stringToEnum(CardKind, jsonString(object, "kind")) orelse .other };
        // Hidden items must not crowd live approvals out of the bounded list.
        if (card.kind == .budget or card.kind == .blocked or (card.kind == .decision and questions)) continue;
        inline for (.{ "id", "companion_id", "title", "summary", "workspace_id", "thread_id", "turn_id", "call_id", "schedule_id", "request_id", "decision_id", "workspace_label", "reason", "waiting_on", "relevance", "schedule", "prompt" }) |field| {
            @field(card, field).set(jsonString(object, field));
        }
        if (card.kind == .approval) card.cut = approvalCut(object, card.summary.slice());
        if (card.cut and std.mem.indexOf(u8, card.summary.slice(), CUT) == null) {
            var buffer: [640]u8 = undefined;
            const kept = card.summary.slice();
            card.summary.set(std.fmt.bufPrint(&buffer, "{s}{s}\n{s}", .{ kept, if (std.mem.indexOf(u8, kept, "…") == null) " …" else "", CUT }) catch CUT);
        }
        card.used = jsonU32(object, "used");
        card.limit = jsonU32(object, "limit");
        card.paused = if (object.get("paused")) |value| value == .bool and value.bool else false;
        card.created_at_ms = if (object.get("created_at_ms")) |value| (if (value == .integer) value.integer else 0) else 0;
        out[count] = card;
        count += 1;
    }
    return count;
}

/// Older daemons clip a summary to this many bytes and don't say so.
const OLD_SUMMARY_MAX: usize = 280;

fn approvalCut(object: std.json.ObjectMap, summary: []const u8) bool {
    if (object.get("cut")) |value| if (value == .bool) return value.bool;
    // A clip doesn't end inside a character, so it can be a little shorter.
    return summary.len > OLD_SUMMARY_MAX - 4;
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn jsonU32(object: std.json.ObjectMap, key: []const u8) u32 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer and value.integer >= 0) @intCast(@min(value.integer, std.math.maxInt(u32))) else 0;
}

// ---- Needs-you list (main area) ------------------------------------------------------

pub fn needsListOpen() bool {
    return session.needs_open;
}

pub fn setNeedsListOpen(open: bool) void {
    session.needs_open = open;
}

// ---- companion transcript data (crew cards, Remembered chips) -----------------------

/// One `companion.crew.list` row with the times its transcript card needs.
pub const CrewEntry = struct {
    companion_id: companion_roster.Text(64) = .{},
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    /// Machine the chat lives on; both empty when it is this one.
    host_runtime_id: companion_roster.Text(64) = .{},
    host_label: companion_roster.Text(companion_roster.NAME_CAPACITY) = .{},
    title: companion_roster.Text(160) = .{},
    attention: companion_controller.Attention = .idle,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
};

/// A `chat_opened` activity event: when the companion started a crew chat.
const Opened = struct {
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    ts_ms: i64 = 0,
};

pub fn crewEntries() []const CrewEntry {
    return session.crew[0..session.crew_count];
}

pub fn extrasRevision() u64 {
    return session.extras_revision;
}

/// When the crew chat started: its `chat_opened` activity time, else the
/// link's creation time, else the timestamp minted into its thread id, else
/// its last update.
pub fn crewStartedAt(entry: *const CrewEntry) i64 {
    for (session.opened[0..session.opened_count]) |*opened| {
        if (!opened.thread_id.eql(entry.thread_id.slice())) continue;
        if (opened.workspace_id.len > 0 and !opened.workspace_id.eql(entry.workspace_id.slice())) continue;
        return opened.ts_ms;
    }
    if (entry.created_at_ms > 0) return entry.created_at_ms;
    const from_id = threadIdTimestampMs(entry.thread_id.slice());
    if (from_id > 0) return from_id;
    return entry.updated_at_ms;
}

/// Creation time encoded in Verde's minted thread ids (`cli-thread-<ms>-<hex>`,
/// `daemon-thread-<ms>-<hex>`, `remote-thread-<ms>-<hex>`, etc.), or 0.
pub fn threadIdTimestampMs(thread_id: []const u8) i64 {
    const start: usize = if (std.mem.startsWith(u8, thread_id, "thread-"))
        "thread-".len
    else if (std.mem.indexOf(u8, thread_id, "-thread-")) |pos|
        pos + "-thread-".len
    else
        return 0;
    const rest = thread_id[start..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return 0;
    const digits = rest[0..dash];
    if (digits.len != 13) return 0;
    const parsed = std.fmt.parseInt(i64, digits, 10) catch return 0;
    if (parsed < 1_000_000_000_000 or parsed > 9_999_999_999_999) return 0;
    return parsed;
}

/// Keeps the crew index (with times), this companion's `chat_opened`
/// activity, and the needs-you cards fresh while its thread shows.
pub fn refreshCompanionThreadData(state: anytype, companion_id: []const u8, now_ms: i64) void {
    const revision = state.companion_roster.revision;
    refreshCards(state, now_ms);
    if (!session.crew_in_flight and (!session.crew_loaded or revision != session.crew_revision or now_ms - session.crew_fetched_ms >= NEEDS_REFRESH_MS)) {
        session.crew_revision = revision;
        session.crew_fetched_ms = now_ms;
        if (dispatch(state.storage.pref_path, .crew_list, "{}", .{}, "")) session.crew_in_flight = true;
    }
    const same = session.opened_companion.eql(companion_id);
    if (!session.activity_in_flight and (!same or revision != session.activity_revision or now_ms - session.activity_fetched_ms >= NEEDS_REFRESH_MS)) {
        session.activity_revision = revision;
        session.activity_fetched_ms = now_ms;
        var buffer: [160]u8 = undefined;
        const params = std.fmt.bufPrint(&buffer, "{{\"id\":\"{s}\",\"limit\":500}}", .{companion_id}) catch return;
        var tag: Tag = .{};
        tag.companion_id.set(companion_id);
        if (dispatch(state.storage.pref_path, .activity_list, params, tag, "")) session.activity_in_flight = true;
    }
}

pub fn applyCrewJson(allocator: std.mem.Allocator, json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const list = parsed.value.object.get("crew") orelse return;
    if (list != .array) return;
    var next: [MAX_CREW]CrewEntry = undefined;
    var count: usize = 0;
    for (list.array.items) |item| {
        if (item != .object or count == MAX_CREW) continue;
        const object = item.object;
        var entry: CrewEntry = .{};
        inline for (.{ "companion_id", "workspace_id", "thread_id", "title" }) |field| @field(entry, field).set(jsonString(object, field));
        // The card's chip names the machine, so the title stays plain.
        entry.host_runtime_id.set(jsonString(object, "runtime_id"));
        entry.host_label.set(jsonString(object, "host_label"));
        if (!entry.host_label.isEmpty() and entry.title.isEmpty()) entry.title.set("Remote chat");
        entry.attention = std.meta.stringToEnum(companion_controller.Attention, jsonString(object, "attention")) orelse .idle;
        entry.created_at_ms = jsonI64(object, "created_at_ms");
        entry.updated_at_ms = jsonI64(object, "updated_at_ms");
        next[count] = entry;
        count += 1;
    }
    if (session.crew_loaded and count == session.crew_count) {
        const same = for (next[0..count], session.crew[0..count]) |*a, *b| {
            if (!crewEqual(a, b)) break false;
        } else true;
        if (same) return;
    }
    @memcpy(session.crew[0..count], next[0..count]);
    session.crew_count = count;
    session.crew_loaded = true;
    session.extras_revision +%= 1;
}

pub fn applyActivityJson(allocator: std.mem.Allocator, companion_id: []const u8, json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const list = parsed.value.object.get("events") orelse return;
    if (list != .array) return;
    var count: usize = 0;
    // Newest first: keep the earliest open per chat by overwriting as we go.
    for (list.array.items) |item| {
        if (item != .object) continue;
        const object = item.object;
        if (!std.mem.eql(u8, jsonString(object, "kind"), "chat_opened")) continue;
        const thread_id = jsonString(object, "thread_id");
        if (thread_id.len == 0) continue;
        const slot = for (session.opened[0..count]) |*opened| {
            if (opened.thread_id.eql(thread_id)) break opened;
        } else blk: {
            if (count == MAX_OPENED) continue;
            count += 1;
            break :blk &session.opened[count - 1];
        };
        slot.thread_id.set(thread_id);
        slot.workspace_id.set(jsonString(object, "workspace_id"));
        slot.ts_ms = jsonI64(object, "ts_ms");
    }
    const changed = count != session.opened_count or openedHash(count) != session.opened_hash or !session.opened_companion.eql(companion_id);
    session.opened_count = count;
    session.opened_hash = openedHash(count);
    session.opened_companion.set(companion_id);
    if (changed) session.extras_revision +%= 1;
}

fn openedHash(count: usize) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (session.opened[0..count]) |*opened| {
        hasher.update(opened.thread_id.slice());
        hasher.update(opened.workspace_id.slice());
        hasher.update(std.mem.asBytes(&opened.ts_ms));
    }
    return hasher.final();
}

fn crewEqual(a: *const CrewEntry, b: *const CrewEntry) bool {
    return a.attention == b.attention and a.created_at_ms == b.created_at_ms and a.updated_at_ms == b.updated_at_ms and
        a.companion_id.eql(b.companion_id.slice()) and a.workspace_id.eql(b.workspace_id.slice()) and
        a.thread_id.eql(b.thread_id.slice()) and a.title.eql(b.title.slice()) and
        a.host_runtime_id.eql(b.host_runtime_id.slice()) and a.host_label.eql(b.host_label.slice());
}

fn jsonI64(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer) value.integer else 0;
}

/// A `remember` tool call's result: what was remembered and its id.
pub const Remembered = struct {
    memory_id: []const u8,
    /// JSON-escaped as written in the tool call (`unescapeInto` for display).
    text: []const u8,
    topic: []const u8,
};

/// Recognizes a `remember` tool call row (a system row whose title or body
/// head names `remember`, not failed) and reads `memory_id`, `text` and
/// `topic` from its input/output JSON.
pub fn parseRemembered(role_is_system: bool, author: []const u8, body: []const u8, failed: bool) ?Remembered {
    if (!role_is_system or failed) return null;
    const head = body[0..@min(body.len, 200)];
    if (std.ascii.findIgnoreCase(author, "remember") == null and std.ascii.findIgnoreCase(head, "remember") == null) return null;
    const memory_id = jsonStringField(body, "memory_id") orelse return null;
    if (memory_id.len < 6 or memory_id.len > 32) return null;
    for (memory_id) |byte| if (!std.ascii.isHex(byte)) return null;
    return .{ .memory_id = memory_id, .text = jsonStringField(body, "text") orelse "", .topic = jsonStringField(body, "topic") orelse "" };
}

/// R5 self tools a companion calls on its own thread.
pub const SelfTool = enum { soul, user, rename, look, finish, forget, autonomy, scope, create_skill, update_skill, remove_skill };

pub const SelfToolCall = struct {
    tool: SelfTool,
    /// New name for `rename`, or the skill's name (still JSON-escaped).
    name: []const u8 = "",
};

/// True when Verde answered a finished tool call with `{"ok":false,...}`: the
/// call ran, but nothing changed. Quotes may be escaped inside MCP text content.
fn toolRefused(body: []const u8) bool {
    const marker = "Output:\n";
    const start = if (std.mem.startsWith(u8, body, marker)) marker.len else (std.mem.indexOf(u8, body, "\n" ++ marker) orelse return false) + marker.len + 1;
    const output = body[start..@min(body.len, start + 200)];
    inline for (.{ "\"ok\":false", "\"ok\": false", "\\\"ok\\\":false", "\\\"ok\\\": false" }) |refused| {
        if (std.mem.indexOf(u8, output, refused) != null) return true;
    }
    return false;
}

/// Recognizes a self tool row (`update_soul`, `update_user`,
/// `update_profile`, `finish_setup`, and for R10 `set_autonomy`,
/// `set_scope`, `forget`, and the skill tools) the way `parseRemembered` does.
pub fn parseSelfTool(role_is_system: bool, author: []const u8, body: []const u8, failed: bool) ?SelfToolCall {
    if (!role_is_system or failed or toolRefused(body)) return null;
    const head = body[0..@min(body.len, 200)];
    const names = [_]struct { token: []const u8, tool: SelfTool }{
        .{ .token = "update_soul", .tool = .soul },
        .{ .token = "update_user", .tool = .user },
        .{ .token = "update_profile", .tool = .look },
        .{ .token = "finish_setup", .tool = .finish },
        .{ .token = "set_autonomy", .tool = .autonomy },
        .{ .token = "set_scope", .tool = .scope },
        .{ .token = "create_skill", .tool = .create_skill },
        .{ .token = "update_skill", .tool = .update_skill },
        .{ .token = "remove_skill", .tool = .remove_skill },
    };
    // "forget" is a common word: only the tool title (or a body that starts with it) counts.
    if (std.ascii.findIgnoreCase(author, "forget") != null or std.ascii.startsWithIgnoreCase(head, "forget")) {
        if (std.ascii.findIgnoreCase(author, "update_") == null) {
            // Nothing matched: no change, no chip.
            const none = std.mem.indexOf(u8, body, "\"forgotten\":false") != null or std.mem.indexOf(u8, body, "\"forgotten\":0") != null or
                std.mem.indexOf(u8, body, "\"forgotten\": false") != null or std.mem.indexOf(u8, body, "\"forgotten\": 0") != null;
            return if (none) null else .{ .tool = .forget };
        }
    }
    for (names) |entry| {
        if (std.ascii.findIgnoreCase(author, entry.token) == null and std.ascii.findIgnoreCase(head, entry.token) == null) continue;
        if (entry.tool == .look) {
            if (jsonStringField(body, "name")) |name| if (name.len > 0) return .{ .tool = .rename, .name = name };
        }
        switch (entry.tool) {
            .create_skill, .update_skill, .remove_skill => return .{ .tool = entry.tool, .name = jsonStringField(body, "name") orelse "" },
            else => return .{ .tool = entry.tool },
        }
    }
    return null;
}

/// Recognizes a non-failed `open_chat` tool row that created/linked `thread_id`.
pub fn openChatMatchesThread(role_is_system: bool, author: []const u8, body: []const u8, failed: bool, thread_id: []const u8) bool {
    if (!role_is_system or failed or thread_id.len == 0) return false;
    const head = body[0..@min(body.len, 200)];
    if (std.ascii.findIgnoreCase(author, "open_chat") == null and std.ascii.findIgnoreCase(head, "open_chat") == null) return false;
    return jsonHasStringField(body, "local_thread_id", thread_id) or jsonHasStringField(body, "thread_id", thread_id);
}

/// True when any `"key": "…"` field in `body` equals `expected`.
fn jsonHasStringField(body: []const u8, key: []const u8, expected: []const u8) bool {
    var search: usize = 0;
    while (search < body.len) {
        const found = std.mem.indexOfPos(u8, body, search, key) orelse return false;
        search = found + key.len;
        if (found == 0 or body[found - 1] != '"' or search >= body.len or body[search] != '"') continue;
        var index = search + 1;
        while (index < body.len and (body[index] == ' ' or body[index] == '\t')) index += 1;
        if (index >= body.len or body[index] != ':') continue;
        index += 1;
        while (index < body.len and (body[index] == ' ' or body[index] == '\t')) index += 1;
        if (index >= body.len or body[index] != '"') continue;
        const start = index + 1;
        var end = start;
        while (end < body.len and body[end] != '"') : (end += 1) {
            if (body[end] == '\\') end += 1;
        }
        if (end > body.len) return false;
        if (std.mem.eql(u8, body[start..@min(end, body.len)], expected)) return true;
        search = @min(end + 1, body.len);
    }
    return false;
}

/// The raw (still escaped) string value of the first `"key": "…"` in `body`.
fn jsonStringField(body: []const u8, key: []const u8) ?[]const u8 {
    var search: usize = 0;
    while (search < body.len) {
        const found = std.mem.indexOfPos(u8, body, search, key) orelse return null;
        search = found + key.len;
        if (found == 0 or body[found - 1] != '"' or search >= body.len or body[search] != '"') continue;
        var index = search + 1;
        while (index < body.len and (body[index] == ' ' or body[index] == '\t')) index += 1;
        if (index >= body.len or body[index] != ':') continue;
        index += 1;
        while (index < body.len and (body[index] == ' ' or body[index] == '\t')) index += 1;
        if (index >= body.len or body[index] != '"') continue;
        const start = index + 1;
        var end = start;
        while (end < body.len and body[end] != '"') : (end += 1) {
            if (body[end] == '\\') end += 1;
        }
        if (end > body.len) return null;
        return body[start..@min(end, body.len)];
    }
    return null;
}

/// Decodes the common JSON escapes into `out` (display only).
pub fn unescapeInto(raw: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len and len < out.len) : (index += 1) {
        var byte = raw[index];
        if (byte == '\\' and index + 1 < raw.len) {
            index += 1;
            byte = switch (raw[index]) {
                'n', 'r', 't' => ' ',
                else => raw[index],
            };
        }
        out[len] = byte;
        len += 1;
    }
    return out[0..len];
}

pub fn isForgotten(memory_id: []const u8) bool {
    for (session.forgotten[0..session.forgotten_count]) |*id| if (id.eql(memory_id)) return true;
    return false;
}

fn unforget(memory_id: []const u8) void {
    var write: usize = 0;
    for (session.forgotten[0..session.forgotten_count]) |id| {
        if (id.eql(memory_id)) continue;
        session.forgotten[write] = id;
        write += 1;
    }
    session.forgotten_count = write;
}

/// "Undo" on a Remembered chip: `companion.memory.undo {id, memory_id}`; the
/// chip turns to "Forgotten" at once (and back if the daemon refuses).
pub fn undoRemember(state: anytype, companion_id: []const u8, memory_id: []const u8) void {
    if (isForgotten(memory_id)) return;
    const page = std.heap.page_allocator;
    const params = std.json.Stringify.valueAlloc(page, .{ .id = companion_id, .memory_id = memory_id }, .{}) catch return;
    defer page.free(params);
    var tag: Tag = .{};
    tag.companion_id.set(companion_id);
    tag.memory_id.set(memory_id);
    if (!dispatch(state.storage.pref_path, .memory_undo, params, tag, "")) {
        state.setSidebarNotice("Too many companion requests at once. Try again in a moment.");
        return;
    }
    if (session.forgotten_count == MAX_FORGOTTEN) {
        std.mem.copyForwards(companion_roster.Text(32), session.forgotten[0 .. MAX_FORGOTTEN - 1], session.forgotten[1..MAX_FORGOTTEN]);
        session.forgotten_count -= 1;
    }
    session.forgotten[session.forgotten_count].set(memory_id);
    session.forgotten_count += 1;
    state.markDirty();
}

// ---- R8 reactions -------------------------------------------------------------------

/// Toggles the user's `emoji` on a message: applied at once, then
/// `chat.message.react {workspace_id, thread_id, message_id, emoji, on}`.
pub fn react(state: anytype, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, emoji: []const u8) void {
    if (message_id.len == 0 or emoji.len == 0) return;
    const on = message_reactions.toggleMine(message_id, emoji);
    const page = std.heap.page_allocator;
    const params = std.json.Stringify.valueAlloc(page, .{ .workspace_id = workspace_id, .thread_id = thread_id, .message_id = message_id, .emoji = emoji, .on = on }, .{}) catch return;
    defer page.free(params);
    var tag: Tag = .{};
    tag.message_id.set(message_id);
    tag.emoji.set(emoji);
    if (!dispatch(state.storage.pref_path, .react, params, tag, "")) {
        _ = message_reactions.toggleMine(message_id, emoji);
        state.setSidebarNotice("Too many requests at once. Try again in a moment.");
    }
    state.markDirty();
}

// ---- RPC runner ---------------------------------------------------------------------

pub const JobKind = enum { ask, approve, routine_resolve, access_resolve, budget_extend, self_change_resolve, decision_update, needs_list, crew_list, activity_list, memory_undo, react };

fn methodFor(kind: JobKind) []const u8 {
    return switch (kind) {
        .ask => METHOD_ASK,
        .approve => METHOD_APPROVE,
        .routine_resolve => METHOD_ROUTINE_RESOLVE,
        .access_resolve => METHOD_ACCESS_RESOLVE,
        .budget_extend => METHOD_BUDGET_EXTEND,
        .self_change_resolve => METHOD_SELF_CHANGE_RESOLVE,
        .decision_update => METHOD_DECISION_UPDATE,
        .needs_list => METHOD_NEEDS_YOU_LIST,
        .crew_list => METHOD_CREW_LIST,
        .activity_list => METHOD_ACTIVITY_LIST,
        .memory_undo => METHOD_MEMORY_UNDO,
        .react => METHOD_REACT,
    };
}

/// What a finished request needs to report back.
pub const Tag = struct {
    companion_id: companion_roster.Text(64) = .{},
    name: companion_roster.Name = .{},
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    card_id: companion_roster.Text(96) = .{},
    memory_id: companion_roster.Text(32) = .{},
    /// R8 reaction toggles (reverted when the daemon refuses).
    message_id: companion_roster.Ref = .{},
    emoji: companion_roster.Text(64) = .{},
};

const Job = struct {
    kind: JobKind,
    tag: Tag,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    params_json: []u8,
    /// The draft an ask cleared, restored when the ask fails.
    draft: []u8,
    result_json: ?[]u8 = null,
    error_code: [40]u8 = undefined,
    error_len: usize = 0,
    failed: bool = false,

    fn destroy(self: *Job) void {
        const page = std.heap.page_allocator;
        if (self.worker) |worker| worker.join();
        page.free(self.pref_path);
        page.free(self.params_json);
        page.free(self.draft);
        if (self.result_json) |json| page.free(json);
        page.destroy(self);
    }
};

/// Tests record requests here instead of calling the daemon.
pub const Captured = struct {
    kind: JobKind,
    method: []const u8,
    params: [1024]u8 = undefined,
    params_len: usize = 0,

    pub fn paramsJson(self: *const Captured) []const u8 {
        return self.params[0..self.params_len];
    }
};

const Session = struct {
    jobs: [MAX_JOBS]?*Job = @splat(null),
    asked: [MAX_ASKED]Asked = undefined,
    asked_count: usize = 0,
    cards: [MAX_CARDS]Card = undefined,
    card_count: usize = 0,
    cards_loaded: bool = false,
    cards_revision: i64 = -1,
    cards_fetched_ms: i64 = 0,
    needs_in_flight: bool = false,
    needs_open: bool = false,
    crew: [MAX_CREW]CrewEntry = undefined,
    crew_count: usize = 0,
    crew_loaded: bool = false,
    crew_in_flight: bool = false,
    crew_revision: i64 = -1,
    crew_fetched_ms: i64 = 0,
    opened: [MAX_OPENED]Opened = undefined,
    opened_count: usize = 0,
    opened_companion: companion_roster.Text(64) = .{},
    opened_hash: u64 = 0,
    activity_in_flight: bool = false,
    activity_revision: i64 = -1,
    activity_fetched_ms: i64 = 0,
    forgotten: [MAX_FORGOTTEN]companion_roster.Text(32) = undefined,
    forgotten_count: usize = 0,
    /// Bumped when anything the companion transcript items show changes
    /// (relayouts the transcript).
    extras_revision: u64 = 0,
    capture: bool = false,
    captured: [8]Captured = undefined,
    captured_count: usize = 0,
};

var session: Session = .{};

/// Clears all session state (tests).
pub fn reset() void {
    for (&session.jobs) |*slot| if (slot.*) |job| {
        job.destroy();
        slot.* = null;
    };
    session = .{};
}

/// Tests: record requests instead of sending them.
pub fn captureRequests(enabled: bool) void {
    session.capture = enabled;
    session.captured_count = 0;
}

pub fn capturedRequests() []const Captured {
    return session.captured[0..session.captured_count];
}

fn dispatch(pref_path: []const u8, kind: JobKind, params_json: []const u8, tag: Tag, draft: []const u8) bool {
    if (session.capture) {
        if (session.captured_count == session.captured.len) return false;
        var captured: Captured = .{ .kind = kind, .method = methodFor(kind) };
        const len = @min(params_json.len, captured.params.len);
        @memcpy(captured.params[0..len], params_json[0..len]);
        captured.params_len = len;
        session.captured[session.captured_count] = captured;
        session.captured_count += 1;
        if (kind == .ask) noteAsked(tag.companion_id.slice(), tag.workspace_id.slice(), tag.thread_id.slice());
        return true;
    }
    const slot = for (&session.jobs) |*candidate| {
        if (candidate.* == null) break candidate;
    } else return false;
    const page = std.heap.page_allocator;
    const job = page.create(Job) catch return false;
    job.* = .{
        .kind = kind,
        .tag = tag,
        .pref_path = page.dupe(u8, pref_path) catch {
            page.destroy(job);
            return false;
        },
        .params_json = page.dupe(u8, params_json) catch {
            page.free(job.pref_path);
            page.destroy(job);
            return false;
        },
        .draft = page.dupe(u8, draft) catch {
            page.free(job.pref_path);
            page.free(job.params_json);
            page.destroy(job);
            return false;
        },
    };
    job.worker = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.worker = null;
        job.failed = true;
        job.done.store(true, .release);
        slot.* = job;
        return true;
    };
    slot.* = job;
    return true;
}

fn workerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const method = methodFor(job.kind);
    const params = std.json.parseFromSliceLeaky(std.json.Value, allocator, job.params_json, .{}) catch {
        job.failed = true;
        return;
    };
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = job.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    var parsed = client.call(method, params) catch |err| {
        log.debug("{s} failed: {s}", .{ method, @errorName(err) });
        job.failed = true;
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        const code = if (err.code.len > 0) err.code else "error";
        const len = @min(code.len, job.error_code.len);
        @memcpy(job.error_code[0..len], code[0..len]);
        job.error_len = len;
        return;
    }
    const result = parsed.response.result orelse {
        job.failed = true;
        return;
    };
    job.result_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, result, .{}) catch null;
}

/// Collects finished requests: asks add their chip (or restore the draft and
/// explain), card actions refresh the companions, a cards list replaces the
/// cards. Cheap when nothing is in flight; called from the render passes.
pub fn poll(state: anytype) void {
    for (&session.jobs) |*slot| {
        const job = slot.* orelse continue;
        if (!job.done.load(.acquire)) continue;
        slot.* = null;
        defer job.destroy();
        const ok = !job.failed and job.error_len == 0;
        const code = job.error_code[0..job.error_len];
        switch (job.kind) {
            .ask => if (ok) {
                noteAsked(job.tag.companion_id.slice(), job.tag.workspace_id.slice(), job.tag.thread_id.slice());
            } else {
                var buf: [160]u8 = undefined;
                state.setSidebarNotice(std.fmt.bufPrint(&buf, "Could not ask {s}{s}{s}.", .{
                    job.tag.name.slice(),
                    if (code.len > 0) ": " else "",
                    if (code.len > 0) code else " (Verde's background service did not answer)",
                }) catch "Could not ask the companion.");
                restoreDraft(state, job);
            },
            .needs_list => {
                session.needs_in_flight = false;
                if (ok) if (job.result_json) |json| applyCardsJson(state.allocator, json);
            },
            .crew_list => {
                session.crew_in_flight = false;
                if (ok) if (job.result_json) |json| applyCrewJson(state.allocator, json);
            },
            .activity_list => {
                session.activity_in_flight = false;
                if (ok) if (job.result_json) |json| applyActivityJson(state.allocator, job.tag.companion_id.slice(), json);
            },
            .react => if (!ok) {
                // Undo the optimistic toggle.
                _ = message_reactions.toggleMine(job.tag.message_id.slice(), job.tag.emoji.slice());
                state.setSidebarNotice("That reaction did not go through.");
            },
            .memory_undo => if (!ok) {
                unforget(job.tag.memory_id.slice());
                var buf: [160]u8 = undefined;
                state.setSidebarNotice(std.fmt.bufPrint(&buf, "Could not undo that memory{s}{s}.", .{ if (code.len > 0) ": " else "", code }) catch "Could not undo that memory.");
            },
            .approve, .routine_resolve, .access_resolve, .budget_extend, .self_change_resolve, .decision_update => {
                if (job.kind == .approve and std.mem.eql(u8, code, "not_found")) {
                    state.setSidebarNotice(@import("headless").provider_types.APPROVAL_GONE);
                } else if (!ok) {
                    var buf: [160]u8 = undefined;
                    state.setSidebarNotice(std.fmt.bufPrint(&buf, "That action did not go through{s}{s}.", .{ if (code.len > 0) ": " else "", code }) catch "That action did not go through.");
                }
                // Counts, crew and the cards all move after a resolve.
                session.cards_loaded = false;
                state.companion_sync.requestList();
                state.companion_sync.requestRead(.crew, "");
            },
        }
        // Poll completions update transient cards/crew/activity or already
        // persisted daemon RPCs (`restoreDraft` marks draft dirty via `setDraft`);
        // do not schedule full `state.snapshot.replace` writes here.
    }
}

/// Puts a failed ask back in its chat's composer when that chat is still
/// focused and its draft is still empty.
fn restoreDraft(state: anytype, job: *const Job) void {
    if (job.draft.len == 0 or state.project_controller.projects.items.len == 0) return;
    const project = state.currentProject();
    const thread = state.currentThread();
    if (!std.mem.eql(u8, project.id, job.tag.workspace_id.slice())) return;
    if (thread.committed and !std.mem.eql(u8, thread.local_thread_id, job.tag.thread_id.slice())) return;
    if (state.currentDraft().len != 0) return;
    state.setDraft(job.draft);
    state.syncPaletteComposerFromDraft();
}

// ---- tests ----------------------------------------------------------------------

fn testRoster() companion_roster {
    var roster: companion_roster = .{ .loaded = true, .count = 3 };
    roster.entries[0].id.set("cmp_otto");
    roster.entries[0].name.set("Otto");
    roster.entries[1].id.set("cmp_juniper");
    roster.entries[1].name.set("Juniper");
    roster.entries[1].scope = .selected;
    roster.entries[1].scope_workspace_ids[0].set("ws_verde");
    roster.entries[1].scope_workspace_ids[1].set("ws_cloud");
    roster.entries[1].scope_workspace_count = 2;
    roster.entries[1].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[1].thread_id.set("thr_juniper");
    roster.entries[2].id.set("cmp_kai");
    roster.entries[2].name.set("Kai");
    roster.entries[2].scope = .selected;
    roster.entries[2].scope_workspace_ids[0].set("ws_site");
    roster.entries[2].scope_workspace_count = 1;
    return roster;
}

test "@ picker lists companions first with scope hints, started-by first and out-of-scope greyed" {
    const roster = testRoster();
    var out: [MAX_CANDIDATES]Candidate = undefined;
    const count = buildCandidates(&roster, .{ .workspace_id = "ws_verde", .thread_id = "thr_fix", .started_by = "cmp_juniper" }, "", &out);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(usize, 1), out[0].index);
    try std.testing.expectEqualStrings("started this chat", out[0].hint());
    try std.testing.expect(!out[0].disabled);
    try std.testing.expectEqual(@as(usize, 0), out[1].index);
    try std.testing.expectEqualStrings("All workspaces", out[1].hint());
    try std.testing.expectEqual(@as(usize, 2), out[2].index);
    try std.testing.expectEqualStrings("not in this workspace", out[2].hint());
    try std.testing.expect(out[2].disabled);

    // Without the crew link, Juniper shows its workspace count.
    const plain = buildCandidates(&roster, .{ .workspace_id = "ws_verde", .thread_id = "thr_fix" }, "", &out);
    try std.testing.expectEqual(@as(usize, 3), plain);
    try std.testing.expectEqual(@as(usize, 0), out[0].index);
    try std.testing.expectEqualStrings("2 workspaces", out[1].hint());

    // The query filters by name, prefix matches first.
    try std.testing.expectEqual(@as(usize, 1), buildCandidates(&roster, .{ .workspace_id = "ws_verde", .thread_id = "" }, "ot", &out));
    try std.testing.expectEqual(@as(usize, 0), out[0].index);
    // Path-like queries are files only.
    try std.testing.expectEqual(@as(usize, 0), buildCandidates(&roster, .{ .workspace_id = "ws_verde", .thread_id = "" }, "src/", &out));
}

test "@ picker offers no companions in a companion's own chat" {
    const roster = testRoster();
    var out: [MAX_CANDIDATES]Candidate = undefined;
    try std.testing.expectEqual(@as(usize, 0), buildCandidates(&roster, .{ .workspace_id = companion_roster.HOME_WORKSPACE_ID, .thread_id = "thr_juniper" }, "", &out));
    try std.testing.expectEqual(@as(usize, 0), buildCandidates(&roster, .{ .workspace_id = companion_roster.HOME_WORKSPACE_ID, .thread_id = "" }, "o", &out));
    try std.testing.expect(isCompanionChat(&roster, companion_roster.HOME_WORKSPACE_ID, "thr_juniper"));
    try std.testing.expect(!isCompanionChat(&roster, "ws_verde", "thr_juniper"));
}

test "@Name routing parses the longest name and builds companion.ask params" {
    var roster = testRoster();
    roster.entries[2].name.set("Kai");
    roster.count = 4;
    roster.entries[3].id.set("cmp_kai2");
    roster.entries[3].name.set("Kai Two");
    const ask = parseAsk(&roster, "  @otto, can you check whether this fix slows startup?") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), ask.index);
    try std.testing.expectEqualStrings("can you check whether this fix slows startup?", ask.text);
    const longest = parseAsk(&roster, "@Kai Two hello") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 3), longest.index);
    try std.testing.expect(parseAsk(&roster, "@Ottoman hi") == null);
    try std.testing.expect(parseAsk(&roster, "hey @Otto hi") == null);
    try std.testing.expectEqualStrings("", (parseAsk(&roster, "@Otto ") orelse return error.TestExpectedEqual).text);

    const allocator = std.testing.allocator;
    const params = try askParamsAlloc(allocator, "cmp_otto", "check this", .{ .workspace_id = "ws_verde", .thread_id = "thr_fix" });
    defer allocator.free(params);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_otto\",\"text\":\"check this\",\"context\":{\"workspace_id\":\"ws_verde\",\"thread_id\":\"thr_fix\"}}", params);
    const bare = try askParamsAlloc(allocator, "cmp_otto", "hi", .{ .workspace_id = "ws_verde", .thread_id = "" });
    defer allocator.free(bare);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_otto\",\"text\":\"hi\"}", bare);
}

test "Asked chips are per chat, newest first, one per companion" {
    reset();
    defer reset();
    noteAsked("cmp_otto", "ws_verde", "thr_fix");
    noteAsked("cmp_kai", "ws_verde", "thr_fix");
    noteAsked("cmp_otto", "ws_verde", "thr_fix");
    noteAsked("cmp_kai", "ws_cloud", "thr_other");
    noteAsked("cmp_kai", "ws_verde", "");
    var out: [4][]const u8 = undefined;
    const count = askedFrom("ws_verde", "thr_fix", &out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("cmp_otto", out[0]);
    try std.testing.expectEqualStrings("cmp_kai", out[1]);
}

test "Needs-you card actions map to their daemon requests" {
    const allocator = std.testing.allocator;
    reset();
    defer reset();
    applyCardsJson(allocator,
        \\{"cards":[
        \\ {"kind":"approval","id":"c1","companion_id":"cmp_j","title":"Fix CI flake","workspace_id":"ws","thread_id":"t1","turn_id":"turn_9","call_id":"call_3"},
        \\ {"kind":"routine_proposal","id":"c2","companion_id":"cmp_j","schedule_id":"sch_1","schedule":"0 9 * * 1-5","prompt":"check CI"},
        \\ {"kind":"workspace_request","id":"c3","companion_id":"cmp_j","request_id":"req_1","workspace_id":"ws_m","workspace_label":"verde-mobile","reason":"bump"},
        \\ {"kind":"budget","id":"c4","companion_id":"cmp_o","used":17,"limit":20,"paused":false},
        \\ {"kind":"blocked","id":"c5","companion_id":"cmp_o","workspace_id":"ws","thread_id":"t2"},
        \\ {"kind":"self_change","id":"sc_1","companion_id":"cmp_o","title":"Otto wants to become Autonomous","reason":"routines"}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 4), cards().len);
    for (cards()) |card| try std.testing.expect(card.kind != .budget and card.kind != .blocked);
    const Expect = struct { card: usize, action: CardAction, method: ?[]const u8, json: []const u8 = "" };
    const cases = [_]Expect{
        .{ .card = 0, .action = .approve, .method = METHOD_APPROVE, .json = "{\"turn_id\":\"turn_9\",\"call_id\":\"call_3\",\"decision\":\"approve\"}" },
        .{ .card = 0, .action = .deny, .method = METHOD_APPROVE, .json = "{\"turn_id\":\"turn_9\",\"call_id\":\"call_3\",\"decision\":\"deny\"}" },
        .{ .card = 0, .action = .open, .method = null },
        .{ .card = 1, .action = .approve, .method = METHOD_ROUTINE_RESOLVE, .json = "{\"id\":\"cmp_j\",\"schedule_id\":\"sch_1\",\"approve\":true}" },
        .{ .card = 1, .action = .deny, .method = METHOD_ROUTINE_RESOLVE, .json = "{\"id\":\"cmp_j\",\"schedule_id\":\"sch_1\",\"approve\":false}" },
        .{ .card = 2, .action = .allow_once, .method = METHOD_ACCESS_RESOLVE, .json = "{\"id\":\"cmp_j\",\"request_id\":\"req_1\",\"action\":\"allow_once\"}" },
        .{ .card = 2, .action = .add, .method = METHOD_ACCESS_RESOLVE, .json = "{\"id\":\"cmp_j\",\"request_id\":\"req_1\",\"action\":\"add\"}" },
        .{ .card = 2, .action = .deny, .method = METHOD_ACCESS_RESOLVE, .json = "{\"id\":\"cmp_j\",\"request_id\":\"req_1\",\"action\":\"deny\"}" },
        .{ .card = 3, .action = .approve, .method = METHOD_SELF_CHANGE_RESOLVE, .json = "{\"id\":\"cmp_o\",\"request_id\":\"sc_1\",\"approve\":true}" },
        .{ .card = 3, .action = .deny, .method = METHOD_SELF_CHANGE_RESOLVE, .json = "{\"id\":\"cmp_o\",\"request_id\":\"sc_1\",\"approve\":false}" },
    };
    for (cases) |case| {
        const request = try cardRequestAlloc(allocator, &cards()[case.card], case.action);
        if (case.method) |method| {
            const value = request orelse return error.TestExpectedEqual;
            defer allocator.free(value.params_json);
            try std.testing.expectEqualStrings(method, value.method);
            try std.testing.expectEqualStrings(case.json, value.params_json);
        } else try std.testing.expect(request == null);
    }
}

test "an approval card that is cut can only be denied or opened" {
    const allocator = std.testing.allocator;
    reset();
    defer reset();
    const long = &@as([280]u8, @splat('y'));
    applyCardsJson(allocator, "{\"cards\":[" ++
        "{\"kind\":\"approval\",\"id\":\"a\",\"summary\":\"make all\",\"cut\":false,\"turn_id\":\"t\",\"call_id\":\"c\"}," ++
        "{\"kind\":\"approval\",\"id\":\"b\",\"summary\":\"make …\\nCut. Open the chat to read all of it.\",\"cut\":true,\"turn_id\":\"t\",\"call_id\":\"c\"}," ++
        "{\"kind\":\"approval\",\"id\":\"c\",\"summary\":\"make all\",\"turn_id\":\"t\",\"call_id\":\"c\"}," ++
        "{\"kind\":\"approval\",\"id\":\"d\",\"summary\":\"" ++ long ++ "\",\"turn_id\":\"t\",\"call_id\":\"c\"}]}");
    for (cards(), [_]bool{ false, true, false, true }) |*card, cut| {
        try std.testing.expectEqual(cut, card.cut);
        try std.testing.expectEqual(cut, std.mem.endsWith(u8, card.summary.slice(), CUT));
        const approve = try cardRequestAlloc(allocator, card, .approve);
        if (approve) |request| allocator.free(request.params_json);
        try std.testing.expectEqual(cut, approve == null);
        const deny = (try cardRequestAlloc(allocator, card, .deny)).?;
        allocator.free(deny.params_json);
    }
}

test "remember tool rows yield memory id, text and topic" {
    const body =
        \\remember
        \\{"thread_id":"thr","text":"0.4 ships from \"release/0.4\"","topic":"release"}
        \\{"companion_id":"cmp_j","memory_id":"a1b2c3d4e5f60718","file":"topics/release"}
    ;
    const found = parseRemembered(true, "verde · remember", body, false) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("a1b2c3d4e5f60718", found.memory_id);
    try std.testing.expectEqualStrings("release", found.topic);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0.4 ships from \"release/0.4\"", unescapeInto(found.text, &buf));
    try std.testing.expect(parseRemembered(true, "Read", "{\"memory_id\":\"a1b2c3d4e5f60718\"}", false) == null);
    try std.testing.expect(parseRemembered(true, "remember", body, true) == null);
    try std.testing.expect(parseRemembered(false, "remember", body, false) == null);
}

test "crew start time prefers chat_opened, then created, then updated" {
    const allocator = std.testing.allocator;
    reset();
    defer reset();
    applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","attention":"approval","updated_at_ms":900},
        \\{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t2","title":"Smoke","attention":"done","created_at_ms":300,"updated_at_ms":800}]}
    );
    applyActivityJson(allocator, "cmp_j",
        \\{"events":[{"ts_ms":250,"kind":"chat_opened","thread_id":"t1","workspace_id":"ws"},{"ts_ms":200,"kind":"wake"},{"ts_ms":100,"kind":"chat_opened","thread_id":"t1","workspace_id":"ws"}]}
    );
    try std.testing.expectEqual(@as(usize, 2), crewEntries().len);
    try std.testing.expectEqual(@as(i64, 100), crewStartedAt(&crewEntries()[0]));
    try std.testing.expectEqual(@as(i64, 300), crewStartedAt(&crewEntries()[1]));
    try std.testing.expectEqual(companion_controller.Attention.approval, crewEntries()[0].attention);
    // Older daemons without created_at_ms fall back to the minted thread id timestamp
    // before updated_at_ms so daemon restart recovery never pulls old crew cards forward.
    applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700000123-abcdef01","title":"Old blocked","attention":"blocked","updated_at_ms":1796763500000}]}
    );
    try std.testing.expectEqual(@as(i64, 1_796_700_000_123), threadIdTimestampMs("cli-thread-1796700000123-abcdef01"));
    try std.testing.expectEqual(@as(i64, 0), threadIdTimestampMs("t1"));
    try std.testing.expectEqual(@as(i64, 1_796_700_000_123), crewStartedAt(&crewEntries()[0]));
    try std.testing.expect(openChatMatchesThread(true, "verde · open_chat", "{\"parent_thread_id\":\"cmp_thr\"}\n{\"local_thread_id\":\"cli-thread-1796700000123-abcdef01\"}", false, "cli-thread-1796700000123-abcdef01"));
    try std.testing.expect(!openChatMatchesThread(true, "verde · open_chat", "{\"local_thread_id\":\"cli-thread-1796700000123-abcdef01\"}", true, "cli-thread-1796700000123-abcdef01"));
    try std.testing.expect(!openChatMatchesThread(true, "verde · send_chat_message", "{\"local_thread_id\":\"cli-thread-1796700000123-abcdef01\"}", false, "cli-thread-1796700000123-abcdef01"));
}

test "Undo on a Remembered chip calls companion.memory.undo and marks it forgotten" {
    reset();
    defer reset();
    captureRequests(true);
    const State = struct {
        storage: struct { pref_path: []const u8 = "/tmp" } = .{},
        fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        fn markDirty(_: *@This()) void {}
    };
    var state: State = .{};
    undoRemember(&state, "cmp_j", "a1b2c3d4e5f60718");
    try std.testing.expect(isForgotten("a1b2c3d4e5f60718"));
    try std.testing.expectEqualStrings(METHOD_MEMORY_UNDO, capturedRequests()[0].method);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_j\",\"memory_id\":\"a1b2c3d4e5f60718\"}", capturedRequests()[0].paramsJson());
    // A second Undo does not resend.
    undoRemember(&state, "cmp_j", "a1b2c3d4e5f60718");
    try std.testing.expectEqual(@as(usize, 1), capturedRequests().len);
}

test "self tool rows map to their chips" {
    try std.testing.expectEqual(SelfTool.soul, (parseSelfTool(true, "verde · update_soul", "{\"append\":\"calm\"}", false) orelse return error.TestExpectedEqual).tool);
    try std.testing.expectEqual(SelfTool.user, (parseSelfTool(true, "Tool", "update_user\n{\"body\":\"x\"}", false) orelse return error.TestExpectedEqual).tool);
    const rename = parseSelfTool(true, "verde · update_profile", "{\"name\":\"Juno\"}", false) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SelfTool.rename, rename.tool);
    try std.testing.expectEqualStrings("Juno", rename.name);
    try std.testing.expectEqual(SelfTool.look, (parseSelfTool(true, "verde · update_profile", "{\"look\":\"moss\"}", false) orelse return error.TestExpectedEqual).tool);
    try std.testing.expectEqual(SelfTool.finish, (parseSelfTool(true, "verde · finish_setup", "{}", false) orelse return error.TestExpectedEqual).tool);
    try std.testing.expect(parseSelfTool(true, "verde · finish_setup", "{}", true) == null);
    const skill = parseSelfTool(true, "verde · remove_skill", "{\"name\":\"weekly-report\"}", false) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(SelfTool.remove_skill, skill.tool);
    try std.testing.expectEqualStrings("weekly-report", skill.name);
    try std.testing.expect(parseSelfTool(true, "Read", "{}", false) == null);
    // A refused call finishes without failing, but it changed nothing.
    const refused = "{\"ok\":false,\"error\":{\"code\":\"skill_exists\"}}";
    try std.testing.expect(parseSelfTool(true, "MCP tool", "Input:\nverde.create_skill\n\nOutput:\n" ++ refused, false) == null);
    try std.testing.expect(parseSelfTool(true, "verde.update_soul", "Output:\n{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":false}\"}]}", false) == null);
    // Only the result counts, not what the companion wrote.
    try std.testing.expect(parseSelfTool(true, "verde.update_skill", "Input:\n" ++ refused ++ "\n\nOutput:\n{\"ok\":true}", false) != null);
}

test "decision needs-you card parses metadata and dispatches snooze and dismiss" {
    const allocator = std.testing.allocator;
    reset();
    defer reset();
    applyCardsJson(allocator,
        \\{"cards":[{"kind":"decision","id":"dec_0011223344556677","decision_id":"dec_0011223344556677","companion_id":"cmp_j","title":"Cut Play internal release","summary":"Publish v1.4 now?","reason":"Waiting: Release chat paused","workspace_id":"ws1","thread_id":"t1"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), cards().len);
    const card = &cards()[0];
    try std.testing.expectEqual(CardKind.decision, card.kind);
    try std.testing.expectEqualStrings("dec_0011223344556677", card.decision_id.slice());
    try std.testing.expectEqualSlices(CardAction, &.{ .open, .snooze, .dismiss }, cardActions(card.kind));

    const snooze_req = (try cardRequestAlloc(allocator, card, .snooze)) orelse return error.TestExpectedEqual;
    defer allocator.free(snooze_req.params_json);
    try std.testing.expectEqualStrings(METHOD_DECISION_UPDATE, snooze_req.method);
    try std.testing.expect(std.mem.indexOf(u8, snooze_req.params_json, "\"action\":\"snooze\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snooze_req.params_json, "\"id\":\"dec_0011223344556677\"") != null);

    const dismiss_req = (try cardRequestAlloc(allocator, card, .dismiss)) orelse return error.TestExpectedEqual;
    defer allocator.free(dismiss_req.params_json);
    try std.testing.expect(std.mem.indexOf(u8, dismiss_req.params_json, "\"action\":\"dismiss\"") != null);
}

test "composer_mentions poll for read-only jobs does not mark snapshot persistence dirty" {
    reset();
    defer reset();
    const page = std.heap.page_allocator;
    const job = try page.create(Job);
    job.* = .{
        .kind = .needs_list,
        .tag = .{},
        .done = std.atomic.Value(bool).init(true),
        .pref_path = try page.dupe(u8, "/tmp"),
        .params_json = try page.dupe(u8, "{}"),
        .draft = try page.dupe(u8, ""),
        .result_json = try page.dupe(u8, "{\"cards\":[]}"),
    };
    session.jobs[0] = job;
    session.needs_in_flight = true;

    const State = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        dirty_calls: usize = 0,
        project_controller: struct {
            projects: struct { items: []const u8 = &.{} } = .{},
        } = .{},
        companion_sync: struct {
            fn requestList(_: *@This()) void {}
            fn requestRead(_: *@This(), _: anytype, _: []const u8) void {}
        } = .{},
        fn currentProject(_: *@This()) struct { id: []const u8 = "" } {
            return .{};
        }
        fn currentThread(_: *@This()) struct { committed: bool = false, local_thread_id: []const u8 = "" } {
            return .{};
        }
        fn currentDraft(_: *@This()) []const u8 {
            return "";
        }
        fn setDraft(_: *@This(), _: []const u8) void {}
        fn syncPaletteComposerFromDraft(_: *@This()) void {}
        fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        fn markDirty(self: *@This()) void {
            self.dirty_calls += 1;
        }
    };
    var state: State = .{};
    poll(&state);
    try std.testing.expect(!session.needs_in_flight);
    try std.testing.expectEqual(@as(usize, 0), state.dirty_calls);
}
