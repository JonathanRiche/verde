//! R8 message reactions in the chat transcript: the chip strip under a
//! message (emoji, count, mine, companion reactor avatars), the "add
//! reaction" button, and the emoji picker popover.
//!
//! Chips and the add button join the chat's F6 keyboard chain
//! (`companion_chat_bits`); a click on a chip toggles the user's own
//! reaction, the add button opens the picker. The picker owns the keys
//! while open: Left/Right/Tab move, Enter/Space pick, Escape closes.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const companion_ui = @import("companion.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const composer_mentions = @import("../state/composer_mentions.zig");
const message_reactions = @import("../state/message_reactions.zig");
const companion_roster = @import("../state/companion_roster.zig");

/// Strip height under a message that has reactions (CSS px, gap included).
pub const STRIP_H_CSS: f32 = 34.0;
const CHIP_H_CSS: f32 = 26.0;
const CHIP_FONT_CSS: f32 = 13.0;
const CHIP_PAD_CSS: f32 = 8.0;
const CHIP_AVATAR_CSS: f32 = 16.0;
const CHIP_AVATAR_GAP_CSS: f32 = 4.0;

/// Horizontal layout of one reaction chip, relative to its left edge.
/// `unit` is one CSS pixel at the current UI scale.
const ChipLayout = struct {
    width: f32,
    /// x offset and size of the avatar square, when the chip shows one.
    avatar: ?struct { x: f32, w: f32 },
    label_x: f32,
};

fn chipLayout(label_w: f32, has_avatar: bool, unit: f32) ChipLayout {
    const pad = CHIP_PAD_CSS * unit;
    if (!has_avatar) return .{ .width = pad + label_w + pad, .avatar = null, .label_x = pad };
    const avatar = CHIP_AVATAR_CSS * unit;
    const label_x = pad + avatar + CHIP_AVATAR_GAP_CSS * unit;
    return .{ .width = label_x + label_w + pad, .avatar = .{ .x = pad, .w = avatar }, .label_x = label_x };
}

/// The emoji, plus the count only when more than one reacted (as on mobile).
fn chipLabel(arena: std.mem.Allocator, emoji: []const u8, count: u32) []const u8 {
    if (count <= 1) return emoji;
    return std.fmt.allocPrint(arena, "{s} {d}", .{ emoji, count }) catch emoji;
}

/// Roster index of the reaction's first companion reactor that has an avatar.
fn firstCompanionReactor(state: *runtime.AppState, reaction: anytype) ?usize {
    for (reaction.reactors[0..reaction.reactor_count]) |*reactor| {
        if (state.companion_roster.indexForId(reactor.companion_id.slice())) |index| return index;
    }
    return null;
}
const MAX_SLOTS: usize = 128;
pub const PICKER_Z: i32 = 190;

/// What a chip or add button acts on.
const Slot = struct {
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    message_id: companion_roster.Ref = .{},
    /// Empty for the add button.
    emoji: companion_roster.Text(64) = .{},
};

var slots: [MAX_SLOTS]Slot = undefined;
var slot_count: usize = 0;

const Picker = struct {
    open: bool = false,
    target: Slot = .{},
    anchor: palette.Rect = .{},
    focus: usize = 0,
    focus_visible: bool = false,
};

var picker: Picker = .{};

/// Message bubbles a right-click opens the picker on (visible part, add slot).
const Bubble = struct { rect: palette.Rect, slot: usize };
var bubbles: [MAX_SLOTS]Bubble = undefined;
var bubble_count: usize = 0;
var last_add_slot: ?usize = null;

/// Cleared with the chat header hits each workspace pass.
pub fn resetFrame() void {
    slot_count = 0;
    bubble_count = 0;
    last_add_slot = null;
}

/// Records the message bubble whose add button was registered last, so a
/// right-click on it opens the picker.
pub fn noteBubble(rect: palette.Rect, clip: palette.Rect) void {
    const slot = last_add_slot orelse return;
    last_add_slot = null;
    const visible = intersect(rect, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0 or bubble_count == MAX_SLOTS) return;
    bubbles[bubble_count] = .{ .rect = visible, .slot = slot };
    bubble_count += 1;
}

pub fn isOpen() bool {
    return picker.open;
}

pub fn close() void {
    picker = .{};
}

fn addSlot(slot: Slot) ?usize {
    if (slot_count == MAX_SLOTS) return null;
    slots[slot_count] = slot;
    slot_count += 1;
    return slot_count - 1;
}

/// Height a message's reaction strip takes (zero without reactions).
pub fn stripHeight(message_id: ?[]const u8) f32 {
    if (message_id == null) return 0.0;
    return if (message_reactions.get(message_id).count > 0) theme.scaledUi(STRIP_H_CSS) else 0.0;
}

/// Draws the strip for `message_id` in `rect` (left-aligned, or right for
/// the user's own messages) and registers its chips and "+" button.
pub fn renderStrip(state: *runtime.AppState, rect: palette.Rect, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, align_right: bool, clip: palette.Rect, live: bool) void {
    const reactions = message_reactions.get(message_id);
    if (reactions.count == 0) return;
    const font = theme.scaledUi(CHIP_FONT_CSS);
    const chip_h = theme.scaledUi(CHIP_H_CSS);
    const unit = theme.scaledUi(1.0);
    const gap = theme.scaledUi(6.0);
    const arena = state.palette_frame_text_arena.allocator();
    var widths: [message_reactions.MAX_PER_MESSAGE + 1]f32 = undefined;
    var labels: [message_reactions.MAX_PER_MESSAGE][]const u8 = undefined;
    var avatars: [message_reactions.MAX_PER_MESSAGE]?usize = undefined;
    var total: f32 = 0.0;
    for (reactions.slice(), 0..) |*reaction, index| {
        labels[index] = chipLabel(arena, reaction.emoji.slice(), reaction.count);
        avatars[index] = firstCompanionReactor(state, reaction);
        widths[index] = chipLayout(textWidth(font, labels[index]), avatars[index] != null, unit).width;
        total += widths[index] + gap;
    }
    const add_w = chip_h + theme.scaledUi(6.0);
    widths[reactions.count] = add_w;
    total += add_w;
    var x = if (align_right) rect.x + rect.w - total else rect.x;
    const y = rect.y + (rect.h - chip_h) * 0.5;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    for (reactions.slice(), 0..) |*reaction, index| {
        const chip = snap(.{ .x = x, .y = y, .w = widths[index], .h = chip_h });
        var slot: Slot = .{};
        slot.workspace_id.set(workspace_id);
        slot.thread_id.set(thread_id);
        slot.message_id.set(message_id);
        slot.emoji.set(reaction.emoji.slice());
        if (addSlot(slot)) |slot_index| companion_chat_bits.registerHit(.{ .rect = chip, .kind = .reaction, .index = slot_index, .live = live, .clip = clip });
        if (chip.y + chip.h > clip.y and chip.y < clip.y + clip.h) {
            const hovered = contains(intersect(chip, clip), mx, my);
            const base = theme.mix(theme.background(), theme.COLOR_WHITE, if (hovered) 0.12 else 0.07);
            const fill = if (reaction.mine) theme.mix(base, theme.accent(), 0.25) else base;
            const border = if (reaction.mine) theme.accent() else theme.mix(theme.background(), theme.COLOR_WHITE, 0.18);
            if (contains(clip, chip.x, chip.y) and contains(clip, chip.x + chip.w, chip.y + chip.h)) {
                state.palette_overlay_batch.panel(state.allocator, chip, color(fill), color(border), chip_h * 0.5, @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
            } else {
                state.palette_overlay_batch.roundedRectClipped(state.allocator, chip, color(fill), chip_h * 0.5, clip) catch {};
            }
            // Like Android: the first companion reactor's avatar, a gap,
            // then the emoji (and the count once more than one reacted).
            const layout = chipLayout(textWidth(font, labels[index]), avatars[index] != null, unit);
            if (avatars[index]) |companion_index| {
                const avatar = layout.avatar.?;
                companion_ui.drawChipAvatar(state, state.companion_roster.entries[companion_index].appearance(), snap(.{ .x = chip.x + avatar.x, .y = chip.y + (chip_h - avatar.w) * 0.5, .w = avatar.w, .h = avatar.w }), clip);
            }
            const lx = chip.x + layout.label_x;
            queueLabel(state, .{ .x = lx, .y = chip.y + (chip_h - font * 1.4) * 0.5, .w = chip.x + chip.w - lx, .h = font * 1.4 }, labels[index], if (reaction.mine) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, font, clip);
        }
        x += widths[index] + gap;
    }
    renderAddButton(state, snap(.{ .x = x, .y = y, .w = add_w, .h = chip_h }), workspace_id, thread_id, message_id, true, clip, live);
}

/// The "add reaction" button: drawn when `visible` (hovered message or a
/// strip), always a keyboard stop for live panes.
pub fn renderAddButton(state: *runtime.AppState, rect: palette.Rect, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, visible: bool, clip: palette.Rect, live: bool) void {
    var slot: Slot = .{};
    slot.workspace_id.set(workspace_id);
    slot.thread_id.set(thread_id);
    slot.message_id.set(message_id);
    const slot_index = addSlot(slot) orelse return;
    last_add_slot = slot_index;
    const focused = if (companion_chat_bits.keyboardFocus()) |focus| focus.kind == .react_add and focus.index == slot_index else false;
    // Always a stop (keyboard reaches it); drawn while its message is
    // hovered, it has focus, or its picker is open.
    companion_chat_bits.registerHit(.{ .rect = rect, .kind = .react_add, .index = slot_index, .live = live, .clip = clip });
    if (!(visible or focused or (picker.open and picker.target.message_id.eql(message_id)))) return;
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const hovered = contains(intersect(rect, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = theme.mix(theme.background(), theme.COLOR_WHITE, if (hovered) 0.14 else 0.08);
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, color(fill), rect.h * 0.5, clip) catch {};
    const font = theme.scaledUi(13.0);
    const label = "☺+";
    const w = textWidth(font, label);
    queueLabel(state, .{ .x = rect.x + (rect.w - w) * 0.5, .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = w + 1.0, .h = font * 1.4 }, label, if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, font, clip);
}

/// A chip toggles the user's reaction; the add button opens the picker.
pub fn activate(state: *runtime.AppState, kind: companion_chat_bits.HitKind, index: usize, rect: palette.Rect) void {
    if (index >= slot_count) return;
    const slot = slots[index];
    switch (kind) {
        .reaction => composer_mentions.react(state, slot.workspace_id.slice(), slot.thread_id.slice(), slot.message_id.slice(), slot.emoji.slice()),
        .react_add => {
            picker = .{ .open = true, .target = slot, .anchor = rect };
            state.markDirty();
        },
        else => {},
    }
}

// ---- picker -----------------------------------------------------------------------

fn pickerLayout() struct { panel: palette.Rect, buttons: [message_reactions.PICKER.len]palette.Rect } {
    const button = theme.scaledUi(34.0);
    const pad = theme.scaledUi(6.0);
    const w = pad * 2.0 + button * @as(f32, @floatFromInt(message_reactions.PICKER.len));
    const h = pad * 2.0 + button;
    const anchor = picker.anchor;
    const panel = snap(.{ .x = @max(anchor.x + anchor.w - w, theme.scaledUi(8.0)), .y = if (anchor.y - h - theme.scaledUi(6.0) > theme.scaledUi(8.0)) anchor.y - h - theme.scaledUi(6.0) else anchor.y + anchor.h + theme.scaledUi(6.0), .w = w, .h = h });
    var buttons: [message_reactions.PICKER.len]palette.Rect = undefined;
    for (&buttons, 0..) |*rect, index| rect.* = .{ .x = panel.x + pad + @as(f32, @floatFromInt(index)) * button, .y = panel.y + pad, .w = button, .h = button };
    return .{ .panel = panel, .buttons = buttons };
}

/// Draws the open picker above everything in the workspace.
pub fn render(state: *runtime.AppState) void {
    if (!picker.open) return;
    const previous_z = state.palette_overlay_batch.setZIndex(PICKER_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    const layout = pickerLayout();
    const panel = @import("context_menu.zig").queuePanel(state, layout.panel);
    const font = theme.scaledUi(18.0);
    const mine = message_reactions.get(picker.target.message_id.slice());
    for (layout.buttons, message_reactions.PICKER, 0..) |rect, emoji, index| {
        const hovered = contains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
        const already = for (mine.slice()) |*reaction| {
            if (reaction.mine and reaction.emoji.eql(emoji)) break true;
        } else false;
        if (hovered or already) state.palette_overlay_batch.roundedRect(state.allocator, rect, color(theme.mix(theme.background(), theme.accent(), if (already) 0.3 else 0.15)), theme.scaledUi(8.0)) catch {};
        const w = textWidth(font, emoji);
        queueLabel(state, .{ .x = rect.x + (rect.w - w) * 0.5, .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = w + 2.0, .h = font * 1.4 }, emoji, theme.COLOR_WHITE, font, panel);
        if (picker.focus_visible and picker.focus == index) {
            const ring_w = @max(1.0, @round(theme.scaledUi(2.0)));
            state.palette_overlay_batch.rectBorder(state.allocator, rect, color(theme.accent()), theme.scaledUi(8.0), ring_w) catch {};
        }
    }
}

fn pick(state: *runtime.AppState, index: usize) void {
    if (index >= message_reactions.PICKER.len) return;
    const target = picker.target;
    close();
    composer_mentions.react(state, target.workspace_id.slice(), target.thread_id.slice(), target.message_id.slice(), message_reactions.PICKER[index]);
}

/// Clicks while the picker is open: an emoji picks it, anywhere else closes.
/// Closed, a right-click on a message bubble opens it there, unless the
/// pane menu has something for that spot (a text selection or a link).
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool) bool {
    if (!picker.open) {
        if (!down or button != 3) return false;
        const slot = bubbleAt(x, y) orelse return false;
        if (state.transcriptMarkdownSelectionActive()) return false;
        if (@import("chat_panel.zig").transcriptMarkdownLinkHrefAt(state, x, y) != null) return false;
        picker = .{ .open = true, .target = slots[slot], .anchor = .{ .x = x, .y = y, .w = 0.0, .h = 0.0 } };
        state.markDirty();
        return true;
    }
    const layout = pickerLayout();
    if (!contains(layout.panel, x, y)) {
        if (down) {
            close();
            state.markDirty();
        }
        return false;
    }
    if (down and button == 1) for (layout.buttons, 0..) |rect, index| {
        if (contains(rect, x, y)) {
            picker.focus_visible = false;
            pick(state, index);
            break;
        }
    };
    return true;
}

pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!picker.open or !event.down) return false;
    const count = message_reactions.PICKER.len;
    switch (event.key) {
        .escape => close(),
        .left => picker.focus = (picker.focus + count - 1) % count,
        .right => picker.focus = (picker.focus + 1) % count,
        .tab => picker.focus = if (event.mod.shift) (picker.focus + count - 1) % count else (picker.focus + 1) % count,
        .@"return", .kp_enter, .space => {
            if (!event.repeat) pick(state, picker.focus);
        },
        else => return event.mod.primary() == false,
    }
    picker.focus_visible = true;
    state.markDirty();
    return true;
}

fn bubbleAt(x: f32, y: f32) ?usize {
    var index = bubble_count;
    while (index > 0) {
        index -= 1;
        const bubble = bubbles[index];
        if (bubble.slot < slot_count and contains(bubble.rect, x, y)) return bubble.slot;
    }
    return null;
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (!picker.open) return null;
    const layout = pickerLayout();
    if (!contains(layout.panel, x, y)) return null;
    for (layout.buttons) |rect| if (contains(rect, x, y)) return .pointer;
    return .default;
}

// ---- helpers ----------------------------------------------------------------------

fn textWidth(font: f32, value: []const u8) f32 {
    return text_measure.textWidth(.ui, font, value);
}

fn queueLabel(state: *runtime.AppState, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), owned, color(value_color), font, .ui, null, intersect(rect, clip)) catch {};
}

fn color(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn snap(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(@min(a.x + a.w, b.x + b.w) - x, 0.0), .h = @max(@min(a.y + a.h, b.y + b.h) - y, 0.0) };
}

const testing = std.testing;

test "reaction chips toggle mine, the add button opens the picker, picking sends chat.message.react" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    composer_mentions.captureRequests(true);
    message_reactions.reset();
    defer message_reactions.reset();
    defer close();
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[{"emoji":"👍","count":1,"mine":true,"reactors":[{"kind":"user"}]}]
    , .{});
    defer parsed.deinit();
    message_reactions.noteJson("m1", parsed.value, true);
    try testing.expect(stripHeight("m1") > 0.0);
    try testing.expectEqual(@as(f32, 0.0), stripHeight("m2"));

    companion_chat_bits.resetHits();
    resetFrame();
    const clip: palette.Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    renderStrip(&state, .{ .x = 10, .y = 100, .w = 600, .h = theme.scaledUi(STRIP_H_CSS) }, "ws", "thr", "m1", false, clip, true);
    const hits = companion_chat_bits.chipHits();
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqual(companion_chat_bits.HitKind.reaction, hits[0].kind);
    try testing.expectEqual(companion_chat_bits.HitKind.react_add, hits[1].kind);
    try testing.expect(companion_chat_bits.wantsPointerAt(hits[0].rect.x + 2.0, hits[0].rect.y + 2.0));

    // Clicking my own 👍 removes it (on:false) at once.
    try testing.expect(companion_chat_bits.handleMouseButton(&state, hits[0].rect.x + 2.0, hits[0].rect.y + 2.0));
    var captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_REACT, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"workspace_id\":\"ws\",\"thread_id\":\"thr\",\"message_id\":\"m1\",\"emoji\":\"👍\",\"on\":false}", captured[captured.len - 1].paramsJson());
    try testing.expectEqual(@as(usize, 0), message_reactions.get("m1").count);

    // "+" opens the picker; keyboard picks 🎉 (Right ×3 from 👍, then Enter).
    try testing.expect(companion_chat_bits.handleMouseButton(&state, hits[1].rect.x + 2.0, hits[1].rect.y + 2.0));
    try testing.expect(isOpen());
    var right: palette.event.KeyEvent = .{ .key = .right };
    for (0..3) |_| try testing.expect(handleKeyDown(&state, &right));
    var enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(handleKeyDown(&state, &enter));
    try testing.expect(!isOpen());
    captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings("{\"workspace_id\":\"ws\",\"thread_id\":\"thr\",\"message_id\":\"m1\",\"emoji\":\"🎉\",\"on\":true}", captured[captured.len - 1].paramsJson());
    try testing.expect(message_reactions.get("m1").items[0].mine);

    // Right-click on a message bubble opens the picker for that message.
    resetFrame();
    renderAddButton(&state, .{ .x = 500, .y = 205, .w = 30, .h = 22 }, "ws", "thr", "m2", false, clip, true);
    noteBubble(.{ .x = 10, .y = 200, .w = 600, .h = 80 }, clip);
    try testing.expect(!handleMouseButton(&state, 300, 240, 1, true));
    try testing.expect(handleMouseButton(&state, 300, 240, 3, true));
    try testing.expect(isOpen());
    try testing.expectEqualStrings("m2", picker.target.message_id.slice());
    close();
    try testing.expect(!handleMouseButton(&state, 300, 400, 3, true));
    try testing.expect(!isOpen());

    // Escape closes an open picker.
    picker = .{ .open = true };
    var escape: palette.event.KeyEvent = .{ .key = .escape };
    try testing.expect(handleKeyDown(&state, &escape));
    try testing.expect(!isOpen());
}

test "reaction chips keep the avatar clear of the emoji at 1x and HiDPI" {
    for ([_]f32{ 1.0, 1.25, 2.0 }) |unit| {
        const label_w = 15.0 * unit;
        const with = chipLayout(label_w, true, unit);
        const avatar = with.avatar.?;
        // The emoji starts after the avatar plus a real gap, never inside it.
        try std.testing.expect(with.label_x >= avatar.x + avatar.w + CHIP_AVATAR_GAP_CSS * unit - 0.001);
        try std.testing.expectApproxEqAbs(CHIP_AVATAR_CSS * unit, avatar.w, 0.001);
        // The chip fits padding, avatar, gap, label and padding.
        try std.testing.expectApproxEqAbs(with.label_x + label_w + CHIP_PAD_CSS * unit, with.width, 0.001);
        const without = chipLayout(label_w, false, unit);
        try std.testing.expect(without.avatar == null);
        try std.testing.expectApproxEqAbs(CHIP_PAD_CSS * unit, without.label_x, 0.001);
        try std.testing.expect(with.width - without.width >= (CHIP_AVATAR_CSS + CHIP_AVATAR_GAP_CSS) * unit - 0.001);
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("\u{1F44D}", chipLabel(arena.allocator(), "\u{1F44D}", 1));
    try std.testing.expectEqualStrings("\u{1F44D} 3", chipLabel(arena.allocator(), "\u{1F44D}", 3));
}
