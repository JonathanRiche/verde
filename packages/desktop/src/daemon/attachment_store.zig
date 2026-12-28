//! Durable chat-image store and message-scoped image reads.
//!
//! Staged uploads live in a scratch directory the daemon wipes on start, so
//! claimed images are copied here (owner-only) when a turn accepts them. Detached
//! clients (phones, web) then fetch an image only by naming the message that
//! carries it: `chat.attachment.read` never accepts a path, and resolves the
//! file from that message's own durable row — a `verde-attachment:<id>` token
//! maps into this store; a desktop-local absolute path is served as-is only
//! because the row already references it. Attached videos are kept here too and
//! resolve by attachment id within their own chat (`resolveVideo`).

const std = @import("std");
const builtin = @import("builtin");
const zqlite = @import("zqlite");
const attachment_protocol = @import("headless").attachment_protocol;
const image_type = @import("../chat/image_type.zig");
const message_files = @import("message_files.zig");

const log = std.log.scoped(.attachment_store);

pub const METHOD_READ = "chat.attachment.read";
pub const DIR_NAME = attachment_protocol.ATTACHMENT_STORE_DIR_NAME;
comptime {
    std.debug.assert(std.mem.eql(u8, DIR_NAME, image_type.STORE_DIR_NAME));
}
pub const REFERENCE_PREFIX = "verde-attachment:";
/// Largest chunk returned per read (raw bytes, before base64).
pub const MAX_CHUNK_BYTES: usize = 512 * 1024;
pub const MAX_IMAGE_BYTES: usize = 16 * 1024 * 1024;
/// Images older than this are pruned at daemon start.
pub const RETENTION_MS: i64 = 90 * 24 * 60 * 60 * 1000;

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

pub fn storePathAlloc(allocator: std.mem.Allocator, pref_path: []const u8, id: []const u8) ![]u8 {
    if (!validId(id)) return error.InvalidParams;
    return std.fs.path.join(allocator, &.{ pref_path, DIR_NAME, id });
}

/// A queued turn owns a stable copy, independent of upload TTLs and caller files.
/// These copies use the image store's existing retention and private permissions.
/// The copy keeps the source's extension (or, for an extensionless image, the
/// one its bytes name): provider tools type images and files by name.
pub fn snapshotQueuedFile(allocator: std.mem.Allocator, pref_path: []const u8, turn_id: []const u8, index: usize, source: []const u8, reference: ?[]const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(turn_id, &digest, .{});
    const id = if (reference) |value|
        if (std.mem.startsWith(u8, value, REFERENCE_PREFIX))
            try allocator.dupe(u8, value[REFERENCE_PREFIX.len..])
        else
            return error.InvalidParams
    else
        try std.fmt.allocPrint(allocator, "queued-{s}-{d}", .{ std.fmt.bytesToHex(digest[0..16].*, .lower), index });
    defer allocator.free(id);
    var threaded = std.Io.Threaded.init_single_threaded;
    const bare = try storePathAlloc(allocator, pref_path, id);
    defer allocator.free(bare);
    var extension_buffer: [attachment_protocol.MAX_FILE_EXTENSION_BYTES]u8 = undefined;
    const extension: ?[]const u8 = if (std.fs.path.extension(source).len > 1)
        attachment_protocol.fileExtension(std.fs.path.basename(source), &extension_buffer)
    else if (image_type.sniffFile(threaded.io(), source)) |kind|
        kind.extension()
    else
        null;
    const target = if (extension) |ext| try std.fmt.allocPrint(allocator, "{s}.{s}", .{ bare, ext }) else try allocator.dupe(u8, bare);
    errdefer allocator.free(target);
    if (!std.mem.eql(u8, source, target)) {
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(source, cwd, target, threaded.io(), .{
            .make_path = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
        });
    }
    return target;
}

/// Copies a claimed staged image into the durable store. Best effort: a
/// failed copy only means that image has no preview later.
pub fn persistClaimed(allocator: std.mem.Allocator, pref_path: []const u8, id: []const u8, staged_path: []const u8) void {
    if (pref_path.len == 0 or !validId(id)) return;
    persistClaimedOrError(allocator, pref_path, id, staged_path) catch |err| {
        log.warn("could not keep chat image {s}: {s}", .{ id, @errorName(err) });
    };
}

fn persistClaimedOrError(allocator: std.mem.Allocator, pref_path: []const u8, id: []const u8, staged_path: []const u8) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    const dir_path = try std.fs.path.join(allocator, &.{ pref_path, DIR_NAME });
    defer allocator.free(dir_path);
    var dir = try cwd.createDirPathOpen(io, dir_path, .{});
    dir.close(io);
    const target = try storePathAlloc(allocator, pref_path, id);
    defer allocator.free(target);
    const bytes = try cwd.readFileAlloc(io, staged_path, allocator, .limited(MAX_IMAGE_BYTES));
    defer allocator.free(bytes);
    var file = try cwd.createFile(io, target, .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Copies a claimed staged video into the durable store so chats can play it
/// after staging is wiped. Files that are not really videos are left alone.
/// Best effort, like `persistClaimed`.
pub fn persistClaimedVideo(allocator: std.mem.Allocator, pref_path: []const u8, id: []const u8, staged_path: []const u8) void {
    if (pref_path.len == 0 or !validId(id) or sniffVideoFile(staged_path) == null) return;
    const target = storePathAlloc(allocator, pref_path, id) catch return;
    defer allocator.free(target);
    var threaded = std.Io.Threaded.init_single_threaded;
    const cwd = std.Io.Dir.cwd();
    cwd.copyFile(staged_path, cwd, target, threaded.io(), .{
        .make_path = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch |err| log.warn("could not keep chat video {s}: {s}", .{ id, @errorName(err) });
}

fn sniffVideoFile(path: []const u8) ?[]const u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var bytes: [attachment_protocol.VIDEO_SNIFF_BYTES]u8 = undefined;
    const count = file.readPositionalAll(io, &bytes, 0) catch return null;
    return attachment_protocol.sniffVideoMime(bytes[0..count]);
}

pub const Video = struct { path: []u8, mime: []const u8, name: []u8 };

/// The stored video behind attachment `id`, only when a message in the named
/// chat carries it. Null for another chat's id, a file that is not a video,
/// or one no longer kept. Results are owned by `allocator` (an arena).
pub fn resolveVideo(conn: zqlite.Conn, allocator: std.mem.Allocator, pref_path: []const u8, workspace_id: []const u8, local_thread_id: []const u8, id: []const u8) !?Video {
    if (!attachment_protocol.isValidAttachmentId(id)) return error.InvalidParams;
    const reference = try std.mem.concat(allocator, u8, &.{ REFERENCE_PREFIX, id });
    var row = (try conn.row(
        "select f.mime, f.name from message_files f join messages m on m.message_id = f.message_id join threads t on t.id = m.thread_id join workspaces w on w.id = t.workspace_id where f.workspace_id = ?1 and f.thread_id = ?2 and w.workspace_id = ?1 and t.local_thread_id = ?2 and f.path = ?3",
        .{ workspace_id, local_thread_id, reference },
    )) orelse return null;
    defer row.deinit();
    if (!attachment_protocol.labelledVideo(row.text(0), row.text(1))) return null;
    const path = try storePathAlloc(allocator, pref_path, id);
    const mime = sniffVideoFile(path) orelse return null;
    return .{ .path = path, .mime = mime, .name = try allocator.dupe(u8, row.text(1)) };
}

/// Deletes stored images and videos older than the retention window.
pub fn prune(allocator: std.mem.Allocator, pref_path: []const u8, now_ms: i64) void {
    if (pref_path.len == 0) return;
    const dir_path = std.fs.path.join(allocator, &.{ pref_path, DIR_NAME }) catch return;
    defer allocator.free(dir_path);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const modified_ms: i64 = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms));
        if (now_ms - modified_ms > RETENTION_MS) dir.deleteFile(io, entry.name) catch {};
    }
}

pub const Resolved = struct {
    path: []u8,
    mime: []u8,
};

pub const ExtraImage = struct { path: []const u8 = "", mime: []const u8 = "", byte_size: usize = 0, attachment_id: ?[]const u8 = null };

/// Finds image `index` of a message in a thread and maps it to a readable
/// file. Null when the message, image, or stored bytes do not exist.
pub fn resolveForMessage(
    conn: zqlite.Conn,
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    message_id: []const u8,
    index: usize,
) !?Resolved {
    var row = (try conn.row(
        "select m.image_path, m.image_mime, m.extra_images_json from messages m join threads t on t.id = m.thread_id join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2 and m.message_id = ?3",
        .{ workspace_id, local_thread_id, message_id },
    )) orelse return null;
    defer row.deinit();

    var path: ?[]const u8 = null;
    var mime: []const u8 = "";
    var position: usize = 0;
    if (row.nullableText(0)) |first| {
        if (first.len > 0) {
            if (index == 0) {
                path = first;
                mime = row.nullableText(1) orelse "";
            }
            position = 1;
        }
    }
    var parsed: ?std.json.Parsed([]ExtraImage) = null;
    defer if (parsed) |*value| value.deinit();
    if (path == null) {
        if (row.nullableText(2)) |raw| if (raw.len > 0) {
            parsed = std.json.parseFromSlice([]ExtraImage, allocator, raw, .{ .ignore_unknown_fields = true }) catch null;
            if (parsed) |value| {
                if (index >= position and index - position < value.value.len) {
                    const extra = value.value[index - position];
                    path = extra.path;
                    mime = extra.mime;
                }
            }
        };
    }
    const reference = path orelse return null;
    if (mime.len > 0 and !std.mem.startsWith(u8, mime, "image/")) return null;
    const file_path = if (std.mem.startsWith(u8, reference, REFERENCE_PREFIX))
        storePathAlloc(allocator, pref_path, reference[REFERENCE_PREFIX.len..]) catch return null
    else if (std.fs.path.isAbsolute(reference))
        try allocator.dupe(u8, reference)
    else
        return null;
    errdefer allocator.free(file_path);
    return .{ .path = file_path, .mime = try allocator.dupe(u8, if (mime.len > 0) mime else "image/png") };
}

pub const Chunk = struct {
    total: usize,
    data: []u8,
};

/// Reads up to `length` bytes at `offset` (bounded by MAX_CHUNK_BYTES).
pub fn readChunk(allocator: std.mem.Allocator, path: []const u8, offset: usize, length: usize) !Chunk {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const total: usize = @intCast(stat.size);
    if (total > MAX_IMAGE_BYTES) return error.FileTooBig;
    if (offset > total) return error.InvalidParams;
    const want = @min(@min(length, MAX_CHUNK_BYTES), total - offset);
    const data = try allocator.alloc(u8, want);
    errdefer allocator.free(data);
    var reader_buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);
    try reader.seekTo(offset);
    try reader.interface.readSliceAll(data);
    return .{ .total = total, .data = data };
}

test "message images resolve only through their own message row" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("create table workspaces (id integer primary key, workspace_id text)");
    try conn.execNoArgs("create table threads (id integer primary key, workspace_id integer, local_thread_id text)");
    try conn.execNoArgs("create table messages (id integer primary key, thread_id integer, message_id text, image_path text, image_mime text, extra_images_json text)");
    try conn.execNoArgs("insert into workspaces values (1,'ws')");
    try conn.execNoArgs("insert into threads values (1,1,'chat-1')");
    try conn.execNoArgs(
        \\insert into messages values (1,1,'m1','verde-attachment:abc123','image/jpeg','[{"path":"/home/me/pic.png","mime":"image/png","byte_size":4}]'),
        \\ (2,1,'m2',null,null,'[{"path":"relative.png","mime":"image/png"},{"path":"/etc/passwd","mime":"text/plain"}]')
    );
    const first = (try resolveForMessage(conn, allocator, "/pref", "ws", "chat-1", "m1", 0)).?;
    defer allocator.free(first.path);
    defer allocator.free(first.mime);
    try std.testing.expectEqualStrings("/pref/attachment-store/abc123", first.path);
    try std.testing.expectEqualStrings("image/jpeg", first.mime);
    const second = (try resolveForMessage(conn, allocator, "/pref", "ws", "chat-1", "m1", 1)).?;
    defer allocator.free(second.path);
    defer allocator.free(second.mime);
    try std.testing.expectEqualStrings("/home/me/pic.png", second.path);
    try std.testing.expect((try resolveForMessage(conn, allocator, "/pref", "ws", "chat-1", "m1", 2)) == null);
    try std.testing.expect((try resolveForMessage(conn, allocator, "/pref", "ws", "chat-1", "m2", 0)) == null); // relative path
    try std.testing.expect((try resolveForMessage(conn, allocator, "/pref", "ws", "chat-1", "m2", 1)) == null); // not an image
    try std.testing.expect((try resolveForMessage(conn, allocator, "/pref", "ws", "other", "m1", 0)) == null);
    try std.testing.expectError(error.InvalidParams, storePathAlloc(allocator, "/pref", "../escape"));
}

test "attached videos resolve only by id within their own chat" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const mp4 = "\x00\x00\x00\x18ftypisom rest of the clip";
    const clip = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const html = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const gone = "cccccccccccccccccccccccccccccccc";
    try tmp.dir.writeFile(io, .{ .sub_path = "staged.mp4", .data = mp4 });
    try tmp.dir.writeFile(io, .{ .sub_path = "staged.html", .data = "<html>not a clip</html>" });
    persistClaimedVideo(arena, root, clip, try std.fs.path.join(arena, &.{ root, "staged.mp4" }));
    persistClaimedVideo(arena, root, html, try std.fs.path.join(arena, &.{ root, "staged.html" }));
    persistClaimedVideo(arena, root, "../escape", try std.fs.path.join(arena, &.{ root, "staged.mp4" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, DIR_NAME ++ "/" ++ html, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escape", .{}));
    // Even stored bytes are refused unless both the label and the bytes say video.
    try tmp.dir.writeFile(io, .{ .sub_path = DIR_NAME ++ "/" ++ html, .data = "<html>not a clip</html>" });

    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("create table workspaces (id integer primary key, workspace_id text)");
    try conn.execNoArgs("create table threads (id integer primary key, workspace_id integer, local_thread_id text)");
    try conn.execNoArgs("create table messages (id integer primary key, thread_id integer, message_id text)");
    try message_files.initialize(conn);
    try conn.execNoArgs("insert into workspaces values (1,'ws'),(2,'ws2')");
    try conn.execNoArgs("insert into threads values (1,1,'chat-1'),(2,1,'chat-2'),(3,2,'chat-1')");
    try conn.execNoArgs("insert into messages values (1,1,'m1'),(2,2,'m2')");
    try message_files.record(conn, "m1", "ws", "chat-1", &.{
        .{ .path = REFERENCE_PREFIX ++ clip, .name = "Trip.mp4", .mime = "video/mp4", .byte_size = mp4.len },
        .{ .path = REFERENCE_PREFIX ++ html, .name = "page.mp4", .mime = "video/mp4", .byte_size = 1 },
        .{ .path = REFERENCE_PREFIX ++ gone, .name = "old.mp4", .mime = "video/mp4", .byte_size = 1 },
    }, 0);
    try message_files.record(conn, "m2", "ws", "chat-2", &.{.{ .path = REFERENCE_PREFIX ++ "dddddddddddddddddddddddddddddddd", .name = "q.pdf", .mime = "application/pdf", .byte_size = 1 }}, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = DIR_NAME ++ "/" ++ "dddddddddddddddddddddddddddddddd", .data = mp4 });

    const video = (try resolveVideo(conn, arena, root, "ws", "chat-1", clip)).?;
    try std.testing.expectEqualStrings("video/mp4", video.mime);
    try std.testing.expectEqualStrings("Trip.mp4", video.name);
    try std.testing.expectEqualStrings(mp4, try std.Io.Dir.cwd().readFileAlloc(io, video.path, arena, .limited(1024)));
    // Another chat, the same chat id in another workspace, and unknown ids.
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws", "chat-2", clip) == null);
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws2", "chat-1", clip) == null);
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws", "chat-1", "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee") == null);
    // Not a video: by bytes, by label; and a copy that was pruned.
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws", "chat-1", html) == null);
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws", "chat-2", "dddddddddddddddddddddddddddddddd") == null);
    try std.testing.expect(try resolveVideo(conn, arena, root, "ws", "chat-1", gone) == null);
    for ([_][]const u8{ "../../../../etc/passwd", "../" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "/etc/passwd", "", clip ++ "/.." }) |id|
        try std.testing.expectError(error.InvalidParams, resolveVideo(conn, arena, root, "ws", "chat-1", id));
}

test "queued snapshots keep an extension providers can type" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "staged.png", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" });
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy", .data = "RIFF\x24\x00\x00\x00WEBPVP8 " });
    try tmp.dir.writeFile(io, .{ .sub_path = "Report.PDF", .data = "%PDF-1.7" });
    const Case = struct { source: []const u8, reference: ?[]const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .source = "staged.png", .reference = REFERENCE_PREFIX ++ "abc123", .want = "abc123.png" },
        .{ .source = "legacy", .reference = null, .want = "queued-" },
        .{ .source = "Report.PDF", .reference = null, .want = "queued-" },
    };
    const suffixes = [_][]const u8{ ".png", ".webp", ".pdf" };
    for (cases, suffixes, 0..) |case, suffix, index| {
        const source = try std.fs.path.join(allocator, &.{ root, case.source });
        defer allocator.free(source);
        const target = try snapshotQueuedFile(allocator, root, "turn-1", index, source, case.reference);
        defer allocator.free(target);
        const name = std.fs.path.basename(target);
        try std.testing.expect(std.mem.startsWith(u8, name, case.want));
        try std.testing.expect(std.mem.endsWith(u8, name, suffix));
        const copied = try std.Io.Dir.cwd().readFileAlloc(io, target, allocator, .limited(1024));
        defer allocator.free(copied);
        const original = try std.Io.Dir.cwd().readFileAlloc(io, source, allocator, .limited(1024));
        defer allocator.free(original);
        try std.testing.expectEqualStrings(original, copied);
    }
}
