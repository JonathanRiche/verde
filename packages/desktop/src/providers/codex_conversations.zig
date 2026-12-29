//! Which access level each conversation of Verde's Codex app-server runs at.
//!
//! Only a Codex chat with a key can prove which chat it is (codex_chat_keys.zig).
//! But Codex itself names the conversation in `_meta` of every tool call, whatever
//! its age. This is no proof of who calls: use it only to give a call less than it
//! would get, or to refuse it.
//!
//! OpenCode names the conversation too. A chat's own Verde finds in its store, so
//! only its sub-agents are kept here.
//!
//! In memory only. Codex's are gone with the app-server: nothing it ran can call
//! then.

const std = @import("std");
const Level = @import("../daemon/access_level.zig").Level;
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

pub const MAX_ID_LEN = 64;

const Entry = struct {
    id_buffer: [MAX_ID_LEN]u8,
    id_len: u8,
    /// Of the last turn. What that turn left running keeps it.
    level: Level,
    /// For a sub-agent of OpenCode's: the conversation of its chat.
    chat_buffer: [MAX_ID_LEN]u8 = undefined,
    chat_len: u8 = 0,

    fn id(self: *const Entry) []const u8 {
        return self.id_buffer[0..self.id_len];
    }
};

var mutex: Mutex = .{};
var entries: std.ArrayList(Entry) = .empty;
const allocator = std.heap.page_allocator;
/// Hashes of OpenCode's sub-agents that work for a chat with full access. Never
/// freed: a number for each.
var full_access_subagents: std.AutoHashMapUnmanaged(u64, void) = .empty;
/// Whether a supervised chat has run here without a key.
var supervised_without_key = false;

/// Call before the conversation's agent can run at `level`.
pub fn note(id: []const u8, level: Level) error{ OutOfMemory, InvalidId }!void {
    if (id.len == 0 or id.len > MAX_ID_LEN) return error.InvalidId;
    mutex.lock();
    defer mutex.unlock();
    if (findLocked(id)) |entry| {
        entry.level = level;
        return;
    }
    const entry = try entries.addOne(allocator);
    entry.* = .{ .id_buffer = undefined, .id_len = @intCast(id.len), .level = level };
    @memcpy(entry.id_buffer[0..id.len], id);
}

/// Call when OpenCode names a sub-agent of a turn that runs at `level`. `chat`
/// is the conversation of that turn.
pub fn noteOpencode(id: []const u8, chat: []const u8, level: Level) error{OutOfMemory}!void {
    // One Verde doesn't know is none of a supervised chat's.
    if (level == .full_access and (Call{ .thread = id }).level() == null) return noteSeen(id);
    note(id, level) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
    mutex.lock();
    defer mutex.unlock();
    const entry = findLocked(id) orelse return;
    // OpenCode's ids always fit. Part of one names no chat, so it gives less.
    entry.chat_len = @intCast(@min(chat.len, MAX_ID_LEN));
    @memcpy(entry.chat_buffer[0..entry.chat_len], chat[0..entry.chat_len]);
}

/// Call when a sub-agent of a chat with full access is seen. It says nothing
/// about its level, only that Verde knows whose it is.
pub fn noteSeen(id: []const u8) error{OutOfMemory}!void {
    mutex.lock();
    defer mutex.unlock();
    try full_access_subagents.put(allocator, std.hash.Wyhash.hash(0, id), {});
}

/// Whether Verde knows whose conversation this is, but for the chats in its store.
pub fn knows(id: []const u8) bool {
    if ((Call{ .thread = id }).level() != null) return true;
    mutex.lock();
    defer mutex.unlock();
    return full_access_subagents.contains(std.hash.Wyhash.hash(0, id));
}

/// The conversation of the chat that OpenCode's sub-agent `id` belongs to, in
/// `buffer`. Null for any other.
pub fn opencodeChat(id: []const u8, buffer: *[MAX_ID_LEN]u8) ?[]const u8 {
    mutex.lock();
    defer mutex.unlock();
    const entry = findLocked(id) orelse return null;
    if (entry.chat_len == 0) return null;
    buffer.* = entry.chat_buffer;
    return buffer[0..entry.chat_len];
}

/// Call before a supervised chat's agent runs without a key. From then on a
/// call may come from a sub-agent of its that Verde never heard of.
pub fn noteSupervisedWithoutKey() void {
    mutex.lock();
    defer mutex.unlock();
    supervised_without_key = true;
}

pub fn forgetAll() void {
    mutex.lock();
    defer mutex.unlock();
    supervised_without_key = false;
    var index = entries.items.len;
    while (index > 0) {
        index -= 1;
        if (entries.items[index].chat_len == 0) _ = entries.swapRemove(index);
    }
}

pub fn forgetOpencodeForTest() void {
    mutex.lock();
    defer mutex.unlock();
    for (entries.items) |*entry| entry.chat_len = 0;
}

fn findLocked(id: []const u8) ?*Entry {
    for (entries.items) |*entry| if (std.mem.eql(u8, entry.id(), id)) return entry;
    return null;
}

/// The conversation a tool call names, as the MCP layer hands it to the daemon.
pub const Call = struct {
    /// The conversation itself.
    thread: ?[]const u8 = null,
    /// The chat it is a sub-agent of, or itself. Older Codex names none.
    session: ?[]const u8 = null,

    pub const FIELD = "codex_call";
    const TURN_META = "x-codex-turn-metadata";

    /// Null unless Codex makes the call: `client` is what the connection says of
    /// itself, and the turn metadata is Codex's alone.
    pub fn writeAlloc(gpa: std.mem.Allocator, client: ?[]const u8, meta: std.json.Value) error{OutOfMemory}!?[]u8 {
        const turn_meta = field(meta, TURN_META);
        if (turn_meta != .object and !std.mem.eql(u8, client orelse "", "codex")) return null;
        const session = idIn(turn_meta, "session_id");
        const thread = idIn(meta, "threadId") orelse idIn(turn_meta, "thread_id");
        // 0.118 names one conversation, a sub-agent's own, and calls it that.
        if (thread == null) return try std.fmt.allocPrint(gpa, "{s} ", .{session orelse ""});
        return try std.fmt.allocPrint(gpa, "{s} {s}", .{ thread.?, idIn(meta, "sessionId") orelse session orelse "" });
    }

    /// Slices of `text`.
    pub fn parse(text: []const u8) Call {
        var parts = std.mem.splitScalar(u8, text, ' ');
        return .{ .thread = nonEmpty(parts.first()), .session = nonEmpty(parts.next() orelse "") };
    }

    /// The lower of what the conversations it names run at. Null when Verde
    /// knows neither.
    pub fn level(self: Call) ?Level {
        mutex.lock();
        defer mutex.unlock();
        var lowest: ?Level = null;
        for ([_]?[]const u8{ self.thread, self.session }) |named| {
            const entry = findLocked(named orelse continue) orelse continue;
            if (lowest == null or entry.level == .supervised) lowest = entry.level;
        }
        return lowest;
    }

    /// Whether a conversation Verde does not know may be the sub-agent of a
    /// supervised chat without a key. Codex that names the chat of a sub-agent
    /// would have named that one.
    pub fn mayBeSupervised(self: Call) bool {
        if (self.session != null) return false;
        mutex.lock();
        defer mutex.unlock();
        return supervised_without_key;
    }

    fn nonEmpty(text: []const u8) ?[]const u8 {
        return if (text.len == 0) null else text;
    }

    fn field(value: std.json.Value, name: []const u8) std.json.Value {
        return if (value == .object) value.object.get(name) orelse .null else .null;
    }

    fn idIn(value: std.json.Value, name: []const u8) ?[]const u8 {
        const text = field(value, name);
        if (text != .string or text.string.len == 0 or text.string.len > MAX_ID_LEN) return null;
        for (text.string) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        return text.string;
    }
};

test "a Codex call has the level of the conversation it names" {
    forgetAll();
    defer forgetAll();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try note("full", .full_access);
    try note("low", .supervised);
    try std.testing.expectError(error.InvalidId, note("", .supervised));

    const call = struct {
        fn run(a: std.mem.Allocator, client: ?[]const u8, raw: []const u8) !?Call {
            const text = (try Call.writeAlloc(a, client, try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}))) orelse return null;
            return Call.parse(text);
        }
    }.run;
    // 0.179, 0.146 and 0.118.
    try std.testing.expectEqual(Level.full_access, (try call(arena, "codex", "{\"threadId\":\"full\",\"sessionId\":\"full\"}")).?.level().?);
    try std.testing.expectEqual(Level.supervised, (try call(arena, "codex", "{\"threadId\":\"kid\",\"sessionId\":\"low\"}")).?.level().?);
    try std.testing.expectEqual(Level.supervised, (try call(arena, null, "{\"threadId\":\"kid\",\"x-codex-turn-metadata\":{\"thread_id\":\"kid\",\"session_id\":\"low\"}}")).?.level().?);
    const oldest = (try call(arena, null, "{\"x-codex-turn-metadata\":{\"session_id\":\"low\"}}")).?;
    try std.testing.expect(oldest.level() == .supervised and oldest.session == null);
    // The lower one counts, and an unknown one says nothing.
    try std.testing.expectEqual(Level.supervised, (try call(arena, "codex", "{\"threadId\":\"full\",\"sessionId\":\"low\"}")).?.level().?);
    try std.testing.expect((try call(arena, "codex", "{\"threadId\":\"other\"}")).?.level() == null);
    try std.testing.expect((try call(arena, "codex", "null")).?.level() == null);
    try std.testing.expect((try call(arena, "codex", "{\"threadId\":\"a b\"}")).?.thread == null);
    // One it doesn't know may be supervised, once such a chat ran here without
    // a key, unless Codex says which chat it belongs to.
    const stranger = (try call(arena, "codex", "{\"threadId\":\"other\"}")).?;
    const told = (try call(arena, "codex", "{\"threadId\":\"other\",\"sessionId\":\"other\"}")).?;
    try std.testing.expect(!stranger.mayBeSupervised());
    noteSupervisedWithoutKey();
    try std.testing.expect(stranger.mayBeSupervised() and !told.mayBeSupervised());
    // Another agent's call.
    try std.testing.expect((try call(arena, "claude", "{\"threadId\":\"low\"}")) == null);

    // OpenCode's sub-agents outlive a restart of Codex.
    try noteOpencode("ses_other", "ses_chat", .full_access);
    try noteOpencode("ses_kid", "ses_chat", .supervised);
    forgetAll();
    try std.testing.expect((Call{ .thread = "low" }).level() == null and (Call{ .thread = "ses_other" }).level() == null);
    try std.testing.expectEqual(Level.supervised, (Call{ .thread = "ses_kid" }).level().?);
    var buffer: [MAX_ID_LEN]u8 = undefined;
    try std.testing.expectEqualStrings("ses_chat", opencodeChat("ses_kid", &buffer).?);
    try std.testing.expect(opencodeChat("ses_other", &buffer) == null);
    try std.testing.expect(knows("ses_other") and knows("ses_kid") and !knows("ses_nobody"));
    forgetOpencodeForTest();

    // The last turn decides.
    try note("low", .full_access);
    try std.testing.expectEqual(Level.full_access, (Call{ .thread = "low" }).level().?);
}
