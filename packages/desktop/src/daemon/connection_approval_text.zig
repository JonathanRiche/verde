//! Text on an approval card (`connection_approvals.zig`).
//!
//! Everything on a card comes from an agent or from an outside service, and a
//! person decides by reading it. Characters that change how the rest is drawn
//! or that are not drawn at all are replaced by a visible mark such as
//! `‹U+202E›`; nothing is dropped or cut, so what the person reads is all
//! there is. This cannot help against letters that merely look alike.

const std = @import("std");

/// Every mark starts like this.
pub const MARK_START: []const u8 = "‹U+";

pub const Error = error{ InvalidText, TextTooLong, OutOfMemory };

pub const Options = struct {
    /// Largest accepted input, and largest output once marks are added.
    max_bytes: usize,
    max_marked_bytes: usize,
    /// Whole messages keep line breaks and tabs. One-line fields mark them, so
    /// a label cannot draw a second, false line on the card.
    multiline: bool = false,
};

pub const Marked = struct {
    text: []u8,
    /// Marks written; a card can warn when this is not zero.
    marks: usize,
};

pub fn markAlloc(allocator: std.mem.Allocator, value: []const u8, options: Options) Error!Marked {
    if (value.len > options.max_bytes) return error.TextTooLong;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var marks: usize = 0;
    var view = std.unicode.Utf8View.init(value) catch return error.InvalidText;
    var iterator = view.iterator();
    while (iterator.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch return error.InvalidText;
        const line_break = codepoint == '\n' or codepoint == '\t';
        if (if (line_break) options.multiline else !hidden(codepoint)) {
            try out.appendSlice(allocator, slice);
        } else {
            marks += 1;
            var buffer: [24]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buffer, MARK_START ++ "{X:0>4}›", .{codepoint}) catch unreachable);
        }
        if (out.items.len > options.max_marked_bytes) return error.TextTooLong;
    }
    return .{ .text = try out.toOwnedSlice(allocator), .marks = marks };
}

/// Control, bidirectional, zero-width, filler, tag, private-use and
/// unassigned-by-design characters.
fn hidden(codepoint: u21) bool {
    return switch (codepoint) {
        0x0000...0x001F, 0x007F...0x009F => true, // control
        0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F => true,
        0x200B...0x200F => true, // zero width, left/right marks
        0x2028...0x202E => true, // line/paragraph separators, bidi embedding and override
        0x2060...0x206F => true, // word joiner, invisible operators, bidi isolates
        0x2800, 0x3164, 0xFFA0 => true, // blanks that count as letters
        0xE000...0xF8FF => true, // private use
        0xFE00...0xFE0F, 0xFEFF => true, // variation selectors, byte-order mark
        0xFDD0...0xFDEF, 0xFFF0...0xFFFB, 0xFFFE, 0xFFFF => true,
        0x13430...0x1345F, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A => true, // format controls
        0xE0000...0x10FFFF => true, // tags, variation selectors, private use
        else => (codepoint & 0xFFFE) == 0xFFFE,
    };
}

const testing = std.testing;
const TEST_OPTIONS: Options = .{ .max_bytes = 256, .max_marked_bytes = 1024 };

fn expectMarked(expected: []const u8, marks: usize, value: []const u8, options: Options) !void {
    const marked = try markAlloc(testing.allocator, value, options);
    defer testing.allocator.free(marked.text);
    try testing.expectEqualStrings(expected, marked.text);
    try testing.expectEqual(marks, marked.marks);
}

test "ordinary text in any script is untouched" {
    const text = "Réunion à 9 h — 東京 «שלום» مرحبا 🎉 50%";
    try expectMarked(text, 0, text, TEST_OPTIONS);
}

test "text that could disguise a card is marked, never dropped" {
    try expectMarked("pay‹U+202E›gpj.exe", 1, "pay\u{202E}gpj.exe", TEST_OPTIONS);
    try expectMarked("a‹U+200B›b‹U+2066›c‹U+FEFF›", 3, "a\u{200B}b\u{2066}c\u{FEFF}", TEST_OPTIONS);
    try expectMarked("‹U+001B›[2K‹U+0000›‹U+009B›", 3, "\x1b[2K\x00\u{9B}", TEST_OPTIONS);
    try expectMarked("‹U+E0041›‹U+3164›‹U+E000›‹U+1FFFE›", 4, "\u{E0041}\u{3164}\u{E000}\u{1FFFE}", TEST_OPTIONS);
}

test "line breaks stay in a message and are marked in a one-line field" {
    try expectMarked("me‹U+000A›To: you", 1, "me\nTo: you", TEST_OPTIONS);
    var options = TEST_OPTIONS;
    options.multiline = true;
    try expectMarked("one\n\ttwo‹U+000D›", 1, "one\n\ttwo\r", options);
    try expectMarked("a‹U+2028›b", 1, "a\u{2028}b", options);
}

test "invalid UTF-8 and oversized text are refused, not repaired or cut" {
    for ([_][]const u8{ "\xff", "a\xc3", "\xed\xa0\x80", "\xc0\xaf" }) |bad|
        try testing.expectError(error.InvalidText, markAlloc(testing.allocator, bad, TEST_OPTIONS));
    const wide: [257]u8 = @splat('x');
    try testing.expectError(error.TextTooLong, markAlloc(testing.allocator, &wide, TEST_OPTIONS));
    const controls: [200]u8 = @splat(1);
    try testing.expectError(error.TextTooLong, markAlloc(testing.allocator, &controls, TEST_OPTIONS));
}
