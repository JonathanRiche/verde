//! "Let <companion> decide" for good: the scoped preferences (`companion_delegations`) and the
//! log of who decided what (`companion_decision_audit`), each its own selector and intent.
//! Modelled on `companion_rules.zig`: loads coalesce, a `companions` change re-reads what the
//! platform has loaded, and preference writes show at once and roll back when the host refuses.
//! A host without `companion.delegation.v1` gets no request: `supported` is false and the app
//! offers only the one-time "Let <companion> decide". Results share the `@companion` RPC tag;
//! `companion.zig` forwards them here. Sans-IO: every step is an owned `/api/rpc` call.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const clone = @import("state_clone.zig");
const c = @import("companion.zig");
const invalidText = @import("companion_rules.zig").invalidText;
const add = @import("chat_catalogs.zig").append;
const CAPABILITY = @import("headless").protocol.COMPANION_DELEGATION_CAPABILITY;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

/// The daemon's limits, enforced before a request.
pub const MAX_LABEL = 80;
pub const MAX_TYPE = 48;
pub const MAX_AUDIT_PAGE = 100;
pub const DEFAULT_AUDIT_PAGE = 50;
pub const MAX_ITEMS = 500;
/// The daemon keeps this many per companion.
pub const MAX_AUDIT = 1000;
/// Preference writes in flight; more fail with `busy`.
pub const MAX_WRITES = 8;
/// Provisional id prefix of a preference being added (replaced by the daemon's `dlg_…`).
pub const PENDING_PREFIX = "pending:";

/// One standing preference: `companion_id` decides `decision_type` questions of one workspace on
/// one machine. It never covers approvals and grants no permission.
pub const Delegation = struct {
    id: []const u8,
    companion_id: []const u8 = "",
    /// "" is this host.
    runtime_id: []const u8 = "",
    workspace_id: []const u8 = "",
    workspace_label: []const u8 = "",
    decision_type: []const u8 = "",
    label: []const u8 = "",
    enabled: bool = true,
    revision: i64 = 1,
    /// The question it was remembered from, "" when added by hand.
    source_decision_id: []const u8 = "",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    pending: bool = false,
};
/// `companion_id` null lists every companion's. `supported` is false on a host without
/// `companion.delegation.v1`: hide the manager and every "Remember" box there.
pub const DelegationsView = struct {
    companion_id: ?[]const u8 = null,
    loaded: bool = false,
    loading: bool = false,
    supported: bool = false,
    items: []const Delegation = &.{},
    /// Preference ids with a write in flight.
    busy_ids: []const []const u8 = &.{},
    @"error": ?h.LocalError = null,
};
/// One line of the log. `event` is `delegated_once`, `decided_delegated`, `decided_by_preference`,
/// `decided_autonomy`, `resolved_by_companion`, `escalated`, `escalation_refused`, `returned`,
/// `review_stalled`, `preference_created`, `preference_changed`, `preference_revoked`, or newer.
/// `reason` is the escalation reason or refusal code. The thread is "" for a private chat.
pub const AuditItem = struct {
    id: []const u8,
    companion_id: []const u8 = "",
    event: []const u8 = "",
    runtime_id: []const u8 = "",
    workspace_id: []const u8 = "",
    workspace_label: []const u8 = "",
    decision_type: []const u8 = "",
    delegation_id: []const u8 = "",
    decision_id: []const u8 = "",
    title: []const u8 = "",
    summary: []const u8 = "",
    reason: []const u8 = "",
    source_thread_id: []const u8 = "",
    source_message_id: []const u8 = "",
    created_at_ms: i64 = 0,
};
/// Newest first. For the next page send `companion_decision_audit` with the last item's
/// `created_at_ms` and `id` as `before_ms` and `before_id`.
pub const AuditView = struct {
    companion_id: ?[]const u8 = null,
    loaded: bool = false,
    loading: bool = false,
    supported: bool = false,
    has_more: bool = false,
    items: []const AuditItem = &.{},
    @"error": ?h.LocalError = null,
};

const Read = struct {
    rpc_id: ?u64 = null,
    intent_id: []const u8 = "",
    dirty: bool = false,
    /// The read in flight is an older page to append.
    older: bool = false,
};
/// A write in flight with what to restore if the daemon refuses it.
const Write = struct {
    rpc_id: u64,
    intent_id: []const u8,
    delete: bool,
    /// The row's id (a new preference's provisional id).
    id: []const u8,
    before: ?Delegation = null,
};

pub const State = struct {
    /// `supported` of both views is filled in by `query`.
    list: DelegationsView = .{},
    audit: AuditView = .{},
    list_read: Read = .{},
    audit_read: Read = .{},
    writes: []const Write = &.{},
    /// The host named the capability but not the methods (a gateway from before them).
    refused: bool = false,
};

const Load = struct { companion_id: ?[]const u8 = null };
const Upsert = struct {
    companion_id: []const u8,
    id: ?[]const u8 = null,
    runtime_id: ?[]const u8 = null,
    workspace_id: []const u8,
    decision_type: []const u8,
    label: ?[]const u8 = null,
    enabled: ?bool = null,
    revision: ?i64 = null,
};
const Delete = struct { companion_id: []const u8, id: []const u8 };
const AuditLoad = struct { companion_id: ?[]const u8 = null, before_ms: ?i64 = null, before_id: ?[]const u8 = null, limit: ?u32 = null };

pub fn owns(tag: []const u8) bool {
    return receiptFields(tag) != null;
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "companion_delegations")) return "companion_id";
    if (eq(context, "companion_delegation_upsert")) return "companion_id id runtime_id workspace_id decision_type label enabled revision";
    if (eq(context, "companion_delegation_delete")) return "companion_id id";
    if (eq(context, "companion_decision_audit")) return "companion_id before_ms before_id limit";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "companion_delegations")) {
        _ = try h.decode(Load, a, event);
    } else if (eq(tag, "companion_delegation_upsert")) {
        _ = try h.decode(Upsert, a, event);
    } else if (eq(tag, "companion_delegation_delete")) {
        _ = try h.decode(Delete, a, event);
    } else if (eq(tag, "companion_decision_audit")) {
        _ = try h.decode(AuditLoad, a, event);
    }
}

pub fn supported(state: *const h.State) bool {
    if (state.companion.delegations.refused) return false;
    for (state.rpc.runtime_capabilities) |name| if (eq(name, CAPABILITY)) return true;
    return false;
}

/// Called by `companion.intent` after the online check.
pub fn intent(tx: *h.Transaction, tag: []const u8, id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const ds = &tx.state.companion.delegations;
    const reading = eq(tag, "companion_delegations") or eq(tag, "companion_decision_audit");
    if (!c.scoped(&tx.state, if (reading) "chat:read" else "chat:write"))
        return c.receipt(tx, id, "failed", c.failure("insufficient_scope", if (reading) "This phone can't read chats on this host." else "This phone can't change companions on this host."));
    if (!supported(&tx.state)) return c.receipt(tx, id, "failed", unsupported());
    if (reading) {
        const companion_id = (try h.decode(Load, a, event)).companion_id;
        if (companion_id) |cid| if (!c.ref(cid)) return c.receipt(tx, id, "failed", gone_companion);
        if (eq(tag, "companion_decision_audit")) return auditLoad(tx, id, try h.decode(AuditLoad, a, event));
        const same = sameFilter(ds.list.companion_id, companion_id);
        if (same and ds.list_read.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
        // Another companion's preferences never show under this one.
        if (!same) ds.list = .{ .companion_id = companion_id, .busy_ids = ds.list.busy_ids };
        return requestList(tx, id);
    }
    if (ds.writes.len >= MAX_WRITES) return c.receipt(tx, id, "failed", c.failure("busy", "Still saving earlier changes. Try again shortly."));
    const companion_id = p.s(event, "companion_id");
    const view = tx.state.companion.view;
    if (!c.ref(companion_id) or (view.loaded and c.find(view.companions, companion_id) == null)) return c.receipt(tx, id, "failed", gone_companion);
    if (eq(tag, "companion_delegation_delete")) return delete(tx, id, try h.decode(Delete, a, event));
    return upsert(tx, id, try h.decode(Upsert, a, event));
}

fn auditLoad(tx: *h.Transaction, id: []const u8, r: AuditLoad) E!void {
    const ds = &tx.state.companion.delegations;
    const limit = r.limit orelse DEFAULT_AUDIT_PAGE;
    if (limit == 0 or limit > MAX_AUDIT_PAGE) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Ask for 1 to 100 decisions."));
    const same = sameFilter(ds.audit.companion_id, r.companion_id);
    if (r.before_ms) |before| {
        const last = if (same and ds.audit.items.len > 0) ds.audit.items[ds.audit.items.len - 1] else null;
        // Only the page after what is shown can be appended without a gap.
        if (last == null or last.?.created_at_ms != before or !eq(last.?.id, r.before_id orelse "")) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That page of decisions can't be read."));
        if (!ds.audit.has_more or ds.audit_read.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
        return requestAudit(tx, id, limit, last);
    }
    if (same and ds.audit_read.rpc_id != null and !ds.audit_read.older) return c.receipt(tx, id, "succeeded", null);
    if (!same) ds.audit = .{ .companion_id = r.companion_id };
    return requestAudit(tx, id, limit, null);
}

fn upsert(tx: *h.Transaction, id: []const u8, r: Upsert) E!void {
    const a = tx.allocator();
    const ds = &tx.state.companion.delegations;
    if (h.device.limited(&tx.state)) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't let a companion decide."));
    const runtime_id = r.runtime_id orelse "";
    if (!c.ref(r.workspace_id) or (runtime_id.len > 0 and !c.ref(runtime_id))) return c.receipt(tx, id, "failed", c.failure("scope_required", scope_text));
    // Which types are too broad or protected is for the host to say.
    if (!typeShape(r.decision_type)) return c.receipt(tx, id, "failed", c.failure("invalid_decision_type", type_text));
    const label: ?[]const u8 = if (r.label) |v| std.mem.trim(u8, v, " \t\r\n") else null;
    if (label) |v| if (invalidText(v, MAX_LABEL)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Write a name of up to 80 bytes on one line."));
    var before: ?Delegation = null;
    if (r.id) |own| {
        if (!c.ref(own) or std.mem.startsWith(u8, own, PENDING_PREFIX)) return c.receipt(tx, id, "failed", gone);
        before = find(ds.list.items, own);
        if (shows(ds, r.companion_id)) {
            const row = before orelse return c.receipt(tx, id, "failed", gone);
            // The next change needs the revision this one gets.
            if (row.pending) return c.receipt(tx, id, "failed", c.failure("busy", "Still saving earlier changes. Try again shortly."));
        }
    }
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "companion_id", .{ .string = r.companion_id });
    if (r.id) |v| try params.put(a, "id", .{ .string = v });
    try params.put(a, "runtime_id", .{ .string = runtime_id });
    try params.put(a, "workspace_id", .{ .string = r.workspace_id });
    try params.put(a, "decision_type", .{ .string = r.decision_type });
    if (label) |v| try params.put(a, "label", .{ .string = v });
    if (r.enabled) |v| try params.put(a, "enabled", .{ .bool = v });
    // Never overwrites a change this phone has not seen.
    if (r.id != null) if (r.revision orelse if (before) |row| row.revision else null) |v| try params.put(a, "revision", .{ .integer = v });
    const rpc_id = try rpc.request(tx, "companion.delegation.upsert", V{ .object = params }, c.write);
    var next = before orelse Delegation{ .id = r.id orelse try std.fmt.allocPrint(a, "{s}{s}", .{ PENDING_PREFIX, id }), .companion_id = r.companion_id, .label = r.decision_type };
    if (!eq(next.workspace_id, r.workspace_id) or !eq(next.runtime_id, runtime_id)) next.workspace_label = "";
    next.runtime_id = runtime_id;
    next.workspace_id = r.workspace_id;
    next.decision_type = r.decision_type;
    if (label) |v| next.label = v;
    if (r.enabled) |v| next.enabled = v;
    next.pending = true;
    if (shows(ds, r.companion_id)) try put(tx, next);
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .delete = false, .id = next.id, .before = before });
}

fn delete(tx: *h.Transaction, id: []const u8, r: Delete) E!void {
    if (!c.ref(r.id) or std.mem.startsWith(u8, r.id, PENDING_PREFIX)) return c.receipt(tx, id, "failed", gone);
    const before = find(tx.state.companion.delegations.list.items, r.id);
    const rpc_id = try rpc.request(tx, "companion.delegation.delete", .{ .companion_id = r.companion_id, .id = r.id }, c.write);
    try drop(tx, r.id);
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .delete = true, .id = r.id, .before = before });
}

fn started(tx: *h.Transaction, w: Write) E!void {
    try add(Write, tx.allocator(), &tx.state.companion.delegations.writes, w);
    try syncBusy(tx);
    c.receipt(tx, w.intent_id, "pending", null);
}

/// Handles a preference or log result; false when `result` is not one.
pub fn result(tx: *h.Transaction, r: rpc.Result) E!bool {
    const ds = &tx.state.companion.delegations;
    if (ds.list_read.rpc_id != null and ds.list_read.rpc_id.? == r.id) {
        try listRead(tx, r);
        return true;
    }
    if (ds.audit_read.rpc_id != null and ds.audit_read.rpc_id.? == r.id) {
        try auditRead(tx, r);
        return true;
    }
    for (ds.writes, 0..) |w, i| if (w.rpc_id == r.id) {
        const rest = try tx.allocator().alloc(Write, ds.writes.len - 1);
        @memcpy(rest[0..i], ds.writes[0..i]);
        @memcpy(rest[i..], ds.writes[i + 1 ..]);
        ds.writes = rest;
        try written(tx, w, r);
        try syncBusy(tx);
        return true;
    };
    return false;
}

fn written(tx: *h.Transaction, w: Write, r: rpc.Result) E!void {
    const ds = &tx.state.companion.delegations;
    // A preference is in the log too, and a refusal means the list may be old.
    ds.audit_read.dirty = true;
    if (r.@"error") |e| {
        const err = named(tx, e);
        // Removing one that is already gone is what the user wanted.
        if (w.delete and eq(err.code, "not_found")) return c.receipt(tx, w.intent_id, "succeeded", null);
        // Undo the change on screen, unless another companion's list is there by now.
        if (w.before) |old| {
            if (shows(ds, old.companion_id)) try put(tx, old);
        } else try drop(tx, w.id);
        ds.list_read.dirty = true;
        return c.receipt(tx, w.intent_id, "failed", err);
    }
    if (!w.delete) {
        if (parse(p.get(r.value orelse .null, "item"))) |item| {
            if (shows(ds, item.companion_id)) {
                // The confirmed one takes the provisional one's place.
                if (!eq(item.id, w.id)) try drop(tx, w.id);
                try put(tx, item);
            }
        } else ds.list_read.dirty = true;
    }
    c.receipt(tx, w.intent_id, "succeeded", null);
}

/// Live sync: a `companions` change re-reads loaded views.
pub fn topicChanged(tx: *h.Transaction) void {
    const ds = &tx.state.companion.delegations;
    ds.list_read.dirty = true;
    ds.audit_read.dirty = true;
}

/// Re-reads dirty, loaded views, one read each at a time.
pub fn relistIfDirty(tx: *h.Transaction) E!void {
    const ds = &tx.state.companion.delegations;
    const ready = c.online(&tx.state) and c.scoped(&tx.state, "chat:read") and supported(&tx.state);
    if (settle(&ds.list_read, ds.list.loaded, ready)) try requestList(tx, "");
    if (settle(&ds.audit_read, ds.audit.loaded, ready)) try requestAudit(tx, "", MAX_AUDIT_PAGE, null);
}

fn settle(r: *Read, loaded: bool, ready: bool) bool {
    if (!r.dirty or r.rpc_id != null) return false;
    if (!loaded) {
        r.dirty = false;
        return false;
    }
    return ready;
}

pub fn active(s: *const c.State) bool {
    const ds = &s.delegations;
    return ds.list.loaded or ds.audit.loaded or ds.list_read.rpc_id != null or ds.audit_read.rpc_id != null or ds.writes.len > 0;
}

fn listView(state: *const h.State) DelegationsView {
    var view = state.companion.delegations.list;
    view.supported = supported(state);
    return view;
}
fn auditView(state: *const h.State) AuditView {
    var view = state.companion.delegations.audit;
    view.supported = supported(state);
    return view;
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (eq(selector, "companion_delegations")) return try h.parseLimit(a, try h.encode(a, listView(state)), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_decision_audit")) return try h.parseLimit(a, try h.encode(a, auditView(state)), h.MAX_HTTP_INPUT);
    return null;
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State, host_changed: bool, out: *[]const []const u8) E!void {
    if (host_changed or !clone.equal(DelegationsView, listView(before), listView(after))) try add([]const u8, a, out, "companion_delegations");
    if (host_changed or !clone.equal(AuditView, auditView(before), auditView(after))) try add([]const u8, a, out, "companion_decision_audit");
}

// ---- Reads ----

fn begin(tx: *h.Transaction, rd: *Read, intent_id: []const u8) void {
    // A superseded read settles: the new one answers it too.
    if (rd.rpc_id != null and rd.intent_id.len > 0 and !eq(rd.intent_id, intent_id)) c.receipt(tx, rd.intent_id, "succeeded", null);
    rd.* = .{ .intent_id = intent_id };
    tx.changed = true;
    c.receipt(tx, intent_id, "pending", null);
}

fn requestList(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ds = &tx.state.companion.delegations;
    const a = tx.allocator();
    begin(tx, &ds.list_read, intent_id);
    ds.list.loading = true;
    var params: std.json.ObjectMap = .empty;
    if (ds.list.companion_id) |cid| try params.put(a, "companion_id", .{ .string = cid });
    ds.list_read.rpc_id = try rpc.request(tx, "companion.delegation.list", V{ .object = params }, c.read);
}

fn requestAudit(tx: *h.Transaction, intent_id: []const u8, limit: u32, before: ?AuditItem) E!void {
    const ds = &tx.state.companion.delegations;
    const a = tx.allocator();
    begin(tx, &ds.audit_read, intent_id);
    ds.audit.loading = true;
    ds.audit_read.older = before != null;
    var params: std.json.ObjectMap = .empty;
    if (ds.audit.companion_id) |cid| try params.put(a, "companion_id", .{ .string = cid });
    if (before) |last| {
        try params.put(a, "before_ms", .{ .integer = last.created_at_ms });
        try params.put(a, "before_id", .{ .string = last.id });
    }
    try params.put(a, "limit", .{ .integer = limit });
    ds.audit_read.rpc_id = try rpc.request(tx, "companion.decision.audit.list", V{ .object = params }, c.read);
}

/// Clears the read; returns the rows, or null after an error, which it records and settles.
fn finish(tx: *h.Transaction, rd: *Read, r: rpc.Result, loading: *bool, err_slot: *?h.LocalError) ?[]const V {
    rd.rpc_id = null;
    loading.* = false;
    err_slot.* = if (r.@"error") |e|
        named(tx, e)
    else if (p.get(r.value orelse .null, "items") != .array)
        c.failure("invalid_response", "The host returned an unreadable companion reply.")
    else
        null;
    c.receipt(tx, rd.intent_id, if (err_slot.* == null) "succeeded" else "failed", err_slot.*);
    rd.intent_id = "";
    return if (err_slot.* == null) p.rows(p.get(r.value.?, "items")) else null;
}

fn listRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ds = &tx.state.companion.delegations;
    const a = tx.allocator();
    const rows = finish(tx, &ds.list_read, r, &ds.list.loading, &ds.list.@"error") orelse return;
    const shown = ds.list.items;
    ds.list.items = &.{};
    for (rows) |row| {
        if (ds.list.items.len >= MAX_ITEMS) break;
        if (parse(row)) |item| try add(Delegation, a, &ds.list.items, item);
    }
    // Writes still in flight stay on screen over this older read.
    for (ds.writes) |w| {
        if (w.delete) try drop(tx, w.id) else if (find(shown, w.id)) |row| try put(tx, row);
    }
    ds.list.loaded = true;
}

fn auditRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ds = &tx.state.companion.delegations;
    const a = tx.allocator();
    const older = ds.audit_read.older;
    const rows = finish(tx, &ds.audit_read, r, &ds.audit.loading, &ds.audit.@"error") orelse return;
    var fresh: []const AuditItem = &.{};
    for (rows) |row| if (parseAudit(row)) |item| try add(AuditItem, a, &fresh, item);
    var has_more = p.yes(p.get(r.value.?, "has_more"));
    const first, const rest = if (older) .{ ds.audit.items, fresh } else .{ fresh, ds.audit.items };
    var items = first;
    // A re-read keeps the older pages on screen when it reaches them.
    const joined = older or for (rest) |item| {
        if (findAudit(first, item.id)) break true;
    } else false;
    if (joined) {
        if (!older and rest.len > 0 and !findAudit(first, rest[rest.len - 1].id)) has_more = ds.audit.has_more;
        for (rest) |item| if (!findAudit(first, item.id)) try add(AuditItem, a, &items, item);
    }
    if (items.len >= MAX_AUDIT) {
        items = items[0..MAX_AUDIT];
        has_more = false;
    }
    ds.audit.items = items;
    ds.audit.has_more = has_more;
    ds.audit.loaded = true;
}

/// Lenient read of one preference: unknown fields ignored, a row without an id dropped.
pub fn parse(v: V) ?Delegation {
    if (v != .object or p.s(v, "id").len == 0) return null;
    return .{
        .id = p.s(v, "id"),
        .companion_id = p.s(v, "companion_id"),
        .runtime_id = p.s(v, "runtime_id"),
        .workspace_id = p.s(v, "workspace_id"),
        .workspace_label = p.s(v, "workspace_label"),
        .decision_type = p.s(v, "decision_type"),
        .label = p.s(v, "label"),
        .enabled = p.yes(p.get(v, "enabled")),
        .revision = p.num(p.get(v, "revision")) orelse 1,
        .source_decision_id = p.s(v, "source_decision_id"),
        .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0,
        .updated_at_ms = p.num(p.get(v, "updated_at_ms")) orelse 0,
    };
}

pub fn parseAudit(v: V) ?AuditItem {
    if (v != .object or p.s(v, "id").len == 0) return null;
    var out: AuditItem = .{ .id = p.s(v, "id"), .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0 };
    inline for (.{ "companion_id", "event", "runtime_id", "workspace_id", "workspace_label", "decision_type", "delegation_id", "decision_id", "title", "summary", "reason", "source_thread_id", "source_message_id" }) |name| @field(out, name) = p.s(v, name);
    return out;
}

// ---- Local list edits ----

/// Whether the loaded list is one that has this companion's preferences.
fn shows(ds: *const State, companion_id: []const u8) bool {
    return ds.list.loaded and (ds.list.companion_id == null or eq(ds.list.companion_id.?, companion_id));
}

/// Replaces the row in its place, or adds it last.
fn put(tx: *h.Transaction, item: Delegation) E!void {
    const list = &tx.state.companion.delegations.list.items;
    const a = tx.allocator();
    tx.changed = true;
    for (list.*, 0..) |row, i| if (eq(row.id, item.id)) {
        const out = try a.dupe(Delegation, list.*);
        out[i] = item;
        list.* = out;
        return;
    };
    try add(Delegation, a, list, item);
}

fn drop(tx: *h.Transaction, id: []const u8) E!void {
    const list = &tx.state.companion.delegations.list.items;
    if (find(list.*, id) == null) return;
    var out: []const Delegation = &.{};
    for (list.*) |row| if (!eq(row.id, id)) try add(Delegation, tx.allocator(), &out, row);
    list.* = out;
    tx.changed = true;
}

fn syncBusy(tx: *h.Transaction) E!void {
    const ds = &tx.state.companion.delegations;
    var ids: []const []const u8 = &.{};
    for (ds.writes) |w| try add([]const u8, tx.allocator(), &ids, w.id);
    ds.list.busy_ids = ids;
    tx.changed = true;
}

pub fn find(list: []const Delegation, id: []const u8) ?Delegation {
    for (list) |row| if (eq(row.id, id)) return row;
    return null;
}

fn findAudit(list: []const AuditItem, id: []const u8) bool {
    for (list) |row| if (eq(row.id, id)) return true;
    return false;
}

fn sameFilter(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return eq(x.?, y.?);
}

// ---- Errors ----

const gone_companion = c.failure("not_found", "This companion no longer exists.");
const gone = c.failure("not_found", "This preference no longer exists.");
const scope_text = "Choose a workspace for this preference.";
const type_text = "This kind of decision is too broad or always needs you.";

/// `[a-z0-9]+(-[a-z0-9]+)*`, 3 to 48 bytes.
fn typeShape(v: []const u8) bool {
    if (v.len < 3 or v.len > MAX_TYPE) return false;
    var words = std.mem.splitScalar(u8, v, '-');
    while (words.next()) |word| {
        if (word.len == 0) return false;
        for (word) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn unsupported() h.LocalError {
    return c.failure("unsupported", "Update verde on the computer to let companions decide similar questions.");
}

/// The local error for the daemon's; also remembers a host that lacks the methods after all.
fn named(tx: *h.Transaction, e: h.LocalError) h.LocalError {
    var out = c.named(e);
    const code = e.rpc_code orelse e.code;
    if (eq(code, "method_not_found") or eq(code, "unknown_method")) {
        tx.state.companion.delegations.refused = true;
        out = unsupported();
        out.rpc_code = e.rpc_code;
    } else if (eq(code, "conflict")) {
        out.message = "This preference changed on another device, or there already is one like it.";
    } else if (eq(code, "not_found")) {
        out.message = gone.message;
    } else if (eq(code, "scope_required")) {
        out.message = scope_text;
    } else if (eq(code, "invalid_decision_type")) {
        out.message = type_text;
    } else if (c.unsupported(e)) {
        // The host has the methods, so this is about the phone.
        out.message = "This phone can't change what companions decide.";
    }
    return out;
}
