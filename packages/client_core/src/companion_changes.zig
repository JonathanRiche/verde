//! Companions R10 change-chip detail: what exactly one self-change did. The
//! platform sends `companion_change_load` when the user taps a chip; the
//! result is cached by key (the daemon's `change_id`, or `tool:<tool_call_id>`
//! for chips whose tool result predates `change_id`) and read through the
//! `companion_change:<key>` selector. Changes are immutable except for
//! redaction, so a `companions` change only marks cached entries stale; the
//! next load re-reads them while the cached detail stays on screen. A host
//! without R10 (`method_not_found`, or a remote gateway answering
//! `forbidden`) and a tool call with no recorded change both read as
//! `legacy`, which the app shows as "Details weren't recorded…". Results
//! share the `@companion` RPC tag; `companion.zig` forwards them here.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const clone = @import("state_clone.zig");
const c = @import("companion.zig");
const add = @import("chat_catalogs.zig").append;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

/// Cached changes kept per host session (oldest dropped first).
pub const MAX_CACHED = 64;
/// Hunks and fields read from one reply (the daemon sends at most 200 hunks).
pub const MAX_HUNKS = 256;
pub const MAX_FIELDS = 32;
pub const SELECTOR_PREFIX = "companion_change:";
pub const TOOL_KEY_PREFIX = "tool:";

/// One diff line: `add` (+), `remove` (−) or `context`. `gap` marks skipped unchanged lines ("…").
pub const Hunk = struct {
    kind: []const u8 = "context",
    text: []const u8 = "",
    gap: bool = false,
};
/// One changed setting (profile, autonomy, scope or rule field). Null = absent on that side.
pub const Field = struct {
    name: []const u8 = "",
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
};
/// The daemon's change record. A file change has `file` and `hunks`; a field
/// change has `fields` (and `pending` when the user still has to approve it).
/// `unavailable` is "redacted" or "expired" when the detail is gone.
pub const Change = struct {
    id: []const u8 = "",
    companion_id: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    tool_call_id: []const u8 = "",
    turn_id: []const u8 = "",
    tool: []const u8 = "",
    target: []const u8 = "",
    op: []const u8 = "",
    created_at_ms: i64 = 0,
    summary: []const u8 = "",
    file: []const u8 = "",
    hunks: []const Hunk = &.{},
    fields: []const Field = &.{},
    before_bytes: i64 = 0,
    after_bytes: i64 = 0,
    truncated: bool = false,
    pending: bool = false,
    unavailable: []const u8 = "",
};
/// `state`: `loading` (first read), `ready` (`change` has detail), `unavailable`
/// (`reason` redacted, expired or not_found), `legacy` (no record: the change
/// predates change history, or `reason` unsupported for an older host), or
/// `error` (`error` set; loading again retries). `refreshing` is true while a
/// stale entry re-reads behind the cached detail.
pub const ChangeView = struct {
    key: []const u8 = "",
    state: []const u8 = "loading",
    reason: []const u8 = "",
    refreshing: bool = false,
    change: ?Change = null,
    @"error": ?h.LocalError = null,
};

const Entry = struct {
    view: ChangeView,
    companion_id: []const u8,
    change_id: []const u8 = "",
    tool_call_id: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    rpc_id: ?u64 = null,
    intent_id: []const u8 = "",
    stale: bool = false,
};

pub const State = struct {
    entries: []const Entry = &.{},
};

const Load = struct {
    companion_id: []const u8,
    change_id: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
};

pub fn owns(tag: []const u8) bool {
    return eq(tag, "companion_change_load");
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "companion_change_load")) return "companion_id change_id tool_call_id workspace_id thread_id";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (owns(tag)) _ = try h.decode(Load, a, event);
}

/// The cache key a load uses: the change id, else `tool:<tool_call_id>`.
pub fn keyOf(a: A, change_id: ?[]const u8, tool_call_id: ?[]const u8) E![]const u8 {
    if (change_id) |v| if (v.len > 0) return v;
    if (tool_call_id) |v| if (v.len > 0) return try std.fmt.allocPrint(a, "{s}{s}", .{ TOOL_KEY_PREFIX, v });
    return "";
}

/// Called by `companion.intent` after the online check.
pub fn intent(tx: *h.Transaction, tag: []const u8, id: []const u8, event: V) E!void {
    _ = tag;
    const a = tx.allocator();
    const r = try h.decode(Load, a, event);
    if (!c.ref(r.companion_id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
    const key = try keyOf(a, r.change_id, r.tool_call_id);
    if (key.len == 0) {
        // Nothing to look up: an event from before change history.
        try put(tx, .{ .view = .{ .key = "", .state = "legacy" }, .companion_id = r.companion_id });
        return c.receipt(tx, id, "succeeded", null);
    }
    if (!c.ref(key) or (r.change_id == null and (!c.ref(r.thread_id orelse "") or !c.ref(r.workspace_id orelse "")))) {
        return c.receipt(tx, id, "failed", c.failure("invalid_params", "This change can't be looked up."));
    }
    if (find(tx.state.companion.changes.entries, key)) |cur| {
        if (cur.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
        // Cached and current: answer from the cache (reopening the sheet).
        if (!cur.stale and (eq(cur.view.state, "ready") or eq(cur.view.state, "legacy") or eq(cur.view.state, "unavailable"))) return c.receipt(tx, id, "succeeded", null);
    }
    if (!c.scoped(&tx.state, "chat:read")) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't read chats on this host."));
    var entry: Entry = find(tx.state.companion.changes.entries, key) orelse .{ .view = .{ .key = key }, .companion_id = r.companion_id };
    entry.companion_id = r.companion_id;
    entry.change_id = r.change_id orelse "";
    entry.tool_call_id = r.tool_call_id orelse "";
    entry.workspace_id = r.workspace_id orelse "";
    entry.thread_id = r.thread_id orelse "";
    entry.intent_id = id;
    entry.stale = false;
    // Keep showing cached detail while a stale entry re-reads.
    if (entry.view.change != null and eq(entry.view.state, "ready")) {
        entry.view.refreshing = true;
    } else {
        entry.view = .{ .key = key, .state = "loading" };
    }
    entry.rpc_id = if (entry.change_id.len > 0)
        try rpc.request(tx, "companion.change.get", .{ .companion_id = entry.companion_id, .change_id = entry.change_id }, c.read)
    else
        try rpc.request(tx, "companion.change.for_tool", .{ .companion_id = entry.companion_id, .workspace_id = entry.workspace_id, .thread_id = entry.thread_id, .tool_call_id = entry.tool_call_id }, c.read);
    try put(tx, entry);
    c.receipt(tx, id, "pending", null);
}

/// Handles a change read; false when `result` is not one.
pub fn result(tx: *h.Transaction, r: rpc.Result) E!bool {
    const st = &tx.state.companion.changes;
    for (st.entries) |cur| if (cur.rpc_id != null and cur.rpc_id.? == r.id) {
        var entry = cur;
        entry.rpc_id = null;
        const intent_id = entry.intent_id;
        entry.intent_id = "";
        entry.view.refreshing = false;
        if (r.@"error") |e| {
            const code = e.rpc_code orelse e.code;
            if (c.unsupported(e)) {
                entry.view = .{ .key = entry.view.key, .state = "legacy", .reason = "unsupported" };
            } else if (eq(code, "not_found")) {
                // A tool call with no row predates change history; a lost id is gone.
                entry.view = if (entry.change_id.len == 0)
                    .{ .key = entry.view.key, .state = "legacy" }
                else
                    .{ .key = entry.view.key, .state = "unavailable", .reason = "not_found" };
            } else {
                entry.view = .{ .key = entry.view.key, .state = "error", .change = entry.view.change, .@"error" = c.named(e) };
                try put(tx, entry);
                c.receipt(tx, intent_id, "failed", entry.view.@"error");
                return true;
            }
            try put(tx, entry);
            c.receipt(tx, intent_id, "succeeded", null);
            return true;
        }
        const change = try parseChange(tx.allocator(), p.get(r.value orelse .null, "change"));
        if (change) |value| {
            entry.view = .{ .key = entry.view.key, .change = value, .state = if (value.unavailable.len > 0) "unavailable" else "ready", .reason = value.unavailable };
            try put(tx, entry);
            c.receipt(tx, intent_id, "succeeded", null);
        } else {
            entry.view = .{ .key = entry.view.key, .state = "error", .@"error" = c.failure("invalid_response", "The host returned an unreadable companion reply.") };
            try put(tx, entry);
            c.receipt(tx, intent_id, "failed", entry.view.@"error");
        }
        return true;
    };
    return false;
}

/// Live sync: a `companions` change may have redacted a cached change; the
/// next load re-reads it.
pub fn topicChanged(tx: *h.Transaction) void {
    const st = &tx.state.companion.changes;
    if (st.entries.len == 0) return;
    const out = tx.allocator().dupe(Entry, st.entries) catch return;
    for (out) |*entry| entry.stale = true;
    st.entries = out;
}

pub fn active(s: *const c.State) bool {
    return s.changes.entries.len > 0;
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (!std.mem.startsWith(u8, selector, SELECTOR_PREFIX)) return null;
    const key = selector[SELECTOR_PREFIX.len..];
    const view: ChangeView = if (find(state.companion.changes.entries, key)) |entry| entry.view else .{ .key = key, .state = "loading" };
    return try h.parseLimit(a, try h.encode(a, view), h.MAX_HTTP_INPUT);
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State, host_changed: bool, out: *[]const []const u8) E!void {
    const x = before.companion.changes.entries;
    const y = after.companion.changes.entries;
    for (y) |entry| {
        const old = find(x, entry.view.key);
        if (host_changed or old == null or !clone.equal(ChangeView, old.?.view, entry.view)) {
            try add([]const u8, a, out, try std.fmt.allocPrint(a, "{s}{s}", .{ SELECTOR_PREFIX, entry.view.key }));
        }
    }
    for (x) |entry| if (find(y, entry.view.key) == null) {
        try add([]const u8, a, out, try std.fmt.allocPrint(a, "{s}{s}", .{ SELECTOR_PREFIX, entry.view.key }));
    };
}

/// Lenient read of one daemon change: unknown fields ignored, no id = unreadable.
pub fn parseChange(a: A, v: V) E!?Change {
    if (v != .object) return null;
    const id = p.s(v, "id");
    if (id.len == 0) return null;
    const detail = p.get(v, "detail");
    var hunks: []const Hunk = &.{};
    for (p.rows(p.get(detail, "hunks"))) |row| {
        if (hunks.len >= MAX_HUNKS) break;
        if (row != .object) continue;
        const kind = p.s(row, "kind");
        try add(Hunk, a, &hunks, .{
            .kind = if (eq(kind, "add") or eq(kind, "remove")) kind else "context",
            .text = p.s(row, "text"),
            .gap = p.yes(p.get(row, "gap")),
        });
    }
    var fields: []const Field = &.{};
    for (p.rows(p.get(detail, "fields"))) |row| {
        if (fields.len >= MAX_FIELDS) break;
        if (row != .object) continue;
        try add(Field, a, &fields, .{ .name = p.s(row, "name"), .before = optional(row, "before"), .after = optional(row, "after") });
    }
    const unavailable = p.s(v, "unavailable");
    return .{
        .id = id,
        .companion_id = p.s(v, "companion_id"),
        .workspace_id = p.s(v, "workspace_id"),
        .thread_id = p.s(v, "thread_id"),
        .tool_call_id = p.s(v, "tool_call_id"),
        .turn_id = p.s(v, "turn_id"),
        .tool = p.s(v, "tool"),
        .target = p.s(v, "target"),
        .op = p.s(v, "op"),
        .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0,
        .summary = p.s(v, "summary"),
        .file = p.s(detail, "file"),
        // Never keep text a redacted or expired change might still carry.
        .hunks = if (unavailable.len > 0) &.{} else hunks,
        .fields = if (unavailable.len > 0) &.{} else fields,
        .before_bytes = p.num(p.get(detail, "before_bytes")) orelse 0,
        .after_bytes = p.num(p.get(detail, "after_bytes")) orelse 0,
        .truncated = p.yes(p.get(detail, "truncated")),
        .pending = eq(p.s(detail, "state"), "pending"),
        .unavailable = if (unavailable.len == 0) "" else if (eq(unavailable, "expired")) "expired" else "redacted",
    };
}

fn optional(v: V, name: []const u8) ?[]const u8 {
    const field = p.get(v, name);
    return if (field == .string) field.string else null;
}

fn find(list: []const Entry, key: []const u8) ?Entry {
    for (list) |entry| if (eq(entry.view.key, key)) return entry;
    return null;
}

/// Inserts or replaces an entry (most recent last), dropping the oldest idle
/// entries past `MAX_CACHED`.
fn put(tx: *h.Transaction, entry: Entry) E!void {
    const a = tx.allocator();
    const st = &tx.state.companion.changes;
    var out: []const Entry = &.{};
    for (st.entries) |cur| if (!eq(cur.view.key, entry.view.key)) try add(Entry, a, &out, cur);
    try add(Entry, a, &out, entry);
    while (out.len > MAX_CACHED) {
        var drop: ?usize = null;
        for (out, 0..) |cur, i| if (cur.rpc_id == null) {
            drop = i;
            break;
        };
        const i = drop orelse break;
        const rest = try a.alloc(Entry, out.len - 1);
        @memcpy(rest[0..i], out[0..i]);
        @memcpy(rest[i..], out[i + 1 ..]);
        out = rest;
    }
    st.entries = out;
    tx.changed = true;
}
