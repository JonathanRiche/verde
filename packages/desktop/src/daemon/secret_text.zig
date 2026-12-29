//! Takes the proofs agents carry out of text Verde keeps or shows.
//!
//! A caller token (caller_token.zig) is part of a companion's prompt, and she
//! writes it into her tool calls, so agents report it back as tool input,
//! output, messages and errors. Whoever reads those could send it in her
//! name. A chat key (chat_keys.zig) never enters a prompt, but an agent may
//! quote its own configuration.
//!
//! The secret part becomes asterisks, one for one, so text changes in place
//! and offsets into it stay right. Hiding twice changes nothing.
//!
//! `hide` is for text on its way in: it also finds one whose beginning was cut
//! off, if this daemon gave it out and it still counts (secret_pieces.zig).
//! `hideWhole` is for replies: faster, and enough there. What neither can see
//! is a secret written down differently (encoded, spelled out), the end of a
//! cut one from another daemon, and such an end that arrives in short pieces.

const std = @import("std");
const caller_token = @import("caller_token.zig");
const chat_keys = @import("chat_keys.zig");
const secret_pieces = @import("secret_pieces.zig");
const agent_runs = @import("../platform/agent_runs.zig");

const Kind = enum {
    token,
    key,
    run,

    fn prefix(self: Kind) []const u8 {
        return switch (self) {
            .token => caller_token.PREFIX,
            .key => chat_keys.PREFIX,
            .run => agent_runs.PREFIX,
        };
    }

    fn has(self: Kind, byte: u8) bool {
        return switch (self) {
            .token => std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-',
            .key, .run => std.ascii.isHex(byte),
        };
    }
};

/// Shorter pieces are left alone: they give nothing away, and "vct1." itself
/// is worth writing about.
const MIN_SECRET = 8;
/// The longest text that can still turn out to be nothing.
const MAX_UNDECIDED = LONGEST_PREFIX + MIN_SECRET - 1;
const LONGEST_PREFIX: usize = @max(caller_token.PREFIX.len, chat_keys.PREFIX.len, agent_runs.PREFIX.len);

/// Hides whole and cut secrets in text Verde takes in.
pub fn hide(text: []u8) void {
    hideWhole(text);
    secret_pieces.hide(text);
}

/// Hides every secret that starts in `text`, cut short or not.
pub fn hideWhole(text: []u8) void {
    var from: usize = 0;
    while (find(text, from)) |found| {
        @memset(text[found.start..found.end], '*');
        from = found.end;
    }
}

/// `hideWhole` for text somebody else holds. The result is `text` or `arena`'s.
pub fn hiddenAlloc(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const copy = try arena.dupe(u8, text);
    hide(copy);
    if (!std.mem.eql(u8, copy, text)) return copy;
    arena.free(copy);
    return text;
}

/// Whether `kept`, which may be from before secrets were hidden, is `hidden`.
pub fn sameText(kept: []const u8, hidden: []const u8) bool {
    if (kept.len != hidden.len) return false;
    var at: usize = 0;
    while (find(kept, at)) |found| {
        if (!std.mem.eql(u8, kept[at..found.start], hidden[at..found.start])) return false;
        for (hidden[found.start..found.end]) |byte| if (byte != '*') return false;
        at = found.end;
    }
    return std.mem.eql(u8, kept[at..], hidden[at..]);
}

/// The secret part only, without its prefix.
const Found = struct { kind: Kind, start: usize, end: usize };

fn find(text: []const u8, from: usize) ?Found {
    var at = from;
    // Both prefixes begin with "v", which is rare enough to jump along.
    while (std.mem.indexOfScalarPos(u8, text, at, 'v')) |start| {
        at = start + 1;
        for (std.enums.values(Kind)) |kind| {
            if (!std.mem.startsWith(u8, text[start..], kind.prefix())) continue;
            const secret = start + kind.prefix().len;
            var end = secret;
            while (end < text.len and kind.has(text[end])) end += 1;
            if (end - secret >= MIN_SECRET) return .{ .kind = kind, .start = secret, .end = end };
        }
    }
    return null;
}

/// Hides secrets in text that arrives in pieces, wherever it is cut. It holds
/// back only an ending that could be the first few bytes of a secret.
pub const Stream = struct {
    held: [MAX_UNDECIDED]u8 = undefined,
    held_len: u8 = 0,
    /// How much of `held` was shown because something else followed.
    held_shown: u8 = 0,
    /// Set while the text so far ends inside a secret.
    inside: ?Kind = null,

    /// What can be shown now, owned by the caller.
    pub fn push(self: *Stream, allocator: std.mem.Allocator, piece: []const u8) error{OutOfMemory}![]u8 {
        const text = try allocator.alloc(u8, self.held_len + piece.len);
        defer allocator.free(text);
        @memcpy(text[0..self.held_len], self.held[0..self.held_len]);
        @memcpy(text[self.held_len..], piece);

        var from: usize = 0;
        if (self.inside) |kind| {
            while (from < text.len and kind.has(text[from])) from += 1;
            @memset(text[0..from], '*');
        }
        var inside = if (from == text.len) self.inside else null;
        while (find(text, from)) |found| {
            @memset(text[found.start..found.end], '*');
            from = found.end;
            if (from == text.len) inside = found.kind;
        }
        const decided = text.len - undecided(text[from..]);
        const shown: usize = self.held_shown;
        const out = try allocator.dupe(u8, text[shown..@max(shown, decided)]);
        const rest = text[decided..];
        self.held_len = @intCast(rest.len);
        self.held_shown = @intCast(shown -| decided);
        @memcpy(self.held[0..rest.len], rest);
        self.inside = inside;
        secret_pieces.hide(out);
        return out;
    }

    /// What was held back, when something else follows and it has to be shown.
    /// A secret may still go on after it. Valid until the next `push`.
    pub fn flush(self: *Stream) []const u8 {
        const text = self.held[self.held_shown..self.held_len];
        self.held_shown = self.held_len;
        return text;
    }

    /// Length of the longest ending of `text` that the next piece decides.
    fn undecided(text: []const u8) usize {
        var len = @min(text.len, MAX_UNDECIDED);
        while (len > 0) : (len -= 1) {
            const end = text[text.len - len ..];
            for (std.enums.values(Kind)) |kind| {
                const prefix = kind.prefix();
                if (end.len <= prefix.len) {
                    if (std.mem.startsWith(u8, prefix, end)) return len;
                } else if (std.mem.startsWith(u8, end, prefix)) {
                    for (end[prefix.len..]) |byte| {
                        if (!kind.has(byte)) break;
                    } else return len;
                }
            }
        }
        return 0;
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const KEY = chat_keys.PREFIX ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef";

fn expectNoPiece(text: []const u8, secret: []const u8) !void {
    var at: usize = 0;
    while (at + MIN_SECRET <= secret.len) : (at += 1)
        try testing.expect(std.mem.indexOf(u8, text, secret[at..][0..MIN_SECRET]) == null);
}

test "secrets are hidden whole and cut, and nothing else changes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = try caller_token.mintAlloc(arena, "verde-companions", "companion-thread-1");
    const mac = token[token.len - 32 ..];

    const text = try std.fmt.allocPrint(arena, "{{\"caller_token\":\"{s}\",\"h\":\"{s}\"}} cut {s}", .{ token, KEY, token[0..20] });
    const len = text.len;
    hide(text);
    try expectNoPiece(text, token[caller_token.PREFIX.len..]);
    try expectNoPiece(text, KEY[chat_keys.PREFIX.len..]);
    try testing.expectEqual(len, text.len);
    try testing.expect(std.mem.startsWith(u8, text, "{\"caller_token\":\"vct1.****"));
    try testing.expect(std.mem.indexOf(u8, text, "*\",\"h\":\"vck1_****") != null);
    const again = try arena.dupe(u8, text);
    hide(again);
    try testing.expectEqualStrings(text, again);

    const env = try arena.dupe(u8, agent_runs.ENV_NAME ++ "=" ++ agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef\n");
    hide(env);
    try testing.expectEqualStrings(agent_runs.ENV_NAME ++ "=" ++ agent_runs.PREFIX ++ "********************************\n", env);

    // A tail whose beginning was cut off, in several lengths.
    var keys: chat_keys.Registry = .{};
    defer keys.deinit(testing.allocator);
    const chat: chat_keys.Chat = .{ .workspace_id = "ws", .thread_id = "chat" };
    const given = try keys.issueForTurn(testing.allocator, chat, "turn");
    for ([_][]const u8{ mac, given[chat_keys.PREFIX.len..] }) |secret| for ([_]usize{ 0, 1, 11 }) |cut| {
        const tail = try std.fmt.allocPrint(arena, "...{s}\" done", .{secret[cut..]});
        hide(tail);
        try testing.expect(std.mem.indexOf(u8, tail, secret[cut..]) == null);
        try testing.expect(std.mem.endsWith(u8, tail, "***\" done"));
        const tail_kept = try std.fmt.allocPrint(arena, "...{s}\" done", .{secret[cut..]});
        try testing.expectEqualStrings(tail, try hiddenAlloc(arena, tail_kept));
        var stream: Stream = .{};
        const piece = try stream.push(arena, try std.fmt.allocPrint(arena, "{s} ", .{secret[cut..]}));
        try testing.expect(std.mem.allEqual(u8, piece[0 .. piece.len - 1], '*'));
    };
    // The turn is over: what is left of its key is a number like any other.
    keys.endTurn(testing.allocator, chat, "turn");
    const late = try arena.dupe(u8, given[chat_keys.PREFIX.len + 1 ..]);
    hide(late);
    try testing.expectEqualStrings(given[chat_keys.PREFIX.len + 1 ..], late);

    for ([_][]const u8{
        "",
        "v",
        "vct1.",
        "vct1.short v vck1_ vvct1",
        "a caller token looks like vct1.<workspace>.<thread>.<mac>",
        "commit 0123456789abcdef0123456789abcdef01234567 of verde",
    }) |plain| {
        const copy = try arena.dupe(u8, plain);
        hide(copy);
        try testing.expectEqualStrings(plain, copy);
        try testing.expect((try hiddenAlloc(arena, plain)).ptr == plain.ptr);
        try testing.expect(sameText(plain, copy));
    }

    const kept = try std.fmt.allocPrint(arena, "token {s} and {s}!", .{ token, KEY });
    const hidden = try hiddenAlloc(arena, kept);
    try testing.expect(sameText(kept, hidden) and sameText(hidden, hidden));
    try testing.expect(!sameText(kept, kept) and !sameText(try std.fmt.allocPrint(arena, "Token {s} and {s}!", .{ token, KEY }), hidden));
}

test "a secret split anywhere in a stream never shows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = try caller_token.mintAlloc(arena, "verde-companions", "companion-thread-2");
    for ([_][]const u8{ token, KEY }) |secret| {
        const text = try std.fmt.allocPrint(arena, "I have {s}, vct1. vck1_ and v", .{secret});
        const expected = try arena.dupe(u8, text);
        hide(expected);
        try testing.expect(std.mem.endsWith(u8, expected, "*, vct1. vck1_ and v"));
        // Every single cut, and every fixed piece size.
        for (0..text.len + 1) |cut| {
            var stream: Stream = .{};
            var shown: std.ArrayList(u8) = .empty;
            for ([_][]const u8{ text[0..cut], text[cut..] }) |piece| try shown.appendSlice(arena, try stream.push(arena, piece));
            try shown.appendSlice(arena, stream.flush());
            try testing.expectEqualStrings(expected, shown.items);
        }
        for (1..secret.len) |size| {
            var stream: Stream = .{};
            var shown: std.ArrayList(u8) = .empty;
            var pieces = std.mem.window(u8, text, size, size);
            while (pieces.next()) |piece| {
                const out = try stream.push(arena, piece);
                try expectNoPiece(out, secret[5..]);
                try shown.appendSlice(arena, out);
            }
            try shown.appendSlice(arena, stream.flush());
            try testing.expectEqualStrings(expected, shown.items);
        }
        // Something else came between the pieces.
        for (1..12) |size| {
            var stream: Stream = .{};
            var shown: std.ArrayList(u8) = .empty;
            var pieces = std.mem.window(u8, text, size, size);
            while (pieces.next()) |piece| {
                try shown.appendSlice(arena, try stream.push(arena, piece));
                try shown.appendSlice(arena, stream.flush());
                try testing.expectEqualStrings("", stream.flush());
            }
            // Only what could still have been nothing got out.
            try expectNoPiece(shown.items, secret[5..]);
            try testing.expectEqual(text.len, shown.items.len);
            try testing.expect(std.mem.startsWith(u8, shown.items, "I have ") and std.mem.endsWith(u8, shown.items, "*, vct1. vck1_ and v"));
        }
    }

    // Ordinary text is held back only while it could begin a secret.
    var stream: Stream = .{};
    try testing.expectEqualStrings("improve", try stream.push(arena, "improve"));
    try testing.expectEqualStrings("impro", try stream.push(arena, "improv"));
    try testing.expectEqualStrings("vement", try stream.push(arena, "ement"));
}
