//! Emoji reactions on stored chat messages (contract R8): the user and
//! companions react to rows in any thread. A side table created at store
//! open (no schema version bump), purged with its thread. Add and remove are
//! idempotent; a reactor has at most one row per emoji per message.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");

const store_protocol = headless.store;

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists message_reactions (
    \\ message_id text not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ reactor_kind text not null,
    \\ reactor_id text not null,
    \\ name text not null default '',
    \\ emoji text not null,
    \\ created_at_ms integer not null,
    \\ primary key (message_id, reactor_kind, reactor_id, emoji)
    \\);
    \\create index if not exists message_reactions_thread_idx on message_reactions(workspace_id, thread_id);
;

/// The quick-pick set clients offer; any other single emoji is validated.
pub const ALLOWED = [_][]const u8{ "👍", "❤️", "😂", "🎉", "👀", "✅", "🙏", "🔥" };
pub const MAX_EMOJI_BYTES: usize = 64;

pub const Reactor = struct {
    /// "user" | "companion".
    kind: []const u8,
    /// Companion id; "user" for the user.
    id: []const u8,
    name: []const u8 = "",
};

pub const USER: Reactor = .{ .kind = "user", .id = "user" };

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Adds (`on`) or removes a reaction. Returns true when the stored set
/// changed; repeating the same call is a no-op.
pub fn set(conn: zqlite.Conn, message_id: []const u8, workspace_id: []const u8, thread_id: []const u8, reactor: Reactor, emoji: []const u8, on: bool, now_ms: i64) !bool {
    if (!validEmoji(emoji)) return error.InvalidEmoji;
    if (on) {
        try conn.exec(
            "insert into message_reactions(message_id,workspace_id,thread_id,reactor_kind,reactor_id,name,emoji,created_at_ms) values(?,?,?,?,?,?,?,?) on conflict do nothing",
            .{ message_id, workspace_id, thread_id, reactor.kind, reactor.id, reactor.name, emoji, now_ms },
        );
    } else {
        try conn.exec(
            "delete from message_reactions where message_id=? and reactor_kind=? and reactor_id=? and emoji=?",
            .{ message_id, reactor.kind, reactor.id, emoji },
        );
    }
    return conn.changes() > 0;
}

pub fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("delete from message_reactions where workspace_id=? and thread_id=?", .{ workspace_id, thread_id });
}

/// SQL column (for a row aliased `messages`) carrying the message's
/// reactions, oldest first, as a JSON array of `{emoji, kind, id, name}`.
/// A companion's current name wins over the name stored with the reaction.
pub const REACTIONS_JSON_COLUMN =
    "(select json_group_array(json_object('emoji',r.emoji,'kind',r.reactor_kind,'id',r.reactor_id,'name',coalesce(c.name,r.name))) " ++
    "from (select * from message_reactions where message_id = messages.message_id order by created_at_ms, rowid) r " ++
    "left join companions c on r.reactor_kind = 'companion' and c.id = r.reactor_id)";

const RawReaction = struct { emoji: []const u8, kind: []const u8, id: []const u8, name: []const u8 = "" };

/// Groups `REACTIONS_JSON_COLUMN` by emoji (first-reacted first) into owned
/// wire reactions. `mine` is the user's own reaction.
pub fn parseColumnAlloc(allocator: std.mem.Allocator, json: ?[]const u8) ![]const store_protocol.MessageReaction {
    const text = json orelse return &.{};
    if (text.len == 0 or std.mem.eql(u8, text, "[]")) return &.{};
    const parsed = std.json.parseFromSlice([]const RawReaction, allocator, text, .{ .ignore_unknown_fields = true }) catch return &.{};
    defer parsed.deinit();
    return groupAlloc(allocator, parsed.value);
}

fn groupAlloc(allocator: std.mem.Allocator, raw: []const RawReaction) ![]const store_protocol.MessageReaction {
    var groups: std.ArrayList(store_protocol.MessageReaction) = .empty;
    errdefer {
        freeReactions(allocator, groups.items);
        groups.deinit(allocator);
    }
    for (raw) |reaction| {
        const index = for (groups.items, 0..) |group, i| {
            if (std.mem.eql(u8, group.emoji, reaction.emoji)) break i;
        } else blk: {
            try groups.append(allocator, .{ .emoji = try allocator.dupe(u8, reaction.emoji), .count = 0, .mine = false, .reactors = &.{} });
            break :blk groups.items.len - 1;
        };
        const group = &groups.items[index];
        const is_user = std.mem.eql(u8, reaction.kind, "user");
        const reactor: store_protocol.MessageReactor = .{
            .kind = try allocator.dupe(u8, reaction.kind),
            .companion_id = if (is_user) null else try allocator.dupe(u8, reaction.id),
            .name = if (is_user or reaction.name.len == 0) null else try allocator.dupe(u8, reaction.name),
        };
        const reactors = try allocator.alloc(store_protocol.MessageReactor, group.reactors.len + 1);
        @memcpy(reactors[0..group.reactors.len], group.reactors);
        reactors[group.reactors.len] = reactor;
        allocator.free(group.reactors);
        group.reactors = reactors;
        group.count += 1;
        if (is_user) group.mine = true;
    }
    return groups.toOwnedSlice(allocator);
}

pub fn freeReactions(allocator: std.mem.Allocator, reactions: []const store_protocol.MessageReaction) void {
    for (reactions) |reaction| {
        allocator.free(reaction.emoji);
        for (reaction.reactors) |reactor| {
            allocator.free(reactor.kind);
            if (reactor.companion_id) |value| allocator.free(value);
            if (reactor.name) |value| allocator.free(value);
        }
        allocator.free(reaction.reactors);
    }
    if (reactions.len > 0) allocator.free(reactions);
}

/// Current reactions of one message (for the tail event).
pub fn forMessageAlloc(conn: zqlite.Conn, allocator: std.mem.Allocator, message_id: []const u8) ![]const store_protocol.MessageReaction {
    var row = (try conn.row("select " ++ REACTIONS_JSON_COLUMN ++ " from (select ? as message_id) messages", .{message_id})) orelse return &.{};
    defer row.deinit();
    return parseColumnAlloc(allocator, row.nullableText(0));
}

/// The emoji a companion added in a thread within a time span and still shows,
/// oldest first and separated by spaces. Null when there are none.
pub fn byReactorBetweenAlloc(conn: zqlite.Conn, allocator: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8, companion_id: []const u8, from_ms: i64, to_ms: i64) !?[]const u8 {
    var row = (try conn.row(
        "select group_concat(emoji,' ') from (select emoji from message_reactions where workspace_id=? and thread_id=? " ++
            "and reactor_kind='companion' and reactor_id=? and created_at_ms between ? and ? group by emoji order by min(created_at_ms), min(rowid))",
        .{ workspace_id, thread_id, companion_id, from_ms, to_ms },
    )) orelse return null;
    defer row.deinit();
    return try allocator.dupe(u8, row.nullableText(0) orelse return null);
}

// ---- emoji validation -----------------------------------------------------------

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isModifier(cp: u21) bool {
    return cp == 0xFE0F or cp == 0xFE0E or cp == 0x20E3 or (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F);
}

pub fn isEmojiBase(cp: u21) bool {
    // A lone regional indicator is half a flag, not an emoji.
    if (isRegionalIndicator(cp) or (cp >= 0x1F3FB and cp <= 0x1F3FF)) return false;
    return (cp >= 0x1F000 and cp <= 0x1FAFF) or
        (cp >= 0x2600 and cp <= 0x27BF) or
        (cp >= 0x2B00 and cp <= 0x2BFF) or
        (cp >= 0x2190 and cp <= 0x21FF) or
        (cp >= 0x2300 and cp <= 0x23FF) or
        (cp >= 0x25A0 and cp <= 0x25FF) or
        (cp >= 0x2900 and cp <= 0x297F) or
        cp == 0x00A9 or cp == 0x00AE or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139 or
        cp == 0x3030 or cp == 0x303D or cp == 0x3297 or cp == 0x3299;
}

/// One emoji: a quick-pick emoji, or a single emoji sequence (a base emoji
/// with optional variation selector, skin tone, keycap or tag modifiers,
/// ZWJ-joined into one glyph, or a two-letter flag). No text.
pub fn validEmoji(emoji: []const u8) bool {
    for (ALLOWED) |allowed| if (std.mem.eql(u8, emoji, allowed)) return true;
    if (emoji.len == 0 or emoji.len > MAX_EMOJI_BYTES) return false;
    const view = std.unicode.Utf8View.init(emoji) catch return false;
    var it = view.iterator();
    var codepoints: [16]u21 = undefined;
    var count: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (count == codepoints.len) return false;
        codepoints[count] = cp;
        count += 1;
    }
    const cps = codepoints[0..count];
    // Flags: exactly two regional indicators.
    if (cps.len == 2 and isRegionalIndicator(cps[0]) and isRegionalIndicator(cps[1])) return true;
    // Keycaps: [0-9#*] FE0F? 20E3.
    if (cps.len >= 2 and cps[cps.len - 1] == 0x20E3 and (std.ascii.isDigit(@intCast(@min(cps[0], 0x7F))) or cps[0] == '#' or cps[0] == '*') and cps[0] < 0x80) {
        return cps.len == 2 or (cps.len == 3 and cps[1] == 0xFE0F);
    }
    // ZWJ sequence of base emoji, each with optional modifiers.
    var expect_base = true;
    for (cps) |cp| {
        if (expect_base) {
            if (!isEmojiBase(cp)) return false;
            expect_base = false;
        } else if (cp == 0x200D) {
            expect_base = true;
        } else if (!isModifier(cp)) {
            return false;
        }
    }
    return !expect_base;
}

test "emoji validation accepts single emoji and rejects text" {
    for (ALLOWED) |emoji| try std.testing.expect(validEmoji(emoji));
    for ([_][]const u8{ "🚀", "👍🏽", "👨‍👩‍👧", "🇫🇷", "1️⃣", "#⃣", "☕", "⭐", "🫡", "🏳️‍🌈" }) |emoji| {
        if (!validEmoji(emoji)) {
            std.debug.print("rejected {s}\n", .{emoji});
            return error.TestExpectedValid;
        }
    }
    for ([_][]const u8{ "", "a", "ok", "👍👍", "👍 ", " 👍", "🇫", "👍a", "\u{200D}", "\u{FE0F}", "<b>", &@as([70]u8, @splat('x')) }) |text| {
        if (validEmoji(text)) {
            std.debug.print("accepted {s}\n", .{text});
            return error.TestExpectedInvalid;
        }
    }
}

test "reactions are idempotent, grouped by emoji, and purged with the thread" {
    const allocator = std.testing.allocator;
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try conn.execNoArgs("create table companions (id text primary key, name text)");
    try conn.execNoArgs("insert into companions values('cmp_1','Juniper')");
    const juniper: Reactor = .{ .kind = "companion", .id = "cmp_1", .name = "June" };

    try std.testing.expect(try set(conn, "m1", "ws", "t", USER, "👍", true, 1));
    try std.testing.expect(!try set(conn, "m1", "ws", "t", USER, "👍", true, 2));
    try std.testing.expect(try set(conn, "m1", "ws", "t", juniper, "👍", true, 3));
    try std.testing.expect(try set(conn, "m1", "ws", "t", juniper, "🎉", true, 4));
    try std.testing.expectError(error.InvalidEmoji, set(conn, "m1", "ws", "t", USER, "lol", true, 5));

    {
        const reactions = try forMessageAlloc(conn, allocator, "m1");
        defer freeReactions(allocator, reactions);
        try std.testing.expectEqual(@as(usize, 2), reactions.len);
        try std.testing.expectEqualStrings("👍", reactions[0].emoji);
        try std.testing.expectEqual(@as(u32, 2), reactions[0].count);
        try std.testing.expect(reactions[0].mine);
        try std.testing.expectEqualStrings("user", reactions[0].reactors[0].kind);
        try std.testing.expect(reactions[0].reactors[0].companion_id == null);
        // The companion's current name wins over the stored one.
        try std.testing.expectEqualStrings("Juniper", reactions[0].reactors[1].name.?);
        try std.testing.expectEqualStrings("🎉", reactions[1].emoji);
        try std.testing.expect(!reactions[1].mine);
    }

    // Remove, remove again (no-op), re-add.
    try std.testing.expect(try set(conn, "m1", "ws", "t", USER, "👍", false, 6));
    try std.testing.expect(!try set(conn, "m1", "ws", "t", USER, "👍", false, 7));
    try std.testing.expect(try set(conn, "m1", "ws", "t", USER, "👍", true, 8));
    {
        const reactions = try forMessageAlloc(conn, allocator, "m1");
        defer freeReactions(allocator, reactions);
        try std.testing.expectEqual(@as(u32, 2), reactions[0].count);
        // Re-added: the companion reacted first now.
        try std.testing.expectEqualStrings("companion", reactions[0].reactors[0].kind);
    }

    try purgeThread(conn, "ws", "t");
    const empty = try forMessageAlloc(conn, allocator, "m1");
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
