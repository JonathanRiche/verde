//! Companions R9 standing rules and commitments for one open companion, each its
//! own selector (`companion_rules`, `companion_commitments`). Loads coalesce; a
//! `companions` change re-reads whatever the platform has loaded. Writes are
//! optimistic (the row changes at once and rolls back when the daemon refuses),
//! like R8 reactions. A host that predates R9 (`method_not_found`, or a remote
//! gateway answering `forbidden`) marks the view `supported = false` so the app
//! hides the feature. Results share the `@companion` RPC tag; `companion.zig`
//! forwards them here. Sans-IO: every step is an owned `/api/rpc` call.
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

/// Daemon limits (contract R9.1 / R9.3); enforced before a write.
pub const MAX_RULE_TEXT = 500;
pub const MAX_RULES = 50;
pub const MAX_COMMITMENT_TEXT = 500;
pub const MAX_COMMITMENTS = 500;
/// Rule and commitment writes in flight; more fail with `busy`.
pub const MAX_WRITES = 8;
/// Provisional id prefix of a rule being added (replaced by the daemon's `rule_…`).
pub const PENDING_PREFIX = "pending:";

/// `global` reads as "Everywhere"; `workspace` and `thread` name ids, never labels.
pub const RuleScope = enum { global, workspace, thread };
pub const CommitmentStatus = enum { open, done, dropped };

/// Where the rule came from (usually the user's message that stated it). Empty = unknown.
pub const RuleSource = struct {
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    message_id: []const u8 = "",
};
/// One standing rule. `workspace_id` is set for `workspace` and `thread` scopes,
/// `thread_id` only for `thread`. `manual_only` implies `no_watch` when enforced.
/// `pending` marks a write the daemon has not confirmed yet (a new rule's id is
/// then `pending:<intent_id>`).
pub const Rule = struct {
    id: []const u8,
    companion_id: []const u8 = "",
    scope: RuleScope = .global,
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    text: []const u8 = "",
    manual_only: bool = false,
    no_watch: bool = false,
    no_link: bool = false,
    source: RuleSource = .{},
    /// `user` or `companion` ("" when the daemon omits it).
    created_by: []const u8 = "",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    /// The daemon's display label ("Everywhere", the workspace label, "<workspace> › <chat>");
    /// a fallback for when the app can't resolve the ids itself. "" from older daemons.
    scope_label: []const u8 = "",
    pending: bool = false,
};
/// One promise the companion made ("I'll tell you when …"). Unknown statuses read as `open`.
pub const Commitment = struct {
    id: []const u8,
    companion_id: []const u8 = "",
    text: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    status: CommitmentStatus = .open,
    source_message_id: []const u8 = "",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    resolved_at_ms: i64 = 0,
    pending: bool = false,
};
/// `supported` turns false when the host predates R9; hide the Rules section then.
pub const RulesView = struct {
    companion_id: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    supported: bool = true,
    rules: []const Rule = &.{},
    /// Rule ids with a write in flight.
    busy_ids: []const []const u8 = &.{},
    @"error": ?h.LocalError = null,
};
/// `include_resolved` is what the last load asked for (done/dropped items too).
pub const CommitmentsView = struct {
    companion_id: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    supported: bool = true,
    include_resolved: bool = false,
    commitments: []const Commitment = &.{},
    busy_ids: []const []const u8 = &.{},
    @"error": ?h.LocalError = null,
};

const Read = struct {
    rpc_id: ?u64 = null,
    intent_id: []const u8 = "",
    dirty: bool = false,
};
/// A write in flight with what to restore if the daemon refuses it.
const Write = struct {
    rpc_id: u64,
    intent_id: []const u8,
    kind: []const u8,
    companion_id: []const u8,
    /// The row's id (a new rule's provisional id).
    id: []const u8,
    rule_before: ?Rule = null,
    commitment_before: ?Commitment = null,
};

pub const State = struct {
    rules: RulesView = .{},
    commitments: CommitmentsView = .{},
    rules_read: Read = .{},
    commitments_read: Read = .{},
    writes: []const Write = &.{},
};

const tags = [_][]const u8{ "companion_rules_load", "companion_rule_upsert", "companion_rule_delete", "companion_commitments_load", "companion_commitment_update" };

const RulesLoad = struct { companion_id: []const u8 };
const CommitmentsLoad = struct { companion_id: []const u8, include_resolved: ?bool = null };
const RuleUpsert = struct {
    companion_id: []const u8,
    id: ?[]const u8 = null,
    scope: []const u8,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    text: []const u8,
    manual_only: ?bool = null,
    no_watch: ?bool = null,
    no_link: ?bool = null,
    source_workspace_id: ?[]const u8 = null,
    source_thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
};
const RuleDelete = struct { companion_id: []const u8, id: []const u8 };
const CommitmentUpdate = struct { companion_id: []const u8, id: []const u8, status: ?[]const u8 = null, text: ?[]const u8 = null };

pub fn owns(tag: []const u8) bool {
    for (tags) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "companion_rules_load")) return "companion_id";
    if (eq(context, "companion_commitments_load")) return "companion_id include_resolved";
    if (eq(context, "companion_rule_upsert")) return "companion_id id scope workspace_id thread_id text manual_only no_watch no_link source_workspace_id source_thread_id source_message_id";
    if (eq(context, "companion_rule_delete")) return "companion_id id";
    if (eq(context, "companion_commitment_update")) return "companion_id id status text";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "companion_rules_load")) {
        _ = try h.decode(RulesLoad, a, event);
    } else if (eq(tag, "companion_commitments_load")) {
        _ = try h.decode(CommitmentsLoad, a, event);
    } else if (eq(tag, "companion_rule_upsert")) {
        _ = try h.decode(RuleUpsert, a, event);
    } else if (eq(tag, "companion_rule_delete")) {
        _ = try h.decode(RuleDelete, a, event);
    } else if (eq(tag, "companion_commitment_update")) {
        _ = try h.decode(CommitmentUpdate, a, event);
    }
}

/// Called by `companion.intent` after the online check.
pub fn intent(tx: *h.Transaction, tag: []const u8, id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const rs = &tx.state.companion.rules;
    if (eq(tag, "companion_rules_load") or eq(tag, "companion_commitments_load")) {
        if (!c.scoped(&tx.state, "chat:read")) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't read chats on this host."));
        const companion_id = p.s(event, "companion_id");
        if (!c.ref(companion_id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
        if (eq(tag, "companion_rules_load")) {
            if (rs.rules_read.rpc_id != null and eq(rs.rules.companion_id, companion_id)) return c.receipt(tx, id, "succeeded", null);
            // A different companion never shows the previous one's rules.
            if (!eq(rs.rules.companion_id, companion_id)) rs.rules = .{ .companion_id = companion_id, .supported = rs.rules.supported };
            return requestRules(tx, id);
        }
        const r = try h.decode(CommitmentsLoad, a, event);
        const include = r.include_resolved orelse false;
        const same = eq(rs.commitments.companion_id, companion_id);
        if (same and rs.commitments_read.rpc_id != null and rs.commitments.include_resolved == include) return c.receipt(tx, id, "succeeded", null);
        if (!same) rs.commitments = .{ .companion_id = companion_id, .supported = rs.commitments.supported };
        rs.commitments.include_resolved = include;
        return requestCommitments(tx, id);
    }
    if (!c.scoped(&tx.state, "chat:write")) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't change companions on this host."));
    if (rs.writes.len >= MAX_WRITES) return c.receipt(tx, id, "failed", c.failure("busy", "Still saving earlier changes. Try again shortly."));
    const companion_id = p.s(event, "companion_id");
    if (!c.ref(companion_id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
    const view = tx.state.companion.view;
    if (view.loaded and c.find(view.companions, companion_id) == null) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
    if (eq(tag, "companion_commitment_update")) return commitmentUpdate(tx, id, companion_id, event);
    if (!rs.rules.supported) return c.receipt(tx, id, "failed", unsupportedError());
    if (eq(tag, "companion_rule_delete")) return ruleDelete(tx, id, companion_id, event);
    return ruleUpsert(tx, id, companion_id, event);
}

fn ruleUpsert(tx: *h.Transaction, id: []const u8, companion_id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const rs = &tx.state.companion.rules;
    const r = try h.decode(RuleUpsert, a, event);
    const scope = std.meta.stringToEnum(RuleScope, r.scope) orelse return c.receipt(tx, id, "failed", c.failure("invalid_scope", "Choose everywhere, a workspace or a chat."));
    const text = std.mem.trim(u8, r.text, " \t\r\n");
    if (invalidText(text, MAX_RULE_TEXT)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Write a rule of up to 500 bytes on one line."));
    const workspace_id = r.workspace_id orelse "";
    const thread_id = r.thread_id orelse "";
    switch (scope) {
        .global => if (workspace_id.len > 0 or thread_id.len > 0) return c.receipt(tx, id, "failed", c.failure("invalid_scope", "A rule for everywhere names no workspace or chat.")),
        .workspace => if (!c.ref(workspace_id) or thread_id.len > 0) return c.receipt(tx, id, "failed", c.failure("invalid_scope", "Choose a workspace for this rule.")),
        .thread => if (!c.ref(workspace_id) or !c.ref(thread_id)) return c.receipt(tx, id, "failed", c.failure("invalid_scope", "Choose a chat for this rule.")),
    }
    inline for (.{ r.source_workspace_id, r.source_thread_id, r.source_message_id }) |ref| {
        if (ref) |v| if (v.len > 0 and !c.ref(v)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "The rule's source can't be used."));
    }
    const mine = eq(rs.rules.companion_id, companion_id) and rs.rules.loaded;
    var before: ?Rule = null;
    if (r.id) |rule_id| {
        if (!c.ref(rule_id) or std.mem.startsWith(u8, rule_id, PENDING_PREFIX)) return c.receipt(tx, id, "failed", c.failure("not_found", "This rule no longer exists."));
        if (mine) before = findRule(rs.rules.rules, rule_id) orelse return c.receipt(tx, id, "failed", c.failure("not_found", "This rule no longer exists."));
    } else if (mine and rs.rules.rules.len >= MAX_RULES) {
        return c.receipt(tx, id, "failed", c.failure("too_many_rules", "Keep at most 50 rules per companion."));
    }
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "companion_id", .{ .string = companion_id });
    if (r.id) |v| try params.put(a, "id", .{ .string = v });
    try params.put(a, "scope", .{ .string = r.scope });
    if (scope != .global) try params.put(a, "workspace_id", .{ .string = workspace_id });
    if (scope == .thread) try params.put(a, "thread_id", .{ .string = thread_id });
    try params.put(a, "text", .{ .string = text });
    if (r.manual_only) |v| try params.put(a, "manual_only", .{ .bool = v });
    if (r.no_watch) |v| try params.put(a, "no_watch", .{ .bool = v });
    if (r.no_link) |v| try params.put(a, "no_link", .{ .bool = v });
    if (r.source_workspace_id) |v| if (v.len > 0) try params.put(a, "source_workspace_id", .{ .string = v });
    if (r.source_thread_id) |v| if (v.len > 0) try params.put(a, "source_thread_id", .{ .string = v });
    if (r.source_message_id) |v| if (v.len > 0) try params.put(a, "source_message_id", .{ .string = v });
    const rpc_id = try rpc.request(tx, "companion.rule.upsert", V{ .object = params }, c.write);
    // Optimistic: show the edit (or the new rule) at once.
    const base: Rule = before orelse .{ .id = try std.fmt.allocPrint(a, "{s}{s}", .{ PENDING_PREFIX, id }), .companion_id = companion_id, .created_by = "user", .source = .{ .workspace_id = r.source_workspace_id orelse "", .thread_id = r.source_thread_id orelse "", .message_id = r.source_message_id orelse "" } };
    var next = base;
    next.scope = scope;
    next.workspace_id = if (scope == .global) "" else workspace_id;
    next.thread_id = if (scope == .thread) thread_id else "";
    next.text = text;
    if (r.manual_only) |v| next.manual_only = v;
    if (r.no_watch) |v| next.no_watch = v;
    if (r.no_link) |v| next.no_link = v;
    next.pending = true;
    if (mine) try putRule(tx, next);
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .kind = "companion_rule_upsert", .companion_id = companion_id, .id = next.id, .rule_before = before });
}

fn ruleDelete(tx: *h.Transaction, id: []const u8, companion_id: []const u8, event: V) E!void {
    const rs = &tx.state.companion.rules;
    const r = try h.decode(RuleDelete, tx.allocator(), event);
    if (!c.ref(r.id) or std.mem.startsWith(u8, r.id, PENDING_PREFIX)) return c.receipt(tx, id, "failed", c.failure("not_found", "This rule no longer exists."));
    const mine = eq(rs.rules.companion_id, companion_id) and rs.rules.loaded;
    const before = if (mine) findRule(rs.rules.rules, r.id) else null;
    const rpc_id = try rpc.request(tx, "companion.rule.delete", .{ .companion_id = companion_id, .id = r.id }, c.write);
    if (before != null) try dropRule(tx, r.id);
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .kind = "companion_rule_delete", .companion_id = companion_id, .id = r.id, .rule_before = before });
}

fn commitmentUpdate(tx: *h.Transaction, id: []const u8, companion_id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const rs = &tx.state.companion.rules;
    if (!rs.commitments.supported) return c.receipt(tx, id, "failed", unsupportedError());
    const r = try h.decode(CommitmentUpdate, a, event);
    if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This commitment no longer exists."));
    if (r.status == null and r.text == null) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Change the status or the text."));
    const status: ?CommitmentStatus = if (r.status) |v| std.meta.stringToEnum(CommitmentStatus, v) orelse return c.receipt(tx, id, "failed", c.failure("invalid_params", "Choose open, done or dropped.")) else null;
    const text: ?[]const u8 = if (r.text) |v| std.mem.trim(u8, v, " \t\r\n") else null;
    if (text) |v| if (invalidText(v, MAX_COMMITMENT_TEXT)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Write up to 500 bytes on one line."));
    const mine = eq(rs.commitments.companion_id, companion_id) and rs.commitments.loaded;
    var before: ?Commitment = null;
    if (mine) before = findCommitment(rs.commitments.commitments, r.id) orelse return c.receipt(tx, id, "failed", c.failure("not_found", "This commitment no longer exists."));
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "companion_id", .{ .string = companion_id });
    try params.put(a, "id", .{ .string = r.id });
    if (r.status) |v| try params.put(a, "status", .{ .string = v });
    if (text) |v| try params.put(a, "text", .{ .string = v });
    const rpc_id = try rpc.request(tx, "companion.commitment.update", V{ .object = params }, c.write);
    if (before) |old| {
        var next = old;
        if (status) |v| {
            next.status = v;
            next.resolved_at_ms = if (v == .open) 0 else tx.state.wall_time_ms;
        }
        if (text) |v| next.text = v;
        next.pending = true;
        try putCommitment(tx, next);
    }
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .kind = "companion_commitment_update", .companion_id = companion_id, .id = r.id, .commitment_before = before });
}

fn started(tx: *h.Transaction, w: Write) E!void {
    try add(Write, tx.allocator(), &tx.state.companion.rules.writes, w);
    try syncBusy(tx);
    c.receipt(tx, w.intent_id, "pending", null);
}

/// Handles a rules/commitments result; false when `result` is not one.
pub fn result(tx: *h.Transaction, r: rpc.Result) E!bool {
    const rs = &tx.state.companion.rules;
    if (rs.rules_read.rpc_id != null and rs.rules_read.rpc_id.? == r.id) {
        try rulesRead(tx, r);
        return true;
    }
    if (rs.commitments_read.rpc_id != null and rs.commitments_read.rpc_id.? == r.id) {
        try commitmentsRead(tx, r);
        return true;
    }
    for (rs.writes, 0..) |w, i| if (w.rpc_id == r.id) {
        const a = tx.allocator();
        const rest = try a.alloc(Write, rs.writes.len - 1);
        @memcpy(rest[0..i], rs.writes[0..i]);
        @memcpy(rest[i..], rs.writes[i + 1 ..]);
        rs.writes = rest;
        try written(tx, w, r);
        try syncBusy(tx);
        return true;
    };
    return false;
}

fn written(tx: *h.Transaction, w: Write, r: rpc.Result) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    const is_rule = !eq(w.kind, "companion_commitment_update");
    const mine = if (is_rule) eq(rs.rules.companion_id, w.companion_id) else eq(rs.commitments.companion_id, w.companion_id);
    if (r.@"error") |e| {
        var err = named(e);
        if (c.unsupported(e)) {
            if (is_rule) rs.rules.supported = false else rs.commitments.supported = false;
            err = unsupportedError();
            err.rpc_code = e.rpc_code;
        }
        // Roll back the optimistic change.
        if (mine) {
            if (eq(w.kind, "companion_rule_upsert")) {
                if (w.rule_before) |old| try putRule(tx, old) else try dropRule(tx, w.id);
            } else if (eq(w.kind, "companion_rule_delete")) {
                if (w.rule_before) |old| try putRule(tx, old);
            } else if (w.commitment_before) |old| try putCommitment(tx, old);
            // Something already gone: show the daemon's current list.
            if (eq(err.code, "not_found")) {
                if (is_rule) rs.rules_read.dirty = true else rs.commitments_read.dirty = true;
            }
        }
        // Deleting a rule that is already gone is what the user wanted.
        if (eq(w.kind, "companion_rule_delete") and eq(err.code, "not_found")) {
            if (mine) try dropRule(tx, w.id);
            return c.receipt(tx, w.intent_id, "succeeded", null);
        }
        return c.receipt(tx, w.intent_id, "failed", err);
    }
    const v = r.value orelse .null;
    if (eq(w.kind, "companion_rule_upsert")) {
        if (mine) {
            if (try parseRule(a, p.get(v, "rule"))) |rule| {
                // The confirmed rule replaces the provisional one.
                if (!eq(rule.id, w.id)) try dropRule(tx, w.id);
                try putRule(tx, rule);
            } else {
                rs.rules_read.dirty = true;
            }
        }
    } else if (eq(w.kind, "companion_rule_delete")) {
        if (mine) try dropRule(tx, w.id);
    } else if (mine) {
        if (try parseCommitment(a, p.get(v, "commitment"))) |item| {
            try putCommitment(tx, item);
        } else if (findCommitment(rs.commitments.commitments, w.id)) |item| {
            // Accepted without the row: keep the edit, re-read to confirm.
            var done = item;
            done.pending = false;
            try putCommitment(tx, done);
            rs.commitments_read.dirty = true;
        }
    }
    c.receipt(tx, w.intent_id, "succeeded", null);
}

/// Live sync: a `companions` change re-reads loaded rules and commitments.
pub fn topicChanged(tx: *h.Transaction) void {
    const rs = &tx.state.companion.rules;
    rs.rules_read.dirty = true;
    rs.commitments_read.dirty = true;
}

/// Re-reads dirty, loaded views, one read each at a time.
pub fn relistIfDirty(tx: *h.Transaction) E!void {
    const rs = &tx.state.companion.rules;
    const ready = c.online(&tx.state) and c.scoped(&tx.state, "chat:read");
    if (settle(&rs.rules_read, rs.rules.loaded, ready)) try requestRules(tx, "");
    if (settle(&rs.commitments_read, rs.commitments.loaded, ready)) try requestCommitments(tx, "");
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
    const rs = &s.rules;
    return rs.rules.loaded or rs.commitments.loaded or rs.rules_read.rpc_id != null or rs.commitments_read.rpc_id != null or rs.writes.len > 0 or !rs.rules.supported or !rs.commitments.supported;
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    const rs = &state.companion.rules;
    if (eq(selector, "companion_rules")) return try h.parseLimit(a, try h.encode(a, rs.rules), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_commitments")) return try h.parseLimit(a, try h.encode(a, rs.commitments), h.MAX_HTTP_INPUT);
    return null;
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State, host_changed: bool, out: *[]const []const u8) E!void {
    const x = &before.companion.rules;
    const y = &after.companion.rules;
    if (host_changed or !clone.equal(RulesView, x.rules, y.rules)) try add([]const u8, a, out, "companion_rules");
    if (host_changed or !clone.equal(CommitmentsView, x.commitments, y.commitments)) try add([]const u8, a, out, "companion_commitments");
}

// ---- Reads ----

fn begin(tx: *h.Transaction, rd: *Read, intent_id: []const u8) void {
    // A superseded read settles: the new one answers it too.
    if (rd.rpc_id != null and rd.intent_id.len > 0 and !eq(rd.intent_id, intent_id)) c.receipt(tx, rd.intent_id, "succeeded", null);
    rd.intent_id = intent_id;
    rd.dirty = false;
    tx.changed = true;
    c.receipt(tx, intent_id, "pending", null);
}

fn requestRules(tx: *h.Transaction, intent_id: []const u8) E!void {
    const rs = &tx.state.companion.rules;
    begin(tx, &rs.rules_read, intent_id);
    rs.rules.loading = true;
    rs.rules_read.rpc_id = try rpc.request(tx, "companion.rule.list", .{ .companion_id = rs.rules.companion_id }, c.read);
}

fn requestCommitments(tx: *h.Transaction, intent_id: []const u8) E!void {
    const rs = &tx.state.companion.rules;
    begin(tx, &rs.commitments_read, intent_id);
    rs.commitments.loading = true;
    rs.commitments_read.rpc_id = try rpc.request(tx, "companion.commitment.list", .{ .companion_id = rs.commitments.companion_id, .include_resolved = rs.commitments.include_resolved }, c.read);
}

/// Clears the read and returns its intent id; on an error, records it and settles the receipt.
fn finish(tx: *h.Transaction, rd: *Read, r: rpc.Result, loading: *bool, supported: *bool, err_slot: *?h.LocalError) ?[]const u8 {
    const id = rd.intent_id;
    rd.rpc_id = null;
    rd.intent_id = "";
    loading.* = false;
    if (r.@"error") |e| {
        if (c.unsupported(e)) {
            supported.* = false;
            var err = unsupportedError();
            err.rpc_code = e.rpc_code;
            err_slot.* = err;
        } else err_slot.* = named(e);
        c.receipt(tx, id, "failed", err_slot.*);
        return null;
    }
    supported.* = true;
    err_slot.* = null;
    return id;
}

fn unreadable(tx: *h.Transaction, id: []const u8, err_slot: *?h.LocalError) void {
    err_slot.* = c.failure("invalid_response", "The host returned an unreadable companion reply.");
    c.receipt(tx, id, "failed", err_slot.*);
}

fn rulesRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    const id = finish(tx, &rs.rules_read, r, &rs.rules.loading, &rs.rules.supported, &rs.rules.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "rules") != .array) return unreadable(tx, id, &rs.rules.@"error");
    var list: []const Rule = &.{};
    for (p.rows(p.get(v, "rules"))) |row| {
        if (list.len >= MAX_RULES * 2) break;
        const rule = try parseRule(a, row) orelse continue;
        try add(Rule, a, &list, rule);
    }
    // Writes still in flight keep their optimistic rows over this (older) read.
    for (rs.writes) |w| if (eq(w.companion_id, rs.rules.companion_id)) {
        if (eq(w.kind, "companion_rule_upsert")) {
            if (findRule(rs.rules.rules, w.id)) |cur| list = try replaced(Rule, a, list, cur);
        } else if (eq(w.kind, "companion_rule_delete")) {
            list = try without(Rule, a, list, w.id);
        }
    };
    const sorted = try a.dupe(Rule, list);
    std.mem.sort(Rule, sorted, {}, byCreated);
    rs.rules.rules = sorted;
    rs.rules.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

fn commitmentsRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    const id = finish(tx, &rs.commitments_read, r, &rs.commitments.loading, &rs.commitments.supported, &rs.commitments.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "commitments") != .array) return unreadable(tx, id, &rs.commitments.@"error");
    var list: []const Commitment = &.{};
    for (p.rows(p.get(v, "commitments"))) |row| {
        if (list.len >= MAX_COMMITMENTS) break;
        const item = try parseCommitment(a, row) orelse continue;
        try add(Commitment, a, &list, item);
    }
    for (rs.writes) |w| if (eq(w.kind, "companion_commitment_update") and eq(w.companion_id, rs.commitments.companion_id)) {
        if (findCommitment(rs.commitments.commitments, w.id)) |cur| list = try replaced(Commitment, a, list, cur);
    };
    rs.commitments.commitments = list;
    rs.commitments.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

/// Lenient read of one daemon rule: unknown fields ignored, a row without an id dropped.
/// Flat `source_*` fields are accepted as well as the `source` object.
pub fn parseRule(a: A, v: V) E!?Rule {
    _ = a;
    if (v != .object) return null;
    const id = p.s(v, "id");
    if (id.len == 0) return null;
    const source = p.get(v, "source");
    const scope = std.meta.stringToEnum(RuleScope, p.s(v, "scope")) orelse .global;
    return .{
        .id = id,
        .companion_id = p.s(v, "companion_id"),
        .scope = scope,
        .workspace_id = if (scope == .global) "" else p.s(v, "workspace_id"),
        .thread_id = if (scope == .thread) p.s(v, "thread_id") else "",
        .text = p.s(v, "text"),
        .manual_only = p.yes(p.get(v, "manual_only")),
        .no_watch = p.yes(p.get(v, "no_watch")),
        .no_link = p.yes(p.get(v, "no_link")),
        .source = .{
            .workspace_id = firstOf(p.s(source, "workspace_id"), p.s(v, "source_workspace_id")),
            .thread_id = firstOf(p.s(source, "thread_id"), p.s(v, "source_thread_id")),
            .message_id = firstOf(p.s(source, "message_id"), p.s(v, "source_message_id")),
        },
        .created_by = p.s(v, "created_by"),
        .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0,
        .updated_at_ms = p.num(p.get(v, "updated_at_ms")) orelse 0,
        .scope_label = p.s(v, "scope_label"),
    };
}

pub fn parseCommitment(a: A, v: V) E!?Commitment {
    _ = a;
    if (v != .object) return null;
    const id = p.s(v, "id");
    if (id.len == 0) return null;
    return .{
        .id = id,
        .companion_id = p.s(v, "companion_id"),
        .text = p.s(v, "text"),
        .workspace_id = p.s(v, "workspace_id"),
        .thread_id = p.s(v, "thread_id"),
        .status = std.meta.stringToEnum(CommitmentStatus, p.s(v, "status")) orelse .open,
        .source_message_id = p.s(v, "source_message_id"),
        .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0,
        .updated_at_ms = p.num(p.get(v, "updated_at_ms")) orelse 0,
        .resolved_at_ms = p.num(p.get(v, "resolved_at_ms")) orelse 0,
    };
}

// ---- Local list edits ----

fn putRule(tx: *h.Transaction, rule: Rule) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    const list = if (findRule(rs.rules.rules, rule.id) != null) try replaced(Rule, a, rs.rules.rules, rule) else blk: {
        var grown = rs.rules.rules;
        try add(Rule, a, &grown, rule);
        break :blk grown;
    };
    const sorted = try a.dupe(Rule, list);
    std.mem.sort(Rule, sorted, {}, byCreated);
    rs.rules.rules = sorted;
    tx.changed = true;
}

fn dropRule(tx: *h.Transaction, id: []const u8) E!void {
    const rs = &tx.state.companion.rules;
    rs.rules.rules = try without(Rule, tx.allocator(), rs.rules.rules, id);
    tx.changed = true;
}

fn putCommitment(tx: *h.Transaction, item: Commitment) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    if (findCommitment(rs.commitments.commitments, item.id) != null) {
        rs.commitments.commitments = try replaced(Commitment, a, rs.commitments.commitments, item);
    } else try add(Commitment, a, &rs.commitments.commitments, item);
    tx.changed = true;
}

fn replaced(comptime T: type, a: A, list: []const T, item: T) E![]const T {
    const out = try a.dupe(T, list);
    for (out) |*row| if (eq(row.id, item.id)) {
        row.* = item;
    };
    return out;
}

fn without(comptime T: type, a: A, list: []const T, id: []const u8) E![]const T {
    var out: []const T = &.{};
    for (list) |row| if (!eq(row.id, id)) try add(T, a, &out, row);
    return out;
}

fn syncBusy(tx: *h.Transaction) E!void {
    const rs = &tx.state.companion.rules;
    const a = tx.allocator();
    var rule_ids: []const []const u8 = &.{};
    var commitment_ids: []const []const u8 = &.{};
    for (rs.writes) |w| {
        if (eq(w.kind, "companion_commitment_update")) try add([]const u8, a, &commitment_ids, w.id) else try add([]const u8, a, &rule_ids, w.id);
    }
    rs.rules.busy_ids = rule_ids;
    rs.commitments.busy_ids = commitment_ids;
    tx.changed = true;
}

pub fn findRule(list: []const Rule, id: []const u8) ?Rule {
    for (list) |r| if (eq(r.id, id)) return r;
    return null;
}

pub fn findCommitment(list: []const Commitment, id: []const u8) ?Commitment {
    for (list) |r| if (eq(r.id, id)) return r;
    return null;
}

fn byCreated(_: void, x: Rule, y: Rule) bool {
    // Provisional rows (no timestamp yet) go last, in the order they were added.
    const xa = if (x.created_at_ms == 0) std.math.maxInt(i64) else x.created_at_ms;
    const ya = if (y.created_at_ms == 0) std.math.maxInt(i64) else y.created_at_ms;
    if (xa != ya) return xa < ya;
    return std.mem.lessThan(u8, x.id, y.id);
}

fn firstOf(x: []const u8, y: []const u8) []const u8 {
    return if (x.len > 0) x else y;
}

// ---- Local rules ----

/// Non-blank, at most `max` bytes, valid UTF-8, no control characters (the daemon's rule).
pub fn invalidText(text: []const u8, max: usize) bool {
    if (c.blank(text) or text.len > max or !std.unicode.utf8ValidateSlice(text)) return true;
    return !c.clean(text);
}

fn unsupportedError() h.LocalError {
    return c.failure("unsupported", "Update verde on the computer to use companion rules.");
}

fn named(e: h.LocalError) h.LocalError {
    var out = c.named(e);
    const code = e.rpc_code orelse e.code;
    if (eq(code, "not_found")) {
        out.message = "This rule or commitment no longer exists.";
    } else if (eq(code, "invalid_params") or eq(code, "invalid_scope")) {
        out.message = "The host rejected this rule. Check its text and scope.";
    } else if (eq(code, "too_many_rules") or eq(code, "limit_reached")) {
        out.message = "Keep at most 50 rules per companion.";
    }
    return out;
}
