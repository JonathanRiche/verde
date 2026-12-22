//! Multi-line text view of the companion's right panel (Memory files, skills):
//! an editable field or a read-only, selectable body of any length. Text is
//! loaded and edited verbatim (tabs and line endings survive), never clipped:
//! an insertion past the byte cap is refused as a whole and flagged in
//! `refused`. The wrapped line layout is cached and drives drawing, hit
//! testing, the caret and the selection, so they cannot drift.

const Self = @This();

const std = @import("std");
const palette = @import("palette");

const context_menu = @import("context_menu.zig");
const draw = @import("companion_rules_panel.zig");
const runtime = @import("runtime.zig");
const text_edit = @import("text_edit.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

const log = std.log.scoped(.companion_text_editor);

pub const FONT: f32 = 11.5;
pub const LINE_H: f32 = 16.0;
const PAD_X: f32 = 8.0;
const PAD_Y: f32 = 6.0;
const ROLE: palette.FontRole = .ui;
const MENU_ROWS = [_][]const u8{ "Copy", "Select all" };

/// One drawn line: a byte range of the text, without its newline.
pub const Line = struct { start: usize, end: usize };

const LayoutKey = struct { revision: u64, width: f32, font: f32, fonts: u32 };

field: text_edit.Field,
read_only: bool = false,
focused: bool = false,
dragging: bool = false,
/// Last insertion did not fit the byte cap and was not applied.
refused: bool = false,
/// Bumped whenever the text changes; owners compare it to track saves.
revision: u64 = 0,
scroll_y: f32 = 0.0,
/// Scroll the caret into view on the next layout (keys and typing only).
reveal_caret: bool = false,
menu: ?palette.draw.Vec2 = null,
/// The press that closed the menu; its release belongs to it too.
menu_press: bool = false,
lines: std.ArrayListUnmanaged(Line) = .empty,
layout_key: ?LayoutKey = null,

pub fn init(max_bytes: usize) Self {
    return .{ .field = .{ .multiline = true, .max_bytes = max_bytes } };
}

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    const max_bytes = self.field.max_bytes;
    self.field.deinit(allocator);
    self.lines.deinit(allocator);
    self.* = init(max_bytes);
}

pub fn value(self: *const Self) []const u8 {
    return self.field.value();
}

/// Replaces the text byte for byte. A reload of the same text keeps the
/// caret, selection and scroll; on error the old text stays.
pub fn load(self: *Self, allocator: std.mem.Allocator, bytes: []const u8) !void {
    self.refused = false;
    if (std.mem.eql(u8, self.value(), bytes)) return;
    try self.field.text.ensureTotalCapacity(allocator, bytes.len);
    self.field.clear();
    self.field.text.appendSliceAssumeCapacity(bytes);
    self.revision +%= 1;
    self.scroll_y = 0.0;
}

pub fn blur(self: *Self) void {
    self.focused = false;
    self.dragging = false;
    self.menu = null;
}

/// Inserts over the selection. Line endings become \n and control characters
/// other than tabs are dropped, as in every text field. Text that does not
/// fit is refused whole (`refused`), leaving the selection alone.
pub fn insert(self: *Self, allocator: std.mem.Allocator, bytes: []const u8) !bool {
    if (self.read_only) return false;
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(allocator);
    for (bytes, 0..) |byte, index| {
        if (byte == '\r') {
            if (index + 1 == bytes.len or bytes[index + 1] != '\n') try clean.append(allocator, '\n');
        } else if (byte >= 0x20 and byte != 0x7f or byte == '\n' or byte == '\t') {
            try clean.append(allocator, byte);
        }
    }
    if (clean.items.len == 0) return false;
    const selected = self.field.selectedText().len;
    if (self.value().len - selected + clean.items.len > self.field.max_bytes) {
        self.refused = true;
        return false;
    }
    try self.field.text.ensureUnusedCapacity(allocator, clean.items.len);
    _ = self.field.deleteSelection();
    self.field.text.insertSliceAssumeCapacity(self.field.cursor, clean.items);
    self.field.cursor += clean.items.len;
    self.edited();
    return true;
}

fn edited(self: *Self) void {
    self.revision +%= 1;
    self.refused = false;
    self.reveal_caret = true;
}

// ---- layout ----------------------------------------------------------------------------

fn scale() f32 {
    return theme.displayScaleFactor();
}

/// Wrapped lines of the whole text for `box`; cached until the text, width,
/// scale or fonts change. Also clamps the scroll offset.
pub fn layout(self: *Self, allocator: std.mem.Allocator, box: palette.Rect) []const Line {
    const s = scale();
    const width = @max(box.w - PAD_X * 2.0 * s, 20.0 * s);
    const key: LayoutKey = .{ .revision = self.revision, .width = width, .font = FONT * s, .fonts = text_measure.fontGeneration() };
    if (self.layout_key == null or !std.meta.eql(self.layout_key.?, key)) {
        self.layout_key = null;
        if (self.wrapAll(allocator, width, key.font)) |_| {
            self.layout_key = key;
        } else |err| log.err("could not lay out {d} bytes: {s}", .{ self.value().len, @errorName(err) });
    }
    if (self.reveal_caret) {
        self.reveal_caret = false;
        const top = @as(f32, @floatFromInt(self.lineOf(self.field.cursor))) * LINE_H * s;
        const view = @max(box.h - PAD_Y * 2.0 * s, LINE_H * s);
        self.scroll_y = std.math.clamp(self.scroll_y, top + LINE_H * s - view, top);
    }
    self.scroll_y = std.math.clamp(self.scroll_y, 0.0, self.maxScroll(box));
    return self.lines.items;
}

fn maxScroll(self: *const Self, box: palette.Rect) f32 {
    const s = scale();
    return @max(@as(f32, @floatFromInt(self.lines.items.len)) * LINE_H * s + PAD_Y * 2.0 * s - box.h, 0.0);
}

fn wrapAll(self: *Self, allocator: std.mem.Allocator, width: f32, font: f32) !void {
    self.lines.clearRetainingCapacity();
    const text = self.value();
    var advances: std.ArrayList(f32) = .empty;
    defer advances.deinit(allocator);
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        const logical = text[start..end];
        try advances.resize(allocator, logical.len);
        text_measure.textGlyphAdvances(ROLE, logical, font, advances.items);
        var line_start: usize = 0;
        var line_w: f32 = 0.0;
        // Start of the word being placed, and the line width up to it.
        var word: usize = 0;
        var word_w: f32 = 0.0;
        var index: usize = 0;
        while (index < logical.len) {
            const next = text_edit.nextBoundary(logical, index);
            const w = advances.items[index];
            const space = logical[index] == ' ' or logical[index] == '\t';
            // Spaces may hang past the edge; they never start a line alone.
            if (line_w + w > width and !space and index > line_start) {
                const at = if (word > line_start) word else index;
                try self.lines.append(allocator, .{ .start = start + line_start, .end = start + at });
                line_w = if (word > line_start) line_w - word_w else 0.0;
                line_start = at;
                word = at;
                word_w = 0.0;
            }
            line_w += w;
            index = next;
            if (space) {
                word = next;
                word_w = line_w;
            }
        }
        try self.lines.append(allocator, .{ .start = start + line_start, .end = end });
        if (end == text.len) return;
        start = end + 1;
    }
}

/// The drawn line holding `offset`; at a soft wrap that is the later line.
fn lineOf(self: *const Self, offset: usize) usize {
    var low: usize = 0;
    var high = self.lines.items.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (self.lines.items[mid].start <= offset) low = mid + 1 else high = mid;
    }
    return low -| 1;
}

fn offsetAt(self: *Self, allocator: std.mem.Allocator, box: palette.Rect, x: f32, y: f32) usize {
    const s = scale();
    const lines = self.layout(allocator, box);
    if (lines.len == 0) return 0;
    const row = @floor((y - box.y - PAD_Y * s + self.scroll_y) / (LINE_H * s));
    const index: usize = if (row <= 0.0) 0 else @min(@as(usize, @intFromFloat(row)), lines.len - 1);
    return self.offsetOnLine(index, x - box.x - PAD_X * s);
}

fn offsetOnLine(self: *const Self, index: usize, x: f32) usize {
    const line = self.lines.items[index];
    const text = self.value()[line.start..line.end];
    return line.start + text_edit.offsetAtX(text, x, FONT * scale(), measure);
}

fn measure(font: f32, text: []const u8, end: usize) f32 {
    return text_measure.textPrefixWidth(ROLE, text, font, end);
}

// ---- input -----------------------------------------------------------------------------

/// Primary press in the box: caret, word (double) or line (triple) selection.
pub fn press(self: *Self, allocator: std.mem.Allocator, box: palette.Rect, x: f32, y: f32, clicks: u8) void {
    self.focused = true;
    const offset = self.offsetAt(allocator, box, x, y);
    if (clicks >= 3) {
        self.field.selectLineAt(offset);
    } else if (clicks == 2) {
        self.field.selectWordAt(offset);
    } else {
        self.field.moveTo(offset, false);
        self.field.anchor = offset;
        self.dragging = true;
    }
}

/// Extends a drag selection; past the top or bottom edge the text scrolls along.
pub fn dragTo(self: *Self, allocator: std.mem.Allocator, box: palette.Rect, x: f32, y: f32) bool {
    if (!self.dragging) return false;
    const limit = 24.0 * scale();
    if (y < box.y) self.scroll_y -= @min(box.y - y, limit) else if (y > box.y + box.h) self.scroll_y += @min(y - box.y - box.h, limit);
    self.field.moveTo(self.offsetAt(allocator, box, x, std.math.clamp(y, box.y, box.y + box.h)), true);
    return true;
}

pub fn endDrag(self: *Self) bool {
    if (!self.dragging) return false;
    self.dragging = false;
    return true;
}

pub fn scrollBy(self: *Self, delta: f32) void {
    self.scroll_y = @max(self.scroll_y + delta, 0.0);
}

pub fn openMenu(self: *Self, x: f32, y: f32) void {
    self.focused = true;
    self.menu = .{ .x = x, .y = y };
}

/// While the right-click menu is open it takes every press.
pub fn handleMenuPointer(self: *Self, state: *runtime.AppState, box: palette.Rect, x: f32, y: f32, button: u8, down: bool) bool {
    if (self.menu_press and !down) {
        self.menu_press = false;
        return true;
    }
    const origin = self.menu orelse return false;
    // The release of the right-click that opened it goes to its captor.
    if (!down) return false;
    const rows = menuLayout(box, origin);
    self.menu = null;
    self.menu_press = true;
    if (button == 1) {
        if (contains(rows.rows[0], x, y)) self.copy(state) else if (contains(rows.rows[1], x, y)) self.field.selectAll();
    }
    state.markDirty();
    return true;
}

fn copy(self: *const Self, state: *runtime.AppState) void {
    const selected = self.field.selectedText();
    if (selected.len > 0 and !state.setClipboardText(selected)) state.setSidebarNotice("Failed to copy selection.");
}

/// Keys of the focused view, except Escape (menu, then selection here; the
/// owner handles the rest), Tab and Save, which belong to the owner.
pub fn handleKey(self: *Self, state: *runtime.AppState, box: palette.Rect, event: *const palette.event.KeyEvent) bool {
    const allocator = state.allocator;
    defer state.markDirty();
    if (event.key == .escape) {
        if (self.menu != null) {
            self.menu = null;
            return true;
        }
        if (self.read_only and self.field.selection() != null) {
            self.field.anchor = null;
            return true;
        }
        return false;
    }
    if (event.mod.primary()) switch (event.key) {
        .c => {
            self.copy(state);
            return true;
        },
        .x => {
            if (!self.read_only and self.field.selection() != null) {
                self.copy(state);
                if (self.field.deleteSelection()) self.edited();
            }
            return true;
        },
        .v => {
            if (self.read_only) return true;
            const pasted = state.readClipboardTextForPaste() orelse return true;
            defer allocator.free(pasted);
            _ = self.insert(allocator, pasted) catch |err| log.err("paste failed: {s}", .{@errorName(err)});
            return true;
        },
        else => {},
    };
    const line_h = LINE_H * scale();
    const page = @max(box.h - PAD_Y * 2.0 * scale() - line_h, line_h);
    switch (event.key) {
        .up, .down, .pageup, .pagedown => {
            if (event.mod.primary() or event.mod.alt) return false;
            const down = event.key == .down or event.key == .pagedown;
            const paging = event.key == .pageup or event.key == .pagedown;
            if (self.read_only and !event.mod.shift) {
                const step = if (paging) page else line_h * 3.0;
                self.scrollBy(if (down) step else -step);
                return true;
            }
            self.moveVertical(allocator, box, if (paging) @max(@as(usize, @intFromFloat(page / line_h)), 1) else 1, down, event.mod.shift);
            return true;
        },
        .home, .end => if (self.read_only and !event.mod.shift) {
            self.scroll_y = if (event.key == .home) 0.0 else self.maxScroll(box);
            return true;
        },
        .@"return", .kp_enter => {
            _ = self.insert(allocator, "\n") catch |err| log.err("newline failed: {s}", .{@errorName(err)});
            return true;
        },
        .backspace, .delete => if (self.read_only) return true,
        else => {},
    }
    const result = self.field.handleKey(allocator, event.key, event.mod) catch return true;
    switch (result) {
        .changed => self.edited(),
        .moved => self.reveal_caret = event.key != .a,
        .submit, .cancel => {},
        .unhandled => return !(event.mod.primary() or event.mod.alt),
    }
    return true;
}

fn moveVertical(self: *Self, allocator: std.mem.Allocator, box: palette.Rect, rows: usize, down: bool, extend: bool) void {
    const lines = self.layout(allocator, box);
    if (lines.len == 0) return;
    const current = self.lineOf(self.field.cursor);
    const target = if (down) @min(current + rows, lines.len - 1) else current -| rows;
    const line = lines[current];
    const x = measure(FONT * scale(), self.value()[line.start..line.end], self.field.cursor - line.start);
    self.field.moveTo(if (target == current) (if (down) line.end else line.start) else self.offsetOnLine(target, x), extend);
    self.reveal_caret = true;
}

/// I-beam over an editable box, or over drawn text when read-only; pointer
/// over the open menu.
pub fn cursorAt(self: *Self, allocator: std.mem.Allocator, box: palette.Rect, x: f32, y: f32) ?palette.platform.CursorShape {
    if (self.menu) |origin| if (contains(menuLayout(box, origin).menu, x, y)) return .pointer;
    if (self.dragging) return .text;
    if (!contains(box, x, y)) return null;
    if (!self.read_only) return .text;
    const s = scale();
    const lines = self.layout(allocator, box);
    const row = @floor((y - box.y - PAD_Y * s + self.scroll_y) / (LINE_H * s));
    if (row < 0.0 or row >= @as(f32, @floatFromInt(lines.len))) return .default;
    const line = lines[@intFromFloat(row)];
    const w = text_measure.textWidth(ROLE, FONT * s, self.value()[line.start..line.end]);
    return if (w > 0.0 and x >= box.x + PAD_X * s and x <= box.x + PAD_X * s + w) .text else .default;
}

// ---- drawing ---------------------------------------------------------------------------

pub fn render(self: *Self, state: *runtime.AppState, box: palette.Rect) void {
    const s = scale();
    const chrome = theme.companionChrome();
    const text = self.value();
    const lines = self.layout(state.allocator, box);
    draw.panel(state, box, chrome.surface_deep, if (self.focused) chrome.accent else chrome.border, 8.0 * s, box);
    const inset = @max(@round(s), 1.0);
    const clip: palette.Rect = .{ .x = box.x + inset, .y = box.y + inset, .w = @max(box.w - inset * 2.0, 0.0), .h = @max(box.h - inset * 2.0, 0.0) };
    const font = FONT * s;
    const line_h = LINE_H * s;
    const x0 = box.x + PAD_X * s;
    const selection = self.field.selection();
    const caret_line = self.lineOf(self.field.cursor);
    const first: usize = @intFromFloat(@max(@floor((self.scroll_y - PAD_Y * s) / line_h), 0.0));
    for (lines[@min(first, lines.len)..], first..) |line, index| {
        const y = box.y + PAD_Y * s - self.scroll_y + @as(f32, @floatFromInt(index)) * line_h;
        if (y > box.y + box.h) break;
        const shown = text[line.start..line.end];
        if (selection) |range| {
            // A selected newline shows as a sliver after the line.
            const newline = line.end < text.len and text[line.end] == '\n' and range.start <= line.end and range.end > line.end;
            const a = std.math.clamp(range.start, line.start, line.end);
            const b = std.math.clamp(range.end, line.start, line.end);
            if (b > a or newline) {
                const sx = x0 + measure(font, shown, a - line.start);
                const ex = x0 + measure(font, shown, b - line.start) + if (newline) 3.0 * s else 0.0;
                draw.fillRect(state, .{ .x = sx, .y = y, .w = ex - sx, .h = line_h }, chrome.selection, clip);
            }
        }
        draw.drawText(state, .{ .x = x0, .y = y, .w = box.w - PAD_X * 2.0 * s, .h = line_h }, shown, chrome.text, font, ROLE, clip);
        if (self.focused and !self.read_only and index == caret_line) {
            const cx = x0 + measure(font, shown, self.field.cursor - line.start);
            draw.fillRect(state, .{ .x = @round(cx), .y = y + s, .w = @max(@round(s), 1.0), .h = line_h - 2.0 * s }, chrome.text, clip);
        }
    }
    const max_scroll = self.maxScroll(box);
    if (max_scroll > 0.0) {
        const track = box.h - 8.0 * s;
        const thumb = @max(track * box.h / (box.h + max_scroll), 20.0 * s);
        draw.fillRect(state, .{ .x = box.x + box.w - 5.0 * s, .y = box.y + 4.0 * s + (track - thumb) * self.scroll_y / max_scroll, .w = 3.0 * s, .h = thumb }, theme.withAlpha(chrome.text, 60), clip);
    }
}

/// Draw after everything else in the tab: the menu sits on top.
pub fn renderMenu(self: *const Self, state: *runtime.AppState, box: palette.Rect) void {
    const origin = self.menu orelse return;
    const rows = menuLayout(box, origin);
    const area = context_menu.queuePanel(state, rows.menu);
    for (MENU_ROWS, rows.rows, 0..) |label, rect, index| {
        const enabled = index != 0 or self.field.selection() != null;
        const hovered = enabled and contains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
        if (hovered) context_menu.queueRowHighlight(state, rect);
        context_menu.queueLabel(state, rect, label, context_menu.labelColor(enabled, hovered), 0.0, 0.0, area);
    }
}

const MenuLayout = struct { menu: palette.Rect, rows: [MENU_ROWS.len]palette.Rect };

fn menuLayout(box: palette.Rect, origin: palette.draw.Vec2) MenuLayout {
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const w = theme.scaledUi(150.0);
    const h = pad * 2.0 + row_h * @as(f32, @floatFromInt(MENU_ROWS.len));
    const x = std.math.clamp(origin.x, box.x, @max(box.x + box.w - w, box.x));
    const y = std.math.clamp(origin.y, box.y, @max(box.y + box.h - h, box.y));
    var out: MenuLayout = .{ .menu = .{ .x = x, .y = y, .w = w, .h = h }, .rows = undefined };
    for (&out.rows, 0..) |*row, index| row.* = .{ .x = x + pad, .y = y + pad + row_h * @as(f32, @floatFromInt(index)), .w = w - pad * 2.0, .h = row_h };
    return out;
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;
const test_box: palette.Rect = .{ .x = 10, .y = 20, .w = 300, .h = 200 };

test "text editor loads verbatim and lays out every line" {
    theme.applyTheme(1.0);
    var editor = init(64 * 1024);
    defer editor.deinit(testing.allocator);
    try editor.load(testing.allocator, "\tindent\r\nnext\x01\n");
    try testing.expectEqualStrings("\tindent\r\nnext\x01\n", editor.value());

    // 5000 short lines, then one long logical line: nothing is dropped, and
    // consecutive ranges cover the text apart from its newlines.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..5000) |_| try text.appendSlice(testing.allocator, "é\n");
    for (0..4000) |_| try text.appendSlice(testing.allocator, "word ");
    try editor.load(testing.allocator, text.items);
    const lines = editor.layout(testing.allocator, test_box);
    try testing.expect(lines.len > 5300);
    var expected: usize = 0;
    for (lines) |line| {
        if (line.start != expected) {
            try testing.expectEqual(expected + 1, line.start);
            try testing.expectEqual(@as(u8, '\n'), text.items[expected]);
        }
        expected = line.end;
    }
    try testing.expectEqual(text.items.len, expected);
}

test "text editor refuses an insertion past the cap instead of clipping it" {
    var editor = init(8);
    defer editor.deinit(testing.allocator);
    try editor.load(testing.allocator, "abcdef");
    editor.field.selectAll();
    try testing.expect(!try editor.insert(testing.allocator, "123456789"));
    try testing.expect(editor.refused);
    try testing.expectEqualStrings("abcdef", editor.value());
    try testing.expect(try editor.insert(testing.allocator, "\t2345€"));
    try testing.expect(!editor.refused);
    try testing.expectEqualStrings("\t2345€", editor.value());
}

test "text editor caret stays in view and clicks map to the drawn line" {
    theme.applyTheme(1.0);
    var editor = init(64 * 1024);
    defer editor.deinit(testing.allocator);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..2000) |index| try text.print(testing.allocator, "line {d}\n", .{index});
    try editor.load(testing.allocator, text.items);
    editor.field.moveTo(text.items.len, false);
    editor.reveal_caret = true;
    _ = editor.layout(testing.allocator, test_box);
    try testing.expect(editor.scroll_y > 1500.0 * LINE_H);
    editor.press(testing.allocator, test_box, test_box.x + PAD_X, test_box.y + 40.0, 3);
    try testing.expect(std.mem.startsWith(u8, editor.field.selectedText(), "line 19"));
    editor.scrollBy(1.0e9);
    _ = editor.layout(testing.allocator, test_box);
    try testing.expectEqual(editor.maxScroll(test_box), editor.scroll_y);
}
