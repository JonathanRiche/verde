//! Approving by voice: a yes counts only for the request whose whole command
//! was read out. The app checks that itself, against what the voice said and
//! what was played. A request that can't be read out is approved in its chat.
//! The phone apps follow the same rules (`LiveReadOut.swift`, `LiveReadOut.kt`).

const std = @import("std");
const provider_types = @import("headless").provider_types;

pub const GONE = "Your answer had no effect. That request is no longer waiting.";
const TEXT_MAX = 200;
const HEARD_MAX = 4096;
/// After this many readings that weren't complete it is left to the chat.
const TRIES = 2;
const ELSEWHERE = " Open the chat to approve it. I can deny it for you.";

/// What to say about a request.
pub const Offer = struct {
    say: []const u8,
    /// What has to be heard before a yes counts, one part per line. Null: only a no.
    required: ?[]const u8 = null,
    /// The command, when it can be said.
    command: ?[]const u8 = null,
};

pub fn offerAlloc(arena: std.mem.Allocator, view: ?*const provider_types.ApprovalView) !Offer {
    const request = view orelse return .{ .say = "I can't see what this request would run." ++ ELSEWHERE };
    if (!request.whole or request.text.len == 0) return .{ .say = "This request is incomplete." ++ ELSEWHERE };
    if (request.kind != .command) return .{ .say = "This request has to be read in the chat." ++ ELSEWHERE };
    const notes = try std.mem.join(arena, "\n", request.notes);
    const required = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ request.text, if (notes.len > 0) "\n" else "", notes });
    if (required.len > TEXT_MAX or std.mem.findScalar(u8, request.text, '\n') != null) return .{ .say = "This request is too long to read out." ++ ELSEWHERE };
    // Letters of other scripts can sound like the usual ones.
    if (!request.exact or request.warnings.len > 0 or !readable(required)) return .{ .say = "This request has characters I can't read out." ++ ELSEWHERE };
    const says = if (request.says) |words| if (words.len <= TEXT_MAX) try std.fmt.allocPrint(arena, "\n{s} says: {s}", .{ request.speaker, words }) else "" else "";
    return .{
        .say = try std.fmt.allocPrint(arena, "{s} wants to run: {s}{s}{s}{s}\nAllow it?", .{ request.speaker, request.text, if (notes.len > 0) "\n" else "", notes, says }),
        .required = required,
        .command = required[0..request.text.len],
    };
}

fn readable(text: []const u8) bool {
    for (text) |c| if (c != '\n' and !std.ascii.isPrint(c)) return false;
    return true;
}

/// The request last spoken about, and how far that got.
pub const Reading = struct {
    chat: u64 = 0,
    /// Names the request; null when none was spoken about.
    request: ?u64 = null,
    /// Null: only a no counts.
    required_len: ?usize = null,
    required: [TEXT_MAX]u8 = undefined,
    state: enum { reading, read, answered } = .reading,
    tries: u8 = 0,
    heard: [HEARD_MAX]u8 = undefined,
    heard_len: usize = 0,
    /// The current answer was cut off; what it still sends isn't played.
    cut: bool = false,

    pub const Answer = enum {
        /// Read out in full, and the person has spoken since.
        counts,
        /// Read out in full, but nobody has answered yet.
        wait,
        /// Not read out in full.
        unread,
        /// It can't be, so only a no counts.
        never,
    };

    pub fn offer(self: *Reading, chat: u64, request: u64, required: ?[]const u8) void {
        self.tries = if (self.request == request) self.tries + 1 else 0;
        self.chat = chat;
        self.request = request;
        self.state = .reading;
        self.heard_len = 0;
        self.cut = false;
        self.required_len = null;
        if (self.tries >= TRIES) return;
        const text = required orelse return;
        if (text.len > self.required.len) return;
        @memcpy(self.required[0..text.len], text);
        self.required_len = text.len;
    }

    pub fn clear(self: *Reading) void {
        self.request = null;
        self.tries = 0;
    }

    /// Words the voice speaks, as its provider writes them down.
    pub fn said(self: *Reading, words: []const u8) void {
        if (self.request == null or self.state != .reading or self.cut) return;
        const room = self.heard.len - self.heard_len;
        const count = @min(room, words.len);
        @memcpy(self.heard[self.heard_len..][0..count], words[0..count]);
        self.heard_len += count;
    }

    /// The voice has finished an answer, and all of it was played.
    pub fn played(self: *Reading) void {
        if (self.request == null or self.state != .reading) return;
        const length = self.required_len orelse return;
        if (heardAll(self.required[0..length], self.heard[0..self.heard_len])) self.state = .read;
        self.heard_len = 0;
    }

    /// The voice starts another answer.
    pub fn began(self: *Reading) void {
        self.heard_len = 0;
        self.cut = false;
    }

    /// The answer's text has ended. Its audio may still be playing.
    pub fn ended(self: *Reading) void {
        self.cut = false;
    }

    /// The person started to speak; what was still to come was not played.
    pub fn interrupted(self: *Reading) void {
        self.heard_len = 0;
        self.cut = true;
        self.userSpoke();
    }

    pub fn userSpoke(self: *Reading) void {
        if (self.request != null and self.state == .read) self.state = .answered;
    }

    pub fn answer(self: *const Reading) Answer {
        if (self.required_len == null) return .never;
        return switch (self.state) {
            .answered => .counts,
            .read => .wait,
            .reading => .unread,
        };
    }
};

/// Every part of `required` was said.
fn heardAll(required: []const u8, heard: []const u8) bool {
    var parts = std.mem.splitScalar(u8, required, '\n');
    var first = true;
    while (parts.next()) |part| : (first = false) {
        if (!readOut(part, heard, !first)) return false;
    }
    return true;
}

/// `text` was read out with all its characters. A symbol counts when it stands
/// in the transcript or was called by its name. A `note` is a sentence of
/// Verde's; how it is punctuated isn't spoken.
fn readOut(text: []const u8, heard: []const u8, note: bool) bool {
    for (0..heard.len) |start| {
        if (start > 0 and std.ascii.isAlphanumeric(heard[start - 1])) continue;
        if (readFrom(text, heard[start..], note)) return true;
    }
    return false;
}

fn readFrom(text: []const u8, heard: []const u8, note: bool) bool {
    var rest = heard;
    for (text) |c| {
        const stop = std.mem.findScalar(u8, STOPS, c) != null;
        if (c == ' ' or (note and stop)) continue;
        while (rest.len > 0 and std.mem.findScalar(u8, " \n\r\t", rest[0]) != null) rest = rest[1..];
        // A transcript sets stops itself; inside a word they are the command's.
        if (stop and rest.len > 1 and rest[0] == c and std.ascii.isAlphanumeric(rest[1])) {
            rest = rest[1..];
            continue;
        }
        while (rest.len > 0 and std.mem.findScalar(u8, STOPS ++ " \n\r\t", rest[0]) != null) rest = rest[1..];
        if (rest.len > 0 and std.ascii.toLower(rest[0]) == std.ascii.toLower(c)) {
            rest = rest[1..];
            continue;
        }
        rest = for (names(c)) |name| {
            if (std.ascii.startsWithIgnoreCase(rest, name) and (rest.len == name.len or !std.ascii.isAlphanumeric(rest[name.len]))) break rest[name.len..];
        } else return false;
    }
    return rest.len == 0 or !std.ascii.isAlphanumeric(rest[0]);
}

const STOPS = ".,:;?!\"'`";

fn names(c: u8) []const []const u8 {
    return switch (c) {
        '-' => &.{ "dash", "hyphen", "minus" },
        '_' => &.{"underscore"},
        '/' => &.{ "slash", "forward slash" },
        '\\' => &.{"backslash"},
        '.' => &.{ "dot", "period", "point" },
        ',' => &.{"comma"},
        ':' => &.{"colon"},
        ';' => &.{"semicolon"},
        '?' => &.{"question mark"},
        '!' => &.{ "exclamation mark", "exclamation point" },
        '"' => &.{ "double quote", "quote" },
        '\'' => &.{ "single quote", "apostrophe" },
        '`' => &.{"backtick"},
        '&' => &.{ "ampersand", "and" },
        '|' => &.{"pipe"},
        '>' => &.{"greater than"},
        '<' => &.{"less than"},
        '=' => &.{ "equals", "equal sign" },
        '+' => &.{"plus"},
        '*' => &.{ "star", "asterisk" },
        '$' => &.{ "dollar sign", "dollar" },
        '~' => &.{"tilde"},
        '@' => &.{"at"},
        '#' => &.{ "hash", "pound" },
        '%' => &.{"percent"},
        '^' => &.{"caret"},
        '(' => &.{ "open parenthesis", "open paren" },
        ')' => &.{ "close parenthesis", "close paren" },
        '[' => &.{"open bracket"},
        ']' => &.{"close bracket"},
        '{' => &.{"open brace"},
        '}' => &.{"close brace"},
        else => &.{},
    };
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;

test "a command counts as read out only with all its characters" {
    // The phones' tests have the same cases.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "make all", "Codex wants to run: make all\nAllow it?", true },
        .{ "make all", "Codex wants to run make all. Codex says: build. Allow it?", true },
        .{ "make all", "Codex wants to run make. Allow it?", false },
        .{ "make all", "Codex wants to build everything. Allow it?", false },
        .{ "make all", "Codex wants to run make allow", false },
        .{ "make all", "remake all", false },
        .{ "rm -rf build/", "It wants to run: rm -rf build/", true },
        .{ "rm -rf build/", "It wants to run R M dash R F build slash. Allow it?", true },
        .{ "rm -rf build/", "It wants to run rm rf build", false },
        .{ "a && b", "a and and b", true },
        .{ "a && b", "a and b", false },
        .{ "cat src/main.zig", "cat src slash main dot zig", true },
        .{ "cat src/main.zig", "cat src/main.zig, okay?", true },
        .{ "cat src/main.zig", "cat source main zig", false },
        .{ "cat .env", "cat .env", true },
        .{ "ls .", "It wants to run ls. Allow it?", false },
        .{ "ls .", "It wants to run ls dot. Allow it?", true },
        .{ "sh -c \"x\"", "sh dash c quote x quote", true },
        .{ "sh -c \"x\"", "sh -c x", false },
        .{ "make", "", false },
    }) |case| {
        errdefer std.debug.print("{s} | {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], readOut(case[0], case[1], false));
    }
}

test "only a short plain command is offered for a yes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain: provider_types.ApprovalView = .{ .kind = .command, .text = "make all", .exact = true, .whole = true, .speaker = "Codex", .says = "Build it", .notes = &.{ "Runs in the background.", "With timeout: 5" } };
    const offered = try offerAlloc(arena, &plain);
    try testing.expectEqualStrings("Codex wants to run: make all\nRuns in the background.\nWith timeout: 5\nCodex says: Build it\nAllow it?", offered.say);
    try testing.expect(heardAll(offered.required.?, "Codex wants to run make all. Runs in the background, with timeout 5. Allow it?"));
    try testing.expect(!heardAll(offered.required.?, "Codex wants to run make all. Allow it?"));

    try testing.expectEqualStrings("I can't see what this request would run. Open the chat to approve it. I can deny it for you.", (try offerAlloc(arena, null)).say);
    const long: [201]u8 = @splat('x');
    for ([_]struct { []const u8, provider_types.ApprovalView }{
        .{ "This request is too long to read out.", .{ .kind = .command, .text = &long, .exact = true, .whole = true, .speaker = "Codex" } },
        .{ "This request is too long to read out.", .{ .kind = .command, .text = "ls\nmake", .exact = true, .whole = true, .speaker = "Codex" } },
        .{ "This request is incomplete.", .{ .kind = .command, .text = "ls", .exact = true, .whole = false, .speaker = "Codex" } },
        .{ "This request has characters I can't read out.", .{ .kind = .command, .text = "ls ‹U+200B›", .exact = false, .whole = true, .speaker = "Codex" } },
        .{ "This request has characters I can't read out.", .{ .kind = .command, .text = "ls é", .exact = true, .whole = true, .speaker = "Codex" } },
        .{ "This request has to be read in the chat.", .{ .kind = .file_change, .text = "a.txt", .exact = true, .whole = true, .speaker = "Codex" } },
    }) |case| {
        const held = try offerAlloc(arena, &case[1]);
        try testing.expect(held.required == null and std.mem.startsWith(u8, held.say, case[0]));
    }
}

test "a yes counts after the whole reading was played and answered" {
    var reading: Reading = .{};
    try testing.expectEqual(Reading.Answer.never, reading.answer());
    reading.offer(1, 10, "make all");
    try testing.expectEqual(Reading.Answer.unread, reading.answer());
    reading.said("Codex wants to run ");
    reading.said("make all. Allow it?");
    // Written down, but not all of it played yet.
    reading.userSpoke();
    try testing.expectEqual(Reading.Answer.unread, reading.answer());
    reading.played();
    try testing.expectEqual(Reading.Answer.wait, reading.answer());
    reading.interrupted();
    try testing.expectEqual(Reading.Answer.counts, reading.answer());

    // Talked over: it has to be read again, and is left to the chat in the end.
    reading.offer(1, 11, "make all");
    reading.said("Codex wants to run ");
    reading.interrupted();
    reading.said("make all.");
    reading.ended();
    reading.said("Go ahead.");
    reading.played();
    try testing.expectEqual(Reading.Answer.unread, reading.answer());
    reading.offer(1, 11, "make all");
    try testing.expectEqual(Reading.Answer.unread, reading.answer());
    reading.offer(1, 11, "make all");
    try testing.expectEqual(Reading.Answer.never, reading.answer());
    // Another request starts afresh.
    reading.offer(1, 12, "ls");
    try testing.expectEqual(Reading.Answer.unread, reading.answer());
}
