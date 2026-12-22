//! The active companion's private skills over `companion.skill.list/read/
//! write/remove`, on the daemon the companion lives on: this machine's (worker
//! threads, like `companion_rules`) or a paired host's (`RuntimeService`,
//! like `remote_companion_sync`), never one in place of the other.
//!
//! One request runs at a time. Mutations go first; the list re-reads after
//! every mutation and `companions` change entry, and on a timer, only while
//! the Skills tab shows. Session data lives in module state: per process,
//! never persisted, cleared by `reset` in tests. Drafts belong to the UI
//! (`ui/companion_skills_panel.zig`); nothing here ever replaces one.

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const runtime_service = @import("../runtime/service.zig");
const companion_roster = @import("companion_roster.zig");
const companion_rules = @import("companion_rules.zig");
const companion_sync = @import("companion_sync.zig");

const log = std.log.scoped(.companion_skills);
const page = std.heap.page_allocator;

/// The daemon's cap for one SKILL.md (`daemon/companion_skills.zig`).
pub const MAX_CONTENT_BYTES: usize = 64 * 1024;
/// Re-list while the tab shows. A paired host sends this client no change
/// entries, so its list refreshes sooner.
const REFRESH_MS: i64 = 60_000;
const REMOTE_REFRESH_MS: i64 = 10_000;
const RETRY_MS: i64 = 5_000;

pub const Kind = enum {
    list,
    read,
    write,
    remove,

    pub fn method(self: Kind) []const u8 {
        return switch (self) {
            .list => "companion.skill.list",
            .read => "companion.skill.read",
            .write => "companion.skill.write",
            .remove => "companion.skill.remove",
        };
    }

    fn mutates(self: Kind) bool {
        return self == .write or self == .remove;
    }
};

pub const Name = companion_roster.Text(64);
pub const Fingerprint = companion_roster.Text(128);

/// Which companion, on which daemon. An empty `host` is this machine.
pub const Target = struct {
    host: companion_roster.Text(64) = .{},
    companion: companion_roster.Text(96) = .{},

    pub fn eql(self: *const Target, other: *const Target) bool {
        return self.host.eql(other.host.slice()) and self.companion.eql(other.companion.slice());
    }

    pub fn isEmpty(self: *const Target) bool {
        return self.companion.isEmpty();
    }
};

pub const Problem = enum { invalid_frontmatter, name_mismatch, too_large, invalid_utf8, unreadable };

/// A row of the list. Slices live until the next list lands.
pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    other_files: usize,
    /// Empty when the file could not be read whole.
    fingerprint: []const u8,
    problem: ?Problem,
};

pub const Opened = struct {
    name: Name = .{},
    state: enum { loading, ready, failed } = .loading,
    /// Whole SKILL.md of the last read.
    content: []u8 = &.{},
    path: []u8 = &.{},
    fingerprint: Fingerprint = .{},
    /// Counts landed reads, so a reload can tell when it is done.
    reads: u32 = 0,
    /// Why the last read failed; empty after a good one.
    message: companion_roster.Text(256) = .{},

    fn deinit(self: *Opened) void {
        page.free(self.content);
        page.free(self.path);
        self.* = .{};
    }
};

/// A finished write or removal, for the UI to act on once.
pub const Outcome = struct {
    target: Target,
    kind: Kind,
    name: Name,
    ok: bool,
    /// `skill_conflict`: the file changed since it was opened.
    conflict: bool = false,
    message: companion_roster.Text(256) = .{},
    /// The written file's new fingerprint.
    fingerprint: Fingerprint = .{},
    /// Removal uncovered an older copy that is now in use.
    legacy_remains: bool = false,
};

/// A daemon's answer: a result object, an error, or (no `code`) no answer.
pub const Reply = struct {
    result: ?std.json.Value = null,
    code: []const u8 = "",
    message: []const u8 = "",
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
    name: Name,
    via: union(enum) { local: *Job, remote: runtime_service.RpcTicket, captured },
};

/// Tests: the newest request instead of a daemon call; `deliver` answers it.
pub const Captured = struct { kind: Kind, target: Target, params_json: []const u8 };

const Session = struct {
    target: Target = .{},
    active: bool = false,
    /// The daemon answered that it has no skill methods.
    unsupported: bool = false,
    arena: ?std.heap.ArenaAllocator = null,
    skills: []const Skill = &.{},
    total: usize = 0,
    loaded: bool = false,
    list_error: companion_roster.Text(256) = .{},
    want_list: bool = false,
    last_list_ms: i64 = 0,
    next_try_ms: i64 = 0,
    seen_generation: u64 = 0,
    opened: ?Opened = null,
    want_read: bool = false,
    /// A write or removal waiting for its turn.
    queued: ?struct { kind: Kind, target: Target, name: Name, params_json: []u8 } = null,
    flight: ?Flight = null,
    outcome: ?Outcome = null,
    capture: bool = false,
    captured: ?Captured = null,
};

var session: Session = .{};

pub fn reset() void {
    if (session.flight) |flight| if (flight.via == .local) flight.via.local.destroy();
    if (session.queued) |queued| page.free(queued.params_json);
    if (session.captured) |captured| page.free(captured.params_json);
    if (session.opened) |*value| value.deinit();
    if (session.arena) |arena| arena.deinit();
    session = .{};
}

pub fn captureRequests() void {
    session.capture = true;
}

pub fn lastRequest() ?Captured {
    return session.captured;
}

// ---- reads -----------------------------------------------------------------------------

pub fn skills() []const Skill {
    return session.skills;
}

pub fn total() usize {
    return session.total;
}

pub fn loaded() bool {
    return session.loaded;
}

pub fn listError() []const u8 {
    return session.list_error.slice();
}

/// False when the companion's own daemon is too old for skills.
pub fn supported() bool {
    if (session.unsupported) return false;
    return !session.target.host.isEmpty() or daemon_features.current().allows(.companion_skills);
}

pub fn find(name: []const u8) ?*const Skill {
    for (session.skills) |*skill| if (std.mem.eql(u8, skill.name, name)) return skill;
    return null;
}

pub fn target() Target {
    return session.target;
}

pub fn opened() ?*const Opened {
    return if (session.opened) |*value| value else null;
}

/// A write or removal has not been answered yet.
pub fn mutating() bool {
    return session.queued != null or (session.flight != null and session.flight.?.kind.mutates());
}

pub fn takeOutcome() ?Outcome {
    defer session.outcome = null;
    return session.outcome;
}

// ---- requests --------------------------------------------------------------------------

pub fn requestRefresh() void {
    session.want_list = true;
    session.unsupported = false;
    session.next_try_ms = 0;
}

/// Opens a skill: reads it whole. The list keeps its place behind it.
pub fn open(name: []const u8) void {
    close();
    session.opened = .{};
    session.opened.?.name.set(name);
    session.want_read = true;
    session.next_try_ms = 0;
}

/// Re-reads the open skill; the old content stays until the new one lands.
pub fn reopen() void {
    if (session.opened) |*value| {
        if (value.state == .failed) value.state = .loading;
        value.message.set("");
        session.want_read = true;
        session.next_try_ms = 0;
    }
}

pub fn close() void {
    if (session.opened) |*value| value.deinit();
    session.opened = null;
    session.want_read = false;
}

/// Saves the whole file over the version `fingerprint` names. False when a
/// change is still running or the content could not be sent whole.
pub fn write(name: []const u8, content: []const u8, fingerprint: []const u8) bool {
    if (fingerprint.len == 0 or content.len > MAX_CONTENT_BYTES or !std.unicode.utf8ValidateSlice(content)) return false;
    return enqueue(.write, name, .{ .id = session.target.companion.slice(), .name = name, .content = content, .expected_fingerprint = fingerprint });
}

pub fn remove(name: []const u8) bool {
    return enqueue(.remove, name, .{ .id = session.target.companion.slice(), .name = name });
}

fn enqueue(kind: Kind, name: []const u8, params: anytype) bool {
    if (session.target.isEmpty() or mutating()) return false;
    const json = std.json.Stringify.valueAlloc(page, params, .{}) catch return false;
    session.queued = .{ .kind = kind, .target = session.target, .name = .{}, .params_json = json };
    session.queued.?.name.set(name);
    session.next_try_ms = 0;
    return true;
}

pub const Context = struct {
    pref_path: []const u8,
    service: ?*runtime_service,
    now_ms: i64,
};

/// Once per frame: collects a finished request, follows the companion, the
/// tab and the change topic, then starts the next request. True when
/// anything shown changed.
pub fn tick(context: Context, wanted: Target, active: bool) bool {
    var changed = collect(context);
    if (!session.target.eql(&wanted)) {
        close();
        clearList();
        session.target = wanted;
        requestRefresh();
        changed = true;
    }
    // Showing the tab asks again, also after "needs update".
    if (active and !session.active) requestRefresh();
    session.active = active;
    const generation = companion_sync.changeGeneration();
    if (generation != session.seen_generation) {
        session.seen_generation = generation;
        session.want_list = true;
    }
    const every = if (wanted.host.isEmpty()) REFRESH_MS else REMOTE_REFRESH_MS;
    if (active and context.now_ms - session.last_list_ms >= every) session.want_list = true;
    return pump(context) or changed;
}

fn clearList() void {
    if (session.arena) |arena| arena.deinit();
    session.arena = null;
    session.skills = &.{};
    session.total = 0;
    session.loaded = false;
    session.list_error.set("");
}

fn pump(context: Context) bool {
    if (session.flight != null or context.now_ms < session.next_try_ms) return false;
    if (session.queued) |queued| {
        switch (start(context, queued.kind, queued.target, queued.name, queued.params_json)) {
            .started => {
                page.free(queued.params_json);
                session.queued = null;
            },
            .busy => {},
            .unreachable_host => {
                page.free(queued.params_json);
                session.queued = null;
                finish(queued.kind, queued.target, queued.name, .{ .code = "offline", .message = "The companion's home device is not connected, so nothing was changed." });
                return true;
            },
        }
        return false;
    }
    if (!session.active or session.target.isEmpty() or !supported()) return false;
    const kind: Kind = if (session.want_read and session.opened != null) .read else if (session.want_list) .list else return false;
    var name: Name = .{};
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const id = session.target.companion.slice();
    if (kind == .read) {
        name = session.opened.?.name;
        std.json.Stringify.value(.{ .id = id, .name = name.slice() }, .{}, &writer) catch return false;
    } else std.json.Stringify.value(.{ .id = id }, .{}, &writer) catch return false;
    switch (start(context, kind, session.target, name, writer.buffered())) {
        .started => {
            if (kind == .read) session.want_read = false else {
                session.want_list = false;
                session.last_list_ms = context.now_ms;
            }
            return false;
        },
        .busy => return false,
        .unreachable_host => {
            session.next_try_ms = context.now_ms + RETRY_MS;
            finish(kind, session.target, name, .{ .code = "offline", .message = "The companion's home device is not connected." });
            return true;
        },
    }
}

const Started = enum { started, busy, unreachable_host };

fn start(context: Context, kind: Kind, wanted: Target, name: Name, params_json: []const u8) Started {
    if (session.capture) {
        if (session.captured) |captured| page.free(captured.params_json);
        session.captured = .{ .kind = kind, .target = wanted, .params_json = page.dupe(u8, params_json) catch "" };
        session.flight = .{ .kind = kind, .target = wanted, .name = name, .via = .captured };
        return .started;
    }
    if (wanted.host.isEmpty()) {
        const job = spawn(context.pref_path, kind, params_json) orelse return .busy;
        session.flight = .{ .kind = kind, .target = wanted, .name = name, .via = .{ .local = job } };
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
    session.flight = .{ .kind = kind, .target = wanted, .name = name, .via = .{ .remote = ticket } };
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
    const no_answer: Reply = .{};
    const parsed = std.json.parseFromSlice(std.json.Value, page, json orelse return finish(flight.kind, flight.target, flight.name, no_answer), .{}) catch
        return finish(flight.kind, flight.target, flight.name, no_answer);
    defer parsed.deinit();
    var reply = no_answer;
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
    finish(flight.kind, flight.target, flight.name, reply);
}

/// Tests: answers the captured request with a result or error envelope.
pub fn deliver(envelope_json: []const u8) void {
    const flight = session.flight orelse return;
    session.flight = null;
    finishEnvelope(flight, envelope_json);
}

fn finish(kind: Kind, wanted: Target, name: Name, reply: Reply) void {
    if (kind.mutates()) {
        // Re-read whatever happened, also when the answer got lost.
        session.want_list = true;
        var outcome: Outcome = .{ .target = wanted, .kind = kind, .name = name, .ok = reply.result != null };
        if (reply.result) |result| {
            outcome.fingerprint.set(string(result.object, "fingerprint"));
            outcome.legacy_remains = if (result.object.get("legacy_remains")) |value| value == .bool and value.bool else false;
        } else {
            outcome.conflict = std.mem.eql(u8, reply.code, "skill_conflict");
            outcome.message.set(errorMessage(kind, reply));
        }
        session.outcome = outcome;
        return;
    }
    // The user moved on to another companion meanwhile.
    if (!session.target.eql(&wanted)) return;
    if (kind == .list) {
        if (reply.result) |result| {
            applyList(result.object) catch session.list_error.set("There is not enough memory to show the skills.");
        } else if (companion_rules.isUnsupportedCode(reply.code)) {
            session.unsupported = true;
        } else session.list_error.set(errorMessage(kind, reply));
        return;
    }
    const value = if (session.opened) |*current| current else return;
    if (!value.name.eql(name.slice())) return;
    const result = reply.result orelse {
        // A failed re-read keeps what is already shown.
        if (value.state != .ready) value.state = .failed;
        value.message.set(errorMessage(kind, reply));
        return;
    };
    applyRead(value, result.object) catch {
        value.state = .failed;
        value.message.set("This skill could not be read completely, so it can't be shown or edited here. The file itself is unchanged.");
    };
}

fn applyList(root: std.json.ObjectMap) !void {
    var arena_state = std.heap.ArenaAllocator.init(page);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: std.ArrayList(Skill) = .empty;
    if (root.get("skills")) |list| if (list == .array) for (list.array.items) |item| {
        if (item != .object) continue;
        const name = string(item.object, "name");
        if (name.len == 0) continue;
        const problem = string(item.object, "problem");
        try rows.append(arena, .{
            .name = try arena.dupe(u8, name),
            .description = try arena.dupe(u8, string(item.object, "description")),
            .path = try arena.dupe(u8, string(item.object, "path")),
            .other_files = integer(item.object, "other_files"),
            .fingerprint = try arena.dupe(u8, string(item.object, "fingerprint")),
            // A problem this version does not know still gets a note.
            .problem = if (problem.len == 0) null else std.meta.stringToEnum(Problem, problem) orelse .unreadable,
        });
    };
    clearList();
    session.arena = arena_state;
    session.skills = rows.items;
    session.total = @max(integer(root, "total"), rows.items.len);
    session.loaded = true;
}

fn applyRead(value: *Opened, root: std.json.ObjectMap) !void {
    const content = root.get("content") orelse return error.Incomplete;
    const fingerprint = string(root, "fingerprint");
    if (content != .string or fingerprint.len == 0 or fingerprint.len > 128) return error.Incomplete;
    const text = try page.dupe(u8, content.string);
    errdefer page.free(text);
    const path = try page.dupe(u8, string(root, "path"));
    page.free(value.content);
    page.free(value.path);
    value.content = text;
    value.path = path;
    value.fingerprint.set(fingerprint);
    value.message.set("");
    value.reads +%= 1;
    value.state = .ready;
}

/// The open skill as just saved, ahead of any re-read. False when it could
/// not be kept; the caller reads it again.
pub fn adoptWritten(name: []const u8, content: []const u8, fingerprint: []const u8) bool {
    const value = if (session.opened) |*current| current else return false;
    if (!value.name.eql(name) or fingerprint.len == 0) return false;
    const text = page.dupe(u8, content) catch return false;
    page.free(value.content);
    value.content = text;
    value.fingerprint.set(fingerprint);
    value.state = .ready;
    return true;
}

fn errorMessage(kind: Kind, reply: Reply) []const u8 {
    if (reply.code.len == 0) return switch (kind) {
        .write => "No answer from the companion's device, so the change may not be saved.",
        .remove => "No answer from the companion's device, so the skill may still be there.",
        .list, .read => "Could not reach the companion's device.",
    };
    // Skill errors carry a sentence for the user; others are for developers.
    if (reply.message.len > 0 and (std.mem.startsWith(u8, reply.code, "skill_") or std.mem.eql(u8, reply.code, "offline"))) return reply.message;
    if (std.mem.eql(u8, reply.code, "not_found")) return "That companion no longer exists.";
    if (companion_rules.isUnsupportedCode(reply.code)) return if (kind.mutates()) "This device is not allowed to change the companion's skills." else daemon_features.UPDATE_NEEDED_REASON;
    return if (kind.mutates()) "The companion's device refused the change." else "The companion's device could not read its skills.";
}

fn string(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn integer(object: std.json.ObjectMap, key: []const u8) usize {
    const value = object.get(key) orelse return 0;
    return if (value == .integer) std.math.cast(usize, value.integer) orelse 0 else 0;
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

test "skills list and open on the companion's own host, and late answers for another one are dropped" {
    reset();
    defer reset();
    captureRequests();
    const local = testTarget("", "cmp_a");
    testTick(local, 1);
    try testing.expectEqual(Kind.list, lastRequest().?.kind);
    try testing.expectEqualStrings("{\"id\":\"cmp_a\"}", lastRequest().?.params_json);
    deliver(
        \\{"result":{"skills":[{"name":"deploy","description":"Ship it","path":"/s/deploy/SKILL.md","legacy":false,"other_files":2,"fingerprint":"f1","problem":null},
        \\{"name":"odd","description":"","path":"/s/odd/SKILL.md","legacy":true,"other_files":0,"problem":"too_large"}],"total":2}}
    );
    try testing.expect(loaded() and skills().len == 2);
    try testing.expectEqual(@as(usize, 2), find("deploy").?.other_files);
    try testing.expectEqual(Problem.too_large, find("odd").?.problem.?);

    open("deploy");
    testTick(local, 2);
    try testing.expectEqualStrings("{\"id\":\"cmp_a\",\"name\":\"deploy\"}", lastRequest().?.params_json);
    // Switching away while the read runs: its answer must not show up there.
    const remote = testTarget("host-1", "cmp_a");
    testTick(remote, 3);
    try testing.expect(!loaded() and opened() == null);
    deliver("{\"result\":{\"name\":\"deploy\",\"path\":\"p\",\"legacy\":false,\"content\":\"x\",\"fingerprint\":\"f1\"}}");
    try testing.expect(opened() == null);
    testTick(remote, 4);
    try testing.expectEqual(Kind.list, lastRequest().?.kind);
    try testing.expectEqualStrings("host-1", lastRequest().?.target.host.slice());
    // An older paired host does not expose the method.
    deliver("{\"error\":{\"code\":\"forbidden\",\"message\":\"method is not exposed to paired clients\"}}");
    try testing.expect(!supported());
    testTick(remote, 5);
    try testing.expect(session.flight == null);
    // A companion back on this machine is unaffected.
    testTick(local, 6);
    try testing.expect(supported());
}

test "skill content is held whole and writes name the opened version" {
    reset();
    defer reset();
    captureRequests();
    const local = testTarget("", "cmp_a");
    testTick(local, 1);
    deliver("{\"result\":{\"skills\":[],\"total\":0}}");
    const content = try testing.allocator.alloc(u8, MAX_CONTENT_BYTES);
    defer testing.allocator.free(content);
    @memset(content, '\t');
    open("big");
    testTick(local, 2);
    const answer = try std.json.Stringify.valueAlloc(testing.allocator, .{ .result = .{ .name = "big", .path = "p", .legacy = false, .content = content, .fingerprint = "f1" } }, .{});
    defer testing.allocator.free(answer);
    deliver(answer);
    try testing.expectEqualStrings(content, opened().?.content);

    try testing.expect(!write("big", content, ""));
    try testing.expect(write("big", content, opened().?.fingerprint.slice()));
    try testing.expect(!remove("big"));
    testTick(local, 3);
    const sent = try std.json.parseFromSlice(std.json.Value, testing.allocator, lastRequest().?.params_json, .{});
    defer sent.deinit();
    try testing.expectEqualStrings(content, sent.value.object.get("content").?.string);
    try testing.expectEqualStrings("f1", sent.value.object.get("expected_fingerprint").?.string);
    deliver("{\"error\":{\"code\":\"skill_conflict\",\"message\":\"The skill changed.\"}}");
    const outcome = takeOutcome().?;
    try testing.expect(!outcome.ok and outcome.conflict);
    try testing.expectEqualStrings("The skill changed.", outcome.message.slice());
    try testing.expect(takeOutcome() == null and !mutating());
}
