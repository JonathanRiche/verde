//! Bug report drafts on disk: `<pref>/bug-reports/<id>.json`.
//!
//! A draft is written before anything is sent anywhere and is never deleted
//! by a failed submission, so a report survives a missing provider, missing
//! GitHub sign-in or no network. The submission record inside it is what
//! makes retries safe: `submitted` carries the issue URL and short-circuits,
//! `pending` means an earlier attempt may have reached GitHub and must be
//! looked up before creating again.

const std = @import("std");

pub const DIR_NAME = "bug-reports";
pub const SCHEMA: u32 = 1;
const MAX_DRAFT_BYTES: usize = 256 * 1024;
/// A lock older than this belongs to a submission that died.
const STALE_LOCK_MS: i64 = 5 * std.time.ms_per_min;

pub const TriageStatus = enum { ok, skipped, unavailable, unusable };
pub const SubmissionState = enum { none, pending, submitted };

pub const Submission = struct {
    state: SubmissionState = .none,
    url: []const u8 = "",
    attempts: u32 = 0,
    last_error: []const u8 = "",
    updated_ms: i64 = 0,
};

pub const Draft = struct {
    schema: u32 = SCHEMA,
    id: []const u8,
    created_ms: i64,
    title: []const u8,
    body: []const u8,
    window_minutes: i64 = 0,
    brief_version: []const u8 = "",
    template_version: u32 = 0,
    triage: TriageStatus = .skipped,
    /// Why triage did not run or was not usable.
    triage_note: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    submission: Submission = .{},
};

pub const Error = error{ OutOfMemory, DraftNotFound, DraftInvalid, InvalidDraftId, StoreUnavailable };

/// Ids are minted by Verde, but they also arrive from the command line and
/// become file names.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-')) return false;
    return true;
}

pub fn mintIdAlloc(arena: std.mem.Allocator, io: std.Io, now_ms: i64) error{OutOfMemory}![]const u8 {
    var raw: [4]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    return std.fmt.allocPrint(arena, "br-{d}-{s}", .{ now_ms, @as([]const u8, &hex) });
}

pub const Store = struct {
    /// `<pref>/bug-reports`.
    dir: []const u8,

    pub fn init(arena: std.mem.Allocator, pref_path: []const u8) error{OutOfMemory}!Store {
        return .{ .dir = try std.fs.path.join(arena, &.{ pref_path, DIR_NAME }) };
    }

    pub fn pathAlloc(self: Store, arena: std.mem.Allocator, id: []const u8, comptime extension: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{s}{c}{s}" ++ extension, .{ self.dir, std.fs.path.sep, id });
    }

    /// Atomic replace, so a reader never sees a torn draft.
    pub fn save(self: Store, arena: std.mem.Allocator, io: std.Io, draft: Draft) Error!void {
        if (!validId(draft.id)) return error.InvalidDraftId;
        const encoded = std.json.Stringify.valueAlloc(arena, draft, .{ .whitespace = .indent_2 }) catch return error.OutOfMemory;
        const final_path = try self.pathAlloc(arena, draft.id, ".json");
        const tmp_path = try self.pathAlloc(arena, draft.id, ".json.tmp");
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, self.dir) catch return error.StoreUnavailable;
        cwd.writeFile(io, .{ .sub_path = tmp_path, .data = encoded }) catch return error.StoreUnavailable;
        cwd.rename(tmp_path, cwd, final_path, io) catch return error.StoreUnavailable;
    }

    pub fn load(self: Store, arena: std.mem.Allocator, io: std.Io, id: []const u8) Error!Draft {
        if (!validId(id)) return error.InvalidDraftId;
        const path = try self.pathAlloc(arena, id, ".json");
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_DRAFT_BYTES)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return error.DraftNotFound,
            else => return error.DraftInvalid,
        };
        const draft = std.json.parseFromSliceLeaky(Draft, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DraftInvalid,
        };
        if (!std.mem.eql(u8, draft.id, id)) return error.DraftInvalid;
        return draft;
    }

    /// Every readable draft, newest first.
    pub fn list(self: Store, arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}![]Draft {
        var drafts: std.ArrayList(Draft) = .empty;
        var dir = std.Io.Dir.cwd().openDir(io, self.dir, .{ .iterate = true }) catch return drafts.items;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const id = try arena.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]);
            const draft = self.load(arena, io, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            try drafts.append(arena, draft);
        }
        std.mem.sort(Draft, drafts.items, {}, newerFirst);
        return drafts.items;
    }

    fn newerFirst(_: void, a: Draft, b: Draft) bool {
        if (a.created_ms != b.created_ms) return a.created_ms > b.created_ms;
        return std.mem.order(u8, a.id, b.id) == .gt;
    }

    /// Resolves `latest` to the newest draft's id.
    pub fn resolveId(self: Store, arena: std.mem.Allocator, io: std.Io, id_or_latest: []const u8) Error![]const u8 {
        if (!std.mem.eql(u8, id_or_latest, "latest")) {
            if (!validId(id_or_latest)) return error.InvalidDraftId;
            return id_or_latest;
        }
        const drafts = try self.list(arena, io);
        if (drafts.len == 0) return error.DraftNotFound;
        return drafts[0].id;
    }

    /// Exclusive per-draft submission lock, so two submitters (a double
    /// click, the CLI racing the desktop) cannot both create an issue.
    pub fn lock(self: Store, arena: std.mem.Allocator, io: std.Io, id: []const u8, now_ms: i64) error{ OutOfMemory, InvalidDraftId, SubmissionInProgress, StoreUnavailable }!Lock {
        if (!validId(id)) return error.InvalidDraftId;
        const path = try self.pathAlloc(arena, id, ".lock");
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, self.dir) catch return error.StoreUnavailable;
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            if (cwd.createFile(io, path, .{ .exclusive = true })) |file| {
                file.close(io);
                return .{ .path = path };
            } else |err| switch (err) {
                error.PathAlreadyExists => {
                    const stat = cwd.statFile(io, path, .{}) catch continue;
                    const modified_ms: i64 = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms));
                    if (now_ms - modified_ms < STALE_LOCK_MS) return error.SubmissionInProgress;
                    cwd.deleteFile(io, path) catch {};
                },
                else => return error.StoreUnavailable,
            }
        }
        return error.SubmissionInProgress;
    }
};

pub const Lock = struct {
    path: []const u8,

    pub fn release(self: Lock, io: std.Io) void {
        std.Io.Dir.cwd().deleteFile(io, self.path) catch {};
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "bug report drafts round-trip, list newest first and reject odd ids" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store = try Store.init(arena, pref);

    try testing.expectError(error.DraftNotFound, store.resolveId(arena, io, "latest"));
    try store.save(arena, io, .{ .id = "br-1-aa", .created_ms = 1, .title = "old", .body = "b" });
    try store.save(arena, io, .{ .id = "br-2-bb", .created_ms = 2, .title = "new", .body = "line\n\"quoted\"", .submission = .{ .state = .pending, .attempts = 1 } });
    const loaded = try store.load(arena, io, "br-2-bb");
    try testing.expectEqualStrings("line\n\"quoted\"", loaded.body);
    try testing.expectEqual(SubmissionState.pending, loaded.submission.state);
    const drafts = try store.list(arena, io);
    try testing.expectEqual(@as(usize, 2), drafts.len);
    try testing.expectEqualStrings("new", drafts[0].title);
    try testing.expectEqualStrings("br-2-bb", try store.resolveId(arena, io, "latest"));

    try testing.expectError(error.DraftNotFound, store.load(arena, io, "br-9-zz"));
    try testing.expectError(error.InvalidDraftId, store.load(arena, io, "../x"));
    try testing.expectError(error.InvalidDraftId, store.save(arena, io, .{ .id = "A/b", .created_ms = 1, .title = "t", .body = "b" }));
    try testing.expect(!validId(""));
}

test "bug report submission lock is exclusive until released or stale" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store = try Store.init(arena, pref);
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));

    const first = try store.lock(arena, io, "br-1-aa", now_ms);
    try testing.expectError(error.SubmissionInProgress, store.lock(arena, io, "br-1-aa", now_ms));
    // A different draft is independent.
    const other = try store.lock(arena, io, "br-2-bb", now_ms);
    other.release(io);
    // A lock left by a dead submitter is taken over.
    const stolen = try store.lock(arena, io, "br-1-aa", now_ms + STALE_LOCK_MS + 1);
    stolen.release(io);
    first.release(io);
    const again = try store.lock(arena, io, "br-1-aa", now_ms);
    again.release(io);
}
