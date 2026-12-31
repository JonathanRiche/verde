//! Desktop question snapshots. Workers own the RPC data, drafts live on
//! the UI thread and follow a card between the chat and Needs you.
const std = @import("std");
const daemon = @import("../daemon/client.zig");
const features = @import("../daemon/features.zig");
const Field = @import("../ui/text_edit.zig").Field;
const wakeup = @import("loop_wakeup");
const delegation_events = @import("delegation_events.zig");
const needs_cue = @import("needs_cue.zig");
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

pub const Source = struct {
    workspace_id: String = "",
    workspace_label: String = "",
    thread_id: String = "",
    title: String = "",
    runtime_id: ?String = null,
};

pub const RememberOffer = struct {
    companion_id: String = "",
    /// "" is the machine the card came from.
    runtime_id: String = "",
    workspace_id: String,
    workspace_label: String = "",
    decision_type: String,
    label: String = "",
    preview: String = "",

    pub fn scope(self: RememberOffer) RememberScope {
        return .{ .runtime_id = self.runtime_id, .workspace_id = self.workspace_id, .decision_type = self.decision_type };
    }
    /// Changes whenever the host would remember, or says, something else.
    pub fn hash(self: RememberOffer) u64 {
        var h: std.hash.Wyhash = .init(3);
        for ([_]String{ self.runtime_id, self.workspace_id, self.decision_type, self.preview }) |part| {
            h.update(part);
            h.update(&.{0});
        }
        return h.final();
    }
};
/// What goes back with "Let <companion> decide" when the box is ticked.
pub const RememberScope = struct { runtime_id: String, workspace_id: String, decision_type: String };

/// Why an answer or a button had no effect.
pub const Failure = struct {
    pub const Reason = enum {
        failed,
        /// Somebody else was first; the card goes away with the next list.
        already_answered,
        /// What would be remembered is no longer what the card showed.
        scope_changed,
        not_allowed,
        /// The answer went out and nobody knows whether it arrived.
        uncertain,
    };

    key: u64,
    reason: Reason = .failed,

    pub fn text(self: Failure) String {
        return switch (self.reason) {
            .failed => "Could not send. Your answers are saved here. Try again.",
            .already_answered => "Already answered",
            .scope_changed => "What would be remembered has changed. Look at it again.",
            .not_allowed => "That machine doesn't let this device do that.",
            .uncertain => "No reply came back. The list will show whether it arrived.",
        };
    }

    /// What a refusal of `chat.question.answer` or a card's button means.
    pub fn reasonFor(code: String, message: String) Reason {
        if (std.mem.eql(u8, code, "scope_changed")) return .scope_changed;
        for ([_]String{ "invalid_state", "resource_not_found", "not_found" }) |gone| if (std.mem.eql(u8, code, gone)) return .already_answered;
        // The same code says "it is the companion's now" and "not from this device".
        if (std.mem.eql(u8, code, "access_denied")) return if (std.mem.find(u8, message, "respondent") != null) .already_answered else .not_allowed;
        for ([_]String{ "insufficient_scope", "forbidden", "unauthorized" }) |refused| if (std.mem.eql(u8, code, refused)) return .not_allowed;
        return .failed;
    }
};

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
    created_at_ms: ?i64 = null,
    updated_at_ms: ?i64 = null,
    /// "companion" | "crew" | "chat": who asks.
    origin: ?String = null,
    /// The chat that waits; absent when it is private.
    source: ?Source = null,
    decision_type: ?String = null,
    escalation_reason: ?String = null,
    /// The card counts like any other, only cues stay silent.
    quiet: ?bool = null,
    /// What "remember for similar decisions" would remember, if it may be.
    remember: ?RememberOffer = null,
    /// "user" | "companion", once it is resolved.
    decided_by: ?String = null,
    // The paired machine the card came from, set by this app; null = this one.
    host_id: ?String = null,
    runtime_id: ?String = null,
    host_label: ?String = null,

    pub fn isRemote(self: Card) bool {
        return self.host_id != null;
    }
    pub fn decidedByCompanion(self: Card) bool {
        return std.mem.eql(u8, self.decided_by orelse return false, "companion");
    }
    /// Its place in the list: oldest first, cards of an old host before those
    /// that say when they were asked.
    pub fn before(_: void, a: Card, b: Card) bool {
        return (a.created_at_ms orelse 0) < (b.created_at_ms orelse 0);
    }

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

    /// Card ids are unique on one machine only.
    pub fn key(self: Card) u64 {
        const machine = self.runtime_id orelse self.host_id orelse return std.hash.Wyhash.hash(0, self.id);
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(1, machine), self.id);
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
    failure: ?Failure = null,
    incomplete: ?u64 = null,
    next_ms: u64 = 0,
    retry_ms: u64 = 0,
    requested_thread: ?u64 = null,
    revision: u64 = 0,
    /// The last read of this machine's list failed: what shows may be old.
    stale: bool = false,
    cue: needs_cue.State = .{},
    remote_revision: u64 = 0,

    pub fn deinit(self: *State, a: Allocator) void {
        self.cue.deinit(a);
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
        if (self.drafts.get(c.key())) |ds| {
            if (fits(ds, c)) return ds;
            // The card asks something else now.
            freeDrafts(a, ds);
            _ = self.drafts.remove(c.key());
        }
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

    fn fits(ds: []const Draft, c: Card) bool {
        if (ds.len != c.questions.len) return false;
        for (ds, c.questions) |d, q| if (d.selected.len != q.options.len) return false;
        return true;
    }

    /// Whether this machine's list was read at all.
    pub fn loaded(self: *const State) bool {
        return self.snapshot != null;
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

    /// Sends the drafted answers to the machine the card came from. `now_ms`
    /// is only for a paired one.
    pub fn submit(self: *State, state: anytype, c: Card, now_ms: i64) void {
        if (!c.isRemote() and self.sending != null) return;
        self.incomplete = null;
        self.failure = null;
        self.startAnswer(state, c, now_ms) catch |err| {
            if (err == error.Incomplete) self.incomplete = c.key() else self.failure = .{ .key = c.key() };
        };
    }

    /// Runs a card's own button. `remember` is what the card offered to
    /// remember, when the user ticked it.
    pub fn act(self: *State, state: anytype, c: Card, action: Action, remember: ?RememberScope, now_ms: i64) void {
        if ((!c.isRemote() and self.sending != null) or !c.offers(action)) return;
        self.incomplete = null;
        self.failure = null;
        self.startAction(state, c, action, remember, now_ms) catch {
            self.failure = .{ .key = c.key() };
        };
    }

    fn startAnswer(self: *State, state: anytype, c: Card, now_ms: i64) !void {
        const j = try self.prepareAnswer(state.storage.pref_path, c);
        try self.dispatch(state, c, j, now_ms);
    }

    fn startAction(self: *State, state: anytype, c: Card, action: Action, remember: ?RememberScope, now_ms: i64) !void {
        const j = try Job.create(state.storage.pref_path, c.thread_id);
        {
            errdefer j.destroy();
            j.key = c.key();
            j.action = action;
            j.payload = try actionPayload(j.arena.allocator(), c.id, action, remember);
        }
        try self.dispatch(state, c, j, now_ms);
    }

    /// Takes `j`: a paired machine gets it over its own connection.
    fn dispatch(self: *State, state: anytype, c: Card, j: *Job, now_ms: i64) !void {
        errdefer j.destroy();
        if (c.isRemote()) {
            try state.remote_companion_sync.needs.submit(c, j.payload.?, now_ms);
            return j.destroy();
        }
        try j.start();
        self.sending = j;
    }

    /// How a delegation in a transcript stands: the card it is about knows
    /// better than the row, which was written when the user left it.
    pub fn delegationPhase(self: *const State, event: delegation_events.Event) delegation_events.Phase {
        const id = event.decision_id.slice();
        for (self.open()) |c| if (std.mem.eql(u8, c.id, id)) return .returned;
        const j = self.snapshot orelse return event.phase;
        for (j.history) |c| if (std.mem.eql(u8, c.id, id)) return switch (c.status) {
            .resolved => if (c.decidedByCompanion()) .decided else if (c.decided_by != null) .closed else if (event.phase == .delegated) .decided else event.phase,
            .dismissed => .closed,
            .delegated => .delegated,
            .open, .snoozed => event.phase,
        };
        return event.phase;
    }

    /// An answer had no effect. The card says why while it is still there; the
    /// notice says so when it isn't.
    fn noteFailure(self: *State, state: anytype, failure: Failure) void {
        self.failure = failure;
        if (failure.reason == .already_answered or (self.find(failure.key) == null and state.remote_companion_sync.needs.find(failure.key) == null)) state.setSidebarNotice(failure.text());
    }

    fn pollRemote(self: *State, state: anytype, now_ms: i64) bool {
        const sync = &state.remote_companion_sync;
        // The companion surfaces drive this while they are on; a paired
        // machine's questions wait for the user either way.
        var changed = false;
        if (!state.isCompanionEnabled()) if (state.runtime_service) |service| {
            changed = sync.poll(state.allocator, service, &state.companion_roster, now_ms);
        };
        if (sync.needs.answer.takeEnded()) |ended| {
            if (ended.failure) |failure| self.noteFailure(state, failure) else sync.needs.retire(ended.key);
            changed = true;
        }
        if (sync.needs.revision == self.remote_revision) return changed;
        self.remote_revision = sync.needs.revision;
        for (sync.needs.hosts[0..sync.needs.count], 0..) |*host, index| {
            if (host.questions_loaded and sync.needs.shown(index)) self.cue.observe(state.allocator, host.machine(), host.questions);
        }
        return true;
    }

    /// Announces what is new and not in front of the user.
    fn pollCue(self: *State, state: anytype) bool {
        if (self.cue.items().len == 0) return false;
        const Shown = struct {
            fn keep(app: @TypeOf(state), key: u64) bool {
                return cueWanted(app, key);
            }
        };
        const changed = self.cue.retain(state, Shown.keep);
        var buf: [320]u8 = undefined;
        const line = self.cue.takeAnnouncement(&buf) orelse return changed;
        // Keep system notifications generic when Verde is not focused so
        // companion names and question titles never leak to lock/background banners.
        const body = if (state.window_input_focus) line else "Open Verde to answer.";
        @import("../app/notifier.zig").notifyAgent(state.allocator, "Verde needs you", body, null, .waiting);
        return true;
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
        var changed = self.pollRemote(state, @import("platform_runtime").unixTimestampMs());
        if (self.pollLocal(state, now)) changed = true;
        return self.pollCue(state) or changed;
    }

    fn pollLocal(self: *State, state: anytype, now: u64) bool {
        var changed = false;
        if (self.sending) |j| if (j.done.load(.acquire)) {
            self.sending = null;
            if (!j.success) {
                self.noteFailure(state, .{ .key = j.key.?, .reason = j.reason });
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
                self.stale = false;
                self.cue.observe(state.allocator, "", j.global);
                if (j.global.len > 0) self.next_ms = @min(self.next_ms, now + 5000);
                var it = self.drafts.iterator();
                while (it.next()) |e| if (self.find(e.key_ptr.*) == null and state.remote_companion_sync.needs.find(e.key_ptr.*) == null) {
                    freeDrafts(state.allocator, e.value_ptr.*);
                    self.drafts.removeByPtr(e.key_ptr);
                };
                changed = true;
            } else {
                j.release();
                // The cards stay, but may have been answered elsewhere.
                self.stale = true;
                self.next_ms = @min(self.next_ms, now + 2000);
                changed = true;
            }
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

fn actionPayload(a: Allocator, id: String, action: Action, remember: ?RememberScope) !String {
    return std.json.Stringify.valueAlloc(a, .{ .id = id, .answers = @as([]const Answer, &.{}), .action = @tagName(action), .remember = remember }, .{ .emit_null_optional_fields = false });
}

/// Whether a new question is still worth announcing: open, and neither it nor
/// its chat in front of the user.
pub fn cueWanted(state: anytype, key: u64) bool {
    if (!state.app_config.notifications_enabled) return false;
    const card = state.questions.find(key) orelse state.remote_companion_sync.needs.find(key) orelse return false;
    return !onScreen(state, card);
}

/// Whether the user is looking at the card or its chat right now.
fn onScreen(state: anytype, c: Card) bool {
    if (!state.window_input_focus) return false;
    if (@import("composer_mentions.zig").needsListOpen()) return true;
    const chat = c.contextThread();
    const companion = &state.companion_controller;
    if (companion.visibility == .sidecar_open and std.mem.eql(u8, companion.presentation.thread_id.slice(), chat)) return true;
    if (c.isRemote()) return false;
    if (state.project_controller.projects.items.len == 0) return false;
    const project = state.currentProject();
    const layout = &project.workspace_layout;
    for (layout.panes.items) |*pane| {
        if (layout.maximized_pane_id) |id| if (id != pane.id) continue;
        switch (pane.ref) {
            .chat => |ref| if (ref.thread_index < project.threads.items.len and std.mem.eql(u8, project.threads.items[ref.thread_index].local_thread_id, chat)) return true,
            else => {},
        }
    }
    return false;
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
    /// Why it wasn't, when the daemon said so.
    reason: Failure.Reason = .failed,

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
        std.mem.sort(Card, open.items, {}, Card.before);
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
        if (response.response.err) |refusal| self.reason = Failure.reasonFor(refusal.code, refusal.message);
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
        const bytes = try actionPayload(a, card.id, action, null);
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
