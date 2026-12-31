//! Detached workspace projection, ported from web store.ts. No desktop mirrors.
const std = @import("std");
const host = @import("host.zig");
const store = @import("headless").store_protocol;
const repo_identity = @import("verde_remote").repo_identity;
const A = std.mem.Allocator;
const V = std.json.Value;
const eq = host.eq;
pub const Pane = struct {
    id: []const u8,
    workspace_id: []const u8,
    kind: []const u8,
    title: []const u8,
    thread_id: ?[]const u8 = null,
    terminal_id: ?[]const u8 = null,
    status: []const u8 = "idle",
    attention: bool = false,
    started_at_ms: ?i64 = null,
    can_stop: bool = false,
    /// K-17 thread attention (unread, needs_approval, blocked, failed).
    attention_kind: ?[]const u8 = null,
    /// Counts toward "needs you" (attention.zig `needs`): an approval or input wait.
    /// `attention` also covers unread completions and failures; this never does.
    needs_you: bool = false,
    /// attention.zig `ChatState` (needs_you, running, failed, unread, idle) on Home and Workspaces
    /// panes; terminals are running or idle. Null where the core did not classify the pane.
    state: ?[]const u8 = null,
    /// Agent provider of a TUI running in a terminal pane (desktop `agent_provider`).
    provider: ?[]const u8 = null,
    orchestration_subtitle: []const u8 = "",
    /// See `ThreadSummary.orchestrating_label`.
    orchestrating_label: []const u8 = "",
};
pub const ThreadSummary = struct {
    workspace_id: []const u8,
    thread_id: []const u8,
    title: []const u8,
    provider: []const u8,
    model: ?[]const u8,
    cwd: ?[]const u8,
    open: bool,
    archived: bool,
    last_activity_at_ms: ?i64,
    status: []const u8,
    history_bucket: []const u8,
    /// False for a draft that never sent a message; lists hide it like the desktop sidebar.
    committed: bool = true,
    /// attention.zig `ChatState` on Workspaces threads and History items; null elsewhere
    /// (the chat screen's own summary).
    state: ?[]const u8 = null,
    orchestration_subtitle: []const u8 = "",
    pinned: bool = false,
    pinned_at_ms: ?i64 = null,
    reviewed_at_ms: ?i64 = null,
    reviewed_by: ?[]const u8 = null,
    /// True when a human initiated this chat (daemon-derived, with legacy-host fallback).
    /// Nullable so pre-upgrade cached views omit it and fall back to legacy thread-id rules.
    human_initiated: ?bool = null,
    /// "Orchestrating: 2 chats working" while linked chats work for this one, else "". Rows show
    /// the orchestrating icon exactly when this is non-empty, with it as the accessibility label.
    orchestrating_label: []const u8 = "",
};
pub const Workspace = struct {
    workspace_id: []const u8,
    label: []const u8,
    path: []const u8,
    open: bool,
    panes: []const Pane,
    threads: []const ThreadSummary,
    /// Switcher identity (docs/workspace-switcher-sidebar.md): semantic icon slot 0..15.
    icon_index: u8 = 0,
    /// Theme color slot 0..7; the UI rotates its accent hue by `color_index * 45`.
    color_index: u8 = 0,
    /// True when the daemon row pins `icon_index`; false means automatic (hash).
    icon_custom: bool = false,
    /// True when the daemon row pins `color_index`; false means automatic (hash).
    color_custom: bool = false,
    /// max(last local focus, newest thread activity); null when neither is known.
    recency_ms: ?i64 = null,
    /// 0 = most recently used; the switcher lists workspaces in this order.
    recency_rank: u32 = 0,
    /// Repository manifest from `core.snapshot`; empty for daemons that predate it.
    repositories: []const Repository = &.{},
    /// Normalized `origin` of the `primary` repository (`repo_identity`), used to
    /// group checkouts across machines; null without a mappable origin.
    group_key: ?[]const u8 = null,
    /// The host's "No workspace" workspace: general chats not tied to a project
    /// folder. Clients list it first and label it as such.
    no_workspace: bool = false,
};

/// `workspace_id` a platform sends to start a chat with "No workspace".
pub const NO_WORKSPACE = "@no-workspace";
pub const NO_WORKSPACE_LABEL = "No workspace";
/// Generations of the fixed `workspace.create` request key. A managed workspace's
/// id is the hash of its request key, so every client derives the same id. The
/// daemon keeps receipts forever, so once a removed "No workspace" leaves its key
/// conflicting, the next generation's key creates a fresh one.
pub const NO_WORKSPACE_GENERATIONS = 8;
pub fn noWorkspaceKey(buffer: []u8, generation: u8) []const u8 {
    if (generation == 0) return std.fmt.bufPrint(buffer, "verde:no-workspace", .{}) catch unreachable;
    return std.fmt.bufPrint(buffer, "verde:no-workspace:{d}", .{generation}) catch unreachable;
}
/// Whether `workspace_id` is a host's "No workspace" managed workspace.
pub fn isNoWorkspace(workspace_id: []const u8) bool {
    var key: [32]u8 = undefined;
    var id: [16]u8 = undefined;
    for (0..NO_WORKSPACE_GENERATIONS) |generation| {
        const hashed = std.fmt.bufPrint(&id, "{x}", .{std.hash.Wyhash.hash(0, noWorkspaceKey(&key, @intCast(generation)))}) catch unreachable;
        if (eq(hashed, workspace_id)) return true;
    }
    return false;
}
/// Wire shape of `workspace.list` / `core.snapshot` repository rows.
pub const Repository = store.Repository;
pub const RepositoryBinding = store.RepositoryBinding;
/// Wall-clock time the user last focused a workspace on this client.
pub const FocusStamp = struct { workspace_id: []const u8, at_ms: i64 };
/// Turn activity this device observed for a thread (wall ms). Hosts do not always bump
/// `last_activity_at` for the turns they run, so summaries take the newest of both.
pub const ActivityStamp = struct { workspace_id: []const u8, thread_id: []const u8, at_ms: i64 };
/// FNV-1a 32-bit over the workspace id bytes; shared with desktop and web.
pub fn identityHash(id: []const u8) u32 {
    var h: u32 = 0x811C9DC5;
    for (id) |b| h = (h ^ b) *% 0x01000193;
    return h;
}
pub fn iconIndex(id: []const u8) u8 {
    return @intCast(identityHash(id) % 16);
}
pub fn colorIndex(id: []const u8) u8 {
    return @intCast((identityHash(id) >> 8) % 8);
}
/// A daemon-stored identity override, or null (automatic) when absent, null or out of range.
pub fn identityOverride(ws: V, key: []const u8, slots: u8) ?u8 {
    const n = num(get(ws, key)) orelse return null;
    return if (n >= 0 and n < slots) @intCast(n) else null;
}
pub const Models = struct {
    workspaces: []const Workspace,
    active: []const Pane,
    history: []const ThreadSummary,
};
pub fn get(v: V, key: []const u8) V {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn str(v: V) []const u8 {
    return if (v == .string) v.string else "";
}
pub fn s(v: V, key: []const u8) []const u8 {
    return str(get(v, key));
}
pub fn rows(v: V) []const V {
    return if (v == .array) v.array.items else &.{};
}
pub fn num(v: V) ?i64 {
    return if (v == .integer) v.integer else null;
}
pub fn uint(v: V) ?u64 {
    return switch (v) {
        .integer => if (v.integer >= 0) @intCast(v.integer) else null,
        .number_string => std.fmt.parseInt(u64, v.number_string, 10) catch null,
        else => null,
    };
}
pub fn yes(v: V) bool {
    return v == .bool and v.bool;
}
fn nullable(v: V) ?[]const u8 {
    return if (v == .string) v.string else null;
}
/// Lenient manifest parse: rows without an id are skipped, so one bad row never
/// hides the rest. Strings borrow from `ws`.
pub fn repositories(a: A, ws: V) error{OutOfMemory}![]const Repository {
    const items = rows(get(ws, "repositories"));
    var out: std.ArrayList(Repository) = .empty;
    for (items) |row| {
        const id = s(row, "repository_id");
        if (id.len == 0) continue;
        var bindings: std.ArrayList(RepositoryBinding) = .empty;
        for (rows(get(row, "bindings"))) |b| {
            const runtime_id = s(b, "runtime_id");
            const root_path = s(b, "root_path");
            if (runtime_id.len == 0 or root_path.len == 0) continue;
            try bindings.append(a, .{ .runtime_id = runtime_id, .root_path = root_path, .availability = fallback(s(b, "availability"), "available") });
        }
        try out.append(a, .{ .repository_id = id, .label = fallback(s(row, "label"), id), .vcs_identity = nullable(get(row, "vcs_identity")), .default_branch = nullable(get(row, "default_branch")), .bindings = try bindings.toOwnedSlice(a) });
    }
    return out.toOwnedSlice(a);
}
/// `repo_identity` key of the `primary` repository's origin, or null.
pub fn groupKey(a: A, repos: []const Repository) error{OutOfMemory}!?[]const u8 {
    for (repos) |repo| {
        if (!eq(repo.repository_id, store.PRIMARY_REPOSITORY_ID)) continue;
        const identity = repo.vcs_identity orelse return null;
        return repo_identity.normalizeAlloc(a, identity);
    }
    return null;
}
fn fallback(v: []const u8, other: []const u8) []const u8 {
    return if (v.len != 0) v else other;
}
fn active(status: []const u8) bool {
    for ([_][]const u8{ "working", "waiting", "accepted", "running", "waiting_approval" }) |item| {
        if (eq(status, item)) return true;
    }
    return false;
}
fn turnFor(turns: V, ws: []const u8, id: []const u8) V {
    var result: V = .null;
    for (rows(turns)) |turn| {
        if (eq(s(turn, "workspace_id"), ws) and eq(s(turn, "local_thread_id"), id) and (result == .null or (num(get(turn, "started_at_ms")) orelse 0) > (num(get(result, "started_at_ms")) orelse 0))) result = turn;
    }
    return result;
}
pub fn boolOpt(v: V) ?bool {
    return if (v == .bool) v.bool else null;
}

/// Authoritative daemon flag when present; for older hosts that omit
/// `human_initiated`, exclude structurally automated thread IDs and the
/// companion workspace so legacy hosts immediately filter out agent, MCP,
/// scheduled, remote-companion, and subagent chats.
pub fn isHumanInitiated(workspace_id: []const u8, thread_id: []const u8, explicit: ?bool) bool {
    if (explicit) |value| return value;
    if (eq(workspace_id, "verde-companions")) return false;
    if (std.mem.startsWith(u8, thread_id, "cli-thread-") or
        std.mem.startsWith(u8, thread_id, "remote-thread-") or
        std.mem.startsWith(u8, thread_id, "schedule-thread-") or
        std.mem.startsWith(u8, thread_id, "daemon-thread-") or
        std.mem.startsWith(u8, thread_id, "companion-thread-") or
        std.mem.startsWith(u8, thread_id, "subagent:"))
        return false;
    return true;
}

fn summary(ws: []const u8, t: V, turns: V, now: i64, activity: []const ActivityStamp) ThreadSummary {
    const sec = store.threadActivitySeconds(num(get(t, "last_activity_at")));
    const id = s(t, "local_thread_id");
    var ms = if (sec) |n| std.math.mul(i64, n, 1000) catch null else null;
    // The thread's turns (start or finish) and this device's observations count as activity.
    for (rows(turns)) |turn| {
        if (!eq(s(turn, "workspace_id"), ws) or !eq(s(turn, "local_thread_id"), id)) continue;
        inline for (.{ "started_at_ms", "finished_at_ms" }) |key| if (num(get(turn, key))) |at| if (at > 0) {
            ms = @max(ms orelse at, at);
        };
    }
    for (activity) |stamp| if (eq(stamp.workspace_id, ws) and eq(stamp.thread_id, id)) {
        ms = @max(ms orelse stamp.at_ms, stamp.at_ms);
    };
    const age = @as(i128, now) - @as(i128, ms orelse 0);
    return .{ .workspace_id = ws, .thread_id = s(t, "local_thread_id"), .title = fallback(s(t, "title"), "Chat"), .provider = fallback(s(t, "provider"), "opencode"), .model = nullable(get(t, "model_ref")), .cwd = nullable(get(t, "cwd")), .open = !eqFalse(get(t, "open")), .archived = yes(get(t, "archived")), .pinned = yes(get(t, "pinned")), .pinned_at_ms = num(get(t, "pinned_at_ms")), .reviewed_at_ms = num(get(t, "reviewed_at_ms")), .reviewed_by = nullable(get(t, "reviewed_by")), .human_initiated = isHumanInitiated(ws, id, boolOpt(get(t, "human_initiated"))), .committed = !eqFalse(get(t, "committed")), .last_activity_at_ms = ms, .status = fallback(s(turnFor(turns, ws, s(t, "local_thread_id")), "status"), "idle"), .history_bucket = if (age < 86_400_000) "Today" else if (age < 604_800_000) "This week" else "Older" };
}
fn eqFalse(v: V) bool {
    return v == .bool and !v.bool;
}
pub fn parseWorkspaceLayout(a: A, json: V) host.ApiError!V {
    if (json != .string or json.string.len == 0) return .null;
    const value = host.parse(a, json.string) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .null;
    };
    return if (get(value, "panes") == .array) value else .null;
}
/// Preserve omitted controls, including explicit nulls, from snapshot then previous catalog.
pub fn mergeThreadCatalogSettings(a: A, listed: V, snapshot: V, previous: V) host.ApiError!V {
    var out = listed;
    if (out != .object) return error.InvalidArgument;
    inline for (.{ "reasoning_effort", "reasoning_variant", "fast_mode", "access_mode", "human_initiated" }) |key| {
        if (!out.object.contains(key)) {
            const source = if (snapshot != .null) snapshot else previous;
            if (source == .object) {
                if (source.object.get(key)) |value| try out.object.put(a, key, value);
            }
        }
    }
    return out;
}
fn chat(a: A, ws: []const u8, t: V, turns: V) !Pane {
    const id = s(t, "local_thread_id");
    const turn = turnFor(turns, ws, id);
    const status = fallback(s(turn, "status"), "idle");
    return .{ .id = try std.fmt.allocPrint(a, "{s}:chat:{s}", .{ ws, id }), .workspace_id = ws, .kind = "chat", .title = fallback(s(t, "title"), "Chat"), .thread_id = id, .status = status, .attention = eq(status, "waiting_approval"), .started_at_ms = num(get(turn, "started_at_ms")), .can_stop = active(status) };
}
fn sessionMatches(session: V, ws: V) bool {
    const path = if (get(session, "workspace_path") != .null) s(session, "workspace_path") else s(session, "cwd");
    if (std.mem.startsWith(u8, path, "/")) {
        var buffer: [16]u8 = undefined;
        const hashed = std.fmt.bufPrint(&buffer, "{x}", .{std.hash.Wyhash.hash(0, path)}) catch unreachable;
        if (eq(hashed, s(ws, "workspace_id"))) return true;
    } else if (eq(s(session, "workspace_id"), s(ws, "workspace_id"))) return true;
    return path.len > 0 and eq(path, s(ws, "path"));
}
fn sessionId(session: V) []const u8 {
    return fallback(s(session, "session_id"), s(session, "id"));
}
fn sessionTitle(session: V) []const u8 {
    const label = std.mem.trim(u8, s(session, "label"), " \t\r\n");
    const command = std.mem.trim(u8, s(session, "command"), " \t\r\n");
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n");
    const binary = std.fs.path.basename(words.next() orelse "");
    if (label.len != 0 and !eq(label, "Shell") and !eq(label, "Terminal")) return label;
    if (binary.len != 0 and !eq(binary, "fish") and !eq(binary, "bash") and !eq(binary, "zsh") and !eq(binary, "sh")) return binary;
    return fallback(label, fallback(binary, "Terminal"));
}
/// Mirrors the desktop sidebar's `providerFromComm`.
fn providerFromComm(comm: []const u8) ?[]const u8 {
    if (eq(comm, "claude")) return "claude";
    if (eq(comm, "codex")) return "codex";
    if (eq(comm, "opencode") or eq(comm, "opencode2")) return "opencode";
    if (std.mem.startsWith(u8, comm, "cursor") or eq(comm, "agent")) return "cursor";
    if (eq(comm, "grok")) return "grok";
    if (eq(comm, "amp")) return "amp";
    if (eq(comm, "fx")) return "fx";
    if (eq(comm, "agy")) return "antigravity";
    if (eq(comm, "muse") or std.mem.startsWith(u8, comm, "muse-bin-")) return "muse";
    return null;
}
fn surfaceFor(surfaces: V, id: []const u8) V {
    for (rows(surfaces)) |surface| {
        if (eq(s(surface, "session_id"), id)) return surface;
    }
    return .null;
}
/// Terminal pane with the desktop's agent identity: the foreground program
/// names the provider; the hook-written surface state supplies status/title.
/// A daemon that reports the foreground program also tells us when the agent
/// has exited (a shell is foreground), so a stale surface row is ignored.
fn terminal(a: A, ws: []const u8, session: V, surfaces: V) !Pane {
    const id = sessionId(session);
    const running = yes(get(session, "running"));
    const reports_foreground = session == .object and session.object.contains("foreground_process");
    const comm = s(session, "foreground_process");
    const from_comm = if (running) providerFromComm(comm) else null;
    var surface: V = if (running) surfaceFor(surfaces, id) else .null;
    const surface_provider = nullable(get(surface, "provider"));
    if (reports_foreground) {
        if (from_comm == null) surface = .null;
        if (from_comm != null and surface_provider != null and !eq(from_comm.?, surface_provider.?)) surface = .null;
    }
    const provider = from_comm orelse nullable(get(surface, "provider"));
    const surface_status = s(surface, "status");
    const working = eq(s(session, "status"), "working") or eq(surface_status, "working");
    const waiting = !working and eq(surface_status, "waiting");
    const title = fallback(std.mem.trim(u8, s(surface, "title"), " \t\r\n"), if (from_comm != null) comm else sessionTitle(session));
    return .{ .id = try std.fmt.allocPrint(a, "{s}:term:{s}", .{ ws, id }), .workspace_id = ws, .kind = "terminal", .title = title, .terminal_id = id, .status = if (working) "working" else if (waiting) "waiting" else if (running) "idle" else "exited", .attention = working or waiting, .provider = provider };
}
fn hasThread(panes: []const Pane, id: []const u8) bool {
    for (panes) |p| {
        if (p.thread_id) |t| {
            if (eq(t, id)) return true;
        }
    }
    return false;
}
fn hasSession(panes: []const Pane, id: []const u8) bool {
    for (panes) |p| {
        if (p.terminal_id) |t| {
            if (eq(t, id)) return true;
        }
    }
    return false;
}
fn subagent(id: []const u8) bool {
    return std.mem.startsWith(u8, id, "subagent:");
}
fn recent(_: void, l: V, r: V) bool {
    const x = store.threadActivitySeconds(num(get(l, "last_activity_at"))) orelse 0;
    const y = store.threadActivitySeconds(num(get(r, "last_activity_at"))) orelse 0;
    return if (x == y) std.mem.lessThan(u8, s(l, "local_thread_id"), s(r, "local_thread_id")) else x > y;
}
pub fn panesForWorkspace(a: A, ws: V, threads: []const V, sessions: V, surfaces: V, turns: V) host.ApiError![]const Pane {
    const wid = s(ws, "workspace_id");
    var panes: std.ArrayList(Pane) = .empty;
    const layout = try parseWorkspaceLayout(a, get(ws, "workspace_layout_json"));
    if (layout != .null) {
        for (rows(get(layout, "panes")), 0..) |p, index| {
            const kind = s(p, "kind");
            if (eq(kind, "chat") and num(get(p, "thread")) != null) {
                var found: V = .null;
                // Persisted layout binding: identity, provider identity, title+ordinal, title, ordinal.
                for (0..5) |pass| {
                    for (threads) |t| {
                        const match = switch (pass) {
                            0 => s(p, "local_thread_id").len > 0 and eq(s(p, "local_thread_id"), s(t, "local_thread_id")),
                            1 => s(p, "provider_thread_id").len > 0 and eq(s(p, "provider_thread_id"), s(t, "provider_thread_id")),
                            2 => s(p, "title").len > 0 and eq(s(p, "title"), s(t, "title")) and num(get(p, "thread")) == num(get(t, "sort_index")),
                            3 => s(p, "title").len > 0 and eq(s(p, "title"), s(t, "title")),
                            else => s(p, "title").len == 0 and num(get(p, "thread")) == num(get(t, "sort_index")),
                        };
                        if (match) {
                            found = t;
                            break;
                        }
                    }
                    if (found != .null) break;
                }
                if (found != .null and (!yes(get(found, "archived")) or s(p, "title").len > 0)) {
                    if (!hasThread(panes.items, s(found, "local_thread_id"))) {
                        var projected = try chat(a, wid, found, turns);
                        const title = s(p, "title");
                        const placeholder = eq(title, "New Chat") or eq(title, "New chat") or eq(title, "New thread");
                        if (title.len > 0 and !placeholder) projected.title = title;
                        try panes.append(a, projected);
                    }
                } else if (s(p, "title").len > 0) try panes.append(a, .{ .id = try std.fmt.allocPrint(a, "{s}:chat:placeholder:{d}", .{ wid, num(get(p, "id")) orelse @as(i64, @intCast(index)) }), .workspace_id = wid, .kind = "chat", .title = s(p, "title") });
            } else if (eq(kind, "terminal") and num(get(p, "dock")) != null) {
                var found: V = .null;
                for (rows(sessions)) |session| {
                    if (sessionMatches(session, ws) and num(get(session, "dock_id")) == num(get(p, "dock")) and sessionId(session).len > 0) {
                        found = session;
                        break;
                    }
                }
                if (found != .null) {
                    if (!hasSession(panes.items, sessionId(found))) try panes.append(a, try terminal(a, wid, found, surfaces));
                } else try panes.append(a, .{ .id = try std.fmt.allocPrint(a, "{s}:dock:{d}", .{ wid, num(get(p, "dock")).? }), .workspace_id = wid, .kind = "terminal", .title = fallback(s(p, "title"), fallback(s(p, "purpose"), "Terminal")), .status = "unavailable" });
            } else if (eq(kind, "browser")) try panes.append(a, .{ .id = try std.fmt.allocPrint(a, "{s}:browser:{d}", .{ wid, num(get(p, "id")) orelse @as(i64, @intCast(index)) }), .workspace_id = wid, .kind = "browser", .title = "Browser", .status = "unavailable" });
        }
        for (threads) |t| {
            const id = s(t, "local_thread_id");
            if (!yes(get(t, "archived")) and !subagent(id) and !hasThread(panes.items, id) and std.mem.startsWith(u8, id, "web-thread-") and !eqFalse(get(t, "open")) and !eqFalse(get(t, "committed"))) try panes.append(a, try chat(a, wid, t, turns));
        }
    } else {
        const sorted = try a.dupe(V, threads);
        std.mem.sort(V, sorted, {}, recent);
        var count: usize = 0;
        for (sorted) |t| {
            if (yes(get(t, "archived")) or subagent(s(t, "local_thread_id"))) continue;
            if (count == 16) break;
            try panes.append(a, try chat(a, wid, t, turns));
            count += 1;
        }
    }
    for (rows(sessions)) |session| {
        if (sessionMatches(session, ws) and sessionId(session).len > 0 and !hasSession(panes.items, sessionId(session)) and (yes(get(session, "running")) or eq(s(session, "status"), "working"))) try panes.append(a, try terminal(a, wid, session, surfaces));
    }
    return panes.toOwnedSlice(a);
}
fn attentionOrder(_: void, l: Pane, r: Pane) bool {
    if (l.attention != r.attention) return l.attention;
    return std.mem.lessThan(u8, l.id, r.id);
}
fn historyOrder(_: void, l: ThreadSummary, r: ThreadSummary) bool {
    const x = l.last_activity_at_ms orelse 0;
    const y = r.last_activity_at_ms orelse 0;
    if (x != y) return x > y;
    const order = std.mem.order(u8, l.workspace_id, r.workspace_id);
    return if (order == .eq) std.mem.lessThan(u8, l.thread_id, r.thread_id) else order == .lt;
}
pub fn project(a: A, snapshot: V, catalog: []const V, has_catalog: bool, now: i64) host.ApiError!Models {
    return projectFocused(a, snapshot, catalog, has_catalog, now, &.{}, &.{});
}
/// Recency order: timestamped workspaces newest first, then untimed open, then
/// untimed closed; snapshot order breaks ties (no closed-at time is synced).
fn recencyBefore(workspaces: []const Workspace, l: u32, r: u32) bool {
    const x = workspaces[l];
    const y = workspaces[r];
    if ((x.recency_ms == null) != (y.recency_ms == null)) return x.recency_ms != null;
    if (x.recency_ms) |xm| {
        if (xm != y.recency_ms.?) return xm > y.recency_ms.?;
    } else if (x.open != y.open) return x.open;
    return l < r;
}
/// Fills identity and recency fields; `focus` holds client-local selection times.
/// Slots flagged custom keep their daemon override; the rest use the id hash.
pub fn rankWorkspaces(a: A, workspaces: []Workspace, focus: []const FocusStamp) error{OutOfMemory}!void {
    const order = try a.alloc(u32, workspaces.len);
    for (workspaces, order, 0..) |*w, *o, i| {
        if (!w.icon_custom) w.icon_index = iconIndex(w.workspace_id);
        if (!w.color_custom) w.color_index = colorIndex(w.workspace_id);
        var best: ?i64 = null;
        for (w.threads) |t| if (t.last_activity_at_ms) |ms| {
            best = @max(best orelse ms, ms);
        };
        for (focus) |f| if (eq(f.workspace_id, w.workspace_id)) {
            best = @max(best orelse f.at_ms, f.at_ms);
        };
        w.recency_ms = best;
        o.* = @intCast(i);
    }
    std.mem.sort(u32, order, workspaces, recencyBefore);
    for (order, 0..) |i, rank| workspaces[i].recency_rank = @intCast(rank);
}
pub fn projectFocused(a: A, snapshot: V, catalog: []const V, has_catalog: bool, now: i64, focus: []const FocusStamp, activity: []const ActivityStamp) host.ApiError!Models {
    var workspaces: std.ArrayList(Workspace) = .empty;
    var home: std.ArrayList(Pane) = .empty;
    var history: std.ArrayList(ThreadSummary) = .empty;
    const turns = get(snapshot, "turns");
    for (rows(get(get(snapshot, "snapshot"), "workspaces"))) |ws| {
        const wid = s(ws, "workspace_id");
        var threads: std.ArrayList(V) = .empty;
        if (has_catalog) {
            for (catalog) |t| {
                if (eq(s(t, "workspace_id"), wid)) try threads.append(a, t);
            }
        } else {
            for (rows(get(ws, "threads")), 0..) |t, i| {
                var copy = try host.parse(a, try std.json.Stringify.valueAlloc(a, t, .{}));
                if (copy == .object and !copy.object.contains("sort_index")) try copy.object.put(a, "sort_index", .{ .integer = @intCast(i) });
                try threads.append(a, copy);
            }
        }
        var summaries: std.ArrayList(ThreadSummary) = .empty;
        for (threads.items) |t| {
            const item = summary(wid, t, turns, now, activity);
            try summaries.append(a, item);
            if (item.committed) try history.append(a, item);
        }
        const panes = try panesForWorkspace(a, ws, threads.items, get(snapshot, "sessions"), get(get(snapshot, "snapshot"), "surface_states"), turns);
        if (!yes(get(ws, "archived"))) {
            for (panes) |p| {
                if (p.attention or p.can_stop or eq(p.status, "working")) try home.append(a, p);
            }
        }
        const icon = identityOverride(ws, "icon_index", 16);
        const color = identityOverride(ws, "color_index", 8);
        const repos = try repositories(a, ws);
        try workspaces.append(a, .{ .workspace_id = wid, .label = fallback(s(ws, "label"), wid), .path = s(ws, "path"), .open = !yes(get(ws, "archived")), .panes = panes, .threads = try summaries.toOwnedSlice(a), .icon_index = icon orelse 0, .color_index = color orelse 0, .icon_custom = icon != null, .color_custom = color != null, .repositories = repos, .group_key = try groupKey(a, repos), .no_workspace = isNoWorkspace(wid) });
    }
    try rankWorkspaces(a, workspaces.items, focus);
    std.mem.sort(Pane, home.items, {}, attentionOrder);
    std.mem.sort(ThreadSummary, history.items, {}, historyOrder);
    return .{ .workspaces = try workspaces.toOwnedSlice(a), .active = try home.toOwnedSlice(a), .history = try history.toOwnedSlice(a) };
}
