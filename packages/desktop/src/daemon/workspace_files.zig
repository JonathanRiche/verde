//! Daemon side of `workspace.files.list` / `workspace.files.read` /
//! `workspace.files.write` (see headless workspace_files_protocol.zig). Clients address `(root id,
//! root-relative path)`; everything is opened beneath the root's descriptor
//! (openat2 RESOLVE_BENEATH on Linux, a no-follow component walk elsewhere),
//! so client paths and symlinks never escape. What git keeps for itself is
//! neither shown nor changed: its settings name commands that git runs, and its
//! remotes can hold sign-ins. All returned strings belong to the caller's arena.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const directory_browser = @import("directory_browser.zig");
const git_changes = @import("git_changes.zig");
const workspace_folders = @import("../workspace/folders.zig");

const proto = headless.workspace_files_protocol;
const belongsToGit = headless.git_files.belongsToGit;

pub const Error = std.mem.Allocator.Error || error{ InvalidPath, RootNotFound, PathOutsideRoots, FileNotFound, NotDir, NotFile, BelongsToGit, NotForDevice };
pub const WriteError = Error || error{ Conflict, TooLarge, NotText, InvalidContent, WriteFailed };

/// Workspace home first (id `home`), then enabled `verde.toml` folders (id =
/// folder name). A broken config still yields the home so the explorer never
/// goes blank.
pub fn rootsFor(arena: std.mem.Allocator, io: std.Io, home: []const u8) ![]const proto.Root {
    var roots: std.ArrayList(proto.Root) = .empty;
    if (workspace_folders.resolve(arena, home)) |resolved| {
        try roots.append(arena, .{ .id = proto.HOME_ROOT_ID, .name = std.fs.path.basename(resolved.home), .path = resolved.home });
        for (resolved.folders) |folder| {
            const duplicate = for (roots.items) |existing| {
                if (std.mem.eql(u8, existing.path, folder.path) or std.mem.eql(u8, existing.id, folder.name)) break true;
            } else false;
            if (!duplicate) try roots.append(arena, .{ .id = folder.name, .name = folder.name, .path = folder.path });
        }
    } else |_| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.realPathFileAbsolute(io, home, &buffer) catch return roots.items;
        const real = try arena.dupe(u8, buffer[0..len]);
        try roots.append(arena, .{ .id = proto.HOME_ROOT_ID, .name = std.fs.path.basename(real), .path = real });
    }
    return roots.items;
}

const Located = struct {
    root: proto.Root,
    base: std.Io.Dir,
    /// Normalised root-relative path ("" for the root itself).
    path: []const u8,

    /// Path for openat-style calls ("." for the root).
    fn relative(self: Located) []const u8 {
        return if (self.path.len == 0) "." else self.path;
    }
};

fn locate(arena: std.mem.Allocator, io: std.Io, roots: []const proto.Root, root_id: []const u8, requested: []const u8) Error!Located {
    const path = (try proto.normalizeRelative(arena, requested)) orelse return error.InvalidPath;
    const root = for (roots) |root| {
        if (std.mem.eql(u8, root.id, root_id)) break root;
    } else return error.RootNotFound;
    const base = directory_browser.openRoot(io, root.path) catch return error.RootNotFound;
    return .{ .root = root, .base = base, .path = path };
}

/// Opens `relative` beneath `root`. `directory` selects O_DIRECTORY; files
/// open non-blocking so a FIFO never stalls a worker.
pub fn openBeneath(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, relative: []const u8, directory: bool) Error!std.posix.fd_t {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const path_z = try allocator.dupeSentinel(u8, relative, 0);
        defer allocator.free(path_z);
        const How = extern struct { flags: u64, mode: u64 = 0, resolve: u64 = 0x08 | 0x02 };
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true, .DIRECTORY = directory };
        const how: How = .{ .flags = @as(u32, @bitCast(flags)) };
        while (true) {
            const rc = linux.syscall4(.openat2, @bitCast(@as(isize, root.handle)), @intFromPtr(path_z.ptr), @intFromPtr(&how), @sizeOf(How));
            switch (linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .NOSYS => break,
                else => return error.PathOutsideRoots,
            }
        }
    }
    return openByParts(io, root, relative, directory);
}

/// `openBeneath` where the system can't confine a path itself: one part after
/// the other, following no symlink.
fn openByParts(io: std.Io, root: std.Io.Dir, relative: []const u8, directory: bool) Error!std.posix.fd_t {
    var dir = root;
    defer if (dir.handle != root.handle) dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathOutsideRoots;
        if (std.mem.eql(u8, part, ".")) continue;
        const last = parts.peek() == null;
        if (last and !directory) {
            const file = dir.openFile(io, part, .{ .follow_symlinks = false }) catch |err| return switch (err) {
                error.FileNotFound => error.FileNotFound,
                else => error.PathOutsideRoots,
            };
            return file.handle;
        }
        const next = dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| return switch (err) {
            error.FileNotFound => error.FileNotFound,
            // A symlink that isn't followed is reported as "not a folder" too.
            error.NotDir => if (isSymlink(io, dir, part)) error.PathOutsideRoots else error.NotDir,
            else => error.PathOutsideRoots,
        };
        if (dir.handle != root.handle) dir.close(io);
        dir = next;
    }
    if (!directory) return error.NotFile;
    if (dir.handle == root.handle) {
        const again = root.openDir(io, ".", .{ .iterate = true }) catch return error.PathOutsideRoots;
        return again.handle;
    }
    const result = dir.handle;
    dir = root;
    return result;
}

fn isSymlink(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

fn refuseGitFile(io: std.Io, file: std.Io.File) Error!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = file.realPath(io, &buffer) catch return error.BelongsToGit;
    if (belongsToGit(io, buffer[0..len])) return error.BelongsToGit;
}

fn refuseGitFolder(io: std.Io, dir: std.Io.Dir) Error!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buffer) catch return error.BelongsToGit;
    if (belongsToGit(io, buffer[0..len])) return error.BelongsToGit;
}

/// Whether a device limited to supervised work gets at the folder `path` of the
/// workspace folder `root`: to write files there, and to have an agent work
/// there, which changes without asking what lies in its folder. Names that begin
/// with a dot are where programs keep what they run and with which rights. Both
/// paths must be the real ones.
pub fn openToDevice(io: std.Io, root: []const u8, path: []const u8) bool {
    if (!isBelow(io, root, path)) return false;
    var parts = std.mem.tokenizeAny(u8, path[root.len..], "/\\");
    while (parts.next()) |part| if (part[0] == '.') return false;
    return !belongsToGit(io, path);
}

/// Whether the folder `path` is `root` or lies in it. Both must be real paths.
pub fn isBelow(_: std.Io, root: []const u8, path: []const u8) bool {
    if (root.len == 0 or !std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or std.fs.path.isSep(path[root.len]) or std.fs.path.isSep(root[root.len - 1]);
}

/// Whether the file is an ordinary one of the workspace. `verde.toml` names
/// what Verde runs, and folders that it adds may lie anywhere.
fn writableByDevice(io: std.Io, folder: []const u8, parent: std.Io.Dir, name: []const u8) bool {
    var home = std.Io.Dir.openDirAbsolute(io, folder, .{}) catch return false;
    defer home.close(io);
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var parent_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home_path = home_buffer[0 .. home.realPath(io, &home_buffer) catch return false];
    const parent_path = parent_buffer[0 .. parent.realPath(io, &parent_buffer) catch return false];
    return openToDevice(io, home_path, parent_path) and name[0] != '.' and !std.ascii.eqlIgnoreCase(name, workspace_folders.CONFIG_FILENAME);
}

fn lessThan(_: void, a: proto.Entry, b: proto.Entry) bool {
    if (a.kind != b.kind) return a.kind == .directory;
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

/// Lists one directory beneath a root (at most `limit` entries, clamped).
/// Symlinks appear only when they resolve beneath the same root; special
/// files are skipped.
pub fn list(arena: std.mem.Allocator, io: std.Io, roots: []const proto.Root, root_id: []const u8, requested: []const u8, limit: ?u32) Error!proto.ListResult {
    const located = try locate(arena, io, roots, root_id, requested);
    defer located.base.close(io);
    const cap: usize = @min(@max(limit orelse proto.DEFAULT_LIST_ENTRIES, 1), proto.MAX_LIST_ENTRIES);
    const dir: std.Io.Dir = .{ .handle = try openBeneath(arena, io, located.base, located.relative(), true) };
    defer dir.close(io);
    try refuseGitFolder(io, dir);

    var entries: std.ArrayList(proto.Entry) = .empty;
    var truncated = false;
    var iterator = dir.iterate();
    while (iterator.next(io) catch return error.PathOutsideRoots) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, ".git")) continue;
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
        if (entries.items.len >= cap) {
            truncated = true;
            break;
        }
        var item: proto.Entry = .{ .name = "", .path = "", .kind = .file };
        switch (entry.kind) {
            .directory => item.kind = .directory,
            .file => {
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                item.size = stat.size;
            },
            .sym_link => {
                item.symlink = true;
                const child_relative = try joinRelativeSlash(arena, located.relative(), entry.name);
                if (openBeneath(arena, io, located.base, child_relative, true)) |fd| {
                    (std.Io.Dir{ .handle = fd }).close(io);
                    item.kind = .directory;
                } else |dir_err| {
                    if (dir_err == error.OutOfMemory) return error.OutOfMemory;
                    const fd = openBeneath(arena, io, located.base, child_relative, false) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => continue,
                    };
                    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
                    defer file.close(io);
                    const stat = file.stat(io) catch continue;
                    if (stat.kind != .file) continue;
                    item.size = stat.size;
                }
            },
            else => continue,
        }
        item.name = try arena.dupe(u8, entry.name);
        item.path = try joinRelativeSlash(arena, located.path, entry.name);
        try entries.append(arena, item);
    }
    std.mem.sort(proto.Entry, entries.items, {}, lessThan);
    const absolute = if (located.path.len == 0) located.root.path else try std.fs.path.join(arena, &.{ located.root.path, located.path });
    try markIgnored(arena, absolute, entries.items);
    return .{ .roots = roots, .root = located.root.id, .path = located.path, .entries = entries.items, .truncated = truncated };
}

fn joinRelativeSlash(arena: std.mem.Allocator, base: []const u8, name: []const u8) std.mem.Allocator.Error![]u8 {
    if (base.len == 0 or std.mem.eql(u8, base, ".")) return arena.dupe(u8, name);
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
}

/// Marks entries matched by the repository's ignore rules with one
/// `git check-ignore` per batch. Not a repository / no git: nothing ignored.
/// Output is newline-separated (`-z` needs `--stdin`); names git must quote
/// (tabs, quotes, newlines) simply stay undimmed.
fn markIgnored(arena: std.mem.Allocator, directory: []const u8, entries: []proto.Entry) !void {
    if (entries.len == 0) return;
    var git = git_changes.Git.init(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer git.deinit();
    // check-ignore rejects the `literal` pathspec magic; arguments are plain
    // child names and the output echoes them, so matching stays exact.
    _ = git.env.swapRemove("GIT_LITERAL_PATHSPECS");
    const BATCH: usize = 256;
    var start: usize = 0;
    while (start < entries.len) : (start += BATCH) {
        const batch = entries[start..@min(start + BATCH, entries.len)];
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "check-ignore", "--" });
        // Directory-only patterns (`build/`) need the trailing slash.
        // Symlinks must stay slash-free: git refuses `link/` as "beyond a
        // symbolic link" and fails the whole batch.
        for (batch) |entry| try args.append(arena, if (entry.kind == .directory and !entry.symlink) try std.mem.concat(arena, u8, &.{ entry.name, "/" }) else entry.name);
        const result = git.run(directory, args.items, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        // 0: some ignored, 1: none, 128: not a repository or fatal.
        if (result.exit_code == null or result.exit_code.? != 0) {
            if (result.exit_code != null and result.exit_code.? == 1) continue;
            return;
        }
        var names = std.mem.splitScalar(u8, result.stdout, '\n');
        while (names.next()) |raw| {
            const name = std.mem.trimEnd(u8, raw, "/");
            if (name.len == 0) continue;
            for (batch) |*entry| {
                if (std.mem.eql(u8, entry.name, name)) entry.ignored = true;
            }
        }
    }
}

pub const ReadLimits = struct {
    max_bytes: ?u64 = null,
    max_image_bytes: ?u64 = null,
};

/// Reads a regular file beneath a root for preview. Text is capped at
/// `max_bytes` on a codepoint boundary; images up to `max_image_bytes` are
/// base64; other kinds carry metadata only.
pub fn read(arena: std.mem.Allocator, io: std.Io, roots: []const proto.Root, root_id: []const u8, requested: []const u8, limits: ReadLimits) Error!proto.ReadResult {
    const located = try locate(arena, io, roots, root_id, requested);
    defer located.base.close(io);
    if (located.path.len == 0) return error.NotFile;
    const fd = openBeneath(arena, io, located.base, located.path, false) catch |err| return switch (err) {
        error.NotDir => error.FileNotFound,
        else => err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    try refuseGitFile(io, file);
    const stat = file.stat(io) catch return error.FileNotFound;
    if (stat.kind != .file) return error.NotFile;

    var result: proto.ReadResult = .{
        .root = located.root.id,
        .path = located.path,
        .name = std.fs.path.basename(located.path),
        .size = stat.size,
        .kind = proto.kindForPath(located.path),
        .mime = proto.mimeForPath(located.path),
    };
    switch (result.kind) {
        .external, .binary, .too_large => return result,
        .image => {
            if (stat.size > @min(limits.max_image_bytes orelse proto.DEFAULT_IMAGE_BYTES, proto.MAX_IMAGE_BYTES)) {
                result.kind = .too_large;
                return result;
            }
            const bytes = try readPrefix(arena, io, file, stat.size);
            const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            result.content = std.base64.standard.Encoder.encode(encoded, bytes);
            result.encoding = .base64;
            return result;
        },
        .text, .markdown => {
            const cap = @min(limits.max_bytes orelse proto.DEFAULT_TEXT_BYTES, proto.MAX_TEXT_BYTES);
            const bytes = try readPrefix(arena, io, file, @min(stat.size, cap));
            result.truncated = stat.size > bytes.len;
            const text = if (result.truncated) proto.utf8Prefix(bytes) else bytes;
            if (!proto.looksTextual(text) or !std.unicode.utf8ValidateSlice(text)) {
                result.kind = .binary;
                result.mime = null;
                result.truncated = false;
                return result;
            }
            result.content = text;
            result.encoding = .utf8;
            if (result.mime == null) result.mime = "text/plain";
            if (!result.truncated) result.sha256 = try arena.dupe(u8, &proto.sha256Hex(text));
            return result;
        },
    }
}

/// Replaces an existing text or markdown file beneath a root with `content`
/// when the file still hashes to `base_sha256`. Writes a temp file beside it
/// with the same permission bits, syncs, re-checks the base, then renames it
/// over the target. Never creates, deletes or follows a symlinked target.
pub fn write(arena: std.mem.Allocator, io: std.Io, roots: []const proto.Root, root_id: []const u8, requested: []const u8, content: []const u8, base_sha256: []const u8) WriteError!proto.WriteResult {
    return writeOnlyIn(null, arena, io, roots, root_id, requested, content, base_sha256);
}

/// `write` for a device limited to supervised work, which gets no further than
/// `only_in`, the workspace's own folder.
pub fn writeOnlyIn(only_in: ?[]const u8, arena: std.mem.Allocator, io: std.Io, roots: []const proto.Root, root_id: []const u8, requested: []const u8, content: []const u8, base_sha256: []const u8) WriteError!proto.WriteResult {
    if (!proto.validSha256Hex(base_sha256)) return error.InvalidContent;
    if (content.len > proto.MAX_WRITE_BYTES) return error.TooLarge;
    if (!proto.writableText(content)) return error.InvalidContent;
    const located = try locate(arena, io, roots, root_id, requested);
    defer located.base.close(io);
    if (located.path.len == 0) return error.NotFile;
    switch (proto.kindForPath(located.path)) {
        .text, .markdown => {},
        else => return error.NotText,
    }
    const name = std.fs.path.basename(located.path);
    const parent_path = std.fs.path.dirname(located.path) orelse ".";
    const parent: std.Io.Dir = .{ .handle = openBeneath(arena, io, located.base, parent_path, true) catch |err| return switch (err) {
        error.NotDir => error.FileNotFound,
        else => err,
    } };
    defer parent.close(io);
    if (std.ascii.eqlIgnoreCase(name, ".git")) return error.BelongsToGit;
    try refuseGitFolder(io, parent);
    if (only_in) |folder| if (!writableByDevice(io, folder, parent, name)) return error.NotForDevice;
    // The rename replaces the directory entry, so a symlinked target would
    // turn into a regular file; refuse rather than write through it.
    const entry = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => error.FileNotFound,
        else => error.PathOutsideRoots,
    };
    if (entry.kind != .file) return error.NotFile;
    const permissions: std.Io.File.Permissions = if (comptime std.Io.File.Permissions.has_executable_bit)
        .fromMode(entry.permissions.toMode() & 0o7777)
    else
        entry.permissions;
    try expectBase(arena, io, parent, name, base_sha256);

    var random: [8]u8 = undefined;
    io.random(&random);
    const temp_name = try std.fmt.allocPrint(arena, ".{s}.verde-{s}.tmp", .{ name, &std.fmt.bytesToHex(random, .lower) });
    const temp = parent.createFile(io, temp_name, .{ .exclusive = true, .permissions = permissions }) catch return error.WriteFailed;
    var renamed = false;
    defer if (!renamed) parent.deleteFile(io, temp_name) catch {};
    {
        defer temp.close(io);
        temp.writeStreamingAll(io, content) catch return error.WriteFailed;
        // Creation applies the umask; restore the target's exact bits.
        temp.setPermissions(io, permissions) catch return error.WriteFailed;
        temp.sync(io) catch return error.WriteFailed;
    }
    // Narrow the race with another writer to the rename itself.
    try expectBase(arena, io, parent, name, base_sha256);
    parent.rename(temp_name, parent, name, io) catch return error.WriteFailed;
    renamed = true;
    return .{ .root = located.root.id, .path = located.path, .size = content.len, .sha256 = try arena.dupe(u8, &proto.sha256Hex(content)) };
}

/// Fails unless `name` in `parent` is a regular text file of at most
/// `MAX_WRITE_BYTES` whose content hashes to `base_sha256`.
fn expectBase(arena: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8, base_sha256: []const u8) WriteError!void {
    const fd = openBeneath(arena, io, parent, name, false) catch |err| return switch (err) {
        error.NotDir => error.FileNotFound,
        else => err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = file.stat(io) catch return error.FileNotFound;
    if (stat.kind != .file) return error.NotFile;
    if (stat.size > proto.MAX_WRITE_BYTES) return error.TooLarge;
    const bytes = try readPrefix(arena, io, file, stat.size);
    defer arena.free(bytes);
    if (!proto.looksTextual(bytes) or !std.unicode.utf8ValidateSlice(bytes)) return error.NotText;
    if (!std.mem.eql(u8, &proto.sha256Hex(bytes), base_sha256)) return error.Conflict;
}

fn readPrefix(arena: std.mem.Allocator, io: std.Io, file: std.Io.File, len: u64) Error![]const u8 {
    const buffer = try arena.alloc(u8, @intCast(len));
    const got = file.readPositionalAll(io, buffer, 0) catch return error.FileNotFound;
    return buffer[0..got];
}

// ---------------------------------------------------------------------------
// Tests

/// Linux follows a link that stays inside the root. Elsewhere no link is
/// followed, so links are left out of lists and refused by name.
const FOLLOWS_INNER_LINKS = builtin.os.tag == .linux;

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    root: []const u8,

    fn init() !TestFixture {
        var fixture: TestFixture = .{ .tmp = std.testing.tmpDir(.{}), .arena_state = .init(std.testing.allocator), .base = "", .root = "" };
        errdefer fixture.deinit();
        const io = std.testing.io;
        const a = fixture.arena_state.allocator();
        try fixture.tmp.dir.createDirPath(io, "root/src/nested");
        try fixture.tmp.dir.createDirPath(io, "root/.git");
        try fixture.tmp.dir.createDirPath(io, "root/Zeta");
        try fixture.tmp.dir.createDirPath(io, "outside");
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/b.txt", .data = "hello\n" });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/A.md", .data = "# Title\n" });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "const x = 1;\n" });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "secret" });
        try fixture.tmp.dir.symLink(io, "src", "root/src-link", .{ .is_directory = true });
        try fixture.tmp.dir.symLink(io, "b.txt", "root/b-link.txt", .{});
        try fixture.tmp.dir.symLink(io, "../outside", "root/escape", .{ .is_directory = true });
        try fixture.tmp.dir.symLink(io, "../outside/secret.txt", "root/escape.txt", .{});
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try fixture.tmp.dir.realPath(io, &buffer);
        fixture.base = try a.dupe(u8, buffer[0..len]);
        fixture.root = try std.fs.path.join(a, &.{ fixture.base, "root" });
        return fixture;
    }

    fn deinit(self: *TestFixture) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn roots(self: *TestFixture) []const proto.Root {
        const a = self.arena_state.allocator();
        const items = a.alloc(proto.Root, 1) catch unreachable;
        items[0] = .{ .id = "home", .name = "root", .path = self.root };
        return items;
    }

    /// The folder beside the root is as `init` made it.
    fn expectOutsideUntouched(self: *TestFixture) !void {
        const io = std.testing.io;
        var outside = try self.tmp.dir.openDir(io, "outside", .{ .iterate = true });
        defer outside.close(io);
        var it = outside.iterate();
        var count: usize = 0;
        while (try it.next(io)) |_| count += 1;
        try std.testing.expectEqual(@as(usize, 1), count);
        const secret = try outside.readFileAlloc(io, "secret.txt", self.arena_state.allocator(), .limited(64));
        try std.testing.expectEqualStrings("secret", secret);
    }
};

test "files opened part by part tell a symlinked folder from a file in the way" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/folder");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/folder/a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "s" });
    try tmp.dir.symLink(io, "../outside", "root/leak", .{ .is_directory = true });
    try tmp.dir.symLink(io, "nowhere", "root/dangling", .{ .is_directory = true });
    const root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);

    const file: std.Io.File = .{ .handle = try openByParts(io, root, "folder/a.txt", false), .flags = .{ .nonblocking = false } };
    file.close(io);
    const folder: std.Io.Dir = .{ .handle = try openByParts(io, root, "folder", true) };
    folder.close(io);
    for ([_][]const u8{ "leak/secret.txt", "leak/none.txt", "dangling/a.txt", "folder/../folder/a.txt" }) |path| {
        try std.testing.expectError(error.PathOutsideRoots, openByParts(io, root, path, false));
    }
    try std.testing.expectError(error.PathOutsideRoots, openByParts(io, root, "leak", true));
    try std.testing.expectError(error.NotDir, openByParts(io, root, "folder/a.txt/b.txt", false));
    try std.testing.expectError(error.FileNotFound, openByParts(io, root, "none/a.txt", false));
}

test "files list sorts folders first, hides .git and confines symlinks" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const result = try list(a, io, f.roots(), "home", "", null);
    var names: std.ArrayList(u8) = .empty;
    for (result.entries) |entry| {
        try names.appendSlice(a, entry.name);
        if (entry.kind == .directory) try names.append(a, '/');
        try names.append(a, ' ');
    }
    try std.testing.expectEqualStrings(
        if (FOLLOWS_INNER_LINKS) "src/ src-link/ Zeta/ A.md b-link.txt b.txt " else "src/ Zeta/ A.md b.txt ",
        names.items,
    );
    try std.testing.expectEqualStrings("home", result.root.?);
    try std.testing.expectEqualStrings("", result.path.?);
    try std.testing.expectEqualStrings("src", result.entries[0].path);
    try std.testing.expectEqual(@as(u64, 6), result.entries[result.entries.len - 1].size);

    const nested = try list(a, io, f.roots(), "home", "./src/", null);
    try std.testing.expectEqual(@as(usize, 2), nested.entries.len);
    try std.testing.expectEqualStrings("src", nested.path.?);
    try std.testing.expectEqualStrings("src/nested", nested.entries[0].path);
    if (FOLLOWS_INNER_LINKS) {
        try std.testing.expect(result.entries[1].symlink);
        try std.testing.expectEqual(@as(u64, 6), result.entries[4].size);
        const linked = try list(a, io, f.roots(), "home", "./src-link/", null);
        try std.testing.expectEqual(@as(usize, 2), linked.entries.len);
        try std.testing.expectEqualStrings("src-link", linked.path.?);
        try std.testing.expectEqualStrings("src-link/nested", linked.entries[0].path);
    } else {
        try std.testing.expectError(error.PathOutsideRoots, list(a, io, f.roots(), "home", "./src-link/", null));
        try std.testing.expectError(error.PathOutsideRoots, list(a, io, f.roots(), "home", "src-link/nested", null));
    }

    const capped = try list(a, io, f.roots(), "home", "", 2);
    try std.testing.expectEqual(@as(usize, 2), capped.entries.len);
    try std.testing.expect(capped.truncated);

    try std.testing.expectError(error.PathOutsideRoots, list(a, io, f.roots(), "home", "escape", null));
    // One link further in is no way out either.
    try f.tmp.dir.symLink(io, "../../outside", "root/src/nested/up", .{ .is_directory = true });
    try f.tmp.dir.symLink(io, f.base, "root/src/nested/absolute", .{ .is_directory = true });
    const deep = try list(a, io, f.roots(), "home", "src/nested", null);
    try std.testing.expectEqual(@as(usize, 0), deep.entries.len);
    for ([_][]const u8{ "src/nested/up", "src/nested/absolute", "src/nested/absolute/outside" }) |path| {
        try std.testing.expect(std.meta.isError(list(a, io, f.roots(), "home", path, null)));
    }
    try std.testing.expectError(error.InvalidPath, list(a, io, f.roots(), "home", "../outside", null));
    try std.testing.expectError(error.InvalidPath, list(a, io, f.roots(), "home", f.base, null));
    try std.testing.expectError(error.RootNotFound, list(a, io, f.roots(), "nope", "", null));
    try std.testing.expectError(error.FileNotFound, list(a, io, f.roots(), "home", "missing", null));
    try std.testing.expectError(error.NotDir, list(a, io, f.roots(), "home", "b.txt", null));
}

test "files read classifies, caps and confines" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const text = try read(a, io, f.roots(), "home", "src/main.zig", .{});
    try std.testing.expectEqual(proto.ContentKind.text, text.kind);
    try std.testing.expectEqualStrings("const x = 1;\n", text.content);
    try std.testing.expectEqualStrings("src/main.zig", text.path);
    try std.testing.expectEqualStrings("main.zig", text.name);
    try std.testing.expect(!text.truncated);

    const markdown = try read(a, io, f.roots(), "home", "A.md", .{});
    try std.testing.expectEqual(proto.ContentKind.markdown, markdown.kind);

    const capped = try read(a, io, f.roots(), "home", "b.txt", .{ .max_bytes = 3 });
    try std.testing.expectEqualStrings("hel", capped.content);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqual(@as(u64, 6), capped.size);

    if (FOLLOWS_INNER_LINKS) {
        const linked = try read(a, io, f.roots(), "home", "b-link.txt", .{});
        try std.testing.expectEqualStrings("hello\n", linked.content);
        const through = try read(a, io, f.roots(), "home", "src-link/main.zig", .{});
        try std.testing.expectEqualStrings("const x = 1;\n", through.content);
    } else {
        try std.testing.expectError(error.PathOutsideRoots, read(a, io, f.roots(), "home", "b-link.txt", .{}));
        try std.testing.expectError(error.PathOutsideRoots, read(a, io, f.roots(), "home", "src-link/main.zig", .{}));
    }

    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/blob.dat", .data = "ab\x00cd" });
    const blob = try read(a, io, f.roots(), "home", "blob.dat", .{});
    try std.testing.expectEqual(proto.ContentKind.binary, blob.kind);
    try std.testing.expectEqualStrings("", blob.content);

    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/pic.png", .data = "\x89PNG" });
    const image = try read(a, io, f.roots(), "home", "pic.png", .{});
    try std.testing.expectEqual(proto.ContentKind.image, image.kind);
    try std.testing.expectEqual(proto.Encoding.base64, image.encoding);
    try std.testing.expectEqualStrings("iVBORw==", image.content);
    const big_image = try read(a, io, f.roots(), "home", "pic.png", .{ .max_image_bytes = 2 });
    try std.testing.expectEqual(proto.ContentKind.too_large, big_image.kind);
    try std.testing.expectEqualStrings("", big_image.content);

    try std.testing.expectError(error.NotFile, read(a, io, f.roots(), "home", "src", .{}));
    try std.testing.expectError(error.NotFile, read(a, io, f.roots(), "home", "", .{}));
    try std.testing.expectError(error.PathOutsideRoots, read(a, io, f.roots(), "home", "escape.txt", .{}));
    try std.testing.expectError(error.PathOutsideRoots, read(a, io, f.roots(), "home", "escape/secret.txt", .{}));
    try f.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ f.base, "outside/secret.txt" }), "root/absolute.txt", .{});
    try std.testing.expectError(error.PathOutsideRoots, read(a, io, f.roots(), "home", "absolute.txt", .{}));
    try std.testing.expectError(error.InvalidPath, read(a, io, f.roots(), "home", "../outside/secret.txt", .{}));
    try std.testing.expectError(error.InvalidPath, read(a, io, f.roots(), "home", "/etc/passwd", .{}));
}

test "files read hashes complete text only" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const text = try read(a, io, f.roots(), "home", "b.txt", .{});
    try std.testing.expectEqualStrings(&proto.sha256Hex("hello\n"), text.sha256.?);
    const capped = try read(a, io, f.roots(), "home", "b.txt", .{ .max_bytes = 3 });
    try std.testing.expect(capped.sha256 == null);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/pic.png", .data = "\x89PNG" });
    try std.testing.expect((try read(a, io, f.roots(), "home", "pic.png", .{})).sha256 == null);
}

test "files write replaces text atomically and keeps permissions" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const before = try read(a, io, f.roots(), "home", "src/main.zig", .{});
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const file = try f.tmp.dir.openFile(io, "root/src/main.zig", .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o751));
    }
    const result = try write(a, io, f.roots(), "home", "./src//main.zig", "const x = 2;\n", before.sha256.?);
    try std.testing.expectEqualStrings("src/main.zig", result.path);
    try std.testing.expectEqualStrings("home", result.root);
    try std.testing.expectEqual(@as(u64, 13), result.size);
    try std.testing.expectEqualStrings(&proto.sha256Hex("const x = 2;\n"), result.sha256);
    const after = try read(a, io, f.roots(), "home", "src/main.zig", .{});
    try std.testing.expectEqualStrings("const x = 2;\n", after.content);
    try std.testing.expectEqualStrings(result.sha256, after.sha256.?);
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const stat = try f.tmp.dir.statFile(io, "root/src/main.zig", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o751), stat.permissions.toMode() & 0o7777);
    }
    // No temp file is left beside the target.
    var dir = try f.tmp.dir.openDir(io, "root/src", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 2), count);

    // The old hash is now stale: a second write from the same read conflicts.
    try std.testing.expectError(error.Conflict, write(a, io, f.roots(), "home", "src/main.zig", "lost\n", before.sha256.?));
    try std.testing.expectEqualStrings("const x = 2;\n", (try read(a, io, f.roots(), "home", "src/main.zig", .{})).content);
    // Markdown and empty content are fine.
    const md = try read(a, io, f.roots(), "home", "A.md", .{});
    _ = try write(a, io, f.roots(), "home", "A.md", "", md.sha256.?);
}

test "files write refuses escapes, non-text, large and new files" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const hash = proto.sha256Hex("hello\n");
    const secret = proto.sha256Hex("secret");
    try std.testing.expectError(error.InvalidPath, write(a, io, f.roots(), "home", "../outside/secret.txt", "x", &secret));
    try std.testing.expectError(error.InvalidPath, write(a, io, f.roots(), "home", f.root, "x", &hash));
    try std.testing.expectError(error.NotFile, write(a, io, f.roots(), "home", "escape.txt", "x", &secret));
    try std.testing.expectError(error.PathOutsideRoots, write(a, io, f.roots(), "home", "escape/secret.txt", "x", &secret));
    try std.testing.expect(std.meta.isError(write(a, io, f.roots(), "home", "escape/new.txt", "x", &secret)));
    try f.expectOutsideUntouched();
    // A symlink inside the root is not written through either.
    try std.testing.expectError(error.NotFile, write(a, io, f.roots(), "home", "b-link.txt", "x", &hash));
    try std.testing.expectError(error.FileNotFound, write(a, io, f.roots(), "home", "new.txt", "x", &hash));
    try std.testing.expectError(error.NotFile, write(a, io, f.roots(), "home", "src", "x", &hash));
    try std.testing.expectError(error.NotFile, write(a, io, f.roots(), "home", "", "x", &hash));
    try std.testing.expectError(error.RootNotFound, write(a, io, f.roots(), "nope", "b.txt", "x", &hash));
    try std.testing.expectError(error.InvalidContent, write(a, io, f.roots(), "home", "b.txt", "x", "not-a-hash"));
    try std.testing.expectError(error.InvalidContent, write(a, io, f.roots(), "home", "b.txt", "a\x00b", &hash));
    try std.testing.expectError(error.InvalidContent, write(a, io, f.roots(), "home", "b.txt", "a\xff", &hash));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/blob.dat", .data = "ab\x00cd" });
    try std.testing.expectError(error.NotText, write(a, io, f.roots(), "home", "blob.dat", "x", &proto.sha256Hex("ab\x00cd")));
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/pic.png", .data = "\x89PNG" });
    try std.testing.expectError(error.NotText, write(a, io, f.roots(), "home", "pic.png", "x", &proto.sha256Hex("\x89PNG")));
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/doc.pdf", .data = "%PDF" });
    try std.testing.expectError(error.NotText, write(a, io, f.roots(), "home", "doc.pdf", "x", &proto.sha256Hex("%PDF")));

    // A file larger than the cap is only ever read truncated (no sha256), and
    // the write refuses it even with the right hash; so does oversized content.
    const big = try a.alloc(u8, proto.MAX_WRITE_BYTES + 1);
    @memset(big, 'a');
    try f.tmp.dir.writeFile(io, .{ .sub_path = "root/big.txt", .data = big });
    const truncated = try read(a, io, f.roots(), "home", "big.txt", .{ .max_bytes = proto.MAX_WRITE_BYTES });
    try std.testing.expect(truncated.truncated and truncated.sha256 == null);
    try std.testing.expectError(error.TooLarge, write(a, io, f.roots(), "home", "big.txt", "x", &proto.sha256Hex(big)));
    try std.testing.expectError(error.TooLarge, write(a, io, f.roots(), "home", "b.txt", big, &hash));
    try std.testing.expectEqualStrings("hello\n", (try read(a, io, f.roots(), "home", "b.txt", .{})).content);
}

test "what git keeps for itself is neither listed, read nor written" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const text = "[core]\n";
    const hash = proto.sha256Hex(text);
    const dir = f.tmp.dir;
    // A repository, one kept under another name with a worktree beside it, and
    // a folder that only looks a little like one.
    for ([_][]const u8{ "root/sub/.git/hooks", "root/shared/objects", "root/shared/refs", "root/shared/worktrees/w", "root/w", "root/notes/refs", "root/.GIT-notes" }) |path| try dir.createDirPath(io, path);
    for ([_][]const u8{ "root/.git/config", "root/sub/.git/config", "root/sub/.git/hooks/pre-push", "root/shared/HEAD", "root/shared/config", "root/shared/worktrees/w/config", "root/w/.git", "root/notes/HEAD", "root/notes/config", "root/.GIT-notes/config", "root/.gitignore" }) |path|
        try dir.writeFile(io, .{ .sub_path = path, .data = text });
    try dir.symLink(io, ".git", "root/plain-name", .{ .is_directory = true });
    try dir.symLink(io, "sub/.git/config", "root/settings.txt", .{});

    for ([_][]const u8{ ".git", "sub/.git", "sub/.git/hooks", "shared", "shared/worktrees/w" }) |path|
        try std.testing.expectError(error.BelongsToGit, list(a, io, f.roots(), "home", path, null));
    for ([_][]const u8{ ".git/config", "sub/.git/config", "sub/.git/hooks/pre-push", "./sub//.git/config", "shared/config", "shared/worktrees/w/config", "w/.git" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expectError(error.BelongsToGit, read(a, io, f.roots(), "home", path, .{}));
        try std.testing.expectError(error.BelongsToGit, write(a, io, f.roots(), "home", path, "x", &hash));
    }
    // Off Linux a linked folder isn't followed at all.
    if (FOLLOWS_INNER_LINKS) {
        try std.testing.expectError(error.BelongsToGit, list(a, io, f.roots(), "home", "plain-name", null));
        try std.testing.expectError(error.BelongsToGit, read(a, io, f.roots(), "home", "plain-name/config", .{}));
        try std.testing.expectError(error.BelongsToGit, write(a, io, f.roots(), "home", "plain-name/config", "x", &hash));
        try std.testing.expectError(error.BelongsToGit, read(a, io, f.roots(), "home", "settings.txt", .{}));
    }
    // Another spelling of the name, where the file system takes it for the same
    // one and where it is a folder of its own.
    dir.createDirPath(io, "root/case/.GIT") catch {};
    try dir.writeFile(io, .{ .sub_path = "root/case/.GIT/config", .data = text });
    try std.testing.expectError(error.BelongsToGit, read(a, io, f.roots(), "home", "case/.GIT/config", .{}));
    try std.testing.expectError(error.BelongsToGit, write(a, io, f.roots(), "home", "case/.GIT/config", "x", &hash));
    try std.testing.expectEqual(@as(usize, 0), (try list(a, io, f.roots(), "home", "case", null)).entries.len);
    // A folder named in `verde.toml` can be git's own as well.
    const inside = try a.dupe(proto.Root, &.{.{ .id = "x", .name = "x", .path = try std.fs.path.join(a, &.{ f.root, ".git" }) }});
    try std.testing.expectError(error.BelongsToGit, read(a, io, inside, "x", "config", .{}));

    for ([_][]const u8{ "notes/config", ".GIT-notes/config", ".gitignore" }) |path| {
        const before = try read(a, io, f.roots(), "home", path, .{});
        _ = try write(a, io, f.roots(), "home", path, "changed\n", before.sha256.?);
    }
    try std.testing.expectEqualStrings(text, try dir.readFileAlloc(io, "root/.git/config", a, .limited(64)));
    try std.testing.expectEqualStrings(text, try dir.readFileAlloc(io, "root/shared/config", a, .limited(64)));
}

test "a limited device writes ordinary files below the workspace's own folder" {
    var f = try TestFixture.init();
    defer f.deinit();
    const a = f.arena_state.allocator();
    const io = std.testing.io;
    const text = "before\n";
    const hash = proto.sha256Hex(text);
    for ([_][]const u8{ "root/.config/sub", "root/src/.hidden", "root-other" }) |path| try f.tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "root/plain.txt", "root/src/plain.txt", "root/.envrc", "root/verde.toml", "root/src/VERDE.toml", "root/.config/sub/a.txt", "root/src/.hidden/a.txt", "root-other/a.txt", "outside/a.txt" }) |path|
        try f.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    try f.tmp.dir.symLink(io, ".config/sub", "root/linked", .{ .is_directory = true });
    const roots = try a.dupe(proto.Root, &.{
        f.roots()[0],
        // Folders that `verde.toml` adds.
        .{ .id = "beside", .name = "beside", .path = try std.fs.path.join(a, &.{ f.base, "root-other" }) },
        .{ .id = "hidden", .name = "hidden", .path = try std.fs.path.join(a, &.{ f.root, ".config" }) },
        .{ .id = "src", .name = "src", .path = try std.fs.path.join(a, &.{ f.root, "src" }) },
    });
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "home", ".envrc", false },
        .{ "home", "verde.toml", false },
        .{ "home", "src/VERDE.toml", false },
        .{ "home", ".config/sub/a.txt", false },
        .{ "home", "src/.hidden/a.txt", false },
        .{ "beside", "a.txt", false },
        .{ "hidden", "sub/a.txt", false },
        .{ "home", "plain.txt", true },
        .{ "src", "plain.txt", true },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        const written = writeOnlyIn(f.root, a, io, roots, case[0], case[1], "after\n", &hash);
        if (case[2]) {
            _ = try written;
        } else {
            try std.testing.expectError(error.NotForDevice, written);
            // The computer itself may.
            _ = try write(a, io, roots, case[0], case[1], text, &hash);
        }
    }
    if (FOLLOWS_INNER_LINKS) try std.testing.expectError(error.NotForDevice, writeOnlyIn(f.root, a, io, roots, "home", "linked/a.txt", "after\n", &hash));
    // A workspace folder that is gone allows nothing.
    try std.testing.expectError(error.NotForDevice, writeOnlyIn("/nonexistent/verde", a, io, roots, "home", "plain.txt", text, &proto.sha256Hex("after\n")));
}

test "joinRelativeSlash always uses forward slashes for RPC and openBeneath paths" {
    const allocator = std.testing.allocator;
    const root_child = try joinRelativeSlash(allocator, "", "README.md");
    defer allocator.free(root_child);
    try std.testing.expectEqualStrings("README.md", root_child);

    const dot_child = try joinRelativeSlash(allocator, ".", "sub");
    defer allocator.free(dot_child);
    try std.testing.expectEqualStrings("sub", dot_child);

    const nested = try joinRelativeSlash(allocator, "src/daemon", "workspace_files.zig");
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("src/daemon/workspace_files.zig", nested);
}
