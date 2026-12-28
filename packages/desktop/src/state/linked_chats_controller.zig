//! GUI projection of daemon-linked child chats (MCP-delegated conversations)
//! grouped under their parent conversation. Rows are fetched asynchronously
//! through the lightweight daemon client; this module never touches the
//! daemon store, providers, or the render thread's blocking budget.

const Self = @This();

const std = @import("std");
const builtin = @import("builtin");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const platform_ipc = @import("../platform/ipc.zig");

const log = std.log.scoped(.linked_chats);

pub const METHOD_LINKS_LIST = "chat.links.list";
pub const METHOD_LINKS_CLEAR = "chat.links.clear";

/// Refetch cadence while any child is still working or blocked on input.
const ACTIVE_REFRESH_MS: i64 = 2_500;
/// Cadence once every listed child is settled.
const SETTLED_REFRESH_MS: i64 = 6_000;
/// Cadence for parents whose last list came back empty (most chats).
const EMPTY_REFRESH_MS: i64 = 20_000;
/// Parents not drawn for this long are forgotten so hidden panes stop polling.
const FORGET_AFTER_MS: i64 = 30_000;
/// Every chat row in the sidebar is a parent, and they come due together. One
/// request each at once is more than the daemon's connection queue takes: it
/// turns the rest away, those of other clients included.
const MAX_LIST_JOBS: usize = 4;
/// A daemon that stays away fails every refresh of every parent; one line per
/// interval tells as much as thousands.
const FAILURE_LOG_INTERVAL_MS: i64 = 10 * std.time.ms_per_min;

pub const Status = enum {
    idle,
    running,
    waiting_approval,
    blocked,
    completed,
    failed,
    aborted,
    interrupted,
    lost,
    access_revoked,
    unreachable_state,
    unknown,

    pub fn fromWire(text: []const u8) Status {
        if (std.mem.eql(u8, text, "canceled") or std.mem.eql(u8, text, "cancelled")) return .aborted;
        if (std.mem.eql(u8, text, "sending")) return .running;
        if (std.mem.eql(u8, text, "unreachable")) return .unreachable_state;
        return std.meta.stringToEnum(Status, text) orelse .unknown;
    }

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .idle => "Idle",
            .running => "Running",
            .waiting_approval => "Needs approval",
            .blocked => "Blocked",
            .completed => "Done",
            .failed => "Failed",
            .aborted => "Stopped",
            .interrupted => "Interrupted",
            .lost => "Lost",
            .access_revoked => "Access revoked",
            .unreachable_state => "Unreachable",
            .unknown => "Unknown",
        };
    }

    /// True once the daemon reports the latest turn as no longer in flight.
    pub fn isFinished(self: Status) bool {
        return switch (self) {
            .completed, .failed, .aborted, .interrupted, .lost, .access_revoked => true,
            .idle, .running, .waiting_approval, .blocked, .unreachable_state, .unknown => false,
        };
    }

    pub fn isActive(self: Status) bool {
        return self == .running or self == .waiting_approval or self == .blocked;
    }

    /// Urgency rank (lower is more urgent); tints the collapsed rail badge.
    pub fn rank(self: Status) u8 {
        return switch (self) {
            .waiting_approval, .blocked, .access_revoked, .lost, .unreachable_state => 0,
            .running => 1,
            .failed, .aborted, .interrupted => 2,
            .completed => 3,
            .idle, .unknown => 4,
        };
    }
};

pub const Entry = struct {
    is_parent: bool = false,
    link_id: []u8,
    local_thread_id: []u8,
    title: []u8,
    provider: []u8,
    status: Status,
    /// Verbatim daemon status for statuses this build does not know.
    status_raw: []u8,
    summary: []u8,
    started_at_ms: i64 = 0,
    updated_at_ms: i64,
    /// Workspace of the linked chat; empty when it shares the parent's
    /// workspace (older daemons). Machine Companions link across workspaces.
    workspace_id: []u8 = &.{},
    /// Machine the chat lives on; both empty when it is this one.
    host_runtime_id: []u8 = &.{},
    host_label: []u8 = &.{},

    fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        if (self.host_runtime_id.len > 0) allocator.free(self.host_runtime_id);
        if (self.host_label.len > 0) allocator.free(self.host_label);
        if (self.workspace_id.len > 0) allocator.free(self.workspace_id);
        allocator.free(self.link_id);
        allocator.free(self.local_thread_id);
        allocator.free(self.title);
        allocator.free(self.provider);
        allocator.free(self.status_raw);
        allocator.free(self.summary);
    }

    pub fn statusLabel(self: *const Entry) []const u8 {
        if (self.status == .unknown and self.status_raw.len > 0) return self.status_raw;
        return self.status.label();
    }
};

/// Wire shapes owned by the GUI; the daemon may add fields without breaking
/// decoding because unknown fields are ignored and optionals default.
const ListParams = struct {
    workspace_id: []const u8,
    parent_thread_id: []const u8,
};

const ClearOneParams = struct {
    workspace_id: []const u8,
    parent_thread_id: []const u8,
    link_id: []const u8,
};

const ClearCompletedParams = struct {
    workspace_id: []const u8,
    parent_thread_id: []const u8,
    completed_only: bool = true,
};

const WireLinkHost = struct {
    runtime_id: []const u8 = "",
    label: []const u8 = "",
};

const WireLink = struct {
    link_id: []const u8,
    workspace_id: []const u8 = "",
    local_thread_id: []const u8,
    title: []const u8 = "",
    provider: []const u8 = "",
    status: []const u8 = "idle",
    summary: []const u8 = "",
    turn_id: ?[]const u8 = null,
    started_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    hidden: bool = false,
    host: ?WireLinkHost = null,
};

const ListResult = struct {
    links: []const WireLink = &.{},
    parents: []const WireLink = &.{},
};

const JobKind = enum { list, clear_one, clear_one_finished, clear_completed };

/// One daemon round trip on a worker thread. Inputs and the raw result are
/// page-allocated so the job never depends on the app allocator's lifetime.
const Job = struct {
    kind: JobKind,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    workspace_id: []u8,
    parent_thread_id: []u8,
    link_id: []u8,
    result_json: ?[]u8 = null,
    failed: bool = false,
    /// Why it failed, cut to fit; for the log.
    reason_buffer: [160]u8 = undefined,
    reason_len: usize = 0,

    fn fail(self: *Job, code: []const u8, message: []const u8) void {
        self.failed = true;
        var writer: std.Io.Writer = .fixed(&self.reason_buffer);
        writer.print("{s}{s}{s}", .{ code, if (message.len > 0) ": " else "", message }) catch {};
        self.reason_len = writer.end;
    }

    fn reason(self: *const Job) []const u8 {
        return self.reason_buffer[0..self.reason_len];
    }

    fn destroy(self: *Job) void {
        const page = std.heap.page_allocator;
        page.free(self.pref_path);
        page.free(self.workspace_id);
        page.free(self.parent_thread_id);
        page.free(self.link_id);
        if (self.result_json) |json| page.free(json);
        page.destroy(self);
    }
};

pub const Parent = struct {
    workspace_id: []u8,
    parent_thread_id: []u8,
    entries: std.ArrayList(Entry) = .empty,
    /// User preference for this parent; survives projection rebuilds because
    /// it is keyed by thread identity rather than stored on the ChatThread.
    collapsed: bool = true,
    /// Frame-local harness count; never persisted as MCP links.
    subagent_count: usize = 0,
    narrow_expanded: bool = false,
    narrow: bool = false,
    scroll_y: f32 = 0.0,
    last_wanted_ms: i64 = 0,
    last_fetch_started_ms: i64 = 0,
    fetched_once: bool = false,
    refetch_requested: bool = false,
    list_job: ?*Job = null,

    fn deinit(self: *Parent, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| entry.deinit(allocator);
        self.entries.deinit(allocator);
        allocator.free(self.workspace_id);
        allocator.free(self.parent_thread_id);
    }

    pub fn hasActive(self: *const Parent) bool {
        for (self.entries.items) |entry| {
            if (entry.status.isActive()) return true;
        }
        return false;
    }

    pub fn hasFinished(self: *const Parent) bool {
        for (self.entries.items) |entry| {
            if (!entry.is_parent and entry.status.isFinished()) return true;
        }
        return false;
    }

    pub fn parentCount(self: *const Parent) usize {
        var count: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.is_parent) count += 1;
        }
        return count;
    }

    fn refreshIntervalMs(self: *const Parent) i64 {
        if (self.entries.items.len == 0) return EMPTY_REFRESH_MS;
        return if (self.hasActive()) ACTIVE_REFRESH_MS else SETTLED_REFRESH_MS;
    }
};

parents: std.ArrayList(Parent) = .empty,
clear_jobs: std.ArrayList(*Job) = .empty,
last_age_refresh_ms: i64 = 0,
/// Failed list requests since the last line about them in the log.
unlogged_failures: usize = 0,
last_failure_log_ms: ?i64 = null,

pub fn init() Self {
    return .{};
}

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    for (self.parents.items) |*parent| {
        if (parent.list_job) |job| {
            finishJob(job);
            job.destroy();
        }
        parent.deinit(allocator);
    }
    self.parents.deinit(allocator);
    for (self.clear_jobs.items) |job| {
        finishJob(job);
        job.destroy();
    }
    self.clear_jobs.deinit(allocator);
}

pub fn find(self: *Self, workspace_id: []const u8, parent_thread_id: []const u8) ?*Parent {
    for (self.parents.items) |*parent| {
        if (std.mem.eql(u8, parent.workspace_id, workspace_id) and
            std.mem.eql(u8, parent.parent_thread_id, parent_thread_id)) return parent;
    }
    return null;
}

/// The listed chat behind a clicked row, whichever parent it is under.
pub fn entryByLinkId(self: *const Self, link_id: []const u8) ?*const Entry {
    if (link_id.len == 0) return null;
    for (self.parents.items) |*parent| {
        for (parent.entries.items) |*entry| if (std.mem.eql(u8, entry.link_id, link_id)) return entry;
    }
    return null;
}

/// Schedules an immediate daemon refetch for an already-tracked parent without
/// waiting on its normal poll interval (e.g. after a `companions` journal hit).
pub fn requestRefetch(self: *Self, workspace_id: []const u8, parent_thread_id: []const u8, now_ms: i64) bool {
    const parent = self.find(workspace_id, parent_thread_id) orelse return false;
    parent.refetch_requested = true;
    parent.last_wanted_ms = now_ms;
    return true;
}

/// Called by the renderer for every visible parent pane. Registers the parent
/// for polling; the first list arrives on a later frame.
pub fn markWanted(
    self: *Self,
    allocator: std.mem.Allocator,
    workspace_id: []const u8,
    parent_thread_id: []const u8,
    now_ms: i64,
) ?*Parent {
    if (self.find(workspace_id, parent_thread_id)) |parent| {
        parent.last_wanted_ms = now_ms;
        return parent;
    }
    const owned_workspace = allocator.dupe(u8, workspace_id) catch return null;
    const owned_parent = allocator.dupe(u8, parent_thread_id) catch {
        allocator.free(owned_workspace);
        return null;
    };
    self.parents.append(allocator, .{
        .workspace_id = owned_workspace,
        .parent_thread_id = owned_parent,
        .last_wanted_ms = now_ms,
    }) catch {
        allocator.free(owned_parent);
        allocator.free(owned_workspace);
        return null;
    };
    return &self.parents.items[self.parents.items.len - 1];
}

/// Main-thread tick: consumes finished workers, forgets idle parents, and
/// starts due fetches. Returns true when the UI should render.
pub fn poll(self: *Self, allocator: std.mem.Allocator, pref_path: []const u8, now_ms: i64) bool {
    var changed = false;
    // Relative ages must advance even when the daemon returns unchanged rows.
    if (@divFloor(now_ms, 60_000) != @divFloor(self.last_age_refresh_ms, 60_000)) {
        self.last_age_refresh_ms = now_ms;
        for (self.parents.items) |parent| {
            if (parent.entries.items.len > 0 and now_ms - parent.last_wanted_ms <= FORGET_AFTER_MS) {
                changed = true;
                break;
            }
        }
    }

    var clear_index: usize = 0;
    while (clear_index < self.clear_jobs.items.len) {
        const job = self.clear_jobs.items[clear_index];
        if (!job.done.load(.acquire)) {
            clear_index += 1;
            continue;
        }
        finishJob(job);
        if (job.failed) {
            log.warn("chat.links.clear failed for parent {s}: {s}", .{ job.parent_thread_id, job.reason() });
        }
        // Reconcile against the daemon either way: a failed clear must bring
        // the optimistically hidden row back.
        if (self.find(job.workspace_id, job.parent_thread_id)) |parent| parent.refetch_requested = true;
        job.destroy();
        _ = self.clear_jobs.swapRemove(clear_index);
    }

    var running: usize = 0;
    var index: usize = 0;
    while (index < self.parents.items.len) {
        const parent = &self.parents.items[index];
        if (parent.list_job) |job| {
            if (job.done.load(.acquire)) {
                finishJob(job);
                parent.list_job = null;
                if (job.failed) {
                    self.noteListFailure(parent.parent_thread_id, job.reason(), now_ms);
                } else if (job.result_json) |json| {
                    if (applyListResult(allocator, parent, json)) |applied| {
                        changed = applied or changed;
                    } else |err| self.noteListFailure(parent.parent_thread_id, @errorName(err), now_ms);
                }
                parent.fetched_once = true;
                job.destroy();
            }
        }
        const idle = parent.list_job == null;
        if (idle and now_ms - parent.last_wanted_ms > FORGET_AFTER_MS) {
            var removed = self.parents.swapRemove(index);
            changed = changed or removed.entries.items.len > 0;
            removed.deinit(allocator);
            continue;
        }
        if (!idle) running += 1;
        index += 1;
    }

    while (running < MAX_LIST_JOBS) : (running += 1) {
        const parent = self.nextDueParent(now_ms) orelse break;
        parent.refetch_requested = false;
        parent.last_fetch_started_ms = now_ms;
        parent.list_job = spawnJob(.list, pref_path, parent.workspace_id, parent.parent_thread_id, "") orelse {
            parent.fetched_once = true;
            self.noteListFailure(parent.parent_thread_id, "no worker", now_ms);
            continue;
        };
    }
    return changed;
}

/// The due parent whose last fetch is longest ago, so that none is passed over
/// while others come due again.
fn nextDueParent(self: *Self, now_ms: i64) ?*Parent {
    var next: ?*Parent = null;
    for (self.parents.items) |*parent| {
        if (parent.list_job != null or now_ms - parent.last_wanted_ms > FORGET_AFTER_MS) continue;
        const due = parent.refetch_requested or
            !parent.fetched_once or
            now_ms - parent.last_fetch_started_ms >= parent.refreshIntervalMs();
        if (!due) continue;
        if (next == null or parent.last_fetch_started_ms < next.?.last_fetch_started_ms) next = parent;
    }
    return next;
}

fn noteListFailure(self: *Self, parent_thread_id: []const u8, reason: []const u8, now_ms: i64) void {
    self.unlogged_failures += 1;
    if (self.last_failure_log_ms) |logged_ms| if (now_ms - logged_ms < FAILURE_LOG_INTERVAL_MS) return;
    log.warn("chat.links.list failed {d} time(s) since last reported, now for parent {s}: {s}", .{ self.unlogged_failures, parent_thread_id, reason });
    self.unlogged_failures = 0;
    self.last_failure_log_ms = now_ms;
}

/// Hides one link (or every finished link when `link_id` is null). The row
/// disappears immediately; the daemon clear runs in the background and the
/// next list reconciles. Clearing never cancels or deletes the child chat.
pub fn requestClear(
    self: *Self,
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    workspace_id: []const u8,
    parent_thread_id: []const u8,
    link_id: ?[]const u8,
    /// Clears `link_id` only as "clear done" does, which keeps a chat whose
    /// decision still waits for the user.
    finished_only: bool,
) void {
    const parent = self.find(workspace_id, parent_thread_id) orelse return;
    var i: usize = 0;
    while (i < parent.entries.items.len) {
        const entry = parent.entries.items[i];
        const remove = if (link_id) |id| std.mem.eql(u8, entry.link_id, id) else entry.status.isFinished();
        if (!entry.is_parent and remove) {
            entry.deinit(allocator);
            _ = parent.entries.orderedRemove(i);
        } else i += 1;
    }
    const job = spawnJob(
        if (link_id == null) .clear_completed else if (finished_only) .clear_one_finished else .clear_one,
        pref_path,
        workspace_id,
        parent_thread_id,
        link_id orelse "",
    ) orelse {
        log.warn("chat.links.clear failed for parent {s}: no worker", .{parent_thread_id});
        return;
    };
    self.clear_jobs.append(allocator, job) catch {
        finishJob(job);
        job.destroy();
    };
}

fn applyListResult(allocator: std.mem.Allocator, parent: *Parent, json: []const u8) !bool {
    var parsed = try std.json.parseFromSlice(ListResult, allocator, json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var fresh: std.ArrayList(Entry) = .empty;
    defer {
        for (fresh.items) |entry| entry.deinit(allocator);
        fresh.deinit(allocator);
    }
    for (parsed.value.links) |link| {
        if (link.hidden) continue;
        const entry = dupeEntry(allocator, link) catch return false;
        fresh.append(allocator, entry) catch {
            entry.deinit(allocator);
            return false;
        };
    }
    for (parsed.value.parents) |link| {
        var entry = dupeEntry(allocator, link) catch return false;
        entry.is_parent = true;
        fresh.append(allocator, entry) catch {
            entry.deinit(allocator);
            return false;
        };
    }
    std.mem.sort(Entry, fresh.items, {}, entryLessThan);

    const same = entriesEqual(parent.entries.items, fresh.items);
    if (same) return false;
    for (parent.entries.items) |entry| entry.deinit(allocator);
    parent.entries.deinit(allocator);
    parent.entries = fresh;
    fresh = .empty;
    return true;
}

fn dupeEntry(allocator: std.mem.Allocator, link: WireLink) !Entry {
    const link_id = try allocator.dupe(u8, link.link_id);
    errdefer allocator.free(link_id);
    const local_thread_id = try allocator.dupe(u8, link.local_thread_id);
    errdefer allocator.free(local_thread_id);
    const base_title = if (link.title.len > 0) link.title else "Untitled chat";
    const title = if (link.host) |host|
        if (host.label.len > 0)
            try std.fmt.allocPrint(allocator, "{s} · {s}", .{ base_title, host.label })
        else
            try allocator.dupe(u8, base_title)
    else
        try allocator.dupe(u8, base_title);
    errdefer allocator.free(title);
    const provider = try allocator.dupe(u8, link.provider);
    errdefer allocator.free(provider);
    const status_raw = try allocator.dupe(u8, link.status);
    errdefer allocator.free(status_raw);
    const summary = try allocator.dupe(u8, firstLine(link.summary));
    errdefer allocator.free(summary);
    const workspace_id: []u8 = if (link.workspace_id.len > 0) try allocator.dupe(u8, link.workspace_id) else &.{};
    errdefer if (workspace_id.len > 0) allocator.free(workspace_id);
    const host: WireLinkHost = link.host orelse .{};
    const host_runtime_id: []u8 = if (host.runtime_id.len > 0) try allocator.dupe(u8, host.runtime_id) else &.{};
    errdefer if (host_runtime_id.len > 0) allocator.free(host_runtime_id);
    const host_label: []u8 = if (host.label.len > 0) try allocator.dupe(u8, host.label) else &.{};
    return .{
        .workspace_id = workspace_id,
        .host_runtime_id = host_runtime_id,
        .host_label = host_label,
        .link_id = link_id,
        .local_thread_id = local_thread_id,
        .title = title,
        .provider = provider,
        .status = Status.fromWire(link.status),
        .status_raw = status_raw,
        .summary = summary,
        .started_at_ms = link.started_at_ms,
        .updated_at_ms = link.updated_at_ms,
    };
}

/// Summaries can be long multi-line results; the drawer shows one line.
fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

fn entryLessThan(_: void, left: Entry, right: Entry) bool {
    // Parents stay on top; children list most recent activity first so the
    // agent the user just heard from is always the first row.
    if (left.is_parent != right.is_parent) return left.is_parent;
    if (left.updated_at_ms != right.updated_at_ms) return left.updated_at_ms > right.updated_at_ms;
    return std.mem.lessThan(u8, left.link_id, right.link_id);
}

fn entriesEqual(left: []const Entry, right: []const Entry) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        if (a.is_parent != b.is_parent or a.status != b.status or a.started_at_ms != b.started_at_ms or a.updated_at_ms != b.updated_at_ms) return false;
        if (!std.mem.eql(u8, a.link_id, b.link_id)) return false;
        if (!std.mem.eql(u8, a.workspace_id, b.workspace_id)) return false;
        if (!std.mem.eql(u8, a.host_runtime_id, b.host_runtime_id)) return false;
        if (!std.mem.eql(u8, a.host_label, b.host_label)) return false;
        if (!std.mem.eql(u8, a.local_thread_id, b.local_thread_id)) return false;
        if (!std.mem.eql(u8, a.title, b.title)) return false;
        if (!std.mem.eql(u8, a.provider, b.provider)) return false;
        if (!std.mem.eql(u8, a.status_raw, b.status_raw)) return false;
        if (!std.mem.eql(u8, a.summary, b.summary)) return false;
    }
    return true;
}

fn spawnJob(
    kind: JobKind,
    pref_path: []const u8,
    workspace_id: []const u8,
    parent_thread_id: []const u8,
    link_id: []const u8,
) ?*Job {
    const page = std.heap.page_allocator;
    const job = page.create(Job) catch return null;
    job.* = .{
        .kind = kind,
        .pref_path = page.dupe(u8, pref_path) catch {
            page.destroy(job);
            return null;
        },
        .workspace_id = page.dupe(u8, workspace_id) catch {
            page.free(job.pref_path);
            page.destroy(job);
            return null;
        },
        .parent_thread_id = page.dupe(u8, parent_thread_id) catch {
            page.free(job.workspace_id);
            page.free(job.pref_path);
            page.destroy(job);
            return null;
        },
        .link_id = page.dupe(u8, link_id) catch {
            page.free(job.parent_thread_id);
            page.free(job.workspace_id);
            page.free(job.pref_path);
            page.destroy(job);
            return null;
        },
    };
    job.worker = std.Thread.spawn(.{}, jobWorkerMain, .{job}) catch {
        job.destroy();
        return null;
    };
    return job;
}

/// Joins a job whose `done` flag is set (or blocks until it is during teardown).
fn finishJob(job: *Job) void {
    if (job.worker) |worker| {
        worker.join();
        job.worker = null;
    }
}

fn jobWorkerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = job.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    var parsed = (switch (job.kind) {
        .list => client.call(METHOD_LINKS_LIST, ListParams{
            .workspace_id = job.workspace_id,
            .parent_thread_id = job.parent_thread_id,
        }),
        .clear_one => client.call(METHOD_LINKS_CLEAR, ClearOneParams{
            .workspace_id = job.workspace_id,
            .parent_thread_id = job.parent_thread_id,
            .link_id = job.link_id,
        }),
        .clear_one_finished => client.call(METHOD_LINKS_CLEAR, .{
            .workspace_id = job.workspace_id,
            .parent_thread_id = job.parent_thread_id,
            .link_id = job.link_id,
            .completed_only = true,
        }),
        .clear_completed => client.call(METHOD_LINKS_CLEAR, ClearCompletedParams{
            .workspace_id = job.workspace_id,
            .parent_thread_id = job.parent_thread_id,
        }),
    }) catch |err| {
        job.fail(@errorName(err), "");
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        job.fail(err.code, err.message);
        return;
    }
    if (job.kind != .list) return;
    const result = parsed.response.result orelse {
        job.fail("no result", "");
        return;
    };
    job.result_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, result, .{}) catch |err| {
        job.fail(@errorName(err), "");
        return;
    };
}

test "a linked chat keeps the machine it lives on" {
    const allocator = std.testing.allocator;
    var controller = init();
    defer controller.deinit(allocator);
    const parent = controller.markWanted(allocator, "ws", "chat-parent", 100).?;
    try std.testing.expect(try applyListResult(allocator, parent,
        \\{"links":[
        \\ {"link_id":"r","workspace_id":"ws","local_thread_id":"t-r","title":"Fix CI","updated_at_ms":2,"host":{"runtime_id":"rt-rich","label":"Richetech"}},
        \\ {"link_id":"l","workspace_id":"ws","local_thread_id":"t-l","title":"Docs","updated_at_ms":1}
        \\]}
    ));
    const remote = controller.entryByLinkId("r").?;
    try std.testing.expectEqualStrings("rt-rich", remote.host_runtime_id);
    try std.testing.expectEqualStrings("Richetech", remote.host_label);
    try std.testing.expectEqualStrings("Fix CI · Richetech", remote.title);
    const local = controller.entryByLinkId("l").?;
    try std.testing.expectEqual(@as(usize, 0), local.host_runtime_id.len + local.host_label.len);
    try std.testing.expect(controller.entryByLinkId("") == null);
}

test "linked chat list results decode, filter hidden rows, and sort by recent activity" {
    const allocator = std.testing.allocator;
    var parent: Parent = .{
        .workspace_id = try allocator.dupe(u8, "ws"),
        .parent_thread_id = try allocator.dupe(u8, "chat-parent"),
    };
    defer parent.deinit(allocator);
    const json =
        \\{"links":[
        \\ {"link_id":"a","local_thread_id":"chat-a","title":"Done one","provider":"codex","status":"completed","summary":"ok\nmore","started_at_ms":2,"updated_at_ms":10,"hidden":false,"extra":1},
        \\ {"link_id":"b","local_thread_id":"chat-b","title":"Blocked","provider":"claude","status":"waiting_approval","summary":"needs approval","updated_at_ms":5},
        \\ {"link_id":"c","local_thread_id":"chat-c","title":"Gone","provider":"claude","status":"completed","updated_at_ms":9,"hidden":true},
        \\ {"link_id":"d","local_thread_id":"chat-d","status":"future_state","updated_at_ms":1}
        \\]}
    ;
    try std.testing.expect(try applyListResult(allocator, &parent, json));
    try std.testing.expectEqual(@as(usize, 3), parent.entries.items.len);
    try std.testing.expectEqualStrings("a", parent.entries.items[0].link_id);
    try std.testing.expectEqual(@as(i64, 2), parent.entries.items[0].started_at_ms);
    try std.testing.expectEqualStrings("ok", parent.entries.items[0].summary);
    try std.testing.expectEqualStrings("b", parent.entries.items[1].link_id);
    try std.testing.expectEqual(@as(i64, 0), parent.entries.items[1].started_at_ms);
    try std.testing.expectEqualStrings("Untitled chat", parent.entries.items[2].title);
    try std.testing.expectEqualStrings("future_state", parent.entries.items[2].statusLabel());
    try std.testing.expect(parent.hasActive());
    try std.testing.expect(parent.hasFinished());
    // Identical payloads do not report a change.
    try std.testing.expect(!try applyListResult(allocator, &parent, json));

    var controller = init();
    defer controller.deinit(allocator);
    _ = controller.markWanted(allocator, "ws", "chat-parent", 100);
    try std.testing.expect(controller.requestRefetch("ws", "chat-parent", 250));
    const tracked = controller.find("ws", "chat-parent").?;
    try std.testing.expect(tracked.refetch_requested);
    try std.testing.expectEqual(@as(i64, 250), tracked.last_wanted_ms);
    try std.testing.expect(!controller.requestRefetch("ws", "missing", 250));
}

test "a full sidebar gets every list from the daemon, and a lost daemon is logged once" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    // The endpoint must come from the temporary pref path, never a live daemon.
    if (std.c.getenv("VERDE_SESSIONIZER_SOCKET") != null) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Short private pref dir: the cache-rooted testing tmpDir exceeds the
    // Unix socket path limit.
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const pref_path = try std.fmt.allocPrint(allocator, "/tmp/verde-links-{x}", .{std.mem.readInt(u64, &random_bytes, .little)});
    defer allocator.free(pref_path);
    try std.Io.Dir.createDirAbsolute(io, pref_path, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    const endpoint = try daemon_client.defaultSocketPath(allocator, pref_path);
    defer allocator.free(endpoint);

    const Daemon = struct {
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),

        fn shouldStop(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.stop.load(.acquire);
        }
        fn onReady(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ready.store(true, .release);
        }
        fn handle(_: *anyopaque, request: []u8) anyerror![]u8 {
            defer std.testing.allocator.free(request);
            try std.testing.io.sleep(.fromMilliseconds(20), .awake);
            return std.testing.allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"links\":[{\"link_id\":\"a\",\"local_thread_id\":\"child\"}]}}");
        }
        fn run(self: *@This(), path: []const u8) void {
            platform_ipc.serve(std.testing.allocator, path, .{
                .context = self,
                .should_stop = shouldStop,
                .handle_request = handle,
                .on_ready = onReady,
            }, .{}) catch |err| std.debug.print("test daemon: {s}\n", .{@errorName(err)});
        }
    };
    var daemon: Daemon = .{};
    const server = try std.Thread.spawn(.{}, Daemon.run, .{ &daemon, endpoint });
    var server_running = true;
    defer if (server_running) {
        daemon.stop.store(true, .release);
        platform_ipc.wake(allocator, endpoint, .{ .timeout_ms = 250 });
        server.join();
    };

    var controller = init();
    defer controller.deinit(allocator);
    const PARENTS = 2 * (platform_ipc.TRANSPORT_WORKER_COUNT + platform_ipc.TRANSPORT_ACCEPT_QUEUE_CAP);
    var name_buffer: [32]u8 = undefined;
    for (0..PARENTS) |i| _ = controller.markWanted(allocator, "ws", try std.fmt.bufPrint(&name_buffer, "chat-{d}", .{i}), 1000);
    const Run = struct {
        /// Polls at a standing clock until nothing is due or in flight.
        fn settle(c: *Self, path: []const u8, now_ms: i64) !void {
            for (0..2000) |_| {
                _ = c.poll(std.testing.allocator, path, now_ms);
                var running: usize = 0;
                for (c.parents.items) |parent| running += @intFromBool(parent.list_job != null);
                try std.testing.expect(running <= MAX_LIST_JOBS);
                if (running == 0) return;
                try std.testing.io.sleep(.fromMilliseconds(5), .awake);
            }
            return error.TestTimedOut;
        }
    };
    for (0..1000) |_| {
        if (daemon.ready.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestTimedOut;

    try Run.settle(&controller, pref_path, 1000);
    try std.testing.expect(controller.last_failure_log_ms == null);
    for (controller.parents.items) |parent| try std.testing.expectEqual(@as(usize, 1), parent.entries.items.len);

    // Without a daemon every parent fails on every refresh.
    daemon.stop.store(true, .release);
    platform_ipc.wake(allocator, endpoint, .{ .timeout_ms = 250 });
    server.join();
    server_running = false;
    var now_ms: i64 = 1000;
    for (0..3) |_| {
        now_ms += SETTLED_REFRESH_MS;
        for (controller.parents.items) |*parent| parent.last_wanted_ms = now_ms;
        try Run.settle(&controller, pref_path, now_ms);
        try std.testing.expectEqual(1000 + SETTLED_REFRESH_MS, controller.last_failure_log_ms.?);
    }
    try std.testing.expectEqual(@as(usize, 3 * PARENTS - 1), controller.unlogged_failures);
    // The last good list stays in view meanwhile.
    for (controller.parents.items) |parent| try std.testing.expectEqual(@as(usize, 1), parent.entries.items.len);
    now_ms = controller.last_failure_log_ms.? + FAILURE_LOG_INTERVAL_MS;
    controller.noteListFailure("chat-0", "ConnectionRefused", now_ms);
    try std.testing.expectEqual(@as(usize, 0), controller.unlogged_failures);
    try std.testing.expectEqual(now_ms, controller.last_failure_log_ms.?);
}
