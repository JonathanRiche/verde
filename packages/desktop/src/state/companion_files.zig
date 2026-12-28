//! Files and media shared in the active companion's chat, over
//! `companion.file.list`, on the daemon the companion lives on (transport as
//! in `companion_skills`: worker threads here, `RuntimeService` for a paired
//! host).
//!
//! One request runs at a time and one companion + filter is held at a time.
//! The first page replaces the rows, later ones add to them. Answers are read,
//! and paths this machine's daemon may not look at are checked, on the worker.

const std = @import("std");
const headless = @import("headless");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const runtime_service = @import("../runtime/service.zig");
const companion_roster = @import("companion_roster.zig");
const companion_rules = @import("companion_rules.zig");
const companion_skills = @import("companion_skills.zig");
const media_previews = @import("media_previews.zig");
const message_videos = @import("message_videos.zig");

const log = std.log.scoped(.companion_files);
const page_allocator = std.heap.page_allocator;
const attachments = headless.attachment_protocol;

const METHOD = "companion.file.list";
const PAGE_ROWS: usize = 40;
const MAX_ROWS: usize = 1000;

pub const Target = companion_skills.Target;
pub const Context = companion_skills.Context;
pub const Filter = enum { all, companion, user };
pub const Kind = enum { path, image, attachment };
pub const SharedBy = enum { companion, user, other };

/// A row of the list. Slices live until a first page lands.
pub const File = struct {
    key: []const u8,
    kind: Kind,
    name: []const u8,
    mime: []const u8,
    size: ?u64,
    shared_by: SharedBy,
    sender_name: []const u8,
    shared_at_ms: ?i64,
    earlier: bool,
    missing: bool,
    /// What can be previewed; null shows a file icon.
    media: ?media_previews.Kind,
    /// What the chat opens: a path, an image reference (`ChatImageAttachment.path`)
    /// or a stored attachment's id. Empty when the daemon names none.
    source: [:0]const u8,
};

/// A read answer; `code` is set, or there is no answer, when it is no page.
const Page = struct {
    arena: std.heap.ArenaAllocator,
    ok: bool = false,
    code: []const u8 = "",
    files: []const File = &.{},
    next_cursor: []const u8 = "",
};

const Job = struct {
    done: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    params_json: []u8,
    page: ?Page = null,

    fn destroy(self: *Job) void {
        if (self.worker) |worker| worker.join();
        if (self.page) |page| page.arena.deinit();
        page_allocator.free(self.pref_path);
        page_allocator.free(self.params_json);
        page_allocator.destroy(self);
    }
};

const Flight = struct {
    target: Target,
    filter: Filter,
    more: bool,
    via: union(enum) { local: *Job, remote: runtime_service.RpcTicket, captured },
};

const Session = struct {
    target: Target = .{},
    filter: Filter = .all,
    active: bool = false,
    unsupported: bool = false,
    arena: std.heap.ArenaAllocator = .init(page_allocator),
    rows: std.ArrayList(File) = .empty,
    /// Empty when there is no further page.
    cursor: []const u8 = "",
    loaded: bool = false,
    want: enum { nothing, first, more } = .nothing,
    failure: []const u8 = "",
    /// The failure was a later page's, so it belongs at the end of the list.
    failed_more: bool = false,
    flight: ?Flight = null,
    /// Tests: requests are kept here instead of sent; `deliver` answers.
    capture: bool = false,
    captured: ?[]u8 = null,
};

var session: Session = .{};

pub fn reset() void {
    if (session.flight) |flight| if (flight.via == .local) flight.via.local.destroy();
    if (session.captured) |json| page_allocator.free(json);
    session.arena.deinit();
    session = .{};
}

pub fn captureRequests() void {
    session.capture = true;
}

pub fn lastRequest() ?[]const u8 {
    return session.captured;
}

// ---- reads -----------------------------------------------------------------------------

pub fn files() []const File {
    return session.rows.items;
}

pub fn target() *const Target {
    return &session.target;
}

pub fn loaded() bool {
    return session.loaded;
}

pub fn hasMore() bool {
    return session.cursor.len > 0;
}

pub fn failure() []const u8 {
    return session.failure;
}

pub fn failedMore() bool {
    return session.failed_more;
}

/// False when the companion's own daemon is too old for the list.
pub fn supported() bool {
    if (session.unsupported) return false;
    return !session.target.host.isEmpty() or daemon_features.current().allows(.companion_files);
}

// ---- requests --------------------------------------------------------------------------

/// Reads the first page again; the rows stay until it lands.
pub fn requestRefresh() void {
    session.want = .first;
    session.unsupported = false;
}

/// The end of the list was reached. A failed page waits for `retry`.
pub fn requestMore() void {
    if (session.want == .nothing and session.flight == null and session.cursor.len > 0 and session.failure.len == 0) session.want = .more;
}

pub fn retry() void {
    session.want = if (session.failed_more and session.cursor.len > 0) .more else .first;
    session.failure = "";
}

/// Once per frame: collects a finished request, follows the companion and the
/// filter, then starts the next request. True when anything shown changed.
pub fn tick(context: Context, wanted: Target, filter: Filter, active: bool) bool {
    var changed = collect(context);
    if (!session.target.eql(&wanted) or session.filter != filter) {
        clearRows();
        session.failure = "";
        session.target = wanted;
        session.filter = filter;
        requestRefresh();
        changed = true;
    }
    if (active and !session.active) requestRefresh();
    session.active = active;
    if (!active or session.want == .nothing or session.flight != null or wanted.isEmpty() or !supported()) return changed;
    const more = session.want == .more;
    const params = std.json.Stringify.valueAlloc(page_allocator, .{
        .id = wanted.companion.slice(),
        .shared_by = @as(?[]const u8, if (filter == .all) null else @tagName(filter)),
        .limit = PAGE_ROWS,
        .cursor = @as(?[]const u8, if (more) session.cursor else null),
    }, .{ .emit_null_optional_fields = false }) catch return changed;
    defer page_allocator.free(params);
    const via = start(context, &wanted, params) catch |err| {
        if (err == error.Busy) return changed;
        session.want = .nothing;
        fail("offline", more);
        return true;
    };
    session.want = .nothing;
    session.flight = .{ .target = wanted, .filter = filter, .more = more, .via = via };
    return changed;
}

fn clearRows() void {
    _ = session.arena.reset(.free_all);
    session.rows = .empty;
    session.cursor = "";
    session.loaded = false;
}

fn start(context: Context, wanted: *const Target, params_json: []const u8) error{ Busy, Offline }!@FieldType(Flight, "via") {
    if (session.capture) {
        if (session.captured) |json| page_allocator.free(json);
        session.captured = page_allocator.dupe(u8, params_json) catch null;
        return .captured;
    }
    if (wanted.host.isEmpty()) return .{ .local = spawn(context.pref_path, params_json) catch return error.Busy };
    const service = context.service orelse return error.Offline;
    const parsed = std.json.parseFromSlice(std.json.Value, page_allocator, params_json, .{}) catch return error.Busy;
    defer parsed.deinit();
    return .{
        .remote = service.beginRpc(wanted.host.slice(), METHOD, parsed.value) catch |err| switch (err) {
            // The host's one request slot is shared with chat and roster reads.
            error.RuntimeRpcBusy, error.RuntimeRpcResultPending => return error.Busy,
            else => return error.Offline,
        },
    };
}

// ---- answers ---------------------------------------------------------------------------

fn collect(context: Context) bool {
    const flight = session.flight orelse return false;
    switch (flight.via) {
        .captured => return false,
        .local => |job| {
            if (!job.done.load(.acquire)) return false;
            finish(&flight, if (job.page) |*page| page else null);
            job.destroy();
        },
        .remote => |ticket| {
            const service = context.service orelse {
                finish(&flight, null);
                return true;
            };
            var result = (service.takeRpcResult(ticket) catch {
                finish(&flight, null);
                return true;
            }) orelse return false;
            defer result.deinit();
            if (result != .response) {
                finish(&flight, null);
                return true;
            }
            var page = readPage(result.response.json, false);
            defer page.arena.deinit();
            finish(&flight, &page);
        },
    }
    return true;
}

/// Tests: answers the captured request with a result or error envelope.
pub fn deliver(envelope_json: []const u8) void {
    const flight = session.flight orelse return;
    var page = readPage(envelope_json, flight.target.host.isEmpty());
    defer page.arena.deinit();
    finish(&flight, &page);
}

fn finish(flight: *const Flight, answer: ?*const Page) void {
    session.flight = null;
    // The user moved on to another companion or filter meanwhile.
    if (!session.target.eql(&flight.target) or session.filter != flight.filter) return;
    const page = answer orelse return fail("", flight.more);
    if (!page.ok) {
        if (companion_rules.isUnsupportedCode(page.code)) session.unsupported = true else fail(page.code, flight.more);
        return;
    }
    session.failure = "";
    if (!flight.more) clearRows();
    session.loaded = true;
    addPage(page) catch fail("memory", flight.more);
}

fn addPage(page: *const Page) !void {
    const arena = session.arena.allocator();
    for (page.files) |*file| {
        if (session.rows.items.len >= MAX_ROWS) break;
        const known = for (session.rows.items) |*row| {
            if (std.mem.eql(u8, row.key, file.key)) break true;
        } else false;
        if (known) continue;
        var row = file.*;
        row.key = try arena.dupe(u8, file.key);
        row.name = try arena.dupe(u8, file.name);
        row.mime = try arena.dupe(u8, file.mime);
        row.sender_name = try arena.dupe(u8, file.sender_name);
        row.source = try arena.dupeSentinel(u8, file.source, 0);
        try session.rows.append(arena, row);
    }
    session.cursor = if (session.rows.items.len >= MAX_ROWS) "" else try arena.dupe(u8, page.next_cursor);
}

fn fail(code: []const u8, more: bool) void {
    session.failed_more = more;
    session.failure = if (std.mem.eql(u8, code, "offline"))
        "The companion's home device is not connected."
    else if (std.mem.eql(u8, code, "not_found"))
        "That companion no longer exists."
    else if (std.mem.eql(u8, code, "memory"))
        "There is not enough memory to show the files."
    else if (code.len == 0)
        "Could not reach the companion's device."
    else
        "The companion's device could not list its files.";
}

/// `local`: the answer is about this machine's disk. Only then may a path the
/// daemon does not look at be checked here.
fn readPage(json: ?[]const u8, local: bool) Page {
    var page: Page = .{ .arena = .init(page_allocator) };
    fillPage(&page, json orelse return page, local) catch |err| {
        log.debug("{s} answer not read: {s}", .{ METHOD, @errorName(err) });
        page.ok = false;
        page.code = "unreadable";
    };
    return page;
}

fn fillPage(page: *Page, json: []const u8, local: bool) !void {
    const arena = page.arena.allocator();
    const envelope = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    if (envelope != .object) return error.InvalidAnswer;
    if (envelope.object.get("error")) |err| if (err == .object) {
        page.code = string(err.object, "code");
        if (page.code.len == 0) page.code = "error";
        return;
    };
    const result = envelope.object.get("result") orelse return error.InvalidAnswer;
    if (result != .object) return error.InvalidAnswer;
    const list = result.object.get("files") orelse return error.InvalidAnswer;
    if (list != .array) return error.InvalidAnswer;
    var rows: std.ArrayList(File) = .empty;
    for (list.array.items) |item| if (item == .object) {
        if (try readFile(arena, item.object, local)) |file| try rows.append(arena, file);
    };
    page.files = rows.items;
    page.next_cursor = string(result.object, "next_cursor");
    page.ok = true;
}

/// Null for a row that is not shown here.
fn readFile(arena: std.mem.Allocator, object: std.json.ObjectMap, local: bool) !?File {
    const key = string(object, "key");
    const name = string(object, "name");
    const path = string(object, "path");
    const mime = string(object, "mime");
    const state = string(object, "state");
    const kind = std.meta.stringToEnum(Kind, string(object, "kind")) orelse return null;
    if (key.len == 0 or name.len == 0) return null;
    if (std.mem.eql(u8, state, "elsewhere")) {
        if (!local or kind != .path or !isLocalFile(path)) return null;
    }
    const source: []const u8 = switch (kind) {
        .path => path,
        .attachment => string(object, "attachment_id"),
        // Listed under its stored id, or under its path.
        .image => if (path.len > 0)
            path
        else if (std.fs.path.isAbsolute(key))
            key
        else if (attachments.isValidAttachmentId(key))
            try std.fmt.allocPrint(arena, "{s}{s}", .{ attachments.ATTACHMENT_REFERENCE_PREFIX, key })
        else
            "",
    };
    return .{
        .key = key,
        .kind = kind,
        .name = name,
        .mime = mime,
        .size = if (integer(object, "size")) |size| std.math.cast(u64, size) else null,
        .shared_by = std.meta.stringToEnum(SharedBy, string(object, "shared_by")) orelse .other,
        .sender_name = string(object, "sender_name"),
        .shared_at_ms = integer(object, "shared_at_ms"),
        .earlier = if (object.get("earlier")) |value| value == .bool and value.bool else false,
        .missing = std.mem.eql(u8, state, "missing"),
        .media = switch (kind) {
            .path => media_previews.kindForPath(name),
            .image => .image,
            .attachment => if (message_videos.isVideo(name, mime)) .video else null,
        },
        .source = try arena.dupeSentinel(u8, source, 0),
    };
}

fn isLocalFile(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    var threaded = std.Io.Threaded.init(page_allocator, .{});
    defer threaded.deinit();
    const stat = std.Io.Dir.cwd().statFile(threaded.io(), path, .{}) catch return false;
    return stat.kind == .file;
}

fn string(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn integer(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return if (value == .integer) value.integer else null;
}

// ---- worker ----------------------------------------------------------------------------

fn spawn(pref_path: []const u8, params_json: []const u8) !*Job {
    const path = try page_allocator.dupe(u8, pref_path);
    errdefer page_allocator.free(path);
    const params = try page_allocator.dupe(u8, params_json);
    errdefer page_allocator.free(params);
    const job = try page_allocator.create(Job);
    errdefer page_allocator.destroy(job);
    job.* = .{ .pref_path = path, .params_json = params };
    job.worker = try std.Thread.spawn(.{}, workerMain, .{job});
    return job;
}

fn workerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(page_allocator);
    defer arena.deinit();
    const params = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), job.params_json, .{}) catch return;
    const response = daemon_client.requestAlloc(arena.allocator(), job.pref_path, METHOD, params, 1) catch |err| {
        log.debug("{s} failed: {s}", .{ METHOD, @errorName(err) });
        return;
    };
    job.page = readPage(response, true);
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

fn testTarget(host: []const u8, id: []const u8) Target {
    var value: Target = .{};
    value.host.set(host);
    value.companion.set(id);
    return value;
}

fn testTick(wanted: Target, filter: Filter) void {
    _ = tick(.{ .pref_path = "", .service = null, .now_ms = 0 }, wanted, filter, true);
}

fn expectKeys(expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, files().len);
    for (expected, files()) |key, *file| try testing.expectEqualStrings(key, file.key);
}

fn testRow(comptime key: []const u8, comptime state: []const u8) []const u8 {
    return "{\"key\":\"" ++ key ++ "\",\"kind\":\"path\",\"name\":\"x.md\",\"path\":\"" ++ key ++ "\",\"shared_by\":\"companion\",\"state\":\"" ++ state ++ "\"}";
}

test "companion files keep their order across pages, hold each file once, and drop late answers" {
    reset();
    defer reset();
    captureRequests();
    const local = testTarget("", "cmp_a");
    _ = daemon_features.publish(.{ .known = true, .store = true, .companion_files = true });
    defer daemon_features.resetForTesting();
    testTick(local, .all);
    try testing.expectEqualStrings("{\"id\":\"cmp_a\",\"limit\":40}", lastRequest().?);
    deliver(comptime ("{\"result\":{\"files\":[" ++ testRow("/p/b", "available") ++ "," ++ testRow("/p/a", "missing") ++ "],\"next_cursor\":\"c1\"}}"));
    try expectKeys(&.{ "/p/b", "/p/a" });
    try testing.expect(files()[1].missing and hasMore());

    requestMore();
    testTick(local, .all);
    try testing.expectEqualStrings("{\"id\":\"cmp_a\",\"limit\":40,\"cursor\":\"c1\"}", lastRequest().?);
    // A failed page keeps the rows and is asked for again only by hand.
    deliver("{\"error\":{\"code\":\"store_unavailable\",\"message\":\"\"}}");
    try testing.expect(failure().len > 0 and failedMore());
    requestMore();
    try testing.expect(session.want == .nothing);
    retry();
    testTick(local, .all);
    try testing.expect(std.mem.indexOf(u8, lastRequest().?, "\"cursor\":\"c1\"") != null);
    deliver(comptime ("{\"result\":{\"files\":[" ++ testRow("/p/a", "available") ++ "," ++ testRow("/p/c", "available") ++ "],\"next_cursor\":null}}"));
    try expectKeys(&.{ "/p/b", "/p/a", "/p/c" });
    try testing.expect(!hasMore());

    // Re-reading keeps the rows until the new first page is here.
    requestRefresh();
    testTick(local, .all);
    try expectKeys(&.{ "/p/b", "/p/a", "/p/c" });
    // Another filter meanwhile: that answer is dropped.
    testTick(local, .user);
    deliver(comptime ("{\"result\":{\"files\":[" ++ testRow("/p/late", "available") ++ "],\"next_cursor\":null}}"));
    try testing.expect(files().len == 0 and !loaded());
    testTick(local, .user);
    try testing.expectEqualStrings("{\"id\":\"cmp_a\",\"shared_by\":\"user\",\"limit\":40}", lastRequest().?);
    // Another companion likewise.
    testTick(testTarget("", "cmp_b"), .user);
    deliver(comptime ("{\"result\":{\"files\":[" ++ testRow("/p/late", "available") ++ "],\"next_cursor\":null}}"));
    try testing.expect(files().len == 0 and !loaded());
}

test "companion files elsewhere show only when they are files on the companion's own computer" {
    reset();
    defer reset();
    captureRequests();
    _ = daemon_features.publish(.{ .known = true, .store = true, .companion_files = true });
    defer daemon_features.resetForTesting();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "here.md", .data = "x" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const answer = try std.fmt.allocPrint(testing.allocator,
        \\{{"result":{{"files":[{{"key":"{0s}/here.md","kind":"path","name":"here.md","path":"{0s}/here.md","shared_by":"companion","state":"elsewhere"}},
        \\{{"key":"{0s}/gone.md","kind":"path","name":"gone.md","path":"{0s}/gone.md","shared_by":"companion","state":"elsewhere"}},
        \\{{"key":"{0s}","kind":"path","name":"dir","path":"{0s}","shared_by":"companion","state":"elsewhere"}}],"next_cursor":"c1"}}}}
    , .{dir});
    defer testing.allocator.free(answer);
    testTick(testTarget("", "cmp_a"), .all);
    deliver(answer);
    try testing.expectEqual(@as(usize, 1), files().len);
    try testing.expectEqualStrings("here.md", files()[0].name);
    // The same answer from a paired machine: nothing to show, but more to ask.
    testTick(testTarget("host-1", "cmp_a"), .all);
    deliver(answer);
    try testing.expect(files().len == 0 and loaded() and hasMore());
}

test "companion files say when the daemon is too old" {
    reset();
    defer reset();
    captureRequests();
    _ = daemon_features.publish(.{ .known = true, .store = true });
    defer daemon_features.resetForTesting();
    testTick(testTarget("", "cmp_a"), .all);
    try testing.expect(!supported() and lastRequest() == null);
    testTick(testTarget("host-1", "cmp_a"), .all);
    deliver("{\"error\":{\"code\":\"forbidden\",\"message\":\"\"}}");
    try testing.expect(!supported() and failure().len == 0);
}
