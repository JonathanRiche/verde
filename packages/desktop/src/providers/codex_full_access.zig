//! Which Codex chats sent a message or command with full access. What that
//! started may still have the access once the chat is supervised, so the chat
//! says so then, once per switch.

const std = @import("std");

pub const LINE = "This chat had full access before. Sub-agents, shells and goals from that time may still have it and run commands without asking you. For supervised work, start a new chat.";

/// With the app-server it is about: nothing it started outlasts that.
const Known = struct { server: u64, said: bool };

const memory = std.heap.page_allocator;
var mutex: @import("../platform/fair_mutex.zig").Mutex = .{};
var chats: std.StringHashMapUnmanaged(Known) = .empty;

/// To be called before a message or command with full access is sent, and with
/// `said` when the chat says so.
pub fn note(server: u64, thread_id: []const u8, said: bool) !void {
    mutex.lock();
    defer mutex.unlock();
    const known: Known = .{ .server = server, .said = said };
    if (chats.getPtr(thread_id)) |earlier| {
        earlier.* = known;
        return;
    }
    const name = try memory.dupe(u8, thread_id);
    errdefer memory.free(name);
    try chats.put(memory, name, known);
}

/// Whether a supervised chat has to say so. One that sent nothing with full
/// access on this app-server doesn't.
pub fn isDue(server: u64, thread_id: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    const known = chats.get(thread_id) orelse return false;
    return known.server == server and !known.said;
}
