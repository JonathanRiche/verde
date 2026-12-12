//! Local review queue. Acknowledging a notification on focus must not dismiss a result.
//! Own the IDs independently of projections so replacing a thread cannot lose a review.
const std = @import("std");

const Key = struct {
    workspace: []const u8,
    thread: []const u8,

    fn deinit(self: Key, allocator: std.mem.Allocator) void {
        allocator.free(self.workspace);
        allocator.free(self.thread);
    }
};

const Context = struct {
    pub fn hash(_: Context, key: Key) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, key.workspace), key.thread);
    }

    pub fn eql(_: Context, a: Key, b: Key) bool {
        return std.mem.eql(u8, a.workspace, b.workspace) and std.mem.eql(u8, a.thread, b.thread);
    }
};

const name = "sidebar-reviews";
const Entry = struct { key: Key, at: i64 };

pub const Queue = struct {
    entries: std.HashMapUnmanaged(Key, i64, Context, 80) = .empty,

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |key| key.deinit(allocator);
        self.entries.deinit(allocator);
        self.* = .{};
    }

    pub fn get(self: *const Queue, workspace: []const u8, thread: []const u8) i64 {
        return self.entries.get(.{ .workspace = workspace, .thread = thread }) orelse 0;
    }

    pub fn put(self: *Queue, allocator: std.mem.Allocator, workspace: []const u8, thread: []const u8, at: i64) !void {
        if (workspace.len == 0 or thread.len == 0 or at <= 0) return;
        const slot = try self.entries.getOrPut(allocator, .{ .workspace = workspace, .thread = thread });
        if (slot.found_existing) {
            slot.value_ptr.* = @max(at, slot.value_ptr.*);
            return;
        }
        errdefer _ = self.entries.remove(.{ .workspace = workspace, .thread = thread });
        const owned = try allocator.dupe(u8, workspace);
        errdefer allocator.free(owned);
        const id = try allocator.dupe(u8, thread);
        slot.key_ptr.* = .{ .workspace = owned, .thread = id };
        slot.value_ptr.* = at;
    }

    pub fn remove(self: *Queue, allocator: std.mem.Allocator, workspace: []const u8, thread: []const u8, at: i64) bool {
        if (at <= 0 or self.get(workspace, thread) != at) return false;
        const key = self.entries.fetchRemove(.{ .workspace = workspace, .thread = thread }).?.key;
        key.deinit(allocator);
        return true;
    }

    pub fn load(self: *Queue, allocator: std.mem.Allocator, path: []const u8) !void {
        if (path.len == 0) return;
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        const bytes = dir.readFileAlloc(io, name, allocator, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer allocator.free(bytes);
        const parsed = try std.json.parseFromSlice([]Entry, allocator, bytes, .{});
        defer parsed.deinit();
        for (parsed.value) |entry| try self.put(allocator, entry.key.workspace, entry.key.thread, entry.at);
    }

    pub fn save(self: *const Queue, allocator: std.mem.Allocator, path: []const u8) !void {
        if (path.len == 0) return;
        const rows = try allocator.alloc(Entry, self.entries.count());
        defer allocator.free(rows);
        var it = self.entries.iterator();
        for (rows) |*row| {
            const entry = it.next().?;
            row.* = .{ .key = entry.key_ptr.*, .at = entry.value_ptr.* };
        }
        const data = try std.json.Stringify.valueAlloc(allocator, rows, .{});
        defer allocator.free(data);
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        const temp = "sidebar-reviews.tmp";
        {
            var file = try dir.createFile(io, temp, .{ .truncate = true });
            defer file.close(io);
            try file.writeStreamingAll(io, data);
        }
        try dir.rename(temp, dir, name, io);
    }
};

test "sidebar review queue persists independently and rejects stale dismissals" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var q: Queue = .{};
    defer q.deinit(alloc);
    try q.put(alloc, "a", "chat", 10);
    try q.put(alloc, "b", "chat", 11);
    try q.put(alloc, "a", "chat", 12);
    try q.save(alloc, path);
    q.deinit(alloc);
    try q.load(alloc, path);
    try std.testing.expect(!q.remove(alloc, "a", "chat", 10));
    try std.testing.expect(q.remove(alloc, "a", "chat", 12));
    try std.testing.expectEqual(@as(i64, 11), q.get("b", "chat"));
    try q.save(alloc, path);
    q.deinit(alloc);
    try q.load(alloc, path);
    try std.testing.expectEqual(@as(i64, 0), q.get("a", "chat"));
}
