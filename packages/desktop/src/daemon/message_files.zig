//! Non-image file attachments (`chat.attachments.files.v1`) persisted beside a
//! user message. A side table created at store open (no schema version bump),
//! keyed by `(message_id, idx)` and purged with its thread. The stored message
//! body stays the user's own text; file chips render from these rows while the
//! provider prompt carries the runtime-local staging paths.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");

const store_protocol = headless.store;

pub const MessageFile = store_protocol.MessageFile;

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists message_files (
    \\ message_id text not null,
    \\ idx integer not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ path text not null,
    \\ name text not null,
    \\ mime text not null,
    \\ byte_size integer not null default 0,
    \\ created_at_ms integer not null default 0,
    \\ primary key (message_id, idx)
    \\);
    \\create index if not exists message_files_thread_idx on message_files(workspace_id, thread_id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Records all non-image files attached to one user message. Idempotent per
/// message id.
pub fn record(
    conn: zqlite.Conn,
    message_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    files: []const MessageFile,
    now_ms: i64,
) !void {
    if (files.len == 0) return;
    try conn.exec("delete from message_files where message_id=?", .{message_id});
    for (files, 0..) |file, idx| {
        try conn.exec(
            "insert into message_files(message_id,idx,workspace_id,thread_id,path,name,mime,byte_size,created_at_ms) values(?,?,?,?,?,?,?,?,?)",
            .{
                message_id,
                @as(i64, @intCast(idx)),
                workspace_id,
                thread_id,
                file.path,
                file.name,
                file.mime,
                @as(i64, @intCast(file.byte_size)),
                now_ms,
            },
        );
    }
}

pub fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("delete from message_files where workspace_id=? and thread_id=?", .{ workspace_id, thread_id });
}

/// Guarded SQL column (for a row aliased `m`) returning the message's non-image
/// files as a JSON array in the wire shape, or null when none exist.
pub const FILES_JSON_COLUMN =
    "       case when exists (select 1 from message_files mf where mf.message_id = m.message_id) then " ++
    "(select json_group_array(json_object('path',f.path,'name',f.name,'mime',f.mime,'byte_size',f.byte_size)) " ++
    "from (select path, name, mime, byte_size from message_files where message_id = m.message_id order by idx) f) else null end\n";

/// Parses `FILES_JSON_COLUMN` into an owned slice (release with `freeSlice`).
pub fn parseColumnAlloc(allocator: std.mem.Allocator, json: ?[]const u8) ![]const MessageFile {
    const text = json orelse return &.{};
    if (text.len == 0) return &.{};
    const parsed = std.json.parseFromSlice([]const MessageFile, allocator, text, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return &.{};
    };
    defer parsed.deinit();
    return try dupeSlice(allocator, parsed.value);
}

/// Parses a JSON array value into an owned slice (release with `freeSlice`).
pub fn parseJsonArrayAlloc(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const MessageFile {
    const raw = value orelse return &.{};
    if (raw != .array or raw.array.items.len == 0) return &.{};
    var out: std.ArrayList(MessageFile) = .empty;
    errdefer {
        for (out.items) |item| freeItem(allocator, item);
        out.deinit(allocator);
    }
    for (raw.array.items) |entry| {
        if (entry != .object) continue;
        const path = switch (entry.object.get("path") orelse .null) {
            .string => |s| s,
            else => continue,
        };
        const name = switch (entry.object.get("name") orelse .null) {
            .string => |s| s,
            else => continue,
        };
        const mime = switch (entry.object.get("mime") orelse .null) {
            .string => |s| s,
            else => continue,
        };
        const byte_size: usize = switch (entry.object.get("byte_size") orelse .null) {
            .integer => |n| std.math.cast(usize, n) orelse 0,
            else => 0,
        };
        try out.append(allocator, try dupeItem(allocator, .{
            .path = path,
            .name = name,
            .mime = mime,
            .byte_size = byte_size,
        }));
    }
    return try out.toOwnedSlice(allocator);
}

pub fn dupeItem(allocator: std.mem.Allocator, file: MessageFile) !MessageFile {
    const path = try allocator.dupe(u8, file.path);
    errdefer allocator.free(path);
    const name = try allocator.dupe(u8, file.name);
    errdefer allocator.free(name);
    const mime = try allocator.dupe(u8, file.mime);
    errdefer allocator.free(mime);
    return .{
        .path = path,
        .name = name,
        .mime = mime,
        .byte_size = file.byte_size,
    };
}

pub fn freeItem(allocator: std.mem.Allocator, file: MessageFile) void {
    allocator.free(file.path);
    allocator.free(file.name);
    allocator.free(file.mime);
}

pub fn dupeSlice(allocator: std.mem.Allocator, files: []const MessageFile) ![]const MessageFile {
    if (files.len == 0) return &.{};
    const out = try allocator.alloc(MessageFile, files.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| freeItem(allocator, item);
        allocator.free(out);
    }
    for (files, 0..) |item, i| {
        out[i] = try dupeItem(allocator, item);
        filled = i + 1;
    }
    return out;
}

pub fn freeSlice(allocator: std.mem.Allocator, files: []const MessageFile) void {
    if (files.len == 0) return;
    for (files) |item| freeItem(allocator, item);
    allocator.free(files);
}

test "message_files round-trips ordered attachments and purges with thread" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try conn.execNoArgs("create table messages (message_id text primary key)");
    try conn.execNoArgs("insert into messages values ('m-1'), ('m-2')");

    const items = [_]MessageFile{
        .{ .path = "verde-attachment:0123456789abcdef0123456789abcdef", .name = "Q3 Report.pdf", .mime = "application/pdf", .byte_size = 42000 },
        .{ .path = "verde-attachment:fedcba9876543210fedcba9876543210", .name = "notes.pdf", .mime = "application/pdf", .byte_size = 1024 },
    };
    try record(conn, "m-1", "ws-1", "th-1", &items, 1000);

    var row1 = (try conn.row("select " ++ FILES_JSON_COLUMN ++ " from messages m where m.message_id = 'm-1'", .{})).?;
    defer row1.deinit();
    const loaded = try parseColumnAlloc(allocator, row1.nullableText(0));
    defer freeSlice(allocator, loaded);
    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqualStrings("Q3 Report.pdf", loaded[0].name);
    try std.testing.expectEqualStrings("application/pdf", loaded[0].mime);
    try std.testing.expectEqual(@as(usize, 42000), loaded[0].byte_size);
    try std.testing.expectEqualStrings("notes.pdf", loaded[1].name);

    var row2 = (try conn.row("select " ++ FILES_JSON_COLUMN ++ " from messages m where m.message_id = 'm-2'", .{})).?;
    defer row2.deinit();
    try std.testing.expect(row2.nullableText(0) == null);

    try purgeThread(conn, "ws-1", "th-1");
    var row3 = (try conn.row("select " ++ FILES_JSON_COLUMN ++ " from messages m where m.message_id = 'm-1'", .{})).?;
    defer row3.deinit();
    try std.testing.expect(row3.nullableText(0) == null);
}
