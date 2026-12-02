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
    if (try appendLine(io, arena, path, line)) return id;
    // Full: keep the history in a dated file and start a fresh log.
    const rotated = try std.fmt.allocPrint(arena, "{s}/memory-log.{s}.jsonl", .{ dir, monthStamp(entry.ts_ms) });
    {
        write_mutex.lockUncancelable(io);
        defer write_mutex.unlock(io);
        try std.Io.Dir.rename(.cwd(), path, .cwd(), rotated, io);
    }
    if (!try appendLine(io, arena, path, line)) return error.MemoryEntryTooLarge;
    return id;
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
    const prefixes = [_][]const u8{ "sk-", "sk_", "ghp_", "gho_", "ghs_", "github_pat_", "xox", "AKIA", "AIza", "glpat-", "eyJ" };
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
    try appendActivityChecked(io, std.testing.allocator, dir.pref, "cmp_a", .{ .ts_ms = january + 31 * std.time.ms_per_day, .kind = .@"error", .summary = "x" ** 400 });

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
