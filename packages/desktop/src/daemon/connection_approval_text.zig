//! Text on an approval card (`connection_approvals.zig`).
//!
//! Everything on a card comes from an agent or from an outside service, and a
//! person decides by reading it. Characters that change how the rest is drawn,
//! that are not drawn at all, or that push the rest out of sight are replaced
//! by a visible mark such as `‹U+202E›` or `‹U+000A ×3000›`. Nothing is dropped
//! without a mark or cut, so what the person reads is all there is.
//!
//! Ordinary writing must stay unmarked: a card that always warns is not read.
//! So line ends as mail uses them, emoji and the joiners of Persian or Hindi
//! pass.
//!
//! This cannot help against letters that merely look alike. Right-to-left
//! letters are ordinary text, but they reorder the numbers around them; whoever
//! draws a card has to isolate the direction of each string.

const std = @import("std");
const isEmojiBase = @import("message_reactions.zig").isEmojiBase;

/// Every mark starts like this. A copy of it typed into a text is marked too.
pub const MARK_START: []const u8 = "‹U+";

/// More line breaks in a row, blank lines counted, become one mark.
const MAX_LINE_BREAKS: usize = 6;
/// More blanks in a row become one mark. Mail lays out columns with some.
const MAX_SPACES: usize = 40;
const MAX_SPACES_ONE_LINE: usize = 8;
/// Pointed Hebrew needs up to four on a letter; piled up they cover the text.
const MAX_COMBINING: usize = 4;

const MAX_JSON_DEPTH: usize = 32;
const MAX_JSON_FIELDS: usize = 1_000;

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
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidText;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var marks: usize = 0;
    // The two characters before this one.
    var before: [2]u21 = .{ 0, 0 };
    var combining: usize = 0;
    var at: usize = 0;
    while (at < value.len) {
        const blanks = Blanks.read(value[at..], options.multiline);
        if (blanks.bytes > 0) {
            if (blanks.tooMany(options.multiline)) {
                marks += 1;
                try blanks.writeMark(allocator, &out);
            } else for (value[at..][0..blanks.bytes]) |byte| {
                // Only as part of a CRLF line end; the LF stays.
                if (byte != '\r') try out.append(allocator, byte);
            }
            at += blanks.bytes;
            before = .{ 0, ' ' };
            combining = 0;
        } else {
            const codepoint = codepointAt(value, at);
            const size = std.unicode.utf8CodepointSequenceLength(codepoint) catch return error.InvalidText;
            const next: u21 = if (at + size < value.len) codepointAt(value, at + size) else 0;
            combining = if (isCombining(codepoint)) combining + 1 else 0;
            const shown = switch (codepoint) {
                0xFE0F => isEmojiBase(before[1]) or (isKeycapBase(before[1]) and next == 0x20E3),
                0x20E3 => isKeycapBase(before[1]) or (before[1] == 0xFE0F and isKeycapBase(before[0])),
                0x200C => joinsLetters(before[1], next),
                0x200D => joinsLetters(before[1], next) or joinsEmoji(before, next),
                '‹' => !std.mem.startsWith(u8, value[at..], MARK_START),
                else => !hidden(codepoint) and combining <= MAX_COMBINING,
            };
            if (shown) {
                try out.appendSlice(allocator, value[at..][0..size]);
            } else {
                marks += 1;
                try appendMark(allocator, &out, codepoint);
            }
            at += size;
            before = .{ before[1], codepoint };
        }
        if (out.items.len > options.max_marked_bytes) return error.TextTooLong;
    }
    return .{ .text = try out.toOwnedSlice(allocator), .marks = marks };
}

fn appendMark(allocator: std.mem.Allocator, out: *std.ArrayList(u8), codepoint: u21) !void {
    var buffer: [24]u8 = undefined;
    try out.appendSlice(allocator, std.fmt.bufPrint(&buffer, MARK_START ++ "{X:0>4}›", .{codepoint}) catch unreachable);
}

/// `at` starts a character of checked UTF-8.
fn codepointAt(value: []const u8, at: usize) u21 {
    const size = std.unicode.utf8ByteSequenceLength(value[at]) catch unreachable;
    return std.unicode.utf8Decode(value[at..][0..size]) catch unreachable;
}

/// A run of spaces and line breaks.
const Blanks = struct {
    bytes: usize = 0,
    line_breaks: usize = 0,
    /// Without a line break between them.
    longest: usize = 0,
    kinds: [KINDS]struct { codepoint: u21, count: usize } = undefined,
    kind_count: usize = 0,

    /// As many as `isBlank` knows.
    const KINDS = 19;

    fn isBlank(codepoint: u21, multiline: bool) bool {
        return switch (codepoint) {
            '\t', '\n' => multiline,
            ' ', 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
            else => false,
        };
    }

    fn read(value: []const u8, multiline: bool) Blanks {
        var self: Blanks = .{};
        var in_row: usize = 0;
        while (self.bytes < value.len) {
            if (multiline and std.mem.startsWith(u8, value[self.bytes..], "\r\n")) self.bytes += 1;
            const codepoint = codepointAt(value, self.bytes);
            if (!isBlank(codepoint, multiline)) break;
            self.bytes += std.unicode.utf8CodepointSequenceLength(codepoint) catch unreachable;
            if (codepoint == '\n') {
                self.line_breaks += 1;
                in_row = 0;
            } else in_row += 1;
            self.longest = @max(self.longest, in_row);
            for (self.kinds[0..self.kind_count]) |*kind| {
                if (kind.codepoint != codepoint) continue;
                kind.count += 1;
                break;
            } else {
                self.kinds[self.kind_count] = .{ .codepoint = codepoint, .count = 1 };
                self.kind_count += 1;
            }
        }
        return self;
    }

    fn tooMany(self: *const Blanks, multiline: bool) bool {
        return self.line_breaks > MAX_LINE_BREAKS or self.longest > @as(usize, if (multiline) MAX_SPACES else MAX_SPACES_ONE_LINE);
    }

    /// Says how many of each there were, on a line of its own when they broke
    /// the line.
    fn writeMark(self: *const Blanks, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.line_breaks > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, "‹");
        for (self.kinds[0..self.kind_count], 0..) |kind, index| {
            var buffer: [48]u8 = undefined;
            const separator = if (index == 0) "" else ", ";
            try out.appendSlice(allocator, std.fmt.bufPrint(&buffer, "{s}U+{X:0>4} ×{d}", .{ separator, kind.codepoint, kind.count }) catch unreachable);
        }
        try out.appendSlice(allocator, "›");
        if (self.line_breaks > 0) try out.append(allocator, '\n');
    }
};

/// One value of a JSON action, ready to show.
pub const Field = struct {
    /// Where it is, such as `to[0].email`. Unusual names are quoted, so
    /// `["to.email"]` is told apart from `to.email`.
    name: []const u8,
    value: []const u8,
    /// A number, true, false, null, or an empty `[]` or `{}`, not text.
    literal: bool,
};

pub const Fields = struct { items: []const Field, marks: usize };

/// The values of a JSON object or list in their order, with escapes such as
/// `\u202E` resolved before marking, because resolved is how a person reads
/// them. Null when `json` is something else, is damaged, names a key twice, or
/// is too deep or too large to list: then the text itself must be shown, where
/// an escape is still an escape. `options.max_marked_bytes` limits all fields
/// together.
pub fn fieldsAlloc(arena: std.mem.Allocator, json: []const u8, options: Options) error{OutOfMemory}!?Fields {
    return readFields(arena, json, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn readFields(arena: std.mem.Allocator, json: []const u8, options: Options) !?Fields {
    const start = std.mem.trimStart(u8, json, " \t\r\n");
    if (start.len == 0 or (start[0] != '{' and start[0] != '[')) return null;
    var scanner: std.json.Scanner = .initCompleteInput(arena, json);
    var reader: Reader = .{ .arena = arena, .options = options, .left = options.max_marked_bytes };
    // The lists and objects around the current value.
    const Level = struct { list: bool, path_len: usize, count: usize = 0, named: bool = false };
    var levels: [MAX_JSON_DEPTH]Level = undefined;
    var depth: usize = 0;
    while (true) {
        const token = try scanner.nextAlloc(arena, .alloc_if_needed);
        switch (token) {
            .end_of_document => return .{ .items = reader.items.items, .marks = reader.marks },
            .object_end, .array_end => {
                depth -= 1;
                reader.path.items.len = levels[depth].path_len;
                if (levels[depth].count == 0) try reader.add(if (levels[depth].list) "[]" else "{}", true);
                continue;
            },
            else => {},
        }
        if (depth > 0) {
            const level = &levels[depth - 1];
            if (level.list) {
                reader.path.items.len = level.path_len;
                try reader.path.print(arena, "[{d}]", .{level.count});
                level.count += 1;
            } else if (level.named) {
                level.named = false;
            } else {
                reader.path.items.len = level.path_len;
                try reader.enter(switch (token) {
                    .string => |text| text,
                    .allocated_string => |text| text,
                    else => return null,
                });
                level.count += 1;
                level.named = true;
                continue;
            }
        }
        switch (token) {
            .object_begin, .array_begin => {
                if (depth == levels.len) return null;
                levels[depth] = .{ .list = token == .array_begin, .path_len = reader.path.items.len };
                depth += 1;
            },
            .string => |text| try reader.add(text, false),
            .allocated_string => |text| try reader.add(text, false),
            .number => |text| try reader.add(text, true),
            .allocated_number => |text| try reader.add(text, true),
            .true, .false, .null => try reader.add(@tagName(token), true),
            else => return null,
        }
    }
}

const Reader = struct {
    arena: std.mem.Allocator,
    options: Options,
    items: std.ArrayList(Field) = .empty,
    marks: usize = 0,
    path: std.ArrayList(u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// What the fields may still use together.
    left: usize,

    /// Goes to a name within the current object.
    fn enter(self: *Reader, name: []const u8) !void {
        if (plainName(name)) {
            if (self.path.items.len > 0) try self.path.append(self.arena, '.');
            try self.path.appendSlice(self.arena, name);
        } else {
            try self.path.appendSlice(self.arena, "[\"");
            for (name) |byte| {
                if (byte == '"' or byte == '\\') try self.path.append(self.arena, '\\');
                try self.path.append(self.arena, byte);
            }
            try self.path.appendSlice(self.arena, "\"]");
        }
        // Programs differ in which of two equal names they use.
        const known = try self.seen.getOrPut(self.arena, try self.arena.dupe(u8, self.path.items));
        if (known.found_existing) return error.NamedTwice;
    }

    fn add(self: *Reader, value: []const u8, literal: bool) !void {
        if (self.items.items.len == MAX_JSON_FIELDS) return error.TextTooLong;
        const name = try markAlloc(self.arena, self.path.items, .{ .max_bytes = self.left, .max_marked_bytes = self.left });
        self.left -|= name.text.len;
        const shown = try markAlloc(self.arena, value, .{ .max_bytes = self.options.max_bytes, .max_marked_bytes = self.left, .multiline = true });
        self.left -|= shown.text.len;
        self.marks += name.marks + shown.marks;
        try self.items.append(self.arena, .{ .name = name.text, .value = shown.text, .literal = literal });
    }

    fn plainName(name: []const u8) bool {
        for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
        return name.len > 0;
    }
};

fn isKeycapBase(codepoint: u21) bool {
    return switch (codepoint) {
        '0'...'9', '#', '*' => true,
        else => false,
    };
}

fn joinsEmoji(before: [2]u21, next: u21) bool {
    const skin_tone = before[1] >= 0x1F3FB and before[1] <= 0x1F3FF;
    return isEmojiBase(next) and (isEmojiBase(before[1]) or skin_tone or (before[1] == 0xFE0F and isEmojiBase(before[0])));
}

/// Zero-width joiners and non-joiners change how two letters of these scripts
/// are written. Anywhere else they are just hidden.
fn joinsLetters(before: u21, next: u21) bool {
    const script = joiningScript(before) orelse return false;
    return script == joiningScript(next) and !isCombining(next);
}

/// Letters and vowel signs, not digits or punctuation.
fn joiningScript(codepoint: u21) ?u21 {
    return switch (codepoint) {
        0x0620...0x063F, 0x0641...0x065F, 0x066E...0x06D3, 0x06D5...0x06DC, 0x06FA...0x06FF, 0x0750...0x077F, 0x0870...0x08FF => 0x0600, // Arabic
        0x0710...0x074F => 0x0700, // Syriac
        0x07CA...0x07F5 => 0x07C0, // N'Ko
        // Devanagari to Sinhala, laid out alike in blocks of 0x80.
        0x0900...0x0DFF => if (codepoint & 0x7F >= 0x64 and codepoint & 0x7F < 0x70) null else codepoint & ~@as(u21, 0x7F),
        0x1000...0x103F, 0x1050...0x108F => 0x1000, // Myanmar
        0x1780...0x17D3 => 0x1780, // Khmer
        else => null,
    };
}

/// Control, bidirectional, zero-width, filler, tag, private-use and
/// unassigned-by-design characters, and those that strike a letter through or
/// draw around it.
fn hidden(codepoint: u21) bool {
    return switch (codepoint) {
        0x0000...0x001F, 0x007F...0x009F => true, // control
        0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F => true,
        0x200B...0x200F => true, // zero width, left/right marks
        0x2028...0x202E => true, // line/paragraph separators, bidi embedding and override
        0x2060...0x206F => true, // word joiner, invisible operators, bidi isolates
        0x2800, 0x3164, 0xFFA0 => true, // blanks that count as letters
        0x0334...0x0338, 0x0488, 0x0489, 0x1ABE, 0x20D2, 0x20D3, 0x20D8...0x20DA, 0x20DD...0x20E0, 0x20E2...0x20EB, 0xA670...0xA672 => true, // overlays
        0xE000...0xF8FF => true, // private use
        0xFE00...0xFE0F, 0xFEFF => true, // variation selectors, byte-order mark
        0xFDD0...0xFDEF, 0xFFF0...0xFFFB, 0xFFFE, 0xFFFF => true,
        0x13430...0x1345F, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A => true, // format controls
        0xE0000...0x10FFFF => true, // tags, variation selectors, private use
        else => (codepoint & 0xFFFE) == 0xFFFE,
    };
}

/// Characters drawn onto the one before: Unicode 16 category Mn up to U+FFFF,
/// without those `hidden` knows.
fn isCombining(codepoint: u21) bool {
    return switch (codepoint) {
        0x0300...0x0333,
        0x0339...0x034E,
        0x0350...0x036F,
        0x0483...0x0487,
        0x0591...0x05BD,
        0x05BF,
        0x05C1...0x05C2,
        0x05C4...0x05C5,
        0x05C7,
        0x0610...0x061A,
        0x064B...0x065F,
        0x0670,
        0x06D6...0x06DC,
        0x06DF...0x06E4,
        0x06E7...0x06E8,
        0x06EA...0x06ED,
        0x0711,
        0x0730...0x074A,
        0x07A6...0x07B0,
        0x07EB...0x07F3,
        0x07FD,
        0x0816...0x0819,
        0x081B...0x0823,
        0x0825...0x0827,
        0x0829...0x082D,
        0x0859...0x085B,
        0x0897...0x089F,
        0x08CA...0x08E1,
        0x08E3...0x0902,
        0x093A,
        0x093C,
        0x0941...0x0948,
        0x094D,
        0x0951...0x0957,
        0x0962...0x0963,
        0x0981,
        0x09BC,
        0x09C1...0x09C4,
        0x09CD,
        0x09E2...0x09E3,
        0x09FE...0x0A02,
        0x0A3C,
        0x0A41...0x0A51,
        0x0A70...0x0A71,
        0x0A75,
        0x0A81...0x0A82,
        0x0ABC,
        0x0AC1...0x0AC8,
        0x0ACD,
        0x0AE2...0x0AE3,
        0x0AFA...0x0B01,
        0x0B3C,
        0x0B3F,
        0x0B41...0x0B44,
        0x0B4D...0x0B56,
        0x0B62...0x0B63,
        0x0B82,
        0x0BC0,
        0x0BCD,
        0x0C00,
        0x0C04,
        0x0C3C,
        0x0C3E...0x0C40,
        0x0C46...0x0C56,
        0x0C62...0x0C63,
        0x0C81,
        0x0CBC,
        0x0CBF,
        0x0CC6,
        0x0CCC...0x0CCD,
        0x0CE2...0x0CE3,
        0x0D00...0x0D01,
        0x0D3B...0x0D3C,
        0x0D41...0x0D44,
        0x0D4D,
        0x0D62...0x0D63,
        0x0D81,
        0x0DCA,
        0x0DD2...0x0DD6,
        0x0E31,
        0x0E34...0x0E3A,
        0x0E47...0x0E4E,
        0x0EB1,
        0x0EB4...0x0EBC,
        0x0EC8...0x0ECE,
        0x0F18...0x0F19,
        0x0F35,
        0x0F37,
        0x0F39,
        0x0F71...0x0F7E,
        0x0F80...0x0F84,
        0x0F86...0x0F87,
        0x0F8D...0x0FBC,
        0x0FC6,
        0x102D...0x1030,
        0x1032...0x1037,
        0x1039...0x103A,
        0x103D...0x103E,
        0x1058...0x1059,
        0x105E...0x1060,
        0x1071...0x1074,
        0x1082,
        0x1085...0x1086,
        0x108D,
        0x109D,
        0x135D...0x135F,
        0x1712...0x1714,
        0x1732...0x1733,
        0x1752...0x1753,
        0x1772...0x1773,
        0x17B7...0x17BD,
        0x17C6,
        0x17C9...0x17D3,
        0x17DD,
        0x1885...0x1886,
        0x18A9,
        0x1920...0x1922,
        0x1927...0x1928,
        0x1932,
        0x1939...0x193B,
        0x1A17...0x1A18,
        0x1A1B,
        0x1A56,
        0x1A58...0x1A60,
        0x1A62,
        0x1A65...0x1A6C,
        0x1A73...0x1A7F,
        0x1AB0...0x1ABD,
        0x1ABF...0x1B03,
        0x1B34,
        0x1B36...0x1B3A,
        0x1B3C,
        0x1B42,
        0x1B6B...0x1B73,
        0x1B80...0x1B81,
        0x1BA2...0x1BA5,
        0x1BA8...0x1BA9,
        0x1BAB...0x1BAD,
        0x1BE6,
        0x1BE8...0x1BE9,
        0x1BED,
        0x1BEF...0x1BF1,
        0x1C2C...0x1C33,
        0x1C36...0x1C37,
        0x1CD0...0x1CD2,
        0x1CD4...0x1CE0,
        0x1CE2...0x1CE8,
        0x1CED,
        0x1CF4,
        0x1CF8...0x1CF9,
        0x1DC0...0x1DFF,
        0x20D0...0x20D1,
        0x20D4...0x20D7,
        0x20DB...0x20DC,
        0x20E1,
        0x20EC...0x20F0,
        0x2CEF...0x2CF1,
        0x2D7F,
        0x2DE0...0x2DFF,
        0x302A...0x302D,
        0x3099...0x309A,
        0xA66F,
        0xA674...0xA67D,
        0xA69E...0xA69F,
        0xA6F0...0xA6F1,
        0xA802,
        0xA806,
        0xA80B,
        0xA825...0xA826,
        0xA82C,
        0xA8C4...0xA8C5,
        0xA8E0...0xA8F1,
        0xA8FF,
        0xA926...0xA92D,
        0xA947...0xA951,
        0xA980...0xA982,
        0xA9B3,
        0xA9B6...0xA9B9,
        0xA9BC...0xA9BD,
        0xA9E5,
        0xAA29...0xAA2E,
        0xAA31...0xAA32,
        0xAA35...0xAA36,
        0xAA43,
        0xAA4C,
        0xAA7C,
        0xAAB0,
        0xAAB2...0xAAB4,
        0xAAB7...0xAAB8,
        0xAABE...0xAABF,
        0xAAC1,
        0xAAEC...0xAAED,
        0xAAF6,
        0xABE5,
        0xABE8,
        0xABED,
        0xFB1E,
        0xFE20...0xFE2F,
        => true,
        else => false,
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
    // Mail ends its lines with CRLF.
    try expectMarked("Hi Ana,\n\nThanks\n", 0, "Hi Ana,\r\n\r\nThanks\r\n", options);
    try expectMarked("Hi‹U+000D›‹U+000A›To: you", 2, "Hi\r\nTo: you", TEST_OPTIONS);
}

test "emoji and the joiners of real scripts are ordinary text" {
    for ([_][]const u8{
        "\u{2764}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} \u{1F469}\u{1F3FD}\u{200D}\u{2695}\u{FE0F} \u{1F3F3}\u{FE0F}\u{200D}\u{1F308}",
        "1\u{FE0F}\u{20E3} #\u{20E3} \u{1F1EB}\u{1F1F7} \u{1F44D}\u{1F3FD}",
        "\u{645}\u{6CC}\u{200C}\u{631}\u{648}\u{645}", // Persian "I go"
        "\u{915}\u{94D}\u{200D}\u{937} \u{936}\u{94D}\u{930}\u{940}\u{200C}\u{92E}\u{93E}\u{928}", // Hindi
        "\u{DC1}\u{DCA}\u{200D}\u{DBB}\u{DD3}", // Sinhala
        "\u{5E9}\u{5C1}\u{5BC}\u{5B8}\u{591}\u{5DC}", // pointed Hebrew
        "Tie\u{302}\u{301}ng \u{E17}\u{E35}\u{E48}", // decomposed Vietnamese, Thai
    }) |text| try expectMarked(text, 0, text, TEST_OPTIONS);
    // The same characters where nothing uses them.
    try expectMarked("a‹U+200D›b‹U+200C›c‹U+FE0F›", 3, "a\u{200D}b\u{200C}c\u{FE0F}", TEST_OPTIONS);
    try expectMarked("\u{2764}\u{FE0F}‹U+FE0F›‹U+200D›", 2, "\u{2764}\u{FE0F}\u{FE0F}\u{200D}", TEST_OPTIONS);
    try expectMarked("\u{1F468}‹U+200D›‹U+200D›\u{1F469}", 2, "\u{1F468}\u{200D}\u{200D}\u{1F469}", TEST_OPTIONS);
    try expectMarked("1‹U+FE0F›00 €‹U+20E3›", 2, "1\u{FE0F}00 €\u{20E3}", TEST_OPTIONS);
    try expectMarked("\u{645}‹U+200C› ‹U+200C›\u{645}\u{661}‹U+200C›\u{662}", 3, "\u{645}\u{200C} \u{200C}\u{645}\u{661}\u{200C}\u{662}", TEST_OPTIONS);
}

test "strokes and piles of accents are marked" {
    try expectMarked("p‹U+0336›a‹U+0336›y", 2, "p\u{336}a\u{336}y", TEST_OPTIONS);
    try expectMarked("a\u{300}\u{301}\u{302}\u{303}‹U+0304›‹U+0305›b\u{301}", 2, "a\u{300}\u{301}\u{302}\u{303}\u{304}\u{305}b\u{301}", TEST_OPTIONS);
    try expectMarked("\u{E01}\u{E47}\u{E47}\u{E47}\u{E47}‹U+0E47›", 1, "\u{E01}\u{E47}\u{E47}\u{E47}\u{E47}\u{E47}", TEST_OPTIONS);
}

test "a typed copy of a mark is marked itself" {
    try expectMarked("‹U+2039›U+202E› ‹a› ‹U", 1, "‹U+202E› ‹a› ‹U", TEST_OPTIONS);
}

test "long runs of blanks become one mark that counts them" {
    const lines: Options = .{ .max_bytes = 8_192, .max_marked_bytes = 8_192, .multiline = true };
    const allowed = "a" ++ repeated("\n", MAX_LINE_BREAKS) ++ "b" ++ repeated(" ", MAX_SPACES) ++ "c";
    try expectMarked(allowed, 0, allowed, lines);
    try expectMarked("a\n‹U+000A ×3000›\nbcc: eve", 1, "a" ++ repeated("\n", 3_000) ++ "bcc: eve", lines);
    try expectMarked("a\n‹U+000A ×3000›\nbcc: eve", 1, "a" ++ repeated("\r\n", 3_000) ++ "bcc: eve", lines);
    // Blank lines with something invisible on them.
    try expectMarked("a\n‹U+0020 ×9, U+000A ×9, U+3000 ×9, U+0009 ×9›\nb", 1, "a" ++ repeated(" \n\u{3000}\t", 9) ++ "b", lines);
    try expectMarked("b‹U+0020 ×41›c", 1, "b" ++ repeated(" ", MAX_SPACES + 1) ++ "c", lines);
    try expectMarked("me‹U+0020 ×9›you", 1, "me" ++ repeated(" ", MAX_SPACES_ONE_LINE + 1) ++ "you", TEST_OPTIONS);
    // Every kind of blank at once fits the counters.
    const every = " \u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{202F}\u{205F}\u{3000}\t\n";
    const marked = try markAlloc(testing.allocator, repeated(every, 9), lines);
    defer testing.allocator.free(marked.text);
    try testing.expectEqual(Blanks.KINDS, std.mem.count(u8, marked.text, " ×9"));
}

test "JSON values are resolved, then marked, and none is left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\ {"to":[{"email":"ana\u202Emoc.live\u200B"},"b"],"cc":[],"meta":{},"n":-1.50e3,"yes":true,"none":null,"body":"Hi\r\n\"you\" \ud83d\ude00",
        \\  "to[0].email":"eve","a\u202Eb\n":"","":"x","q\"]":[[1]]}
    ;
    const fields = (try fieldsAlloc(arena, json, TEST_OPTIONS)).?;
    const expected = [_]Field{
        .{ .name = "to[0].email", .value = "ana‹U+202E›moc.live‹U+200B›", .literal = false },
        .{ .name = "to[1]", .value = "b", .literal = false },
        .{ .name = "cc", .value = "[]", .literal = true },
        .{ .name = "meta", .value = "{}", .literal = true },
        .{ .name = "n", .value = "-1.50e3", .literal = true },
        .{ .name = "yes", .value = "true", .literal = true },
        .{ .name = "none", .value = "null", .literal = true },
        .{ .name = "body", .value = "Hi\n\"you\" 😀", .literal = false },
        .{ .name = "[\"to[0].email\"]", .value = "eve", .literal = false },
        .{ .name = "[\"a‹U+202E›b‹U+000A›\"]", .value = "", .literal = false },
        .{ .name = "[\"\"]", .value = "x", .literal = false },
        .{ .name = "[\"q\\\"]\"][0][0]", .value = "1", .literal = true },
    };
    try testing.expectEqual(expected.len, fields.items.len);
    for (expected, fields.items) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.value, got.value);
        try testing.expectEqual(want.literal, got.literal);
    }
    try testing.expectEqual(4, fields.marks);
    try testing.expectEqualStrings("[]", (try fieldsAlloc(arena, "[]", TEST_OPTIONS)).?.items[0].value);
}

test "JSON that cannot be listed safely is left to its text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deepest = repeated("[", MAX_JSON_DEPTH) ++ repeated("]", MAX_JSON_DEPTH);
    for ([_][]const u8{
        "",
        "hello",
        "\"text\"",
        "12",
        "{",
        "{\"a\":1",
        "{\"a\":1}}",
        "{\"a\":1} bcc: eve",
        "[1,]",
        "{\"a\":\"\\x\"}",
        "{\"a\":\"\n\"}",
        "[\"\\ud800\"]",
        // Which one runs is up to the program that reads it.
        "{\"a\":1,\"a\":2}",
        "{\"a\":1,\"\\u0061\":2}",
        "{\"a\":{\"b\":1},\"a\":{\"c\":1}}",
        "[" ++ deepest ++ "]",
        repeated("[", 100_000),
        repeated("{\"a\":", 20_000),
        // A long name counts for every value under it.
        "{\"" ++ repeated("n", 200) ++ "\":[1,2,3,4,5,6]}",
    }) |json| try testing.expectEqual(null, try fieldsAlloc(arena, json, TEST_OPTIONS));
    try testing.expect(try fieldsAlloc(arena, deepest, TEST_OPTIONS) != null);
    const roomy: Options = .{ .max_bytes = 256, .max_marked_bytes = 1024 * 1024 };
    const most = "[" ++ repeated("1,", MAX_JSON_FIELDS - 1) ++ "1";
    try testing.expectEqual(MAX_JSON_FIELDS, (try fieldsAlloc(arena, most ++ "]", roomy)).?.items.len);
    try testing.expectEqual(null, try fieldsAlloc(arena, most ++ ",1]", roomy));
    // Cut or damaged anywhere, it never crashes.
    const json = "{\"to\":[\"\\u202E\",{\"b\":null}],\"n\":1.5e-3}";
    var random_state: std.Random.DefaultPrng = .init(7);
    const random = random_state.random();
    for (0..2_000) |_| {
        var damaged = json.*;
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| damaged[random.uintLessThan(usize, json.len)] = random.intRangeAtMost(u8, 0x20, 0x7E);
        _ = try fieldsAlloc(arena, damaged[0..random.uintAtMost(usize, json.len)], TEST_OPTIONS);
        _ = try fieldsAlloc(arena, &damaged, TEST_OPTIONS);
    }
}

fn repeated(comptime part: []const u8, comptime times: usize) *const [part.len * times]u8 {
    const parts: [times][part.len]u8 = @splat(part[0..part.len].*);
    return @ptrCast(&parts);
}

test "invalid UTF-8 and oversized text are refused, not repaired or cut" {
    for ([_][]const u8{ "\xff", "a\xc3", "\xed\xa0\x80", "\xc0\xaf" }) |bad|
        try testing.expectError(error.InvalidText, markAlloc(testing.allocator, bad, TEST_OPTIONS));
    const wide: [257]u8 = @splat('x');
    try testing.expectError(error.TextTooLong, markAlloc(testing.allocator, &wide, TEST_OPTIONS));
    const controls: [200]u8 = @splat(1);
    try testing.expectError(error.TextTooLong, markAlloc(testing.allocator, &controls, TEST_OPTIONS));
}
