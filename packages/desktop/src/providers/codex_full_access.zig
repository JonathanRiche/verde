//! Who uses which Codex chat, and with which access. What a message or command
//! with full access started may still have that access once the chat is
//! supervised. So a supervised message waits until nothing with full access is
//! at work in its chat any more; a supervised command is refused instead.
//!
//! In memory, for one app-server: nothing it started outlasts it. No lock is
//! taken in here besides its own, and none may be held for long around a call.

const std = @import("std");

pub const LINE = "This chat had full access before. Sub-agents, shells and goals from that time may still have it and run commands without asking you. For supervised work, start a new chat.";

pub const Kind = enum { message, review, command };

/// One message or command at work in a chat. Its worker owns it, and it stays
/// where it is until `release`.
pub const Use = struct {
    chat: ?*Chat = null,
    next: ?*Use = null,
    kind: Kind = .message,
    full_access: bool = false,
    /// Codex may have begun something for it. Whoever sends sets this before,
    /// and takes it back only when Codex clearly said no.
    sent: bool = false,
    /// The person stopped the message that waited for this command.
    ended: std.atomic.Value(bool) = .init(false),

    /// Also ends a switch that didn't get done, so that the next one does it.
    /// May be called more than once.
    pub fn release(self: *Use) void {
        mutex.lock();
        defer mutex.unlock();
        const chat = self.chat orelse return;
        self.chat = null;
        if (self.full_access and self.sent) chat.sent = true;
        if (chat.switching == self) chat.switching = null;
        var place = &chat.uses;
        while (place.* != self) place = &place.*.?.next;
        place.* = self.next;
        chat.forgetIfIdle();
    }
};

/// A question or an order that is over in a moment. A switch waits for it.
pub const Short = struct {
    chat: ?*Chat,

    pub fn end(self: Short) void {
        mutex.lock();
        defer mutex.unlock();
        const chat = self.chat orelse return;
        chat.shorts -= 1;
        chat.forgetIfIdle();
    }
};

pub const Answer = union(enum) {
    /// It may go on.
    use,
    /// It may go on, and is the first supervised one after full access: it has
    /// the chat for itself until `switched`.
    first_supervised,
    /// For a message only: it asks again later. Null while another one switches
    /// the chat over, which doesn't take long.
    waits_for: ?Kind,
};

/// A chat of Verde's. It can go on in another Codex conversation, or with
/// another agent, while this one still runs something.
pub const Owner = struct {
    workspace_id: []const u8,
    thread_id: []const u8,

    fn eql(self: Owner, other: Owner) bool {
        return std.mem.eql(u8, self.workspace_id, other.workspace_id) and std.mem.eql(u8, self.thread_id, other.thread_id);
    }

    fn free(self: Owner) void {
        memory.free(self.workspace_id);
        memory.free(self.thread_id);
    }
};

const Chat = struct {
    name: []const u8,
    server: u64,
    /// The one that used it last.
    owner: ?Owner = null,
    /// Something was sent with full access, and no switch ended that since.
    sent: bool = false,
    switching: ?*Use = null,
    /// Something with full access may still run that Codex can't end.
    unended: bool = false,
    uses: ?*Use = null,
    shorts: usize = 0,
    /// False once a newer app-server has the chat.
    known: bool = true,

    /// Something may be at work with full access.
    fn noted(self: *const Chat) bool {
        var next = self.uses;
        while (next) |use| : (next = use.next) if (use.full_access) return true;
        return self.sent;
    }

    fn blocker(self: *const Chat) ?Kind {
        var kind: ?Kind = null;
        var next = self.uses;
        while (next) |use| : (next = use.next) {
            if (use.kind == .review) return .review;
            kind = use.kind;
        }
        return kind;
    }

    fn forgetIfIdle(self: *Chat) void {
        if (self.uses != null or self.shorts != 0 or (self.known and self.sent)) return;
        if (self.known) _ = chats.remove(self.name);
        if (self.owner) |owner| owner.free();
        memory.free(self.name);
        memory.destroy(self);
    }
};

const memory = std.heap.page_allocator;
var mutex: @import("../platform/fair_mutex.zig").Mutex = .{};
var chats: std.StringHashMapUnmanaged(*Chat) = .empty;

/// The one place that decides who may use a chat now. To be called before
/// anything of the chat is loaded or sent. `use` counts from here on if the
/// answer lets it go on.
pub fn take(server: u64, thread_id: []const u8, use: *Use, kind: Kind, full_access: bool) error{ OutOfMemory, CodexChatBusy, CodexChatSwitching, CodexCannotEnd }!Answer {
    mutex.lock();
    defer mutex.unlock();
    std.debug.assert(use.chat == null);
    const chat = try chatOf(server, thread_id);
    defer chat.forgetIfIdle();
    if (chat.switching != null) return if (kind == .message) .{ .waits_for = null } else error.CodexChatSwitching;
    if (!full_access and chat.unended) return error.CodexCannotEnd;
    // Whatever is at work in such a chat may have begun with full access.
    if (!full_access and chat.noted()) if (chat.blocker()) |other|
        return if (kind == .message) .{ .waits_for = other } else error.CodexChatBusy;
    const switches = !full_access and chat.sent;
    use.* = .{ .chat = chat, .next = chat.uses, .kind = kind, .full_access = full_access };
    chat.uses = use;
    if (!switches) return .use;
    chat.switching = use;
    return .first_supervised;
}

fn chatOf(server: u64, thread_id: []const u8) !*Chat {
    const earlier = chats.get(thread_id);
    if (earlier) |chat| if (chat.server == server) return chat;
    const name = try memory.dupe(u8, thread_id);
    errdefer memory.free(name);
    const chat = try memory.create(Chat);
    errdefer memory.destroy(chat);
    // A connection to an app-server that is gone doesn't get far.
    chat.* = .{ .name = name, .server = server, .known = earlier == null or server > earlier.?.server };
    if (!chat.known) return chat;
    if (earlier) |old| {
        _ = chats.remove(thread_id);
        old.known = false;
        chats.putAssumeCapacity(name, chat);
        old.forgetIfIdle();
    } else try chats.put(memory, name, chat);
    return chat;
}

/// The switch is over and `use` goes on supervised. `ended_all` is whether
/// nothing is left of what was sent with full access.
pub fn switched(use: *Use, ended_all: bool) void {
    mutex.lock();
    defer mutex.unlock();
    const chat = use.chat.?;
    std.debug.assert(chat.switching == use);
    chat.switching = null;
    if (ended_all) chat.sent = false;
}

/// Until this app-server ends, the chat takes nothing supervised any more.
pub fn cannotEnd(use: *Use) void {
    mutex.lock();
    defer mutex.unlock();
    use.chat.?.unended = true;
}

pub fn shortsAreOver(use: *const Use) bool {
    mutex.lock();
    defer mutex.unlock();
    return use.chat.?.shorts == 0;
}

/// Notes whose Codex conversation it is, while it is being used.
pub fn belongs(thread_id: []const u8, owner: Owner) !void {
    mutex.lock();
    defer mutex.unlock();
    const chat = chats.get(thread_id) orelse return;
    try own(chat, owner);
}

fn own(chat: *Chat, owner: Owner) !void {
    if (chat.owner) |before| if (before.eql(owner)) return;
    const workspace_id = try memory.dupe(u8, owner.workspace_id);
    errdefer memory.free(workspace_id);
    const thread_id = try memory.dupe(u8, owner.thread_id);
    if (chat.owner) |before| before.free();
    chat.owner = .{ .workspace_id = workspace_id, .thread_id = thread_id };
}

/// The person goes on with `to` instead of `from`.
pub fn moved(from: Owner, to: Owner) !void {
    mutex.lock();
    defer mutex.unlock();
    var each = chats.valueIterator();
    while (each.next()) |chat| if (chat.*.owner) |owner| if (owner.eql(from)) try own(chat.*, to);
}

pub const Older = struct { thread_id: []const u8, server: u64 };

/// The chat's Codex conversations besides `current` that something was sent to
/// with full access.
pub fn olderAlloc(arena: std.mem.Allocator, owner: Owner, current: ?[]const u8) ![]const Older {
    mutex.lock();
    defer mutex.unlock();
    var older: std.ArrayList(Older) = .empty;
    var each = chats.valueIterator();
    while (each.next()) |entry| {
        const chat = entry.*;
        if (!chat.noted() or !(chat.owner orelse continue).eql(owner)) continue;
        if (current) |name| if (std.mem.eql(u8, name, chat.name)) continue;
        try older.append(arena, .{ .thread_id = try arena.dupe(u8, chat.name), .server = chat.server });
    }
    return older.items;
}

pub const Known = struct {
    /// Something is at work in it that may have full access.
    at_work: bool = false,
    /// The app-server something was sent to with full access, if any was.
    sent_to: ?u64 = null,
};

/// What is known of a conversation without asking Codex.
pub fn knownOf(thread_id: []const u8) Known {
    mutex.lock();
    defer mutex.unlock();
    const chat = chats.get(thread_id) orelse return .{};
    if (!chat.noted()) return .{ .at_work = chat.unended };
    return .{ .at_work = chat.uses != null or chat.unended, .sent_to = chat.server };
}

/// The app-server is gone, and what it ran with it.
pub fn forget(older: Older) void {
    mutex.lock();
    defer mutex.unlock();
    const chat = known(older.server, older.thread_id) orelse return;
    chat.sent = false;
    chat.forgetIfIdle();
}

/// Whether some chat is being switched over. Codex mustn't be ended then: the
/// chat may be archived for the moment.
pub fn anySwitch() bool {
    mutex.lock();
    defer mutex.unlock();
    var each = chats.valueIterator();
    while (each.next()) |chat| if (chat.*.switching != null) return true;
    return false;
}

/// What a switch ended. `commands` is null when this Codex doesn't say what
/// runs.
pub const Ended = struct { agents: usize = 0, commands: ?usize = 0 };

/// What the person reads after a switch. Null when nothing was left to end.
pub fn lineAlloc(allocator: std.mem.Allocator, ended: Ended) !?[]u8 {
    const agents = ended.agents;
    const commands = ended.commands;
    if (agents == 0 and commands == 0) return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const text = &out.writer;
    try text.writeAll("Before going on supervised, Verde ended ");
    if (agents == 0 and commands == null) {
        try text.writeAll("the background commands this chat may still have had.");
    } else {
        try text.writeAll("the sub-agents and background commands this chat still had: ");
        if (agents != 0) try text.print("{d} sub-agent{s}", .{ agents, if (agents == 1) "" else "s" });
        if (commands) |count| {
            if (count != 0) try text.print("{s}{d} command{s}", .{ if (agents == 0) "" else " and ", count, if (count == 1) "" else "s" });
        } else try text.writeAll(" and its background commands");
        try text.writeAll(".");
    }
    try text.writeAll(" Unfinished work was stopped; what was already done stays. A program that was started to run on its own may still be running with full access.");
    return try out.toOwnedSlice();
}

/// Whether a supervised chat still has to say that it had full access before.
/// It says so once, unless something with full access has begun beside `use`.
/// In Verde's own Codex never: there the next message ends what has begun.
pub fn sayNow(use: *const Use) bool {
    mutex.lock();
    defer mutex.unlock();
    const chat = use.chat orelse return false;
    if (chat.server != 0) return false;
    defer chat.sent = false;
    return chat.noted();
}

/// Null while the chat is being switched over: whoever asks does without then.
pub fn beginShort(server: u64, thread_id: []const u8) ?Short {
    mutex.lock();
    defer mutex.unlock();
    const chat = known(server, thread_id) orelse return .{ .chat = null };
    if (chat.switching != null) return null;
    chat.shorts += 1;
    return .{ .chat = chat };
}

/// Marks the commands at work, so that they end. Otherwise nobody could stop
/// them, and every later message would wait for them again.
pub fn endCommands(server: u64, thread_id: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    const chat = known(server, thread_id) orelse return;
    var next = chat.uses;
    while (next) |use| : (next = use.next) if (use.kind != .message) use.ended.store(true, .release);
}

/// Whether a message or command is at work in the chat.
pub fn atWork(server: u64, thread_id: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    const chat = known(server, thread_id) orelse return false;
    return chat.uses != null;
}

fn known(server: u64, thread_id: []const u8) ?*Chat {
    const chat = chats.get(thread_id) orelse return null;
    return if (chat.server == server) chat else null;
}

test "what gets full access beside a supervised message is ended by the next one" {
    // Zero is a Codex that Verde didn't start and ends nothing in.
    for ([_]u64{ 0, 1 }) |server| {
        var message: Use = .{};
        var command: Use = .{};
        defer for ([_]*Use{ &message, &command }) |use| use.release();
        try std.testing.expect(try take(server, "beside", &message, .message, false) == .use);
        try std.testing.expect(try take(server, "beside", &command, .command, true) == .use);
        command.sent = true;
        command.release();
        try std.testing.expectEqual(server == 0, sayNow(&message));
        try std.testing.expect(!sayNow(&message));
        message.release();
        const next = try take(server, "beside", &message, .message, false);
        try std.testing.expectEqual(server != 0, next == .first_supervised);
        if (next == .first_supervised) switched(&message, true);
        message.release();
        try std.testing.expect(!chats.contains("beside"));
    }
}

test "one place decides who may use a Codex chat now" {
    const Now = enum { never_full, full_before, full_message, full_review, supervised_message, switching };
    const Who = struct { kind: Kind, full_access: bool };
    const people = [_]Who{
        .{ .kind = .message, .full_access = false },
        .{ .kind = .message, .full_access = true },
        .{ .kind = .command, .full_access = false },
        .{ .kind = .command, .full_access = true },
    };
    const Told = enum { use, first, waits, busy, switching };
    for ([_]struct { now: Now, told: [4]Told, short: bool = true }{
        .{ .now = .never_full, .told = .{ .use, .use, .use, .use } },
        .{ .now = .full_before, .told = .{ .first, .use, .first, .use } },
        .{ .now = .full_message, .told = .{ .waits, .use, .busy, .use } },
        .{ .now = .full_review, .told = .{ .waits, .use, .busy, .use } },
        .{ .now = .supervised_message, .told = .{ .waits, .use, .busy, .use } },
        .{ .now = .switching, .told = .{ .waits, .waits, .switching, .switching }, .short = false },
    }) |case| for (people, case.told) |who, told| {
        errdefer std.debug.print("{t} {any}\n", .{ case.now, who });
        var before: Use = .{};
        var there: Use = .{};
        var use: Use = .{};
        defer {
            for ([_]*Use{ &use, &there, &before }) |one| one.release();
            if ((take(1, "table", &use, .message, false) catch unreachable) == .first_supervised) switched(&use, true);
            use.release();
            std.debug.assert(!chats.contains("table"));
        }
        if (case.now != .never_full) _ = try take(1, "table", &before, .message, true);
        before.sent = true;
        if (case.now == .full_review) _ = try take(1, "table", &there, .review, true);
        if (case.now != .full_message) before.release();
        if (case.now == .supervised_message or case.now == .switching) {
            try std.testing.expect(try take(1, "table", &there, .message, false) == .first_supervised);
            if (case.now == .supervised_message) switched(&there, false);
        }

        const short = beginShort(1, "table");
        try std.testing.expectEqual(case.short, short != null);
        if (short) |one| one.end();
        const answer = take(1, "table", &use, who.kind, who.full_access) catch |err| {
            try std.testing.expectEqual(told, @as(Told, if (err == error.CodexChatBusy) .busy else .switching));
            continue;
        };
        try std.testing.expectEqual(told, @as(Told, switch (answer) {
            .use => .use,
            .first_supervised => .first,
            .waits_for => .waits,
        }));
        if (answer == .waits_for) try std.testing.expectEqual(@as(?Kind, switch (case.now) {
            .full_review => .review,
            .switching => null,
            else => .message,
        }), answer.waits_for);
        try std.testing.expectEqual(answer != .waits_for, use.chat != null);
    };

    // What Codex can't end stays, and only full access goes on beside it.
    {
        var use: Use = .{};
        _ = try take(1, "table", &use, .message, true);
        use.sent = true;
        use.release();
        _ = try take(1, "table", &use, .message, false);
        try std.testing.expect(anySwitch());
        cannotEnd(&use);
        use.release();
        try std.testing.expect(!anySwitch());
        for (people) |who| if (take(1, "table", &use, who.kind, who.full_access)) |answer| {
            try std.testing.expect(who.full_access and answer == .use);
            use.release();
        } else |err| try std.testing.expect(!who.full_access and err == error.CodexCannotEnd);
        // The next app-server knows nothing of it.
        try std.testing.expect(try take(2, "table", &use, .message, false) == .use);
        use.release();
    }

    // Only what was sent stays, whoever is at work beside it.
    for ([_]bool{ false, true }) |sent| {
        var one: Use = .{};
        var two: Use = .{};
        _ = try take(1, "table", &one, .message, true);
        _ = try take(1, "table", &two, .command, true);
        two.sent = sent;
        two.release();
        one.release();
        try std.testing.expectEqual(sent, try take(1, "table", &one, .message, false) == .first_supervised);
        if (sent) switched(&one, true);
        one.release();
    }

    // Nothing of an app-server that is gone counts.
    var old: Use = .{};
    var new: Use = .{};
    _ = try take(1, "servers", &old, .message, true);
    try std.testing.expect(try take(2, "servers", &new, .message, false) == .use);
    old.release();
    try std.testing.expect(atWork(2, "servers"));
    new.release();
    try std.testing.expect(!chats.contains("servers"));
}

test "a chat's earlier Codex conversations are known until nothing of them has full access" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chat: Owner = .{ .workspace_id = "ws", .thread_id = "older" };
    const next: Owner = .{ .workspace_id = "ws", .thread_id = "next" };
    var use: Use = .{};
    for ([_]struct { []const u8, bool, Owner }{
        .{ "o-first", true, chat },
        .{ "o-second", true, chat },
        .{ "o-supervised", false, chat },
        .{ "o-other", true, .{ .workspace_id = "other", .thread_id = "older" } },
        // Whoever used it last has it.
        .{ "o-shared", true, .{ .workspace_id = "other", .thread_id = "older" } },
        .{ "o-shared", true, chat },
    }) |one| {
        _ = try take(1, one[0], &use, .message, one[1]);
        use.sent = true;
        try belongs(one[0], one[2]);
        use.release();
    }
    try std.testing.expectEqual(@as(usize, 3), (try olderAlloc(arena, chat, null)).len);
    try std.testing.expectEqual(@as(usize, 2), (try olderAlloc(arena, chat, "o-second")).len);
    try moved(chat, next);
    try std.testing.expectEqual(@as(usize, 0), (try olderAlloc(arena, chat, null)).len);
    // One went on supervised, the other's app-server is gone.
    try std.testing.expect(try take(1, "o-first", &use, .message, false) == .first_supervised);
    switched(&use, true);
    use.release();
    forget(.{ .thread_id = "o-second", .server = 2 });
    try std.testing.expectEqual(@as(usize, 2), (try olderAlloc(arena, next, null)).len);
    for ([_][]const u8{ "o-second", "o-shared", "o-other" }) |name| forget(.{ .thread_id = name, .server = 1 });
    for ([_][]const u8{ "o-first", "o-second", "o-supervised", "o-shared", "o-other" }) |name| try std.testing.expect(!chats.contains(name));
}

test "the person reads what a switch to supervised ended" {
    for ([_]struct { usize, ?usize, ?[]const u8 }{
        .{ 0, 0, null },
        .{ 0, null, "Before going on supervised, Verde ended the background commands this chat may still have had. Unfinished" },
        .{ 0, 1, "Before going on supervised, Verde ended the sub-agents and background commands this chat still had: 1 command. Unfinished" },
        .{ 1, 0, "had: 1 sub-agent. Unfinished" },
        .{ 2, 3, "had: 2 sub-agents and 3 commands. Unfinished" },
        .{ 2, null, "had: 2 sub-agents and its background commands. Unfinished" },
    }) |case| {
        const line = try lineAlloc(std.testing.allocator, .{ .agents = case[0], .commands = case[1] });
        defer if (line) |text| std.testing.allocator.free(text);
        try std.testing.expectEqual(case[2] == null, line == null);
        if (line) |text| try std.testing.expect(std.mem.indexOf(u8, text, case[2].?) != null);
    }
}
