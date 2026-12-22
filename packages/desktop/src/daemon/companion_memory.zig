//! A companion's memory files in `<pref>/companions/<id>/`: SOUL.md, USER.md,
//! MEMORY.md, `topics/<name>.md` and `journal/YYYY-MM-DD.md`. The daemon is
//! the only writer. Remembered entries are single lines tagged with their
//! content fingerprint (`- text <!-- mem:<id> -->`) so Undo and `forget` can
//! find them again; every change is appended to `memory-log.jsonl`. Reads
//! carry each file's fingerprint, and a client's save names the one it was
//! based on so it can't replace something the companion wrote since.

const std = @import("std");
const companion_log = @import("companion_log.zig");

pub const MAX_FILE_BYTES: usize = 64 * 1024;
pub const MAX_ENTRY_BYTES: usize = 1024;
pub const JOURNAL_DAYS: usize = 14;
const MAX_TOPIC_NAME: usize = 64;
const DIR_NAME = "companions";

pub const Topic = struct { name: []const u8, body: []const u8, fingerprint: []const u8 };
pub const JournalDay = struct { date: []const u8, body: []const u8 };

/// `companion.memory.read` result.
pub const Snapshot = struct {
    soul: []const u8,
    user: []const u8,
    memory: []const u8,
    topics: []const Topic,
    journal: []const JournalDay,
    /// `companion_log.fingerprint` of each body above; topics carry their own.
    fingerprints: Fingerprints,
};

pub const Fingerprints = struct { soul: []const u8, user: []const u8, memory: []const u8 };

pub const Remembered = struct {
    memory_id: [16]u8,
    /// `memory` or `topics/<name>`.
    file: []const u8,
};

/// Wall clock in the host's zone, supplied by the caller (the daemon reads
/// local time through schedules.toLocal).
pub const LocalStamp = struct {
    /// `YYYY-MM-DD`.
    date: []const u8,
    /// `HH:MM`.
    time: []const u8,
};

fn companionDir(arena: std.mem.Allocator, pref_path: []const u8, id: []const u8) ![]const u8 {
    if (!validId(id)) return error.InvalidParams;
    return std.fs.path.join(arena, &.{ pref_path, DIR_NAME, id });
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

pub fn validTopicName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_TOPIC_NAME) return false;
    for (name) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

/// Maps a wire file name (`soul`, `user`, `memory`, `topics/<name>`) to its
/// path relative to the companion folder.
pub fn relativePath(arena: std.mem.Allocator, file: []const u8) ![]const u8 {
    if (std.mem.eql(u8, file, "soul")) return "SOUL.md";
    if (std.mem.eql(u8, file, "user")) return "USER.md";
    if (std.mem.eql(u8, file, "memory")) return "MEMORY.md";
    if (std.mem.startsWith(u8, file, "topics/")) {
        const name = file["topics/".len..];
        if (!validTopicName(name)) return error.InvalidParams;
        return try std.fmt.allocPrint(arena, "topics/{s}.md", .{name});
    }
    return error.InvalidParams;
}

fn readOptional(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_FILE_BYTES * 2)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

pub fn read(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8) !Snapshot {
    const dir = try companionDir(arena, pref_path, id);
    var topics: std.ArrayList(Topic) = .empty;
    try listMarkdown(io, arena, try std.fs.path.join(arena, &.{ dir, "topics" }), &topics);
    std.mem.sort(Topic, topics.items, {}, struct {
        fn lessThan(_: void, a: Topic, b: Topic) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    var days: std.ArrayList(Topic) = .empty;
    try listMarkdown(io, arena, try std.fs.path.join(arena, &.{ dir, "journal" }), &days);
    std.mem.sort(Topic, days.items, {}, struct {
        fn lessThan(_: void, a: Topic, b: Topic) bool {
            return std.mem.lessThan(u8, b.name, a.name);
        }
    }.lessThan);
    const pages = try arena.alloc(JournalDay, @min(days.items.len, JOURNAL_DAYS));
    for (pages, days.items[0..pages.len]) |*slot, day| slot.* = .{ .date = day.name, .body = day.body };
    const soul = try readOptional(io, arena, try std.fs.path.join(arena, &.{ dir, "SOUL.md" }));
    const user = try readOptional(io, arena, try std.fs.path.join(arena, &.{ dir, "USER.md" }));
    const memory = try readOptional(io, arena, try std.fs.path.join(arena, &.{ dir, "MEMORY.md" }));
    return .{
        .soul = soul,
        .user = user,
        .memory = memory,
        .topics = topics.items,
        .journal = pages,
        .fingerprints = .{
            .soul = try fingerprintAlloc(arena, soul),
            .user = try fingerprintAlloc(arena, user),
            .memory = try fingerprintAlloc(arena, memory),
        },
    };
}

/// Every `*.md` in `dir_path` as name (without extension) and body.
fn listMarkdown(io: std.Io, arena: std.mem.Allocator, dir_path: []const u8, out: *std.ArrayList(Topic)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        const body = dir.readFileAlloc(io, entry.name, arena, .limited(MAX_FILE_BYTES * 2)) catch continue;
        try out.append(arena, .{ .name = try arena.dupe(u8, entry.name[0 .. entry.name.len - 3]), .body = body, .fingerprint = try fingerprintAlloc(arena, body) });
    }
}

fn fingerprintAlloc(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    return arena.dupe(u8, &companion_log.fingerprint(body));
}

/// `write` for a client's editor: `error.MemoryConflict`, writing nothing,
/// when the file is no longer the one with fingerprint `expected`. A null
/// `expected` (older clients) replaces whatever is there. The caller holds
/// the store lock, as every companion memory tool does.
pub fn writeExpecting(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, file: []const u8, body: []const u8, expected: ?[]const u8, now_ms: i64) ![16]u8 {
    if (expected) |fingerprint| {
        const dir = try companionDir(arena, pref_path, id);
        const current = try readOptional(io, arena, try std.fs.path.join(arena, &.{ dir, try relativePath(arena, file) }));
        if (!std.mem.eql(u8, fingerprint, &companion_log.fingerprint(current))) return error.MemoryConflict;
    }
    return write(io, arena, pref_path, id, file, body, now_ms);
}

/// Replaces one file's body (64 KB cap) and logs an `edit`.
pub fn write(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, file: []const u8, body: []const u8, now_ms: i64) ![16]u8 {
    if (body.len > MAX_FILE_BYTES or !std.unicode.utf8ValidateSlice(body)) return error.InvalidParams;
    const dir = try companionDir(arena, pref_path, id);
    const path = try std.fs.path.join(arena, &.{ dir, try relativePath(arena, file) });
    const previous = try readOptional(io, arena, path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    try cwd.writeFile(io, .{ .sub_path = path, .data = body });
    const prev_id = companion_log.fingerprint(previous);
    const summary = try std.fmt.allocPrint(arena, "{s}: {s}", .{ file, clipLine(body, 200) });
    return try companion_log.appendMemory(io, arena, pref_path, id, .{ .ts_ms = now_ms, .op = .edit, .text = summary, .prev_id = &prev_id });
}

/// Appends `text` as a new paragraph to one file (the self tools' `append`).
pub fn append(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, file: []const u8, text: []const u8, now_ms: i64) ![16]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidParams;
    const dir = try companionDir(arena, pref_path, id);
    const current = try readOptional(io, arena, try std.fs.path.join(arena, &.{ dir, try relativePath(arena, file) }));
    const base = std.mem.trimEnd(u8, current, " \t\r\n");
    const body = if (base.len == 0) try std.fmt.allocPrint(arena, "{s}\n", .{trimmed}) else try std.fmt.allocPrint(arena, "{s}\n\n{s}\n", .{ base, trimmed });
    return write(io, arena, pref_path, id, file, body, now_ms);
}

/// Appends a remembered entry to MEMORY.md (or `topics/<topic>.md`).
pub fn remember(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, raw_text: []const u8, topic: ?[]const u8, now_ms: i64) !Remembered {
    const text = try entryText(arena, raw_text);
    const dir = try companionDir(arena, pref_path, id);
    const file: []const u8 = if (topic) |name| blk: {
        if (!validTopicName(name)) return error.InvalidParams;
        break :blk try std.fmt.allocPrint(arena, "topics/{s}", .{name});
    } else "memory";
    const path = try std.fs.path.join(arena, &.{ dir, try relativePath(arena, file) });
    var body = try readOptional(io, arena, path);
    if (body.len == 0) body = if (topic) |name| try std.fmt.allocPrint(arena, "# {s}\n\n", .{name}) else "# Memory\n\n";
    const memory_id = companion_log.fingerprint(text);
    const separator: []const u8 = if (body.len > 0 and body[body.len - 1] != '\n') "\n" else "";
    const next = try std.fmt.allocPrint(arena, "{s}{s}- {s} <!-- mem:{s} -->\n", .{ body, separator, text, &memory_id });
    if (next.len > MAX_FILE_BYTES) return error.MemoryFull;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    try cwd.writeFile(io, .{ .sub_path = path, .data = next });
    _ = try companion_log.appendMemory(io, arena, pref_path, id, .{ .ts_ms = now_ms, .op = .remember, .text = text });
    return .{ .memory_id = memory_id, .file = file };
}

/// Removes a remembered entry by id (or, without an id, the first entry
/// whose text matches) and logs a `forget`. Null when nothing matched.
pub fn forget(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, memory_id: ?[]const u8, text: ?[]const u8, now_ms: i64) !?[16]u8 {
    if (memory_id == null and text == null) return error.InvalidParams;
    const dir = try companionDir(arena, pref_path, id);
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, try std.fs.path.join(arena, &.{ dir, "MEMORY.md" }));
    {
        var topics: std.ArrayList(Topic) = .empty;
        try listMarkdown(io, arena, try std.fs.path.join(arena, &.{ dir, "topics" }), &topics);
        for (topics.items) |topic| try files.append(arena, try std.fmt.allocPrint(arena, "{s}/topics/{s}.md", .{ dir, topic.name }));
    }
    const wanted_text: ?[]const u8 = if (text) |value| std.mem.trim(u8, value, " \t\r\n") else null;
    for (files.items) |path| {
        const body = try readOptional(io, arena, path);
        var out: std.ArrayList(u8) = .empty;
        var found: ?[16]u8 = null;
        var lines = std.mem.splitScalar(u8, body, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (found == null) if (matchEntry(line, memory_id, wanted_text)) |entry_id| {
                found = entry_id;
                continue;
            };
            if (!first) try out.append(arena, '\n');
            first = false;
            try out.appendSlice(arena, line);
        }
        const entry_id = found orelse continue;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
        _ = try companion_log.appendMemory(io, arena, pref_path, id, .{ .ts_ms = now_ms, .op = .forget, .prev_id = &entry_id });
        return entry_id;
    }
    return null;
}

/// The entry id when `line` is a remembered entry matching the id or text.
fn matchEntry(line: []const u8, memory_id: ?[]const u8, text: ?[]const u8) ?[16]u8 {
    const marker = std.mem.indexOf(u8, line, "<!-- mem:") orelse return null;
    const id_start = marker + "<!-- mem:".len;
    if (line.len < id_start + 16) return null;
    var entry_id: [16]u8 = undefined;
    @memcpy(&entry_id, line[id_start .. id_start + 16]);
    if (memory_id) |wanted| return if (std.mem.eql(u8, wanted, &entry_id)) entry_id else null;
    const wanted = text orelse return null;
    const entry = std.mem.trim(u8, std.mem.trimStart(u8, line[0..marker], "- "), " \t");
    if (wanted.len > 0 and (std.ascii.eqlIgnoreCase(entry, wanted) or std.ascii.findIgnoreCase(entry, wanted) != null)) return entry_id;
    return null;
}

/// Appends `- HH:MM text` to today's journal page.
pub fn journal(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, raw_text: []const u8, stamp: LocalStamp, now_ms: i64) !void {
    _ = now_ms;
    const text = try entryText(arena, raw_text);
    const dir = try companionDir(arena, pref_path, id);
    const path = try std.fmt.allocPrint(arena, "{s}/journal/{s}.md", .{ dir, stamp.date });
    var body = try readOptional(io, arena, path);
    if (body.len == 0) body = try std.fmt.allocPrint(arena, "# {s}\n\n", .{stamp.date});
    const separator: []const u8 = if (body[body.len - 1] != '\n') "\n" else "";
    const next = try std.fmt.allocPrint(arena, "{s}{s}- {s} {s}\n", .{ body, separator, stamp.time, text });
    if (next.len > MAX_FILE_BYTES) return error.MemoryFull;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    try cwd.writeFile(io, .{ .sub_path = path, .data = next });
}

/// One line of 1..1024 bytes; newlines fold into spaces. Not scrubbed: the
/// files are the companion's own notes. The memory log copy is scrubbed.
fn entryText(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > MAX_ENTRY_BYTES or !std.unicode.utf8ValidateSlice(trimmed)) return error.InvalidParams;
    const out = try arena.dupe(u8, trimmed);
    for (out) |*byte| {
        if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') byte.* = ' ';
    }
    if (std.mem.indexOf(u8, out, "<!--") != null) return error.InvalidParams;
    return out;
}

fn clipLine(text: []const u8, cap: usize) []const u8 {
    const line = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t\r");
    if (line.len <= cap) return line;
    var end = cap;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

// ---- tests ----------------------------------------------------------------------

test "companion memory: remember, forget by text, undo by id, and the memory log" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pref = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const a = try remember(io, arena, pref, "cmp_a", "Prefers short replies", null, 1);
    try std.testing.expectEqualStrings("memory", a.file);
    const b = try remember(io, arena, pref, "cmp_a", "Uses fish\nshell", "tools", 2);
    try std.testing.expectEqualStrings("topics/tools", b.file);
    try std.testing.expectError(error.InvalidParams, remember(io, arena, pref, "cmp_a", "x", "Bad Topic", 3));
    try std.testing.expectError(error.InvalidParams, remember(io, arena, pref, "cmp_a", "  ", null, 3));

    var snapshot = try read(io, arena, pref, "cmp_a");
    try std.testing.expect(std.mem.indexOf(u8, snapshot.memory, "- Prefers short replies <!-- mem:") != null);
    try std.testing.expectEqual(@as(usize, 1), snapshot.topics.len);
    try std.testing.expectEqualStrings("tools", snapshot.topics[0].name);
    try std.testing.expect(std.mem.indexOf(u8, snapshot.topics[0].body, "- Uses fish shell <!--") != null);

    // Undo by id removes exactly that line.
    try std.testing.expectEqualSlices(u8, &a.memory_id, &(try forget(io, arena, pref, "cmp_a", &a.memory_id, null, 4)).?);
    try std.testing.expect((try forget(io, arena, pref, "cmp_a", &a.memory_id, null, 5)) == null);
    // Forget by text searches topics too.
    try std.testing.expectEqualSlices(u8, &b.memory_id, &(try forget(io, arena, pref, "cmp_a", null, "uses FISH", 6)).?);
    snapshot = try read(io, arena, pref, "cmp_a");
    try std.testing.expect(std.mem.indexOf(u8, snapshot.memory, "mem:") == null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot.topics[0].body, "mem:") == null);

    const log_bytes = try tmp.dir.readFileAlloc(io, "companions/cmp_a/memory-log.jsonl", arena, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, log_bytes, "\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_bytes, "\"op\":\"forget\""));
}

test "companion memory: write caps files and logs an edit; journal pages are newest first" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pref = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    _ = try write(io, arena, pref, "cmp_a", "soul", "# Juniper\nCalm and curious.", 1);
    _ = try write(io, arena, pref, "cmp_a", "topics/work", "Ships on Fridays.", 2);
    try std.testing.expectError(error.InvalidParams, write(io, arena, pref, "cmp_a", "../etc", "x", 3));
    try std.testing.expectError(error.InvalidParams, write(io, arena, pref, "cmp_a", "topics/../x", "x", 3));
    const big = try arena.alloc(u8, MAX_FILE_BYTES + 1);
    @memset(big, 'x');
    try std.testing.expectError(error.InvalidParams, write(io, arena, pref, "cmp_a", "user", big, 3));

    for (0..16) |day| {
        const date = try std.fmt.allocPrint(arena, "2026-11-{d:0>2}", .{day + 1});
        try journal(io, arena, pref, "cmp_a", "Checked CI", .{ .date = date, .time = "09:00" }, 4);
    }
    try journal(io, arena, pref, "cmp_a", "Second note", .{ .date = "2026-11-16", .time = "10:30" }, 5);
    const snapshot = try read(io, arena, pref, "cmp_a");
    try std.testing.expectEqualStrings("# Juniper\nCalm and curious.", snapshot.soul);
    try std.testing.expectEqualStrings("", snapshot.user);
    try std.testing.expectEqualStrings("work", snapshot.topics[0].name);
    try std.testing.expectEqual(JOURNAL_DAYS, snapshot.journal.len);
    try std.testing.expectEqualStrings("2026-11-16", snapshot.journal[0].date);
    try std.testing.expectEqualStrings("# 2026-11-16\n\n- 09:00 Checked CI\n- 10:30 Second note\n", snapshot.journal[0].body);
    try std.testing.expectEqualStrings("2026-11-03", snapshot.journal[13].date);

    const log_bytes = try tmp.dir.readFileAlloc(io, "companions/cmp_a/memory-log.jsonl", arena, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_bytes, "\"op\":\"edit\""));
}

test "companion memory: a save based on an older version is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pref = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    // A file that does not exist yet has a fingerprint too.
    const empty = try read(io, arena, pref, "cmp_a");
    _ = try writeExpecting(io, arena, pref, "cmp_a", "memory", "# Memory\n", empty.fingerprints.memory, 1);
    const opened = try read(io, arena, pref, "cmp_a");
    try std.testing.expect(!std.mem.eql(u8, opened.fingerprints.memory, empty.fingerprints.memory));

    // The companion remembers something while the file is open in an editor.
    _ = try remember(io, arena, pref, "cmp_a", "Ships on Fridays", null, 2);
    try std.testing.expectError(error.MemoryConflict, writeExpecting(io, arena, pref, "cmp_a", "memory", "mine", opened.fingerprints.memory, 3));
    var now = try read(io, arena, pref, "cmp_a");
    try std.testing.expect(std.mem.indexOf(u8, now.memory, "Ships on Fridays") != null);
    _ = try writeExpecting(io, arena, pref, "cmp_a", "memory", "mine", now.fingerprints.memory, 4);

    _ = try remember(io, arena, pref, "cmp_a", "Uses fish", "tools", 5);
    now = try read(io, arena, pref, "cmp_a");
    _ = try writeExpecting(io, arena, pref, "cmp_a", "topics/tools", "edited", now.topics[0].fingerprint, 6);
    try std.testing.expectError(error.MemoryConflict, writeExpecting(io, arena, pref, "cmp_a", "topics/tools", "stale", now.topics[0].fingerprint, 7));
    // Older clients name no version and still save.
    _ = try writeExpecting(io, arena, pref, "cmp_a", "topics/tools", "older client", null, 8);
    now = try read(io, arena, pref, "cmp_a");
    try std.testing.expectEqualStrings("mine", now.memory);
    try std.testing.expectEqualStrings("older client", now.topics[0].body);
}
