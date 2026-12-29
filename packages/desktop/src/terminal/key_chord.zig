//! Keys and chords as a tool call names them, and the bytes a terminal gets
//! for them. Apart from terminal.zig, so the daemon can work out those bytes
//! without the terminal's window side.
const std = @import("std");
const ghostty_vt = @import("engine.zig");

pub const TerminalKey = enum {
    enter,
    escape,
    tab,
    up,
    down,
    left,
    right,
    home,
    end,
    pageup,
    pagedown,
    backspace,
    delete,
    space,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    @"0",
    @"1",
    @"2",
    @"3",
    @"4",
    @"5",
    @"6",
    @"7",
    @"8",
    @"9",

    pub fn parse(value: []const u8) ?TerminalKey {
        inline for (@typeInfo(TerminalKey).@"enum".field_names, @typeInfo(TerminalKey).@"enum".field_values) |field_name, field_value| {
            if (std.ascii.eqlIgnoreCase(value, field_name)) return @fromBackingInt(@intCast(field_value));
        }
        return null;
    }

    pub fn text(self: TerminalKey) []const u8 {
        return @tagName(self);
    }
};

pub const TerminalKeyModifiers = packed struct(u4) {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,
};

pub const TerminalKeyChord = struct {
    key: TerminalKey,
    modifiers: TerminalKeyModifiers = .{},

    pub const ParseError = error{
        EmptyChord,
        EmptyComponent,
        DuplicateModifier,
        MultipleKeys,
        MissingKey,
        UnsupportedKey,
    };

    pub fn parse(value: []const u8) ParseError!TerminalKeyChord {
        if (value.len == 0) return error.EmptyChord;
        var result: TerminalKeyChord = undefined;
        result.modifiers = .{};
        var parsed_key: ?TerminalKey = null;
        var parts = std.mem.splitScalar(u8, value, '+');
        while (parts.next()) |part| {
            if (part.len == 0) return error.EmptyComponent;
            if (std.ascii.eqlIgnoreCase(part, "ctrl") or std.ascii.eqlIgnoreCase(part, "control")) {
                if (result.modifiers.ctrl) return error.DuplicateModifier;
                result.modifiers.ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(part, "alt") or std.ascii.eqlIgnoreCase(part, "option")) {
                if (result.modifiers.alt) return error.DuplicateModifier;
                result.modifiers.alt = true;
            } else if (std.ascii.eqlIgnoreCase(part, "shift")) {
                if (result.modifiers.shift) return error.DuplicateModifier;
                result.modifiers.shift = true;
            } else if (std.ascii.eqlIgnoreCase(part, "super") or
                std.ascii.eqlIgnoreCase(part, "cmd") or
                std.ascii.eqlIgnoreCase(part, "command"))
            {
                if (result.modifiers.super) return error.DuplicateModifier;
                result.modifiers.super = true;
            } else {
                if (parsed_key != null) return error.MultipleKeys;
                parsed_key = TerminalKey.parse(part) orelse return error.UnsupportedKey;
            }
        }
        result.key = parsed_key orelse return error.MissingKey;
        return result;
    }
};

pub fn encodeTerminalKeyChord(
    writer: *std.Io.Writer,
    chord: TerminalKeyChord,
    options: ghostty_vt.input.KeyEncodeOptions,
) !void {
    var utf8_buffer: [1]u8 = undefined;
    const key_event = terminalKeyEvent(chord, &utf8_buffer);
    try ghostty_vt.input.encodeKey(writer, key_event, options);
}

/// Encode a validated key chord with default terminal protocol options.
/// Used by headless/daemon-direct MCP key delivery where no local VT model exists.
pub fn encodeKeyChordDefaultAlloc(allocator: std.mem.Allocator, chord: TerminalKeyChord) ![]u8 {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try encodeTerminalKeyChord(&writer, chord, .default);
    return try allocator.dupe(u8, writer.buffered());
}

/// The same for a key as a tool call names it: `key` with its modifiers, or
/// `chord` with them inside. Free-form control characters are no key.
pub fn encodeNamedKeyAlloc(allocator: std.mem.Allocator, key: ?[]const u8, chord: ?[]const u8, modifiers: TerminalKeyModifiers) ![]u8 {
    const parsed: TerminalKeyChord = if (chord) |value| blk: {
        if (key != null or @as(u4, @bitCast(modifiers)) != 0) return error.ConflictingKeySpec;
        break :blk TerminalKeyChord.parse(value) catch return error.InvalidKey;
    } else .{
        .key = TerminalKey.parse(key orelse return error.MissingKey) orelse return error.InvalidKey,
        .modifiers = modifiers,
    };
    return encodeKeyChordDefaultAlloc(allocator, parsed);
}

fn terminalKeyEvent(chord: TerminalKeyChord, utf8_buffer: *[1]u8) ghostty_vt.input.KeyEvent {
    const codepoint = terminalKeyCodepoint(chord.key);
    var utf8: []const u8 = "";
    if (codepoint) |value| {
        var byte: u8 = @intCast(value);
        if (chord.modifiers.shift and byte >= 'a' and byte <= 'z') byte = std.ascii.toUpper(byte);
        utf8_buffer[0] = byte;
        utf8 = utf8_buffer[0..1];
    }
    return .{
        .action = .press,
        .key = terminalKeyToGhostty(chord.key),
        .mods = .{
            .ctrl = chord.modifiers.ctrl,
            .alt = chord.modifiers.alt,
            .shift = chord.modifiers.shift,
            .super = chord.modifiers.super,
        },
        .consumed_mods = .{},
        .utf8 = utf8,
        .unshifted_codepoint = codepoint orelse 0,
    };
}

fn terminalKeyCodepoint(key: TerminalKey) ?u21 {
    return switch (key) {
        .space => ' ',
        .a => 'a',
        .b => 'b',
        .c => 'c',
        .d => 'd',
        .e => 'e',
        .f => 'f',
        .g => 'g',
        .h => 'h',
        .i => 'i',
        .j => 'j',
        .k => 'k',
        .l => 'l',
        .m => 'm',
        .n => 'n',
        .o => 'o',
        .p => 'p',
        .q => 'q',
        .r => 'r',
        .s => 's',
        .t => 't',
        .u => 'u',
        .v => 'v',
        .w => 'w',
        .x => 'x',
        .y => 'y',
        .z => 'z',
        .@"0" => '0',
        .@"1" => '1',
        .@"2" => '2',
        .@"3" => '3',
        .@"4" => '4',
        .@"5" => '5',
        .@"6" => '6',
        .@"7" => '7',
        .@"8" => '8',
        .@"9" => '9',
        else => null,
    };
}

fn terminalKeyToGhostty(key: TerminalKey) ghostty_vt.input.Key {
    return switch (key) {
        .enter => .enter,
        .escape => .escape,
        .tab => .tab,
        .up => .arrow_up,
        .down => .arrow_down,
        .left => .arrow_left,
        .right => .arrow_right,
        .home => .home,
        .end => .end,
        .pageup => .page_up,
        .pagedown => .page_down,
        .backspace => .backspace,
        .delete => .delete,
        .space => .space,
        .f1 => .f1,
        .f2 => .f2,
        .f3 => .f3,
        .f4 => .f4,
        .f5 => .f5,
        .f6 => .f6,
        .f7 => .f7,
        .f8 => .f8,
        .f9 => .f9,
        .f10 => .f10,
        .f11 => .f11,
        .f12 => .f12,
        .a => .key_a,
        .b => .key_b,
        .c => .key_c,
        .d => .key_d,
        .e => .key_e,
        .f => .key_f,
        .g => .key_g,
        .h => .key_h,
        .i => .key_i,
        .j => .key_j,
        .k => .key_k,
        .l => .key_l,
        .m => .key_m,
        .n => .key_n,
        .o => .key_o,
        .p => .key_p,
        .q => .key_q,
        .r => .key_r,
        .s => .key_s,
        .t => .key_t,
        .u => .key_u,
        .v => .key_v,
        .w => .key_w,
        .x => .key_x,
        .y => .key_y,
        .z => .key_z,
        .@"0" => .digit_0,
        .@"1" => .digit_1,
        .@"2" => .digit_2,
        .@"3" => .digit_3,
        .@"4" => .digit_4,
        .@"5" => .digit_5,
        .@"6" => .digit_6,
        .@"7" => .digit_7,
        .@"8" => .digit_8,
        .@"9" => .digit_9,
    };
}
