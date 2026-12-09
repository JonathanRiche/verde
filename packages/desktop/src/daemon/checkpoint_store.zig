//! Verde-private content-addressed store for turn checkpoints.
//!
//! Lives at `<daemon data dir>/checkpoints.git`, laid out as a bare git
//! repository (`HEAD`, `config`, `objects/xx/<38 hex>`), so `git --git-dir=...
//! cat-file blob <oid>` can read it for debugging. Verde writes and reads the
//! loose blob objects itself (SHA-1 over `blob <len>\0<bytes>`, zlib), so a
//! capture never spawns git and the stored bytes are exactly the bytes hashed.
//! The store never holds refs and nothing outside Verde gc's it; Verde sweeps
//! unreferenced objects by retention (`sweep`).
//!
//! Reads verify the object header and SHA-1, so a damaged object is reported
//! as `error.CorruptObject` instead of restoring wrong bytes.
//!
//! This module owns no locks. Concurrent `put`s of the same object are safe:
//! each writes a private temporary file and renames it into place.

const std = @import("std");

const log = std.log.scoped(.checkpoint_store);

pub const DIR_NAME = "checkpoints.git";
/// Largest blob the store accepts; matches the attribution hash read limit.
pub const MAX_BLOB_BYTES: usize = 16 * 1024 * 1024;

pub const Oid = [20]u8;
pub const HEX_LEN = 40;

pub const Error = error{
    OutOfMemory,
    StoreUnavailable,
    ObjectMissing,
    CorruptObject,
    TooLarge,
};

/// What a path held at one moment: nothing, exact bytes, or something the
/// checkpoint cannot restore (with a short reason for the review sheet).
pub const Kind = enum(u8) {
    absent = 0,
    blob = 1,
    unrestorable = 2,
};

pub const Image = struct {
    kind: Kind,
    oid: Oid = std.mem.zeroes(Oid),
    /// Permission bits (e.g. 0o644 / 0o755) for blobs.
    mode: u32 = 0,
    /// Static string; only for `unrestorable`.
    reason: []const u8 = "",

    pub const absent: Image = .{ .kind = .absent };

    pub fn unrestorable(reason: []const u8) Image {
        return .{ .kind = .unrestorable, .reason = reason };
    }

    pub fn blob(oid: Oid, mode: u32) Image {
        return .{ .kind = .blob, .oid = oid, .mode = mode };
    }

    /// Same content as git sees it: kind, bytes, and the executable bit.
    pub fn sameContent(a: Image, b: Image) bool {
        if (a.kind != b.kind) return false;
        return switch (a.kind) {
            .absent => true,
            .blob => std.mem.eql(u8, &a.oid, &b.oid) and executable(a.mode) == executable(b.mode),
            .unrestorable => false,
        };
    }
};

pub fn executable(mode: u32) bool {
    return mode & 0o111 != 0;
}

/// Git blob id of `bytes`.
pub fn blobOid(bytes: []const u8) Oid {
    var hasher = std.crypto.hash.Sha1.init(.{});
    var header_buf: [32]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf, "blob {d}\x00", .{bytes.len}) catch unreachable;
    hasher.update(header);
    hasher.update(bytes);
    var out: Oid = undefined;
    hasher.final(&out);
    return out;
}

pub fn hex(oid: Oid) [HEX_LEN]u8 {
    return std.fmt.bytesToHex(oid, .lower);
}

pub fn parseHex(text: []const u8) ?Oid {
    if (text.len != HEX_LEN) return null;
    var out: Oid = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

pub const Store = struct {
    /// Absolute path of the bare repository directory.
    root: []const u8,

    /// Create the repository layout if missing. `root` is borrowed.
    pub fn open(io: std.Io, root: []const u8) Error!Store {
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.createDirPathOpen(io, root, .{}) catch return error.StoreUnavailable;
        defer dir.close(io);
        dir.createDirPath(io, "objects") catch return error.StoreUnavailable;
        dir.createDirPath(io, "refs") catch return error.StoreUnavailable;
        ensureFile(io, dir, "HEAD", "ref: refs/heads/main\n");
        ensureFile(io, dir, "config", "[core]\n\trepositoryformatversion = 0\n\tbare = true\n");
        return .{ .root = root };
    }

    fn ensureFile(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) void {
        dir.access(io, name, .{}) catch {
            dir.writeFile(io, .{ .sub_path = name, .data = data }) catch {};
        };
    }

    fn objectPath(self: Store, buf: []u8, oid: Oid) []const u8 {
        const text = hex(oid);
        return std.fmt.bufPrint(buf, "{s}/objects/{s}/{s}", .{ self.root, text[0..2], text[2..] }) catch "";
    }

    pub fn has(self: Store, io: std.Io, oid: Oid) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.objectPath(&buf, oid);
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        return stat.size > 0;
    }

    /// `has`, and when present refresh the object's mtime so a sweep that
    /// computed its live set before this reuse cannot delete it (sweeps keep
    /// objects younger than an hour).
    pub fn reuse(self: Store, io: std.Io, oid: Oid) bool {
        if (!self.has(io, oid)) return false;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.objectPath(&buf, oid);
        std.Io.Dir.cwd().setTimestamps(io, path, .{ .modify_timestamp = .now }) catch {};
        return true;
    }

    /// Store `bytes`, returning their blob id. Existing objects are reused.
    pub fn put(self: Store, gpa: std.mem.Allocator, io: std.Io, bytes: []const u8) Error!Oid {
        if (bytes.len > MAX_BLOB_BYTES) return error.TooLarge;
        const oid = blobOid(bytes);
        if (self.reuse(io, oid)) return oid;

        var header_buf: [32]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "blob {d}\x00", .{bytes.len}) catch unreachable;
        const compressed = deflateAlloc(gpa, header, bytes) catch return error.OutOfMemory;
        defer gpa.free(compressed);

        const text = hex(oid);
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/objects/{s}", .{ self.root, text[0..2] }) catch return error.StoreUnavailable;
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.StoreUnavailable;
        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}/tmp_obj_{x}", .{ dir_path, std.mem.readInt(u64, &nonce, .little) }) catch return error.StoreUnavailable;
        var final_buf: [std.fs.max_path_bytes]u8 = undefined;
        const final_path = self.objectPath(&final_buf, oid);
        writeSynced(io, tmp_path, compressed, 0o444) catch {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return error.StoreUnavailable;
        };
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), final_path, io) catch {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return error.StoreUnavailable;
        };
        return oid;
    }

    /// Read and verify one blob. Caller frees.
    pub fn get(self: Store, gpa: std.mem.Allocator, io: std.Io, oid: Oid) Error![]u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.objectPath(&buf, oid);
        const compressed = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(MAX_BLOB_BYTES + 64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return error.ObjectMissing,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptObject,
        };
        defer gpa.free(compressed);
        var in: std.Io.Reader = .fixed(compressed);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var decompress: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
        _ = decompress.reader.streamRemaining(&out.writer) catch return error.CorruptObject;
        const raw = out.written();
        const nul = std.mem.indexOfScalar(u8, raw, 0) orelse return error.CorruptObject;
        const header = raw[0..nul];
        if (!std.mem.startsWith(u8, header, "blob ")) return error.CorruptObject;
        const len = std.fmt.parseInt(usize, header["blob ".len..], 10) catch return error.CorruptObject;
        const body = raw[nul + 1 ..];
        if (body.len != len) return error.CorruptObject;
        if (!std.mem.eql(u8, &blobOid(body), &oid)) return error.CorruptObject;
        return gpa.dupe(u8, body) catch error.OutOfMemory;
    }

    pub const SweepResult = struct {
        removed: usize = 0,
        freed_bytes: u64 = 0,
        kept_bytes: u64 = 0,
    };

    /// Delete loose objects not in `live` whose files are older than
    /// `min_age_ns` (objects written by in-flight captures are young), plus
    /// stale temporary files. `now_ns` is wall-clock nanoseconds.
    pub fn sweep(
        self: Store,
        io: std.Io,
        live: *const std.AutoHashMapUnmanaged(Oid, void),
        now_ns: i128,
        min_age_ns: i128,
    ) SweepResult {
        var result: SweepResult = .{};
        var objects_buf: [std.fs.max_path_bytes]u8 = undefined;
        const objects_path = std.fmt.bufPrint(&objects_buf, "{s}/objects", .{self.root}) catch return result;
        var objects = std.Io.Dir.cwd().openDir(io, objects_path, .{ .iterate = true }) catch return result;
        defer objects.close(io);
        var fan_it = objects.iterate();
        while (fan_it.next(io) catch null) |fan| {
            if (fan.kind != .directory or fan.name.len != 2) continue;
            var fan_dir = objects.openDir(io, fan.name, .{ .iterate = true }) catch continue;
            defer fan_dir.close(io);
            var it = fan_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                const stat = fan_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                const young = now_ns - stat.mtime.nanoseconds < min_age_ns;
                const is_temp = std.mem.startsWith(u8, entry.name, "tmp_obj_");
                var live_object = false;
                if (!is_temp) {
                    var hex_buf: [HEX_LEN]u8 = undefined;
                    if (entry.name.len == HEX_LEN - 2) {
                        @memcpy(hex_buf[0..2], fan.name);
                        @memcpy(hex_buf[2..], entry.name);
                        if (parseHex(&hex_buf)) |oid| live_object = live.contains(oid);
                    }
                }
                if (live_object or young) {
                    result.kept_bytes += stat.size;
                    continue;
                }
                fan_dir.deleteFile(io, entry.name) catch {
                    result.kept_bytes += stat.size;
                    continue;
                };
                result.removed += 1;
                result.freed_bytes += stat.size;
            }
        }
        return result;
    }

    /// Bytes held by loose objects.
    pub fn totalBytes(self: Store, io: std.Io) u64 {
        var total: u64 = 0;
        var objects_buf: [std.fs.max_path_bytes]u8 = undefined;
        const objects_path = std.fmt.bufPrint(&objects_buf, "{s}/objects", .{self.root}) catch return 0;
        var objects = std.Io.Dir.cwd().openDir(io, objects_path, .{ .iterate = true }) catch return 0;
        defer objects.close(io);
        var fan_it = objects.iterate();
        while (fan_it.next(io) catch null) |fan| {
            if (fan.kind != .directory or fan.name.len != 2) continue;
            var fan_dir = objects.openDir(io, fan.name, .{ .iterate = true }) catch continue;
            defer fan_dir.close(io);
            var it = fan_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                const stat = fan_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                total += stat.size;
            }
        }
        return total;
    }
};

/// zlib stream of `header ++ body`.
fn deflateAlloc(gpa: std.mem.Allocator, header: []const u8, body: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.ensureUnusedCapacity(64 + body.len / 2);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(compress);
    compress.* = std.compress.flate.Compress.init(&out.writer, window, .zlib, .level_1) catch return error.OutOfMemory;
    compress.writer.writeAll(header) catch return error.OutOfMemory;
    compress.writer.writeAll(body) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Write `bytes` to a new file at `path` with exact permission bits and fsync.
pub fn writeSynced(io: std.Io, path: []const u8, bytes: []const u8, mode: u32) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = permissionsFromMode(mode) });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    file.setPermissions(io, permissionsFromMode(mode)) catch {};
    try file.sync(io);
}

pub fn permissionsFromMode(mode: u32) std.Io.File.Permissions {
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        return @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(mode & 0o7777))));
    }
    return .default_file;
}

pub fn modeFromPermissions(permissions: std.Io.File.Permissions) u32 {
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        return @as(u32, @intCast(@backingInt(permissions))) & 0o7777;
    }
    return 0o644;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const TestStore = struct {
    tmp: testing.TmpDir,
    root: []u8,
    store: Store,

    fn init() !TestStore {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(base);
        const root = try std.fs.path.join(testing.allocator, &.{ base, DIR_NAME });
        errdefer testing.allocator.free(root);
        return .{ .tmp = tmp, .root = root, .store = try Store.open(testing.io, root) };
    }

    fn deinit(self: *TestStore) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "checkpoint store round-trips bytes, dedupes, and uses git blob ids" {
    var ts = try TestStore.init();
    defer ts.deinit();
    // `printf 'hello\n' | git hash-object --stdin`
    const expected = parseHex("ce013625030ba8dba906f756967f9e9ca394464a").?;
    const oid = try ts.store.put(testing.allocator, testing.io, "hello\n");
    try testing.expectEqualSlices(u8, &expected, &oid);
    const again = try ts.store.put(testing.allocator, testing.io, "hello\n");
    try testing.expectEqualSlices(u8, &oid, &again);
    const bytes = try ts.store.get(testing.allocator, testing.io, oid);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("hello\n", bytes);

    // Binary and empty content.
    var binary: [4096]u8 = undefined;
    for (&binary, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    const binary_oid = try ts.store.put(testing.allocator, testing.io, &binary);
    const binary_back = try ts.store.get(testing.allocator, testing.io, binary_oid);
    defer testing.allocator.free(binary_back);
    try testing.expectEqualSlices(u8, &binary, binary_back);
    const empty_oid = try ts.store.put(testing.allocator, testing.io, "");
    const empty_back = try ts.store.get(testing.allocator, testing.io, empty_oid);
    defer testing.allocator.free(empty_back);
    try testing.expectEqual(@as(usize, 0), empty_back.len);

    try testing.expect(ts.store.totalBytes(testing.io) > 0);
}

test "checkpoint store rejects missing, oversized, and corrupt objects" {
    var ts = try TestStore.init();
    defer ts.deinit();
    try testing.expectError(error.ObjectMissing, ts.store.get(testing.allocator, testing.io, blobOid("never stored")));

    const oid = try ts.store.put(testing.allocator, testing.io, "important bytes\n");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = ts.store.objectPath(&buf, oid);
    // Garbage in place of the zlib stream.
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "not zlib at all" });
    try testing.expectError(error.CorruptObject, ts.store.get(testing.allocator, testing.io, oid));
    // A valid object stored under the wrong id fails the hash check.
    const other = try ts.store.put(testing.allocator, testing.io, "different bytes\n");
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, ts.store.objectPath(&other_buf, other), testing.allocator, .unlimited);
    defer testing.allocator.free(other_bytes);
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = other_bytes });
    try testing.expectError(error.CorruptObject, ts.store.get(testing.allocator, testing.io, oid));
    // A truncated stream.
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = other_bytes[0 .. other_bytes.len / 2] });
    try testing.expectError(error.CorruptObject, ts.store.get(testing.allocator, testing.io, oid));

    const huge = try testing.allocator.alloc(u8, MAX_BLOB_BYTES + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    try testing.expectError(error.TooLarge, ts.store.put(testing.allocator, testing.io, huge));
}

test "checkpoint sweep keeps live and young objects and frees the rest" {
    var ts = try TestStore.init();
    defer ts.deinit();
    const keep = try ts.store.put(testing.allocator, testing.io, "keep\n");
    const drop = try ts.store.put(testing.allocator, testing.io, "drop\n");
    var live: std.AutoHashMapUnmanaged(Oid, void) = .empty;
    defer live.deinit(testing.allocator);
    try live.put(testing.allocator, keep, {});

    const now: i128 = std.Io.Clock.real.now(testing.io).nanoseconds;
    // Everything is younger than an hour: nothing is removed.
    const young = ts.store.sweep(testing.io, &live, now, std.time.ns_per_hour);
    try testing.expectEqual(@as(usize, 0), young.removed);
    try testing.expect(ts.store.has(testing.io, drop));
    // Pretend an hour passed.
    const aged = ts.store.sweep(testing.io, &live, now + 2 * std.time.ns_per_hour, std.time.ns_per_hour);
    try testing.expectEqual(@as(usize, 1), aged.removed);
    try testing.expect(ts.store.has(testing.io, keep));
    try testing.expect(!ts.store.has(testing.io, drop));
}

test "checkpoint store objects are readable by git itself" {
    var ts = try TestStore.init();
    defer ts.deinit();
    const oid = try ts.store.put(testing.allocator, testing.io, "git can read this\n");
    const text = hex(oid);
    const git_dir = try std.fmt.allocPrint(testing.allocator, "--git-dir={s}", .{ts.root});
    defer testing.allocator.free(git_dir);
    const result = std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "git", git_dir, "cat-file", "blob", &text },
    }) catch return error.SkipZigTest;
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (result.term != .exited) return error.SkipZigTest;
    try testing.expectEqualStrings("git can read this\n", result.stdout);
}
