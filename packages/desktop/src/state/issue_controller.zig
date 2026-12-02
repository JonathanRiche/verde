//! GUI-side controller for GitHub issue intake (daemon `issue.list`,
//! `issue.view`, `chat.issue.link`; contract in headless issue_protocol.zig).
//!
//! Owns the "Start from GitHub issue…" picker list (filters, local then
//! debounced server search, Load more, repository switcher), the per-chat
//! composer chips that carry an issue's rendered context until the message is
//! sent, the issues each chat is already linked to (adopted from daemon
//! snapshots and thread lists), and one-line errors. Every daemon call runs
//! on a short-lived worker thread; `pollIssues` drains results on the UI
//! thread with latest-wins generations, so the render thread never waits on
//! `gh`. Issue context lives in memory only (v1): after a restart the header
//! badge's "Attach context again" fetches it anew.

const std = @import("std");

const loop_wakeup = @import("loop_wakeup");
const platform_runtime = @import("platform_runtime");
const headless = @import("headless");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
pub const issue_context = @import("verde_remote").issue_context;

const proto = headless.issue_protocol;
const store = headless.store;
const page = std.heap.page_allocator;
const log = std.log.scoped(.issue_controller);

pub const IssueRef = proto.IssueRef;
pub const IssueSummary = proto.IssueSummary;
pub const IssueRepo = proto.IssueRepo;
pub const Label = proto.Label;
pub const IssueListResult = proto.IssueListResult;
pub const IssueViewResult = proto.IssueViewResult;

/// At most this many issues ride on one message (`MAX_ISSUES_PER_MESSAGE`).
pub const MAX_CHIPS: usize = proto.MAX_ISSUES_PER_MESSAGE;
/// Server search waits this long after the last keystroke.
pub const SEARCH_DEBOUNCE_MS: u64 = 300;
/// Shorter queries only filter the fetched list.
pub const SEARCH_MIN_CHARS: usize = 2;
/// "Load more" grows the list by this much, up to `proto.MAX_LIST_LIMIT`.
pub const LIMIT_STEP: u32 = 50;
/// The daemon caps each `gh` call at 20 s; leave room for the socket.
const LIST_TIMEOUT_MS: u32 = 30_000;
/// A pull request view is three `gh` calls.
const VIEW_TIMEOUT_MS: u32 = 70_000;
const LINK_TIMEOUT_MS: u32 = 10_000;
const THREAD_LIST_TIMEOUT_MS: u32 = 10_000;
const FOCUS_CAPACITY: usize = 160;

// ------------------------------------------------------------------
// Pure helpers (unit tested)
// ------------------------------------------------------------------

/// Picker filter chips, in display order.
pub const Filter = enum {
    assigned,
    open,
    created,

    pub const all = [_]Filter{ .assigned, .open, .created };

    pub fn wire(self: Filter) []const u8 {
        return @tagName(self);
    }

    pub fn label(self: Filter) []const u8 {
        return switch (self) {
            .assigned => "Assigned to me",
            .open => "Open",
            .created => "Created by me",
        };
    }
};

pub const FALLBACK_NOTE: []const u8 = "Nothing is assigned to you here, so this shows open issues.";

/// `repository#key`, the identity the picker tracks focus by.
pub fn issueIdentity(buf: []u8, ref: IssueRef) []const u8 {
    return std.fmt.bufPrint(buf, "{s}#{s}", .{ ref.repository, ref.key }) catch buf[0..0];
}

/// `#123` for the badge (the repository shows in the tooltip and menu).
pub fn shortLabel(buf: []u8, ref: IssueRef) []const u8 {
    return proto.shortLabel(buf, ref, null);
}

pub fn sameIssue(a: IssueRef, b: IssueRef) bool {
    return std.ascii.eqlIgnoreCase(a.host, b.host) and
        std.ascii.eqlIgnoreCase(a.repository, b.repository) and
        std.mem.eql(u8, a.key, b.key);
}

/// Seconds since the epoch for a GitHub timestamp (`2026-11-20T10:04:05Z`);
/// null when it does not parse.
pub fn parseIsoSeconds(value: []const u8) ?i64 {
    if (value.len < 19) return null;
    if (value[4] != '-' or value[7] != '-' or (value[10] != 'T' and value[10] != ' ') or value[13] != ':' or value[16] != ':') return null;
    const year = std.fmt.parseInt(i64, value[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, value[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, value[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, value[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, value[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, value[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    // Days from civil (Howard Hinnant), proleptic Gregorian.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86_400 + hour * 3600 + minute * 60 + second;
}

/// "2d", "5h", "12m", "now" from a GitHub timestamp; "" when unknown.
pub fn shortAge(buf: []u8, updated_at: []const u8, now_s: i64) []const u8 {
    const at = parseIsoSeconds(updated_at) orelse return "";
    const delta = @max(now_s - at, 0);
    return (if (delta < 60)
        std.fmt.bufPrint(buf, "now", .{})
    else if (delta < 3600)
        std.fmt.bufPrint(buf, "{d}m", .{@divTrunc(delta, 60)})
    else if (delta < 86_400)
        std.fmt.bufPrint(buf, "{d}h", .{@divTrunc(delta, 3600)})
    else if (delta < 86_400 * 60)
        std.fmt.bufPrint(buf, "{d}d", .{@divTrunc(delta, 86_400)})
    else
        std.fmt.bufPrint(buf, "{d}mo", .{@divTrunc(delta, 86_400 * 30)})) catch "";
}

/// "Updated 3 min ago" for the picker status line.
pub fn updatedLabel(buf: []u8, fetched_at_ms: i64, now_ms: i64) []const u8 {
    if (fetched_at_ms <= 0) return "";
    const minutes = @divTrunc(@max(now_ms - fetched_at_ms, 0), 60_000);
    return (if (minutes < 1)
        std.fmt.bufPrint(buf, "Updated just now", .{})
    else if (minutes < 60)
        std.fmt.bufPrint(buf, "Updated {d} min ago", .{minutes})
    else
        std.fmt.bufPrint(buf, "Updated {d} h ago", .{@divTrunc(minutes, 60)})) catch "";
}

/// "assigned @bob · 2d" / "@alice · 5h" for a picker row.
pub fn rowMeta(buf: []u8, summary: IssueSummary, now_s: i64) []const u8 {
    var age_buf: [16]u8 = undefined;
    const age = shortAge(&age_buf, summary.updated_at, now_s);
    var writer: std.Io.Writer = .fixed(buf);
    if (summary.assignees.len > 0) {
        writer.print("assigned @{s}", .{summary.assignees[0]}) catch return writer.buffered();
        if (summary.assignees.len > 1) writer.print(" +{d}", .{summary.assignees.len - 1}) catch return writer.buffered();
    } else if (summary.author.len > 0) {
        writer.print("by @{s}", .{summary.author}) catch return writer.buffered();
    }
    if (age.len > 0) {
        if (writer.buffered().len > 0) writer.writeAll(" \u{00B7} ") catch return writer.buffered();
        writer.writeAll(age) catch return writer.buffered();
    }
    return writer.buffered();
}

/// Whether the palette should show the fetched list unfiltered: it already
/// answers this exact server query.
pub fn serverAnswersQuery(list_query: []const u8, typed: []const u8) bool {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    return list_query.len > 0 and std.mem.eql(u8, list_query, trimmed);
}

/// What a typed query asks of the daemon: nothing (local filtering is
/// enough), a debounced search, or the plain filter list again.
pub const QueryPlan = enum { local, search, base };

pub fn planQuery(list_query: []const u8, typed: []const u8) QueryPlan {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    if (trimmed.len >= SEARCH_MIN_CHARS) {
        return if (std.mem.eql(u8, trimmed, list_query)) .local else .search;
    }
    return if (list_query.len > 0) .base else .local;
}

/// A local slash command `/issue <ref>`: the reference, or null when the
/// text is not that command. An empty reference is "" (usage notice).
pub fn issueCommandReference(raw: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const name = "/issue";
    if (!std.mem.startsWith(u8, text, name)) return null;
    if (text.len > name.len and !std.ascii.isWhitespace(text[name.len])) return null;
    return std.mem.trim(u8, text[name.len..], " \t\r\n");
}

/// The trimmed clipboard when it is one GitHub issue or pull request URL.
pub fn pastedIssueUrl(clipboard: []const u8) ?[]const u8 {
    if (issue_context.parseIssueUrl(clipboard) == null) return null;
    return std.mem.trim(u8, clipboard, " \t\r\n<>");
}

/// Error codes that point the user at Settings > Connections.
pub fn errorNeedsSettings(code: ?[]const u8) bool {
    const value = code orelse return false;
    return std.mem.eql(u8, value, proto.ERR_GH_MISSING) or std.mem.eql(u8, value, proto.ERR_GH_UNAUTHENTICATED);
}

/// Pasted URLs for another repository (or that do not resolve) drop their
/// chip without a notice; the pasted text stays.
pub fn silentDropCode(code: ?[]const u8) bool {
    const value = code orelse return false;
    return std.mem.eql(u8, value, proto.ERR_NOT_WORKSPACE_REPOSITORY) or std.mem.eql(u8, value, proto.ERR_INVALID_REFERENCE);
}

// ------------------------------------------------------------------
// Background jobs
// ------------------------------------------------------------------

pub const Job = enum { list, view, link, thread_list };

fn methodFor(job: Job) []const u8 {
    return switch (job) {
        .list => proto.METHOD_ISSUE_LIST,
        .view => proto.METHOD_ISSUE_VIEW,
        .link => proto.METHOD_CHAT_ISSUE_LINK,
        .thread_list => store.METHOD_CHAT_THREAD_LIST,
    };
}

pub const Payload = union(enum) {
    none,
    /// A debounced search superseded while it waited; no call was made.
    skipped,
    list: std.json.Parsed(IssueListResult),
    view: std.json.Parsed(IssueViewResult),
    link: std.json.Parsed(proto.ChatIssueLinkResult),
    thread_list: std.json.Parsed(store.ThreadListResult),

    fn deinit(self: *Payload) void {
        switch (self.*) {
            .none, .skipped => {},
            inline else => |*parsed| parsed.deinit(),
        }
        self.* = .none;
    }
};

pub const Result = struct {
    err_code: ?[]u8 = null,
    err_message: ?[]u8 = null,
    payload: Payload = .none,

    pub fn deinit(self: *Result) void {
        if (self.err_code) |value| page.free(value);
        if (self.err_message) |value| page.free(value);
        self.err_code = null;
        self.err_message = null;
        self.payload.deinit();
    }

    fn setError(self: *Result, code: ?[]const u8, message: []const u8) void {
        self.err_code = if (code) |value| page.dupe(u8, value) catch null else null;
        self.err_message = page.dupe(u8, message) catch null;
    }
};

const Request = struct {
    job: Job,
    pref_path: []u8,
    params_json: []u8,
    timeout_ms: u32,
    delay_ms: u64 = 0,
    generation: u64 = 0,
    /// Chip id (view) for routing the answer.
    chip_id: u64 = 0,
    /// Thread id (link) for adopting the returned links.
    tag: []u8,
    /// Debounced searches compare against this after their delay.
    latest: ?*const std.atomic.Value(u64) = null,
    worker: ?std.Thread = null,
    result: Result = .{},
    done: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *Request) void {
        if (self.worker) |thread| thread.join();
        self.worker = null;
        self.result.deinit();
        page.free(self.pref_path);
        page.free(self.params_json);
        page.free(self.tag);
        page.destroy(self);
    }
};

fn worker(request: *Request) void {
    if (request.delay_ms > 0) platform_runtime.sleepMillis(request.delay_ms);
    if (request.latest) |latest| {
        if (latest.load(.acquire) != request.generation) {
            request.result.payload = .skipped;
            request.done.store(true, .release);
            loop_wakeup.notify();
            return;
        }
    }
    runJob(request);
    request.done.store(true, .release);
    loop_wakeup.notify();
}

fn parseTyped(comptime T: type, value: std.json.Value) ?std.json.Parsed(T) {
    return std.json.parseFromValue(T, page, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

fn runJob(request: *Request) void {
    const result = &request.result;
    var params = std.json.parseFromSlice(std.json.Value, page, request.params_json, .{}) catch {
        result.setError(null, "Could not encode the request.");
        return;
    };
    defer params.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = page,
        .pref_path = request.pref_path,
        .timeout_ms = request.timeout_ms,
    };
    var client = daemon_client.headlessClient(page, &transport);
    var parsed = client.call(methodFor(request.job), params.value) catch {
        result.setError(null, "Could not reach the Verde daemon, or it took too long to answer.");
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        result.setError(err.code, err.message);
        return;
    }
    const value = parsed.response.result orelse {
        result.setError(null, "The daemon returned an empty response.");
        return;
    };
    result.payload = switch (request.job) {
        .list => if (parseTyped(IssueListResult, value)) |typed| .{ .list = typed } else .none,
        .view => if (parseTyped(IssueViewResult, value)) |typed| .{ .view = typed } else .none,
        .link => if (parseTyped(proto.ChatIssueLinkResult, value)) |typed| .{ .link = typed } else .none,
        .thread_list => if (parseTyped(store.ThreadListResult, value)) |typed| .{ .thread_list = typed } else .none,
    };
    if (result.payload == .none) result.setError(null, "The daemon returned an unexpected response.");
}

// ------------------------------------------------------------------
// State
// ------------------------------------------------------------------

pub const ChipStatus = enum {
    /// `issue.view` is running.
    loading,
    ready,
    /// Sent with a message; waiting for the daemon to accept the turn, then
    /// `chat.issue.link`.
    sending,
};

/// One issue attached to a chat's composer.
pub const Chip = struct {
    id: u64,
    workspace_id: []u8,
    local_thread_id: []u8,
    /// What the user gave (URL, `#123`, `owner/repo#123`), shown while loading.
    reference: []u8,
    root: ?[]u8 = null,
    /// Pasted URLs disappear quietly when they are not this workspace's.
    silent: bool,
    status: ChipStatus = .loading,
    view: ?std.json.Parsed(IssueViewResult) = null,

    fn deinit(self: *Chip) void {
        page.free(self.workspace_id);
        page.free(self.local_thread_id);
        page.free(self.reference);
        if (self.root) |value| page.free(value);
        if (self.view) |*parsed| parsed.deinit();
        self.view = null;
    }

    pub fn summary(self: *const Chip) ?IssueSummary {
        const parsed = self.view orelse return null;
        return parsed.value.summary;
    }

    pub fn kind(self: *const Chip) issue_context.Kind {
        const value = self.summary() orelse return .issue;
        return issue_context.kindFromProtocol(value.ref.kind);
    }

    pub fn imageLinks(self: *const Chip) u32 {
        const parsed = self.view orelse return 0;
        return parsed.value.image_links;
    }

    /// "#123 Title" once loaded; the reference while loading.
    pub fn label(self: *const Chip, buf: []u8) []const u8 {
        const value = self.summary() orelse return self.reference;
        if (value.ref.title.len == 0) return std.fmt.bufPrint(buf, "#{s}", .{value.ref.key}) catch self.reference;
        return std.fmt.bufPrint(buf, "#{s} {s}", .{ value.ref.key, value.ref.title }) catch self.reference;
    }
};

/// One composer chip as drawn: its body and its remove (×) button.
pub const ChipHit = struct {
    id: u64,
    rect: Rect,
    remove: Rect,
};

/// Same layout as `palette.Rect`, without importing the renderer here.
pub const Rect = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x <= self.x + self.w and y <= self.y + self.h;
    }
};

/// What a key does while a composer chip has focus.
pub const ChipKey = enum { next, previous, remove, leave, consume, release };

/// Pure focus step for chip keys: `index` of the focused chip among `count`.
/// Returns the chip index to focus next, or null for the composer.
pub fn chipFocusAfter(key: ChipKey, index: usize, count: usize) ?usize {
    return switch (key) {
        .next => if (index + 1 < count) index + 1 else null,
        .previous => if (index > 0) index - 1 else null,
        // After removal the list is one shorter; keep the slot, else step back.
        .remove => if (count <= 1) null else if (index + 1 < count) index else index - 1,
        .leave, .release => null,
        .consume => index,
    };
}

/// Issues one chat is linked to (owned copies).
const ThreadLinks = struct {
    local_thread_id: []u8,
    arena: std.heap.ArenaAllocator,
    refs: []const IssueRef,

    fn deinit(self: *ThreadLinks) void {
        page.free(self.local_thread_id);
        self.arena.deinit();
    }
};

/// A `chat.issue.link` call waiting to be spawned.
pub const LinkJob = struct {
    workspace_id: []u8,
    local_thread_id: []u8,
    view: std.json.Parsed(IssueViewResult),
    linked: bool = true,

    pub fn deinit(self: *LinkJob) void {
        page.free(self.workspace_id);
        page.free(self.local_thread_id);
        self.view.deinit();
    }
};

/// The picker's list and controls while the palette is in `.issues` mode.
pub const Picker = struct {
    active: bool = false,
    workspace_id: []u8 = &.{},
    /// Selected repository (`IssueRepo.root`); null uses the daemon default.
    root: ?[]u8 = null,
    filter: Filter = .assigned,
    limit: u32 = proto.DEFAULT_LIST_LIMIT,
    list: ?std.json.Parsed(IssueListResult) = null,
    /// Server query the shown `list` answers ("" for the plain filter list).
    list_query: []u8 = &.{},
    fetched_at_ms: i64 = 0,
    loading: bool = false,
    err_code: ?[]u8 = null,
    err_message: ?[]u8 = null,
    /// One-line note above the list (the assigned → open fallback).
    note: ?[]const u8 = null,
    /// The assigned → open fallback happened in this opening.
    fell_back: bool = false,
    /// Latest list request; older answers are dropped.
    generation: u64 = 0,
    focus_storage: [FOCUS_CAPACITY]u8 = undefined,
    focus_len: usize = 0,

    fn deinit(self: *Picker) void {
        if (self.workspace_id.len > 0) page.free(self.workspace_id);
        if (self.root) |value| page.free(value);
        if (self.list) |*parsed| parsed.deinit();
        if (self.list_query.len > 0) page.free(self.list_query);
        self.clearError();
        self.* = .{ .generation = self.generation };
    }

    fn clearError(self: *Picker) void {
        if (self.err_code) |value| page.free(value);
        if (self.err_message) |value| page.free(value);
        self.err_code = null;
        self.err_message = null;
    }

    pub fn issues(self: *const Picker) []const IssueSummary {
        const parsed = self.list orelse return &.{};
        return parsed.value.issues;
    }

    pub fn candidates(self: *const Picker) []const IssueRepo {
        const parsed = self.list orelse return &.{};
        return parsed.value.candidates;
    }

    pub fn repo(self: *const Picker) ?IssueRepo {
        const parsed = self.list orelse return null;
        return parsed.value.repo;
    }

    pub fn truncated(self: *const Picker) bool {
        const parsed = self.list orelse return false;
        return parsed.value.truncated and self.limit < proto.MAX_LIST_LIMIT;
    }

    pub fn focus(self: *const Picker) []const u8 {
        return self.focus_storage[0..self.focus_len];
    }

    pub fn setFocus(self: *Picker, identity: []const u8) void {
        const n = @min(identity.len, self.focus_storage.len);
        @memcpy(self.focus_storage[0..n], identity[0..n]);
        self.focus_len = n;
    }
};

pub const ListOutcome = enum { ignored, applied, failed, fallback };

pub const ViewOutcome = union(enum) {
    ignored,
    ready,
    dropped,
    duplicate,
    failed: []const u8,
};

pub const State = struct {
    inflight: std.ArrayList(*Request) = .empty,
    chips: std.ArrayList(Chip) = .empty,
    next_chip_id: u64 = 1,
    links: std.ArrayList(ThreadLinks) = .empty,
    link_queue: std.ArrayList(LinkJob) = .empty,
    picker: Picker = .{},
    /// Latest list generation, read by debounced workers after their delay.
    list_latest: std.atomic.Value(u64) = .init(0),
    /// Workspaces whose open-thread links were fetched once this launch.
    thread_lists_requested: std.ArrayList([]u8) = .empty,
    /// The daemon predates `issue.*` (unknown method).
    disabled: bool = false,
    /// Composer chip with keyboard focus (by id), and whether its ring shows.
    chip_focus: ?u64 = null,
    chip_focus_visible: bool = false,
    /// Chip and × rects drawn this frame (chat_panel), for clicks and cursor.
    chip_hits: [MAX_CHIPS]ChipHit = undefined,
    chip_hit_count: usize = 0,

    pub fn deinit(self: *State) void {
        for (self.inflight.items) |request| request.deinit();
        self.inflight.deinit(page);
        for (self.chips.items) |*chip| chip.deinit();
        self.chips.deinit(page);
        for (self.links.items) |*entry| entry.deinit();
        self.links.deinit(page);
        for (self.link_queue.items) |*job| job.deinit();
        self.link_queue.deinit(page);
        for (self.thread_lists_requested.items) |id| page.free(id);
        self.thread_lists_requested.deinit(page);
        self.picker.deinit();
    }

    // -- chips ------------------------------------------------------

    /// Chips on a chat's composer (not yet sent), in attach order.
    pub fn chipCount(self: *const State, local_thread_id: []const u8) usize {
        var count: usize = 0;
        for (self.chips.items) |*chip| {
            if (chip.status != .sending and std.mem.eql(u8, chip.local_thread_id, local_thread_id)) count += 1;
        }
        return count;
    }

    /// The `n`th composer chip of a chat.
    pub fn chipAt(self: *State, local_thread_id: []const u8, n: usize) ?*Chip {
        var index: usize = 0;
        for (self.chips.items) |*chip| {
            if (chip.status == .sending or !std.mem.eql(u8, chip.local_thread_id, local_thread_id)) continue;
            if (index == n) return chip;
            index += 1;
        }
        return null;
    }

    pub fn loadingCount(self: *const State, local_thread_id: []const u8) usize {
        var count: usize = 0;
        for (self.chips.items) |*chip| {
            if (chip.status == .loading and std.mem.eql(u8, chip.local_thread_id, local_thread_id)) count += 1;
        }
        return count;
    }

    fn chipIndexById(self: *const State, id: u64) ?usize {
        for (self.chips.items, 0..) |*chip, index| if (chip.id == id) return index;
        return null;
    }

    pub const AddError = error{ TooMany, Duplicate, OutOfMemory };

    /// Adds a loading chip; the caller spawns its `issue.view`.
    pub fn addChip(self: *State, workspace_id: []const u8, local_thread_id: []const u8, reference: []const u8, root: ?[]const u8, silent: bool) AddError!u64 {
        if (self.chipCount(local_thread_id) >= MAX_CHIPS) return error.TooMany;
        for (self.chips.items) |*chip| {
            if (chip.status == .sending or !std.mem.eql(u8, chip.local_thread_id, local_thread_id)) continue;
            if (std.mem.eql(u8, chip.reference, reference)) return error.Duplicate;
        }
        const id = self.next_chip_id;
        var chip: Chip = .{
            .id = id,
            .workspace_id = try page.dupe(u8, workspace_id),
            .local_thread_id = undefined,
            .reference = undefined,
            .silent = silent,
        };
        chip.local_thread_id = page.dupe(u8, local_thread_id) catch {
            page.free(chip.workspace_id);
            return error.OutOfMemory;
        };
        chip.reference = page.dupe(u8, reference) catch {
            page.free(chip.workspace_id);
            page.free(chip.local_thread_id);
            return error.OutOfMemory;
        };
        if (root) |value| {
            chip.root = page.dupe(u8, value) catch {
                chip.deinit();
                return error.OutOfMemory;
            };
        }
        self.chips.append(page, chip) catch {
            chip.deinit();
            return error.OutOfMemory;
        };
        self.next_chip_id += 1;
        return id;
    }

    /// Position of a chip among its chat's composer chips.
    pub fn chipOrdinal(self: *const State, local_thread_id: []const u8, id: u64) ?usize {
        var ordinal: usize = 0;
        for (self.chips.items) |*chip| {
            if (chip.status == .sending or !std.mem.eql(u8, chip.local_thread_id, local_thread_id)) continue;
            if (chip.id == id) return ordinal;
            ordinal += 1;
        }
        return null;
    }

    /// Removes one composer chip by id.
    pub fn removeChip(self: *State, id: u64) bool {
        if (self.chip_focus == id) self.chip_focus = null;
        const index = self.chipIndexById(id) orelse return false;
        var chip = self.chips.orderedRemove(index);
        chip.deinit();
        return true;
    }

    /// Applies an `issue.view` answer to its chip. Takes the payload on
    /// success. Silent chips vanish on `not_workspace_repository` /
    /// `invalid_reference`; any other failure removes the chip and reports
    /// its one-line message (owned by `result`).
    pub fn applyView(self: *State, chip_id: u64, result: *Result) ViewOutcome {
        const index = self.chipIndexById(chip_id) orelse return .ignored;
        const chip = &self.chips.items[index];
        if (chip.status != .loading) return .ignored;
        switch (result.payload) {
            .view => |parsed| {
                // The same issue reached by two references keeps one chip.
                for (self.chips.items) |*other| {
                    if (other.id == chip_id or other.status == .sending) continue;
                    if (!std.mem.eql(u8, other.local_thread_id, chip.local_thread_id)) continue;
                    const existing = other.summary() orelse continue;
                    if (sameIssue(existing.ref, parsed.value.summary.ref)) {
                        _ = self.removeChip(chip_id);
                        return .duplicate;
                    }
                }
                result.payload = .none;
                chip.view = parsed;
                chip.status = .ready;
                return .ready;
            },
            else => {
                const silent = chip.silent and silentDropCode(result.err_code);
                _ = self.removeChip(chip_id);
                if (silent) return .dropped;
                if (isUnknownMethod(result.err_code)) return .{ .failed = daemon_features.UPDATE_NEEDED_REASON };
                return .{ .failed = result.err_message orelse "Could not load that issue." };
            },
        }
    }

    /// The text to send: the draft (or the default line), then each ready
    /// chip's context block. Null when the chat has no chips.
    pub fn composeFor(self: *State, allocator: std.mem.Allocator, local_thread_id: []const u8, draft: []const u8) error{OutOfMemory}!?[]u8 {
        var contexts: [MAX_CHIPS][]const u8 = undefined;
        var count: usize = 0;
        var first_kind: issue_context.Kind = .issue;
        for (self.chips.items) |*chip| {
            if (chip.status != .ready or !std.mem.eql(u8, chip.local_thread_id, local_thread_id)) continue;
            if (count >= contexts.len) break;
            const parsed = chip.view orelse continue;
            if (count == 0) first_kind = chip.kind();
            contexts[count] = parsed.value.context_text;
            count += 1;
        }
        if (count == 0) return null;
        return try issue_context.compose(allocator, draft, first_kind, contexts[0..count]);
    }

    /// Marks a chat's ready chips as sent with the message being dispatched.
    pub fn markSending(self: *State, local_thread_id: []const u8) void {
        for (self.chips.items) |*chip| {
            if (chip.status == .ready and std.mem.eql(u8, chip.local_thread_id, local_thread_id)) chip.status = .sending;
        }
    }

    /// The dispatch failed before reaching the daemon: chips return to the
    /// composer.
    pub fn unmarkSending(self: *State, local_thread_id: []const u8) void {
        for (self.chips.items) |*chip| {
            if (chip.status == .sending and std.mem.eql(u8, chip.local_thread_id, local_thread_id)) chip.status = .ready;
        }
    }

    /// The daemon accepted the turn: queue one `chat.issue.link` per sent
    /// chip and drop the chips. A rejected turn (`accepted = false`) restores
    /// the composed text to the composer, which already carries the context,
    /// so its chips are just dropped.
    pub fn noteTurnSettled(self: *State, local_thread_id: []const u8, accepted: bool) void {
        var index: usize = 0;
        while (index < self.chips.items.len) {
            const chip = &self.chips.items[index];
            if (chip.status != .sending or !std.mem.eql(u8, chip.local_thread_id, local_thread_id)) {
                index += 1;
                continue;
            }
            var removed = self.chips.orderedRemove(index);
            if (accepted) {
                if (removed.view) |view| {
                    const job: LinkJob = .{
                        .workspace_id = removed.workspace_id,
                        .local_thread_id = removed.local_thread_id,
                        .view = view,
                    };
                    if (self.link_queue.append(page, job)) {
                        page.free(removed.reference);
                        if (removed.root) |value| page.free(value);
                        continue;
                    } else |_| {}
                }
            }
            removed.deinit();
        }
    }

    // -- links ------------------------------------------------------

    /// Issues a chat is linked to, as last reported by the daemon.
    pub fn threadIssues(self: *const State, local_thread_id: []const u8) []const IssueRef {
        for (self.links.items) |*entry| {
            if (std.mem.eql(u8, entry.local_thread_id, local_thread_id)) return entry.refs;
        }
        return &.{};
    }

    /// Replaces a chat's links with owned copies of `refs` (empty removes).
    pub fn setThreadLinks(self: *State, local_thread_id: []const u8, refs: []const IssueRef) void {
        for (self.links.items, 0..) |*entry, index| {
            if (!std.mem.eql(u8, entry.local_thread_id, local_thread_id)) continue;
            if (refs.len == 0) {
                entry.deinit();
                _ = self.links.swapRemove(index);
                return;
            }
            var arena: std.heap.ArenaAllocator = .init(page);
            const copied = copyRefs(arena.allocator(), refs) catch {
                arena.deinit();
                return;
            };
            entry.arena.deinit();
            entry.arena = arena;
            entry.refs = copied;
            return;
        }
        if (refs.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(page);
        const copied = copyRefs(arena.allocator(), refs) catch {
            arena.deinit();
            return;
        };
        const id = page.dupe(u8, local_thread_id) catch {
            arena.deinit();
            return;
        };
        self.links.append(page, .{ .local_thread_id = id, .arena = arena, .refs = copied }) catch {
            page.free(id);
            arena.deinit();
        };
    }

    /// Adopts every thread's `issues` from a daemon snapshot. Returns true
    /// when anything changed.
    pub fn adoptSnapshot(self: *State, snapshot: store.Snapshot) bool {
        var changed = false;
        for (snapshot.workspaces) |workspace| {
            for (workspace.threads) |thread| {
                if (refsEqual(self.threadIssues(thread.local_thread_id), thread.issues)) continue;
                self.setThreadLinks(thread.local_thread_id, thread.issues);
                changed = true;
            }
        }
        return changed;
    }

    /// Adopts `issues` from thread-list rows (palette, startup fetch).
    pub fn adoptThreadList(self: *State, items: []const store.ThreadListItem) bool {
        var changed = false;
        for (items) |item| {
            if (refsEqual(self.threadIssues(item.local_thread_id), item.issues)) continue;
            self.setThreadLinks(item.local_thread_id, item.issues);
            changed = true;
        }
        return changed;
    }

    // -- picker -----------------------------------------------------

    /// Starts a picker list request: bumps the generation the answer must
    /// match. Returns that generation.
    pub fn beginList(self: *State) u64 {
        self.picker.generation +%= 1;
        self.list_latest.store(self.picker.generation, .release);
        self.picker.loading = true;
        return self.picker.generation;
    }

    /// Applies a list answer (latest wins). On success with "Assigned to me"
    /// empty and no query it switches to "Open" once and asks the caller to
    /// fetch again (`fallback`).
    pub fn applyList(self: *State, generation: u64, query: []const u8, result: *Result) ListOutcome {
        const picker = &self.picker;
        if (generation != picker.generation) return .ignored;
        switch (result.payload) {
            .skipped => return .ignored,
            .list => |parsed| {
                result.payload = .none;
                picker.loading = false;
                picker.clearError();
                if (picker.list) |*old| old.deinit();
                picker.list = parsed;
                if (picker.list_query.len > 0) page.free(picker.list_query);
                picker.list_query = if (query.len > 0) page.dupe(u8, query) catch &.{} else &.{};
                picker.fetched_at_ms = if (parsed.value.cached_at_ms > 0) parsed.value.cached_at_ms else platform_runtime.unixTimestampMs();
                if (picker.filter == .assigned and query.len == 0 and parsed.value.issues.len == 0 and !picker.fell_back) {
                    picker.fell_back = true;
                    picker.filter = .open;
                    picker.note = FALLBACK_NOTE;
                    return .fallback;
                }
                return .applied;
            },
            else => {
                picker.loading = false;
                picker.clearError();
                picker.err_code = if (result.err_code) |value| page.dupe(u8, value) catch null else null;
                // A daemon that predates issues answers with the bare method name.
                const message = if (isUnknownMethod(result.err_code)) daemon_features.UPDATE_NEEDED_REASON else result.err_message orelse "Could not load issues.";
                picker.err_message = page.dupe(u8, message) catch null;
                return .failed;
            },
        }
    }

    /// Opens the picker for a workspace with fresh list state.
    pub fn openPicker(self: *State, workspace_id: []const u8) void {
        self.picker.deinit();
        self.picker.active = true;
        self.picker.workspace_id = page.dupe(u8, workspace_id) catch &.{};
        // Late answers from an earlier opening must not land.
        _ = self.beginList();
        self.picker.loading = false;
    }

    pub fn closePicker(self: *State) void {
        self.picker.deinit();
        self.picker.generation +%= 1;
        self.list_latest.store(self.picker.generation, .release);
    }

    pub fn setFilter(self: *State, filter: Filter) void {
        self.picker.filter = filter;
        self.picker.note = null;
        self.picker.limit = proto.DEFAULT_LIST_LIMIT;
    }

    pub fn setRoot(self: *State, root: ?[]const u8) void {
        if (self.picker.root) |value| page.free(value);
        self.picker.root = if (root) |value| page.dupe(u8, value) catch null else null;
        self.picker.limit = proto.DEFAULT_LIST_LIMIT;
        self.picker.note = null;
        self.picker.fell_back = false;
    }

    /// Grows the list for "Load more"; false at the cap.
    pub fn growLimit(self: *State) bool {
        if (self.picker.limit >= proto.MAX_LIST_LIMIT) return false;
        self.picker.limit = @min(self.picker.limit + LIMIT_STEP, proto.MAX_LIST_LIMIT);
        return true;
    }
};

fn refsEqual(a: []const IssueRef, b: []const IssueRef) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!sameIssue(left, right) or !std.mem.eql(u8, left.title, right.title) or !std.mem.eql(u8, left.kind, right.kind)) return false;
    }
    return true;
}

fn copyRefs(allocator: std.mem.Allocator, refs: []const IssueRef) ![]const IssueRef {
    const out = try allocator.alloc(IssueRef, refs.len);
    for (refs, out) |ref, *slot| slot.* = try copyRef(allocator, ref);
    return out;
}

fn copyRef(allocator: std.mem.Allocator, ref: IssueRef) !IssueRef {
    return .{
        .tracker = try allocator.dupe(u8, ref.tracker),
        .host = try allocator.dupe(u8, ref.host),
        .repository = try allocator.dupe(u8, ref.repository),
        .key = try allocator.dupe(u8, ref.key),
        .number = ref.number,
        .kind = try allocator.dupe(u8, ref.kind),
        .url = try allocator.dupe(u8, ref.url),
        .title = try allocator.dupe(u8, ref.title),
    };
}

fn isUnknownMethod(code: ?[]const u8) bool {
    const value = code orelse return false;
    return std.mem.eql(u8, value, "method_not_found") or std.mem.eql(u8, value, "unknown_method") or std.mem.eql(u8, value, "unsupported");
}

const SpawnOptions = struct {
    timeout_ms: u32,
    delay_ms: u64 = 0,
    generation: u64 = 0,
    chip_id: u64 = 0,
    tag: []const u8 = "",
    debounced: bool = false,
};

fn spawn(self: anytype, job: Job, params: anytype, options: SpawnOptions) bool {
    const state = &self.issues;
    const params_json = std.json.Stringify.valueAlloc(page, params, .{ .emit_null_optional_fields = false }) catch return false;
    const pref_path = page.dupe(u8, self.storage.pref_path) catch {
        page.free(params_json);
        return false;
    };
    const tag = page.dupe(u8, options.tag) catch {
        page.free(params_json);
        page.free(pref_path);
        return false;
    };
    const request = page.create(Request) catch {
        page.free(params_json);
        page.free(pref_path);
        page.free(tag);
        return false;
    };
    request.* = .{
        .job = job,
        .pref_path = pref_path,
        .params_json = params_json,
        .timeout_ms = options.timeout_ms,
        .delay_ms = options.delay_ms,
        .generation = options.generation,
        .chip_id = options.chip_id,
        .tag = tag,
        .latest = if (options.debounced) &state.list_latest else null,
    };
    state.inflight.append(page, request) catch {
        request.deinit();
        return false;
    };
    request.worker = std.Thread.spawn(.{}, worker, .{request}) catch {
        _ = state.inflight.pop();
        request.deinit();
        return false;
    };
    return true;
}

// ------------------------------------------------------------------
// AppState-facing API (self is *AppState)
// ------------------------------------------------------------------

/// Drains finished jobs and spawns queued links. Called once per loop.
pub fn pollIssues(self: anytype) void {
    const state = &self.issues;
    var index: usize = 0;
    while (index < state.inflight.items.len) {
        const request = state.inflight.items[index];
        if (!request.done.load(.acquire)) {
            index += 1;
            continue;
        }
        _ = state.inflight.swapRemove(index);
        if (request.worker) |thread| thread.join();
        request.worker = null;
        applyFinished(self, request);
        request.deinit();
    }
    while (state.link_queue.items.len > 0) {
        var job = state.link_queue.orderedRemove(0);
        defer job.deinit();
        spawnLink(self, job.workspace_id, job.local_thread_id, job.view.value.summary.ref, job.linked);
    }
}

fn applyFinished(self: anytype, request: *Request) void {
    const state = &self.issues;
    if (isUnknownMethod(request.result.err_code)) state.disabled = true;
    switch (request.job) {
        .list => {
            const query = listQueryOf(request.params_json);
            defer if (query) |parsed| parsed.deinit();
            const typed = if (query) |parsed| parsed.value.query else "";
            switch (state.applyList(request.generation, typed, &request.result)) {
                .fallback => spawnList(self, .{}),
                .ignored => {},
                else => self.markDirty(),
            }
        },
        .view => switch (state.applyView(request.chip_id, &request.result)) {
            .ignored, .dropped, .ready, .duplicate => self.markDirty(),
            .failed => |message| {
                self.setSidebarNotice(message);
                self.markDirty();
            },
        },
        .link => switch (request.result.payload) {
            .link => |parsed| {
                state.setThreadLinks(request.tag, parsed.value.links);
                self.markDirty();
            },
            // Never fails the send; the code says why without content.
            else => log.warn("chat.issue.link failed code={s}", .{request.result.err_code orelse "transport"}),
        },
        .thread_list => switch (request.result.payload) {
            .thread_list => |parsed| {
                if (state.adoptThreadList(parsed.value.threads)) self.markDirty();
            },
            else => {},
        },
    }
}

const ListParams = struct { query: []const u8 = "" };

fn listQueryOf(params_json: []const u8) ?std.json.Parsed(ListParams) {
    return std.json.parseFromSlice(ListParams, page, params_json, .{ .ignore_unknown_fields = true }) catch null;
}

const ListSpawn = struct {
    query: []const u8 = "",
    debounce: bool = false,
    refresh: bool = false,
};

fn spawnList(self: anytype, options: ListSpawn) void {
    const state = &self.issues;
    const picker = &state.picker;
    if (!picker.active or picker.workspace_id.len == 0) return;
    const generation = state.beginList();
    if (!options.debounce) picker.clearError();
    const request: proto.IssueListRequest = .{
        .workspace_id = picker.workspace_id,
        .root = picker.root,
        .filter = picker.filter.wire(),
        .query = options.query,
        .limit = picker.limit,
        .refresh = options.refresh,
    };
    if (!spawn(self, .list, request, .{
        .timeout_ms = LIST_TIMEOUT_MS,
        .delay_ms = if (options.debounce) SEARCH_DEBOUNCE_MS else 0,
        .generation = generation,
        .debounced = options.debounce,
    })) {
        picker.loading = false;
        picker.clearError();
        picker.err_message = page.dupe(u8, "Could not start the issue request.") catch null;
    }
    self.markDirty();
}

fn spawnLink(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, ref: IssueRef, linked: bool) void {
    const request: proto.ChatIssueLinkRequest = .{
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .ref = ref,
        .linked = linked,
    };
    if (!spawn(self, .link, request, .{ .timeout_ms = LINK_TIMEOUT_MS, .tag = local_thread_id })) {
        log.warn("chat.issue.link could not start", .{});
    }
}

fn currentIds(self: anytype) ?struct { workspace_id: []const u8, local_thread_id: []const u8 } {
    if (self.project_controller.projects.items.len == 0) return null;
    return .{ .workspace_id = self.currentProject().id, .local_thread_id = self.currentThread().local_thread_id };
}

/// Attaches an issue to the focused chat's composer and fetches it.
/// `silent` chips (pasted URLs) vanish without a notice when the daemon says
/// the URL is not this workspace's.
pub fn attachIssueToCurrentChat(self: anytype, reference: []const u8, root: ?[]const u8, silent: bool) bool {
    const ids = currentIds(self) orelse return false;
    return attachIssueToThread(self, ids.workspace_id, ids.local_thread_id, reference, root, silent);
}

/// Null while the attached daemon serves issue intake.
pub fn issuesUnavailableReason(self: anytype) ?[]const u8 {
    const availability = daemon_features.current();
    if (availability.known) {
        // The capability list is authoritative, including after an upgrade
        // re-enables what an earlier `method_not_found` turned off.
        const reason = availability.unavailableReason(.issues);
        if (reason == null) self.issues.disabled = false;
        return reason;
    }
    return if (self.issues.disabled) daemon_features.UPDATE_NEEDED_REASON else null;
}

pub fn attachIssueToThread(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, reference: []const u8, root: ?[]const u8, silent: bool) bool {
    const state = &self.issues;
    if (issuesUnavailableReason(self)) |reason| {
        if (!silent) self.setSidebarNotice(reason);
        return false;
    }
    const trimmed = std.mem.trim(u8, reference, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > proto.MAX_REFERENCE_BYTES) return false;
    const chip_id = state.addChip(workspace_id, local_thread_id, trimmed, root, silent) catch |err| {
        if (!silent) self.setSidebarNotice(switch (err) {
            error.TooMany => "At most 3 issues can go with one message.",
            error.Duplicate => "That issue is already attached.",
            error.OutOfMemory => "Could not attach the issue.",
        });
        return false;
    };
    const request: proto.IssueViewRequest = .{
        .workspace_id = workspace_id,
        .reference = trimmed,
        .root = root,
        .local_thread_id = local_thread_id,
    };
    if (!spawn(self, .view, request, .{ .timeout_ms = VIEW_TIMEOUT_MS, .chip_id = chip_id })) {
        _ = state.removeChip(chip_id);
        if (!silent) self.setSidebarNotice("Could not start the issue request.");
        return false;
    }
    self.markDirty();
    return true;
}

/// Composer paste hook: the whole (trimmed) clipboard is one GitHub issue
/// or pull request URL. The text is inserted as usual by the caller.
pub fn notePastedText(self: anytype, clipboard: []const u8) void {
    const url = pastedIssueUrl(clipboard) orelse return;
    _ = attachIssueToCurrentChat(self, url, null, true);
}

/// `/issue <ref>`: attaches the chip and clears the command. Returns true
/// when the draft was this command.
pub fn handleIssueCommand(self: anytype, raw: []const u8) bool {
    const reference = issueCommandReference(raw) orelse return false;
    if (reference.len == 0) {
        self.setSidebarNotice("Usage: /issue <number|owner/repo#n|url>");
        return true;
    }
    // Copy before the draft is cleared: `reference` points into it.
    var buf: [proto.MAX_REFERENCE_BYTES]u8 = undefined;
    const n = @min(reference.len, buf.len);
    @memcpy(buf[0..n], reference[0..n]);
    self.clearDraft();
    self.syncPaletteComposerFromDraft();
    _ = attachIssueToCurrentChat(self, buf[0..n], null, false);
    return true;
}

pub fn removeIssueChip(self: anytype, chip_id: u64) void {
    if (self.issues.removeChip(chip_id)) self.markDirty();
}

/// Records the chips drawn this frame (chat_panel), replacing last frame's.
pub fn beginIssueChipHits(self: anytype) void {
    self.issues.chip_hit_count = 0;
}

pub fn recordIssueChipHit(self: anytype, hit: ChipHit) void {
    const state = &self.issues;
    if (state.chip_hit_count >= state.chip_hits.len) return;
    state.chip_hits[state.chip_hit_count] = hit;
    state.chip_hit_count += 1;
}

pub fn issueChipWantsPointerAt(self: anytype, x: f32, y: f32) bool {
    const state = &self.issues;
    for (state.chip_hits[0..state.chip_hit_count]) |hit| {
        if (hit.rect.contains(x, y)) return true;
    }
    return false;
}

/// Pointer on a chip: × removes it, the body takes keyboard focus (no ring).
pub fn handleIssueChipMouseButton(self: anytype, x: f32, y: f32, down: bool) bool {
    const state = &self.issues;
    var index = state.chip_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = state.chip_hits[index];
        if (!hit.rect.contains(x, y)) continue;
        if (!down) return true;
        if (hit.remove.contains(x, y)) {
            removeIssueChip(self, hit.id);
            self.requestComposerFocus();
        } else {
            state.chip_focus = hit.id;
            state.chip_focus_visible = false;
            self.blurPaletteComposer();
            self.markDirty();
        }
        return true;
    }
    // A click anywhere else takes keyboard focus off the chips.
    if (down and state.chip_focus != null) {
        state.chip_focus = null;
        self.markDirty();
    }
    return false;
}

/// Composer chip keyboard: Shift+Tab from the composer reaches the last
/// chip; Tab/Shift+Tab and Left/Right move between chips and back to the
/// composer; Delete/Backspace removes the focused chip; Escape returns to
/// the composer. Typing on a focused chip goes back to the composer.
pub fn handleIssueChipKey(self: anytype, event: anytype) bool {
    if (!event.down) return false;
    const ids = currentIds(self) orelse return false;
    const state = &self.issues;
    const count = state.chipCount(ids.local_thread_id);
    const focused = state.chip_focus orelse {
        if (event.key != .tab or !event.mod.shift or count == 0) return false;
        if (!self.composer_controller.focused or self.hasActiveFileSearch()) return false;
        if (event.mod.ctrl or event.mod.alt or event.mod.super) return false;
        const last = state.chipAt(ids.local_thread_id, count - 1) orelse return false;
        state.chip_focus = last.id;
        state.chip_focus_visible = true;
        self.blurPaletteComposer();
        self.markDirty();
        return true;
    };
    // The composer took focus back (click, shortcut): chips let go.
    if (self.composer_controller.focused) {
        state.chip_focus = null;
        return false;
    }
    const index = state.chipOrdinal(ids.local_thread_id, focused) orelse {
        state.chip_focus = null;
        return false;
    };
    const key: ChipKey = switch (event.key) {
        .tab => if (event.mod.shift) .previous else .next,
        .left => .previous,
        .right => .next,
        .delete, .backspace => .remove,
        .escape => .leave,
        .@"return", .kp_enter, .space => .consume,
        else => .release,
    };
    // Shift+Tab off the first chip wraps to the composer like Tab off the last.
    const next = chipFocusAfter(key, index, count);
    if (key == .remove) _ = state.removeChip(focused);
    const remaining = state.chipCount(ids.local_thread_id);
    if (next) |target| {
        if (target < remaining) {
            if (state.chipAt(ids.local_thread_id, target)) |chip| state.chip_focus = chip.id;
        }
        state.chip_focus_visible = true;
    } else {
        state.chip_focus = null;
        self.requestComposerFocus();
    }
    self.markDirty();
    return key != .release;
}

/// Sends the focused chat's draft with its issue chips. Returns false when
/// the chat has none (the caller sends as usual); true when it sent or
/// refused with a notice.
pub fn sendCurrentDraftWithIssues(self: anytype, chat_controller: anytype, max_draft_bytes: usize) bool {
    const ids = currentIds(self) orelse return false;
    const state = &self.issues;
    if (state.chipCount(ids.local_thread_id) == 0) return false;
    if (state.loadingCount(ids.local_thread_id) > 0) {
        self.setSidebarNotice("Still loading the issue\u{2026}");
        return true;
    }
    const original = page.dupe(u8, self.currentDraft()) catch return true;
    defer page.free(original);
    const composed = (state.composeFor(page, ids.local_thread_id, original) catch {
        self.setSidebarNotice("Could not prepare the issue context.");
        return true;
    }) orelse return false;
    defer page.free(composed);
    if (composed.len >= max_draft_bytes) {
        self.setSidebarNotice("These issues are too long to send together; remove one.");
        return true;
    }
    self.setDraft(composed);
    state.markSending(ids.local_thread_id);
    const thread_id = page.dupe(u8, ids.local_thread_id) catch return true;
    defer page.free(thread_id);
    const sent = chat_controller.sendThreadDraft(self, self.project_controller.selected_index, self.currentProject().currentThreadIndex()) catch |err| blk: {
        self.setSidebarNotice(chat_controller.initialSendStartFailureMessage(err));
        break :blk false;
    };
    if (!sent) {
        state.unmarkSending(thread_id);
        self.setDraft(original);
        self.syncPaletteComposerFromDraft();
    }
    self.markDirty();
    return true;
}

/// `commitAcceptanceDispatch` outcome for a chat: links after acceptance.
pub fn noteIssueTurnSettled(self: anytype, local_thread_id: []const u8, accepted: bool) void {
    self.issues.noteTurnSettled(local_thread_id, accepted);
    if (accepted) loop_wakeup.notify();
}

/// Snapshot apply hook: every thread's `issues`.
pub fn adoptIssueLinksFromSnapshot(self: anytype, snapshot: store.Snapshot) void {
    if (self.issues.adoptSnapshot(snapshot)) self.markDirty();
}

pub fn adoptIssueLinksFromThreadList(self: anytype, items: []const store.ThreadListItem) void {
    if (self.issues.adoptThreadList(items)) self.markDirty();
}

/// Fetches a workspace's open-thread links once per launch (the startup
/// projection does not carry them into the GUI thread model).
pub fn ensureIssueLinksForWorkspace(self: anytype, workspace_id: []const u8) void {
    const state = &self.issues;
    if (state.disabled or workspace_id.len == 0) return;
    for (state.thread_lists_requested.items) |id| if (std.mem.eql(u8, id, workspace_id)) return;
    const owned = page.dupe(u8, workspace_id) catch return;
    state.thread_lists_requested.append(page, owned) catch {
        page.free(owned);
        return;
    };
    const request: store.ThreadListRequest = .{ .workspace_id = workspace_id, .limit = store.MAX_PAGE_ITEMS, .open = true };
    _ = spawn(self, .thread_list, request, .{ .timeout_ms = THREAD_LIST_TIMEOUT_MS });
}

/// Issues linked to a chat (header badge).
pub fn threadIssues(self: anytype, local_thread_id: []const u8) []const IssueRef {
    return self.issues.threadIssues(local_thread_id);
}

/// Header badge "Unlink".
pub fn unlinkIssue(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, ref: IssueRef) void {
    spawnLink(self, workspace_id, local_thread_id, ref, false);
}

// -- picker -----------------------------------------------------------

/// Starts the picker for the selected workspace (the palette switches to
/// `.issues` mode separately).
pub fn openIssuePicker(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) return;
    self.issues.openPicker(self.currentProject().id);
    spawnList(self, .{});
}

pub fn closeIssuePicker(self: anytype) void {
    self.issues.closePicker();
}

pub fn issuePickerSetFilter(self: anytype, filter: Filter, query: []const u8) void {
    self.issues.setFilter(filter);
    self.issues.picker.fell_back = true;
    spawnList(self, .{ .query = serverQuery(query) });
}

pub fn issuePickerSelectRepo(self: anytype, root: []const u8, query: []const u8) void {
    self.issues.setRoot(root);
    spawnList(self, .{ .query = serverQuery(query) });
}

pub fn issuePickerRefresh(self: anytype, query: []const u8) void {
    spawnList(self, .{ .query = serverQuery(query), .refresh = true });
}

pub fn issuePickerLoadMore(self: anytype, query: []const u8) void {
    if (!self.issues.growLimit()) return;
    spawnList(self, .{ .query = serverQuery(query) });
}

/// The palette query changed: search the server after the debounce, or go
/// back to the plain filter list.
pub fn issuePickerQueryChanged(self: anytype, typed: []const u8) void {
    const picker = &self.issues.picker;
    if (!picker.active) return;
    switch (planQuery(picker.list_query, typed)) {
        .local => {},
        .search => spawnList(self, .{ .query = std.mem.trim(u8, typed, " \t\r\n"), .debounce = true }),
        .base => spawnList(self, .{}),
    }
}

fn serverQuery(typed: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    return if (trimmed.len >= SEARCH_MIN_CHARS) trimmed else "";
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;

fn testView(allocator: std.mem.Allocator, repository: []const u8, key: []const u8, kind: []const u8, context: []const u8, images: u32) !std.json.Parsed(IssueViewResult) {
    const value: IssueViewResult = .{
        .summary = .{
            .ref = .{ .host = "github.com", .repository = repository, .key = key, .kind = kind, .url = "https://github.com/x", .title = "Title" },
            .state = "open",
        },
        .context_text = context,
        .image_links = images,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(json);
    return try std.json.parseFromSlice(IssueViewResult, page, json, .{ .allocate = .alloc_always });
}

fn testList(issue_count: usize, truncated: bool) !std.json.Parsed(IssueListResult) {
    var summaries: [4]IssueSummary = undefined;
    for (summaries[0..issue_count], 0..) |*summary, index| {
        summary.* = .{ .ref = .{ .host = "github.com", .repository = "acme/app", .key = if (index == 0) "1" else "2", .url = "u" }, .state = "open" };
    }
    const value: IssueListResult = .{
        .repo = .{ .root = "/r", .name = "r", .host = "github.com", .repository = "acme/app", .remote = "origin" },
        .issues = summaries[0..issue_count],
        .truncated = truncated,
        .cached_at_ms = 1000,
    };
    const json = try std.json.Stringify.valueAlloc(testing.allocator, value, .{});
    defer testing.allocator.free(json);
    return try std.json.parseFromSlice(IssueListResult, page, json, .{ .allocate = .alloc_always });
}

test "issue list answers apply latest-wins and fall back from assigned to open once" {
    var state: State = .{};
    defer state.deinit();
    state.openPicker("ws");
    const stale = state.beginList();
    const latest = state.beginList();
    try testing.expect(stale != latest);

    var old: Result = .{ .payload = .{ .list = try testList(2, false) } };
    defer old.deinit();
    try testing.expectEqual(ListOutcome.ignored, state.applyList(stale, "", &old));
    try testing.expect(state.picker.list == null);

    // Assigned and empty: switch to Open with the note, ask again.
    var empty: Result = .{ .payload = .{ .list = try testList(0, false) } };
    defer empty.deinit();
    try testing.expectEqual(ListOutcome.fallback, state.applyList(latest, "", &empty));
    try testing.expectEqual(Filter.open, state.picker.filter);
    try testing.expectEqualStrings(FALLBACK_NOTE, state.picker.note.?);

    // A second empty answer stays on Open (no loop).
    const again = state.beginList();
    var empty_open: Result = .{ .payload = .{ .list = try testList(0, false) } };
    defer empty_open.deinit();
    try testing.expectEqual(ListOutcome.applied, state.applyList(again, "", &empty_open));

    // Failures keep one line; a search answer records its query.
    const failing = state.beginList();
    var failure: Result = .{};
    defer failure.deinit();
    failure.setError(proto.ERR_GH_UNAUTHENTICATED, "Sign in to GitHub.");
    try testing.expectEqual(ListOutcome.failed, state.applyList(failing, "", &failure));
    try testing.expectEqualStrings("Sign in to GitHub.", state.picker.err_message.?);
    try testing.expect(errorNeedsSettings(state.picker.err_code));

    // An older daemon answers with the bare method name; show the reason.
    const unknown = state.beginList();
    var old_daemon: Result = .{};
    defer old_daemon.deinit();
    old_daemon.setError("method_not_found", "issue.list");
    try testing.expectEqual(ListOutcome.failed, state.applyList(unknown, "", &old_daemon));
    try testing.expectEqualStrings(daemon_features.UPDATE_NEEDED_REASON, state.picker.err_message.?);

    const search = state.beginList();
    var found: Result = .{ .payload = .{ .list = try testList(2, true) } };
    defer found.deinit();
    try testing.expectEqual(ListOutcome.applied, state.applyList(search, "crash", &found));
    try testing.expect(state.picker.err_message == null);
    try testing.expect(serverAnswersQuery(state.picker.list_query, " crash "));
    try testing.expect(state.picker.truncated());
    try testing.expect(state.growLimit());
    try testing.expectEqual(@as(u32, 100), state.picker.limit);

    // A debounced search superseded while waiting is skipped, not applied.
    var skipped: Result = .{ .payload = .skipped };
    try testing.expectEqual(ListOutcome.ignored, state.applyList(state.picker.generation, "x", &skipped));
}

test "query plans search only after two characters and return to the base list" {
    try testing.expectEqual(QueryPlan.local, planQuery("", "c"));
    try testing.expectEqual(QueryPlan.search, planQuery("", "cr"));
    try testing.expectEqual(QueryPlan.local, planQuery("crash", "crash "));
    try testing.expectEqual(QueryPlan.search, planQuery("crash", "crashes"));
    try testing.expectEqual(QueryPlan.base, planQuery("crash", ""));
    try testing.expectEqual(QueryPlan.base, planQuery("crash", "c"));
}

test "chips load, drop silently for foreign pasted urls, cap at three, and link after acceptance" {
    var state: State = .{};
    defer state.deinit();
    const first = try state.addChip("ws", "t1", "https://github.com/acme/app/issues/1", null, true);
    try testing.expectError(error.Duplicate, state.addChip("ws", "t1", "https://github.com/acme/app/issues/1", null, true));
    const second = try state.addChip("ws", "t1", "#2", null, false);
    const third = try state.addChip("ws", "t1", "acme/app#3", null, false);
    try testing.expectError(error.TooMany, state.addChip("ws", "t1", "#4", null, false));
    // Other chats have their own three.
    _ = try state.addChip("ws", "t2", "#9", null, false);
    try testing.expectEqual(@as(usize, 3), state.chipCount("t1"));

    // A pasted URL for another repository vanishes without a message.
    var foreign: Result = .{};
    defer foreign.deinit();
    foreign.setError(proto.ERR_NOT_WORKSPACE_REPOSITORY, "o/x isn't a remote of this workspace.");
    try testing.expect(state.applyView(first, &foreign) == .dropped);
    try testing.expectEqual(@as(usize, 2), state.chipCount("t1"));

    // A typed reference that fails reports its line.
    var missing: Result = .{};
    defer missing.deinit();
    missing.setError(proto.ERR_ISSUE_NOT_FOUND, "acme/app has no issue or pull request #3.");
    const failed = state.applyView(third, &missing);
    try testing.expectEqualStrings("acme/app has no issue or pull request #3.", failed.failed);

    var loaded: Result = .{ .payload = .{ .view = try testView(testing.allocator, "acme/app", "2", "pull_request", "<github_pull_request v=\"1\">\nX\n</github_pull_request>", 2) } };
    defer loaded.deinit();
    try testing.expect(state.applyView(second, &loaded) == .ready);
    const chip = state.chipAt("t1", 0).?;
    try testing.expectEqual(issue_context.Kind.pull_request, chip.kind());
    try testing.expectEqual(@as(u32, 2), chip.imageLinks());
    var label_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("#2 Title", chip.label(&label_buf));

    // Empty draft: the pull request default line, then the block.
    const composed = (try state.composeFor(testing.allocator, "t1", "  ")).?;
    defer testing.allocator.free(composed);
    try testing.expect(std.mem.startsWith(u8, composed, proto.DEFAULT_PULL_REQUEST_PROMPT ++ "\n\n<github_pull_request"));

    // Sending hides the chip; a failed dispatch brings it back.
    state.markSending("t1");
    try testing.expectEqual(@as(usize, 0), state.chipCount("t1"));
    state.unmarkSending("t1");
    try testing.expectEqual(@as(usize, 1), state.chipCount("t1"));

    // Accepted: one link job per sent chip, chips gone.
    state.markSending("t1");
    state.noteTurnSettled("t1", true);
    try testing.expectEqual(@as(usize, 1), state.link_queue.items.len);
    try testing.expectEqualStrings("t1", state.link_queue.items[0].local_thread_id);
    try testing.expectEqualStrings("2", state.link_queue.items[0].view.value.summary.ref.key);
    try testing.expectEqual(@as(usize, 0), state.chipCount("t1"));
    try testing.expectEqual(@as(usize, 1), state.chipCount("t2"));
}

test "a rejected turn drops sent chips without linking" {
    var state: State = .{};
    defer state.deinit();
    const id = try state.addChip("ws", "t1", "#5", null, false);
    var loaded: Result = .{ .payload = .{ .view = try testView(testing.allocator, "acme/app", "5", "issue", "ctx", 0) } };
    defer loaded.deinit();
    _ = state.applyView(id, &loaded);
    state.markSending("t1");
    state.noteTurnSettled("t1", false);
    try testing.expectEqual(@as(usize, 0), state.link_queue.items.len);
    try testing.expectEqual(@as(usize, 0), state.chips.items.len);
}

test "thread links adopt, replace and clear" {
    var state: State = .{};
    defer state.deinit();
    const refs = [_]IssueRef{.{ .host = "github.com", .repository = "acme/app", .key = "7", .number = 7, .url = "u", .title = "T" }};
    const items = [_]store.ThreadListItem{.{ .workspace_id = "ws", .local_thread_id = "t1", .title = "Chat", .issues = &refs }};
    try testing.expect(state.adoptThreadList(&items));
    try testing.expect(!state.adoptThreadList(&items));
    try testing.expectEqualStrings("7", state.threadIssues("t1")[0].key);
    state.setThreadLinks("t1", &.{});
    try testing.expectEqual(@as(usize, 0), state.threadIssues("t1").len);
}

test "paste detection, slash references and row text" {
    try testing.expectEqualStrings("https://github.com/acme/app/issues/12", pastedIssueUrl("  https://github.com/acme/app/issues/12\n").?);
    try testing.expect(pastedIssueUrl("see https://github.com/acme/app/issues/12") == null);
    try testing.expect(pastedIssueUrl("https://example.com/a/b/issues/1") == null);

    try testing.expectEqualStrings("123", issueCommandReference("/issue 123").?);
    try testing.expectEqualStrings("acme/app#4", issueCommandReference("  /issue   acme/app#4 ").?);
    try testing.expectEqualStrings("", issueCommandReference("/issue").?);
    try testing.expect(issueCommandReference("/issues 1") == null);
    try testing.expect(issueCommandReference("fix /issue 1") == null);

    const now = parseIsoSeconds("2026-11-22T10:00:00Z").?;
    try testing.expectEqual(@as(i64, 1795341600), now);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("2d", shortAge(&buf, "2026-11-20T10:00:00Z", now));
    const summary: IssueSummary = .{ .ref = .{ .host = "github.com", .repository = "a/b", .key = "1", .url = "" }, .state = "open", .assignees = &.{"bob"}, .updated_at = "2026-11-20T10:00:00Z" };
    try testing.expectEqualStrings("assigned @bob \u{00B7} 2d", rowMeta(&buf, summary, now));
    try testing.expectEqualStrings("Updated 3 min ago", updatedLabel(&buf, 1_000, 181_000));
    var id_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a/b#1", issueIdentity(&id_buf, summary.ref));
}

test "composer chip focus steps between chips and back to the composer" {
    try testing.expectEqual(@as(?usize, 1), chipFocusAfter(.next, 0, 3));
    try testing.expectEqual(@as(?usize, null), chipFocusAfter(.next, 2, 3));
    try testing.expectEqual(@as(?usize, null), chipFocusAfter(.previous, 0, 3));
    try testing.expectEqual(@as(?usize, 0), chipFocusAfter(.previous, 1, 3));
    // Removing keeps the slot, steps back from the end, leaves when empty.
    try testing.expectEqual(@as(?usize, 1), chipFocusAfter(.remove, 1, 3));
    try testing.expectEqual(@as(?usize, 1), chipFocusAfter(.remove, 2, 3));
    try testing.expectEqual(@as(?usize, null), chipFocusAfter(.remove, 0, 1));
    try testing.expectEqual(@as(?usize, null), chipFocusAfter(.leave, 1, 3));

    var state: State = .{};
    defer state.deinit();
    const a = try state.addChip("ws", "t1", "#1", null, false);
    const b = try state.addChip("ws", "t1", "#2", null, false);
    try testing.expectEqual(@as(?usize, 1), state.chipOrdinal("t1", b));
    state.chip_focus = a;
    try testing.expect(state.removeChip(a));
    try testing.expect(state.chip_focus == null);
}
