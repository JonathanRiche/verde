//! Live linked chats for open conversations and browse rows. All I/O is emitted through RPC.
const std = @import("std");
const h = @import("host.zig");
const p = @import("projection.zig");
const rpc = @import("rpc.zig");
const m = @import("chat_models.zig");
const add = @import("chat_catalogs.zig").append;
const OrchestratingChat = @import("headless").store_protocol.OrchestratingChat;
const eq = h.eq;
const MAX_PARENTS = 256;
/// The host's list of orchestrating chats leaves companions out.
const COMPANIONS = "verde-companions";
/// Why a chat is asked, least urgent first; a kept one only keeps its last answer.
const Rank = enum { kept, search, working, screen };
pub const Parent = struct {
    workspace_id: []const u8,
    thread_id: []const u8,
    view: m.Orchestration = .{},
    request_id: ?u64 = null,
    refresh_at: i64 = 0,
    answered_ms: i64 = 0,
    rank: Rank = .kept,
};

pub fn view(state: *const h.State, ws: []const u8, id: []const u8) m.Orchestration {
    for (state.chat.orchestration) |parent| if (eq(parent.workspace_id, ws) and eq(parent.thread_id, id)) return parent.view;
    return .{};
}

/// Accessible label of the "orchestrating" icon on a chat's row, or "" when none of its linked
/// chats is working. The host's snapshot names every such chat (companions excluded, children on
/// other machines included), so no row asks for itself; older hosts send no list.
pub fn rowLabel(a: std.mem.Allocator, state: *const h.State, ws: []const u8, id: []const u8) h.ApiError![]const u8 {
    if (id.len == 0) return "";
    for (p.rows(p.get(state.sync.snapshot, "orchestrating_chats"))) |row| {
        if (!eq(p.s(row, "workspace_id"), ws) or !eq(p.s(row, "local_thread_id"), id)) continue;
        var buf: [64]u8 = undefined;
        return a.dupe(u8, OrchestratingChat.label(&buf, p.uint(p.get(row, "working_children")) orelse 0));
    }
    return "";
}

/// Whether this chat's own agents view changed; request bookkeeping stays private.
pub fn changed(before: *const h.State, after: *const h.State, ws: []const u8, id: []const u8) bool {
    return !@import("state_clone.zig").equal(m.Orchestration, view(before, ws, id), view(after, ws, id));
}
/// Whether the chat lists change: their rows show an agents title and count approvals, nothing else.
pub fn rowsChanged(before: *const h.State, after: *const h.State) bool {
    for ([_]*const h.State{ before, after }) |state| for (state.chat.orchestration) |parent| {
        const old = view(before, parent.workspace_id, parent.thread_id);
        const new = view(after, parent.workspace_id, parent.thread_id);
        if (!eq(old.title, new.title) or old.waiting_count != new.waiting_count or old.approval_count != new.approval_count) return true;
    };
    return false;
}

pub fn pump(tx: *h.Transaction) h.ApiError!void {
    const a = tx.allocator();
    if (tx.state.auth.credential == null) {
        tx.state.chat.orchestration = &.{};
        return;
    }
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (!eq(result.intent_id orelse "", "@agents")) {
            try add(rpc.Result, a, &tx.state.rpc.results, result);
            continue;
        }
        for (@constCast(tx.state.chat.orchestration)) |*parent| {
            if (parent.request_id == null or parent.request_id.? != result.id) continue;
            parent.request_id = null;
            if (result.@"error") |failure| if (rpc.cancelled(failure)) {
                // The connection went away, not the list: asked again once it is back.
                parent.refresh_at = (tx.state.now_ms orelse 0) + 1000;
                continue;
            };
            parent.view.loading = false;
            parent.view.@"error" = result.@"error";
            if (result.@"error" == null) {
                parent.answered_ms = tx.state.wall_time_ms;
                if (p.get(result.value orelse .null, "links") == .array) {
                    parent.view = try project(a, result.value orelse .null, parent.workspace_id, tx.state.sync.catalog);
                } else parent.view.@"error" = .{ .domain = "orchestration", .code = "invalid_links", .message = "The host returned an unreadable agents list." };
            }
            const delay: i64 = if (parent.view.waiting_count > 0) 2500 else if (parent.view.links.len > 0) 6000 else 20000;
            parent.refresh_at = (tx.state.now_ms orelse 0) + delay;
            tx.changed = true;
        }
    }
    if (tx.state.lifecycle != .foreground or !tx.state.network_available or tx.state.rpc.phase != .ready) return;
    var allowed = false;
    for (tx.state.auth.credential.?.scopes) |s| allowed = allowed or eq(s, "chat:read");
    if (!allowed) return;
    try select(tx);
    var in_flight: usize = 0;
    for (tx.state.rpc.calls) |call| if (eq(call.intent_id orelse "", "@agents")) {
        in_flight += 1;
    };
    var next: ?i64 = null;
    const now = tx.state.now_ms orelse 0;
    // The chat on screen goes first and never waits for the others.
    for ([_]Rank{ .screen, .working, .search }) |rank| for (@constCast(tx.state.chat.orchestration)) |*parent| {
        if (parent.rank != rank or parent.request_id != null) continue;
        if (parent.refresh_at <= now and (rank == .screen or in_flight < 4)) {
            parent.request_id = try rpc.request(tx, "chat.links.list", .{ .workspace_id = parent.workspace_id, .parent_thread_id = parent.thread_id }, .{ .mutation = false, .intent_id = "@agents" });
            parent.view.loading = !parent.view.loaded;
            in_flight += 1;
        } else if (parent.refresh_at > now) {
            next = if (next) |old| @min(old, parent.refresh_at) else parent.refresh_at;
        }
    };
    if (next) |deadline| {
        var armed = false;
        for (tx.state.pending) |pending| if (pending.kind == .timer and eq(pending.purpose, "agents_refresh") and pending.deadline <= deadline) {
            armed = true;
        };
        if (!armed) try tx.setTimer("agents_refresh", @intCast(@min(20000, @max(1, deadline - now))));
    }
}

/// Opening or retrying the chat asks at once; `clear` also drops the last failure.
pub fn again(tx: *h.Transaction, ws: []const u8, id: []const u8, clear: bool) void {
    for (@constCast(tx.state.chat.orchestration)) |*parent| if (eq(parent.workspace_id, ws) and eq(parent.thread_id, id)) {
        parent.refresh_at = 0;
        if (clear) parent.view.@"error" = null;
    };
}

fn focused(state: *const h.State, ws: []const u8, id: []const u8) bool {
    for (state.chat.threads) |t| if (t.focused and eq(t.workspace_id, ws) and eq(t.id, id)) return true;
    return false;
}
fn open(row: std.json.Value) bool {
    return !(p.get(row, "open") == .bool and !p.yes(p.get(row, "open"))) and !p.yes(p.get(row, "archived"));
}
/// Whether a chat that isn't on screen needs asking: its row says when agents work or wait for an
/// approval. The host names the chats with working agents; older hosts don't, so all are asked.
fn worthAsking(state: *const h.State, ws: []const u8, id: []const u8) bool {
    if (state.sync.snapshot != .object) return false; // Not known yet.
    const listed = p.get(state.sync.snapshot, "orchestrating_chats");
    if (listed != .array or eq(ws, COMPANIONS)) return true;
    for (listed.array.items) |row| if (eq(p.s(row, "workspace_id"), ws) and eq(p.s(row, "local_thread_id"), id)) return true;
    return false;
}
/// Which chats are kept and asked about: the one on screen always, others while they are open.
fn select(tx: *h.Transaction) h.ApiError!void {
    const a = tx.allocator();
    const state = &tx.state;
    // A failed chat may be another chat's agent, which only that chat's links tell. Each open chat
    // is asked once after the failure.
    const failure = @import("attention.zig").lastFailure(state);
    var kept: std.ArrayList(Parent) = .empty;
    for (state.chat.orchestration) |old| {
        var parent = old;
        parent.rank = .screen;
        if (!focused(state, old.workspace_id, old.thread_id)) {
            const listed = for (state.sync.catalog) |row| {
                if (eq(p.s(row, "local_thread_id"), old.thread_id) and eq(p.s(row, "workspace_id"), old.workspace_id)) break open(row);
            } else false;
            if (!listed) continue;
            // Agents that worked at the last answer are followed to their end, also when the host's
            // list is already without them: a failed one is known by its parent's links.
            const working = worthAsking(state, old.workspace_id, old.thread_id) or parent.view.waiting_count > 0;
            parent.rank = if (working) .working else if (failure != null and parent.answered_ms <= failure.?) .search else .kept;
            if (old.rank == .kept and parent.rank != .kept) parent.refresh_at = 0;
        }
        try kept.append(a, parent);
    }
    for (state.chat.threads) |t| if (t.focused and t.id.len > 0 and !has(kept.items, t.workspace_id, t.id)) {
        // The chat on screen always gets a place.
        _ = makeRoom(&kept, .screen);
        try kept.append(a, .{ .workspace_id = t.workspace_id, .thread_id = t.id, .rank = .screen });
    };
    // Bound work on hosts with very large histories; closed history is not polled.
    for ([_]Rank{ .working, .search }) |rank| {
        if (rank == .search and failure == null) break;
        for (state.sync.catalog) |row| {
            const ws = p.s(row, "workspace_id");
            const id = p.s(row, "local_thread_id");
            if (ws.len == 0 or id.len == 0 or !open(row) or worthAsking(state, ws, id) != (rank == .working) or has(kept.items, ws, id)) continue;
            if (!makeRoom(&kept, rank)) break;
            try kept.append(a, .{ .workspace_id = ws, .thread_id = id, .rank = rank });
        }
    }
    state.chat.orchestration = kept.items;
}
/// Room for one more by dropping the least urgent, never one as urgent. A search takes free places
/// only: what it drops it would have to ask again.
fn makeRoom(kept: *std.ArrayList(Parent), rank: Rank) bool {
    if (kept.items.len < MAX_PARENTS) return true;
    if (rank == .search) return false;
    var least: usize = 0;
    for (kept.items, 0..) |parent, i| if (@backingInt(parent.rank) <= @backingInt(kept.items[least].rank)) {
        least = i;
    };
    if (@backingInt(kept.items[least].rank) >= @backingInt(rank)) return false;
    _ = kept.orderedRemove(least);
    return true;
}
fn has(list: []const Parent, ws: []const u8, id: []const u8) bool {
    for (list) |parent| if (eq(parent.thread_id, id) and eq(parent.workspace_id, ws)) return true;
    return false;
}

/// A child waiting on its owner is still active. Its private reason and
/// status must not become a human request in either native client.
pub fn projectLink(link: anytype) void {
    if (eq(link.status, "blocked")) {
        link.status = "running";
        link.summary = "";
    } else if (eq(link.status, "failed")) link.summary = "";
}

pub fn project(a: std.mem.Allocator, result: std.json.Value, ws: []const u8, catalog: []const std.json.Value) h.ApiError!m.Orchestration {
    var out: m.Orchestration = .{ .loaded = true };
    for (p.rows(p.get(result, "links"))) |row| {
        if (out.links.len >= 256) break;
        var link = std.json.parseFromValueLeaky(m.LinkedAgent, a, row, .{ .ignore_unknown_fields = true }) catch continue;
        if (link.hidden or link.local_thread_id.len == 0) continue;
        if (link.workspace_id.len == 0) link.workspace_id = ws;
        if (link.title.len == 0) link.title = "Untitled chat";
        for (catalog) |item| {
            if (eq(p.s(item, "workspace_id"), link.workspace_id) and eq(p.s(item, "local_thread_id"), link.local_thread_id)) link.model = p.s(item, "model_ref");
        }
        projectLink(&link);
        link.needs_you = eq(link.status, "waiting_approval");
        link.status_label = label(link.status);
        if (eq(link.status, "running") or link.needs_you) out.waiting_count += 1;
        if (eq(link.status, "running")) out.working_count += 1;
        if (eq(link.status, "waiting_approval")) out.approval_count += 1;
        try add(m.LinkedAgent, a, &out.links, link);
    }
    std.mem.sort(m.LinkedAgent, @constCast(out.links), {}, newer);
    try describe(a, &out);
    return out;
}
/// Desktop's agents bar counts the live turn's running provider subagents with the linked chats
/// (`collectTurnAgentsLocked`), so a chat waiting only on subagents still shows the bar.
pub fn countRunningSubagents(a: std.mem.Allocator, out: *m.Orchestration) h.ApiError!void {
    var running: u32 = 0;
    for (out.subagents) |agent| if (eq(agent.status, "running")) {
        running += 1;
    };
    if (running == 0) return;
    out.waiting_count += running;
    out.working_count += running;
    try describe(a, out);
}
fn describe(a: std.mem.Allocator, out: *m.Orchestration) h.ApiError!void {
    out.needs_you = out.approval_count > 0;
    if (out.waiting_count > 0) out.title = try std.fmt.allocPrint(a, "Waiting on {d} agent{s}", .{ out.waiting_count, if (out.waiting_count == 1) "" else "s" });
    var parts: std.ArrayList([]const u8) = .empty;
    if (out.working_count > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} working", .{out.working_count}));
    if (out.approval_count > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} needs approval", .{out.approval_count}));
    out.summary = try std.mem.join(a, " · ", parts.items);
}
fn newer(_: void, l: m.LinkedAgent, r: m.LinkedAgent) bool {
    if (l.updated_at_ms != r.updated_at_ms) return l.updated_at_ms > r.updated_at_ms;
    return std.mem.lessThan(u8, l.link_id, r.link_id);
}
/// Display label for a linked chat or subagent status.
pub fn label(status: []const u8) []const u8 {
    if (eq(status, "running") or eq(status, "blocked")) return "Working";
    if (eq(status, "waiting_approval")) return "Needs approval";
    if (eq(status, "completed")) return "Done";
    if (eq(status, "failed")) return "Failed";
    if (eq(status, "aborted")) return "Stopped";
    if (eq(status, "interrupted")) return "Interrupted";
    if (eq(status, "idle")) return "Idle";
    if (eq(status, "unknown")) return "Unknown";
    return status;
}
