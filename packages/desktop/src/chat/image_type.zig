//! Image type detection shared by the chat store and every provider.
//!
//! Stored chat images may not carry a file extension (the durable
//! attachment store names files by id), and an extension can also be wrong.
//! The file's leading bytes decide the media type; the extension is only a
//! fallback. Provider CLIs that read images with their own tools (Claude's
//! Read, Codex's local images) still pick the type from the name, so
//! `providerPathAlloc` hands them a path whose extension matches the bytes.

const std = @import("std");
const builtin = @import("builtin");

/// Bytes needed to recognize every supported format.
pub const SNIFF_BYTES: usize = 12;

pub const Kind = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mime(self: Kind) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }

    /// Canonical extension without the dot.
    pub fn extension(self: Kind) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpg",
            .gif => "gif",
            .webp => "webp",
        };
    }
};

/// Recognizes PNG, JPEG, GIF and WebP from their magic bytes.
pub fn sniff(bytes: []const u8) ?Kind {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return .gif;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}

/// Type named by a path's extension (case-insensitive), if supported.
pub fn fromExtension(path: []const u8) ?Kind {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return .png;
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return .jpeg;
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return .gif;
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return .webp;
    return null;
}

/// Magic bytes first, extension second. For callers that already hold the bytes.
pub fn mimeFor(path: []const u8, bytes: []const u8) ?[]const u8 {
    const kind = sniff(bytes) orelse fromExtension(path) orelse return null;
    return kind.mime();
}

/// Reads only the file's leading bytes to detect its type.
pub fn sniffFile(io: std.Io, path: []const u8) ?Kind {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var head: [SNIFF_BYTES]u8 = undefined;
    var reader_buffer: [64]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);
    const len = reader.interface.readSliceShort(&head) catch return null;
    return sniff(head[0..len]);
}

/// Magic bytes first, extension second, reading the file when needed.
pub fn fileMime(io: std.Io, path: []const u8) ?[]const u8 {
    const kind = sniffFile(io, path) orelse fromExtension(path) orelse return null;
    return kind.mime();
}

/// Directory (under the daemon's pref path) of Verde's durable chat images,
/// whose files are named by id and may lack an extension.
pub const STORE_DIR_NAME = "attachment-store";

/// Path to hand a provider for an image. A path whose extension already
/// matches its bytes is returned as-is (duplicated). An image in Verde's own
/// attachment store without that extension gets an owner-only sibling copy
/// `<path>.<ext>`, reused when it already exists; files elsewhere belong to
/// the user and are never copied beside. Anything unrecognized or unreadable
/// is returned unchanged so the provider rejects it visibly.
pub fn providerPathAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const parent = std.fs.path.dirname(path) orelse return allocator.dupe(u8, path);
    if (!std.mem.eql(u8, std.fs.path.basename(parent), STORE_DIR_NAME)) return allocator.dupe(u8, path);
    const kind = sniffFile(io, path) orelse return allocator.dupe(u8, path);
    if (fromExtension(path) == kind) return allocator.dupe(u8, path);
    const target = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ path, kind.extension() });
    errdefer allocator.free(target);
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, target, .{})) |_| return target else |_| {}
    cwd.copyFile(path, cwd, target, io, .{
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch |err| {
        std.log.scoped(.image_type).warn("could not add an extension to chat image {s}: {s}", .{ path, @errorName(err) });
        allocator.free(target);
        return allocator.dupe(u8, path);
    };
    return target;
}

const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
const jpeg_bytes = "\xff\xd8\xff\xe0\x00\x10JFIF\x00";
const gif_bytes = "GIF89a\x01\x00\x01\x00\x00\x00";
const webp_bytes = "RIFF\x24\x00\x00\x00WEBPVP8 ";

test "image types come from magic bytes before extensions" {
    try std.testing.expectEqual(Kind.png, sniff(png_bytes).?);
    try std.testing.expectEqual(Kind.jpeg, sniff(jpeg_bytes).?);
    try std.testing.expectEqual(Kind.gif, sniff(gif_bytes).?);
    try std.testing.expectEqual(Kind.gif, sniff("GIF87a").?);
    try std.testing.expectEqual(Kind.webp, sniff(webp_bytes).?);
    try std.testing.expect(sniff("RIFF\x24\x00\x00\x00WAVE") == null);
    try std.testing.expect(sniff("hello world!") == null);
    try std.testing.expect(sniff("") == null);
    try std.testing.expectEqual(Kind.jpeg, fromExtension("/a/B.JPEG").?);
    try std.testing.expect(fromExtension("/a/96e57367ae87d2b3ef9923890c365f5a") == null);
    // Bytes win over a misleading name; the name is the fallback.
    try std.testing.expectEqualStrings("image/jpeg", mimeFor("/a/pic.png", jpeg_bytes).?);
    try std.testing.expectEqualStrings("image/webp", mimeFor("/a/96e57367", webp_bytes).?);
    try std.testing.expectEqualStrings("image/gif", mimeFor("/a/pic.gif", "").?);
    try std.testing.expect(mimeFor("/a/noext", "plain text") == null);
}

test "provider image paths gain an extension matching their bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_root);
    try tmp.dir.createDirPath(io, STORE_DIR_NAME);
    try tmp.dir.writeFile(io, .{ .sub_path = "user-shot", .data = png_bytes });
    const outside = try std.fs.path.join(allocator, &.{ tmp_root, "user-shot" });
    defer allocator.free(outside);
    const outside_path = try providerPathAlloc(allocator, io, outside);
    defer allocator.free(outside_path);
    try std.testing.expectEqualStrings(outside, outside_path);
    const root = try std.fs.path.join(allocator, &.{ tmp_root, STORE_DIR_NAME });
    defer allocator.free(root);
    var store = try tmp.dir.openDir(io, STORE_DIR_NAME, .{});
    defer store.close(io);

    const Case = struct { name: []const u8, bytes: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .name = "png-noext", .bytes = png_bytes, .want = "png-noext.png" },
        .{ .name = "jpeg-noext", .bytes = jpeg_bytes, .want = "jpeg-noext.jpg" },
        .{ .name = "webp-noext", .bytes = webp_bytes, .want = "webp-noext.webp" },
        .{ .name = "gif-noext", .bytes = gif_bytes, .want = "gif-noext.gif" },
        .{ .name = "shot.png", .bytes = png_bytes, .want = "shot.png" },
        .{ .name = "photo.JPEG", .bytes = jpeg_bytes, .want = "photo.JPEG" },
        .{ .name = "anim.webp", .bytes = webp_bytes, .want = "anim.webp" },
        .{ .name = "loop.gif", .bytes = gif_bytes, .want = "loop.gif" },
        .{ .name = "lying.png", .bytes = jpeg_bytes, .want = "lying.png.jpg" },
        .{ .name = "notes", .bytes = "just some text", .want = "notes" },
    };
    for (cases) |case| {
        try store.writeFile(io, .{ .sub_path = case.name, .data = case.bytes });
        const source = try std.fs.path.join(allocator, &.{ root, case.name });
        defer allocator.free(source);
        const got = try providerPathAlloc(allocator, io, source);
        defer allocator.free(got);
        const want = try std.fs.path.join(allocator, &.{ root, case.want });
        defer allocator.free(want);
        try std.testing.expectEqualStrings(want, got);
        const copied = try std.Io.Dir.cwd().readFileAlloc(io, got, allocator, .limited(1024));
        defer allocator.free(copied);
        try std.testing.expectEqualStrings(case.bytes, copied);
        // A second send reuses the sibling copy.
        const again = try providerPathAlloc(allocator, io, source);
        defer allocator.free(again);
        try std.testing.expectEqualStrings(want, again);
    }
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    const unchanged = try providerPathAlloc(allocator, io, missing);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(missing, unchanged);
}
