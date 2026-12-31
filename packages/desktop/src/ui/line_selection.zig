//! Selectable content text for surfaces that draw single-line labels (the
//! Needs-you list, companion transcript cards): drag, double-click word,
//! triple-click line, primary+C, primary+A once the text was clicked,
//! right-click Copy / Select all, Escape to clear. Each drawn line is recorded
//! with its position during the draw pass, so hit-testing, the highlight and
//! copy read one layout. One instance per surface; each line is its own block.

const Self = @This();

const std = @import("std");
const palette = @import("palette");

const context_menu = @import("context_menu.zig");
const runtime = @import("runtime.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

pub const MAX_LINES: usize = 128;
pub const MAX_LINE_BYTES: usize = 320;
/// The face most labels draw in; a line in another one says so (`recordRoleLine`).
const ROLE: palette.FontRole = .ui;
const MENU_ROWS = [_][]const u8{ "Copy", "Select all" };

pub const Line = struct {
    block: u32,
    x: f32,
    y: f32,
    h: f32,
    font: f32,
    /// Measured in the face it is drawn in, so highlights line up.
    role: palette.FontRole = ROLE,
    clip: palette.Rect,
    len: usize,
    bytes: [MAX_LINE_BYTES]u8,

    pub fn value(self: *const Line) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Where glyphs are drawn (the I-beam region), clipped.
    pub fn box(self: *const Line) palette.Rect {
        const w = text_measure.textWidth(self.role, self.font, self.value());
        return intersect(.{ .x = self.x, .y = self.y, .w = w + self.font * 0.35, .h = self.h }, self.clip);
    }
};

const Point = struct { block: u32, offset: usize };
const Range = struct { start_line: usize, start: usize, end_line: usize, end: usize };

lines: [MAX_LINES]Line = undefined,
line_count: usize = 0,
prev_blocks: [MAX_LINES]u32 = undefined,
prev_block_count: usize = 0,
anchor: ?Point = null,
focus: ?Point = null,
dragging: bool = false,
surface_clicked: bool = false,
menu: ?palette.draw.Vec2 = null,
/// Area the right-click menu stays inside.
bounds: palette.Rect = .{},

/// Starts a draw pass; last frame's lines are dropped, the selection stays.
pub fn beginFrame(self: *Self, bounds: palette.Rect) void {
    self.prev_block_count = self.line_count;
    for (self.lines[0..self.line_count], 0..) |*line, index| self.prev_blocks[index] = line.block;
    self.line_count = 0;
    self.bounds = bounds;
}

pub fn reset(self: *Self) void {
    self.anchor = null;
    self.focus = null;
    self.dragging = false;
    self.surface_clicked = false;
    self.menu = null;
    self.line_count = 0;
    self.prev_block_count = 0;
}

/// A running drag or the open menu owns the pointer wherever it is.
pub fn ownsPointer(self: *const Self) bool {
    return self.dragging or self.menu != null;
}

pub fn hasSelection(self: *const Self) bool {
    return self.range() != null;
}

/// Records one drawn line and paints its highlight; call right before
/// queuing the line's text. `block` must be stable across frames.
pub fn recordLine(self: *Self, state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, font: f32, clip: palette.Rect) void {
    self.recordRoleLine(state, block, rect, value, font, ROLE, clip);
}

pub fn recordRoleLine(self: *Self, state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, font: f32, role: palette.FontRole, clip: palette.Rect) void {
    if (self.line_count >= MAX_LINES) return;
    var len = @min(value.len, MAX_LINE_BYTES);
    while (len > 0 and len < value.len and value[len] & 0xC0 == 0x80) len -= 1;
    const entry = &self.lines[self.line_count];
    entry.* = .{ .block = block, .x = rect.x, .y = rect.y, .h = rect.h, .font = font, .role = role, .clip = intersect(rect, clip), .len = len, .bytes = undefined };
    @memcpy(entry.bytes[0..len], value[0..len]);
    self.line_count += 1;
    self.drawHighlight(state, self.line_count - 1);
}

/// Pointer buttons. False when the press missed every line (callers then
/// route it to controls or let it fall through).
pub fn handleMouseButton(self: *Self, state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (self.menu) |origin| {
        if (!down) return true;
        const layout = self.menuLayout(origin);
        self.menu = null;
        if (button == 1 and contains(layout.menu, x, y)) {
            if (contains(layout.rows[0], x, y)) self.copySelection(state) else if (contains(layout.rows[1], x, y)) self.selectAll(state);
        }
        state.markDirty();
        return true;
    }
    switch (button) {
        1 => {
            if (!down) {
                if (!self.dragging) return false;
                self.dragging = false;
                if (self.pointNear(x, y)) |point| self.focus = point;
                state.markDirty();
                return true;
            }
            const index = self.lineAt(x, y) orelse {
                self.surface_clicked = false;
                if (self.range() != null) {
                    self.anchor = null;
                    self.focus = null;
                    state.markDirty();
                }
                return false;
            };
            self.surface_clicked = true;
            self.begin(index, x, clicks);
            state.markDirty();
            return true;
        },
        3 => {
            if (!down or self.lineAt(x, y) == null) return false;
            self.menu = .{ .x = x, .y = y };
            state.markDirty();
            return true;
        },
        else => return false,
    }
}

/// Extends a drag selection to (x, y); the caller scrolls its surface.
pub fn dragTo(self: *Self, state: *runtime.AppState, x: f32, y: f32) bool {
    if (!self.dragging) return false;
    if (self.pointNear(x, y)) |point| self.focus = point;
    state.markDirty();
    return true;
}

/// Selects a whole drawn line from the keyboard, so primary+C copies it.
pub fn selectBlock(self: *Self, state: *runtime.AppState, block: u32) bool {
    const index = self.lineIndexFor(block) orelse return false;
    self.anchor = .{ .block = block, .offset = 0 };
    self.focus = .{ .block = block, .offset = self.lines[index].len };
    state.markDirty();
    return true;
}

/// Copy / select-all / Escape (menu, then selection). True when consumed.
pub fn handleKey(self: *Self, state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (event.mod.primary()) {
        if (event.key == .c and self.range() != null) {
            self.copySelection(state);
            return true;
        }
        if (event.key == .a and self.surface_clicked and self.line_count > 0) {
            self.selectAll(state);
            return true;
        }
        return false;
    }
    if (event.key != .escape) return false;
    if (self.menu != null) {
        self.menu = null;
    } else if (self.range() != null) {
        self.anchor = null;
        self.focus = null;
    } else return false;
    state.markDirty();
    return true;
}

/// Pointer over the open menu, I-beam over text (and for the whole drag).
pub fn systemCursorAt(self: *const Self, x: f32, y: f32) ?palette.platform.CursorShape {
    if (self.menu) |origin| {
        const layout = self.menuLayout(origin);
        if (contains(layout.menu, x, y)) return if (contains(layout.rows[0], x, y) and self.range() == null) .default else .pointer;
    }
    if (self.dragging or self.lineAt(x, y) != null) return .text;
    return null;
}

pub fn drawMenu(self: *const Self, state: *runtime.AppState) void {
    const origin = self.menu orelse return;
    const layout = self.menuLayout(origin);
    const panel = context_menu.queuePanel(state, layout.menu);
    const selected = self.range() != null;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    for (MENU_ROWS, layout.rows, 0..) |label, rect, index| {
        const enabled = index != 0 or selected;
        const hovered = enabled and contains(rect, mx, my);
        if (hovered) context_menu.queueRowHighlight(state, rect);
        context_menu.queueLabel(state, rect, label, context_menu.labelColor(enabled, hovered), 0.0, 0.0, panel);
    }
}

pub fn lineAt(self: *const Self, x: f32, y: f32) ?usize {
    for (self.lines[0..self.line_count], 0..) |*line, index| if (contains(line.box(), x, y)) return index;
    return null;
}

/// Selected text, lines joined with newlines; null without a selection.
pub fn selectedTextAlloc(self: *const Self, allocator: std.mem.Allocator) !?[]u8 {
    const selected = self.range() orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index = selected.start_line;
    while (index <= selected.end_line) : (index += 1) {
        const line = &self.lines[index];
        const from = if (index == selected.start_line) selected.start else 0;
        const to = if (index == selected.end_line) selected.end else line.len;
        if (index > selected.start_line) try out.append(allocator, '\n');
        if (to > from) try out.appendSlice(allocator, line.value()[from..to]);
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

// ---- helpers ------------------------------------------------------------------

fn lineIndexFor(self: *const Self, block: u32) ?usize {
    for (self.lines[0..self.line_count], 0..) |*line, index| if (line.block == block) return index;
    return null;
}

fn range(self: *const Self) ?Range {
    const a_point = self.anchor orelse return null;
    const f_point = self.focus orelse return null;
    const a = self.lineIndexFor(a_point.block) orelse return null;
    const f = self.lineIndexFor(f_point.block) orelse return null;
    const a_off = @min(a_point.offset, self.lines[a].len);
    const f_off = @min(f_point.offset, self.lines[f].len);
    if (a == f and a_off == f_off) return null;
    if (a < f or (a == f and a_off < f_off)) return .{ .start_line = a, .start = a_off, .end_line = f, .end = f_off };
    return .{ .start_line = f, .start = f_off, .end_line = a, .end = a_off };
}

fn byteAtX(line: *const Line, x: f32) usize {
    const value = line.value();
    if (x <= line.x) return 0;
    var previous_boundary: usize = 0;
    var previous_w: f32 = 0.0;
    var index: usize = 0;
    while (index < value.len) {
        const step = std.unicode.utf8ByteSequenceLength(value[index]) catch 1;
        index = @min(index + step, value.len);
        const w = text_measure.textPrefixWidth(line.role, value, line.font, index);
        if (line.x + (previous_w + w) * 0.5 >= x) return previous_boundary;
        previous_boundary = index;
        previous_w = w;
    }
    return value.len;
}

/// Caret under the pointer, clamped to the nearest visible line while
/// dragging; above a line selects from its start, below to its end.
fn pointNear(self: *const Self, x: f32, y: f32) ?Point {
    var best: ?usize = null;
    var best_distance: f32 = std.math.inf(f32);
    for (self.lines[0..self.line_count], 0..) |*line, index| {
        if (line.clip.h <= 0.0 or line.clip.w <= 0.0) continue;
        const top = line.clip.y;
        const bottom = line.clip.y + line.clip.h;
        const distance = if (y < top) top - y else if (y >= bottom) y - bottom else 0.0;
        if (distance < best_distance) {
            best_distance = distance;
            best = index;
        }
    }
    const index = best orelse return null;
    const line = &self.lines[index];
    const offset = if (best_distance > 0.0 and y < line.clip.y) 0 else if (best_distance > 0.0) line.len else byteAtX(line, x);
    return .{ .block = line.block, .offset = offset };
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte >= 0x80;
}

fn begin(self: *Self, index: usize, x: f32, clicks: u8) void {
    const line = &self.lines[index];
    const offset = byteAtX(line, x);
    if (clicks >= 3) {
        self.anchor = .{ .block = line.block, .offset = 0 };
        self.focus = .{ .block = line.block, .offset = line.len };
        self.dragging = false;
    } else if (clicks == 2) {
        const value = line.value();
        var start = @min(offset, value.len);
        var end = start;
        while (start > 0 and isWordByte(value[start - 1])) start -= 1;
        while (end < value.len and isWordByte(value[end])) end += 1;
        self.anchor = .{ .block = line.block, .offset = start };
        self.focus = .{ .block = line.block, .offset = end };
        self.dragging = false;
    } else {
        self.anchor = .{ .block = line.block, .offset = offset };
        self.focus = self.anchor;
        self.dragging = true;
    }
}

fn selectAll(self: *Self, state: *runtime.AppState) void {
    if (self.line_count == 0) return;
    const last = &self.lines[self.line_count - 1];
    self.anchor = .{ .block = self.lines[0].block, .offset = 0 };
    self.focus = .{ .block = last.block, .offset = last.len };
    self.dragging = false;
    state.markDirty();
}

fn copySelection(self: *const Self, state: *runtime.AppState) void {
    const copied = (self.selectedTextAlloc(state.allocator) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    }) orelse return;
    defer state.allocator.free(copied);
    state.setSidebarNotice(if (state.setClipboardText(copied)) "Copied selection." else "Failed to copy selection.");
    state.markDirty();
}

fn prevIndexFor(self: *const Self, block: u32) ?usize {
    for (self.prev_blocks[0..self.prev_block_count], 0..) |entry_block, index| if (entry_block == block) return index;
    return null;
}

fn drawHighlight(self: *const Self, state: *runtime.AppState, index: usize) void {
    const line = &self.lines[index];
    var from: usize = 0;
    var to: usize = 0;
    var extends_past = false;
    if (self.range()) |selected| {
        if (index < selected.start_line or index > selected.end_line) return;
        from = if (index == selected.start_line) selected.start else 0;
        to = if (index == selected.end_line) selected.end else line.len;
        extends_past = index < selected.end_line;
    } else {
        const a_point = self.anchor orelse return;
        const f_point = self.focus orelse return;
        const a_pos = self.prevIndexFor(a_point.block) orelse return;
        const f_pos = self.prevIndexFor(f_point.block) orelse return;
        const cur_pos = self.prevIndexFor(line.block) orelse return;
        if (a_pos == f_pos and a_point.offset == f_point.offset) return;
        const forward = a_pos < f_pos or (a_pos == f_pos and a_point.offset < f_point.offset);
        const start_pos = if (forward) a_pos else f_pos;
        const end_pos = if (forward) f_pos else a_pos;
        const start_off = if (forward) a_point.offset else f_point.offset;
        const end_off = if (forward) f_point.offset else a_point.offset;
        if (cur_pos < start_pos or cur_pos > end_pos) return;
        from = @min(if (cur_pos == start_pos) start_off else 0, line.len);
        to = @min(if (cur_pos == end_pos) end_off else line.len, line.len);
        extends_past = cur_pos < end_pos;
    }
    const x0 = line.x + text_measure.textPrefixWidth(line.role, line.value(), line.font, from);
    var x1 = line.x + text_measure.textPrefixWidth(line.role, line.value(), line.font, to);
    if (extends_past) x1 += line.font * 0.35;
    if (x1 <= x0) return;
    const tint = theme.withAlpha(theme.selection(), 90);
    state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = x0, .y = line.y, .w = x1 - x0, .h = line.h }, .{ .r = tint[0], .g = tint[1], .b = tint[2], .a = tint[3] }, theme.scaledUi(2.0), line.clip) catch {};
}

const MenuLayout = struct { menu: palette.Rect, rows: [MENU_ROWS.len]palette.Rect };

fn menuLayout(self: *const Self, origin: palette.draw.Vec2) MenuLayout {
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const w = theme.scaledUi(150.0);
    const h = pad * 2.0 + row_h * @as(f32, @floatFromInt(MENU_ROWS.len));
    const b = self.bounds;
    const x = theme.clampf(origin.x, b.x, @max(b.x + b.w - w, b.x));
    const y = theme.clampf(origin.y, b.y, @max(b.y + b.h - h, b.y));
    var layout: MenuLayout = .{ .menu = .{ .x = x, .y = y, .w = w, .h = h }, .rows = undefined };
    for (&layout.rows, 0..) |*row, index| row.* = .{ .x = x + pad, .y = y + pad + row_h * @as(f32, @floatFromInt(index)), .w = w - pad * 2.0, .h = row_h };
    return layout;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

test "line selection: triple-click a line, select all across lines" {
    var selection: Self = .{};
    const entries = [_][]const u8{ "Fix CI flake", "Run mise run headless-test" };
    for (entries, 0..) |value, index| {
        const entry = &selection.lines[index];
        entry.* = .{ .block = @intCast(index + 1), .x = 0.0, .y = @as(f32, @floatFromInt(index)) * 20.0, .h = 18.0, .font = 13.0, .clip = .{ .x = 0, .y = 0, .w = 800, .h = 600 }, .len = value.len, .bytes = undefined };
        @memcpy(entry.bytes[0..value.len], value);
    }
    selection.line_count = entries.len;
    selection.begin(1, 0.0, 3);
    const line = (try selection.selectedTextAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("Run mise run headless-test", line);
    selection.anchor = .{ .block = 1, .offset = 4 };
    selection.focus = .{ .block = 2, .offset = 3 };
    const both = (try selection.selectedTextAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(both);
    try std.testing.expectEqualStrings("CI flake\nRun", both);
}
