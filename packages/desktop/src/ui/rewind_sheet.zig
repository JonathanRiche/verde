//! "Rewind to here…" review sheet.
//!
//! A card docked to the bottom of the chat pane (like the handoff sheet) over
//! a pane-local scrim. It lists what the rewind removes and every file this
//! chat changed since the message, with the daemon's per-file status: only
//! files whose content is still exactly what this chat left can be ticked
//! (`restore`); files changed since, being edited by another chat, or without
//! a usable copy are listed and kept as they are. Rendered from the pane
//! traversal in workspace_panes; hits are appended to the shared palette
//! modal-hit list from refreshPaletteModalHits and dispatched in layout.zig.
//!
//! Keyboard: Tab / Shift+Tab move between Earlier, Later, the file list (one
//! stop; Up/Down move within it), the composer checkbox, Conversation only,
//! Cancel and Rewind; Enter or Space runs the focused control; Escape closes.
//! File paths, reasons and the summary lines are selectable text.

const std = @import("std");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const chat_panel = @import("chat_panel.zig");
const rewind_controller = @import("../state/rewind_controller.zig");
const settings_text = @import("settings_text_selection.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");
const headless = @import("headless");

const protocol = headless.rewind_protocol;
const Control = rewind_controller.Control;
const Focus = rewind_controller.Focus;
const log = std.log.scoped(.native_shell);

// Same layer as the handoff sheet: pane-local chrome, below real modals.
const REWIND_SHEET_Z: i32 = 300;

const CARD_MARGIN_CSS: f32 = 12.0;
const CARD_PAD_CSS: f32 = 16.0;
const HEADER_H_CSS: f32 = 22.0;
const LINE_H_CSS: f32 = 18.0;
const ROW_H_CSS: f32 = 26.0;
const BUTTON_H_CSS: f32 = theme.ui.CONTROL_MD;
const SMALL_BUTTON_H_CSS: f32 = theme.ui.CONTROL_SM;
const BUTTON_PAD_X_CSS: f32 = 14.0;
const BUTTON_MIN_W_CSS: f32 = 76.0;
const CHECKBOX_CSS: f32 = 15.0;
const STATUS_W_CSS: f32 = 128.0;
const BLOCK_GAP_CSS: f32 = 10.0;
const TITLE_FONT_CSS: f32 = theme.ui.FONT_SECTION;
const BODY_FONT_CSS: f32 = theme.ui.FONT_BODY;
const SMALL_FONT_CSS: f32 = theme.ui.FONT_META;
/// Most file rows shown at once; the list scrolls by rows beyond it.
const MAX_VISIBLE_ROWS: usize = 8;

/// Selectable text blocks (settings_text_selection ids).
const TEXT_QUOTE: u32 = 40;
const TEXT_SUMMARY: u32 = 41;
const TEXT_FILES: u32 = 42;
const TEXT_NOTES: u32 = 43;

const TITLE = "Rewind to before this message";
const EARLIER_LABEL = "\u{25C2} Earlier";
const LATER_LABEL = "Later \u{25B8}";
const CANCEL_LABEL = "Cancel";
const APPLY_LABEL = "Rewind";
const APPLYING_LABEL = "Rewinding\u{2026}";
const CONVERSATION_ONLY_LABEL = "Conversation only";
const PUT_BACK_LABEL = "Put this message back in the composer";

const Layout = struct {
    card: palette.Rect,
    header_y: f32,
    earlier: palette.Rect,
    later: palette.Rect,
    quote_y: f32,
    summary_y: f32,
    section_y: f32,
    rows: [MAX_VISIBLE_ROWS]palette.Rect,
    row_count: usize,
    notes_y: f32,
    note_count: usize,
    put_back: ?palette.Rect,
    conversation_only: palette.Rect,
    cancel: palette.Rect,
    apply: palette.Rect,
};

pub fn isOpen(state: *const runtime.AppState) bool {
    return state.rewind_controller.phase != .closed;
}

/// Renders the sheet inside `pane_rect` when it targets `pane_id`.
pub fn renderForPane(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, pane_rect: palette.Rect) void {
    if (!isOpen(state) or state.rewind_controller.pane_id != pane_id) return;
    const previous_z = state.palette_overlay_batch.setZIndex(REWIND_SHEET_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    roundedRect(state, pane_rect, theme.scrim(0.42), 0.0, pane_rect);
    const layout = computeLayout(state, pane_rect);
    const own_text = textSelectionAvailable(state);
    if (own_text) settings_text.beginFrame(pane_rect.w, pane_rect.h);
    drawSheet(state, &layout, own_text);
    if (own_text) settings_text.drawMenu(state);
}

/// Hit targets against the pane rect recorded by the previous frame.
pub fn registerHits(state: *runtime.AppState, pane_rect: palette.Rect) void {
    if (!isOpen(state)) return;
    const layout = computeLayout(state, pane_rect);
    appendHit(state, pane_rect, .modal_dismiss, 0);
    appendHit(state, layout.card, .modal_block, 0);
    if (rewind_controller.rewindHasEarlier(state)) appendHit(state, layout.earlier, .rewind_earlier, 0);
    if (rewind_controller.rewindHasLater(state)) appendHit(state, layout.later, .rewind_later, 0);
    const files = state.rewind_controller.files();
    for (layout.rows[0..layout.row_count], 0..) |row, offset| {
        const index = state.rewind_controller.file_scroll + offset;
        if (index >= files.len or !files[index].selectable) continue;
        // Checkbox + status only: the path is selectable text.
        appendHit(state, .{ .x = row.x, .y = row.y, .w = scaled(STATUS_W_CSS) + scaled(CHECKBOX_CSS) + scaled(10.0), .h = row.h }, .rewind_file_toggle, index);
    }
    if (layout.put_back) |rect| appendHit(state, rect, .rewind_put_back, 0);
    if (state.rewind_controller.phase == .ready) {
        if (files.len != 0) appendHit(state, layout.conversation_only, .rewind_conversation_only, 0);
        appendHit(state, layout.apply, .rewind_apply, 0);
    }
    appendHit(state, layout.cancel, .rewind_cancel, 0);
}

/// Selection is shared with Settings and the command palette; the sheet only
/// records text while neither is open.
fn textSelectionAvailable(state: *const runtime.AppState) bool {
    return !state.settings_controller.modal_visible and !state.command_controller.open;
}

pub fn handleTextMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!isOpen(state) or !textSelectionAvailable(state)) return false;
    return settings_text.handleMouseButton(state, x, y, button, down, clicks);
}

pub fn handleTextMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!isOpen(state) or !textSelectionAvailable(state)) return false;
    return settings_text.handleMouseMotion(state, x, y);
}

pub fn textSystemCursorAt(state: *const runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!isOpen(state) or !textSelectionAvailable(state)) return null;
    return settings_text.systemCursorAt(x, y);
}

/// Mouse focus moves with clicks but never shows the ring.
pub fn noteClickedHit(state: *runtime.AppState, action: runtime.PaletteModalAction, index: usize) void {
    const focus: ?Focus = switch (action) {
        .rewind_earlier => .{ .control = .earlier },
        .rewind_later => .{ .control = .later },
        .rewind_file_toggle => .{ .control = .file, .index = index },
        .rewind_put_back => .{ .control = .put_back },
        .rewind_conversation_only => .{ .control = .conversation_only },
        .rewind_cancel => .{ .control = .cancel },
        .rewind_apply => .{ .control = .apply },
        else => null,
    };
    if (focus) |value| {
        state.rewind_controller.focus = value;
        state.rewind_controller.keyboard_focus = false;
    }
}

/// Keys while the sheet is open. Every key is consumed so nothing reaches
/// the composer underneath; Escape is left to the shared dismiss path.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const controller = &state.rewind_controller;
    if (textSelectionAvailable(state) and settings_text.handleKey(state, event)) return true;
    switch (event.key) {
        .escape => return false,
        .tab => {
            moveFocus(state, if (event.mod.shift) -1 else 1);
            return true;
        },
        .up, .down => {
            if (controller.focus.control == .file) {
                moveFileFocus(state, if (event.key == .up) -1 else 1);
            } else {
                moveFocus(state, if (event.key == .up) -1 else 1);
            }
            return true;
        },
        .left, .right => {
            if (event.mod.alt) rewind_controller.rewindStepTarget(state, if (event.key == .left) -1 else 1);
            return true;
        },
        .space, .@"return", .kp_enter => {
            controller.keyboard_focus = true;
            activate(state, controller.focus);
            return true;
        },
        else => return true,
    }
}

fn activate(state: *runtime.AppState, focus: Focus) void {
    switch (focus.control) {
        .earlier => rewind_controller.rewindStepTarget(state, -1),
        .later => rewind_controller.rewindStepTarget(state, 1),
        .file => rewind_controller.toggleRewindFile(state, focus.index),
        .put_back => rewind_controller.toggleRewindPutBack(state),
        .conversation_only => rewind_controller.rewindConversationOnly(state),
        .cancel => rewind_controller.cancelRewind(state),
        .apply => rewind_controller.applyRewind(state),
    }
    state.markDirty();
}

/// Tab stops in visual order (built from the same availability rules as the
/// hit pass).
fn tabStops(state: *runtime.AppState, out: *[8]Focus) []Focus {
    var count: usize = 0;
    const controller = &state.rewind_controller;
    if (rewind_controller.rewindHasEarlier(state)) {
        out[count] = .{ .control = .earlier };
        count += 1;
    }
    if (rewind_controller.rewindHasLater(state)) {
        out[count] = .{ .control = .later };
        count += 1;
    }
    if (firstSelectable(controller.files())) |index| {
        out[count] = .{ .control = .file, .index = if (controller.focus.control == .file) controller.focus.index else index };
        count += 1;
    }
    if (rewind_controller.rewindConversationAvailable(state)) {
        out[count] = .{ .control = .put_back };
        count += 1;
    }
    if (controller.phase == .ready and controller.files().len != 0) {
        out[count] = .{ .control = .conversation_only };
        count += 1;
    }
    out[count] = .{ .control = .cancel };
    count += 1;
    if (controller.phase == .ready) {
        out[count] = .{ .control = .apply };
        count += 1;
    }
    return out[0..count];
}

fn firstSelectable(files: []const protocol.PreviewFile) ?usize {
    for (files, 0..) |file, index| if (file.selectable) return index;
    return null;
}

fn moveFocus(state: *runtime.AppState, delta: i32) void {
    const controller = &state.rewind_controller;
    var buffer: [8]Focus = undefined;
    const stops = tabStops(state, &buffer);
    controller.keyboard_focus = true;
    if (stops.len == 0) return;
    const current: usize = for (stops, 0..) |stop, index| {
        if (stop.control == controller.focus.control) break index;
    } else stops.len - 1;
    const next = @mod(@as(i32, @intCast(current)) + delta, @as(i32, @intCast(stops.len)));
    controller.focus = stops[@intCast(next)];
    ensureFileVisible(state);
    state.markDirty();
}

fn moveFileFocus(state: *runtime.AppState, delta: i32) void {
    const controller = &state.rewind_controller;
    const files = controller.files();
    controller.keyboard_focus = true;
    var index: i32 = @intCast(controller.focus.index);
    while (true) {
        index += delta;
        if (index < 0 or index >= files.len) return;
        if (files[@intCast(index)].selectable) break;
    }
    controller.focus = .{ .control = .file, .index = @intCast(index) };
    ensureFileVisible(state);
    state.markDirty();
}

fn ensureFileVisible(state: *runtime.AppState) void {
    const controller = &state.rewind_controller;
    if (controller.focus.control != .file) return;
    const index = controller.focus.index;
    if (index < controller.file_scroll) controller.file_scroll = index;
    if (index >= controller.file_scroll + MAX_VISIBLE_ROWS) controller.file_scroll = index + 1 - MAX_VISIBLE_ROWS;
}

/// Wheel over the file list scrolls it by rows.
pub fn handleWheel(state: *runtime.AppState, pane_rect: palette.Rect, x: f32, y: f32, wheel_y: f32) bool {
    if (!isOpen(state)) return false;
    const layout = computeLayout(state, pane_rect);
    if (!pointInRect(x, y, layout.card)) return pointInRect(x, y, pane_rect);
    const files = state.rewind_controller.files();
    if (files.len <= MAX_VISIBLE_ROWS) return true;
    const max_scroll = files.len - MAX_VISIBLE_ROWS;
    if (wheel_y > 0 and state.rewind_controller.file_scroll > 0) state.rewind_controller.file_scroll -= 1;
    if (wheel_y < 0 and state.rewind_controller.file_scroll < max_scroll) state.rewind_controller.file_scroll += 1;
    state.markDirty();
    return true;
}

// ---------------------------------------------------------------------------
// Layout and drawing

fn scaled(value: f32) f32 {
    return theme.scaledUi(value);
}

fn noteLines(state: *const runtime.AppState, buffer: *[6][]const u8, count_buf: *[96]u8) [][]const u8 {
    var count: usize = 0;
    const controller = &state.rewind_controller;
    if (controller.errorText()) |text| {
        buffer[count] = text;
        count += 1;
    }
    if (controller.result()) |value| {
        if (value.already_count != 0) {
            buffer[count] = std.fmt.bufPrint(count_buf, "{d} file{s} already back as before.", .{ value.already_count, if (value.already_count == 1) " is" else "s are" }) catch "";
            count += 1;
        }
        for (value.notes) |note| {
            if (count >= buffer.len) break;
            buffer[count] = note;
            count += 1;
        }
    }
    return buffer[0..count];
}

fn computeLayout(state: *runtime.AppState, pane_rect: palette.Rect) Layout {
    const margin = scaled(CARD_MARGIN_CSS);
    const pad = scaled(CARD_PAD_CSS);
    const line_h = scaled(LINE_H_CSS);
    const row_h = scaled(ROW_H_CSS);
    const gap = scaled(BLOCK_GAP_CSS);
    const button_h = scaled(BUTTON_H_CSS);
    const controller = &state.rewind_controller;

    const column = chat_panel.chatContentColumn(pane_rect.x, pane_rect.w);
    const files = controller.files();
    var notes_buf: [6][]const u8 = undefined;
    var count_buf: [96]u8 = undefined;
    const note_count = noteLines(state, &notes_buf, &count_buf).len;
    const visible_rows = @min(@max(files.len, 1), MAX_VISIBLE_ROWS);
    const has_put_back = rewind_controller.rewindConversationAvailable(state);

    var card_h = pad + scaled(HEADER_H_CSS) + gap * 0.5 + line_h * 2.0 + gap + line_h + row_h * @as(f32, @floatFromInt(visible_rows)) + gap;
    card_h += line_h * @as(f32, @floatFromInt(note_count));
    if (has_put_back) card_h += row_h + gap * 0.5;
    card_h += button_h + pad;
    card_h = @min(card_h, @max(pane_rect.h - margin * 2.0, scaled(200.0)));

    const card: palette.Rect = .{ .x = column.x, .y = pane_rect.y + pane_rect.h - margin - card_h, .w = column.w, .h = card_h };
    const content_x = card.x + pad;
    const content_w = card.w - pad * 2.0;
    var y = card.y + pad;
    const header_y = y;
    const small_h = scaled(SMALL_BUTTON_H_CSS);
    const later_w = buttonWidth(LATER_LABEL, SMALL_FONT_CSS);
    const earlier_w = buttonWidth(EARLIER_LABEL, SMALL_FONT_CSS);
    const later: palette.Rect = .{ .x = content_x + content_w - later_w, .y = header_y - scaled(1.0), .w = later_w, .h = small_h };
    const earlier: palette.Rect = .{ .x = later.x - scaled(6.0) - earlier_w, .y = later.y, .w = earlier_w, .h = small_h };
    y += scaled(HEADER_H_CSS) + gap * 0.5;
    const quote_y = y;
    y += line_h;
    const summary_y = y;
    y += line_h + gap;
    const section_y = y;
    y += line_h;

    var layout: Layout = undefined;
    layout.row_count = @min(files.len, MAX_VISIBLE_ROWS);
    for (layout.rows[0..layout.row_count], 0..) |*row, index| {
        row.* = .{ .x = content_x, .y = y + row_h * @as(f32, @floatFromInt(index)), .w = content_w, .h = row_h };
    }
    y += row_h * @as(f32, @floatFromInt(visible_rows)) + gap;
    const notes_y = y;
    y += line_h * @as(f32, @floatFromInt(note_count));
    var put_back: ?palette.Rect = null;
    if (has_put_back) {
        put_back = .{ .x = content_x, .y = y, .w = @min(content_w, text_measure.textWidth(.ui, scaled(BODY_FONT_CSS), PUT_BACK_LABEL) + scaled(CHECKBOX_CSS) + scaled(24.0)), .h = row_h };
        y += row_h + gap * 0.5;
    }
    const button_y = card.y + card.h - pad - button_h;
    const apply_w = buttonWidth(if (controller.phase == .applying) APPLYING_LABEL else APPLY_LABEL, 13.0);
    const cancel_w = buttonWidth(CANCEL_LABEL, 13.0);
    const apply: palette.Rect = .{ .x = content_x + content_w - apply_w, .y = button_y, .w = apply_w, .h = button_h };
    const cancel: palette.Rect = .{ .x = apply.x - scaled(8.0) - cancel_w, .y = button_y, .w = cancel_w, .h = button_h };
    const conversation_only: palette.Rect = .{ .x = content_x, .y = button_y, .w = buttonWidth(CONVERSATION_ONLY_LABEL, 13.0), .h = button_h };

    layout.card = card;
    layout.header_y = header_y;
    layout.earlier = earlier;
    layout.later = later;
    layout.quote_y = quote_y;
    layout.summary_y = summary_y;
    layout.section_y = section_y;
    layout.notes_y = notes_y;
    layout.note_count = note_count;
    layout.put_back = put_back;
    layout.conversation_only = conversation_only;
    layout.cancel = cancel;
    layout.apply = apply;
    return layout;
}

fn drawSheet(state: *runtime.AppState, layout: *const Layout, own_text: bool) void {
    // Card shell, header, summary, file rows, notes, then the button row.
    const controller = &state.rewind_controller;
    const card = layout.card;
    const clip = card;
    const pad = scaled(CARD_PAD_CSS);
    const content_x = card.x + pad;
    const content_w = card.w - pad * 2.0;
    const line_h = scaled(LINE_H_CSS);
    const radius = scaled(12.0);
    roundedRect(state, card, theme.raise(theme.background(), 0.04), radius, clip);
    border(state, card, theme.COLOR_PANEL_MUTED, radius, scaled(1.0), clip);

    const title_size = scaled(TITLE_FONT_CSS);
    labelText(state, .{ .x = content_x, .y = layout.header_y, .w = layout.earlier.x - content_x, .h = scaled(HEADER_H_CSS) }, TITLE, theme.COLOR_WHITE, title_size, .ui_bold, clip);
    drawSmallButton(state, layout.earlier, EARLIER_LABEL, rewind_controller.rewindHasEarlier(state), focused(state, .earlier, 0), clip);
    drawSmallButton(state, layout.later, LATER_LABEL, rewind_controller.rewindHasLater(state), focused(state, .later, 0), clip);

    const body = scaled(BODY_FONT_CSS);
    const small = scaled(SMALL_FONT_CSS);
    const value = controller.result();
    var quote_buf: [512]u8 = undefined;
    const quote_text: []const u8 = if (value) |result| blk: {
        const first_line = std.mem.sliceTo(std.mem.trim(u8, result.prompt_text, " \t\r\n"), '\n');
        break :blk std.fmt.bufPrint(&quote_buf, "\u{201C}{s}\u{201D}", .{utf8SafePrefix(first_line, 400)}) catch "";
    } else "";
    selectableLine(state, own_text, TEXT_QUOTE, 0, .{ .x = content_x, .y = layout.quote_y, .w = content_w, .h = line_h }, quote_text, theme.COLOR_TEXT_MUTED, body, clip);

    var summary_buf: [512]u8 = undefined;
    const summary: []const u8 = switch (controller.phase) {
        .loading => "Checking what this chat changed\u{2026}",
        else => if (value) |result| std.fmt.bufPrint(&summary_buf, "Removes {d} message{s} ({d} turn{s}) \u{00B7} {s}", .{
            result.removed_messages,
            if (result.removed_messages == 1) "" else "s",
            result.removed_turns,
            if (result.removed_turns == 1) "" else "s",
            result.conversation_note,
        }) catch "" else "",
    };
    selectableLine(state, own_text, TEXT_SUMMARY, 0, .{ .x = content_x, .y = layout.summary_y, .w = content_w, .h = line_h }, summary, theme.COLOR_WHITE, body, clip);

    const files = controller.files();
    const section = if (controller.phase == .loading)
        ""
    else if (files.len == 0)
        "No files to put back: this chat changed nothing tracked since this message."
    else
        "Files changed by this chat since then (only files still exactly as it left them can be restored)";
    labelText(state, .{ .x = content_x, .y = layout.section_y, .w = content_w, .h = line_h }, section, theme.COLOR_TEXT_SUBTLE, small, .ui, clip);

    for (layout.rows[0..layout.row_count], 0..) |row, offset| {
        const index = controller.file_scroll + offset;
        if (index >= files.len) break;
        drawFileRow(state, own_text, row, files[index], index, clip);
    }

    var notes_buf: [6][]const u8 = undefined;
    var count_buf: [96]u8 = undefined;
    const notes = noteLines(state, &notes_buf, &count_buf);
    for (notes, 0..) |note, index| {
        const is_error = index == 0 and controller.errorText() != null;
        selectableLine(state, own_text, TEXT_NOTES, index, .{ .x = content_x, .y = layout.notes_y + line_h * @as(f32, @floatFromInt(index)), .w = content_w, .h = line_h }, note, if (is_error) theme.danger() else theme.COLOR_TEXT_MUTED, small, clip);
    }

    if (layout.put_back) |rect| {
        const box: palette.Rect = .{ .x = rect.x, .y = rect.y + (rect.h - scaled(CHECKBOX_CSS)) * 0.5, .w = scaled(CHECKBOX_CSS), .h = scaled(CHECKBOX_CSS) };
        drawCheckbox(state, box, controller.put_back, true, clip);
        labelText(state, .{ .x = box.x + box.w + scaled(8.0), .y = rect.y + (rect.h - body * 1.25) * 0.5, .w = rect.w - box.w - scaled(8.0), .h = body * 1.25 }, PUT_BACK_LABEL, theme.COLOR_WHITE, body, .ui, clip);
        if (focused(state, .put_back, 0)) focusRing(state, rect, clip);
    }

    const ready = controller.phase == .ready;
    if (files.len != 0) drawButton(state, layout.conversation_only, CONVERSATION_ONLY_LABEL, ready, false, focused(state, .conversation_only, 0), clip);
    drawButton(state, layout.cancel, CANCEL_LABEL, controller.phase != .applying, false, focused(state, .cancel, 0), clip);
    drawButton(state, layout.apply, if (controller.phase == .applying) APPLYING_LABEL else APPLY_LABEL, ready, true, focused(state, .apply, 0), clip);
}

fn focused(state: *const runtime.AppState, control: Control, index: usize) bool {
    const controller = &state.rewind_controller;
    if (!controller.keyboard_focus) return false;
    return Focus.eql(controller.focus, .{ .control = control, .index = index }) or
        (control == .file and controller.focus.control == .file and controller.focus.index == index);
}

fn statusLabel(file: protocol.PreviewFile) []const u8 {
    return switch (file.status) {
        .restore => switch (file.action) {
            .write => "Restore",
            .delete => "Delete (new)",
            .create => "Recreate",
        },
        .already => "Already back",
        .changed_since => "Kept \u{00B7} changed",
        .busy => "Excluded \u{00B7} in use",
        .other_chat => "Kept \u{00B7} not this chat",
        .unrestorable => "Can't restore",
    };
}

fn drawFileRow(state: *runtime.AppState, own_text: bool, row: palette.Rect, file: protocol.PreviewFile, index: usize, clip: palette.Rect) void {
    // Checkbox, status column, then "path — reason" as selectable text.
    const controller = &state.rewind_controller;
    const checked = index < controller.selected.items.len and controller.selected.items[index];
    const box: palette.Rect = .{ .x = row.x, .y = row.y + (row.h - scaled(CHECKBOX_CSS)) * 0.5, .w = scaled(CHECKBOX_CSS), .h = scaled(CHECKBOX_CSS) };
    drawCheckbox(state, box, checked, file.selectable, clip);
    const small = scaled(SMALL_FONT_CSS);
    const body = scaled(BODY_FONT_CSS);
    const status_x = box.x + box.w + scaled(10.0);
    const status_color = switch (file.status) {
        .restore => theme.COLOR_WHITE,
        .busy, .unrestorable => theme.warning(),
        else => theme.COLOR_TEXT_MUTED,
    };
    labelText(state, .{ .x = status_x, .y = row.y + (row.h - small * 1.25) * 0.5, .w = scaled(STATUS_W_CSS) - scaled(6.0), .h = small * 1.25 }, statusLabel(file), status_color, small, .ui, clip);
    var text_buf: [768]u8 = undefined;
    var detail_buf: [320]u8 = undefined;
    const detail: []const u8 = blk: {
        if (file.other_chat) |other| {
            break :blk std.fmt.bufPrint(&detail_buf, "{s} ({s})", .{ if (file.reason.len != 0) file.reason else "changed since", other }) catch file.reason;
        }
        if (file.committed_since) break :blk std.fmt.bufPrint(&detail_buf, "{s}{s}committed since; restoring leaves an uncommitted revert", .{ file.reason, if (file.reason.len != 0) "; " else "" }) catch file.reason;
        break :blk file.reason;
    };
    const line = if (detail.len != 0)
        std.fmt.bufPrint(&text_buf, "{s}/{s} \u{2014} {s}", .{ file.repo_name, file.path, detail }) catch file.path
    else
        std.fmt.bufPrint(&text_buf, "{s}/{s}", .{ file.repo_name, file.path }) catch file.path;
    const text_x = status_x + scaled(STATUS_W_CSS);
    selectableLine(state, own_text, TEXT_FILES, index, .{ .x = text_x, .y = row.y + (row.h - body * 1.3) * 0.5, .w = row.x + row.w - text_x, .h = body * 1.3 }, line, if (file.selectable) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, body, clip);
    if (focused(state, .file, index)) focusRing(state, .{ .x = row.x - scaled(4.0), .y = row.y, .w = scaled(STATUS_W_CSS) + box.w + scaled(16.0), .h = row.h }, clip);
}

fn drawCheckbox(state: *runtime.AppState, box: palette.Rect, checked: bool, enabled: bool, clip: palette.Rect) void {
    const radius = scaled(4.0);
    const accent = theme.accent();
    if (checked) {
        roundedRect(state, box, accent, radius, clip);
        const font = scaled(11.0);
        const mark = "\u{2713}";
        const mark_w = text_measure.textWidth(.ui, font, mark);
        labelText(state, .{ .x = box.x + (box.w - mark_w) * 0.5, .y = box.y + (box.h - font * 1.25) * 0.5, .w = mark_w + scaled(2.0), .h = font * 1.25 }, mark, theme.foregroundOn(accent), font, .ui, clip);
        return;
    }
    roundedRect(state, box, theme.sink(theme.COLOR_PANEL_ALT, 0.02), radius, clip);
    border(state, box, theme.withAlpha(theme.COLOR_WHITE, if (enabled) 70 else 25), radius, scaled(1.0), clip);
}

fn drawSmallButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, enabled: bool, has_focus: bool, clip: palette.Rect) void {
    const hovered = enabled and pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    roundedRect(state, rect, if (hovered) controlHoverSurface() else controlSurface(), scaled(6.0), clip);
    centeredLabel(state, rect, label, if (enabled) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, scaled(SMALL_FONT_CSS), clip);
    if (has_focus) focusRing(state, rect, clip);
}

fn drawButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, enabled: bool, primary: bool, has_focus: bool, clip: palette.Rect) void {
    const hovered = enabled and pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    const radius = scaled(7.0);
    if (primary and enabled) {
        const accent = theme.accent();
        const fill = if (hovered) theme.mix(accent, theme.foregroundOn(accent), 0.10) else accent;
        roundedRect(state, rect, fill, radius, clip);
        centeredLabel(state, rect, label, theme.foregroundOn(fill), scaled(13.0), clip);
    } else {
        roundedRect(state, rect, if (hovered) controlHoverSurface() else controlSurface(), radius, clip);
        border(state, rect, theme.withAlpha(theme.COLOR_WHITE, 30), radius, scaled(1.0), clip);
        centeredLabel(state, rect, label, if (enabled) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, scaled(13.0), clip);
    }
    if (has_focus) focusRing(state, rect, clip);
}

/// Accent ring outside the control, whole-pixel per crisp-chrome rules.
fn focusRing(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect) void {
    const inset = scaled(2.0);
    const ring = snapRect(.{ .x = rect.x - inset, .y = rect.y - inset, .w = rect.w + inset * 2.0, .h = rect.h + inset * 2.0 });
    border(state, ring, theme.accent(), scaled(8.0), @max(@round(scaled(1.5)), 1.0), clip);
}

fn controlSurface() [4]f32 {
    return theme.mix(theme.background(), theme.COLOR_WHITE, 0.14);
}

fn controlHoverSurface() [4]f32 {
    return theme.mix(theme.background(), theme.COLOR_WHITE, 0.20);
}

fn buttonWidth(label: []const u8, font_css: f32) f32 {
    const natural = text_measure.textWidth(.ui, scaled(font_css), label) + scaled(BUTTON_PAD_X_CSS) * 2.0;
    return @max(natural, scaled(if (font_css < 13.0) 56.0 else BUTTON_MIN_W_CSS));
}

/// One line of selectable content text (recorded before it is queued so the
/// highlight sits beneath it), truncated to the line's width.
fn selectableLine(state: *runtime.AppState, own_text: bool, block: u32, index: usize, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, clip: palette.Rect) void {
    if (value.len == 0) return;
    var buffer: [768]u8 = undefined;
    const fitted = truncatedLabel(&buffer, value, rect.w, font_size, .prose_bold);
    const text_rect: palette.Rect = .{ .x = rect.x, .y = rect.y + (rect.h - font_size * 1.3) * 0.5, .w = rect.w, .h = font_size * 1.3 };
    if (own_text) settings_text.recordLine(state, block, index, text_rect, fitted, font_size, clip);
    labelText(state, text_rect, fitted, color, font_size, .prose_bold, clip);
}

fn centeredLabel(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, clip: palette.Rect) void {
    const inner_w = @max(rect.w - scaled(8.0), scaled(4.0));
    var label_buf: [160]u8 = undefined;
    const label = truncatedLabel(&label_buf, value, inner_w, font_size, .ui);
    const text_w = @min(text_measure.textWidth(.ui, font_size, label), inner_w);
    const text_h = font_size * 1.25;
    labelText(state, .{ .x = rect.x + (rect.w - text_w) * 0.5, .y = rect.y + (rect.h - text_h) * 0.5, .w = text_w + scaled(2.0), .h = text_h }, label, color, font_size, .ui, intersect(clip, rect));
}

/// Truncates with a trailing ellipsis using Palette metrics, cutting only at
/// UTF-8 codepoint boundaries.
fn truncatedLabel(buffer: []u8, label: []const u8, max_w: f32, font_size: f32, role: palette.FontRole) []const u8 {
    const ellipsis = "\u{2026}";
    const bounded = utf8SafePrefix(label, buffer.len - ellipsis.len);
    if (bounded.len == label.len and text_measure.textWidth(role, font_size, bounded) <= max_w) return label;
    const ellipsis_w = text_measure.textWidth(role, font_size, ellipsis);
    var end: usize = 0;
    var fit_end: usize = 0;
    while (end < bounded.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(bounded[end]) catch 1;
        if (end + cp_len > bounded.len) break;
        const next = end + cp_len;
        if (text_measure.textPrefixWidth(role, bounded, font_size, next) + ellipsis_w > max_w) break;
        fit_end = next;
        end = next;
    }
    @memcpy(buffer[0..fit_end], bounded[0..fit_end]);
    @memcpy(buffer[fit_end .. fit_end + ellipsis.len], ellipsis);
    return buffer[0 .. fit_end + ellipsis.len];
}

fn labelText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, role: palette.FontRole, clip: palette.Rect) void {
    if (value.len == 0) return;
    const stable_value = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snapRect(rect), stable_value, paletteColor(color), font_size, role, null, clip) catch |err| {
        log.warn("failed to queue rewind sheet text: {s}", .{@errorName(err)});
    };
}

fn appendHit(state: *runtime.AppState, rect: palette.Rect, action: runtime.PaletteModalAction, index: usize) void {
    state.palette_modal_hits.append(state.allocator, .{ .rect = rect, .action = action, .index = index }) catch |err| {
        log.warn("failed to retain rewind sheet hit: {s}", .{@errorName(err)});
    };
}

fn pointInRect(x: f32, y: f32, rect: palette.Rect) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn snapRect(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn roundedRect(state: *runtime.AppState, rect: palette.Rect, color: [4]f32, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, snapRect(rect), paletteColor(color), radius, clip) catch |err| {
        log.warn("failed to queue rewind sheet rect: {s}", .{@errorName(err)});
    };
}

fn border(state: *runtime.AppState, rect: palette.Rect, color: [4]f32, radius: f32, width: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.rectBorderClipped(state.allocator, snapRect(rect), paletteColor(color), radius, width, clip) catch |err| {
        log.warn("failed to queue rewind sheet border: {s}", .{@errorName(err)});
    };
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn utf8SafePrefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

test "rewind sheet status labels cover every file status" {
    inline for (@typeInfo(protocol.FileStatus).@"enum".field_values) |field_value| {
        const file: protocol.PreviewFile = .{
            .root = "/r",
            .repo_name = "r",
            .path = "a",
            .status = @fromBackingInt(@intCast(field_value)),
            .action = .write,
            .attribution = .mine,
            .default_selected = false,
            .selectable = false,
        };
        try std.testing.expect(statusLabel(file).len != 0);
    }
}
