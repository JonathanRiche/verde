//! Companions R9: a companion's standing rules and commitments, read and
//! edited over the daemon RPCs `companion.rule.list/upsert/delete` and
//! `companion.commitment.list/update`, plus the parser for the companion's
//! `add_rule` / `update_rule` / `remove_rule` tool rows (inline chips).
//!
//! Requests run one at a time on worker threads with page-allocated buffers
//! (the render thread never waits on the daemon); `tick` collects results,
//! starts queued mutations, and re-lists after every mutation, every
//! `companions` change-journal entry, a companion switch, and a slow timer.
//! A daemon without the methods (`method_not_found`) or a client without the
//! permission (`forbidden`) marks that half unsupported; the UI then hides it.
//!
//! Session data lives in module state like `composer_mentions`: per process,
//! never persisted, cleared by `reset` in tests.

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const companion_roster = @import("companion_roster.zig");
const companion_sync = @import("companion_sync.zig");

const log = std.log.scoped(.companion_rules);

pub const METHOD_RULE_LIST = "companion.rule.list";
pub const METHOD_RULE_UPSERT = "companion.rule.upsert";
pub const METHOD_RULE_DELETE = "companion.rule.delete";
pub const METHOD_COMMITMENT_LIST = "companion.commitment.list";
pub const METHOD_COMMITMENT_UPDATE = "companion.commitment.update";

/// Daemon caps (contract R9.1 / R9.3).
pub const MAX_RULES: usize = 50;
pub const MAX_RULE_TEXT: usize = 500;
/// 30 open plus the most recent resolved ones.
pub const MAX_COMMITMENTS: usize = 64;
/// Fallback re-list while the Rules tab shows; the change topic drives normal sync.
pub const REFRESH_MS: i64 = 60_000;
const MAX_QUEUED: usize = 8;

pub const Id = companion_roster.Text(40);
pub const Ref = companion_roster.Ref;
pub const RuleText = companion_roster.Text(MAX_RULE_TEXT);

pub const Scope = enum {
    global,
    workspace,
    thread,

    pub fn wire(self: Scope) []const u8 {
        return @tagName(self);
    }
};

pub const Rule = struct {
    id: Id = .{},
    scope: Scope = .global,
    workspace_id: Ref = .{},
    thread_id: Ref = .{},
    text: RuleText = .{},
    manual_only: bool = false,
    no_watch: bool = false,
    no_link: bool = false,
    source_workspace_id: Ref = .{},
    source_thread_id: Ref = .{},
    source_message_id: Ref = .{},
    /// "user" or "companion".
    created_by: companion_roster.Text(16) = .{},
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    /// The daemon's display label ("Everywhere", workspace label, "<workspace> › <chat>"),
    /// used when the ids do not resolve here.
    scope_label: companion_roster.Text(160) = .{},

    pub fn hasSource(self: *const Rule) bool {
        return !self.source_thread_id.isEmpty() or !self.source_message_id.isEmpty();
    }
};

pub const CommitmentStatus = enum { open, done, dropped };

pub const Commitment = struct {
    id: Id = .{},
    text: RuleText = .{},
    workspace_id: Ref = .{},
    thread_id: Ref = .{},
    status: CommitmentStatus = .open,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    resolved_at_ms: i64 = 0,
};

pub const Support = enum { unknown, supported, unsupported };

/// A rule as the editor submits it; an empty `id` inserts.
pub const Draft = struct {
    id: []const u8 = "",
    scope: Scope = .global,
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    text: []const u8,
    manual_only: bool = false,
    no_watch: bool = false,
    no_link: bool = false,
};

pub const JobKind = enum {
    rule_list,
    commitment_list,
    rule_upsert,
    rule_delete,
    commitment_update,

    pub fn method(self: JobKind) []const u8 {
        return switch (self) {
            .rule_list => METHOD_RULE_LIST,
            .commitment_list => METHOD_COMMITMENT_LIST,
            .rule_upsert => METHOD_RULE_UPSERT,
            .rule_delete => METHOD_RULE_DELETE,
            .commitment_update => METHOD_COMMITMENT_UPDATE,
        };
    }

    fn isList(self: JobKind) bool {
        return self == .rule_list or self == .commitment_list;
    }
};

/// Codes that mean "this daemon or this client can't use rules": hide, don't complain.
pub fn isUnsupportedCode(code: []const u8) bool {
    for ([_][]const u8{ "method_not_found", "unknown_method", "forbidden", "scope_denied", "not_implemented" }) |value| {
        if (std.mem.eql(u8, code, value)) return true;
    }
    return false;
}

/// Readable text for a refused mutation.
pub fn errorMessage(code: []const u8) []const u8 {
    if (std.mem.eql(u8, code, "too_many_rules")) return "A companion can keep at most 50 rules.";
    if (std.mem.eql(u8, code, "text_too_long") or std.mem.eql(u8, code, "invalid_text")) return "Rule text must be 1–500 characters, without control characters.";
    if (std.mem.eql(u8, code, "not_found")) return "That item no longer exists.";
    if (std.mem.eql(u8, code, "invalid_scope") or std.mem.eql(u8, code, "invalid_params")) return "The daemon refused the rule: check its text (1–500 bytes) and that its workspace or chat still exists.";
    if (code.len == 0) return "Could not reach the daemon. Your change was not saved.";
    return "The daemon refused the change.";
}

// ---- jobs ------------------------------------------------------------------------

const Job = struct {
    kind: JobKind,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    params_json: []u8,
    /// Companion the request is for; results for another one are dropped.
    companion_id: Ref = .{},
    result_json: ?[]u8 = null,
    error_code: companion_roster.Text(40) = .{},
    failed: bool = false,

    fn destroy(self: *Job) void {
        const page = std.heap.page_allocator;
        if (self.worker) |worker| worker.join();
        page.free(self.pref_path);
        page.free(self.params_json);
        if (self.result_json) |json| page.free(json);
        page.destroy(self);
    }
};

const Queued = struct { kind: JobKind, params_json: []u8 };

/// Tests record requests here instead of calling the daemon.
pub const Captured = struct {
    kind: JobKind,
    params: [1024]u8 = undefined,
    params_len: usize = 0,

    pub fn paramsJson(self: *const Captured) []const u8 {
        return self.params[0..self.params_len];
    }
};

const Session = struct {
    companion_id: Ref = .{},
    rules: [MAX_RULES]Rule = undefined,
    rule_count: usize = 0,
    rules_loaded: bool = false,
    rules_support: Support = .unknown,
    commitments: [MAX_COMMITMENTS]Commitment = undefined,
    commitment_count: usize = 0,
    commitments_loaded: bool = false,
    commitments_support: Support = .unknown,
    want_rules: bool = false,
    want_commitments: bool = false,
    seen_generation: u64 = 0,
    last_list_ms: i64 = 0,
    job: ?*Job = null,
    queue: [MAX_QUEUED]Queued = undefined,
    queue_len: usize = 0,
    /// Last refused mutation, shown in the Rules tab until the next change.
    error_text: companion_roster.Text(160) = .{},
    /// Bumped whenever anything shown changes.
    revision: u64 = 0,
    capture: bool = false,
    captured: [8]Captured = undefined,
    captured_count: usize = 0,
};

var session: Session = .{};

/// Rules seen this session (any companion), newest last, so a
/// "📌 Rule removed" chip can still name a rule the list no longer has
/// when the daemon's `remove_rule` result does not carry it (older daemons).
const MAX_SEEN: usize = 32;
var seen: [MAX_SEEN]Rule = undefined;
var seen_count: usize = 0;

fn remember(rule: *const Rule) void {
    for (seen[0..seen_count]) |*entry| {
        if (!entry.id.eql(rule.id.slice())) continue;
        entry.* = rule.*;
        return;
    }
    if (seen_count == MAX_SEEN) {
        std.mem.copyForwards(Rule, seen[0 .. MAX_SEEN - 1], seen[1..MAX_SEEN]);
        seen_count -= 1;
    }
    seen[seen_count] = rule.*;
    seen_count += 1;
}

/// A rule from the loaded list, else one seen earlier this session.
pub fn knownRule(id: []const u8) ?*const Rule {
    if (findRule(id)) |rule| return rule;
    var index = seen_count;
    while (index > 0) {
        index -= 1;
        if (seen[index].id.eql(id)) return &seen[index];
    }
    return null;
}

/// Clears all session state (tests).
pub fn reset() void {
    if (session.job) |job| job.destroy();
    for (session.queue[0..session.queue_len]) |queued| std.heap.page_allocator.free(queued.params_json);
    session = .{};
    seen_count = 0;
}

pub fn captureRequests(enabled: bool) void {
    session.capture = enabled;
    session.captured_count = 0;
}

pub fn capturedRequests() []const Captured {
    return session.captured[0..session.captured_count];
}

// ---- reads -----------------------------------------------------------------------

pub fn rules() []const Rule {
    return session.rules[0..session.rule_count];
}

pub fn commitments() []const Commitment {
    return session.commitments[0..session.commitment_count];
}

pub fn rulesLoaded() bool {
    return session.rules_loaded;
}

pub fn commitmentsLoaded() bool {
    return session.commitments_loaded;
}

/// False once the daemon said it has no rules (or this client may not use them).
pub fn rulesSupported() bool {
    return session.rules_support != .unsupported;
}

pub fn commitmentsSupported() bool {
    return session.commitments_support != .unsupported;
}

/// Neither half is available: the Rules tab hides.
pub fn hidden() bool {
    return !rulesSupported() and !commitmentsSupported();
}

/// Tests: what the daemon said it supports.
pub fn setSupportForTest(rules_support: Support, commitments_support: Support) void {
    session.rules_support = rules_support;
    session.commitments_support = commitments_support;
}

pub fn errorText() []const u8 {
    return session.error_text.slice();
}

pub fn clearError() void {
    session.error_text.len = 0;
}

pub fn revision() u64 {
    return session.revision;
}

pub fn findRule(id: []const u8) ?*const Rule {
    for (session.rules[0..session.rule_count]) |*rule| if (rule.id.eql(id)) return rule;
    return null;
}

pub fn openCommitmentCount() usize {
    var count: usize = 0;
    for (commitments()) |item| {
        if (item.status == .open) count += 1;
    }
    return count;
}

// ---- sync ------------------------------------------------------------------------

/// Asks for both lists on the next tick.
pub fn requestRefresh() void {
    session.want_rules = true;
    session.want_commitments = true;
}

/// Once per frame: collects a finished request, follows the active
/// companion and the `companions` change topic, then starts the next
/// request. `active` is true while the Rules tab shows (the timer re-lists
/// only then). True when anything shown changed.
pub fn tick(pref_path: []const u8, companion_id: []const u8, active: bool, now_ms: i64) bool {
    var changed = collect();
    if (!session.companion_id.eql(companion_id)) {
        session.companion_id.set(companion_id);
        session.rule_count = 0;
        session.commitment_count = 0;
        session.rules_loaded = false;
        session.commitments_loaded = false;
        session.error_text.len = 0;
        session.revision +%= 1;
        requestRefresh();
        changed = true;
    }
    const generation = companion_sync.changeGeneration();
    if (generation != session.seen_generation) {
        session.seen_generation = generation;
        requestRefresh();
    }
    if (active and now_ms - session.last_list_ms >= REFRESH_MS) requestRefresh();
    pump(pref_path, now_ms, active);
    return changed;
}

/// Inserts or edits a rule. The list follows; edits show at once.
pub fn upsert(pref_path: []const u8, draft: Draft) bool {
    const id = session.companion_id.slice();
    if (id.len == 0) return false;
    const params = .{
        .companion_id = id,
        .id = if (draft.id.len > 0) @as(?[]const u8, draft.id) else null,
        .scope = draft.scope.wire(),
        .workspace_id = if (draft.scope != .global and draft.workspace_id.len > 0) @as(?[]const u8, draft.workspace_id) else null,
        .thread_id = if (draft.scope == .thread and draft.thread_id.len > 0) @as(?[]const u8, draft.thread_id) else null,
        .text = draft.text,
        .manual_only = draft.manual_only,
        .no_watch = draft.no_watch,
        .no_link = draft.no_link,
    };
    if (!enqueue(pref_path, .rule_upsert, params)) return false;
    if (draft.id.len > 0) {
        for (session.rules[0..session.rule_count]) |*rule| {
            if (!rule.id.eql(draft.id)) continue;
            rule.scope = draft.scope;
            rule.workspace_id.set(if (draft.scope == .global) "" else draft.workspace_id);
            rule.thread_id.set(if (draft.scope == .thread) draft.thread_id else "");
            rule.text.set(draft.text);
            rule.manual_only = draft.manual_only;
            rule.no_watch = draft.no_watch;
            rule.no_link = draft.no_link;
        }
    }
    session.revision +%= 1;
    return true;
}

/// Deletes a rule; it disappears at once (the list restores it on failure).
pub fn delete(pref_path: []const u8, rule_id: []const u8) bool {
    const id = session.companion_id.slice();
    if (id.len == 0) return false;
    if (!enqueue(pref_path, .rule_delete, .{ .companion_id = id, .id = rule_id })) return false;
    var write: usize = 0;
    for (session.rules[0..session.rule_count]) |rule| {
        if (rule.id.eql(rule_id)) continue;
        session.rules[write] = rule;
        write += 1;
    }
    session.rule_count = write;
    session.revision +%= 1;
    return true;
}

/// Marks a commitment done or dropped; shown at once.
pub fn resolveCommitment(pref_path: []const u8, commitment_id: []const u8, status: CommitmentStatus, now_ms: i64) bool {
    const id = session.companion_id.slice();
    if (id.len == 0) return false;
    if (!enqueue(pref_path, .commitment_update, .{ .companion_id = id, .id = commitment_id, .status = @tagName(status) })) return false;
    for (session.commitments[0..session.commitment_count]) |*item| {
        if (!item.id.eql(commitment_id)) continue;
        item.status = status;
        item.resolved_at_ms = if (status == .open) 0 else now_ms;
    }
    session.revision +%= 1;
    return true;
}

fn enqueue(pref_path: []const u8, kind: JobKind, params: anytype) bool {
    const page = std.heap.page_allocator;
    const json = std.json.Stringify.valueAlloc(page, params, .{ .emit_null_optional_fields = false }) catch return false;
    if (session.capture) {
        defer page.free(json);
        if (session.captured_count == session.captured.len) return false;
        var captured: Captured = .{ .kind = kind };
        const len = @min(json.len, captured.params.len);
        @memcpy(captured.params[0..len], json[0..len]);
        captured.params_len = len;
        session.captured[session.captured_count] = captured;
        session.captured_count += 1;
        session.error_text.len = 0;
        requestRefresh();
        return true;
    }
    if (session.queue_len >= MAX_QUEUED) {
        page.free(json);
        return false;
    }
    session.queue[session.queue_len] = .{ .kind = kind, .params_json = json };
    session.queue_len += 1;
    session.error_text.len = 0;
    pump(pref_path, 0, false);
    return true;
}

/// Mutations start at once. Lists wait until the Rules tab shows (`active`),
/// except the first one per companion, which tells whether the tab exists.
fn pump(pref_path: []const u8, now_ms: i64, active: bool) void {
    if (session.job != null or session.capture) return;
    if (session.queue_len > 0) {
        const next = session.queue[0];
        std.mem.copyForwards(Queued, session.queue[0 .. session.queue_len - 1], session.queue[1..session.queue_len]);
        session.queue_len -= 1;
        defer std.heap.page_allocator.free(next.params_json);
        session.job = spawn(next.kind, pref_path, next.params_json);
        return;
    }
    const id = session.companion_id.slice();
    if (id.len == 0) return;
    var buffer: [160]u8 = undefined;
    if (session.want_rules and session.rules_support != .unsupported and (active or !session.rules_loaded)) {
        session.want_rules = false;
        session.last_list_ms = now_ms;
        const params = std.fmt.bufPrint(&buffer, "{{\"companion_id\":\"{s}\"}}", .{id}) catch return;
        session.job = spawn(.rule_list, pref_path, params);
        return;
    }
    if (session.rules_support == .unsupported) session.want_rules = false;
    if (session.want_commitments and session.commitments_support != .unsupported and (active or !session.commitments_loaded)) {
        session.want_commitments = false;
        session.last_list_ms = now_ms;
        const params = std.fmt.bufPrint(&buffer, "{{\"companion_id\":\"{s}\",\"include_resolved\":true}}", .{id}) catch return;
        session.job = spawn(.commitment_list, pref_path, params);
        return;
    }
    if (session.commitments_support == .unsupported) session.want_commitments = false;
}

/// Applies a finished request. True when anything shown changed.
fn collect() bool {
    const job = session.job orelse return false;
    if (!job.done.load(.acquire)) return false;
    session.job = null;
    defer job.destroy();
    const code = job.error_code.slice();
    const current = job.companion_id.eql(session.companion_id.slice());
    if (job.kind.isList()) {
        if (!current) return false;
        if (code.len > 0 and isUnsupportedCode(code)) {
            if (job.kind == .rule_list) session.rules_support = .unsupported else session.commitments_support = .unsupported;
            session.revision +%= 1;
            return true;
        }
        const json = job.result_json orelse return false;
        switch (job.kind) {
            .rule_list => applyRulesJson(json),
            else => applyCommitmentsJson(json),
        }
        return true;
    }
    // A mutation: re-list both halves; report refusals.
    requestRefresh();
    if (job.failed or code.len > 0) {
        if (code.len > 0 and isUnsupportedCode(code)) {
            session.error_text.set("This daemon does not let this app change rules.");
        } else {
            session.error_text.set(errorMessage(code));
        }
        log.debug("{s} refused: {s}", .{ job.kind.method(), code });
    }
    session.revision +%= 1;
    return true;
}

fn spawn(kind: JobKind, pref_path: []const u8, params_json: []const u8) ?*Job {
    const page = std.heap.page_allocator;
    const job = page.create(Job) catch return null;
    job.* = .{
        .kind = kind,
        .pref_path = page.dupe(u8, pref_path) catch {
            page.destroy(job);
            return null;
        },
        .params_json = page.dupe(u8, params_json) catch {
            page.free(job.pref_path);
            page.destroy(job);
            return null;
        },
    };
    job.companion_id.set(session.companion_id.slice());
    job.worker = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.worker = null;
        job.failed = true;
        job.done.store(true, .release);
        return job;
    };
    return job;
}

fn workerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const params = std.json.parseFromSliceLeaky(std.json.Value, allocator, job.params_json, .{}) catch {
        job.failed = true;
        return;
    };
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = job.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    var parsed = client.call(job.kind.method(), params) catch |err| {
        log.debug("{s} failed: {s}", .{ job.kind.method(), @errorName(err) });
        job.failed = true;
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        job.error_code.set(if (err.code.len > 0) err.code else "error");
        return;
    }
    const result = parsed.response.result orelse {
        job.failed = true;
        return;
    };
    if (result != .object) {
        job.failed = true;
        return;
    }
    job.result_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, result, .{}) catch {
        job.failed = true;
        return;
    };
}

// ---- parsing ---------------------------------------------------------------------

/// Replaces the rules from a `companion.rule.list` result.
pub fn applyRulesJson(json: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch return;
    if (root != .object) return;
    session.rules_support = .supported;
    session.rules_loaded = true;
    session.rule_count = 0;
    session.revision +%= 1;
    const list = root.object.get("rules") orelse return;
    if (list != .array) return;
    for (list.array.items) |item| {
        if (item != .object or session.rule_count == MAX_RULES) continue;
        const object = item.object;
        var rule: Rule = .{};
        rule.id.set(string(object, "id"));
        if (rule.id.isEmpty()) continue;
        rule.scope = std.meta.stringToEnum(Scope, string(object, "scope")) orelse .global;
        rule.workspace_id.set(string(object, "workspace_id"));
        rule.thread_id.set(string(object, "thread_id"));
        rule.text.set(string(object, "text"));
        rule.manual_only = boolean(object, "manual_only");
        rule.no_watch = boolean(object, "no_watch");
        rule.no_link = boolean(object, "no_link");
        if (object.get("source")) |source| if (source == .object) {
            rule.source_workspace_id.set(string(source.object, "workspace_id"));
            rule.source_thread_id.set(string(source.object, "thread_id"));
            rule.source_message_id.set(string(source.object, "message_id"));
        };
        // Flat fields as stored, should a daemon send them that way.
        if (rule.source_thread_id.isEmpty()) rule.source_thread_id.set(string(object, "source_thread_id"));
        if (rule.source_workspace_id.isEmpty()) rule.source_workspace_id.set(string(object, "source_workspace_id"));
        if (rule.source_message_id.isEmpty()) rule.source_message_id.set(string(object, "source_message_id"));
        rule.created_by.set(string(object, "created_by"));
        rule.created_at_ms = integer(object, "created_at_ms");
        rule.updated_at_ms = integer(object, "updated_at_ms");
        rule.scope_label.set(string(object, "scope_label"));
        session.rules[session.rule_count] = rule;
        session.rule_count += 1;
        remember(&rule);
    }
}

/// Replaces the commitments from a `companion.commitment.list` result:
/// open ones first (oldest first), then resolved ones (newest first).
pub fn applyCommitmentsJson(json: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch return;
    if (root != .object) return;
    session.commitments_support = .supported;
    session.commitments_loaded = true;
    session.commitment_count = 0;
    session.revision +%= 1;
    const list = root.object.get("commitments") orelse return;
    if (list != .array) return;
    for (list.array.items) |item| {
        if (item != .object or session.commitment_count == MAX_COMMITMENTS) continue;
        const object = item.object;
        var entry: Commitment = .{};
        entry.id.set(string(object, "id"));
        if (entry.id.isEmpty()) continue;
        entry.text.set(string(object, "text"));
        entry.workspace_id.set(string(object, "workspace_id"));
        entry.thread_id.set(string(object, "thread_id"));
        entry.status = std.meta.stringToEnum(CommitmentStatus, string(object, "status")) orelse .open;
        entry.created_at_ms = integer(object, "created_at_ms");
        entry.updated_at_ms = integer(object, "updated_at_ms");
        entry.resolved_at_ms = integer(object, "resolved_at_ms");
        session.commitments[session.commitment_count] = entry;
        session.commitment_count += 1;
    }
    std.mem.sort(Commitment, session.commitments[0..session.commitment_count], {}, struct {
        fn less(_: void, a: Commitment, b: Commitment) bool {
            const a_open = a.status == .open;
            const b_open = b.status == .open;
            if (a_open != b_open) return a_open;
            if (a_open) return a.created_at_ms < b.created_at_ms;
            return @max(a.resolved_at_ms, a.updated_at_ms) > @max(b.resolved_at_ms, b.updated_at_ms);
        }
    }.less);
}

fn string(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn boolean(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return switch (value) {
        .bool => |flag| flag,
        .integer => |number| number != 0,
        else => false,
    };
}

fn integer(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |number| number,
        .float => |number| @intFromFloat(number),
        else => 0,
    };
}

// ---- tool rows (inline chips) ------------------------------------------------------

pub const ToolAction = enum {
    saved,
    updated,
    removed,

    pub fn verb(self: ToolAction) []const u8 {
        return switch (self) {
            .saved => "saved",
            .updated => "updated",
            .removed => "removed",
        };
    }
};

/// A rule tool row's fields, still JSON-escaped as written in the row
/// (`composer_mentions.unescapeInto` for display). Empty when absent.
pub const ToolCall = struct {
    action: ToolAction,
    id: []const u8 = "",
    scope: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    text: []const u8 = "",
    /// The daemon's label, when the result names the rule (`removed`, `rule`).
    scope_label: []const u8 = "",
};

/// Recognizes an `add_rule` / `update_rule` / `remove_rule` tool row (a
/// system row whose title or body head names the tool, not failed) and reads
/// the rule's fields from its input/output JSON.
pub fn parseToolRow(role_is_system: bool, author: []const u8, body: []const u8, failed: bool) ?ToolCall {
    if (!role_is_system or failed) return null;
    const head = body[0..@min(body.len, 200)];
    const names = [_]struct { token: []const u8, action: ToolAction }{
        .{ .token = "add_rule", .action = .saved },
        .{ .token = "update_rule", .action = .updated },
        .{ .token = "remove_rule", .action = .removed },
    };
    const action = for (names) |entry| {
        if (std.ascii.indexOfIgnoreCase(author, entry.token) != null) break entry.action;
    } else for (names) |entry| {
        if (std.ascii.indexOfIgnoreCase(head, entry.token) != null) break entry.action;
    } else return null;
    var call: ToolCall = .{ .action = action };
    call.id = stringField(body, "id") orelse stringField(body, "rule_id") orelse "";
    call.scope = stringField(body, "scope") orelse "";
    call.workspace_id = stringField(body, "workspace_id") orelse "";
    call.thread_id = stringField(body, "thread_id") orelse "";
    call.text = stringField(body, "text") orelse "";
    call.scope_label = stringField(body, "scope_label") orelse "";
    return call;
}

/// The raw (still escaped) string value of the first `"key": "…"` in `body`.
fn stringField(body: []const u8, key: []const u8) ?[]const u8 {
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
        return body[start..@min(end, body.len)];
    }
    return null;
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;

test "rule lists parse ids, scopes, flags and source; commitments sort open first" {
    reset();
    defer reset();
    applyRulesJson(
        \\{"rules":[{"id":"rule_00000000000000a1","companion_id":"cmp_j","scope":"workspace","workspace_id":"ws_rt","text":"manual checks only","manual_only":true,"no_watch":false,"no_link":true,
        \\"source":{"workspace_id":"verde-companions","thread_id":"thr_j","message_id":"m1"},"created_by":"companion","created_at_ms":10,"updated_at_ms":20},
        \\{"id":"rule_00000000000000a2","scope":"global","text":"be brief","manual_only":false,"no_watch":false,"no_link":false,"source":{},"created_by":"user"},
        \\{"scope":"global","text":"no id is skipped"}]}
    );
    try testing.expect(rulesLoaded());
    try testing.expectEqual(@as(usize, 2), rules().len);
    const first = rules()[0];
    try testing.expectEqual(Scope.workspace, first.scope);
    try testing.expectEqualStrings("ws_rt", first.workspace_id.slice());
    try testing.expect(first.manual_only and first.no_link and !first.no_watch);
    try testing.expectEqualStrings("thr_j", first.source_thread_id.slice());
    try testing.expect(first.hasSource());
    try testing.expect(!rules()[1].hasSource());
    try testing.expect(findRule("rule_00000000000000a2") != null);

    applyCommitmentsJson(
        \\{"commitments":[{"id":"cmt_1","text":"old done","status":"done","created_at_ms":1,"resolved_at_ms":5},
        \\{"id":"cmt_2","text":"send the Android release update","status":"open","created_at_ms":3},
        \\{"id":"cmt_3","text":"newer dropped","status":"dropped","created_at_ms":2,"resolved_at_ms":9},
        \\{"id":"cmt_4","text":"older open","status":"open","created_at_ms":1}]}
    );
    try testing.expectEqual(@as(usize, 4), commitments().len);
    try testing.expectEqualStrings("cmt_4", commitments()[0].id.slice());
    try testing.expectEqualStrings("cmt_2", commitments()[1].id.slice());
    try testing.expectEqualStrings("cmt_3", commitments()[2].id.slice());
    try testing.expectEqual(@as(usize, 2), openCommitmentCount());
}

test "rule mutations send the R9.1 shapes and apply at once" {
    reset();
    defer reset();
    captureRequests(true);
    _ = tick("/tmp/unused", "cmp_j", true, 1_000);
    applyRulesJson(
        \\{"rules":[{"id":"rule_1","scope":"global","text":"be brief"},{"id":"rule_2","scope":"global","text":"x"}]}
    );
    applyCommitmentsJson(
        \\{"commitments":[{"id":"cmt_1","text":"ping","status":"open"}]}
    );
    try testing.expect(upsert("/tmp/unused", .{ .scope = .workspace, .workspace_id = "ws_rt", .thread_id = "ignored", .text = "manual checks only", .manual_only = true }));
    try testing.expect(upsert("/tmp/unused", .{ .id = "rule_1", .scope = .thread, .workspace_id = "ws", .thread_id = "t1", .text = "short", .no_link = true }));
    try testing.expect(delete("/tmp/unused", "rule_2"));
    try testing.expect(resolveCommitment("/tmp/unused", "cmt_1", .done, 5));
    const sent = capturedRequests();
    try testing.expectEqual(@as(usize, 4), sent.len);
    try testing.expectEqual(JobKind.rule_upsert, sent[0].kind);
    try testing.expectEqualStrings(
        \\{"companion_id":"cmp_j","scope":"workspace","workspace_id":"ws_rt","text":"manual checks only","manual_only":true,"no_watch":false,"no_link":false}
    , sent[0].paramsJson());
    try testing.expectEqualStrings(
        \\{"companion_id":"cmp_j","id":"rule_1","scope":"thread","workspace_id":"ws","thread_id":"t1","text":"short","manual_only":false,"no_watch":false,"no_link":true}
    , sent[1].paramsJson());
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_j\",\"id\":\"rule_2\"}", sent[2].paramsJson());
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_j\",\"id\":\"cmt_1\",\"status\":\"done\"}", sent[3].paramsJson());
    // Optimistic: the edit, the delete, and the resolution show at once.
    try testing.expectEqual(@as(usize, 1), rules().len);
    try testing.expectEqualStrings("short", rules()[0].text.slice());
    try testing.expect(rules()[0].no_link);
    try testing.expectEqual(CommitmentStatus.done, commitments()[0].status);
}

test "rules seen this session stay known after they leave the list" {
    reset();
    defer reset();
    applyRulesJson("{\"rules\":[{\"id\":\"rule_1\",\"scope\":\"global\",\"text\":\"be brief\"}]}");
    applyRulesJson("{\"rules\":[]}");
    try testing.expect(findRule("rule_1") == null);
    const known = knownRule("rule_1") orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("be brief", known.text.slice());
    try testing.expect(knownRule("rule_2") == null);
}

test "unsupported daemons hide the rules; companion switches clear the lists" {
    reset();
    defer reset();
    try testing.expect(isUnsupportedCode("method_not_found"));
    try testing.expect(isUnsupportedCode("forbidden"));
    try testing.expect(!isUnsupportedCode("not_found"));
    try testing.expect(!hidden());
    session.rules_support = .unsupported;
    try testing.expect(!hidden());
    session.commitments_support = .unsupported;
    try testing.expect(hidden());
    reset();
    captureRequests(true);
    _ = tick("/tmp/unused", "cmp_a", false, 0);
    applyRulesJson("{\"rules\":[{\"id\":\"rule_1\",\"scope\":\"global\",\"text\":\"a\"}]}");
    try testing.expect(tick("/tmp/unused", "cmp_b", false, 0));
    try testing.expectEqual(@as(usize, 0), rules().len);
    try testing.expect(!rulesLoaded());
}

test "rule tool rows parse for chips; failed and unrelated rows do not" {
    const saved = parseToolRow(true, "verde · add_rule", "{\"scope\":\"workspace\",\"workspace_id\":\"ws_rt\",\"text\":\"manual checks only, no watch\"}\n{\"rule\":{\"id\":\"rule_1\"}}", false) orelse return error.TestExpectedEqual;
    try testing.expectEqual(ToolAction.saved, saved.action);
    try testing.expectEqualStrings("workspace", saved.scope);
    try testing.expectEqualStrings("ws_rt", saved.workspace_id);
    try testing.expectEqualStrings("manual checks only, no watch", saved.text);
    try testing.expectEqualStrings("rule_1", saved.id);
    const updated = parseToolRow(true, "Tool", "mcp__verde__update_rule\n{\"id\":\"rule_2\",\"text\":\"b\"}", false) orelse return error.TestExpectedEqual;
    try testing.expectEqual(ToolAction.updated, updated.action);
    try testing.expectEqualStrings("rule_2", updated.id);
    const removed = parseToolRow(true, "verde · remove_rule", "{\"id\":\"rule_3\"}", false) orelse return error.TestExpectedEqual;
    try testing.expectEqual(ToolAction.removed, removed.action);
    // A newer daemon's result names the removed rule.
    const named = parseToolRow(true, "verde · remove_rule", "Input:\n{\"id\":\"rule_4\"}\nOutput:\n{\"deleted\":true,\"removed\":{\"id\":\"rule_4\",\"scope\":\"workspace\",\"workspace_id\":\"ws_rt\",\"text\":\"manual checks only\",\"scope_label\":\"Richetech\"}}", false) orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("rule_4", named.id);
    try testing.expectEqualStrings("workspace", named.scope);
    try testing.expectEqualStrings("manual checks only", named.text);
    try testing.expectEqualStrings("Richetech", named.scope_label);
    try testing.expect(parseToolRow(true, "verde · add_rule", "{}", true) == null);
    try testing.expect(parseToolRow(false, "verde · add_rule", "{}", false) == null);
    try testing.expect(parseToolRow(true, "verde · remember", "{\"text\":\"x\"}", false) == null);
}
