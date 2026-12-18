//! Desktop question snapshots. Workers own the RPC data, drafts live on
//! the UI thread and follow a card between the chat and Needs you.
const std = @import("std");
const daemon = @import("../daemon/client.zig");
const features = @import("../daemon/features.zig");
const Field = @import("../ui/text_edit.zig").Field;
const wakeup = @import("loop_wakeup");
const Allocator = std.mem.Allocator;
const page = std.heap.page_allocator;
const String = []const u8;

pub const Option = struct {
    id: String,
    label: String,
    description: ?String = null,
    recommended: bool = false,
};
pub const Question = struct {
    id: String,
    question: String,
    kind: enum { single, multi, yes_no, text },
    options: []const Option = &.{},
    allow_other: bool = false,
    default: []const String = &.{},
};
pub const Answer = struct {
    id: String,
    selected: []const String = &.{},
    other: ?String = null,
    text: ?String = null,
};
pub const Action = enum { snooze, dismiss, delegate };
pub const Status = enum { open, resolved, snoozed, dismissed, delegated };

pub const Card = struct {
    id: String,
    thread_id: String,
    workspace_id: String,
    turn_id: String,
    title: String,
    status: Status,
    ask: ?String = null,
    why: ?String = null,
    companion_id: ?String = null,
    companion_name: ?String = null,
    companion_thread_id: ?String = null,
    context_message_id: ?String = null,
    actions: []const String = &.{},
    questions: []const Question,
    answers: ?[]const Answer = null,

    pub fn belongsTo(self: Card, id: String) bool {
        return std.mem.eql(u8, self.companion_id orelse return false, id);
    }
    pub fn contextThread(self: Card) String {
        if (self.companion_thread_id) |t| if (t.len > 0) return t;
        return self.thread_id;
    }
    pub fn offers(self: Card, action: Action) bool {
        return self.status == .open and includes(self.actions, @tagName(action));
    }

    pub fn key(self: Card) u64 {
        return std.hash.Wyhash.hash(0, self.id);
    }
};
const List = struct { items: []const Card };
pub fn includes(ids: []const String, id: String) bool {
    for (ids) |v| if (std.mem.eql(u8, v, id)) return true;
    return false;
}

pub const Draft = struct {
    selected: []bool,
    other: bool = false,
    field: Field = .{ .max_bytes = 1600 },

    fn init(a: Allocator, q: Question) !Draft {
        const selected = try a.alloc(bool, q.options.len);
        for (q.options, selected) |o, *v| v.* = includes(q.default, o.id);
        return .{ .selected = selected };
    }

    pub fn choose(self: *Draft, q: Question, idx: usize) void {
        const other = idx == q.options.len;
        if (other and !q.allow_other or idx > q.options.len) return;
        if (q.kind != .multi) {
            @memset(self.selected, false);
            self.other = false;
        }
        if (other) self.other = !self.other else self.selected[idx] = !self.selected[idx];
    }

    fn answer(self: *const Draft, a: Allocator, q: Question) !Answer {
        var ids: std.ArrayList(String) = .empty;
        for (q.options, self.selected) |opt, yes| if (yes) {
            try ids.append(a, opt.id);
        };
        const input = std.mem.trim(u8, self.field.value(), " \r\n\t");
        if (q.kind == .text or self.other) {
            if (input.len == 0) return error.Incomplete;
        } else if (ids.items.len == 0) return error.Incomplete;
        return .{ .id = q.id, .selected = ids.items, .text = if (q.kind == .text) input else null, .other = if (self.other) input else null };
    }

    fn deinit(self: *Draft, a: Allocator) void {
        self.field.deinit(a);
        a.free(self.selected);
    }
};

pub const State = struct {
    snapshot: ?*Job = null,
    loading: ?*Job = null,
    sending: ?*Job = null,
    drafts: std.AutoHashMapUnmanaged(u64, []Draft) = .empty,
    failed: ?u64 = null,
    incomplete: ?u64 = null,
    next_ms: u64 = 0,
    retry_ms: u64 = 0,
    requested_thread: ?u64 = null,
    revision: u64 = 0,

    pub fn deinit(self: *State, a: Allocator) void {
        if (self.snapshot) |j| j.release();
        if (self.loading) |j| j.release();
        if (self.sending) |j| j.release();
        var it = self.drafts.iterator();
        while (it.next()) |e| freeDrafts(a, e.value_ptr.*);
        self.drafts.deinit(a);
        self.* = .{};
    }

    fn freeDrafts(a: Allocator, ds: []Draft) void {
        for (ds) |*d| d.deinit(a);
        a.free(ds);
    }

    pub fn draftsFor(self: *State, a: Allocator, c: Card) ![]Draft {
        if (self.drafts.get(c.key())) |ds| return ds;
        const ds = try a.alloc(Draft, c.questions.len);
        var n: usize = 0;
        errdefer {
            for (ds[0..n]) |*d| d.deinit(a);
            a.free(ds);
        }
        for (c.questions, ds) |q, *d| {
            d.* = try Draft.init(a, q);
            n += 1;
        }
        try self.drafts.put(a, c.key(), ds);
        return ds;
    }

    pub fn installTestCards(self: *State, thread: String, cards: []const Card) !void {
        if (!@import("builtin").is_test) @compileError("test fixture");
        const job = try Job.create("", thread);
        job.global = cards;
        self.snapshot = job;
    }

    pub fn installTestHistory(self: *State, thread: String, cards: []const Card) !void {
        if (!@import("builtin").is_test) @compileError("test fixture");
        if (self.snapshot) |old| old.release();
        const job = try Job.create("", thread);
        job.history = cards;
        self.snapshot = job;
    }

    pub fn open(self: *const State) []const Card {
        return if (self.snapshot) |j| j.global else &.{};
    }

    pub fn history(self: *const State, thread: String) []const Card {
        const j = self.snapshot orelse return &.{};
        return if (std.mem.eql(u8, j.thread_id, thread)) j.history else &.{};
    }

    pub fn find(self: *const State, key: u64) ?Card {
        for (self.open()) |c| if (c.key() == key) return c;
        return null;
    }

    pub fn busy(self: *const State, key: u64) bool {
        return if (self.sending) |j| j.key == key else false;
    }

    pub fn submit(self: *State, path: String, c: Card) void {
        if (self.sending != null) return;
        self.incomplete = null;
        self.failed = null;
        self.sending = self.startAnswer(path, c) catch |err| {
            if (err == error.Incomplete) self.incomplete = c.key() else self.failed = c.key();
            return;
        };
    }

    pub fn act(self: *State, path: String, c: Card, action: Action) void {
        if (self.sending != null or !c.offers(action)) return;
        self.incomplete = null;
        self.failed = null;
        const j = Job.create(path, c.thread_id) catch {
            self.failed = c.key();
            return;
        };
        j.key = c.key();
        j.action = action;
        j.payload = actionPayload(j.arena.allocator(), c.id, action) catch {
            j.destroy();
            self.failed = c.key();
            return;
        };
        j.start() catch {
            j.destroy();
            self.failed = c.key();
            return;
        };
        self.sending = j;
    }

    fn startAnswer(self: *State, path: String, c: Card) !*Job {
        const j = try self.prepareAnswer(path, c);
        errdefer j.destroy();
        try j.start();
        return j;
    }

    fn prepareAnswer(self: *State, path: String, c: Card) !*Job {
        const j = try Job.create(path, c.thread_id);
        errdefer j.destroy();
        j.key = c.key();
        const a = j.arena.allocator();
        const ds = self.drafts.get(c.key()) orelse return error.Incomplete;
        const answers = try a.alloc(Answer, ds.len);
        for (ds, c.questions, answers) |*d, q, *ans| ans.* = try d.answer(a, q);
        j.payload = try encode(a, c.id, answers);
        return j;
    }

    pub fn poll(self: *State, state: anytype, now: u64) bool {
        var changed = false;
        if (self.sending) |j| if (j.done.load(.acquire)) {
            self.sending = null;
            if (!j.success) {
                self.failed = j.key;
            } else if (self.snapshot) |snapshot| {
                // Retire the card immediately, even if the next refresh fails.
                snapshot.resolve(j.resolved.?) catch {};
            }
            j.release();
            // Discard any list taken before the answer committed.
            if (self.loading) |l| l.release();
            self.loading = null;
            self.next_ms = 0;
            self.retry_ms = 0;
            changed = true;
        };
        if (self.loading) |j| if (j.done.load(.acquire)) {
            self.loading = null;
            if (j.success) {
                if (self.snapshot) |old| old.release();
                self.snapshot = j;
                if (j.global.len > 0) self.next_ms = @min(self.next_ms, now + 5000);
                var it = self.drafts.iterator();
                while (it.next()) |e| if (self.find(e.key_ptr.*) == null) {
                    freeDrafts(state.allocator, e.value_ptr.*);
                    self.drafts.removeByPtr(e.key_ptr);
                };
                changed = true;
            } else j.release();
        };
        if (self.loading != null or self.sending != null or !features.current().questions) return changed;
        const thread = if (state.project_controller.projects.items.len > 0 and state.currentProject().threads.items.len > 0) state.currentThread().local_thread_id else "";
        // The daemon publishes question creation and resolution on companions,
        // even for ordinary chats. This generation is independent of the dock.
        const revision = @import("companion_sync.zig").changeGeneration();
        const key = std.hash.Wyhash.hash(0, thread);
        if (self.requested_thread == key and now < self.next_ms and (revision == self.revision or now < self.retry_ms)) return changed;
        self.requested_thread = key;
        self.retry_ms = now + 500;
        self.revision = revision;
        // Turn completion and unlinking can invalidate cards independently
        // of companion changes. Recheck while the human inbox is nonempty.
        self.next_ms = now + @as(u64, if (self.open().len > 0) 5000 else 30000);
        const j = Job.create(state.storage.pref_path, thread) catch return changed;
        j.start() catch {
            j.destroy();
            return changed;
        };
        self.loading = j;
        return changed;
    }
};

fn expectedStatus(action: ?Action) Status {
    return switch (action orelse return .resolved) {
        .dismiss => .dismissed,
        .snooze => .snoozed,
        .delegate => .delegated,
    };
}

fn actionPayload(a: Allocator, id: String, action: Action) !String {
    return std.json.Stringify.valueAlloc(a, .{ .id = id, .answers = @as([]const Answer, &.{}), .action = @tagName(action) }, .{});
}

fn encode(a: Allocator, id: String, answers: []const Answer) !String {
    return std.json.Stringify.valueAlloc(a, .{ .id = id, .answers = answers }, .{ .emit_null_optional_fields = false });
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    path: String = "",
    thread_id: String = "",
    key: ?u64 = null,
    payload: ?String = null,
    action: ?Action = null,
    global: []const Card = &.{},
    history: []const Card = &.{},
    resolved: ?Card = null,
    done: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u8) = .init(1),
    success: bool = false,

    fn create(path: String, thread: String) !*Job {
        const j = try page.create(Job);
        j.* = .{ .arena = .init(page) };
        errdefer j.destroy();
        const a = j.arena.allocator();
        j.path = try a.dupe(u8, path);
        j.thread_id = try a.dupe(u8, thread);
        return j;
    }
    fn resolve(self: *Job, c: Card) !void {
        const a = self.arena.allocator();
        var pending: std.ArrayList(Card) = .empty;
        for (self.global) |other| if (other.key() != c.key()) {
            try pending.append(a, other);
        };
        self.global = pending.items;
        if (!std.mem.eql(u8, self.thread_id, c.contextThread())) return;
        var updated: std.ArrayList(Card) = .empty;
        for (self.history) |other| if (other.key() != c.key()) {
            try updated.append(a, other);
        };
        if (c.status != .resolved) {
            self.history = updated.items;
            return;
        }
        // The independent answer worker releases its arena after this call.
        const bytes = try std.json.Stringify.valueAlloc(a, c, .{});
        try updated.append(a, try std.json.parseFromSliceLeaky(Card, a, bytes, .{}));
        self.history = updated.items;
    }
    fn destroy(self: *Job) void {
        self.arena.deinit();
        page.destroy(self);
    }
    fn release(self: *Job) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }
    fn start(self: *Job) !void {
        self.refs.store(2, .release);
        const worker = try std.Thread.spawn(.{}, run, .{self});
        worker.detach();
    }
    fn run(self: *Job) void {
        defer self.release();
        self.fetch() catch {
            self.success = false;
        };
        self.done.store(true, .release);
        wakeup.notify();
    }
    fn fetch(self: *Job) !void {
        const a = self.arena.allocator();
        if (self.payload) |bytes| {
            const result = try self.call(Card, "chat.question.answer", bytes);
            self.resolved = result;
            self.success = result.status == expectedStatus(self.action) and result.key() == self.key;
            return;
        }
        const items = (try self.call(List, "chat.question.list", "{}")).items;
        var open: std.ArrayList(Card) = .empty;
        for (items) |c| if (c.status == .open) {
            try open.append(a, c);
        };
        self.global = open.items;
        if (self.thread_id.len != 0) {
            const params = try std.json.Stringify.valueAlloc(a, .{ .thread_id = self.thread_id }, .{});
            // A stale focused thread must not keep already-answered cards
            // in the global list.
            if (self.call(List, "chat.question.list", params)) |list| self.history = list.items else |_| {}
        }
        self.success = true;
    }
    fn call(self: *Job, comptime T: type, method: String, bytes: String) !T {
        const a = self.arena.allocator();
        var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.path, .timeout_ms = 5000 };
        var client = daemon.headlessClient(a, &transport);
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        var response = try client.call(method, params);
        defer response.deinit();
        const value = response.response.result orelse return error.DaemonRequestFailed;
        const owned = try std.json.Stringify.valueAlloc(a, value, .{});
        return std.json.parseFromSliceLeaky(T, a, owned, .{ .ignore_unknown_fields = true });
    }
};

test "desktop questions encode complete grouped answers by stable IDs" {
    const t = std.testing;
    const a = t.allocator;
    const fixture =
        \\{"items":[{"id":"card","thread_id":"thread","workspace_id":"ws","turn_id":"turn","title":"Setup","status":"open","questions":[
        \\{"id":"go","question":"Continue?","kind":"yes_no","options":[{"id":"yes","label":"Yes","recommended":true},{"id":"no","label":"No"}],"default":["no"]},
        \\{"id":"color","question":"Colors?","kind":"multi","allow_other":true,"options":[{"id":"r","label":"Red"},{"id":"b","label":"Blue"}]},
        \\{"id":"name","question":"Name?","kind":"text","options":[]}
        \\]}]}
    ;
    const parsed = try std.json.parseFromSlice(List, a, fixture, .{});
    defer parsed.deinit();
    var s = State{};
    defer s.deinit(a);
    const c = parsed.value.items[0];
    const ds = try s.draftsFor(a, c);
    try t.expect(!ds[0].selected[0] and ds[0].selected[1]);
    ds[0].choose(c.questions[0], 0);
    ds[1].choose(c.questions[1], 0);
    ds[1].choose(c.questions[1], 1);
    ds[1].choose(c.questions[1], 2);
    try t.expectError(error.Incomplete, s.prepareAnswer("", c));
    _ = try ds[1].field.insert(a, " Green ");
    _ = try ds[2].field.insert(a, "Brook");
    const job = try s.prepareAnswer("", c);
    defer job.destroy();
    try s.installTestCards("thread", parsed.value.items);
    var resolved = c;
    resolved.status = .resolved;
    resolved.answers = &.{.{ .id = "go", .selected = &.{"yes"} }};
    try s.snapshot.?.resolve(resolved);
    try t.expectEqual(@as(usize, 0), s.open().len);
    try t.expectEqual(@as(usize, 0), s.history("other").len);
    try t.expectEqualStrings("yes", s.history("thread")[0].answers.?[0].selected[0]);
    try t.expectEqualStrings(
        \\{"id":"card","answers":[{"id":"go","selected":["yes"]},{"id":"color","selected":["r","b"],"other":"Green"},{"id":"name","selected":[],"text":"Brook"}]}
    , job.payload.?);
}

test "desktop questions action replies retire the card without fabricating an answer" {
    const t = std.testing;
    const a = t.allocator;
    const parsed = try std.json.parseFromSlice(Card, a,
        \\{"id":"dec","thread_id":"home","workspace_id":"ws","turn_id":"t","title":"Review the plan","ask":"Which day?","why":"We need to schedule delivery.","companion_id":"cmp","companion_name":"Mia","companion_thread_id":"home","context_message_id":"m","actions":["delegate","snooze","dismiss"],"questions":[{"id":"answer","kind":"text","question":"Which day?"}],"status":"open"}
    , .{});
    defer parsed.deinit();
    const card = parsed.value;
    try t.expect(card.belongsTo("cmp"));
    try t.expect(!card.belongsTo("other"));
    for ([_]Action{ .snooze, .dismiss, .delegate }, [_]Status{ .snoozed, .dismissed, .delegated }) |action, status| {
        try t.expect(card.offers(action));
        try t.expectEqual(status, expectedStatus(action));
        const bytes = try actionPayload(a, card.id, action);
        defer a.free(bytes);
        const request = try std.json.parseFromSlice(struct { id: String, answers: []const Answer, action: Action }, a, bytes, .{});
        defer request.deinit();
        try t.expectEqual(action, request.value.action);
        try t.expectEqualStrings("dec", request.value.id);
        try t.expectEqual(@as(usize, 0), request.value.answers.len);
        var state = State{};
        defer state.deinit(a);
        try state.installTestCards("home", &.{card});
        state.snapshot.?.history = &.{card};
        var reply = card;
        reply.status = status;
        try state.snapshot.?.resolve(reply);
        try t.expectEqual(@as(usize, 0), state.open().len);
        try t.expectEqual(@as(usize, 0), state.history("home").len);
        try t.expect(!reply.offers(action));
    }
}
