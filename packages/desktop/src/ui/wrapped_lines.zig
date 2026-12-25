//! Text a person decides on, wrapped to a width. No byte is dropped: spaces
//! and line breaks stay where they are, a line never ends inside a character,
//! and the caller knows how many lines it leaves out.

const std = @import("std");
const palette = @import("palette");

const line_selection = @import("line_selection.zig");
const text_measure = @import("text_measure.zig");

/// The lines of `value` at `max_w`, as slices of it.
pub fn wrapAlloc(arena: std.mem.Allocator, role: palette.FontRole, font: f32, value: []const u8, max_w: f32) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, value, start, '\n') orelse value.len;
        if (start == end) try out.append(arena, "");
        while (start < end) {
            const len = lineLen(role, font, value[start..end], max_w);
            try out.append(arena, value[start..][0..len]);
            start += len;
        }
        if (end == value.len) return out.items;
        start = end + 1;
    }
}

/// How much of `line` fits, at least one character. Breaks after a space when
/// there is one.
fn lineLen(role: palette.FontRole, font: f32, line: []const u8, max_w: f32) usize {
    // A line can be selected as a whole, so it isn't longer than that.
    var window = text_measure.utf8SafePrefix(line, line_selection.MAX_LINE_BYTES);
    if (window.len == 0) window = line[0..1];
    var advances: [line_selection.MAX_LINE_BYTES]f32 = undefined;
    text_measure.textGlyphAdvances(role, window, font, advances[0..window.len]);
    var width: f32 = 0;
    var fits: usize = 0;
    while (fits < window.len) {
        var next = fits + 1;
        while (next < window.len and window[next] & 0xC0 == 0x80) next += 1;
        for (advances[fits..next]) |advance| width += advance;
        if (width > max_w and fits > 0) break;
        fits = next;
    }
    if (fits == line.len) return fits;
    if (line[fits] == ' ' and fits < window.len) return fits + 1;
    const space = std.mem.lastIndexOfScalar(u8, line[0..fits], ' ') orelse return fits;
    return if (std.mem.trim(u8, line[0..space], " ").len > 0) space + 1 else fits;
}

test "wrapped lines keep every byte and whole characters" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "make all",
        "",
        "\n",
        "one\n\n  two\n",
        "make all && make install && make check     # with a long comment behind it",
        "a_very_long_word_without_any_space_in_it_that_is_wider_than_the_card",
        "écrire « été » 漢字漢字漢字漢字漢字漢字漢字漢字 👍👍👍👍👍👍👍👍👍👍",
        "    indented_and_long_enough_to_be_wrapped_once_or_twice",
        "\xff\xfe broken \xc3",
    }) |value| {
        for ([_]f32{ 1, 40, 120, 10_000 }) |width| {
            const rows = try wrapAlloc(arena, .mono, 13, value, width);
            // Put together again, it is the text.
            var joined: std.ArrayList(u8) = .empty;
            for (rows) |row| {
                try joined.appendSlice(arena, row);
                if (joined.items.len < value.len and value[joined.items.len] == '\n') try joined.append(arena, '\n');
                if (std.unicode.utf8ValidateSlice(value)) try std.testing.expect(std.unicode.utf8ValidateSlice(row));
                try std.testing.expect(row.len <= line_selection.MAX_LINE_BYTES);
            }
            try std.testing.expectEqualStrings(value, joined.items);
        }
    }
    const long = try arena.alloc(u8, 5000);
    @memset(long, 'x');
    var total: usize = 0;
    for (try wrapAlloc(arena, .mono, 13, long, 1_000_000)) |row| total += row.len;
    try std.testing.expectEqual(long.len, total);
}
