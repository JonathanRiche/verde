//! Companions v2 R10: what exactly a companion's self-change chip changed.
//!
//! A chip's tool row carries `change_id` in its result (R10 daemon); older
//! rows only have their tool call id. This module fetches the recorded change
//! (`companion.change.get`, else `companion.change.for_tool`) on a worker
//! thread, caches it by key, and turns it into display lines: `+` added,
//! `−` removed, context, gaps and notes. A daemon without the methods, or a
//! tool call with no recorded row, reads as "legacy": the honest "details
//! weren't recorded" text plus the call's own input as "Requested change".

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const companion_rules = @import("companion_rules.zig");

const log = std.log.scoped(.companion_changes);

pub const METHOD_GET = "companion.change.get";
pub const METHOD_FOR_TOOL = "companion.change.for_tool";

pub const LEGACY_TEXT = "Details weren't recorded for this change (it happened before Verde kept change history).";
pub const REDACTED_TEXT = "This was later forgotten, so its details are no longer shown.";
pub const EXPIRED_TEXT = "This change is too old; its details are no longer kept.";

const MAX_ENTRIES: usize = 24;
const MAX_JOBS: usize = 4;
const KEY_CAP: usize = 96;
/// Requested-change text taken from a legacy tool call's input.
const MAX_REQUESTED_BYTES: usize = 4096;

pub const Status = enum { loading, ready, redacted, expired, legacy, failed };

pub const LineKind = enum { add, remove, context, gap, note };

pub const Line = struct { kind: LineKind, text: []const u8 };

/// A loaded change, ready to draw. Slices live in the entry's arena.
pub const Detail = struct {
    status: Status = .loading,
    /// Daemon summary ("Added 3 lines to SOUL.md"); empty when unknown.
    summary: []const u8 = "",
    file: []const u8 = "",
    created_at_ms: i64 = 0,
    /// Field change still waiting for the user's approval.
    pending: bool = false,
    truncated: bool = false,
    lines: []const Line = &.{},
    /// Error code for `failed` (empty for a transport failure).
    error_code: []const u8 = "",
};

/// What a chip asks for: the recorded change id, or its tool call.
pub const Request = struct {
    companion_id: []const u8,
    change_id: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    tool_call_id: []const u8 = "",
};

// ---- tool row parsing ------------------------------------------------------------

/// The `chg_<hex>` id in a tool row's result, plain or inside an MCP
/// `content[].text` string (escaped quotes); null for legacy rows.
pub fn extractChangeId(body: []const u8) ?[]const u8 {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, body, search, "change_id")) |found| {
        search = found + "change_id".len;
        // Only quotes, backslashes, spaces and one colon may sit between the key and the value.
        var index = search;
        var colon = false;
        while (index < body.len and index < search + 12) : (index += 1) {
            switch (body[index]) {
                '"', '\\', ' ', '\t' => {},
                ':' => {
                    if (colon) break;
                    colon = true;
                },
                else => break,
            }
        }
        if (!colon or !std.mem.startsWith(u8, body[index..], "chg_")) continue;
        var end = index + 4;
        while (end < body.len and (std.ascii.isAlphanumeric(body[end]) or body[end] == '_')) end += 1;
        if (end - index > 4 and end - index <= 64) return body[index..end];
    }
    return null;
}

/// Cache key for a request: the change id, else "tool:<call id>"; null when
/// there is nothing to look up (the change is legacy).
pub fn keyFor(request: Request, buf: *[KEY_CAP]u8) ?[]const u8 {
    if (request.change_id.len > 0) return std.fmt.bufPrint(buf, "{s}", .{request.change_id}) catch null;
    if (request.tool_call_id.len > 0) return std.fmt.bufPrint(buf, "tool:{s}", .{request.tool_call_id}) catch null;
    return null;
}

/// Error codes that mean "show the legacy text" for this lookup.
pub fn errorStatus(code: []const u8, by_tool: bool) Status {
    if (companion_rules.isUnsupportedCode(code)) return .legacy;
    if (std.mem.eql(u8, code, "not_found")) return if (by_tool) .legacy else .expired;
    return .failed;
}

/// "Requested change" for a legacy row: the tool call input's own fields
/// (never a reconstructed diff). Empty for `forget`, whose input would show
/// what was forgotten.
pub fn requestedChangeAlloc(allocator: std.mem.Allocator, tool_is_forget: bool, body: []const u8) ![]const u8 {
    if (tool_is_forget) return "";
    const first_line = std.mem.sliceTo(body, '\n');
    const trimmed = std.mem.trim(u8, first_line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] != '{') return "";
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return "";
    defer parsed.deinit();
    if (parsed.value != .object) return "";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (isPlumbingField(name)) continue;
        const value = entry.value_ptr.*;
        switch (value) {
            .string => |s| {
                if (s.len == 0) continue;
                if (out.items.len > 0) try out.append(allocator, '\n');
                // Text bodies (append/replace/text) read best without a label.
                if (!isTextField(name)) try out.print(allocator, "{s}: ", .{name});
                try out.appendSlice(allocator, s);
            },
            .bool => |b| {
                if (out.items.len > 0) try out.append(allocator, '\n');
                try out.print(allocator, "{s}: {s}", .{ name, if (b) "on" else "off" });
            },
            .integer => |n| {
                if (out.items.len > 0) try out.append(allocator, '\n');
                try out.print(allocator, "{s}: {d}", .{ name, n });
            },
            .array => |items| {
                if (out.items.len > 0) try out.append(allocator, '\n');
                try out.print(allocator, "{s}: ", .{name});
                for (items.items, 0..) |item, index| {
                    if (index > 0) try out.appendSlice(allocator, ", ");
                    if (item == .string) try out.appendSlice(allocator, item.string);
                }
            },
            else => {},
        }
        if (out.items.len >= MAX_REQUESTED_BYTES) break;
    }
    if (out.items.len > MAX_REQUESTED_BYTES) {
        var cut = MAX_REQUESTED_BYTES;
        while (cut > 0 and out.items[cut] & 0xC0 == 0x80) cut -= 1;
        out.shrinkRetainingCapacity(cut);
        try out.appendSlice(allocator, "…");
    }
    return try out.toOwnedSlice(allocator);
}

fn isPlumbingField(name: []const u8) bool {
    for ([_][]const u8{ "caller_token", "companion_id", "id", "workspace_id", "thread_id", "source_message_id", "request_id" }) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

fn isTextField(name: []const u8) bool {
    for ([_][]const u8{ "append", "replace", "content", "text", "body" }) |field| {
        if (std.mem.eql(u8, name, field)) return true;
    }
    return false;
}

// ---- change JSON -> lines --------------------------------------------------------

/// Builds the display model from a `companion.change.*` result
/// (`{change:{…}}`, or the bare change object).
pub fn parseChangeAlloc(allocator: std.mem.Allocator, json: []const u8) !Detail {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{ .allocate = .alloc_always });
    if (parsed != .object) return error.InvalidChange;
    const change = if (parsed.object.get("change")) |inner| inner else parsed;
    if (change != .object) return error.InvalidChange;
    const object = change.object;
    var detail: Detail = .{ .status = .ready };
    detail.summary = try allocator.dupe(u8, stringField(object, "summary"));
    if (object.get("created_at_ms")) |value| {
        if (value == .integer) detail.created_at_ms = value.integer;
    }
    const unavailable = stringField(object, "unavailable");
    if (unavailable.len > 0) {
        detail.status = if (std.mem.eql(u8, unavailable, "redacted")) .redacted else .expired;
        return detail;
    }
    const body = object.get("detail") orelse return detail;
    if (body != .object) return detail;
    detail.file = try allocator.dupe(u8, stringField(body.object, "file"));
    if (body.object.get("truncated")) |value| detail.truncated = value == .bool and value.bool;
    detail.pending = std.mem.eql(u8, stringField(body.object, "state"), "pending");
    var lines: std.ArrayList(Line) = .empty;
    if (body.object.get("hunks")) |hunks| if (hunks == .array) {
        for (hunks.array.items) |hunk| {
            if (hunk != .object) continue;
            const kind = stringField(hunk.object, "kind");
            const text = stringField(hunk.object, "text");
            const gap = if (hunk.object.get("gap")) |value| value == .bool and value.bool else false;
            const line_kind: LineKind = if (gap) .gap else if (std.mem.eql(u8, kind, "add")) .add else if (std.mem.eql(u8, kind, "remove")) .remove else .context;
            try lines.append(allocator, .{ .kind = line_kind, .text = try allocator.dupe(u8, if (gap) "⋯" else text) });
        }
    };
    if (body.object.get("fields")) |fields| if (fields == .array) {
        for (fields.array.items) |field| {
            if (field != .object) continue;
            const name = stringField(field.object, "name");
            // A replaced field reads as a −/+ pair.
            if (fieldValue(allocator, field.object, "before")) |before| {
                try lines.append(allocator, .{ .kind = .remove, .text = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ name, before }) });
            }
            if (fieldValue(allocator, field.object, "after")) |after| {
                try lines.append(allocator, .{ .kind = .add, .text = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ name, after }) });
            }
        }
    };
    if (detail.pending) try lines.append(allocator, .{ .kind = .note, .text = "Waiting for your approval." });
    if (detail.truncated) try lines.append(allocator, .{ .kind = .note, .text = "This change was long; only its first part was kept." });
    if (lines.items.len == 0) try lines.append(allocator, .{ .kind = .note, .text = "No lines changed." });
    detail.lines = try lines.toOwnedSlice(allocator);
    return detail;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// A field's before/after as text (strings as is, flags "on"/"off").
fn fieldValue(allocator: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        .bool => |b| if (b) "on" else "off",
        .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}) catch null,
        .null => null,
        else => null,
    };
}

/// "just now", "5 min ago", "3 h ago", "2 days ago".
pub fn relativeTime(buf: []u8, at_ms: i64, now_ms: i64) []const u8 {
    if (at_ms <= 0) return "";
    const seconds = @divTrunc(@max(now_ms - at_ms, 0), std.time.ms_per_s);
    if (seconds < 60) return "just now";
    if (seconds < 3600) return std.fmt.bufPrint(buf, "{d} min ago", .{@divTrunc(seconds, 60)}) catch "";
    if (seconds < 86_400) return std.fmt.bufPrint(buf, "{d} h ago", .{@divTrunc(seconds, 3600)}) catch "";
    const days = @divTrunc(seconds, 86_400);
    return std.fmt.bufPrint(buf, "{d} day{s} ago", .{ days, if (days == 1) "" else "s" }) catch "";
}

/// The whole detail as plain text (the Copy button): `+ `/`− ` prefixes.
pub fn plainTextAlloc(allocator: std.mem.Allocator, detail: *const Detail) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (detail.summary.len > 0) try out.print(allocator, "{s}\n", .{detail.summary});
    for (detail.lines) |line| {
        try out.appendSlice(allocator, prefix(line.kind));
        try out.appendSlice(allocator, line.text);
        try out.append(allocator, '\n');
    }
    return try out.toOwnedSlice(allocator);
}

pub fn prefix(kind: LineKind) []const u8 {
    return switch (kind) {
        .add => "+ ",
        .remove => "− ",
        .context => "  ",
        .gap, .note => "",
    };
}

// ---- cache + requests ------------------------------------------------------------

pub const Entry = struct {
    key: [KEY_CAP]u8 = undefined,
    key_len: usize = 0,
    arena: std.heap.ArenaAllocator,
    detail: Detail = .{},
    /// Last use (eviction order).
    stamp: u64 = 0,
    /// Reloading a shown change (a later forget may have redacted it).
    refreshing: bool = false,

    pub fn keySlice(self: *const Entry) []const u8 {
        return self.key[0..self.key_len];
    }
};

const Job = struct {
    key: [KEY_CAP]u8 = undefined,
    key_len: usize = 0,
    by_tool: bool,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    method: []const u8,
    params_json: []u8,
    result_json: ?[]u8 = null,
    error_code: [40]u8 = undefined,
    error_len: usize = 0,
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

pub const Captured = struct {
    method: []const u8,
    params: [512]u8 = undefined,
    params_len: usize = 0,

    pub fn paramsJson(self: *const Captured) []const u8 {
        return self.params[0..self.params_len];
    }
};

const Session = struct {
    entries: [MAX_ENTRIES]?*Entry = [_]?*Entry{null} ** MAX_ENTRIES,
    jobs: [MAX_JOBS]?*Job = [_]?*Job{null} ** MAX_JOBS,
    stamp: u64 = 0,
    capture: bool = false,
    captured: [8]Captured = undefined,
    captured_count: usize = 0,
};

var session: Session = .{};

/// Drops every cached change and in-flight request (tests, shutdown).
pub fn reset() void {
    for (&session.jobs) |*slot| if (slot.*) |job| {
        job.destroy();
        slot.* = null;
    };
    for (&session.entries) |*slot| if (slot.*) |entry| {
        entry.arena.deinit();
        std.heap.page_allocator.destroy(entry);
        slot.* = null;
    };
    session = .{};
}

pub fn captureRequests(enabled: bool) void {
    session.capture = enabled;
    session.captured_count = 0;
}

pub fn capturedRequests() []const Captured {
    return session.captured[0..session.captured_count];
}

/// The cached change for `key`, if any.
pub fn get(key: []const u8) ?*const Entry {
    for (session.entries) |slot| if (slot) |entry| if (std.mem.eql(u8, entry.keySlice(), key)) return entry;
    return null;
}

/// Starts loading a chip's change. A cached one stays shown while it is
/// fetched again (a later forget may have redacted it); failed ones retry
/// only through `retry`. Returns the cache key, or null for a legacy chip
/// that has nothing to look up.
pub fn load(pref_path: []const u8, request: Request, key_buf: *[KEY_CAP]u8) ?[]const u8 {
    const key = keyFor(request, key_buf) orelse return null;
    if (get(key)) |entry| {
        switch (entry.detail.status) {
            .loading, .failed => return key,
            else => if (entry.refreshing) return key,
        }
        start(pref_path, request, key, true);
        return key;
    }
    start(pref_path, request, key, false);
    return key;
}

/// Loads a failed change again.
pub fn retry(pref_path: []const u8, request: Request, key_buf: *[KEY_CAP]u8) void {
    const key = keyFor(request, key_buf) orelse return;
    if (get(key)) |entry| if (entry.detail.status != .failed) return;
    start(pref_path, request, key, false);
}

fn start(pref_path: []const u8, request: Request, key: []const u8, keep: bool) void {
    const entry = entryFor(key) orelse return;
    if (keep) {
        entry.refreshing = true;
    } else {
        _ = entry.arena.reset(.retain_capacity);
        entry.detail = .{ .status = .loading };
    }
    const by_tool = request.change_id.len == 0;
    const page = std.heap.page_allocator;
    const params = (if (by_tool)
        std.json.Stringify.valueAlloc(page, .{ .companion_id = request.companion_id, .workspace_id = request.workspace_id, .thread_id = request.thread_id, .tool_call_id = request.tool_call_id }, .{})
    else
        std.json.Stringify.valueAlloc(page, .{ .companion_id = request.companion_id, .change_id = request.change_id }, .{})) catch {
        failStart(entry, "");
        return;
    };
    defer page.free(params);
    const method = if (by_tool) METHOD_FOR_TOOL else METHOD_GET;
    if (session.capture) {
        if (session.captured_count == session.captured.len) return;
        var captured: Captured = .{ .method = method };
        const len = @min(params.len, captured.params.len);
        @memcpy(captured.params[0..len], params[0..len]);
        captured.params_len = len;
        session.captured[session.captured_count] = captured;
        session.captured_count += 1;
        return;
    }
    const slot = for (&session.jobs) |*candidate| {
        if (candidate.* == null) break candidate;
    } else {
        failStart(entry, "busy");
        return;
    };
    const job = page.create(Job) catch {
        failStart(entry, "");
        return;
    };
    job.* = .{ .by_tool = by_tool, .method = method, .pref_path = undefined, .params_json = undefined };
    @memcpy(job.key[0..key.len], key);
    job.key_len = key.len;
    job.pref_path = page.dupe(u8, pref_path) catch {
        page.destroy(job);
        failStart(entry, "");
        return;
    };
    job.params_json = page.dupe(u8, params) catch {
        page.free(job.pref_path);
        page.destroy(job);
        failStart(entry, "");
        return;
    };
    job.worker = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.worker = null;
        job.failed = true;
        job.done.store(true, .release);
        slot.* = job;
        return;
    };
    slot.* = job;
}

/// A refresh that could not start keeps the shown change.
fn failStart(entry: *Entry, code: []const u8) void {
    if (entry.refreshing) {
        entry.refreshing = false;
        return;
    }
    entry.detail = .{ .status = .failed, .error_code = code };
}

/// A free (or least recently used, not loading) entry for `key`.
fn entryFor(key: []const u8) ?*Entry {
    session.stamp += 1;
    if (key.len > KEY_CAP) return null;
    for (session.entries) |slot| if (slot) |entry| if (std.mem.eql(u8, entry.keySlice(), key)) {
        entry.stamp = session.stamp;
        return entry;
    };
    var victim: ?*?*Entry = null;
    for (&session.entries) |*slot| {
        const entry = slot.* orelse {
            victim = slot;
            break;
        };
        if (entry.detail.status == .loading or entry.refreshing) continue;
        if (victim == null or victim.?.*.?.stamp > entry.stamp) victim = slot;
    }
    const target = victim orelse return null;
    const entry = target.* orelse blk: {
        const created = std.heap.page_allocator.create(Entry) catch return null;
        created.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
        target.* = created;
        break :blk created;
    };
    _ = entry.arena.reset(.retain_capacity);
    @memcpy(entry.key[0..key.len], key);
    entry.key_len = key.len;
    entry.detail = .{ .status = .loading };
    entry.refreshing = false;
    entry.stamp = session.stamp;
    return entry;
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
    var parsed = client.call(job.method, params) catch |err| {
        log.debug("{s} failed: {s}", .{ job.method, @errorName(err) });
        job.failed = true;
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        const code = if (err.code.len > 0) err.code else "error";
        const len = @min(code.len, job.error_code.len);
        @memcpy(job.error_code[0..len], code[0..len]);
        job.error_len = len;
        return;
    }
    const result = parsed.response.result orelse {
        job.failed = true;
        return;
    };
    job.result_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, result, .{}) catch null;
    if (job.result_json == null) job.failed = true;
}

/// Collects finished lookups; true when a cached change changed (redraw).
pub fn poll() bool {
    var changed = false;
    for (&session.jobs) |*slot| {
        const job = slot.* orelse continue;
        if (!job.done.load(.acquire)) continue;
        slot.* = null;
        defer job.destroy();
        complete(job.key[0..job.key_len], job.by_tool, job.result_json, job.error_code[0..job.error_len], job.failed);
        changed = true;
    }
    return changed;
}

/// Stores a finished lookup (also used by tests in place of the daemon).
pub fn complete(key: []const u8, by_tool: bool, result_json: ?[]const u8, error_code: []const u8, transport_failed: bool) void {
    const entry = entryFor(key) orelse return;
    if (entry.refreshing) {
        entry.refreshing = false;
        // A failed refresh keeps what was shown.
        if (transport_failed or (error_code.len > 0 and errorStatus(error_code, by_tool) == .failed)) return;
    }
    _ = entry.arena.reset(.retain_capacity);
    const allocator = entry.arena.allocator();
    if (error_code.len > 0) {
        entry.detail = .{ .status = errorStatus(error_code, by_tool), .error_code = allocator.dupe(u8, error_code) catch "" };
        return;
    }
    const json = result_json orelse {
        entry.detail = .{ .status = if (transport_failed) .failed else .legacy };
        return;
    };
    entry.detail = parseChangeAlloc(allocator, json) catch .{ .status = .failed, .error_code = "invalid_change" };
}

// ---- tests --------------------------------------------------------------------

const testing = std.testing;

test "companion change id is read from plain and MCP-wrapped tool results" {
    try testing.expectEqualStrings("chg_0123456789abcdef", extractChangeId("{\"append\":\"calm\"}\n{\"companion_id\":\"cmp_j\",\"file\":\"SOUL.md\",\"change_id\":\"chg_0123456789abcdef\"}").?);
    try testing.expectEqualStrings("chg_00ff", extractChangeId("{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"change_id\\\": \\\"chg_00ff\\\"}\"}]}").?);
    try testing.expect(extractChangeId("{\"append\":\"mentions change_id in prose\"}\n{\"memory_id\":\"a1\"}") == null);
    var buf: [KEY_CAP]u8 = undefined;
    try testing.expectEqualStrings("tool:call_7", keyFor(.{ .companion_id = "cmp", .tool_call_id = "call_7" }, &buf).?);
    try testing.expect(keyFor(.{ .companion_id = "cmp" }, &buf) == null);
}

test "companion change append and replace build +/− lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const detail = try parseChangeAlloc(arena.allocator(),
        \\{"change":{"id":"chg_1","tool":"update_soul","target":"soul","op":"replace","created_at_ms":1000,"summary":"Changed 1 line in SOUL.md",
        \\"detail":{"file":"SOUL.md","before_bytes":10,"after_bytes":12,"truncated":false,"hunks":[
        \\{"kind":"context","text":"# Soul"},{"kind":"remove","text":"formal"},{"kind":"add","text":"casual teammate"},{"kind":"context","text":"…","gap":true}]}}}
    );
    try testing.expectEqual(Status.ready, detail.status);
    try testing.expectEqualStrings("Changed 1 line in SOUL.md", detail.summary);
    try testing.expectEqualStrings("SOUL.md", detail.file);
    try testing.expectEqual(@as(usize, 4), detail.lines.len);
    try testing.expectEqual(LineKind.remove, detail.lines[1].kind);
    try testing.expectEqual(LineKind.add, detail.lines[2].kind);
    try testing.expectEqual(LineKind.gap, detail.lines[3].kind);
    const text = try plainTextAlloc(testing.allocator, &detail);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Changed 1 line in SOUL.md\n  # Soul\n− formal\n+ casual teammate\n⋯\n", text);
}

test "companion change fields, pending and truncated notes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const detail = try parseChangeAlloc(arena.allocator(),
        \\{"change":{"id":"chg_2","tool":"set_autonomy","target":"autonomy","op":"update","created_at_ms":5,"summary":"Changed autonomy",
        \\"detail":{"state":"pending","fields":[{"name":"autonomy","before":"steady","after":"careful"},{"name":"routines_freely","after":"on"}]}}}
    );
    try testing.expectEqual(@as(usize, 4), detail.lines.len);
    try testing.expectEqualStrings("autonomy: steady", detail.lines[0].text);
    try testing.expectEqual(LineKind.remove, detail.lines[0].kind);
    try testing.expectEqualStrings("autonomy: careful", detail.lines[1].text);
    try testing.expectEqual(LineKind.add, detail.lines[2].kind);
    try testing.expectEqual(LineKind.note, detail.lines[3].kind);
}

test "companion change redacted, expired, legacy and unsupported states" {
    defer reset();
    complete("chg_r", false, "{\"change\":{\"id\":\"chg_r\",\"created_at_ms\":1,\"unavailable\":\"redacted\",\"summary\":\"Remembered\"}}", "", false);
    try testing.expectEqual(Status.redacted, get("chg_r").?.detail.status);
    try testing.expectEqual(@as(usize, 0), get("chg_r").?.detail.lines.len);
    complete("chg_x", false, null, "not_found", false);
    try testing.expectEqual(Status.expired, get("chg_x").?.detail.status);
    complete("tool:c1", true, null, "not_found", false);
    try testing.expectEqual(Status.legacy, get("tool:c1").?.detail.status);
    complete("tool:c2", true, null, "method_not_found", false);
    try testing.expectEqual(Status.legacy, get("tool:c2").?.detail.status);
    complete("chg_f", false, null, "", true);
    try testing.expectEqual(Status.failed, get("chg_f").?.detail.status);
    complete("chg_i", false, null, "internal", false);
    try testing.expectEqual(Status.failed, get("chg_i").?.detail.status);
}

test "companion change load sends get by id, else for_tool, and caches" {
    defer reset();
    captureRequests(true);
    var buf: [KEY_CAP]u8 = undefined;
    _ = load("/tmp", .{ .companion_id = "cmp_j", .change_id = "chg_1" }, &buf);
    _ = load("/tmp", .{ .companion_id = "cmp_j", .change_id = "chg_1" }, &buf);
    _ = load("/tmp", .{ .companion_id = "cmp_j", .workspace_id = "verde-companions", .thread_id = "thr", .tool_call_id = "call_9" }, &buf);
    try testing.expect(load("/tmp", .{ .companion_id = "cmp_j" }, &buf) == null);
    const captured = capturedRequests();
    try testing.expectEqual(@as(usize, 2), captured.len);
    try testing.expectEqualStrings(METHOD_GET, captured[0].method);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_j\",\"change_id\":\"chg_1\"}", captured[0].paramsJson());
    try testing.expectEqualStrings(METHOD_FOR_TOOL, captured[1].method);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_j\",\"workspace_id\":\"verde-companions\",\"thread_id\":\"thr\",\"tool_call_id\":\"call_9\"}", captured[1].paramsJson());
    try testing.expectEqual(Status.loading, get("chg_1").?.detail.status);
    // Opening a loaded change again fetches it again but keeps it shown; a redaction replaces it.
    complete("chg_1", false, "{\"change\":{\"id\":\"chg_1\",\"summary\":\"Added 1 line\",\"detail\":{\"hunks\":[{\"kind\":\"add\",\"text\":\"x\"}]}}}", "", false);
    _ = load("/tmp", .{ .companion_id = "cmp_j", .change_id = "chg_1" }, &buf);
    try testing.expectEqual(@as(usize, 3), capturedRequests().len);
    try testing.expectEqual(Status.ready, get("chg_1").?.detail.status);
    try testing.expect(get("chg_1").?.refreshing);
    complete("chg_1", false, null, "", true);
    try testing.expectEqual(Status.ready, get("chg_1").?.detail.status);
    _ = load("/tmp", .{ .companion_id = "cmp_j", .change_id = "chg_1" }, &buf);
    complete("chg_1", false, "{\"change\":{\"id\":\"chg_1\",\"unavailable\":\"redacted\"}}", "", false);
    try testing.expectEqual(Status.redacted, get("chg_1").?.detail.status);
}

test "companion change legacy requested change reads the call input, never for forget" {
    const requested = try requestedChangeAlloc(testing.allocator, false, "{\"caller_token\":\"t\",\"append\":\"Talk like a teammate\"}\n{\"companion_id\":\"cmp\"}");
    defer testing.allocator.free(requested);
    try testing.expectEqualStrings("Talk like a teammate", requested);
    const fields = try requestedChangeAlloc(testing.allocator, false, "{\"autonomy\":\"careful\",\"routines_freely\":true}");
    defer testing.allocator.free(fields);
    try testing.expectEqualStrings("autonomy: careful\nroutines_freely: on", fields);
    try testing.expectEqualStrings("", try requestedChangeAlloc(testing.allocator, true, "{\"query\":\"secret\"}"));
    try testing.expectEqualStrings("", try requestedChangeAlloc(testing.allocator, false, "update_soul"));
}

test "companion change relative time" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("just now", relativeTime(&buf, 1_000, 30_000));
    try testing.expectEqualStrings("5 min ago", relativeTime(&buf, 1_000, 1_000 + 5 * 60_000));
    try testing.expectEqualStrings("1 day ago", relativeTime(&buf, 1_000, 1_000 + 86_400_000));
}
