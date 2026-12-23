//! Chats whose linked children are working, as the daemon lists them in every
//! `core.snapshot`. Drives the orchestrating icon on sidebar rows.

const Self = @This();

const std = @import("std");
const headless = @import("headless");

const OrchestratingChat = headless.store.OrchestratingChat;

/// Working children by "workspace\x00thread".
counts: std.StringHashMapUnmanaged(u32) = .empty,

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    self.clear(allocator);
    self.counts.deinit(allocator);
}

fn clear(self: *Self, allocator: std.mem.Allocator) void {
    var keys = self.counts.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    self.counts.clearRetainingCapacity();
}

/// Replaces the list with a snapshot's. Null (a daemon that predates the
/// list) leaves no chat orchestrating.
pub fn adopt(self: *Self, allocator: std.mem.Allocator, chats: ?[]const OrchestratingChat) void {
    self.clear(allocator);
    for (chats orelse return) |chat| {
        if (chat.working_children == 0) continue;
        const key = allocator.print("{s}\x00{s}", .{ chat.workspace_id, chat.local_thread_id }) catch return;
        const slot = self.counts.getOrPut(allocator, key) catch {
            allocator.free(key);
            return;
        };
        if (slot.found_existing) allocator.free(key);
        slot.value_ptr.* = chat.working_children;
    }
}

/// Linked chats working for this chat right now.
pub fn workingChildren(self: *const Self, workspace_id: []const u8, local_thread_id: []const u8) u32 {
    if (self.counts.count() == 0) return 0;
    var buf: [512]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ workspace_id, local_thread_id }) catch return 0;
    return self.counts.get(key) orelse 0;
}

test "orchestrating chats follow each snapshot and older daemons list none" {
    const allocator = std.testing.allocator;
    var chats: Self = .{};
    defer chats.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 0), chats.workingChildren("ws", "parent"));
    chats.adopt(allocator, &.{
        .{ .workspace_id = "ws", .local_thread_id = "parent", .working_children = 2 },
        .{ .workspace_id = "ws", .local_thread_id = "idle", .working_children = 0 },
    });
    try std.testing.expectEqual(@as(u32, 2), chats.workingChildren("ws", "parent"));
    try std.testing.expectEqual(@as(u32, 0), chats.workingChildren("other", "parent"));
    try std.testing.expectEqual(@as(u32, 0), chats.workingChildren("ws", "idle"));
    chats.adopt(allocator, &.{.{ .workspace_id = "ws", .local_thread_id = "parent", .working_children = 1 }});
    try std.testing.expectEqual(@as(u32, 1), chats.workingChildren("ws", "parent"));
    chats.adopt(allocator, &.{});
    try std.testing.expectEqual(@as(u32, 0), chats.workingChildren("ws", "parent"));
    chats.adopt(allocator, &.{.{ .workspace_id = "ws", .local_thread_id = "parent", .working_children = 1 }});
    chats.adopt(allocator, null);
    try std.testing.expectEqual(@as(u32, 0), chats.workingChildren("ws", "parent"));
}
