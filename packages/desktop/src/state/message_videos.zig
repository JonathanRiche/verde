//! Videos a user attached to a stored message (`files` on `chat.message.list`
//! and thread fetches), kept in a side table keyed by message id like
//! `message_reactions`. Only references into the runtime's attachment store
//! are kept, never a path. Bounded; filled from worker and render threads.

const std = @import("std");
const headless = @import("headless");
const state_sync = @import("sync.zig");
const companion_roster = @import("companion_roster.zig");
const media_previews = @import("media_previews.zig");

const attachments = headless.attachment_protocol;
pub const MAX_PER_MESSAGE = media_previews.MAX_PER_MESSAGE;
const MAX_MESSAGES: usize = 2048;

pub const Video = struct {
    id: [attachments.ATTACHMENT_ID_LENGTH]u8 = undefined,
    name: companion_roster.Text(attachments.MAX_ATTACHMENT_NAME_BYTES) = .{},
};

pub const Videos = struct {
    items: [MAX_PER_MESSAGE]Video = undefined,
    count: usize = 0,

    pub fn slice(self: *const Videos) []const Video {
        return self.items[0..self.count];
    }

    fn add(self: *Videos, path: []const u8, name: []const u8, mime: []const u8) void {
        if (self.count == self.items.len) return;
        const id = attachments.referenceAttachmentId(path) orelse return;
        if (!isVideo(name, mime)) return;
        var video: Video = .{};
        @memcpy(&video.id, id);
        // The name becomes a file name when the video is opened.
        video.name.set(if (attachments.isValidAttachmentName(name)) name else "Video");
        self.items[self.count] = video;
        self.count += 1;
    }
};

var mutex: state_sync.Mutex = .{};
var map: std.StringHashMapUnmanaged([]Video) = .empty;

pub fn isVideo(name: []const u8, mime: []const u8) bool {
    for ([_][]const u8{ "video/mp4", "video/x-m4v", "video/quicktime", "video/webm" }) |known| {
        if (std.ascii.eqlIgnoreCase(mime, known)) return true;
    }
    return std.ascii.eqlIgnoreCase(mime, "application/octet-stream") and media_previews.kindForPath(name) == .video;
}

pub fn note(message_id: []const u8, files: []const headless.store.MessageFile) void {
    var videos: Videos = .{};
    for (files) |file| videos.add(file.path, file.name, file.mime);
    set(message_id, &videos);
}

/// `note` for a raw JSON `files` array.
pub fn noteJson(message_id: []const u8, value: ?std.json.Value) void {
    var videos: Videos = .{};
    if (value) |files| if (files == .array) for (files.array.items) |file| {
        if (file != .object) continue;
        videos.add(text(file.object, "path"), text(file.object, "name"), text(file.object, "mime"));
    };
    set(message_id, &videos);
}

fn text(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

pub fn get(message_id: ?[]const u8) Videos {
    const id = message_id orelse return .{};
    mutex.lock();
    defer mutex.unlock();
    var videos: Videos = .{};
    const known = map.get(id) orelse return videos;
    @memcpy(videos.items[0..known.len], known);
    videos.count = known.len;
    return videos;
}

/// A sent message's files never change, so the first copy stands.
fn set(message_id: []const u8, videos: *const Videos) void {
    if (message_id.len == 0 or videos.count == 0) return;
    const page = std.heap.page_allocator;
    mutex.lock();
    defer mutex.unlock();
    if (map.contains(message_id)) return;
    if (map.count() >= MAX_MESSAGES) clearLocked();
    const key = page.dupe(u8, message_id) catch return;
    const owned = page.dupe(Video, videos.slice()) catch return page.free(key);
    map.put(page, key, owned) catch {
        page.free(key);
        page.free(owned);
    };
}

pub fn reset() void {
    mutex.lock();
    defer mutex.unlock();
    clearLocked();
}

fn clearLocked() void {
    const page = std.heap.page_allocator;
    var it = map.iterator();
    while (it.next()) |entry| {
        page.free(entry.key_ptr.*);
        page.free(entry.value_ptr.*);
    }
    map.clearAndFree(page);
}

test "only stored video references of a message are kept" {
    reset();
    defer reset();
    const id = "0123456789abcdef0123456789abcdef";
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"path":"verde-attachment:0123456789abcdef0123456789abcdef","name":"Trip.MP4","mime":"application/octet-stream"},
        \\ {"path":"verde-attachment:1123456789abcdef0123456789abcdef","name":"../evil.mov","mime":"video/quicktime"},
        \\ {"path":"verde-attachment:2123456789abcdef0123456789abcdef","name":"notes.pdf","mime":"application/pdf"},
        \\ {"path":"verde-attachment:../../etc/passwd","name":"a.mp4","mime":"video/mp4"},
        \\ {"path":"/etc/clip.mp4","name":"clip.mp4","mime":"video/mp4"}, 7]
    , .{});
    defer parsed.deinit();
    noteJson("m1", parsed.value);
    const videos = get("m1");
    try std.testing.expectEqual(@as(usize, 2), videos.count);
    try std.testing.expectEqualStrings(id, &videos.items[0].id);
    try std.testing.expectEqualStrings("Trip.MP4", videos.items[0].name.slice());
    try std.testing.expectEqualStrings("Video", videos.items[1].name.slice());
    try std.testing.expectEqual(@as(usize, 0), get("m2").count);
    try std.testing.expectEqual(@as(usize, 0), get(null).count);
}
