//! K-17 per-thread attention, ported from web `notify.ts`
//! (`advanceAttention` + `notificationStatus`).
//!
//! Observations come from the sync snapshot's `turns` scope, overridden by the
//! chat engine's live turn/approval for loaded threads, plus forwarded pushes
//! (`push_received`). Existing threads seed silently; only observed work
//! transitions raise attention, and never for the focused (viewed) thread.
//! Entries persist in `vc/1/<host_id>/attention` so unread survives restarts.
const std = @import("std");
const h = @import("host.zig");
const p = @import("projection.zig");
const push = @import("push.zig");
const rpc = h.rpc;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

pub const RECORD = "attention";
pub const MAX_ENTRIES = 1024;
const MAX_NOTIFIED = 64;

pub const Kind = enum { unread, needs_approval, blocked, failed };
pub const Status = enum { idle, working, done, waiting, @"error" };
pub const Entry = struct {
    workspace_id: []const u8,
    thread_id: []const u8,
    turn_id: []const u8 = "",
    status: Status = .idle,
    attention: ?Kind = null,
    since_ms: i64 = 0,
    /// The turn is only an exchange with another chat (daemon `crew_exchange`), so it neither
    /// raises nor clears attention.
    crew: bool = false,
};
const Record = struct { version: u32 = 1, entries: []const Entry = &.{} };
pub const State = struct {
    entries: []const Entry = &.{},
    loaded: bool = false,
    load_id: ?[]const u8 = null,
    save_id: ?[]const u8 = null,
    dirty: bool = false,
    focus_workspace: []const u8 = "",
    focus_thread: []const u8 = "",
    notified: []const []const u8 = &.{},
};

/// `attention` selector item; `kind` is the attention kind.
pub const Item = struct { workspace_id: []const u8, thread_id: []const u8, turn_id: ?[]const u8, kind: Kind, status: Status, since_ms: i64, title: []const u8, deep_link: []const u8 };
/// Provider approvals appear here. Human input comes from chat.question.list.
/// `via_agent` is true only when this chat has no approval of its own and one
/// of its own waiting-approval child agents is also listed in `needs`.
pub const Need = struct { workspace_id: []const u8, thread_id: []const u8, kind: Kind, title: []const u8, deep_link: []const u8, via_agent: bool = false };
/// A chat's single state, by fixed precedence needs_you > running > failed > unread > idle:
/// `needs_you` its turn waits for an approval (also via the companion crew); `running` a
/// live turn; `failed` its latest turn failed and this device has not opened it since; `unread` it
/// finished and this device has not opened it since; `idle` anything else.
pub const ChatState = enum { needs_you, running, failed, unread, idle };
/// One classified chat. `status` is its current turn status ("" without one).
pub const Chat = struct { workspace_id: []const u8, thread_id: []const u8, title: []const u8, deep_link: []const u8, state: ChatState, status: []const u8 = "", last_activity_at_ms: ?i64 = null, human_initiated: ?bool = null };
pub const MAX_RECENT = 30;
/// `items`/`count`: every attention entry. Every chat of an open workspace lands in exactly one
/// of: `needs` (`needs_you` chats; `needs_you` is the badge count every surface shows),
/// `running`, `failed` (unacknowledged failures; like the desktop, they are listed with the
/// chats that need you but never counted in the badge), `unread_chats` (`unread` is its count)
/// or idle. `recent`: idle and unread chats, newest activity first (at most MAX_RECENT), so it
/// never repeats a chat shown under Needs you, Failed or Running.
pub const View = struct { items: []const Item, count: u32, loading: bool, needs: []const Need = &.{}, needs_you: u32 = 0, unread: u32 = 0, running: []const Chat = &.{}, running_count: u32 = 0, failed: []const Chat = &.{}, failed_count: u32 = 0, unread_chats: []const Chat = &.{}, recent: []const Chat = &.{} };

fn append(comptime T: type, a: A, slice: *[]const T, item: T) E!void {
    const next = try a.alloc(T, slice.len + 1);
    @memcpy(next[0..slice.len], slice.*);
    next[slice.len] = item;
    slice.* = next;
}
pub fn recordKey(tx: *h.Transaction) E![]const u8 {
    return std.fmt.allocPrint(tx.allocator(), "vc/1/{s}/" ++ RECORD, .{tx.state.config.host_id});
}

/// Web `notificationStatus`: approval → waiting, failed → error,
/// aborted → idle, active → working, anything else (including no turn) → done.
pub fn notificationStatus(turn_status: []const u8, approval: bool) Status {
    if (approval or eq(turn_status, "waiting_approval")) return .waiting;
    if (eq(turn_status, "failed") or eq(turn_status, "interrupted")) return .@"error";
    if (eq(turn_status, "aborted")) return .idle;
    for ([_][]const u8{ "working", "running", "accepted", "waiting", "blocked" }) |s| if (eq(turn_status, s)) return .working;
    return .done;
}
fn kindFor(status: Status) Kind {
    return switch (status) {
        .waiting => .needs_approval,
        .@"error" => .failed,
        else => .unread,
    };
}
fn pushKind(kind: Kind) []const u8 {
    return switch (kind) {
        .unread => "completed",
        .needs_approval => "approval_pending",
        .blocked => "input_needed",
        .failed => "failed",
    };
}

/// Pure transition for one thread (web `advanceAttention` rules plus a new
/// turn id arriving already settled counting as work observed).
pub fn advance(before: ?Entry, observed: Entry, focused: bool) struct { entry: Entry, raised: bool } {
    var next = observed;
    next.attention = if (before) |b| b.attention else null;
    next.since_ms = if (before) |b| b.since_ms else observed.since_ms;
    const previous: ?Status = if (before) |b| blk: {
        const new_turn = observed.turn_id.len > 0 and !eq(observed.turn_id, b.turn_id);
        break :blk if (new_turn and observed.status != .working and observed.status != .idle) .working else b.status;
    } else null;
    const news = next.attention == .unread or next.attention == .failed;
    const settles = observed.status == .working or observed.status == .idle or (observed.crew and observed.status == .done);
    if (focused or next.attention == .blocked or (settles and !(observed.crew and news))) next.attention = null;
    if (observed.crew and observed.status == .done) return .{ .entry = next, .raised = false };
    const needs = if (previous) |b| (b == .working and (observed.status == .done or observed.status == .waiting or observed.status == .@"error")) or
        (b == .waiting and (observed.status == .done or observed.status == .@"error")) else false;
    if (needs and !focused) {
        next.attention = kindFor(observed.status);
        next.since_ms = observed.since_ms;
        return .{ .entry = next, .raised = true };
    }
    return .{ .entry = next, .raised = false };
}

fn focusedOn(tx: *h.Transaction, ws: []const u8, thread: []const u8) bool {
    const s = &tx.state.attention;
    return tx.state.lifecycle == .foreground and s.focus_thread.len > 0 and eq(s.focus_workspace, ws) and eq(s.focus_thread, thread);
}
fn find(entries: []const Entry, ws: []const u8, thread: []const u8) ?usize {
    for (entries, 0..) |e, i| if (eq(e.workspace_id, ws) and eq(e.thread_id, thread)) return i;
    return null;
}
fn same(x: Entry, y: Entry) bool {
    return eq(x.turn_id, y.turn_id) and x.status == y.status and x.attention == y.attention and x.since_ms == y.since_ms and x.crew == y.crew;
}

const Thread = struct { workspace_id: []const u8, thread: V, label: []const u8 };
/// Threads as the projection lists them: catalog when present, else snapshot.
fn threads(a: A, state: *const h.State) E![]const Thread {
    var out: std.ArrayList(Thread) = .empty;
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |ws| {
        const wid = p.s(ws, "workspace_id");
        const label = if (p.s(ws, "label").len > 0) p.s(ws, "label") else wid;
        if (state.sync.has_catalog) {
            for (state.sync.catalog) |t| if (eq(p.s(t, "workspace_id"), wid)) try out.append(a, .{ .workspace_id = wid, .thread = t, .label = label });
        } else for (p.rows(p.get(ws, "threads"))) |t| try out.append(a, .{ .workspace_id = wid, .thread = t, .label = label });
    }
    return out.items;
}
/// Advance only on a complete view of workspaces and turns.
fn observable(state: *const h.State) bool {
    const snap = state.sync.snapshot;
    if (p.get(snap, "turns") != .array or p.get(p.get(snap, "snapshot"), "workspaces") != .array) return false;
    for (p.rows(p.get(snap, "incomplete_scopes"))) |scope| if (scope == .string and (eq(scope.string, "turns") or eq(scope.string, "workspaces"))) return false;
    return true;
}

/// A thread's current turn: the newest sync turn, led by the chat engine's turn
/// for a loaded thread. `live` is set when the engine's turn won.
/// `crew`: the turn is, or was with nothing in it for the human, an exchange with another chat.
const Current = struct { turn_id: []const u8 = "", status: []const u8 = "", approval: bool = false, live: bool = false, crew: bool = false };
fn current(state: *const h.State, ws: []const u8, thread_id: []const u8) Current {
    var out: Current = .{};
    var started: i64 = std.math.minInt(i64);
    for (p.rows(p.get(state.sync.snapshot, "turns"))) |turn| {
        if (!eq(p.s(turn, "workspace_id"), ws) or !eq(p.s(turn, "local_thread_id"), thread_id)) continue;
        const at = p.num(p.get(turn, "started_at_ms")) orelse 0;
        if (out.turn_id.len > 0 and at <= started) continue;
        started = at;
        out.turn_id = p.s(turn, "turn_id");
        out.status = p.s(turn, "status");
        out.crew = if (eq(out.status, "completed")) p.yes(p.get(turn, "quiet")) else p.get(turn, "crew_exchange") == .object;
    }
    for (state.chat.threads) |t| {
        if (!eq(t.workspace_id, ws) or !eq(t.id, thread_id)) continue;
        const live = t.turn orelse break;
        // The engine's tail usually leads sync for its own turn, but an idle
        // or stalled tail must not mask a turn sync already saw settle, nor a
        // newer turn started elsewhere. A focused thread is tailed live, so
        // its resolved approval wins over sync's stale `waiting_approval`.
        const same_turn = eq(live.turn_id, out.turn_id);
        const settled_by_sync = same_turn and !t.focused and notificationStatus(out.status, false) != .working and notificationStatus(live.status, false) == .working;
        const later = if (live.started_at_ms) |at| at > started else false;
        if (out.turn_id.len == 0 or (same_turn and !settled_by_sync) or (!same_turn and later)) {
            out = .{ .turn_id = live.turn_id, .status = live.status, .approval = if (t.approval) |pending| eq(pending.turn_id, live.turn_id) else false, .live = true, .crew = live.crew };
        }
        break;
    }
    return out;
}
fn observe(tx: *h.Transaction, ws: []const u8, thread_id: []const u8) Entry {
    const turn = current(&tx.state, ws, thread_id);
    return .{ .workspace_id = ws, .thread_id = thread_id, .turn_id = turn.turn_id, .status = notificationStatus(turn.status, turn.approval), .since_ms = tx.state.wall_time_ms, .crew = turn.crew };
}

pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.attention;
    if (tx.state.auth.removal.wiping or tx.state.lifecycle == .stopped) return;
    if (!s.loaded) {
        if (s.load_id == null and tx.state.sync.snapshot != .null) {
            const key = try recordKey(tx);
            const id = try tx.emit("secure_store_get", .{ .key = key });
            try tx.track(.store_get, id, key);
            s.load_id = id;
        }
        return;
    }
    // Returning to the foreground on a focused thread counts as viewing it.
    clearFocused(tx);
    if (observable(&tx.state)) try step(tx);
    if (s.dirty and s.save_id == null) try save(tx);
}

fn threadHumanInitiated(state: *const h.State, ws: []const u8, thread_id: []const u8) bool {
    if (state.sync.has_catalog) {
        for (state.sync.catalog) |t| {
            if (eq(p.s(t, "workspace_id"), ws) and eq(p.s(t, "local_thread_id"), thread_id)) {
                return p.isHumanInitiated(ws, thread_id, p.boolOpt(p.get(t, "human_initiated")));
            }
        }
    }
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| {
        if (!eq(p.s(w, "workspace_id"), ws)) continue;
        for (p.rows(p.get(w, "threads"))) |t| {
            if (eq(p.s(t, "local_thread_id"), thread_id)) {
                return p.isHumanInitiated(ws, thread_id, p.boolOpt(p.get(t, "human_initiated")));
            }
        }
    }
    for (state.chat.threads) |t| {
        if (eq(t.workspace_id, ws) and eq(t.id, thread_id)) {
            return p.isHumanInitiated(ws, thread_id, t.metadata.human_initiated);
        }
    }
    return p.isHumanInitiated(ws, thread_id, null);
}

/// A failed child reports to its owner; a completed automated chat never enters
/// human unread/to-review counts or notifications. Check at read time too,
/// because the link or thread origin can arrive after a restored attention record.
fn visibleKind(state: *const h.State, entry: Entry) ?Kind {
    const kind = entry.attention orelse return null;
    if (kind == .blocked) return null;
    if (kind == .unread and !threadHumanInitiated(state, entry.workspace_id, entry.thread_id)) return null;
    if (kind != .failed) return kind;
    for (state.companion.view.crew.links) |link| {
        if (eq(link.workspace_id, entry.workspace_id) and eq(link.local_thread_id, entry.thread_id)) return null;
    }
    for (state.companion.panels.crew_index.crew) |link| {
        if (eq(link.workspace_id, entry.workspace_id) and eq(link.thread_id, entry.thread_id)) return null;
    }
    for (state.chat.orchestration) |parent| {
        for (parent.view.links) |link| {
            if (eq(link.workspace_id, entry.workspace_id) and eq(link.local_thread_id, entry.thread_id)) return null;
        }
    }
    return kind;
}

/// Whether a kept failure is shown or hidden now because its parent became known or left.
pub fn failuresChanged(before: *const h.State, after: *const h.State) bool {
    for (after.attention.entries) |entry| if (entry.attention == .failed and visibleKind(before, entry) != visibleKind(after, entry)) return true;
    return false;
}

/// When the newest chat shown as failed did: on its own, or an agent whose parent isn't known yet.
pub fn lastFailure(state: *const h.State) ?i64 {
    var last: ?i64 = null;
    for (state.attention.entries) |entry| if (visibleKind(state, entry) == .failed) {
        last = @max(last orelse entry.since_ms, entry.since_ms);
    };
    return last;
}

fn finishedOnHost(state: *const h.State, ws: []const u8, thread_id: []const u8) bool {
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "chat_completions"))) |row| {
        if (eq(p.s(row, "workspace_id"), ws) and eq(p.s(row, "local_thread_id"), thread_id)) return true;
    }
    return false;
}

fn step(tx: *h.Transaction) E!void {
    const a = tx.allocator();
    const s = &tx.state.attention;
    var next: std.ArrayList(Entry) = .empty;
    var changed = false;
    for (try threads(a, &tx.state)) |t| {
        const thread_id = p.s(t.thread, "local_thread_id");
        if (thread_id.len == 0 or find(next.items, t.workspace_id, thread_id) != null) continue;
        const before_index = find(s.entries, t.workspace_id, thread_id);
        if (before_index == null and next.items.len >= MAX_ENTRIES) continue;
        const before: ?Entry = if (before_index) |i| s.entries[i] else null;
        var observed = observe(tx, t.workspace_id, thread_id);
        // A consumed turn leaves the snapshot; keep attributing to the last turn.
        // An exchange with another chat that left before its end was seen is news only when the
        // host lists the chat as finished: it doesn't when every answer went to the other chat.
        if (observed.turn_id.len == 0 and before != null) {
            observed.turn_id = before.?.turn_id;
            observed.crew = before.?.crew and !finishedOnHost(&tx.state, t.workspace_id, thread_id);
        }
        var result = advance(before, observed, focusedOn(tx, t.workspace_id, thread_id));
        result.entry.attention = visibleKind(&tx.state, result.entry);
        try next.append(a, result.entry);
        if (before == null or !same(before.?, result.entry)) changed = true;
        if (result.raised) try notify(tx, result.entry, t);
    }
    if (next.items.len != s.entries.len) changed = true;
    if (!changed) return;
    s.entries = next.items;
    s.dirty = true;
    tx.changed = true;
}

fn notify(tx: *h.Transaction, entry: Entry, t: Thread) E!void {
    const a = tx.allocator();
    const kind = entry.attention orelse return;
    const s = &tx.state.attention;
    const host_id = tx.state.config.host_id;
    const id = try push.dedupeKey(a, host_id, entry.turn_id, pushKind(kind));
    for (s.notified) |seen| if (eq(seen, id)) return;
    try remember(tx, id);
    const title = p.s(t.thread, "title");
    // Web `notificationBody`.
    const body = switch (kind) {
        .needs_approval => "Needs approval",
        .failed => "Turn failed",
        .blocked => return,
        .unread => try std.fmt.allocPrint(a, "Reply ready in {s}", .{t.label}),
    };
    const actions: []const []const u8 = switch (kind) {
        .unread => &.{ "open", "reply" },
        .blocked => return,
        .needs_approval => &.{ "open", "approve", "deny" },
        .failed => &.{"open"},
    };
    _ = try tx.emit("notify", .{ .notification_id = id, .kind = pushKind(kind), .title = if (title.len > 0) title else push.GENERIC_TITLE, .body = body, .target = .{ .host_id = host_id, .workspace_id = entry.workspace_id, .thread_id = entry.thread_id }, .actions = actions });
}
fn remember(tx: *h.Transaction, id: []const u8) E!void {
    const s = &tx.state.attention;
    if (s.notified.len >= MAX_NOTIFIED) s.notified = s.notified[s.notified.len - MAX_NOTIFIED + 1 ..];
    try append([]const u8, tx.allocator(), &s.notified, id);
}

fn save(tx: *h.Transaction) E!void {
    const s = &tx.state.attention;
    const key = try recordKey(tx);
    const bytes = try h.encode(tx.allocator(), Record{ .entries = s.entries });
    const id = try tx.emit("secure_store_put", .{ .key = key, .value_base64 = try rpc.encodeBase64(tx.allocator(), bytes) });
    try tx.track(.store_put, id, key);
    s.save_id = id;
    s.dirty = false;
}

pub fn complete(tx: *h.Transaction, pending: h.Pending, event: V) E!bool {
    const s = &tx.state.attention;
    if (s.save_id != null and eq(s.save_id.?, pending.id)) {
        s.save_id = null;
        // A failed write is retried with the next change; attention stays in memory.
        if ((try h.field(event, "error")) != .null) s.dirty = true;
        return true;
    }
    if (s.load_id == null or !eq(s.load_id.?, pending.id)) return false;
    s.load_id = null;
    s.loaded = true;
    tx.changed = true;
    const stored = try h.field(event, "value_base64");
    if ((try h.field(event, "error")) != .null or stored != .string) return true;
    const a = tx.allocator();
    const bytes = @import("auth.zig").decode64(a, stored.string) catch return true;
    const record = std.json.parseFromSliceLeaky(Record, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return true;
    };
    if (record.version != 1) return true;
    // Pushes received while loading are newer than the stored copy.
    var merged: std.ArrayList(Entry) = .empty;
    try merged.appendSlice(a, s.entries);
    for (record.entries) |e| {
        // Older clients persisted input_needed by turn. It can outlive both
        // the card and its link. Discard even before a complete sync arrives.
        if (e.attention == .blocked) {
            s.dirty = true;
            continue;
        }
        if (merged.items.len >= MAX_ENTRIES) break;
        if (e.workspace_id.len == 0 or e.thread_id.len == 0 or find(merged.items, e.workspace_id, e.thread_id) != null) continue;
        try merged.append(a, e);
    }
    s.entries = merged.items;
    return true;
}

/// Observes `focus`/`thread_open`; viewing a thread clears its attention.
pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!eq(tag, "focus") and !eq(tag, "thread_open")) return;
    const s = &tx.state.attention;
    const thread = p.get(event, "thread_id");
    if (thread != .string or p.get(event, "workspace_id") != .string) {
        if (eq(tag, "focus")) {
            s.focus_workspace = "";
            s.focus_thread = "";
        }
        return;
    }
    s.focus_workspace = p.s(event, "workspace_id");
    s.focus_thread = thread.string;
    clearFocused(tx);
}
fn clearFocused(tx: *h.Transaction) void {
    const s = &tx.state.attention;
    if (s.focus_thread.len == 0 or tx.state.lifecycle != .foreground) return;
    const i = find(s.entries, s.focus_workspace, s.focus_thread) orelse return;
    if (s.entries[i].attention == null) return;
    @constCast(s.entries)[i].attention = null;
    s.dirty = true;
    tx.changed = true;
}

/// A decrypted push forwarded by the platform (`vc_push_open` output).
/// Records the attention without waiting for sync and suppresses a duplicate
/// in-app `notify`. Input pushes only refresh the platform's question list.
/// They must never replace a pending approval or seed another thread badge.
pub fn received(tx: *h.Transaction, event: V) E!void {
    if (eq(p.s(event, "kind"), "input_needed")) return;
    const r = try h.decode(struct { workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8, kind: []const u8 }, tx.allocator(), event);
    for ([_][]const u8{ r.workspace_id, r.thread_id, r.turn_id, r.kind }) |text| if (text.len == 0 or text.len > 256) return error.InvalidArgument;
    const s = &tx.state.attention;
    if (tx.state.auth.removal.wiping or tx.state.auth.credential == null) return;
    const status: Status, const kind: ?Kind = if (eq(r.kind, "completed")) .{ .done, .unread } else if (eq(r.kind, "failed")) .{ .@"error", .failed } else if (eq(r.kind, "approval_pending")) .{ .waiting, .needs_approval } else if (eq(r.kind, "aborted")) .{ .idle, null } else return;
    const focused = focusedOn(tx, r.workspace_id, r.thread_id);
    const suppress_unread = kind == .unread and !threadHumanInitiated(&tx.state, r.workspace_id, r.thread_id);
    const entry: Entry = .{ .workspace_id = r.workspace_id, .thread_id = r.thread_id, .turn_id = r.turn_id, .status = status, .attention = if (focused or suppress_unread) null else kind, .since_ms = tx.state.wall_time_ms };
    if (kind) |k| try remember(tx, try push.dedupeKey(tx.allocator(), tx.state.config.host_id, r.turn_id, pushKind(k)));
    if (find(s.entries, r.workspace_id, r.thread_id)) |i| {
        @constCast(s.entries)[i] = entry;
    } else {
        if (s.entries.len >= MAX_ENTRIES) return;
        try append(Entry, tx.allocator(), &s.entries, entry);
    }
    s.dirty = true;
    tx.changed = true;
}

fn titleOf(state: *const h.State, ws: []const u8, thread: []const u8) []const u8 {
    if (state.sync.has_catalog) {
        for (state.sync.catalog) |t| if (eq(p.s(t, "workspace_id"), ws) and eq(p.s(t, "local_thread_id"), thread)) return p.s(t, "title");
    }
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| {
        if (!eq(p.s(w, "workspace_id"), ws)) continue;
        for (p.rows(p.get(w, "threads"))) |t| if (eq(p.s(t, "local_thread_id"), thread)) return p.s(t, "title");
    }
    return "";
}

fn newer(_: void, l: Item, r: Item) bool {
    if (l.since_ms != r.since_ms) return l.since_ms > r.since_ms;
    const order = std.mem.order(u8, l.workspace_id, r.workspace_id);
    return if (order == .eq) std.mem.lessThan(u8, l.thread_id, r.thread_id) else order == .lt;
}
pub fn view(a: A, state: *const h.State) E!View {
    var items: std.ArrayList(Item) = .empty;
    for (state.attention.entries) |e| {
        const kind = visibleKind(state, e) orelse continue;
        const title = titleOf(state, e.workspace_id, e.thread_id);
        try items.append(a, .{ .workspace_id = e.workspace_id, .thread_id = e.thread_id, .turn_id = if (e.turn_id.len > 0) e.turn_id else null, .kind = kind, .status = e.status, .since_ms = e.since_ms, .title = if (title.len > 0) title else "Chat", .deep_link = try push.deepLink(a, state.config.host_id, e.workspace_id, e.thread_id) });
    }
    std.mem.sort(Item, items.items, {}, newer);
    var out: View = .{ .items = items.items, .count = @intCast(items.items.len), .loading = !state.attention.loaded };
    try classifyAll(a, state, &out);
    return out;
}

/// The one chat classifier every list, badge and row uses (see `ChatState`). `kind` is why a
/// `needs_you` chat waits for approval. `via_agent` is true when `.needs_you` came only from a
/// linked child agent waiting for approval, not from the chat itself.
pub fn classify(state: *const h.State, ws: []const u8, thread_id: []const u8) struct { state: ChatState, kind: ?Kind = null, status: []const u8 = "", via_agent: bool = false } {
    const turn = current(state, ws, thread_id);
    const entry = if (find(state.attention.entries, ws, thread_id)) |i| visibleKind(state, state.attention.entries[i]) else null;
    if (turn.approval or eq(turn.status, "waiting_approval")) return .{ .state = .needs_you, .kind = .needs_approval, .status = turn.status };
    if (entry == .needs_approval) return .{ .state = .needs_you, .kind = entry, .status = turn.status };
    for (state.companion.view.crew.links) |link| {
        if (link.hidden or link.host != null or !eq(link.workspace_id, ws) or !eq(link.local_thread_id, thread_id)) continue;
        if (eq(link.status, "waiting_approval")) return .{ .state = .needs_you, .kind = .needs_approval, .status = turn.status };
    }
    const agents = @import("orchestration.zig").view(state, ws, thread_id);
    if (agents.approval_count > 0) return .{ .state = .needs_you, .kind = .needs_approval, .status = turn.status, .via_agent = true };
    if (agents.waiting_count > 0) return .{ .state = .running, .status = turn.status };
    if (turn.status.len > 0 and activeStatus(turn.status)) return .{ .state = .running, .status = turn.status };
    if (entry == .failed) return .{ .state = .failed, .status = turn.status };
    if (entry == .unread) return .{ .state = .unread, .status = turn.status };
    return .{ .state = .idle, .status = turn.status };
}
fn listedNeed(needs: []const Need, ws: []const u8, thread_id: []const u8) bool {
    for (needs) |n| if (eq(n.workspace_id, ws) and eq(n.thread_id, thread_id)) return true;
    return false;
}
fn listedChat(chats: []const Chat, ws: []const u8, thread_id: []const u8) bool {
    for (chats) |n| if (eq(n.workspace_id, ws) and eq(n.thread_id, thread_id)) return true;
    return false;
}
fn recentFirst(_: void, l: Chat, r: Chat) bool {
    const x = l.last_activity_at_ms orelse std.math.minInt(i64);
    const y = r.last_activity_at_ms orelse std.math.minInt(i64);
    if (x != y) return x > y;
    const order = std.mem.order(u8, l.workspace_id, r.workspace_id);
    return if (order == .eq) std.mem.lessThan(u8, l.thread_id, r.thread_id) else order == .lt;
}
fn hasListedWaitingAgent(state: *const h.State, needs: []const Need, ws: []const u8, thread_id: []const u8) bool {
    const agents = @import("orchestration.zig").view(state, ws, thread_id);
    for (agents.links) |link| {
        if (link.hidden or link.host != null) continue;
        if (!eq(link.status, "waiting_approval")) continue;
        if (eq(link.workspace_id, ws) and eq(link.local_thread_id, thread_id)) continue;
        if (listedNeed(needs, link.workspace_id, link.local_thread_id)) return true;
    }
    return false;
}
fn classifyAll(a: A, state: *const h.State, out: *View) E!void {
    var needs: std.ArrayList(Need) = .empty;
    var running: std.ArrayList(Chat) = .empty;
    var failed: std.ArrayList(Chat) = .empty;
    var unread: std.ArrayList(Chat) = .empty;
    var recent: std.ArrayList(Chat) = .empty;
    const Add = struct {
        fn need(al: A, s: *const h.State, list: *std.ArrayList(Need), ws: []const u8, thread_id: []const u8, kind: Kind, title: []const u8, via_agent: bool) E!void {
            if (ws.len == 0 or thread_id.len == 0 or listedNeed(list.items, ws, thread_id)) return;
            try list.append(al, .{ .workspace_id = ws, .thread_id = thread_id, .kind = kind, .title = if (title.len > 0) title else "Chat", .deep_link = try push.deepLink(al, s.config.host_id, ws, thread_id), .via_agent = via_agent });
        }
        fn chat(al: A, s: *const h.State, list: *std.ArrayList(Chat), ws: []const u8, thread_id: []const u8, st: ChatState, status: []const u8, title: []const u8, at: ?i64, human_initiated: bool) E!void {
            if (ws.len == 0 or thread_id.len == 0 or listedChat(list.items, ws, thread_id)) return;
            try list.append(al, .{ .workspace_id = ws, .thread_id = thread_id, .title = if (title.len > 0) title else "Chat", .deep_link = try push.deepLink(al, s.config.host_id, ws, thread_id), .state = st, .status = status, .last_activity_at_ms = at, .human_initiated = human_initiated });
        }
    };
    // Open workspaces' chats as the lists show them (titles and recency included).
    const listed = try @import("sync.zig").query(a, state, "workspaces");
    for (p.rows(p.get(listed, "items"))) |ws| {
        if (!p.yes(p.get(ws, "open"))) continue;
        const wid = p.s(ws, "workspace_id");
        for (p.rows(p.get(ws, "threads"))) |t| {
            if (p.yes(p.get(t, "archived"))) continue;
            const thread_id = p.s(t, "thread_id");
            const title = p.s(t, "title");
            const at = p.num(p.get(t, "last_activity_at_ms"));
            const human = p.isHumanInitiated(wid, thread_id, p.boolOpt(p.get(t, "human_initiated")));
            const c = classify(state, wid, thread_id);
            switch (c.state) {
                .needs_you => try Add.need(a, state, &needs, wid, thread_id, c.kind.?, title, c.via_agent),
                .running => try Add.chat(a, state, &running, wid, thread_id, .running, c.status, title, at, human),
                .failed => try Add.chat(a, state, &failed, wid, thread_id, .failed, c.status, title, at, human),
                .unread, .idle => {
                    if (c.state == .unread) try Add.chat(a, state, &unread, wid, thread_id, .unread, c.status, title, at, human);
                    // Drafts that never sent are not recent chats.
                    if (p.get(t, "committed") == .bool and !p.get(t, "committed").bool) continue;
                    try Add.chat(a, state, &recent, wid, thread_id, c.state, c.status, title, at, human);
                },
            }
        }
    }
    // Attention for chats sync has not listed (a push), and crew chats outside the listing.
    for (state.attention.entries) |e| {
        const kind = visibleKind(state, e) orelse continue;
        if (listedThread(state, e.workspace_id, e.thread_id)) continue;
        const title = titleOf(state, e.workspace_id, e.thread_id);
        const human = threadHumanInitiated(state, e.workspace_id, e.thread_id);
        switch (kind) {
            .blocked => continue,
            .needs_approval => try Add.need(a, state, &needs, e.workspace_id, e.thread_id, kind, title, false),
            .failed => try Add.chat(a, state, &failed, e.workspace_id, e.thread_id, .failed, "", title, null, human),
            .unread => try Add.chat(a, state, &unread, e.workspace_id, e.thread_id, .unread, "", title, null, human),
        }
    }
    for (state.companion.view.crew.links) |link| {
        if (link.hidden or link.host != null or listedThread(state, link.workspace_id, link.local_thread_id)) continue;
        if (!eq(link.status, "waiting_approval")) continue;
        try Add.need(a, state, &needs, link.workspace_id, link.local_thread_id, .needs_approval, link.title, false);
    }
    for (needs.items) |*need| {
        if (!need.via_agent) continue;
        need.via_agent = hasListedWaitingAgent(state, needs.items, need.workspace_id, need.thread_id);
    }
    std.mem.sort(Chat, recent.items, {}, recentFirst);
    out.needs = needs.items;
    out.needs_you = @intCast(needs.items.len);
    out.running = running.items;
    out.running_count = @intCast(running.items.len);
    out.failed = failed.items;
    out.failed_count = @intCast(failed.items.len);
    out.unread_chats = unread.items;
    out.unread = @intCast(unread.items.len);
    out.recent = recent.items[0..@min(recent.items.len, MAX_RECENT)];
}
/// True when sync lists the chat (its open/archived state then decides).
fn listedThread(state: *const h.State, ws: []const u8, thread_id: []const u8) bool {
    if (state.sync.has_catalog) {
        for (state.sync.catalog) |t| if (eq(p.s(t, "workspace_id"), ws) and eq(p.s(t, "local_thread_id"), thread_id)) return true;
        return false;
    }
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| {
        if (!eq(p.s(w, "workspace_id"), ws)) continue;
        for (p.rows(p.get(w, "threads"))) |t| if (eq(p.s(t, "local_thread_id"), thread_id)) return true;
    }
    return false;
}
fn openWorkspace(state: *const h.State, ws: []const u8) bool {
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| if (eq(p.s(w, "workspace_id"), ws)) return !p.yes(p.get(w, "archived"));
    return false;
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, "attention")) return null;
    return try h.parseLimit(a, try h.encode(a, try view(a, state)), h.MAX_HTTP_INPUT);
}

/// Mark chat panes with their attention kind; Home also lists unread panes.
/// Chat panes and thread rows show the current turn (`current`), so an approval
/// resolved or a turn finished in an open chat stops counting at once.
pub fn annotate(a: A, state: *const h.State, selector: []const u8, data: *V) E!void {
    if (eq(selector, "workspaces")) {
        for (p.rows(p.get(data.*, "items"))) |ws| {
            for (@constCast(p.rows(p.get(ws, "panes")))) |*pane| _ = try mark(a, state, pane);
            for (@constCast(p.rows(p.get(ws, "threads")))) |*thread| try relive(a, state, thread);
        }
        for (@constCast(p.rows(p.get(p.get(data.*, "history"), "items")))) |*thread| try relive(a, state, thread);
        return;
    }
    if (!eq(selector, "home")) return;
    var items = p.get(data.*, "items");
    if (items != .array) return;
    var kept: usize = 0;
    for (items.array.items) |*pane| {
        _ = try mark(a, state, pane);
        // Home lists active panes; one the engine saw finish leaves with its turn.
        if (eq(p.s(pane.*, "kind"), "chat") and !p.yes(p.get(pane.*, "attention")) and !p.yes(p.get(pane.*, "can_stop")) and !eq(p.s(pane.*, "status"), "working")) continue;
        items.array.items[kept] = pane.*;
        kept += 1;
    }
    items.array.shrinkRetainingCapacity(kept);
    if (state.attention.entries.len > 0) {
        const all = try @import("sync.zig").query(a, state, "workspaces");
        for (p.rows(p.get(all, "items"))) |ws| {
            if (!p.yes(p.get(ws, "open"))) continue;
            for (@constCast(p.rows(p.get(ws, "panes")))) |*pane| {
                if (!try mark(a, state, pane)) continue;
                var listed = false;
                for (items.array.items) |existing| if (eq(p.s(existing, "id"), p.s(pane.*, "id"))) {
                    listed = true;
                };
                if (!listed) try items.array.append(pane.*);
            }
        }
    }
    std.mem.sort(V, items.array.items, {}, struct {
        fn less(_: void, l: V, r: V) bool {
            const x = p.yes(p.get(l, "attention"));
            if (x != p.yes(p.get(r, "attention"))) return x;
            return std.mem.lessThan(u8, p.s(l, "id"), p.s(r, "id"));
        }
    }.less);
    try data.object.put(a, "items", items);
}
/// Projection `active` statuses (a stop button shows for these).
fn activeStatus(status: []const u8) bool {
    for ([_][]const u8{ "working", "waiting", "accepted", "running", "waiting_approval" }) |item| if (eq(status, item)) return true;
    return false;
}
/// The engine's status for a loaded thread when it leads sync; null otherwise.
fn liveStatus(state: *const h.State, ws: []const u8, thread_id: []const u8) ?[]const u8 {
    const turn = current(state, ws, thread_id);
    if (!turn.live or turn.status.len == 0) return null;
    return if (turn.approval) "waiting_approval" else turn.status;
}
fn relive(a: A, state: *const h.State, thread: *V) E!void {
    if (thread.* != .object) return;
    const ws = p.s(thread.*, "workspace_id");
    const id = p.s(thread.*, "thread_id");
    if (liveStatus(state, ws, id)) |status| try thread.object.put(a, "status", .{ .string = status });
    try thread.object.put(a, "orchestration_subtitle", .{ .string = @import("orchestration.zig").view(state, ws, id).title });
    try thread.object.put(a, "orchestrating_label", .{ .string = try @import("orchestration.zig").rowLabel(a, state, ws, id) });
    try thread.object.put(a, "state", .{ .string = @tagName(classify(state, ws, id).state) });
}
/// Applies the live turn and the attention entry; true when the pane has an attention kind.
fn mark(a: A, state: *const h.State, pane: *V) E!bool {
    if (pane.* != .object) return false;
    if (!eq(p.s(pane.*, "kind"), "chat")) {
        // Terminals and other panes: running while their process works.
        const busy = eq(p.s(pane.*, "status"), "working") or p.yes(p.get(pane.*, "can_stop"));
        try pane.object.put(a, "state", .{ .string = if (busy) "running" else "idle" });
        return false;
    }
    if (liveStatus(state, p.s(pane.*, "workspace_id"), p.s(pane.*, "thread_id"))) |status| {
        try pane.object.put(a, "status", .{ .string = status });
        try pane.object.put(a, "can_stop", .{ .bool = activeStatus(status) });
        try pane.object.put(a, "attention", .{ .bool = eq(status, "waiting_approval") });
    }
    try pane.object.put(a, "orchestration_subtitle", .{ .string = @import("orchestration.zig").view(state, p.s(pane.*, "workspace_id"), p.s(pane.*, "thread_id")).title });
    try pane.object.put(a, "orchestrating_label", .{ .string = try @import("orchestration.zig").rowLabel(a, state, p.s(pane.*, "workspace_id"), p.s(pane.*, "thread_id")) });
    const c = classify(state, p.s(pane.*, "workspace_id"), p.s(pane.*, "thread_id"));
    try pane.object.put(a, "needs_you", .{ .bool = c.state == .needs_you });
    try pane.object.put(a, "state", .{ .string = @tagName(c.state) });
    const i = find(state.attention.entries, p.s(pane.*, "workspace_id"), p.s(pane.*, "thread_id")) orelse return false;
    const kind = visibleKind(state, state.attention.entries[i]) orelse return false;
    try pane.object.put(a, "attention", .{ .bool = true });
    try pane.object.put(a, "attention_kind", .{ .string = @tagName(kind) });
    return true;
}
