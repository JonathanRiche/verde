//! What the active companion may decide for good, and the log of what it
//! decided: `companion.delegation.list/upsert/delete` and
//! `companion.decision.audit.list`, on the daemon the companion lives on (this
//! machine's or a paired host's), like `companion_skills`.
//!
//! One request runs at a time. A change goes first and shows only once its
//! daemon confirmed it; both lists are re-read after every change and
//! `companions` change entry, and on a timer, only while the Decisions tab
//! shows. Session data lives in module state: per process, never persisted,
//! cleared by `reset` in tests.

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const runtime_service = @import("../runtime/service.zig");
const companion_roster = @import("companion_roster.zig");
const companion_rules = @import("companion_rules.zig");
const companion_skills = @import("companion_skills.zig");
const companion_sync = @import("companion_sync.zig");

const log = std.log.scoped(.companion_delegations);
const page = std.heap.page_allocator;

pub const Target = companion_skills.Target;
pub const Context = companion_skills.Context;
const Reply = companion_skills.Reply;

/// The daemon's cap on a preference's name.
pub const MAX_LABEL_BYTES: usize = 80;
pub const AUDIT_PAGE: usize = 50;
/// Older entries stop loading here; the daemon keeps about as many.
const MAX_AUDIT: usize = 1000;
const REFRESH_MS: i64 = 60_000;
/// A paired host sends this client no change entries.
const REMOTE_REFRESH_MS: i64 = 10_000;
const RETRY_MS: i64 = 5_000;

pub const Kind = enum {
    list,
    audit,
    audit_more,
    upsert,
    delete,

    pub fn method(self: Kind) []const u8 {
        return switch (self) {
            .list => "companion.delegation.list",
            .audit, .audit_more => "companion.decision.audit.list",
            .upsert => "companion.delegation.upsert",
            .delete => "companion.delegation.delete",
        };
    }

    fn mutates(self: Kind) bool {
        return self == .upsert or self == .delete;
    }
};

pub const Id = companion_roster.Text(64);

/// One kind of question, in one workspace, the companion decides itself.
pub const Preference = struct {
    id: Id = .{},
    /// "" is the companion's own machine.
    runtime_id: companion_roster.Text(128) = .{},
    workspace_id: companion_roster.Text(96) = .{},
    workspace_label: companion_roster.Text(120) = .{},
    decision_type: companion_roster.Text(48) = .{},
    label: companion_roster.Text(MAX_LABEL_BYTES) = .{},
    enabled: bool = true,
    revision: i64 = 0,
    updated_at_ms: i64 = 0,

    pub fn title(self: *const Preference) []const u8 {
        return if (self.label.isEmpty()) self.decision_type.slice() else self.label.slice();
    }
};

/// Slices live until the log is read afresh.
pub const Entry = struct {
    id: []const u8,
    event: []const u8,
    runtime_id: []const u8,
    workspace_id: []const u8,
    workspace_label: []const u8,
    decision_type: []const u8,
    title: []const u8,
    summary: []const u8,
    reason: []const u8,
    source_thread_id: []const u8,
    created_at_ms: i64,
};

const Job = struct {
    done: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    kind: Kind,
    pref_path: []u8,
    params_json: []u8,
    /// The whole response envelope; null without an answer.
    response_json: ?[]u8 = null,

    fn destroy(self: *Job) void {
        if (self.worker) |worker| worker.join();
        page.free(self.pref_path);
        page.free(self.params_json);
        if (self.response_json) |json| page.free(json);
        page.destroy(self);
    }
};

const Flight = struct {
    kind: Kind,
    target: Target,
    /// The preference a change is about.
    id: Id,
    via: union(enum) { local: *Job, remote: runtime_service.RpcTicket, captured },
};

/// Tests: the newest request instead of a daemon call; `deliver` answers it.
pub const Captured = struct { kind: Kind, target: Target, params_json: []const u8 };

const Session = struct {
    target: Target = .{},
    active: bool = false,
    /// The daemon answered that it has no such methods.
    unsupported: bool = false,
    preferences: std.ArrayList(Preference) = .empty,
    loaded: bool = false,
    arena: ?std.heap.ArenaAllocator = null,
    entries: std.ArrayList(Entry) = .empty,
    audit_loaded: bool = false,
    has_more: bool = false,
    want_list: bool = false,
    want_audit: bool = false,
    want_more: bool = false,
    last_list_ms: i64 = 0,
    next_try_ms: i64 = 0,
    seen_generation: u64 = 0,
    /// Why the last read failed; empty after a good one.
    read_error: companion_roster.Text(256) = .{},
    /// Why the last change was refused, until the next one.
    change_error: companion_roster.Text(256) = .{},
    queued: ?struct { kind: Kind, target: Target, id: Id, params_json: []u8 } = null,
    flight: ?Flight = null,
    capture: bool = false,
    captured: ?Captured = null,
};

var session: Session = .{};

pub fn reset() void {
    if (session.flight) |flight| if (flight.via == .local) flight.via.local.destroy();
    if (session.queued) |queued| page.free(queued.params_json);
    if (session.captured) |captured| page.free(captured.params_json);
    clearLists();
    session = .{};
}

pub fn captureRequests() void {
    session.capture = true;
}

pub fn lastRequest() ?Captured {
    return session.captured;
}

// ---- reads -----------------------------------------------------------------------------

pub fn preferences() []const Preference {
    return session.preferences.items;
}

pub fn loaded() bool {
    return session.loaded;
}

pub fn entries() []const Entry {
    return session.entries.items;
}

pub fn auditLoaded() bool {
    return session.audit_loaded;
}

pub fn hasMore() bool {
    return session.has_more and session.entries.items.len < MAX_AUDIT;
}

pub fn loadingMore() bool {
    return session.want_more or (session.flight != null and session.flight.?.kind == .audit_more);
}

pub fn readError() []const u8 {
    return session.read_error.slice();
}

pub fn changeError() []const u8 {
    return session.change_error.slice();
}

pub fn target() Target {
    return session.target;
}

/// False when the companion's own daemon is too old for this.
pub fn supported() bool {
    if (session.unsupported) return false;
    return !session.target.host.isEmpty() or daemon_features.current().allows(.companion_delegation);
}

pub fn find(id: []const u8) ?*const Preference {
    for (session.preferences.items) |*item| if (item.id.eql(id)) return item;
    return null;
}

/// A change that has not been answered yet, and which preference it is about.
pub fn changing() ?[]const u8 {
    if (session.queued) |*queued| return queued.id.slice();
    if (session.flight) |*flight| if (flight.kind.mutates()) return flight.id.slice();
    return null;
}

// ---- requests --------------------------------------------------------------------------

pub fn requestRefresh() void {
    session.want_list = true;
    session.want_audit = true;
    session.unsupported = false;
    session.next_try_ms = 0;
}

/// The next, older page of the log.
pub fn requestMore() void {
    if (!hasMore()) return;
    session.want_more = true;
    session.next_try_ms = 0;
}

/// Turns a preference on or off, or renames it. What it covers never changes:
/// that would be another preference.
pub fn update(item: *const Preference, label: []const u8, enabled: bool) bool {
    return enqueue(.upsert, item.id, .{
        .id = item.id.slice(),
        .companion_id = session.target.companion.slice(),
        .runtime_id = item.runtime_id.slice(),
        .workspace_id = item.workspace_id.slice(),
        .decision_type = item.decision_type.slice(),
        .label = label,
        .enabled = enabled,
        .revision = item.revision,
    });
}

pub fn delete(item: *const Preference) bool {
    return enqueue(.delete, item.id, .{ .companion_id = session.target.companion.slice(), .id = item.id.slice() });
}

fn enqueue(kind: Kind, id: Id, params: anytype) bool {
    if (session.target.isEmpty() or changing() != null) return false;
    const json = std.json.Stringify.valueAlloc(page, params, .{}) catch return false;
    session.queued = .{ .kind = kind, .target = session.target, .id = id, .params_json = json };
    session.change_error.set("");
    session.next_try_ms = 0;
    return true;
}

/// Once per frame: collects a finished request, follows the companion, the
/// tab and the change topic, then starts the next request. True when
/// anything shown changed.
pub fn tick(context: Context, wanted: Target, active: bool) bool {
    var changed = collect(context);
    if (!session.target.eql(&wanted)) {
        clearLists();
        session.target = wanted;
        session.read_error.set("");
        session.change_error.set("");
        requestRefresh();
        changed = true;
    }
    // Showing the tab asks again, also after "needs update".
    if (active and !session.active) requestRefresh();
    session.active = active;
    const generation = companion_sync.changeGeneration();
    const every = if (wanted.host.isEmpty()) REFRESH_MS else REMOTE_REFRESH_MS;
    if (generation != session.seen_generation or (active and context.now_ms - session.last_list_ms >= every)) {
        session.seen_generation = generation;
        session.want_list = true;
        session.want_audit = true;
    }
    return pump(context) or changed;
}

fn clearLists() void {
    session.preferences.deinit(page);
    session.preferences = .empty;
    session.loaded = false;
    clearAudit();
}

fn clearAudit() void {
    session.entries.deinit(page);
    session.entries = .empty;
    if (session.arena) |arena| arena.deinit();
    session.arena = null;
    session.audit_loaded = false;
    session.has_more = false;
    session.want_more = false;
}

fn pump(context: Context) bool {
    if (session.flight != null or context.now_ms < session.next_try_ms) return false;
    if (session.queued) |queued| {
        switch (start(context, queued.kind, queued.target, queued.id, queued.params_json)) {
            .started => {
                page.free(queued.params_json);
                session.queued = null;
            },
            .busy => {},
            .unreachable_host => {
                page.free(queued.params_json);
                session.queued = null;
                finish(queued.kind, queued.target, queued.id, .{ .code = "offline", .message = "The companion's home device is not connected, so nothing was changed." });
                return true;
            },
        }
        return false;
    }
    if (!session.active or session.target.isEmpty() or !supported()) return false;
    const kind: Kind = if (session.want_list) .list else if (session.want_audit) .audit else if (session.want_more and session.entries.items.len > 0) .audit_more else return false;
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const id = session.target.companion.slice();
    const written = switch (kind) {
        .list => std.json.Stringify.value(.{ .companion_id = id }, .{}, &writer),
        .audit => std.json.Stringify.value(.{ .companion_id = id, .limit = AUDIT_PAGE }, .{}, &writer),
        else => blk: {
            const last = session.entries.items[session.entries.items.len - 1];
            break :blk std.json.Stringify.value(.{ .companion_id = id, .limit = AUDIT_PAGE, .before_ms = last.created_at_ms, .before_id = last.id }, .{}, &writer);
        },
    };
    written catch return false;
    switch (start(context, kind, session.target, .{}, writer.buffered())) {
        .started => {
            switch (kind) {
                .list => {
                    session.want_list = false;
                    session.last_list_ms = context.now_ms;
                },
                .audit => session.want_audit = false,
                else => session.want_more = false,
            }
            return false;
        },
        .busy => return false,
        .unreachable_host => {
            session.next_try_ms = context.now_ms + RETRY_MS;
            finish(kind, session.target, .{}, .{ .code = "offline", .message = "The companion's home device is not connected." });
            return true;
        },
    }
}

const Started = enum { started, busy, unreachable_host };

fn start(context: Context, kind: Kind, wanted: Target, id: Id, params_json: []const u8) Started {
    if (session.capture) {
        if (session.captured) |captured| page.free(captured.params_json);
        session.captured = .{ .kind = kind, .target = wanted, .params_json = page.dupe(u8, params_json) catch "" };
        session.flight = .{ .kind = kind, .target = wanted, .id = id, .via = .captured };
        return .started;
    }
    if (wanted.host.isEmpty()) {
        const job = spawn(context.pref_path, kind, params_json) orelse return .busy;
        session.flight = .{ .kind = kind, .target = wanted, .id = id, .via = .{ .local = job } };
        return .started;
    }
    const service = context.service orelse return .unreachable_host;
    const parsed = std.json.parseFromSlice(std.json.Value, page, params_json, .{}) catch return .busy;
    defer parsed.deinit();
    const ticket = service.beginRpc(wanted.host.slice(), kind.method(), parsed.value) catch |err| switch (err) {
        // The host's one request slot is shared with chat and roster reads.
        error.RuntimeRpcBusy, error.RuntimeRpcResultPending => return .busy,
        else => {
            log.debug("{s} not sent: {s}", .{ kind.method(), @errorName(err) });
            return .unreachable_host;
        },
    };
    session.flight = .{ .kind = kind, .target = wanted, .id = id, .via = .{ .remote = ticket } };
    return .started;
}

// ---- answers ---------------------------------------------------------------------------

fn collect(context: Context) bool {
    const flight = session.flight orelse return false;
    switch (flight.via) {
        .captured => return false,
        .local => |job| {
            if (!job.done.load(.acquire)) return false;
            session.flight = null;
            defer job.destroy();
            finishEnvelope(flight, job.response_json);
        },
        .remote => |ticket| {
            const service = context.service orelse {
                session.flight = null;
                finishEnvelope(flight, null);
                return true;
            };
            var result = (service.takeRpcResult(ticket) catch {
                session.flight = null;
                finishEnvelope(flight, null);
                return true;
            }) orelse return false;
            defer result.deinit();
            session.flight = null;
            finishEnvelope(flight, if (result == .response) result.response.json else null);
        },
    }
    return true;
}

fn finishEnvelope(flight: Flight, json: ?[]const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, page, json orelse return finish(flight.kind, flight.target, flight.id, .{}), .{}) catch
        return finish(flight.kind, flight.target, flight.id, .{});
    defer parsed.deinit();
    var reply: Reply = .{};
    if (parsed.value == .object) {
        if (parsed.value.object.get("error")) |err| if (err == .object) {
            reply.code = string(err.object, "code");
            if (reply.code.len == 0) reply.code = "error";
            reply.message = string(err.object, "message");
        };
        if (parsed.value.object.get("result")) |value| if (value == .object and reply.code.len == 0) {
            reply.result = value;
        };
    }
    finish(flight.kind, flight.target, flight.id, reply);
}

/// Tests: answers the captured request with a result or error envelope.
pub fn deliver(envelope_json: []const u8) void {
    const flight = session.flight orelse return;
    session.flight = null;
    finishEnvelope(flight, envelope_json);
}

fn finish(kind: Kind, wanted: Target, id: Id, reply: Reply) void {
    // The user moved on to another companion meanwhile.
    const current = session.target.eql(&wanted);
    if (kind.mutates()) {
        // Re-read whatever happened, also when the answer got lost.
        session.want_list = true;
        session.want_audit = true;
        if (!current) return;
        const result = reply.result orelse return session.change_error.set(errorMessage(kind, reply));
        if (kind == .delete) {
            for (session.preferences.items, 0..) |*item, index| if (item.id.eql(id.slice())) {
                _ = session.preferences.orderedRemove(index);
                break;
            };
        } else if (result.object.get("item")) |value| if (preferenceFrom(value)) |changed| {
            for (session.preferences.items) |*item| if (item.id.eql(changed.id.slice())) {
                // Only the list names the workspace.
                const label = item.workspace_label;
                item.* = changed;
                if (item.workspace_label.isEmpty()) item.workspace_label = label;
            };
        };
        return;
    }
    if (!current) return;
    const result = reply.result orelse {
        if (companion_rules.isUnsupportedCode(reply.code)) session.unsupported = true else session.read_error.set(errorMessage(kind, reply));
        return;
    };
    session.read_error.set("");
    (if (kind == .list) applyList(result.object) else applyAudit(result.object, kind == .audit_more)) catch
        session.read_error.set("There is not enough memory to show the decisions.");
}

fn preferenceFrom(value: std.json.Value) ?Preference {
    if (value != .object) return null;
    const object = value.object;
    var item: Preference = .{};
    item.id.set(string(object, "id"));
    if (item.id.isEmpty()) return null;
    item.runtime_id.set(string(object, "runtime_id"));
    item.workspace_id.set(string(object, "workspace_id"));
    item.workspace_label.set(string(object, "workspace_label"));
    item.decision_type.set(string(object, "decision_type"));
    item.label.set(string(object, "label"));
    item.enabled = if (object.get("enabled")) |on| on == .bool and on.bool else true;
    item.revision = integer(object, "revision");
    item.updated_at_ms = integer(object, "updated_at_ms");
    return item;
}

fn applyList(root: std.json.ObjectMap) !void {
    var rows: std.ArrayList(Preference) = .empty;
    errdefer rows.deinit(page);
    if (root.get("items")) |list| if (list == .array) for (list.array.items) |value| {
        if (preferenceFrom(value)) |item| try rows.append(page, item);
    };
    session.preferences.deinit(page);
    session.preferences = rows;
    session.loaded = true;
}

/// The newest page goes before what is already shown, so someone reading
/// further down keeps the pages they loaded.
fn applyAudit(root: std.json.ObjectMap, older: bool) !void {
    if (session.arena == null) session.arena = .init(page);
    const arena = session.arena.?.allocator();
    var fresh: std.ArrayList(Entry) = .empty;
    defer fresh.deinit(page);
    var meets = false;
    const known = session.entries.items;
    if (root.get("items")) |list| if (list == .array) for (list.array.items) |value| {
        if (value != .object) continue;
        const object = value.object;
        const id = string(object, "id");
        if (id.len == 0) continue;
        if (for (known) |entry| {
            if (std.mem.eql(u8, entry.id, id)) break true;
        } else false) {
            meets = true;
            continue;
        }
        try fresh.append(page, .{
            .id = try arena.dupe(u8, id),
            .event = try arena.dupe(u8, string(object, "event")),
            .runtime_id = try arena.dupe(u8, string(object, "runtime_id")),
            .workspace_id = try arena.dupe(u8, string(object, "workspace_id")),
            .workspace_label = try arena.dupe(u8, string(object, "workspace_label")),
            .decision_type = try arena.dupe(u8, string(object, "decision_type")),
            .title = try arena.dupe(u8, string(object, "title")),
            .summary = try arena.dupe(u8, string(object, "summary")),
            .reason = try arena.dupe(u8, string(object, "reason")),
            .source_thread_id = try arena.dupe(u8, string(object, "source_thread_id")),
            .created_at_ms = integer(object, "created_at_ms"),
        });
    };
    const more = if (root.get("has_more")) |value| value == .bool and value.bool else false;
    if (older) {
        try session.entries.appendSlice(page, fresh.items);
        session.has_more = more;
        return;
    }
    // Nothing in common: entries are missing in between, so start over.
    if (!meets) session.entries.clearRetainingCapacity();
    if (!meets) session.has_more = more;
    try session.entries.insertSlice(page, 0, fresh.items);
    session.audit_loaded = true;
}

fn errorMessage(kind: Kind, reply: Reply) []const u8 {
    if (reply.code.len == 0) return if (kind.mutates()) "No answer from the companion's device, so the change may not be saved." else "Could not reach the companion's device.";
    // These come with a sentence for the user; others are for developers.
    for ([_][]const u8{ "invalid_decision_type", "scope_required", "conflict", "not_found", "offline" }) |code| {
        if (reply.message.len > 0 and std.mem.eql(u8, reply.code, code)) return reply.message;
    }
    if (kind.mutates()) {
        if (std.mem.eql(u8, reply.code, "access_denied") or companion_rules.isUnsupportedCode(reply.code)) return "This device is not allowed to change that.";
        return "The companion's device refused the change.";
    }
    return "The companion's device could not read its decisions.";
}

fn string(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn integer(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer) value.integer else 0;
}

// ---- worker ----------------------------------------------------------------------------

fn spawn(pref_path: []const u8, kind: Kind, params_json: []const u8) ?*Job {
    const job = page.create(Job) catch return null;
    const path = page.dupe(u8, pref_path) catch {
        page.destroy(job);
        return null;
    };
    const params = page.dupe(u8, params_json) catch {
        page.free(path);
        page.destroy(job);
        return null;
    };
    job.* = .{ .kind = kind, .pref_path = path, .params_json = params };
    job.worker = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.destroy();
        return null;
    };
    return job;
}

fn workerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(page);
    defer arena.deinit();
    const allocator = arena.allocator();
    const params = std.json.parseFromSliceLeaky(std.json.Value, allocator, job.params_json, .{}) catch return;
    const response = daemon_client.requestAlloc(allocator, job.pref_path, job.kind.method(), params, 1) catch |err| {
        log.debug("{s} failed: {s}", .{ job.kind.method(), @errorName(err) });
        return;
    };
    job.response_json = page.dupe(u8, response) catch null;
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

fn testTarget(host: []const u8, id: []const u8) Target {
    var value: Target = .{};
    value.host.set(host);
    value.companion.set(id);
    return value;
}

fn testTick(wanted: Target, now_ms: i64) void {
    _ = tick(.{ .pref_path = "", .service = null, .now_ms = now_ms }, wanted, true);
}

test "decision preferences: a change shows once confirmed, and a refusal says why" {
    reset();
    defer reset();
    captureRequests();
    const moss = testTarget("", "cmp_a");
    testTick(moss, 1);
    try testing.expectEqual(Kind.list, lastRequest().?.kind);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_a\"}", lastRequest().?.params_json);
    deliver(
        \\{"result":{"items":[{"id":"dlg_1","companion_id":"cmp_a","runtime_id":"","workspace_id":"w","workspace_label":"Game","decision_type":"map-defaults","label":"Map defaults","enabled":true,"revision":3,"updated_at_ms":5}]}}
    );
    try testing.expectEqualStrings("Map defaults", preferences()[0].title());

    try testing.expect(update(&preferences()[0], "Map defaults", false));
    try testing.expect(!delete(&preferences()[0])); // one change at a time
    testTick(moss, 2);
    try testing.expectEqualStrings("{\"id\":\"dlg_1\",\"companion_id\":\"cmp_a\",\"runtime_id\":\"\",\"workspace_id\":\"w\",\"decision_type\":\"map-defaults\",\"label\":\"Map defaults\",\"enabled\":false,\"revision\":3}", lastRequest().?.params_json);
    try testing.expect(preferences()[0].enabled);
    deliver("{\"error\":{\"code\":\"conflict\",\"message\":\"This preference was changed or added elsewhere. Reload it and try again.\"}}");
    try testing.expect(preferences()[0].enabled);
    try testing.expect(std.mem.startsWith(u8, changeError(), "This preference was changed"));
    // The list is read again on its own.
    testTick(moss, 3);
    try testing.expectEqual(Kind.list, lastRequest().?.kind);
    deliver("{\"result\":{\"items\":[{\"id\":\"dlg_1\",\"workspace_id\":\"w\",\"workspace_label\":\"Game\",\"decision_type\":\"map-defaults\",\"label\":\"Maps\",\"enabled\":true,\"revision\":4}]}}");
    try testing.expect(update(&preferences()[0], "Maps", false));
    try testing.expectEqualStrings("", changeError());
    testTick(moss, 4);
    deliver("{\"result\":{\"item\":{\"id\":\"dlg_1\",\"workspace_id\":\"w\",\"decision_type\":\"map-defaults\",\"label\":\"Maps\",\"enabled\":false,\"revision\":5}}}");
    try testing.expect(!preferences()[0].enabled);
    try testing.expectEqual(@as(i64, 5), preferences()[0].revision);
    try testing.expectEqualStrings("Game", preferences()[0].workspace_label.slice());

    try testing.expect(delete(&preferences()[0]));
    testTick(moss, 5);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_a\",\"id\":\"dlg_1\"}", lastRequest().?.params_json);
    deliver("{\"result\":{\"deleted\":true}}");
    try testing.expectEqual(@as(usize, 0), preferences().len);
}

test "decision log: pages append, new entries go on top, a gap starts over" {
    reset();
    defer reset();
    captureRequests();
    const moss = testTarget("prof_1", "cmp_a");
    testTick(moss, 1);
    deliver("{\"result\":{\"items\":[]}}");
    testTick(moss, 1);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_a\",\"limit\":50}", lastRequest().?.params_json);
    deliver("{\"result\":{\"items\":[{\"id\":\"c\",\"event\":\"escalated\",\"title\":\"C\",\"created_at_ms\":30},{\"id\":\"b\",\"event\":\"escalated\",\"title\":\"B\",\"created_at_ms\":20}],\"has_more\":true}}");
    try testing.expect(hasMore());
    requestMore();
    testTick(moss, 2);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_a\",\"limit\":50,\"before_ms\":20,\"before_id\":\"b\"}", lastRequest().?.params_json);
    deliver("{\"result\":{\"items\":[{\"id\":\"a\",\"event\":\"escalated\",\"title\":\"A\",\"created_at_ms\":10}],\"has_more\":false}}");
    try testing.expectEqual(@as(usize, 3), entries().len);
    try testing.expect(!hasMore());

    requestRefresh();
    testTick(moss, 3);
    deliver("{\"result\":{\"items\":[]}}");
    testTick(moss, 3);
    deliver("{\"result\":{\"items\":[{\"id\":\"d\",\"event\":\"escalated\",\"title\":\"D\",\"created_at_ms\":40},{\"id\":\"c\",\"event\":\"escalated\",\"title\":\"C\",\"created_at_ms\":30}],\"has_more\":true}}");
    try testing.expectEqual(@as(usize, 4), entries().len);
    try testing.expectEqualStrings("d", entries()[0].id);
    try testing.expect(!hasMore());

    requestRefresh();
    testTick(moss, 4);
    deliver("{\"result\":{\"items\":[]}}");
    testTick(moss, 4);
    deliver("{\"result\":{\"items\":[{\"id\":\"z\",\"event\":\"escalated\",\"title\":\"Z\",\"created_at_ms\":90}],\"has_more\":true}}");
    try testing.expectEqual(@as(usize, 1), entries().len);
    try testing.expect(hasMore());

    // An older host has none of this; another companion's late answer is dropped.
    requestRefresh();
    testTick(moss, 5);
    deliver("{\"error\":{\"code\":\"method_not_found\",\"message\":\"unknown method\"}}");
    try testing.expect(!supported());
}
