//! Append-only JSONL logs in each companion's folder, written only by the
//! daemon (contract "Queued follow-up"):
//!
//! - `<pref>/companions/<id>/activity/YYYY-MM.jsonl`: what the companion did
//!   (wakes, crew results, routine runs, approvals, errors), one file per UTC
//!   month.
//! - `<pref>/companions/<id>/memory-log.jsonl`: remember/forget/edit ops.
//!
//! These files are not a source of truth; SQLite is. They exist for the
//! companion's own tools (grep/read), export and debugging. Every line holds a
//! short, scrubbed summary, never a transcript or a secret. Each file is capped
//! at `MAX_FILE_BYTES`: a full activity month drops further events, and a full
//! memory log rotates to `memory-log.YYYY-MM.jsonl` and starts over.

const std = @import("std");

const log = std.log.scoped(.companion_log);

pub const MAX_FILE_BYTES: u64 = 5 * 1024 * 1024;
pub const MAX_SUMMARY_BYTES: usize = 280;
const MAX_TEXT_BYTES: usize = 1024;
const MAX_FIELD_BYTES: usize = 256;
const DIR_NAME = "companions";

pub const Kind = enum {
    chat_opened,
    crew_result,
    routine_run,
    approval_requested,
    approval_resolved,
    wake,
    @"error",
    /// The companion changed its own profile, autonomy, scope or setup.
    self_update,
    /// A companion invoked a tool targeting a paired remote host.
    remote,
    /// Pending user decision recorded, reminded, resolved, or retired.
    decision,
};

pub const Activity = struct {
    ts_ms: i64,
    kind: Kind,
    summary: []const u8,
    thread_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    routine_id: ?[]const u8 = null,
    approval_id: ?[]const u8 = null,
    outcome: ?[]const u8 = null,
    runtime_id: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    tool: ?[]const u8 = null,
};

pub const MemoryOp = enum { remember, forget, edit };

pub const MemoryEntry = struct {
    ts_ms: i64,
    op: MemoryOp,
    /// Content text; its fingerprint becomes the entry id. Omitted from the
    /// line for `forget`.
    text: ?[]const u8 = null,
    /// Fingerprint of the entry this one replaces or forgets.
    prev_id: ?[]const u8 = null,
};

/// Serializes appends from every daemon thread. The file lock below also
/// keeps a second daemon process from interleaving lines.
var write_mutex: std.Io.Mutex = .init;

/// Appends one activity event. Never fails the caller's work: problems are
/// logged and the event is dropped.
pub fn appendActivity(io: std.Io, allocator: std.mem.Allocator, pref_path: []const u8, companion_id: []const u8, event: Activity) void {
    appendActivityChecked(io, allocator, pref_path, companion_id, event) catch |err| {
        log.warn("companion activity not logged id={s}: {s}", .{ companion_id, @errorName(err) });
    };
}

pub fn appendActivityChecked(io: std.Io, allocator: std.mem.Allocator, pref_path: []const u8, companion_id: []const u8, event: Activity) !void {
    if (!validId(companion_id)) return error.InvalidCompanionId;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const month = monthStamp(event.ts_ms);
    const path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/activity/{s}.jsonl", .{ pref_path, DIR_NAME, companion_id, month });
    const line = try std.json.Stringify.valueAlloc(arena, .{
        .ts_ms = event.ts_ms,
        .kind = @tagName(event.kind),
        .summary = try scrubAlloc(arena, event.summary, MAX_SUMMARY_BYTES),
        .thread_id = try optionalField(arena, event.thread_id),
        .workspace_id = try optionalField(arena, event.workspace_id),
        .routine_id = try optionalField(arena, event.routine_id),
        .approval_id = try optionalField(arena, event.approval_id),
        .outcome = try optionalField(arena, event.outcome),
        .runtime_id = try optionalRuntimeIdField(arena, event.runtime_id),
        .host_label = try optionalField(arena, event.host_label),
        .tool = try optionalField(arena, event.tool),
    }, .{ .emit_null_optional_fields = false });
    if (!try appendLine(io, arena, path, line)) {
        log.warn("companion activity log is full id={s} month={s}; dropping events", .{ companion_id, month });
    }
}

/// Appends one memory op. Returns the entry id (content fingerprint, or
/// `prev_id` for a forget) so callers can chain edits.
pub fn appendMemory(io: std.Io, allocator: std.mem.Allocator, pref_path: []const u8, companion_id: []const u8, entry: MemoryEntry) ![16]u8 {
    if (!validId(companion_id)) return error.InvalidCompanionId;
    if (entry.op != .forget and entry.text == null) return error.InvalidMemoryEntry;
    if (entry.op != .remember and entry.prev_id == null) return error.InvalidMemoryEntry;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text: ?[]const u8 = if (entry.op == .forget) null else try scrubAlloc(arena, entry.text.?, MAX_TEXT_BYTES);
    var id: [16]u8 = undefined;
    if (text) |value| {
        id = fingerprint(value);
    } else {
        const prev = entry.prev_id.?;
        if (prev.len != id.len) return error.InvalidMemoryEntry;
        @memcpy(&id, prev);
    }
    const line = try std.json.Stringify.valueAlloc(arena, .{
        .ts_ms = entry.ts_ms,
        .op = @tagName(entry.op),
        .id = @as([]const u8, &id),
        .text = text,
        .prev_id = try optionalField(arena, entry.prev_id),
    }, .{ .emit_null_optional_fields = false });
    const dir = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ pref_path, DIR_NAME, companion_id });
    const path = try std.fmt.allocPrint(arena, "{s}/memory-log.jsonl", .{dir});
    const rotated = try std.fmt.allocPrint(arena, "{s}/memory-log.{s}.jsonl", .{ dir, monthStamp(entry.ts_ms) });
    if (!try appendLineWithRotation(io, arena, path, rotated, line)) return error.MemoryEntryTooLarge;
    return id;
}

/// One stored activity event, as `companion.activity.list` returns it.
pub const ActivityRecord = struct {
    ts_ms: i64,
    kind: []const u8,
    summary: []const u8,
    thread_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    routine_id: ?[]const u8 = null,
    approval_id: ?[]const u8 = null,
    outcome: ?[]const u8 = null,
    runtime_id: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    tool: ?[]const u8 = null,
};

pub const MAX_LIST: usize = 500;

/// Newest-first events older than `before_ms` (exclusive), at most `limit`.
/// Reads month files newest first and stops once it has enough.
pub fn listActivity(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, companion_id: []const u8, limit: usize, before_ms: ?i64) ![]ActivityRecord {
    if (!validId(companion_id)) return error.InvalidCompanionId;
    const wanted = @min(limit, MAX_LIST);
    var out: std.ArrayList(ActivityRecord) = .empty;
    if (wanted == 0) return out.items;
    const dir_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/activity", .{ pref_path, DIR_NAME, companion_id });
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return out.items,
        else => return err,
    };
    defer dir.close(io);
    var months: std.ArrayList([]const u8) = .empty;
    {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or entry.name.len != "YYYY-MM.jsonl".len or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            try months.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, months.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, b, a);
        }
    }.lessThan);
    for (months.items) |name| {
        const bytes = dir.readFileAlloc(io, name, arena, .limited(MAX_FILE_BYTES + 1)) catch continue;
        var month: std.ArrayList(ActivityRecord) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const record = std.json.parseFromSliceLeaky(ActivityRecord, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
            if (before_ms) |cutoff| if (record.ts_ms >= cutoff) continue;
            try month.append(arena, record);
        }
        std.mem.sort(ActivityRecord, month.items, {}, struct {
            fn lessThan(_: void, a: ActivityRecord, b: ActivityRecord) bool {
                return a.ts_ms > b.ts_ms;
            }
        }.lessThan);
        for (month.items) |record| {
            if (out.items.len == wanted) return out.items;
            try out.append(arena, record);
        }
    }
    return out.items;
}

/// Stable content id for a memory entry: the first 8 bytes of SHA-256, hex.
pub fn fingerprint(text: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

/// The one writer: appends `line` plus a newline, creating parent folders.
/// Returns false, writing nothing, when the file would pass the cap.
fn appendLine(io: std.Io, arena: std.mem.Allocator, path: []const u8, line: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const bytes = try std.mem.concat(arena, u8, &.{ line, "\n" });
    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    var file = try cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    defer file.close(io);
    const size = try file.length(io);
    if (size + bytes.len > MAX_FILE_BYTES) return false;
    try file.writePositionalAll(io, bytes, size);
    return true;
}

/// Appends `line` under a single `write_mutex` hold, rotating `path` to
/// `rotated` only if the file is still over `MAX_FILE_BYTES` when locked.
fn appendLineWithRotation(io: std.Io, arena: std.mem.Allocator, path: []const u8, rotated: []const u8, line: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const bytes = try std.mem.concat(arena, u8, &.{ line, "\n" });
    if (bytes.len > MAX_FILE_BYTES) return false;
    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    {
        var file = try cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive });
        const size = file.length(io) catch |err| {
            file.close(io);
            return err;
        };
        if (size + bytes.len <= MAX_FILE_BYTES) {
            defer file.close(io);
            try file.writePositionalAll(io, bytes, size);
            return true;
        }
        file.close(io);
    }
    // Full: keep the history in a dated file and start a fresh log.
    try std.Io.Dir.rename(.cwd(), path, .cwd(), rotated, io);
    var fresh = try cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    defer fresh.close(io);
    const fresh_size = try fresh.length(io);
    if (fresh_size + bytes.len > MAX_FILE_BYTES) return false;
    try fresh.writePositionalAll(io, bytes, fresh_size);
    return true;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

/// `YYYY-MM` in UTC.
pub fn monthStamp(ts_ms: i64) [7]u8 {
    const seconds: u64 = @intCast(@max(0, @divFloor(ts_ms, std.time.ms_per_s)));
    const year_day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay().calculateYearDay();
    const month = year_day.calculateMonthDay().month.numeric();
    var out: [7]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}", .{ year_day.year, month }) catch unreachable;
    return out;
}

fn optionalField(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    const text = value orelse return null;
    return try scrubAlloc(arena, text, MAX_FIELD_BYTES);
}

/// Validates a non-secret 32-char hex runtime_id without tripping the generic
/// 32-char token scrubber. Anything else falls back to `scrubAlloc`.
fn optionalRuntimeIdField(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    const text = value orelse return null;
    if (text.len == 32) {
        var all_hex = true;
        for (text) |byte| {
            if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) {
                all_hex = false;
                break;
            }
        }
        if (all_hex) return try arena.dupe(u8, text);
    }
    return try scrubAlloc(arena, text, MAX_FIELD_BYTES);
}

/// One line, at most `cap` bytes (UTF-8 safe), with anything that looks
/// like a credential replaced by `[redacted]`.
pub fn scrubAlloc(arena: std.mem.Allocator, text: []const u8, cap: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '\n' or byte == '\r' or byte == '\t') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
            index += 1;
            continue;
        }
        if (std.ascii.isControl(byte)) {
            index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, text[index..], "verde://pair")) {
            var end = index;
            while (end < text.len and !std.ascii.isWhitespace(text[end])) end += 1;
            try out.appendSlice(arena, "[redacted]");
            index = end;
            continue;
        }
        if (isTokenByte(byte) and (index == 0 or !isTokenByte(text[index - 1]))) {
            var end = index;
            while (end < text.len and isTokenByte(text[end])) end += 1;
            if (looksSecret(text[index..end])) {
                try out.appendSlice(arena, "[redacted]");
                index = end;
                continue;
            }
        }
        try out.append(arena, byte);
        index += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    if (!std.unicode.utf8ValidateSlice(trimmed)) return "";
    if (trimmed.len <= cap) return trimmed;
    var end = cap - "…".len;
    while (end > 0 and (trimmed[end] & 0xC0) == 0x80) end -= 1;
    return try std.mem.concat(arena, u8, &.{ trimmed[0..end], "…" });
}

fn isTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '+' or byte == '/' or byte == '=' or byte == '.';
}

fn looksSecret(token: []const u8) bool {
    const prefixes = [_][]const u8{ "sk-", "sk_", "ghp_", "gho_", "ghs_", "github_pat_", "xox", "AKIA", "AIza", "glpat-", "eyJ", "vct1.", "vck1_" };
    for (prefixes) |prefix| {
        if (token.len >= prefix.len + 12 and std.mem.startsWith(u8, token, prefix)) return true;
    }
    // Long mixed letter+digit runs without path separators look like keys.
    if (token.len < 32 or std.mem.indexOfScalar(u8, token, '/') != null or std.mem.indexOfScalar(u8, token, '.') != null) return false;
    var letters = false;
    var digits = false;
    for (token) |byte| {
        if (std.ascii.isAlphabetic(byte)) letters = true;
        if (std.ascii.isDigit(byte)) digits = true;
    }
    return letters and digits;
}

// ---- tests ----------------------------------------------------------------------

const TestDir = struct {
    tmp: std.testing.TmpDir,
    pref: []u8,

    fn init() !TestDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        return .{ .tmp = tmp, .pref = try std.testing.allocator.dupe(u8, buf[0..len]) };
    }

    fn deinit(self: *TestDir) void {
        std.testing.allocator.free(self.pref);
        self.tmp.cleanup();
    }

    fn read(self: *TestDir, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, sub_path, std.testing.allocator, .limited(MAX_FILE_BYTES + 1024));
    }
};

test "companion log: activity events land in the month file as scrubbed JSON lines" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    const january: i64 = 1_767_225_600_000 + 3_600_000; // 2026-01-01T01:00Z
    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = january, .kind = .wake, .summary = "Woke for a user message", .thread_id = "t1", .workspace_id = "verde-companions" });
    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{
        .ts_ms = january + 1,
        .kind = .crew_result,
        .summary = "Done.\nUsed key sk-abcdefghijklmnop1234 and token ABCDEFGHIJ0123456789abcdefghij0123 here",
        .outcome = "completed",
    });
    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = january + 31 * std.time.ms_per_day, .kind = .@"error", .summary = &@as([400]u8, @splat('x')) });

    const bytes = try dir.read("companions/cmp_a/activity/2026-01.jsonl");
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const first = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
    defer first.deinit();
    try std.testing.expectEqualStrings("wake", first.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("t1", first.value.object.get("thread_id").?.string);
    try std.testing.expect(first.value.object.get("routine_id") == null);
    const second = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
    defer second.deinit();
    try std.testing.expectEqualStrings("Done. Used key [redacted] and token [redacted] here", second.value.object.get("summary").?.string);
    try std.testing.expectEqualStrings("completed", second.value.object.get("outcome").?.string);
    try std.testing.expect(lines.next() == null);

    const february = try dir.read("companions/cmp_a/activity/2026-02.jsonl");
    defer std.testing.allocator.free(february);
    const third = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimEnd(u8, february, "\n"), .{});
    defer third.deinit();
    try std.testing.expect(third.value.object.get("summary").?.string.len <= MAX_SUMMARY_BYTES);
    try std.testing.expectError(error.InvalidCompanionId, appendActivityChecked(io, std.testing.allocator, dir.pref, "../x", .{ .ts_ms = 0, .kind = .wake, .summary = "" }));
}

test "companion log: activity log stops at the size cap and memory log rotates" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    const ts: i64 = 1_767_225_600_000; // 2026-01-01
    const filler = try std.testing.allocator.alloc(u8, MAX_FILE_BYTES - 10);
    defer std.testing.allocator.free(filler);
    @memset(filler, 'x');
    try dir.tmp.dir.createDirPath(io, "companions/cmp_a/activity");
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "companions/cmp_a/activity/2026-01.jsonl", .data = filler });
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "companions/cmp_a/memory-log.jsonl", .data = filler });

    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts, .kind = .wake, .summary = "dropped" });
    const activity = try dir.read("companions/cmp_a/activity/2026-01.jsonl");
    defer std.testing.allocator.free(activity);
    try std.testing.expectEqual(filler.len, activity.len);

    _ = try appendMemory(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts, .op = .remember, .text = "Uses fish" });
    const rotated = try dir.read("companions/cmp_a/memory-log.2026-01.jsonl");
    defer std.testing.allocator.free(rotated);
    try std.testing.expectEqual(filler.len, rotated.len);
    const fresh = try dir.read("companions/cmp_a/memory-log.jsonl");
    defer std.testing.allocator.free(fresh);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "\"text\":\"Uses fish\"") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fresh, "\n"));
}

test "companion log: activity list is newest first across months with a cutoff" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const january: i64 = 1_767_225_600_000;
    const february: i64 = january + 31 * std.time.ms_per_day;
    for ([_]i64{ january + 1, january + 2, february + 1, february + 2 }) |ts| {
        try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts, .kind = .wake, .summary = "w", .routine_id = "r" });
    }
    const all = try listActivity(io, arena, dir.pref, "cmp_a", 50, null);
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expectEqual(february + 2, all[0].ts_ms);
    try std.testing.expectEqual(january + 1, all[3].ts_ms);
    try std.testing.expectEqualStrings("r", all[0].routine_id.?);
    const page = try listActivity(io, arena, dir.pref, "cmp_a", 2, february + 1);
    try std.testing.expectEqual(@as(usize, 2), page.len);
    try std.testing.expectEqual(january + 2, page[0].ts_ms);
    try std.testing.expectEqual(@as(usize, 0), (try listActivity(io, arena, dir.pref, "cmp_none", 50, null)).len);
}

test "companion log: memory log records chained ops with fingerprints" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    const ts: i64 = 1_767_225_600_000;
    const first = try appendMemory(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts, .op = .remember, .text = "Prefers short replies" });
    try std.testing.expectEqualSlices(u8, &fingerprint("Prefers short replies"), &first);
    const edited = try appendMemory(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts + 1, .op = .edit, .text = "Prefers very short replies", .prev_id = &first });
    const forgotten = try appendMemory(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts + 2, .op = .forget, .prev_id = &edited });
    try std.testing.expectEqualSlices(u8, &edited, &forgotten);
    try std.testing.expectError(error.InvalidMemoryEntry, appendMemory(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = ts, .op = .edit, .text = "no prev" }));

    const bytes = try dir.read("companions/cmp_a/memory-log.jsonl");
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        switch (count) {
            0 => try std.testing.expect(object.get("prev_id") == null),
            1 => try std.testing.expectEqualStrings(&first, object.get("prev_id").?.string),
            2 => {
                try std.testing.expectEqualStrings("forget", object.get("op").?.string);
                try std.testing.expect(object.get("text") == null);
            },
            else => unreachable,
        }
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "companion log: remote audit entries record host and tool and scrub tokens and pair links" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    const ts: i64 = 1_767_225_600_000 + 3_600_000;
    const rid = "0123456789abcdef0123456789abcdef";
    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_remote", .{
        .ts_ms = ts,
        .kind = .remote,
        .summary = "list_workspaces on lightning (token vct1.d3M.dGg.0123456789abcdef0123456789abcdef link verde://pair?g=abc&s=secret1234567890 cred 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef)",
        .workspace_id = "ws-1",
        .outcome = "ok",
        .runtime_id = rid,
        .host_label = "lightning",
        .tool = "list_workspaces",
    });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const list = try listActivity(io, arena_state.allocator(), dir.pref, "cmp_remote", 10, null);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings("remote", list[0].kind);
    try std.testing.expectEqualStrings(rid, list[0].runtime_id.?);
    try std.testing.expectEqualStrings("lightning", list[0].host_label.?);
    try std.testing.expectEqualStrings("list_workspaces", list[0].tool.?);
    try std.testing.expectEqualStrings("ok", list[0].outcome.?);
    try std.testing.expect(std.mem.indexOf(u8, list[0].summary, "vct1.") == null);
    try std.testing.expect(std.mem.indexOf(u8, list[0].summary, "verde://pair") == null);
    try std.testing.expect(std.mem.indexOf(u8, list[0].summary, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef") == null);
}

test "companion log: concurrent memory rotation preserves rotated history without errors" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const ts: i64 = 1_767_225_600_000;

    // Seed memory-log.jsonl just under MAX_FILE_BYTES so concurrent appends trigger rotation.
    const log_dir = try std.fmt.allocPrint(gpa, "{s}/companions/cmp_rot", .{dir.pref});
    defer gpa.free(log_dir);
    try std.Io.Dir.cwd().createDirPath(io, log_dir);
    const log_path = try std.fmt.allocPrint(gpa, "{s}/memory-log.jsonl", .{log_dir});
    defer gpa.free(log_path);
    const seed_len: usize = @intCast(MAX_FILE_BYTES - 16);
    {
        const seed = try gpa.alloc(u8, seed_len);
        defer gpa.free(seed);
        @memset(seed, 'x');
        seed[seed.len - 1] = '\n';
        var file = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
        defer file.close(io);
        try file.writePositionalAll(io, seed, 0);
    }

    const Worker = struct {
        pref: []const u8,
        idx: usize,
        ts: i64,
        failed: std.atomic.Value(bool) = .init(false),
        start_gate: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            var threaded = std.Io.Threaded.init_single_threaded;
            while (!self.start_gate.load(.acquire)) std.atomic.spinLoopHint();
            var buf: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "concurrent memory entry {d}", .{self.idx}) catch unreachable;
            _ = appendMemory(threaded.io(), std.heap.page_allocator, self.pref, "cmp_rot", .{
                .ts_ms = self.ts + @as(i64, @intCast(self.idx)),
                .op = .remember,
                .text = text,
            }) catch {
                self.failed.store(true, .release);
            };
        }
    };

    var start_gate = std.atomic.Value(bool).init(false);
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (0..workers.len) |i| {
        workers[i] = .{ .pref = dir.pref, .idx = i, .ts = ts, .start_gate = &start_gate };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
    }
    start_gate.store(true, .release);
    for (threads) |t| t.join();
    for (workers) |w| try std.testing.expect(!w.failed.load(.acquire));

    const rotated_rel = try std.fmt.allocPrint(gpa, "companions/cmp_rot/memory-log.{s}.jsonl", .{monthStamp(ts)});
    defer gpa.free(rotated_rel);
    const rotated = try dir.read(rotated_rel);
    defer gpa.free(rotated);
    try std.testing.expectEqual(seed_len, rotated.len);

    const fresh = try dir.read("companions/cmp_rot/memory-log.jsonl");
    defer gpa.free(fresh);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, fresh, "\n"), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len > 0) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
}
