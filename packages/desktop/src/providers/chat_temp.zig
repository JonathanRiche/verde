//! A temp folder of its own for a supervised chat. Such a chat asks before it
//! writes to the computer's temp folders, and compilers, test runners and
//! `mktemp` need one.
//!
//! `<data folder>/chat-tmp/<random>/` is a chat's. In it `t` is the folder its
//! commands get, and `chat` holds the name its agent gave it. Only `t` is
//! writable for the chat, so what its commands do can't replace the folder
//! itself. The folder can't have the chat's name: Codex wants to know it before
//! it names a new chat.
//!
//! A folder stays for a week after the chat's last message. It is removed when
//! Verde next starts Codex, while no chat is loaded, and made anew with the next
//! message. So a chat that is deleted leaves nothing behind for long.

const std = @import("std");
const builtin = @import("builtin");
const platform_paths = @import("platform_paths");

const log = std.log.scoped(.chat_temp);

const UNUSED_NS: i128 = 7 * std.time.ns_per_day;
const PRIVATE: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
const NAME_LEN = 12;
/// After the name of a folder that is being removed. No chat finds it any more.
const OLD = ".old";
/// Folders within folders the clean-up goes down to.
const MAX_LEVELS = 100;

/// Where the folders are instead, in tests. Without it a test has none.
pub var test_base: ?[]const u8 = null;
/// Name of a folder that is somebody's other disk, in tests.
var test_mount: ?[]const u8 = null;

/// Null when there is none; the chat then works without, and asks more often.
pub fn createAlloc(allocator: std.mem.Allocator) ?[]u8 {
    return tryCreateAlloc(allocator) catch |err| return none(err);
}

/// Notes whose folder `path` is, so that later messages find it.
pub fn bind(path: []const u8, thread_id: []const u8) void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    writeChat(io, std.fs.path.dirname(path).?, thread_id) catch |err| log.warn("a chat's temp folder isn't kept: {s}", .{@errorName(err)});
}

/// The thread's folder, there and in use from now on.
pub fn ensureAlloc(allocator: std.mem.Allocator, thread_id: []const u8) ?[]u8 {
    if (existingAlloc(allocator, thread_id)) |path| return path;
    const path = createAlloc(allocator) orelse return null;
    bind(path, thread_id);
    return path;
}

/// The thread's folder if it already has one.
pub fn existingAlloc(allocator: std.mem.Allocator, thread_id: []const u8) ?[]u8 {
    return tryExistingAlloc(allocator, thread_id) catch |err| return none(err);
}

/// Removes the folder of a chat that didn't come about.
pub fn discard(path: []const u8) void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const folder = std.fs.path.dirname(path).?;
    var base = std.Io.Dir.cwd().openDir(threaded.io(), std.fs.path.dirname(folder).?, .{ .iterate = true }) catch return;
    defer base.close(threaded.io());
    remove(threaded.io(), base, std.fs.path.basename(folder)) catch |err| stays(err);
}

/// Only while Codex has no chat loaded: a loaded one keeps its folder's name.
pub fn removeUnused(allocator: std.mem.Allocator) void {
    removeUnusedOf(allocator, "");
}

/// Removes only the folders of chats whose name starts with `mark`.
pub fn removeUnusedOf(allocator: std.mem.Allocator, mark: []const u8) void {
    removeUnusedAt(allocator, std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).nanoseconds, mark) catch |err| {
        if (err != error.FileNotFound and err != error.NoFolder) log.warn("old temp folders not removed: {s}", .{@errorName(err)});
    };
}

fn none(err: anyerror) ?[]u8 {
    if (err != error.NoFolder) log.warn("no temp folder for a chat: {s}", .{@errorName(err)});
    return null;
}

/// On macOS Verde's data folder is below "Application Support". Scripts break on
/// a temp folder with a space in its name, and no other system has one there.
fn baseAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.is_test) return allocator.dupe(u8, test_base orelse return error.NoFolder);
    if (builtin.os.tag == .macos) {
        const home = try platform_paths.userHome(allocator);
        defer allocator.free(home);
        return macosBaseAlloc(allocator, home);
    }
    const data = try platform_paths.sdlPrefPathFallback(allocator, "verde", "Native");
    defer allocator.free(data);
    return std.fs.path.join(allocator, &.{ data, "chat-tmp" });
}

fn macosBaseAlloc(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ home, "Library", "Caches", "verde", "chat-tmp" });
}

fn openBase(io: std.Io, base: []const u8) !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true, .follow_symlinks = false });
}

fn tryCreateAlloc(allocator: std.mem.Allocator) ![]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const wanted = try baseAlloc(allocator);
    defer allocator.free(wanted);
    if (std.fs.path.dirname(wanted)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    std.Io.Dir.cwd().createDir(io, wanted, PRIVATE) catch |err| if (err != error.PathAlreadyExists) return err;
    var base = try openBase(io, wanted);
    defer base.close(io);
    if (builtin.os.tag != .windows) try base.setPermissions(io, PRIVATE);

    var random: [NAME_LEN / 2]u8 = undefined;
    try io.randomSecure(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    try base.createDir(io, &name, PRIVATE);
    errdefer remove(io, base, &name) catch |err| stays(err);
    return tempIn(io, allocator, base, &name);
}

/// `t`, a real folder and nobody else's, whatever was there. Codex is given its
/// path without links, as its sandbox sees it.
fn tempIn(io: std.Io, allocator: std.mem.Allocator, base: std.Io.Dir, name: []const u8) ![]u8 {
    var folder = try base.openDir(io, name, .{ .follow_symlinks = false });
    defer folder.close(io);
    folder.createDir(io, "t", PRIVATE) catch |err| if (err != error.PathAlreadyExists) return err;
    // Only a folder open for reading can have its permissions set.
    const options: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    var temp = folder.openDir(io, "t", options) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => temp: {
            try folder.deleteFile(io, "t");
            try folder.createDir(io, "t", PRIVATE);
            break :temp try folder.openDir(io, "t", options);
        },
        else => return err,
    };
    defer temp.close(io);
    if (builtin.os.tag != .windows) try temp.setPermissions(io, PRIVATE);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return allocator.dupe(u8, buffer[0..try temp.realPath(io, &buffer)]);
}

fn writeChat(io: std.Io, folder_path: []const u8, thread_id: []const u8) !void {
    var folder = try std.Io.Dir.cwd().openDir(io, folder_path, .{ .follow_symlinks = false });
    defer folder.close(io);
    try folder.writeFile(io, .{ .sub_path = "chat", .data = thread_id });
}

fn tryExistingAlloc(allocator: std.mem.Allocator, thread_id: []const u8) !?[]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const path = try baseAlloc(allocator);
    defer allocator.free(path);
    var base = openBase(io, path) catch |err| return if (err == error.FileNotFound) null else err;
    defer base.close(io);
    var folders = base.iterate();
    while (try folders.next(io)) |entry| {
        if (entry.name.len != NAME_LEN) continue;
        const chat = entry.name[0..NAME_LEN].* ++ "/chat".*;
        var buffer: [256]u8 = undefined;
        const owner = base.readFile(io, &chat, &buffer) catch continue;
        if (!std.mem.eql(u8, owner, thread_id)) continue;
        base.setTimestampsNow(io, &chat, .{}) catch {};
        return try tempIn(io, allocator, base, entry.name);
    }
    return null;
}

fn removeUnusedAt(allocator: std.mem.Allocator, now: i128, mark: []const u8) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const path = try baseAlloc(allocator);
    defer allocator.free(path);
    var base = try openBase(io, path);
    defer base.close(io);
    var old: std.ArrayList([]u8) = .empty;
    defer {
        for (old.items) |name| allocator.free(name);
        old.deinit(allocator);
    }
    var folders = base.iterate();
    while (try folders.next(io)) |entry| {
        if (!isUnused(io, base, entry.name, now)) continue;
        if (!hasMark(io, base, entry.name, mark)) continue;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try old.append(allocator, name);
    }
    for (old.items) |name| removeIfUnused(io, base, name, now) catch |err| stays(err);
}

/// Without its `chat` file a folder has no mark.
fn hasMark(io: std.Io, base: std.Io.Dir, name: []const u8, mark: []const u8) bool {
    var path: [std.Io.Dir.max_name_bytes + "/chat".len]u8 = undefined;
    const chat = std.fmt.bufPrint(&path, "{s}/chat", .{name}) catch return false;
    var buffer: [256]u8 = undefined;
    return std.mem.startsWith(u8, base.readFile(io, chat, &buffer) catch "", mark);
}

fn isUnused(io: std.Io, base: std.Io.Dir, name: []const u8, now: i128) bool {
    var buffer: [std.Io.Dir.max_name_bytes + "/chat".len]u8 = undefined;
    const chat = std.fmt.bufPrint(&buffer, "{s}/chat", .{name}) catch return false;
    // Without that file, a chat that never came about.
    const stat = base.statFile(io, chat, .{}) catch base.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return now - stat.mtime.nanoseconds >= UNUSED_NS;
}

/// The chat may come back at any moment, also in another Verde. So the folder
/// is moved aside first, and moved back if the chat used it until then.
fn removeIfUnused(io: std.Io, base: std.Io.Dir, name: []const u8, now: i128) !void {
    if (!isUnused(io, base, name, now)) return;
    if (std.mem.endsWith(u8, name, OLD)) return remove(io, base, name);
    const disk = (try placeOf(base, ".")).disk;
    try clear(io, base, name, disk, false, MAX_LEVELS);
    var buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const aside = try std.fmt.bufPrint(&buffer, "{s}" ++ OLD, .{name});
    try base.rename(name, base, aside, io);
    if (!isUnused(io, base, aside, now)) return base.rename(aside, base, name, io);
    try clear(io, base, aside, disk, true, MAX_LEVELS);
}

fn stays(err: anyerror) void {
    log.warn("a chat's temp folder stays: {s}", .{@errorName(err)});
}

/// All or nothing where the folder holds something mounted there.
fn remove(io: std.Io, base: std.Io.Dir, name: []const u8) !void {
    const disk = (try placeOf(base, ".")).disk;
    for ([_]bool{ false, true }) |delete| try clear(io, base, name, disk, delete, MAX_LEVELS);
}

/// Looks through a folder, and removes it with all that is in it if `delete`.
/// Links aren't followed. Stops in front of another file system, whose files
/// are somebody's own.
fn clear(io: std.Io, parent: std.Io.Dir, name: []const u8, disk: u64, delete: bool, levels: usize) anyerror!void {
    if (levels == 0) return error.TooManyLevels;
    const place = try placeOf(parent, name);
    if (place.mounted or place.disk != disk) return error.OtherFileSystem;
    var dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    // A command may leave folders nobody may write to, as Go's module cache does.
    if (delete and builtin.os.tag != .windows) try dir.setPermissions(io, PRIVATE);
    var again = true;
    while (again) {
        again = false;
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const kind = if (entry.kind != .unknown) entry.kind else (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
            if (kind == .directory) {
                try clear(io, dir, entry.name, disk, delete, levels - 1);
            } else if (delete) try dir.deleteFile(io, entry.name);
            // Removing may make the listing skip some.
            again = delete;
        }
    }
    if (delete) try parent.deleteDir(io, name);
}

const Place = struct { disk: u64, mounted: bool };

/// Which file system a folder is on, without touching what is mounted there: a
/// lost network disk doesn't answer. An error where the system can't say.
fn placeOf(parent: std.Io.Dir, name: []const u8) !Place {
    if (builtin.is_test) if (test_mount) |mount| if (std.mem.eql(u8, name, mount)) return .{ .disk = std.math.maxInt(u64), .mounted = false };
    // There such a folder is a link.
    if (builtin.os.tag == .windows) return .{ .disk = 0, .mounted = false };
    var buffer: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{name}, 0);
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const flags = linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT | linux.AT.STATX_DONT_SYNC;
        if (linux.errno(linux.statx(parent.handle, path, flags, .{ .TYPE = true }, &stat)) != .SUCCESS) return error.UnknownFileSystem;
        // STATX_ATTR_MOUNT_ROOT, which Zig 0.17.1 has at another place. From
        // Linux 5.8 on. The same disk can be mounted there once more.
        const MOUNT_ROOT: u64 = 0x2000;
        if (@as(u64, @bitCast(stat.attributes_mask)) & MOUNT_ROOT == 0) return error.UnknownFileSystem;
        return .{ .disk = @as(u64, stat.dev_major) << 32 | stat.dev_minor, .mounted = @as(u64, @bitCast(stat.attributes)) & MOUNT_ROOT != 0 };
    }
    var stat: std.c.Stat = undefined;
    if (std.c.fstatat(parent.handle, path, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.UnknownFileSystem;
    return .{ .disk = @bitCast(@as(i64, stat.dev)), .mounted = false };
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const base = try std.fs.path.join(testing.allocator, &.{ root, "data", "chat-tmp" });
        test_base = base;
        return .{ .tmp = tmp, .base = base };
    }

    fn deinit(self: *Fixture) void {
        test_base = null;
        testing.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn ensure(chat: []const u8) ![]u8 {
        return ensureAlloc(testing.allocator, chat) orelse error.NoFolder;
    }

    fn count(self: *const Fixture) !usize {
        var folder = try std.Io.Dir.cwd().openDir(testing.io, self.base, .{ .iterate = true });
        defer folder.close(testing.io);
        var entries = folder.iterate();
        var found: usize = 0;
        while (try entries.next(testing.io)) |_| found += 1;
        return found;
    }
};

test "a supervised chat has a private temp folder that it keeps" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try testing.expect(existingAlloc(allocator, "one") == null);

    // A new chat has its folder before it has a name.
    const one = createAlloc(allocator).?;
    defer allocator.free(one);
    try testing.expect(existingAlloc(allocator, "one") == null);
    bind(one, "one");
    const two = try Fixture.ensure("two");
    defer allocator.free(two);
    try testing.expect(!std.mem.eql(u8, one, two));
    for ([_][]const u8{ one, two }, [_][]const u8{ "one", "two" }) |path, chat| {
        try testing.expect(std.mem.startsWith(u8, path, fixture.base));
        for ([_][]const u8{ path, std.fs.path.dirname(path).?, fixture.base }) |folder|
            try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(@backingInt((try std.Io.Dir.cwd().statFile(io, folder, .{})).permissions) & 0o777)));
        const again = existingAlloc(allocator, chat).?;
        defer allocator.free(again);
        try testing.expectEqualStrings(path, again);
    }

    // Gone, or a link in its place: a real folder again, and nothing elsewhere changes.
    const elsewhere = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(fixture.base).?, "elsewhere" });
    defer allocator.free(elsewhere);
    try std.Io.Dir.cwd().createDir(io, elsewhere, .default_dir);
    for ([_]bool{ false, true }) |link| {
        try std.Io.Dir.cwd().deleteTree(io, one);
        if (link) try std.Io.Dir.cwd().symLink(io, elsewhere, one, .{});
        const again = try Fixture.ensure("one");
        defer allocator.free(again);
        try testing.expectEqualStrings(one, again);
        try testing.expectEqual(.directory, (try std.Io.Dir.cwd().statFile(io, one, .{ .follow_symlinks = false })).kind);
        try std.Io.Dir.cwd().access(io, elsewhere, .{});
    }
}

test "a chat's temp folder goes a week after its last message" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    removeUnused(allocator);
    const never = createAlloc(allocator).?;
    defer allocator.free(never);
    const refused = createAlloc(allocator).?;
    defer allocator.free(refused);
    discard(refused);
    const one = try Fixture.ensure("one");
    defer allocator.free(one);
    var dir = try std.Io.Dir.cwd().openDir(io, one, .{});
    defer dir.close(io);
    // As Go leaves its modules, and a link to somewhere else.
    try dir.createDirPath(io, "mod/x");
    try dir.writeFile(io, .{ .sub_path = "mod/x/file", .data = "" });
    try dir.symLink(io, fixture.base, "link", .{ .is_directory = true });
    for ([_][]const u8{ "mod/x", "mod" }) |name| try dir.setFilePermissions(io, name, .fromMode(0o500), .{});

    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    try testing.expectEqual(@as(usize, 2), try fixture.count());
    try removeUnusedAt(allocator, now + UNUSED_NS - std.time.ns_per_min, "");
    try testing.expectEqual(@as(usize, 2), try fixture.count());
    const other = try Fixture.ensure("other:one");
    defer allocator.free(other);
    try removeUnusedAt(allocator, now + UNUSED_NS + std.time.ns_per_min, "other:");
    try testing.expect(existingAlloc(allocator, "other:one") == null);
    try testing.expectEqual(@as(usize, 2), try fixture.count());
    try removeUnusedAt(allocator, now + UNUSED_NS + std.time.ns_per_min, "");
    try testing.expectEqual(@as(usize, 0), try fixture.count());
}

test "a chat's temp folder stays while somebody's other disk is mounted in it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const one = try Fixture.ensure("one");
    defer allocator.free(one);
    var dir = try std.Io.Dir.cwd().openDir(io, one, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "work/server/photos");
    try dir.writeFile(io, .{ .sub_path = "work/server/photos/one", .data = "" });
    try dir.writeFile(io, .{ .sub_path = "work/note", .data = "" });
    const later = std.Io.Timestamp.now(io, .real).nanoseconds + UNUSED_NS + std.time.ns_per_min;
    test_mount = "server";
    defer test_mount = null;
    try removeUnusedAt(allocator, later, "");
    for ([_][]const u8{ "work/server/photos/one", "work/note" }) |file| try dir.access(io, file, .{});
    const again = existingAlloc(allocator, "one").?;
    defer allocator.free(again);
    try testing.expectEqualStrings(one, again);
    test_mount = null;
    try removeUnusedAt(allocator, later, "");
    try testing.expectEqual(@as(usize, 0), try fixture.count());
    // The system names a real one.
    if (builtin.os.tag == .linux) {
        var root = try std.Io.Dir.cwd().openDir(io, "/", .{});
        defer root.close(io);
        const proc = try placeOf(root, "proc");
        try testing.expect(proc.mounted and proc.disk != (try placeOf(root, ".")).disk);
    }
}

test "a chat that comes back in time keeps its temp folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const one = try Fixture.ensure("one");
    defer allocator.free(one);
    var base = try openBase(io, fixture.base);
    defer base.close(io);
    const name = std.fs.path.basename(std.fs.path.dirname(one).?);
    const later = std.Io.Timestamp.now(io, .real).nanoseconds + UNUSED_NS + std.time.ns_per_min;
    try testing.expect(isUnused(io, base, name, later));
    // A message after the clean-up saw the folder as unused.
    const chat = try std.fs.path.join(allocator, &.{ name, "chat" });
    defer allocator.free(chat);
    try base.setTimestamps(io, chat, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @intCast(later) } } });
    try removeIfUnused(io, base, name, later);
    try std.Io.Dir.cwd().access(io, one, .{});

    // No chat finds a folder that was moved aside, and it goes the next time.
    const aside = try std.fmt.allocPrint(allocator, "{s}" ++ OLD, .{name});
    defer allocator.free(aside);
    try base.rename(name, base, aside, io);
    try testing.expect(existingAlloc(allocator, "one") == null);
    try removeUnusedAt(allocator, later + UNUSED_NS, "");
    try testing.expectEqual(@as(usize, 0), try fixture.count());
}

test "on macOS the temp folders' path has no space" {
    const base = try macosBaseAlloc(testing.allocator, "/Users/x");
    defer testing.allocator.free(base);
    if (builtin.os.tag != .windows) try testing.expectEqualStrings("/Users/x/Library/Caches/verde/chat-tmp", base);
}
