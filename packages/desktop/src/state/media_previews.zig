//! Image and video previews for files a chat message links to.
//!
//! The transcript asks for a file with `touch` while it measures and draws
//! rows. Nothing blocks the UI thread: a short-lived worker checks that the
//! path is a regular file inside the workspace root (symlinks resolved), and
//! a second pass, only once the tile is drawn, decodes and downsizes it.
//! `poll` reaps workers and uploads textures between frames, so a row's height
//! never changes between being measured and drawn; `revision` changes when a
//! tile appears or disappears and feeds the transcript layout key.
//!
//! Decoding: stb for images. ffmpeg, then macOS Quick Look, covers what stb
//! cannot read (WebP) and video posters. Without either tool a video keeps a
//! plain tile and an undecodable image has none. Nothing is cached on disk.

const std = @import("std");
const builtin = @import("builtin");
const loop_wakeup = @import("loop_wakeup");
const headless = @import("headless");
const process_env = @import("../platform/env.zig");
const stb_image = @import("../media/stb_image.zig");
const chat_markdown = @import("../ui/chat_markdown.zig");
const utils = @import("../utils.zig");
const CachedImageTexture = @import("ui_types.zig").CachedImageTexture;

const page = std.heap.page_allocator;

/// Owner only; Windows folders take the access list of their parent.
const PRIVATE_DIR_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

pub const MAX_PER_MESSAGE: usize = 12;
const MAX_JOBS: usize = 2;
const MAX_IMAGE_FILE_BYTES: u64 = 16 * 1024 * 1024;
/// Largest image stb may expand to RGBA (64 MP = 256 MB while decoding).
const MAX_IMAGE_PIXELS: u64 = 64 * 1024 * 1024;
/// Decoded thumbnails fit this box: a 240x160 tile at 2.67x scale.
const THUMB_W: u32 = 640;
const THUMB_H: u32 = 427;
const MAX_TEXTURE_BYTES: usize = 24 * 1024 * 1024;
const TOOL_TIMEOUT_MS: i64 = 5_000;
/// An entry left alone this long is checked for a changed file when it is
/// next touched.
const STALE_MS: i64 = 5_000;
/// How long a missing or unreadable file is remembered.
const MISS_MS: i64 = 60_000;
/// A texture used this recently is never evicted.
const IN_USE_MS: i64 = 2_000;

pub const Kind = enum { image, video };

pub const Status = enum {
    /// Not known to exist yet, or no preview is possible: no tile.
    hidden,
    /// Exists; decoded once drawn.
    present,
    /// `texture` is valid.
    ready,
    /// A video without a poster.
    plain,
};

const Stamp = struct { size: u64 = 0, mtime_ns: i96 = 0 };

pub const Entry = struct {
    /// Normalized absolute path and the workspace root holding it.
    path: [:0]u8,
    root: []u8,
    /// Shown name of an attached video, whose stored file is named by id.
    name: []u8 = &.{},
    kind: Kind,
    status: Status = .hidden,
    texture: CachedImageTexture = .{},
    duration_s: ?f64 = null,
    stamp: Stamp = .{},
    checked_ms: ?i64 = null,
    used_ms: i64 = 0,
    /// Queued or running: at most one job per entry.
    busy: bool = false,

    pub fn label(self: *const Entry) []const u8 {
        return if (self.name.len > 0) self.name else std.fs.path.basename(self.path);
    }

    fn textureBytes(self: *const Entry) usize {
        if (!self.texture.valid) return 0;
        return @as(usize, @intCast(self.texture.width)) * @as(usize, @intCast(self.texture.height)) * 4;
    }
};

const JobKind = enum { probe, load };

const Pixels = struct { rgba: []u8, w: u32, h: u32 };

const Job = struct {
    kind: JobKind,
    entry: *Entry,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    stamp: ?Stamp = null,
    pixels: ?Pixels = null,
    duration_s: ?f64 = null,

    fn main(self: *Job) void {
        switch (self.kind) {
            .probe => self.stamp = probe(self.entry.path, self.entry.root, self.entry.kind),
            .load => load(self),
        }
        self.done.store(true, .release);
        loop_wakeup.notify();
    }
};

const Queued = struct { kind: JobKind, entry: *Entry };

pub const State = struct {
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    queue: std.ArrayList(Queued) = .empty,
    jobs: std.ArrayList(*Job) = .empty,
    /// Changes whenever some tile appears or disappears.
    revision: u64 = 0,
    /// Horizontal strip offsets by message key.
    scroll: std.AutoHashMapUnmanaged(u64, f32) = .empty,

    /// Joins the workers (bounded by the tool timeout). Textures are left to
    /// the GPU teardown.
    pub fn deinit(self: *State) void {
        for (self.jobs.items) |job| {
            job.thread.join();
            if (job.pixels) |pixels| page.free(pixels.rgba);
            page.destroy(job);
        }
        self.jobs.deinit(page);
        self.queue.deinit(page);
        self.scroll.deinit(page);
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            page.free(entry.*.path);
            page.free(entry.*.root);
            page.free(entry.*.name);
            page.destroy(entry.*);
        }
        self.entries.deinit(page);
        self.* = .{};
    }

    /// The entry for `path`, creating and checking it as needed. `status`
    /// never changes here, only in `poll`.
    pub fn touch(self: *State, path: []const u8, root: []const u8, kind: Kind, now_ms: i64) ?*Entry {
        const entry = self.entries.get(path) orelse blk: {
            const created = page.create(Entry) catch return null;
            const owned = page.dupeSentinel(u8, path, 0) catch {
                page.destroy(created);
                return null;
            };
            const owned_root = page.dupe(u8, root) catch {
                page.free(owned);
                page.destroy(created);
                return null;
            };
            created.* = .{ .path = owned, .root = owned_root, .kind = kind };
            self.entries.put(page, owned, created) catch {
                page.free(owned);
                page.free(owned_root);
                page.destroy(created);
                return null;
            };
            break :blk created;
        };
        const due = if (entry.checked_ms) |checked|
            if (entry.status == .hidden) now_ms - checked > MISS_MS else now_ms - entry.used_ms > STALE_MS and now_ms - checked > STALE_MS
        else
            true;
        entry.used_ms = now_ms;
        if (due) self.enqueue(.probe, entry);
        return entry;
    }

    /// The entry for image or video `id` in the attachment store under `pref_path`.
    pub fn touchStored(self: *State, pref_path: []const u8, id: []const u8, kind: Kind, name: []const u8, now_ms: i64) ?*Entry {
        const separator = [_]u8{std.fs.path.sep};
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{
            std.mem.trimEnd(u8, pref_path, "/\\"), separator, headless.attachment_protocol.ATTACHMENT_STORE_DIR_NAME,
        }) catch return null;
        const path = std.fmt.bufPrint(buf[root.len..], "{s}{s}{s}", .{ root, separator, id }) catch return null;
        const entry = self.touch(path, root, kind, now_ms) orelse return null;
        if (entry.name.len == 0) entry.name = page.dupe(u8, name) catch &.{};
        return entry;
    }

    /// Called for tiles on screen: decode now.
    pub fn want(self: *State, entry: *Entry) void {
        if (entry.status == .present) self.enqueue(.load, entry);
    }

    fn enqueue(self: *State, kind: JobKind, entry: *Entry) void {
        if (entry.busy) return;
        self.queue.append(page, .{ .kind = kind, .entry = entry }) catch return;
        entry.busy = true;
        self.startJobs();
    }

    fn startJobs(self: *State) void {
        while (self.jobs.items.len < MAX_JOBS and self.queue.items.len > 0) {
            const next = self.queue.orderedRemove(0);
            const job = page.create(Job) catch {
                next.entry.busy = false;
                return;
            };
            job.* = .{ .kind = next.kind, .entry = next.entry };
            self.jobs.append(page, job) catch {
                page.destroy(job);
                next.entry.busy = false;
                return;
            };
            job.thread = std.Thread.spawn(.{}, Job.main, .{job}) catch {
                _ = self.jobs.pop();
                page.destroy(job);
                next.entry.busy = false;
                return;
            };
        }
    }
};

/// Applies finished work. Call between frames only.
pub fn poll(self: anytype, now_ms: i64) void {
    const state: *State = &self.media_previews;
    var changed = false;
    var index: usize = 0;
    while (index < state.jobs.items.len) {
        const job = state.jobs.items[index];
        if (!job.done.load(.acquire)) {
            index += 1;
            continue;
        }
        _ = state.jobs.orderedRemove(index);
        job.thread.join();
        apply(self, job, now_ms);
        if (job.pixels) |pixels| page.free(pixels.rgba);
        page.destroy(job);
        changed = true;
    }
    if (!changed) return;
    state.startJobs();
    evict(self, now_ms);
    self.markDirty();
}

fn apply(self: anytype, job: *Job, now_ms: i64) void {
    const entry = job.entry;
    entry.busy = false;
    entry.checked_ms = now_ms;
    switch (job.kind) {
        .probe => {
            const stamp = job.stamp orelse return setStatus(self, entry, .hidden);
            const same = stamp.size == entry.stamp.size and stamp.mtime_ns == entry.stamp.mtime_ns;
            // An unreadable image stays hidden until the file changes.
            if (same) return;
            entry.stamp = stamp;
            setStatus(self, entry, .present);
        },
        .load => {
            entry.duration_s = job.duration_s;
            if (job.pixels) |pixels| {
                if (self.uploadRgbaTexture(pixels.w, pixels.h, pixels.rgba)) |texture| {
                    setStatus(self, entry, .ready);
                    entry.texture = texture;
                    return;
                }
            }
            setStatus(self, entry, if (entry.kind == .video) .plain else .hidden);
        },
    }
}

/// Moves `entry` to `status`, dropping any texture it held.
fn setStatus(self: anytype, entry: *Entry, status: Status) void {
    if ((entry.status == .hidden) != (status == .hidden)) self.media_previews.revision +%= 1;
    if (entry.texture.valid) self.releaseTexture(entry.texture.texture_id);
    entry.texture = .{};
    if (status == .hidden) {
        // Forget the stamp of a vanished file so its return is noticed.
        if (entry.status != .present) entry.stamp = .{};
    }
    entry.status = status;
}

/// Drops the least recently used textures above the budget. Those entries
/// keep their tile and decode again when drawn.
fn evict(self: anytype, now_ms: i64) void {
    const state: *State = &self.media_previews;
    while (true) {
        var total: usize = 0;
        var oldest: ?*Entry = null;
        var it = state.entries.valueIterator();
        while (it.next()) |value| {
            const entry = value.*;
            if (entry.textureBytes() == 0) continue;
            total += entry.textureBytes();
            if (now_ms - entry.used_ms < IN_USE_MS) continue;
            if (oldest == null or entry.used_ms < oldest.?.used_ms) oldest = entry;
        }
        if (total <= MAX_TEXTURE_BYTES) return;
        setStatus(self, oldest orelse return, .present);
    }
}

// ------------------------------------------------------------------
// Paths in messages
// ------------------------------------------------------------------

const image_exts = [_][]const u8{ "png", "jpg", "jpeg", "webp", "gif", "bmp" };
const video_exts = [_][]const u8{ "mp4", "m4v", "mov", "webm" };

pub fn kindForPath(path: []const u8) ?Kind {
    const dotted = std.fs.path.extension(path);
    if (dotted.len < 2) return null;
    for (image_exts) |ext| if (std.ascii.eqlIgnoreCase(ext, dotted[1..])) return .image;
    for (video_exts) |ext| if (std.ascii.eqlIgnoreCase(ext, dotted[1..])) return .video;
    return null;
}

/// Cheap test that spares most messages the walk over their markdown.
pub fn mayMentionMedia(body: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, from, '.')) |dot| {
        const rest = body[dot + 1 ..];
        for (image_exts ++ video_exts) |ext| {
            if (std.ascii.startsWithIgnoreCase(rest, ext)) return true;
        }
        from = dot + 1;
    }
    return false;
}

/// Media files linked from `view` (markdown links and inline-code paths, not
/// fenced code), as written, in order.
pub fn collectReferences(view: chat_markdown.BodyView, out: *[MAX_PER_MESSAGE * 2][]const u8) [][]const u8 {
    var count: usize = 0;
    for (view.blocks) |block| switch (block) {
        .text => |text| collectRuns(text.runs, out, &count),
        .table => |table| {
            for (table.header.cells) |cell| collectRuns(cell.runs, out, &count);
            for (table.rows) |row| for (row.cells) |cell| collectRuns(cell.runs, out, &count);
        },
        .blank, .fenced_code, .thematic_break => {},
    };
    return out[0..count];
}

fn collectRuns(runs: []const chat_markdown.InlineRunView, out: *[MAX_PER_MESSAGE * 2][]const u8, count: *usize) void {
    for (runs) |run| switch (run) {
        .text => |text| {
            const href = text.href orelse continue;
            const path = localPath(href) orelse continue;
            // A link whose label mixes styles is several runs.
            for (out[0..count.*]) |seen| {
                if (std.mem.eql(u8, seen, path)) break;
            } else {
                if (count.* == out.len) return;
                out[count.*] = path;
                count.* += 1;
            }
        },
        .line_break => {},
    };
}

/// The media file a link names, without its line suffix, or null for web
/// links and other files. Same spelling rules as opening the link.
fn localPath(href: []const u8) ?[]const u8 {
    var path = std.mem.trim(u8, href, &std.ascii.whitespace);
    if (std.mem.startsWith(u8, path, "file://localhost/")) {
        path = path["file://localhost".len..];
    } else if (std.mem.startsWith(u8, path, "file:///")) {
        path = path["file://".len..];
    } else if (std.mem.indexOf(u8, path, "://") != null) return null;
    path = utils.parseFileReference(path).path;
    return if (kindForPath(path) == null) null else path;
}

// ------------------------------------------------------------------
// Workers
// ------------------------------------------------------------------

/// The file's identity when it is a regular file under `root` once symlinks
/// are resolved, and small enough to preview.
fn probe(path: []const u8, root: []const u8, kind: Kind) ?Stamp {
    var threaded = std.Io.Threaded.init(page, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = path_buf[0 .. cwd.realPathFile(io, path, &path_buf) catch return null];
    const real_root = std.mem.trimEnd(u8, root_buf[0 .. cwd.realPathFile(io, root, &root_buf) catch return null], "/\\");
    if (!std.mem.startsWith(u8, real, real_root)) return null;
    if (real.len <= real_root.len or !std.fs.path.isSep(real[real_root.len])) return null;
    const stat = cwd.statFile(io, real, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file or stat.size == 0) return null;
    if (kind == .image and stat.size > MAX_IMAGE_FILE_BYTES) return null;
    // A stored attachment has no extension: a video's bytes must name one.
    if (kind == .video and std.fs.path.extension(real).len == 0 and storedVideoExtension(real) == null) return null;
    return .{ .size = stat.size, .mtime_ns = @intCast(stat.mtime.nanoseconds) };
}

fn load(job: *Job) void {
    const entry = job.entry;
    // The path may have been swapped for a link since it was checked.
    if (probe(entry.path, entry.root, entry.kind) == null) return;
    if (entry.kind == .image) {
        if (loadImage(entry.path)) |pixels| {
            job.pixels = pixels;
            return;
        }
    }
    job.pixels = toolFrame(entry.path) orelse quickLookFrame(entry.path);
    if (entry.kind == .video) job.duration_s = toolDuration(entry.path);
}

fn loadImage(path: []const u8) ?Pixels {
    var threaded = std.Io.Threaded.init(page, .{});
    defer threaded.deinit();
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, page, .limited(MAX_IMAGE_FILE_BYTES + 1)) catch return null;
    defer page.free(bytes);
    return thumbnail(bytes, exifOrientation(bytes));
}

/// Decodes and downsizes encoded image bytes. Null when stb cannot read them
/// or the image is implausibly large.
fn thumbnail(bytes: []const u8, orientation: u8) ?Pixels {
    const size = stb_image.infoFromMemory(bytes) orelse return null;
    if (@as(u64, size[0]) * size[1] > MAX_IMAGE_PIXELS) return null;
    const image = stb_image.loadFromMemory(bytes) catch return null;
    defer image.deinit();
    const w: u32 = @intCast(image.width);
    const h: u32 = @intCast(image.height);
    return downscale(image.pixels[0 .. @as(usize, w) * h * 4], w, h, orientation) catch null;
}

/// Box-averages `source` (RGBA) into the thumbnail box, never enlarging, and
/// turns it upright for EXIF `orientation` (1-8).
fn downscale(source: []const u8, w: u32, h: u32, orientation: u8) !Pixels {
    const turned = orientation >= 5;
    const up_w = if (turned) h else w;
    const up_h = if (turned) w else h;
    const scale = @min(
        @as(f64, @floatFromInt(THUMB_W)) / @as(f64, @floatFromInt(up_w)),
        @as(f64, @floatFromInt(THUMB_H)) / @as(f64, @floatFromInt(up_h)),
        1.0,
    );
    const out_w: u32 = @max(@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(up_w)) * scale))), 1);
    const out_h: u32 = @max(@as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(up_h)) * scale))), 1);
    const out = try page.alloc(u8, @as(usize, out_w) * out_h * 4);
    var y: u32 = 0;
    while (y < out_h) : (y += 1) {
        const y0: u32 = @intCast(@as(u64, y) * up_h / out_h);
        const y1: u32 = @max(@as(u32, @intCast(@as(u64, y + 1) * up_h / out_h)), y0 + 1);
        var x: u32 = 0;
        while (x < out_w) : (x += 1) {
            const x0: u32 = @intCast(@as(u64, x) * up_w / out_w);
            const x1: u32 = @max(@as(u32, @intCast(@as(u64, x + 1) * up_w / out_w)), x0 + 1);
            var sum: [4]u64 = @splat(0);
            var sy = y0;
            while (sy < y1) : (sy += 1) {
                var sx = x0;
                while (sx < x1) : (sx += 1) {
                    const at = sourcePixel(sx, sy, w, h, orientation);
                    const pixel = source[(@as(usize, at[1]) * w + at[0]) * 4 ..][0..4];
                    // Weigh colour by alpha so clear pixels don't tint edges.
                    for (0..3) |channel| sum[channel] += @as(u64, pixel[channel]) * pixel[3];
                    sum[3] += pixel[3];
                }
            }
            const target = out[(@as(usize, y) * out_w + x) * 4 ..][0..4];
            const area = @as(u64, x1 - x0) * (y1 - y0);
            for (0..3) |channel| target[channel] = if (sum[3] == 0) 0 else @intCast(sum[channel] / sum[3]);
            target[3] = @intCast(sum[3] / area);
        }
    }
    return .{ .rgba = out, .w = out_w, .h = out_h };
}

/// Stored position of upright pixel (`x`, `y`) in a `w` by `h` image.
fn sourcePixel(x: u32, y: u32, w: u32, h: u32, orientation: u8) [2]u32 {
    return switch (orientation) {
        2 => .{ w - 1 - x, y },
        3 => .{ w - 1 - x, h - 1 - y },
        4 => .{ x, h - 1 - y },
        5 => .{ y, x },
        6 => .{ y, h - 1 - x },
        7 => .{ w - 1 - y, h - 1 - x },
        8 => .{ w - 1 - y, x },
        else => .{ x, y },
    };
}

/// The EXIF orientation of a JPEG, 1 (upright) when absent or malformed.
fn exifOrientation(bytes: []const u8) u8 {
    if (bytes.len < 4 or bytes[0] != 0xff or bytes[1] != 0xd8) return 1;
    var at: usize = 2;
    while (at + 4 <= bytes.len and bytes[at] == 0xff) {
        const marker = bytes[at + 1];
        if (marker == 0xda) return 1;
        const len = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big);
        if (len < 2 or at + 2 + len > bytes.len) return 1;
        const segment = bytes[at + 4 .. at + 2 + len];
        at += 2 + @as(usize, len);
        if (marker != 0xe1 or !std.mem.startsWith(u8, segment, "Exif\x00\x00")) continue;
        const tiff = segment[6..];
        if (tiff.len < 8) return 1;
        const endian: std.lang.Endian = if (std.mem.startsWith(u8, tiff, "II")) .little else .big;
        const ifd: usize = std.mem.readInt(u32, tiff[4..8], endian);
        if (ifd > tiff.len or tiff.len - ifd < 2) return 1;
        const tags = tiff[ifd + 2 ..];
        for (0..std.mem.readInt(u16, tiff[ifd..][0..2], endian)) |i| {
            if ((i + 1) * 12 > tags.len) return 1;
            const tag = tags[i * 12 ..][0..12];
            if (std.mem.readInt(u16, tag[0..2], endian) != 0x0112) continue;
            const value = std.mem.readInt(u16, tag[8..10], endian);
            return if (value >= 1 and value <= 8) @intCast(value) else 1;
        }
        return 1;
    }
    return 1;
}

/// The demuxer matching the extension. Naming it keeps ffmpeg from treating a
/// renamed playlist as one and following the files it lists.
fn demuxer(path: []const u8) ?[]const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "webp_pipe";
    if (std.ascii.eqlIgnoreCase(ext, ".webm")) return "matroska";
    if (kindForPath(path) == .video) return "mov";
    if (ext.len > 0) return null;
    return if (std.mem.eql(u8, storedVideoExtension(path) orelse return null, "webm")) "matroska" else "mov";
}

/// The extension an extensionless video deserves, from its leading bytes.
fn storedVideoExtension(path: []const u8) ?[]const u8 {
    var threaded = std.Io.Threaded.init(page, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var head: [12]u8 = undefined;
    if ((file.readPositionalAll(io, &head, 0) catch return null) < head.len) return null;
    if (std.mem.eql(u8, head[0..4], "\x1a\x45\xdf\xa3")) return "webm";
    if (!std.mem.eql(u8, head[4..8], "ftyp")) return null;
    return if (std.mem.eql(u8, head[8..12], "qt  ")) "mov" else "mp4";
}

/// Links (or copies) a stored video into the private folder `dir` under a
/// name players and Quick Look recognize; the store keeps its own name.
/// Earlier files there are removed: an open player keeps reading its own.
fn exposeStored(allocator: std.mem.Allocator, stored: []const u8, name: []const u8, dir: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(page, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    const extension = storedVideoExtension(stored) orelse return error.NotAVideo;
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDir(io, dir, PRIVATE_DIR_PERMISSIONS);
    const suffix: []const u8 = if (kindForPath(name) == .video) "" else extension;
    const target = try std.fmt.allocPrint(allocator, "{s}{c}{s}{s}{s}", .{ dir, std.fs.path.sep, name, if (suffix.len > 0) "." else "", suffix });
    errdefer allocator.free(target);
    cwd.hardLink(stored, cwd, target, io, .{}) catch try cwd.copyFile(stored, cwd, target, io, .{});
    return target;
}

/// The path to hand the system player for `entry`; free with `allocator`.
pub fn playablePath(allocator: std.mem.Allocator, pref_path: []const u8, entry: *const Entry) ![]u8 {
    if (entry.name.len == 0) return allocator.dupe(u8, entry.path);
    const dir = try std.fs.path.join(allocator, &.{ pref_path, "attachment-open" });
    defer allocator.free(dir);
    return exposeStored(allocator, entry.path, entry.name, dir);
}

fn toolFrame(path: []const u8) ?Pixels {
    const format = demuxer(path) orelse return null;
    var url_buf: [std.Io.Dir.max_path_bytes + 5]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "file:{s}", .{path}) catch return null;
    const scale = std.fmt.comptimePrint("scale={d}:{d}:force_original_aspect_ratio=decrease", .{ THUMB_W, THUMB_H });
    const png = runTool(&.{
        "ffmpeg",    "-nostdin", "-v",  "error", "-protocol_whitelist", "file", "-f",  format, "-i",         url,
        "-frames:v", "1",        "-an", "-vf",   scale,                 "-c:v", "png", "-f",   "image2pipe", "-",
    }) orelse return null;
    defer page.free(png);
    return thumbnail(png, 1);
}

fn toolDuration(path: []const u8) ?f64 {
    const format = demuxer(path) orelse return null;
    var url_buf: [std.Io.Dir.max_path_bytes + 5]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "file:{s}", .{path}) catch return null;
    const text = runTool(&.{
        "ffprobe",       "-v",              "error", "-protocol_whitelist", "file", "-f", format,
        "-show_entries", "format=duration", "-of",   "csv=p=0",             url,
    }) orelse return null;
    defer page.free(text);
    const seconds = std.fmt.parseFloat(f64, std.mem.trim(u8, text, &std.ascii.whitespace)) catch return null;
    return if (std.math.isFinite(seconds) and seconds > 0) seconds else null;
}

/// macOS Quick Look writes its thumbnail to a folder: use a private one and
/// remove it right away.
fn quickLookFrame(path: []const u8) ?Pixels {
    if (builtin.os.tag != .macos) return null;
    var threaded = std.Io.Threaded.init(page, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var random: [8]u8 = undefined;
    io.random(&random);
    const temp = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "{s}/verde-preview-{x}", .{ std.mem.trimEnd(u8, temp, "/"), &random }) catch return null;
    cwd.createDir(io, dir, PRIVATE_DIR_PERMISSIONS) catch return null;
    defer cwd.deleteTree(io, dir) catch {};
    // Quick Look goes by extension, which a stored attachment lacks.
    var named_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const named_dir = std.fmt.bufPrint(&named_buf, "{s}/named", .{dir}) catch return null;
    const named: ?[]u8 = if (std.fs.path.extension(path).len == 0) exposeStored(page, path, "Video", named_dir) catch return null else null;
    defer if (named) |value| page.free(value);
    const source: []const u8 = named orelse path;
    const log_text = runTool(&.{ "/usr/bin/qlmanage", "-t", "-s", std.fmt.comptimePrint("{d}", .{THUMB_W}), "-o", dir, source }) orelse return null;
    page.free(log_text);
    var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = std.fmt.bufPrint(&file_buf, "{s}/{s}.png", .{ dir, std.fs.path.basename(source) }) catch return null;
    return loadImage(file);
}

/// Runs a tool without a shell and returns its output; null when it is not
/// installed, fails, or overruns the deadline (it is killed then).
fn runTool(argv: []const []const u8) ?[]u8 {
    process_env.spawnPreflight(argv[0], null) catch return null;
    var env_map = process_env.buildAugmentedEnvMap(page) catch return null;
    defer env_map.deinit();
    const environ: std.process.Environ = if (builtin.os.tag == .windows)
        .{ .block = .global }
    else
        .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var threaded = std.Io.Threaded.init(page, .{ .environ = environ });
    defer threaded.deinit();
    const result = std.process.run(page, threaded.io(), .{
        .argv = argv,
        .environ_map = &env_map,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(TOOL_TIMEOUT_MS), .clock = .awake } },
    }) catch return null;
    page.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    page.free(result.stdout);
    return null;
}

/// `m:ss`, or `h:mm:ss` from an hour.
pub fn durationLabel(buf: *[24]u8, seconds: f64) []const u8 {
    const total: u64 = @intFromFloat(@min(@max(seconds, 0), 359_999));
    if (total >= 3600) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ total / 3600, total / 60 % 60, total % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ total / 60, total % 60 }) catch "";
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

/// Stands in for AppState: counts texture uploads and releases.
const TestApp = struct {
    media_previews: State = .{},
    uploads: c_uint = 0,
    released: usize = 0,

    pub fn uploadRgbaTexture(self: *TestApp, w: u32, h: u32, _: []const u8) ?CachedImageTexture {
        self.uploads += 1;
        return .{ .texture_id = self.uploads, .width = @intCast(w), .height = @intCast(h), .valid = true };
    }
    pub fn releaseTexture(self: *TestApp, _: c_uint) void {
        self.released += 1;
    }
    pub fn markDirty(_: *TestApp) void {}
};

/// Finishes every queued job (each bounded by the tool timeout).
pub fn testSettle(self: anytype, now_ms: i64) void {
    while (self.media_previews.jobs.items.len > 0) {
        for (self.media_previews.jobs.items) |job| {
            while (!job.done.load(.acquire)) std.Thread.yield() catch {};
        }
        poll(self, now_ms);
    }
}

/// An opaque red 1x1 PNG.
pub const TEST_PNG = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
    "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef\x00\x00\x00\x00IEND\xaeB`\x82";

test "media references come from links and inline code, not fenced code" {
    const allocator = std.testing.allocator;
    const body =
        "Saved `/w/a.png` and [the **final** clip](/w/b.MP4), again `/w/a.png`.\n\n" ++
        "- `out/c.jpg:12`\n- [site](https://x.io/d.png) and `/w/e.txt`\n\n" ++
        "| f |\n|---|\n| `/w/t.webp` |\n\n```\n/w/no.png\n```\n";
    var view = try chat_markdown.buildBodyView(allocator, body);
    defer view.deinit(allocator);
    var out: [MAX_PER_MESSAGE * 2][]const u8 = undefined;
    const found = collectReferences(view, &out);
    const want = [_][]const u8{ "/w/a.png", "/w/b.MP4", "out/c.jpg", "/w/t.webp" };
    try std.testing.expectEqual(want.len, found.len);
    for (want, found) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(mayMentionMedia(body));
    try std.testing.expect(!mayMentionMedia("see src/main.zig and a.txt."));
    try std.testing.expectEqual(Kind.video, kindForPath("/w/b.MP4").?);
    try std.testing.expect(kindForPath("/w/png") == null);
}

test "previews appear only for real files inside the root" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/dir.png", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/ok.png", .data = TEST_PNG });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/bad.png", .data = "not an image" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.png", .data = TEST_PNG });
    if (builtin.os.tag != .windows) try tmp.dir.symLink(io, "../secret.png", "root/link.png", .{});
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(io, &base_buf)];

    var app: TestApp = .{};
    defer app.media_previews.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try std.fs.path.join(arena.allocator(), &.{ base, "root" });
    const state = &app.media_previews;
    const Case = struct { name: []const u8, probed: Status, loaded: Status };
    for ([_]Case{
        .{ .name = "ok.png", .probed = .present, .loaded = .ready },
        .{ .name = "bad.png", .probed = .present, .loaded = .hidden },
        .{ .name = "gone.png", .probed = .hidden, .loaded = .hidden },
        .{ .name = "dir.png", .probed = .hidden, .loaded = .hidden },
        .{ .name = "link.png", .probed = .hidden, .loaded = .hidden },
    }) |case| {
        const path = try std.fs.path.join(arena.allocator(), &.{ root, case.name });
        const entry = state.touch(path, root, .image, 1_000).?;
        try std.testing.expectEqual(Status.hidden, entry.status);
        testSettle(&app, 1_000);
        try std.testing.expectEqual(case.probed, entry.status);
        state.want(entry);
        testSettle(&app, 1_000);
        try std.testing.expectEqual(case.loaded, entry.status);
    }
    try std.testing.expectEqual(@as(c_uint, 1), app.uploads);

    // A remembered miss is not checked again right away, but is after a minute.
    const late = try std.fs.path.join(arena.allocator(), &.{ root, "gone.png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/gone.png", .data = TEST_PNG });
    _ = state.touch(late, root, .image, 2_000);
    try std.testing.expectEqual(@as(usize, 0), state.jobs.items.len);
    const revision = state.revision;
    const entry = state.touch(late, root, .image, 1_000 + MISS_MS + 1).?;
    testSettle(&app, 1_000 + MISS_MS + 1);
    try std.testing.expectEqual(Status.present, entry.status);
    try std.testing.expect(state.revision != revision);
}

test "thumbnails fit the box and follow EXIF orientation" {
    var wide: [1280 * 10 * 4]u8 = undefined;
    @memset(&wide, 200);
    const small = try downscale(&wide, 1280, 10, 1);
    defer page.free(small.rgba);
    try std.testing.expectEqual(@as(u32, 640), small.w);
    try std.testing.expectEqual(@as(u32, 5), small.h);
    try std.testing.expectEqual(@as(u8, 200), small.rgba[0]);

    // Left red, right blue, stored rotated: upright it is red over blue.
    const pair = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 255 };
    const turned = try downscale(&pair, 2, 1, 6);
    defer page.free(turned.rgba);
    try std.testing.expectEqual(@as(u32, 1), turned.w);
    try std.testing.expectEqualSlices(u8, &pair, turned.rgba);

    const exif = "\xff\xd8\xff\xe1\x00\x22Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
    try std.testing.expectEqual(@as(u8, 6), exifOrientation(exif));
    try std.testing.expectEqual(@as(u8, 1), exifOrientation(exif[0..20]));
    try std.testing.expectEqual(@as(u8, 1), exifOrientation(TEST_PNG));
}

test "video tiles show a poster with ffmpeg and stay plain without one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = base_buf[0..try tmp.dir.realPath(io, &base_buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var app: TestApp = .{};
    defer app.media_previews.deinit();

    const broken = try std.fs.path.join(arena.allocator(), &.{ root, "broken.mp4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.mp4", .data = "#EXTM3U\nfile:///etc/passwd\n" });
    const plain = app.media_previews.touch(broken, root, .video, 0).?;
    testSettle(&app, 0);
    app.media_previews.want(plain);
    testSettle(&app, 0);
    if (builtin.os.tag != .macos) try std.testing.expectEqual(Status.plain, plain.status);

    const clip = try std.fs.path.join(arena.allocator(), &.{ root, "clip.mp4" });
    const made = runTool(&.{ "ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=10:duration=2", "-c:v", "mpeg4", clip }) orelse return error.SkipZigTest;
    page.free(made);
    const entry = app.media_previews.touch(clip, root, .video, 0).?;
    testSettle(&app, 0);
    app.media_previews.want(entry);
    testSettle(&app, 0);
    try std.testing.expectEqual(Status.ready, entry.status);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), entry.duration_s.?, 0.2);
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0:02", durationLabel(&buf, 2.04));
    try std.testing.expectEqualStrings("1:01:01", durationLabel(&buf, 3661));
}

test "old textures are released above the memory budget" {
    var app: TestApp = .{};
    defer app.media_previews.deinit();
    const state = &app.media_previews;
    var name_buf: [32]u8 = undefined;
    for (0..30) |i| {
        const entry = state.touch(try std.fmt.bufPrint(&name_buf, "/none/{d}.png", .{i}), "/none", .image, 0).?;
        testSettle(&app, 0);
        entry.status = .ready;
        entry.used_ms = @intCast(i);
        entry.texture = .{ .texture_id = 1, .width = 640, .height = 427, .valid = true };
    }
    const revision = state.revision;
    evict(&app, 100_000);
    // 24 MiB holds 23 of these; the seven oldest go and keep their tile.
    try std.testing.expectEqual(@as(usize, 7), app.released);
    try std.testing.expectEqual(Status.present, state.entries.get("/none/0.png").?.status);
    try std.testing.expectEqual(Status.ready, state.entries.get("/none/7.png").?.status);
    try std.testing.expectEqual(revision, state.revision);
}

test "stored videos preview and open under their own name" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pref = base_buf[0..try tmp.dir.realPath(io, &base_buf)];
    const store = headless.attachment_protocol.ATTACHMENT_STORE_DIR_NAME;
    try tmp.dir.createDir(io, store, .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = store ++ "/aa", .data = "\x00\x00\x00\x18ftypmp42rest" });
    try tmp.dir.writeFile(io, .{ .sub_path = store ++ "/bb", .data = "#!/bin/sh not a video" });

    var app: TestApp = .{};
    defer app.media_previews.deinit();
    const state = &app.media_previews;
    const video = state.touchStored(pref, "aa", .video, "Trip.mp4", 0).?;
    const fake = state.touchStored(pref, "bb", .video, "x.mp4", 0).?;
    const gone = state.touchStored(pref, "cc", .video, "y.mp4", 0).?;
    testSettle(&app, 1);
    try std.testing.expectEqual(Status.present, video.status);
    try std.testing.expectEqual(Status.hidden, fake.status);
    try std.testing.expectEqual(Status.hidden, gone.status);
    try std.testing.expectEqualStrings("Trip.mp4", video.label());
    try std.testing.expectEqualStrings("mov", demuxer(video.path).?);

    const first = try playablePath(allocator, pref, video);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("Trip.mp4", std.fs.path.basename(first));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, first, allocator, .limited(64));
    defer allocator.free(bytes);
    try std.testing.expect(std.mem.endsWith(u8, bytes, "ftypmp42rest"));
    // A name without a video extension gets the container's; the last one goes.
    const dir = std.fs.path.dirname(first).?;
    const second = try exposeStored(allocator, video.path, "Video", dir);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("Video.mp4", std.fs.path.basename(second));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, first, .{}));
    _ = try std.Io.Dir.cwd().statFile(io, video.path, .{});
}
