//! Companions R9 "Rules" tab of the companion right panel: the companion's
//! standing rules (scope label, selectable text, flag pills, source link,
//! Edit / Delete, "Add rule" with an inline editor for text, scope and
//! flags) and its commitments (open ones with Done / Drop, resolved ones
//! folded behind "N resolved").
//!
//! One layout pass (`build`) places every element; hits, keyboard stops and
//! drawing all read it, so they cannot drift. Controls register through the
//! companion controller as `rule_control` (index = `code(control, item)`),
//! `rule_field` (index 0 the rule text, 1 the chat search), `rule_scope`
//! (index = choice) and `rule_pick` (index = chat row), and join the main
//! view's Tab chain (F6 enters). A chat-scoped rule picks its chat from a
//! searchable list of the companion's crew chats and recent chats. Rule and commitment text is selectable through a
//! `LineSelection`. Data and daemon calls live in `state/companion_rules.zig`.

const std = @import("std");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const text_edit = @import("text_edit.zig");
const LineSelection = @import("line_selection.zig");
const controller = @import("../state/companion_controller.zig");
const companion_roster = @import("../state/companion_roster.zig");
const store = @import("../state/companion_rules.zig");
const chat_types = @import("../state/chat_types.zig");
const companion_transcript = @import("companion_transcript.zig");

const log = std.log.scoped(.companion_rules_panel);

// ---- geometry tokens (CSS px, times the display scale) ---------------------------------

const HEADING_H: f32 = 18.0;
const HEADING_FONT: f32 = theme.ui.FONT_MICRO;
const CARD_PAD: f32 = 10.0;
const CARD_GAP: f32 = theme.ui.SPACE_SM;
const CARD_RADIUS: f32 = theme.ui.RADIUS_MD;
const BODY_FONT: f32 = theme.ui.FONT_BODY;
const BODY_LINE_H: f32 = 18.0;
const META_FONT: f32 = theme.ui.FONT_META;
const META_H: f32 = 16.0;
const BUTTON_H: f32 = theme.ui.CONTROL_SM;
pub const BUTTON_FONT: f32 = theme.ui.FONT_META;
const PILL_H: f32 = 18.0;
const PILL_FONT: f32 = 10.5;
const CHIP_H: f32 = 24.0;
const SECTION_GAP: f32 = 18.0;
const FIELD_PAD: f32 = 6.0;
const MAX_FIELD_LINES: usize = 6;
const MAX_TEXT_LINES: usize = 32;
const MAX_ELEMENTS: usize = 1024;
const MAX_CHOICES: usize = 24;
/// Chats the picker lists at once (crew first, then the most recent).
pub const MAX_PICKS: usize = 8;
const MAX_PICK_CANDIDATES: usize = 256;
const PICK_ROW_H: f32 = 26.0;
const SEARCH_MAX_BYTES: usize = 80;

// ---- controls --------------------------------------------------------------------------

pub const Control = enum(u8) { add, edit, delete, source, done, drop, resolved, cancel, save, flag };

/// `rule_control` hit index: the control and its item (rule, commitment or flag index).
pub fn code(control: Control, item: usize) usize {
    return item * 16 + @backingInt(control);
}

pub fn decode(index: usize) struct { control: Control, item: usize } {
    const raw: u8 = @intCast(index % 16);
    const control: Control = if (raw <= @backingInt(Control.flag)) @fromBackingInt(@intCast(raw)) else .add;
    return .{ .control = control, .item = index / 16 };
}

const FLAG_LABELS = [_][]const u8{ "Manual only", "No watch", "No Crew link" };

// ---- module state (per process; UI hit caches live like this elsewhere) -----------------

var selection: LineSelection = .{};
var scroll_y: f32 = 0.0;
var content_h: f32 = 0.0;
var resolved_open: bool = false;
/// First Delete click arms "Delete?" for this rule; the second deletes.
var confirm_delete: store.Id = .{};

var editor_open: bool = false;
/// Empty while adding a new rule.
var editor_id: store.Id = .{};
var editor_scope: store.Scope = .global;
var editor_ws: store.Ref = .{};
var editor_thread: store.Ref = .{};
var editor_flags: [3]bool = .{ false, false, false };
var editor_note: []const u8 = "";
var field: text_edit.Field = .{ .max_bytes = store.MAX_RULE_TEXT };
var field_focused: bool = false;
var field_dragging: bool = false;
/// The chat picker's search (single line) and its highlighted row.
var search: text_edit.Field = .{ .max_bytes = SEARCH_MAX_BYTES };
var search_focused: bool = false;
var search_dragging: bool = false;
var pick_index: usize = 0;

/// Clears everything (tests, companion switches).
pub fn reset(allocator: std.mem.Allocator) void {
    selection.reset();
    scroll_y = 0.0;
    content_h = 0.0;
    resolved_open = false;
    confirm_delete = .{};
    closeEditor();
    field.deinit(allocator);
    search.deinit(allocator);
}

// ---- per frame -------------------------------------------------------------------------

/// Once per frame (from the companion's hit refresh): follows the active
/// companion, collects daemon results, and leaves the tab when the daemon
/// has no rules at all.
pub fn tick(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    const id = if (state.companion_roster.activeConst()) |active| active.id.slice() else "";
    if (store.tick(state.storage.pref_path, id, companion.full_tab == .rules, platform_runtime.unixTimestampMs())) state.markDirty();
    if (store.hidden() and companion.full_tab == .rules) {
        companion.full_tab = .needs_you;
        closeEditor();
        state.markDirty();
    }
}

/// Starts a draw pass; drops last frame's selectable lines.
pub fn beginFrame() void {
    selection.beginFrame(.{});
}

/// True while the daemon cannot serve rules or commitments (the tab hides).
pub fn tabHidden() bool {
    return store.hidden();
}

/// The text field holds the keyboard (text input stays on).
pub fn wantsTextInput(state: *const runtime.AppState) bool {
    return (field_focused or search_focused) and editor_open and state.companion_controller.full_tab == .rules;
}

pub fn blurField() void {
    field_focused = false;
    field_dragging = false;
    search_focused = false;
    search_dragging = false;
}

/// Opens the companion's Rules tab at the top (inline rule chips).
pub fn showRules(state: *runtime.AppState) void {
    scroll_y = 0.0;
    state.companion_controller.full_tab = .rules;
    store.requestRefresh();
    state.markDirty();
}

// ---- layout ----------------------------------------------------------------------------

const ElementKind = enum { heading, card, label, text_line, pill, link, button, chip, field, search, pick, note };

pub const Tone = enum { normal, muted, subtle, accent, danger, warning, primary };

const Element = struct {
    kind: ElementKind,
    rect: palette.Rect,
    text: []const u8 = "",
    action: ?controller.HitAction = null,
    index: usize = 0,
    tone: Tone = .normal,
    /// Selected chip, armed delete, resolved card.
    on: bool = false,
    /// Selection block of a text line.
    block: u32 = 0,
    /// The picker's highlighted row.
    hot: bool = false,
    font: f32 = 0.0,
};

var elements: [MAX_ELEMENTS]Element = undefined;
var element_count: usize = 0;

pub const Range = struct { start: usize, end: usize };

fn scale() f32 {
    return theme.displayScaleFactor();
}

fn push(element: Element) ?usize {
    if (element_count == MAX_ELEMENTS) return null;
    elements[element_count] = element;
    element_count += 1;
    return element_count - 1;
}

pub fn frameText(state: *runtime.AppState, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), format, args) catch "";
}

fn textWidth(role: palette.FontRole, font: f32, value: []const u8) f32 {
    return text_measure.textWidth(role, font, value);
}

/// Lays the tab out from `body` (scrolled by `scroll_y`) into `elements`.
fn build(state: *runtime.AppState, body: palette.Rect) []const Element {
    const s = scale();
    element_count = 0;
    scroll_y = std.math.clamp(scroll_y, 0.0, @max(content_h - body.h, 0.0));
    const x = body.x;
    const w = body.w;
    var y = body.y - scroll_y;
    const name = state.companion_controller.identity.name.slice();

    if (store.rulesSupported()) {
        _ = push(.{ .kind = .heading, .rect = .{ .x = x, .y = y, .w = w, .h = HEADING_H * s }, .text = "RULES" });
        if (!(editor_open and editor_id.isEmpty())) {
            const label = "+ Add rule";
            const bw = textWidth(.ui_bold, BUTTON_FONT * s, label) + 18.0 * s;
            _ = push(.{ .kind = .button, .rect = .{ .x = x + w - bw, .y = y - 3.0 * s, .w = bw, .h = BUTTON_H * s }, .text = label, .action = .rule_control, .index = code(.add, 0), .tone = .accent });
        }
        y += HEADING_H * s + 8.0 * s;
        const failure = store.errorText();
        if (failure.len > 0) y = note(state, x, y, w, failure, .danger);
        if (editor_open and editor_id.isEmpty()) y = editor(state, x, y, w);
        const list = store.rules();
        if (!store.rulesLoaded()) {
            y = note(state, x, y, w, "Loading rules…", .muted);
        } else if (list.len == 0 and !editor_open) {
            y = note(state, x, y, w, frameText(state, "No rules yet. When you give {s} a lasting rule for a project or chat (\"manual checks only for billing\"), it lands here. You can add one too.", .{name}), .muted);
        }
        for (list, 0..) |*rule, index| {
            if (editor_open and editor_id.eql(rule.id.slice())) {
                y = editor(state, x, y, w);
            } else {
                y = ruleCard(state, rule, index, x, y, w);
            }
        }
        y += SECTION_GAP * s - CARD_GAP * s;
    }

    if (store.commitmentsSupported()) {
        _ = push(.{ .kind = .heading, .rect = .{ .x = x, .y = y, .w = w, .h = HEADING_H * s }, .text = "COMMITMENTS" });
        y += HEADING_H * s + 8.0 * s;
        const list = store.commitments();
        const open = store.openCommitmentCount();
        if (!store.commitmentsLoaded()) {
            y = note(state, x, y, w, "Loading commitments…", .muted);
        } else if (open == 0) {
            y = note(state, x, y, w, frameText(state, "No open commitments. When {s} promises you a later update, it is tracked here until it is done.", .{name}), .muted);
        }
        for (list, 0..) |*item, index| {
            if (item.status == .open) y = commitmentCard(state, item, index, x, y, w);
        }
        const resolved = list.len - open;
        if (resolved > 0) {
            const label = frameText(state, "{s} {d} resolved", .{ if (resolved_open) "▾" else "▸", resolved });
            const bw = textWidth(.ui_bold, BUTTON_FONT * s, label) + 18.0 * s;
            _ = push(.{ .kind = .button, .rect = .{ .x = x, .y = y, .w = bw, .h = BUTTON_H * s }, .text = label, .action = .rule_control, .index = code(.resolved, 0), .tone = .muted });
            y += BUTTON_H * s + CARD_GAP * s;
            if (resolved_open) for (list, 0..) |*item, index| {
                if (item.status != .open) y = commitmentCard(state, item, index, x, y, w);
            };
        }
    }
    content_h = y + scroll_y - body.y;
    return elements[0..element_count];
}

/// A muted (or danger) wrapped note; returns the y below it.
fn note(state: *runtime.AppState, x: f32, y_in: f32, w: f32, text: []const u8, tone: Tone) f32 {
    const s = scale();
    var ranges: [MAX_TEXT_LINES]Range = undefined;
    const count = wrap(text, w, .ui, BODY_FONT * s, &ranges, true);
    var y = y_in;
    for (ranges[0..count]) |range| {
        _ = push(.{ .kind = .note, .rect = .{ .x = x, .y = y, .w = w, .h = BODY_LINE_H * s }, .text = text[range.start..range.end], .tone = tone, .font = BODY_FONT * s });
        y += BODY_LINE_H * s;
    }
    _ = state;
    return y + CARD_GAP * s;
}

/// Selectable wrapped text lines; returns the y below them.
fn textLines(text: []const u8, x: f32, y_in: f32, w: f32, block_base: u32, tone: Tone) f32 {
    const s = scale();
    var ranges: [MAX_TEXT_LINES]Range = undefined;
    const count = wrap(text, w, .ui, BODY_FONT * s, &ranges, true);
    var y = y_in;
    for (ranges[0..count], 0..) |range, line| {
        _ = push(.{ .kind = .text_line, .rect = .{ .x = x, .y = y, .w = w, .h = BODY_LINE_H * s }, .text = text[range.start..range.end], .tone = tone, .block = block_base + @as(u32, @intCast(line)), .font = BODY_FONT * s });
        y += BODY_LINE_H * s;
    }
    return y;
}

/// Right-aligned small buttons on a row; returns their left edge.
fn rowButtons(right: f32, y: f32, labels: []const []const u8, controls: []const Control, tones: []const Tone, item: usize, armed: usize) f32 {
    const s = scale();
    var bx = right;
    var index = labels.len;
    while (index > 0) {
        index -= 1;
        const bw = textWidth(.ui_bold, BUTTON_FONT * s, labels[index]) + 16.0 * s;
        bx -= bw;
        _ = push(.{ .kind = .button, .rect = .{ .x = bx, .y = y, .w = bw, .h = BUTTON_H * s }, .text = labels[index], .action = .rule_control, .index = code(controls[index], item), .tone = tones[index], .on = index == armed });
        bx -= 6.0 * s;
    }
    return bx;
}

fn ruleCard(state: *runtime.AppState, rule: *const store.Rule, index: usize, x: f32, y_in: f32, w: f32) f32 {
    const s = scale();
    const pad = CARD_PAD * s;
    const card = push(.{ .kind = .card, .rect = .{ .x = x, .y = y_in, .w = w, .h = 0.0 } }) orelse return y_in;
    var y = y_in + pad;
    const armed = confirm_delete.eql(rule.id.slice());
    const left = rowButtons(x + w - pad, y - 2.0 * s, &.{ "Edit", if (armed) "Delete?" else "Delete" }, &.{ .edit, .delete }, &.{ .normal, .danger }, index, if (armed) 1 else 99);
    const label_w = @max(left - 8.0 * s - (x + pad), 0.0);
    _ = push(.{ .kind = .label, .rect = .{ .x = x + pad, .y = y, .w = label_w, .h = META_H * s }, .text = truncate(state, .ui_bold, META_FONT * s, label_w, ruleScopeLabel(state, rule)), .tone = .muted, .font = META_FONT * s });
    y += BUTTON_H * s + 2.0 * s;
    y = textLines(rule.text.slice(), x + pad, y, w - pad * 2.0, @as(u32, @intCast(index)) * 64 + 1, .normal);
    // Flag pills.
    const flags = [_]bool{ rule.manual_only, rule.no_watch, rule.no_link };
    var px = x + pad;
    var any = false;
    for (flags, FLAG_LABELS) |on, label| {
        if (!on) continue;
        if (!any) y += 6.0 * s;
        any = true;
        const pw = textWidth(.ui_bold, PILL_FONT * s, label) + 14.0 * s;
        if (px + pw > x + w - pad and px > x + pad) {
            px = x + pad;
            y += PILL_H * s + 4.0 * s;
        }
        _ = push(.{ .kind = .pill, .rect = .{ .x = px, .y = y, .w = pw, .h = PILL_H * s }, .text = label });
        px += pw + 4.0 * s;
    }
    if (any) y += PILL_H * s;
    // Source: "from your message · 5m ago" (opens it), else who added it.
    y += 6.0 * s;
    const when = ago(state, if (rule.created_at_ms > 0) rule.created_at_ms else rule.updated_at_ms);
    const from_companion = std.mem.eql(u8, rule.created_by.slice(), "companion");
    const source = if (rule.hasSource())
        frameText(state, "from your message{s}{s}", .{ if (when.len > 0) " · " else "", when })
    else if (from_companion)
        frameText(state, "added by {s}{s}{s}", .{ state.companion_controller.identity.name.slice(), if (when.len > 0) " · " else "", when })
    else
        frameText(state, "added by you{s}{s}", .{ if (when.len > 0) " · " else "", when });
    const source_w = @min(textWidth(.ui, META_FONT * s, source) + 2.0 * s, w - pad * 2.0);
    const openable = rule.hasSource() and sourceThread(state, rule) != null;
    _ = push(.{ .kind = if (openable) .link else .label, .rect = .{ .x = x + pad, .y = y, .w = source_w, .h = META_H * s }, .text = source, .action = if (openable) .rule_control else null, .index = code(.source, index), .tone = if (openable) .accent else .subtle, .font = META_FONT * s });
    y += META_H * s + pad;
    elements[card].rect.h = y - y_in;
    return y + CARD_GAP * s;
}

fn commitmentCard(state: *runtime.AppState, item: *const store.Commitment, index: usize, x: f32, y_in: f32, w: f32) f32 {
    const s = scale();
    const pad = CARD_PAD * s;
    const open = item.status == .open;
    const card = push(.{ .kind = .card, .rect = .{ .x = x, .y = y_in, .w = w, .h = 0.0 }, .on = !open }) orelse return y_in;
    var y = textLines(item.text.slice(), x + pad, y_in + pad, w - pad * 2.0, 100_000 + @as(u32, @intCast(index)) * 64, if (open) .normal else .muted);
    y += 6.0 * s;
    const left = if (open) rowButtons(x + w - pad, y - 2.0 * s, &.{ "Done", "Drop" }, &.{ .done, .drop }, &.{ .accent, .normal }, index, 99) else x + w - pad;
    const where = if (item.workspace_id.isEmpty()) "" else workspaceLabel(state, item.workspace_id.slice());
    const meta = if (open)
        frameText(state, "{s}{s}promised {s}", .{ where, if (where.len > 0) " · " else "", ago(state, item.created_at_ms) })
    else
        frameText(state, "{s} · {s}{s}{s}", .{ if (item.status == .done) "Done" else "Dropped", ago(state, if (item.resolved_at_ms > 0) item.resolved_at_ms else item.updated_at_ms), if (where.len > 0) " · " else "", where });
    const meta_w = @max(left - 8.0 * s - (x + pad), 0.0);
    _ = push(.{ .kind = .label, .rect = .{ .x = x + pad, .y = y, .w = meta_w, .h = META_H * s }, .text = truncate(state, .ui, META_FONT * s, meta_w, meta), .tone = .subtle, .font = META_FONT * s });
    y += (if (open) BUTTON_H else META_H) * s + pad - 2.0 * s;
    elements[card].rect.h = y - y_in;
    return y + CARD_GAP * s;
}

/// The inline editor card (adding or editing); returns the y below it.
fn editor(state: *runtime.AppState, x: f32, y_in: f32, w: f32) f32 {
    const s = scale();
    const pad = CARD_PAD * s;
    const card = push(.{ .kind = .card, .rect = .{ .x = x, .y = y_in, .w = w, .h = 0.0 }, .tone = .accent }) orelse return y_in;
    const inner_x = x + pad;
    const inner_w = w - pad * 2.0;
    var y = y_in + pad;
    _ = push(.{ .kind = .label, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = META_H * s }, .text = if (editor_id.isEmpty()) "New rule" else "Edit rule", .tone = .muted, .font = META_FONT * s });
    y += META_H * s + 4.0 * s;
    const lines = fieldLines(inner_w);
    const field_h = @as(f32, @floatFromInt(@max(@min(lines.count, MAX_FIELD_LINES), 1))) * BODY_LINE_H * s + FIELD_PAD * 2.0 * s;
    _ = push(.{ .kind = .field, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = field_h }, .action = .rule_field });
    y += field_h + 10.0 * s;

    _ = push(.{ .kind = .label, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = META_H * s }, .text = "Applies to", .tone = .muted, .font = META_FONT * s });
    y += META_H * s + 4.0 * s;
    var options: [MAX_CHOICES]Choice = undefined;
    const count = choices(state, &options);
    var cx = inner_x;
    for (options[0..count], 0..) |choice, index| {
        const label = truncate(state, .ui_bold, BUTTON_FONT * s, inner_w - 18.0 * s, choice.label);
        const cw = textWidth(.ui_bold, BUTTON_FONT * s, label) + 18.0 * s;
        if (cx + cw > inner_x + inner_w and cx > inner_x) {
            cx = inner_x;
            y += CHIP_H * s + 4.0 * s;
        }
        _ = push(.{ .kind = .chip, .rect = .{ .x = cx, .y = y, .w = cw, .h = CHIP_H * s }, .text = label, .action = .rule_scope, .index = index, .on = choiceSelected(choice) });
        cx += cw + 4.0 * s;
    }
    y += CHIP_H * s + 10.0 * s;
    if (editor_scope == .thread) y = picker(state, inner_x, y, inner_w);

    _ = push(.{ .kind = .label, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = META_H * s }, .text = "Limits", .tone = .muted, .font = META_FONT * s });
    y += META_H * s + 4.0 * s;
    cx = inner_x;
    for (FLAG_LABELS, 0..) |label, index| {
        const text = frameText(state, "{s} {s}", .{ if (editor_flags[index]) "✓" else "○", label });
        const cw = textWidth(.ui_bold, BUTTON_FONT * s, text) + 18.0 * s;
        if (cx + cw > inner_x + inner_w and cx > inner_x) {
            cx = inner_x;
            y += CHIP_H * s + 4.0 * s;
        }
        _ = push(.{ .kind = .chip, .rect = .{ .x = cx, .y = y, .w = cw, .h = CHIP_H * s }, .text = text, .action = .rule_control, .index = code(.flag, index), .on = editor_flags[index] });
        cx += cw + 4.0 * s;
    }
    y += CHIP_H * s + 6.0 * s;
    if (editor_flags[0]) {
        _ = push(.{ .kind = .note, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = META_H * s }, .text = "Manual only also means no watching and no routines.", .tone = .subtle, .font = META_FONT * s });
        y += META_H * s + 4.0 * s;
    }
    if (editor_note.len > 0) {
        _ = push(.{ .kind = .note, .rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = META_H * s }, .text = editor_note, .tone = .danger, .font = META_FONT * s });
        y += META_H * s + 4.0 * s;
    }
    y += 4.0 * s;
    _ = rowButtons(x + w - pad, y, &.{ "Cancel", "Save" }, &.{ .cancel, .save }, &.{ .normal, .primary }, 0, 99);
    y += BUTTON_H * s + pad;
    elements[card].rect.h = y - y_in;
    return y + CARD_GAP * s;
}

/// The chat picker under the scope chips (scope = a chat): a search field
/// and the matching chats; returns the y below it.
fn picker(state: *runtime.AppState, x: f32, y_in: f32, w: f32) f32 {
    const s = scale();
    var y = y_in;
    const where = if (editor_ws.isEmpty()) "all workspaces" else workspaceLabel(state, editor_ws.slice());
    const hint = frameText(state, "Pick the chat: {s}'s crew chats and recent chats in {s}", .{ state.companion_controller.identity.name.slice(), if (where.len > 0) where else "this workspace" });
    _ = push(.{ .kind = .label, .rect = .{ .x = x, .y = y, .w = w, .h = META_H * s }, .text = truncate(state, .ui, META_FONT * s, w, hint), .tone = .subtle, .font = META_FONT * s });
    y += META_H * s + 4.0 * s;
    _ = push(.{ .kind = .search, .rect = .{ .x = x, .y = y, .w = w, .h = BODY_LINE_H * s + FIELD_PAD * 2.0 * s }, .action = .rule_field, .index = 1 });
    y += BODY_LINE_H * s + FIELD_PAD * 2.0 * s + 4.0 * s;
    var rows: [MAX_PICKS]Pick = undefined;
    const count = picks(state, &rows);
    if (count == 0) {
        _ = push(.{ .kind = .note, .rect = .{ .x = x, .y = y, .w = w, .h = META_H * s }, .text = if (search.value().len > 0) "No chats match." else "No chats here yet.", .tone = .subtle, .font = META_FONT * s });
        return y + META_H * s + 8.0 * s;
    }
    pick_index = @min(pick_index, count - 1);
    for (rows[0..count], 0..) |row, index| {
        const label = if (row.where.len > 0)
            frameText(state, "{s}{s} · {s}", .{ if (row.crew) "Crew · " else "", row.title, row.where })
        else
            frameText(state, "{s}{s}", .{ if (row.crew) "Crew · " else "", row.title });
        const chosen = editor_thread.eql(row.thread_id) and editor_ws.eql(row.workspace_id);
        _ = push(.{ .kind = .pick, .rect = .{ .x = x, .y = y, .w = w, .h = PICK_ROW_H * s }, .text = truncate(state, .ui, BODY_FONT * s, w - 30.0 * s, label), .action = .rule_pick, .index = index, .on = chosen, .hot = index == pick_index, .font = BODY_FONT * s });
        y += PICK_ROW_H * s + 2.0 * s;
    }
    return y + 8.0 * s;
}

/// One chat the picker offers. Slices borrow app state for this frame.
pub const Pick = struct { workspace_id: []const u8, thread_id: []const u8, title: []const u8, where: []const u8, crew: bool, recency: i64 = 0 };

/// The companion's crew chats, then recent chats in the chosen workspace
/// (all workspaces when none is chosen), filtered by the search text
/// (title or workspace, case-insensitive). The Companions home is skipped.
pub fn picks(state: *runtime.AppState, out: *[MAX_PICKS]Pick) usize {
    const query = std.mem.trim(u8, search.value(), " ");
    var count: usize = 0;
    const companion = &state.companion_controller;
    for (companion.crew[0..companion.crew_count]) |*row| {
        if (count == out.len) return count;
        const workspace_id = row.workspace_id.slice();
        const thread_id = row.thread_id.slice();
        if (thread_id.len == 0 or std.mem.eql(u8, workspace_id, companion_roster.HOME_WORKSPACE_ID)) continue;
        const where = workspaceLabel(state, workspace_id);
        const title = if (findThread(state, workspace_id, thread_id)) |ref|
            threadTitle(state.project_controller.projects.items[ref.project_index].threads.items[ref.thread_index])
        else if (row.title.slice().len > 0) row.title.slice() else "Untitled chat";
        if (!pickMatches(query, title, where)) continue;
        if (containsPick(out[0..count], workspace_id, thread_id)) continue;
        out[count] = .{ .workspace_id = workspace_id, .thread_id = thread_id, .title = title, .where = where, .crew = true };
        count += 1;
    }
    var candidates: [MAX_PICK_CANDIDATES]Pick = undefined;
    var total: usize = 0;
    for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, companion_roster.HOME_WORKSPACE_ID)) continue;
        if (!editor_ws.isEmpty() and !editor_ws.eql(project.id)) continue;
        for (project.threads.items) |*thread| {
            if (total == candidates.len) break;
            if (thread.archived or chat_types.isSubagentLocalThreadId(thread.local_thread_id)) continue;
            const title = threadTitle(thread);
            if (!pickMatches(query, title, project.label)) continue;
            if (containsPick(out[0..count], project.id, thread.local_thread_id)) continue;
            candidates[total] = .{ .workspace_id = project.id, .thread_id = thread.local_thread_id, .title = title, .where = project.label, .crew = false, .recency = thread.last_activity_at };
            total += 1;
        }
    }
    std.mem.sort(Pick, candidates[0..total], {}, struct {
        fn newer(_: void, a: Pick, b: Pick) bool {
            return a.recency > b.recency;
        }
    }.newer);
    for (candidates[0..total]) |candidate| {
        if (count == out.len) break;
        out[count] = candidate;
        count += 1;
    }
    return count;
}

fn threadTitle(thread: anytype) []const u8 {
    return if (thread.title.len > 0) thread.title else "Untitled chat";
}

fn containsPick(list: []const Pick, workspace_id: []const u8, thread_id: []const u8) bool {
    for (list) |row| {
        if (std.mem.eql(u8, row.workspace_id, workspace_id) and std.mem.eql(u8, row.thread_id, thread_id)) return true;
    }
    return false;
}

fn pickMatches(query: []const u8, title: []const u8, where: []const u8) bool {
    if (query.len == 0) return true;
    return std.ascii.findIgnoreCase(title, query) != null or std.ascii.findIgnoreCase(where, query) != null;
}

/// Up/Down (or Left/Right) on the picker move its highlighted row.
pub fn movePick(state: *runtime.AppState, forward: bool) void {
    var rows: [MAX_PICKS]Pick = undefined;
    const count = picks(state, &rows);
    if (count == 0) return;
    pick_index = if (forward) @min(pick_index + 1, count - 1) else pick_index -| 1;
    state.markDirty();
}

/// Enter/Space on the picker: choose the highlighted chat.
pub fn pickHighlighted(state: *runtime.AppState) void {
    choosePick(state, pick_index);
}

fn choosePick(state: *runtime.AppState, index: usize) void {
    var rows: [MAX_PICKS]Pick = undefined;
    const count = picks(state, &rows);
    if (index >= count) return;
    pick_index = index;
    editor_scope = .thread;
    // Copy before touching the search: titles borrow app state, not it.
    editor_ws.set(rows[index].workspace_id);
    editor_thread.set(rows[index].thread_id);
    editor_note = "";
    state.markDirty();
}

// ---- scope -----------------------------------------------------------------------------

pub const Choice = struct { scope: store.Scope, workspace_id: []const u8 = "", thread_id: []const u8 = "", label: []const u8 };

/// Everywhere, each workspace (not the Companions home), and "A chat…"
/// (the picker below chooses which; the chip names it once chosen).
fn choices(state: *runtime.AppState, out: *[MAX_CHOICES]Choice) usize {
    out[0] = .{ .scope = .global, .label = "Everywhere" };
    var count: usize = 1;
    for (state.project_controller.projects.items) |*project| {
        if (count == MAX_CHOICES - 1) break;
        if (std.mem.eql(u8, project.id, companion_roster.HOME_WORKSPACE_ID)) continue;
        out[count] = .{ .scope = .workspace, .workspace_id = project.id, .label = project.label };
        count += 1;
    }
    out[count] = .{
        .scope = .thread,
        .workspace_id = editor_ws.slice(),
        .thread_id = editor_thread.slice(),
        .label = if (editor_scope == .thread and !editor_thread.isEmpty())
            frameText(state, "Chat · {s}", .{scopeLabel(state, .thread, editor_ws.slice(), editor_thread.slice())})
        else
            "A chat…",
    };
    count += 1;
    return count;
}

fn choiceSelected(choice: Choice) bool {
    if (choice.scope != editor_scope) return false;
    return switch (choice.scope) {
        .global => true,
        .workspace => editor_ws.eql(choice.workspace_id),
        .thread => true,
    };
}

fn selectChoice(state: *runtime.AppState, index: usize) void {
    var options: [MAX_CHOICES]Choice = undefined;
    const count = choices(state, &options);
    if (index >= count) return;
    const choice = options[index];
    // The chat choice keeps the workspace as the picker's filter.
    var ws: store.Ref = .{};
    ws.set(choice.workspace_id);
    var thread: store.Ref = .{};
    thread.set(choice.thread_id);
    if (choice.scope != .thread) pick_index = 0;
    editor_scope = choice.scope;
    editor_ws = ws;
    editor_thread = thread;
}

fn selectedChoice(state: *runtime.AppState) ?usize {
    var options: [MAX_CHOICES]Choice = undefined;
    const count = choices(state, &options);
    for (options[0..count], 0..) |choice, index| if (choiceSelected(choice)) return index;
    return null;
}

/// "Everywhere", the workspace's label, or the chat's title (ids resolved
/// against the loaded workspaces; unknown ones read generically).
pub fn scopeLabel(state: *runtime.AppState, scope: store.Scope, workspace_id: []const u8, thread_id: []const u8) []const u8 {
    return switch (scope) {
        .global => "Everywhere",
        .workspace => if (findProject(state, workspace_id)) |project| project.label else "A workspace that is not open",
        .thread => blk: {
            const project = findProject(state, workspace_id) orelse break :blk "A chat that is not open";
            for (project.threads.items) |*thread| {
                if (std.mem.eql(u8, thread.local_thread_id, thread_id)) break :blk if (thread.title.len > 0) thread.title else "Untitled chat";
            }
            break :blk frameText(state, "A chat in {s}", .{project.label});
        },
    };
}

/// A rule's scope label; the daemon's `scope_label` when its ids are not loaded here.
fn ruleScopeLabel(state: *runtime.AppState, rule: *const store.Rule) []const u8 {
    const resolved = switch (rule.scope) {
        .global => true,
        .workspace => findProject(state, rule.workspace_id.slice()) != null,
        .thread => findThread(state, rule.workspace_id.slice(), rule.thread_id.slice()) != null,
    };
    if (!resolved and !rule.scope_label.isEmpty()) return rule.scope_label.slice();
    return scopeLabel(state, rule.scope, rule.workspace_id.slice(), rule.thread_id.slice());
}

fn findProject(state: *runtime.AppState, workspace_id: []const u8) ?*runtime.Project {
    if (workspace_id.len == 0) return null;
    for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, workspace_id)) return project;
    }
    return null;
}

fn workspaceLabel(state: *runtime.AppState, workspace_id: []const u8) []const u8 {
    return if (findProject(state, workspace_id)) |project| project.label else "";
}

const ThreadRef = struct { project_index: usize, thread_index: usize };

fn findThread(state: *runtime.AppState, workspace_id: []const u8, thread_id: []const u8) ?ThreadRef {
    if (thread_id.len == 0) return null;
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        if (workspace_id.len > 0 and !std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (std.mem.eql(u8, thread.local_thread_id, thread_id)) return .{ .project_index = project_index, .thread_index = thread_index };
        }
    }
    return null;
}

/// The chat a rule's source message is in, when it is loaded here.
fn sourceThread(state: *runtime.AppState, rule: *const store.Rule) ?ThreadRef {
    if (!rule.source_thread_id.isEmpty()) return findThread(state, rule.source_workspace_id.slice(), rule.source_thread_id.slice());
    // No thread id: the companion's own chat holds the user's messages.
    const active = state.companion_roster.activeConst() orelse return null;
    return findThread(state, active.home_workspace_id.slice(), active.thread_id.slice());
}

// ---- inline chips ----------------------------------------------------------------------

/// "📌 Rule saved · <scope> — <text>" (updated / removed) for a rule tool
/// row, fitted to `max_w`. A removed rule's fields come from the row's result
/// (`removed`, newer daemons), else the loaded list, else rules seen earlier
/// this session.
pub fn chipLabel(state: *runtime.AppState, call: store.ToolCall, font: f32, max_w: f32) []const u8 {
    var scope = std.meta.stringToEnum(store.Scope, call.scope);
    var workspace_id = call.workspace_id;
    var thread_id = call.thread_id;
    var daemon_label = call.scope_label;
    var text_buf: [store.MAX_RULE_TEXT]u8 = undefined;
    var label_buf: [160]u8 = undefined;
    var body = unescape(call.text, &text_buf);
    if (call.id.len > 0) if (store.knownRule(call.id)) |rule| {
        if (scope == null) {
            scope = rule.scope;
            workspace_id = rule.workspace_id.slice();
            thread_id = rule.thread_id.slice();
            daemon_label = rule.scope_label.slice();
        }
        if (body.len == 0) body = rule.text.slice();
    };
    const verb = switch (call.action) {
        .saved => "📌 Rule saved",
        .updated => "📌 Rule updated",
        .removed => "📌 Rule removed",
    };
    // Ids this client has not loaded read as the daemon's label when it sent one.
    const resolved = if (scope) |value| switch (value) {
        .global => true,
        .workspace => findProject(state, workspace_id) != null,
        .thread => findThread(state, workspace_id, thread_id) != null,
    } else false;
    const where: []const u8 = if (scope != null and !resolved and daemon_label.len > 0)
        unescape(daemon_label, &label_buf)
    else if (scope) |value| scopeLabel(state, value, workspace_id, thread_id) else if (call.action == .saved) "Everywhere" else "";
    const full = frameText(state, "{s}{s}{s}{s}{s}", .{ verb, if (where.len > 0) " · " else "", where, if (body.len > 0) " — " else "", body });
    return truncate(state, .ui, font, max_w, full);
}

/// Decodes the common JSON escapes (display only).
fn unescape(raw: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len and len < out.len) : (index += 1) {
        var byte = raw[index];
        if (byte == '\\' and index + 1 < raw.len) {
            index += 1;
            byte = switch (raw[index]) {
                'n', 'r', 't' => ' ',
                else => raw[index],
            };
        }
        out[len] = byte;
        len += 1;
    }
    return out[0..len];
}

// ---- text helpers ----------------------------------------------------------------------

/// Measured greedy wrap into byte ranges of `text`. `trim` drops the spaces
/// at line breaks (display); the field keeps contiguous ranges for its caret.
pub fn wrap(text: []const u8, width: f32, role: palette.FontRole, font: f32, out: []Range, trim: bool) usize {
    var count: usize = 0;
    var start: usize = 0;
    while (start < text.len and count < out.len) {
        const rest = text[start..];
        var end = start + lineBreak(rest, width, role, font);
        if (count == out.len - 1) end = text.len;
        var shown_end = end;
        if (trim) while (shown_end > start and text[shown_end - 1] == ' ') {
            shown_end -= 1;
        };
        out[count] = .{ .start = start, .end = shown_end };
        count += 1;
        start = end;
        if (trim) while (start < text.len and text[start] == ' ') {
            start += 1;
        };
    }
    if (count == 0) {
        out[0] = .{ .start = 0, .end = 0 };
        count = 1;
    }
    return count;
}

/// Bytes of `text` that fit in `width`, broken after a space when possible.
fn lineBreak(text: []const u8, width: f32, role: palette.FontRole, font: f32) usize {
    if (text.len == 0 or textWidth(role, font, text) <= width) return text.len;
    // Largest prefix that fits (binary search over byte counts).
    var low: usize = 0;
    var high: usize = text.len;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        const at = utf8Floor(text, mid);
        if (at > 0 and textWidth(role, font, text[0..at]) <= width) low = mid else high = mid - 1;
    }
    const best = utf8Floor(text, low);
    if (best == 0) return text_edit.nextBoundary(text, 0);
    if (std.mem.lastIndexOfScalar(u8, text[0..best], ' ')) |space| {
        if (space > 0) return space + 1;
    }
    return best;
}

fn utf8Floor(text: []const u8, index: usize) usize {
    var at = @min(index, text.len);
    while (at > 0 and at < text.len and (text[at] & 0xC0) == 0x80) at -= 1;
    return at;
}

pub fn truncate(state: *runtime.AppState, role: palette.FontRole, font: f32, max_w: f32, text: []const u8) []const u8 {
    if (textWidth(role, font, text) <= max_w) return text;
    const ellipsis = "…";
    var end = text.len;
    while (end > 0) {
        end = utf8Floor(text, end - 1);
        const candidate = frameText(state, "{s}{s}", .{ text[0..end], ellipsis });
        if (textWidth(role, font, candidate) <= max_w) return candidate;
    }
    return ellipsis;
}

pub fn ago(state: *runtime.AppState, ts_ms: i64) []const u8 {
    if (ts_ms <= 0) return "";
    const minutes = @divFloor(@max(platform_runtime.unixTimestampMs() - ts_ms, 0), std.time.ms_per_min);
    if (minutes < 1) return "just now";
    if (minutes < 60) return frameText(state, "{d}m ago", .{minutes});
    if (minutes < 24 * 60) return frameText(state, "{d}h ago", .{@divFloor(minutes, 60)});
    return frameText(state, "{d}d ago", .{@divFloor(minutes, 24 * 60)});
}

const FieldLines = struct { ranges: [MAX_TEXT_LINES]Range = undefined, count: usize = 0 };

fn fieldLines(inner_w: f32) FieldLines {
    const s = scale();
    var lines: FieldLines = .{};
    lines.count = wrap(field.value(), inner_w - FIELD_PAD * 2.0 * s, .ui, BODY_FONT * s, &lines.ranges, false);
    return lines;
}

/// Field rows shown: the caret's line stays visible when the text runs long.
fn fieldFirstLine(lines: *const FieldLines) usize {
    if (lines.count <= MAX_FIELD_LINES) return 0;
    const caret_line = caretLine(lines);
    return @min(caret_line -| (MAX_FIELD_LINES - 1), lines.count - MAX_FIELD_LINES);
}

fn caretLine(lines: *const FieldLines) usize {
    var line: usize = 0;
    for (lines.ranges[0..lines.count], 0..) |range, index| {
        if (field.cursor >= range.start) line = index;
    }
    return line;
}

fn fieldOffsetAt(rect: palette.Rect, x: f32, y: f32) usize {
    const s = scale();
    const lines = fieldLines(rect.w);
    const first = fieldFirstLine(&lines);
    const row_f = @floor((y - rect.y - FIELD_PAD * s) / (BODY_LINE_H * s));
    const row: usize = if (row_f <= 0.0) 0 else @intFromFloat(row_f);
    const line = @min(first + row, lines.count - 1);
    const range = lines.ranges[line];
    const text = field.value();
    return range.start + text_edit.offsetAtX(text[range.start..range.end], x - rect.x - FIELD_PAD * s, BODY_FONT * s, measure);
}

/// Horizontal scroll of the search text so its caret stays inside `inner_w`.
fn searchShift(inner_w: f32) f32 {
    const caret_x = text_measure.textPrefixWidth(.ui, search.value(), BODY_FONT * scale(), search.cursor);
    return @max(caret_x - inner_w + 2.0 * scale(), 0.0);
}

fn searchOffsetAt(rect: palette.Rect, x: f32) usize {
    const s = scale();
    const inner_w = rect.w - FIELD_PAD * 2.0 * s;
    return text_edit.offsetAtX(search.value(), x - rect.x - FIELD_PAD * s + searchShift(inner_w), BODY_FONT * s, measure);
}

fn measure(font: f32, text: []const u8, end: usize) f32 {
    return text_measure.textPrefixWidth(.ui, text, font, end);
}

// ---- hits and keyboard -----------------------------------------------------------------

/// Registers the tab's hits (clipped to `body`) and its keyboard stops
/// (unclipped, so focus can reach controls scrolled out of view).
pub fn registerHits(state: *runtime.AppState, body: palette.Rect) void {
    const companion = &state.companion_controller;
    for (build(state, body)) |element| {
        const action = element.action orelse continue;
        const visible = intersect(element.rect, body);
        if (visible.w > 0.0 and visible.h > 0.0) companion.addIndexedHit(visible, action, element.index);
        // Scope chips are one stop (arrows choose); it sits on the chosen chip.
        // The picker's rows likewise: one stop on the highlighted row.
        if (action == .rule_scope and !element.on) continue;
        if (action == .rule_pick and !element.hot) continue;
        addStop(companion, element.rect, action, if (action == .rule_scope or action == .rule_pick) 0 else element.index);
    }
}

pub fn addStop(companion: *controller, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (companion.main_stop_count >= companion.main_stops.len or rect.w <= 0.0 or rect.h <= 0.0) return;
    companion.main_stops[companion.main_stop_count] = .{ .action = action, .index = index, .rect = rect };
    companion.main_stop_count += 1;
}

/// A right-panel control that never scrolls: its hit and its keyboard stop.
pub fn addControl(companion: *controller, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    companion.addIndexedHit(rect, action, index);
    addStop(companion, rect, action, index);
}

/// Hands the keyboard from a text field back to the tab's stops: its own
/// stop, or the one before or after it.
pub fn focusStop(companion: *controller, action: controller.HitAction, index: usize, move: enum { same, next, previous }) void {
    const stops = companion.main_stops[0..companion.main_stop_count];
    for (stops, 0..) |stop, position| {
        if (stop.action != action or stop.index != index) continue;
        companion.main_focus = stops[
            switch (move) {
                .same => position,
                .next => (position + 1) % stops.len,
                .previous => (position + stops.len - 1) % stops.len,
            }
        ];
        companion.main_focus_visible = true;
        return;
    }
}

pub fn isControl(action: controller.HitAction) bool {
    return action == .rule_control or action == .rule_field or action == .rule_scope or action == .rule_pick;
}

/// Scrolls so a focused control (keyboard) is inside `body`.
pub fn revealFocus(rect: palette.Rect, body: palette.Rect) void {
    const margin = 8.0 * scale();
    if (rect.y < body.y) {
        scroll_y -= body.y - rect.y + margin;
    } else if (rect.y + rect.h > body.y + body.h) {
        scroll_y += rect.y + rect.h - (body.y + body.h) + margin;
    }
    scroll_y = @max(scroll_y, 0.0);
}

pub fn scrollBy(delta: f32) void {
    scroll_y = @max(scroll_y + delta, 0.0);
}

/// A click on a Rules control (`x`/`y` place the caret in the field).
pub fn press(state: *runtime.AppState, body: palette.Rect, action: controller.HitAction, index: usize, x: f32, y: f32, clicks: u8) void {
    if (action != .rule_field) {
        field_focused = false;
        search_focused = false;
        return activate(state, action, index);
    }
    if (index == 1) return pressSearch(state, body, x, clicks);
    const rect = for (build(state, body)) |element| {
        if (element.kind == .field) break element.rect;
    } else return;
    focusField(state);
    const offset = fieldOffsetAt(rect, x, y);
    if (clicks >= 3) {
        field.selectAll();
    } else if (clicks == 2) {
        field.selectWordAt(offset);
    } else {
        field.moveTo(offset, false);
        field.anchor = offset;
        field_dragging = true;
    }
    state.markDirty();
}

fn pressSearch(state: *runtime.AppState, body: palette.Rect, x: f32, clicks: u8) void {
    const rect = for (build(state, body)) |element| {
        if (element.kind == .search) break element.rect;
    } else return;
    focusSearch(state);
    const offset = searchOffsetAt(rect, x);
    if (clicks >= 2) {
        if (clicks >= 3) search.selectAll() else search.selectWordAt(offset);
    } else {
        search.moveTo(offset, false);
        search.anchor = offset;
        search_dragging = true;
    }
    state.markDirty();
}

/// Extends a field drag selection.
pub fn dragField(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32) bool {
    if (search_dragging) {
        const rect = for (build(state, body)) |element| {
            if (element.kind == .search) break element.rect;
        } else return false;
        search.moveTo(searchOffsetAt(rect, x), true);
        state.markDirty();
        return true;
    }
    if (!field_dragging) return false;
    const rect = for (build(state, body)) |element| {
        if (element.kind == .field) break element.rect;
    } else return false;
    field.moveTo(fieldOffsetAt(rect, x, y), true);
    state.markDirty();
    return true;
}

pub fn endFieldDrag() bool {
    if (!field_dragging and !search_dragging) return false;
    field_dragging = false;
    search_dragging = false;
    return true;
}

/// Enter/Space on a stop, or a click: the same action.
pub fn activate(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    defer state.markDirty();
    switch (action) {
        .rule_field => if (index == 1) focusSearch(state) else focusField(state),
        .rule_scope => selectChoice(state, index),
        .rule_pick => choosePick(state, index),
        .rule_control => {
            const target = decode(index);
            if (target.control != .delete) confirm_delete = .{};
            const pref_path = state.storage.pref_path;
            switch (target.control) {
                .add => openEditor(state, null),
                .edit => if (target.item < store.rules().len) openEditor(state, &store.rules()[target.item]),
                .delete => {
                    if (target.item >= store.rules().len) return;
                    const rule = &store.rules()[target.item];
                    if (!confirm_delete.eql(rule.id.slice())) {
                        confirm_delete.set(rule.id.slice());
                        return;
                    }
                    var id: store.Id = .{};
                    id.set(rule.id.slice());
                    confirm_delete = .{};
                    if (editor_id.eql(id.slice())) closeEditor();
                    if (!store.delete(pref_path, id.slice())) state.setSidebarNotice("Too many rule changes at once. Try again in a moment.");
                },
                .source => if (target.item < store.rules().len) {
                    const rule = &store.rules()[target.item];
                    const where = sourceThread(state, rule) orelse {
                        state.setSidebarNotice("That message's chat is not open on this computer.");
                        return;
                    };
                    // Open the chat, then scroll to and highlight the message
                    // (the transcript pages it in, or says it could not).
                    const project = &state.project_controller.projects.items[where.project_index];
                    const thread = &project.threads.items[where.thread_index];
                    if (!rule.source_message_id.isEmpty()) companion_transcript.requestReveal(project.id, thread.local_thread_id, rule.source_message_id.slice());
                    state.selectThreadForProject(where.project_index, where.thread_index);
                },
                .done, .drop => if (target.item < store.commitments().len) {
                    const item = &store.commitments()[target.item];
                    if (!store.resolveCommitment(pref_path, item.id.slice(), if (target.control == .done) .done else .dropped, platform_runtime.unixTimestampMs())) {
                        state.setSidebarNotice("Too many changes at once. Try again in a moment.");
                    }
                },
                .resolved => resolved_open = !resolved_open,
                .cancel => closeEditor(),
                .save => save(state),
                .flag => if (target.item < editor_flags.len) {
                    editor_flags[target.item] = !editor_flags[target.item];
                },
            }
        },
        else => {},
    }
}

fn focusField(state: *runtime.AppState) void {
    field_focused = true;
    search_focused = false;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    const companion = &state.companion_controller;
    companion.main_focus = null;
    companion.main_focus_visible = false;
}

fn focusSearch(state: *runtime.AppState) void {
    search_focused = true;
    field_focused = false;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    const companion = &state.companion_controller;
    companion.main_focus = null;
    companion.main_focus_visible = false;
}

fn openEditor(state: *runtime.AppState, rule: ?*const store.Rule) void {
    editor_open = true;
    editor_note = "";
    editor_id = .{};
    editor_scope = .global;
    editor_ws = .{};
    editor_thread = .{};
    editor_flags = .{ false, false, false };
    field.setText(state.allocator, "") catch {};
    search.clear();
    pick_index = 0;
    if (rule) |value| {
        editor_id.set(value.id.slice());
        editor_scope = value.scope;
        editor_ws.set(value.workspace_id.slice());
        editor_thread.set(value.thread_id.slice());
        editor_flags = .{ value.manual_only, value.no_watch, value.no_link };
        field.setText(state.allocator, value.text.slice()) catch {};
    } else {
        scroll_y = 0.0;
    }
    field.moveTo(field.value().len, false);
    focusField(state);
}

fn closeEditor() void {
    editor_open = false;
    editor_id = .{};
    editor_note = "";
    field_focused = false;
    field_dragging = false;
    search_focused = false;
    search_dragging = false;
    field.clear();
    search.clear();
}

fn save(state: *runtime.AppState) void {
    const text = std.mem.trim(u8, field.value(), " ");
    if (text.len == 0) {
        editor_note = "Write the rule first.";
        return;
    }
    if (editor_scope == .thread and editor_thread.isEmpty()) {
        editor_note = "Pick the chat this rule is for.";
        return;
    }
    const ok = store.upsert(state.storage.pref_path, .{
        .id = editor_id.slice(),
        .scope = editor_scope,
        .workspace_id = editor_ws.slice(),
        .thread_id = editor_thread.slice(),
        .text = text,
        .manual_only = editor_flags[0],
        .no_watch = editor_flags[1],
        .no_link = editor_flags[2],
    });
    if (!ok) {
        editor_note = "Too many rule changes at once. Try again in a moment.";
        return;
    }
    closeEditor();
}

/// Left/Right on the focused scope group pick the previous / next scope.
pub fn moveScope(state: *runtime.AppState, forward: bool) void {
    var options: [MAX_CHOICES]Choice = undefined;
    const count = choices(state, &options);
    const current = selectedChoice(state) orelse 0;
    selectChoice(state, if (forward) (current + 1) % count else (current + count - 1) % count);
    state.markDirty();
}

/// Escape while a Rules control has focus closes the editor (else false).
pub fn cancelEditorFromKeyboard(state: *runtime.AppState) bool {
    if (!editor_open) return false;
    closeEditor();
    state.markDirty();
    return true;
}

/// Keys for the focused text field: editing, Enter saves, Escape cancels,
/// Tab / Shift+Tab move on through the main view's stops.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (search_focused and event.down) return handleSearchKeyDown(state, event);
    if (!field_focused or !event.down) return false;
    if (!wantsTextInput(state)) {
        field_focused = false;
        return false;
    }
    switch (event.key) {
        .escape => {
            closeEditor();
            state.markDirty();
            return true;
        },
        .@"return", .kp_enter => {
            save(state);
            state.markDirty();
            return true;
        },
        .tab => {
            const companion = &state.companion_controller;
            field_focused = false;
            const stops = companion.main_stops[0..companion.main_stop_count];
            for (stops, 0..) |stop, position| {
                if (stop.action != .rule_field or stop.index != 0) continue;
                const next = if (event.mod.shift) (position + stops.len - 1) % stops.len else (position + 1) % stops.len;
                companion.main_focus = stops[next];
                companion.main_focus_visible = true;
                break;
            }
            state.markDirty();
            return true;
        },
        else => {},
    }
    const chord = event.mod.primary() or event.mod.alt;
    const result = field.handleKeyWithClipboard(state, event.key, event.mod) catch return true;
    if (result == .unhandled and chord) return false;
    if (result == .changed) editor_note = "";
    state.markDirty();
    return true;
}

/// Keys for the chat search: editing, Up/Down move the highlighted chat,
/// Enter picks it, Escape cancels the editor, Tab moves on.
fn handleSearchKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!wantsTextInput(state) or editor_scope != .thread) {
        search_focused = false;
        return false;
    }
    switch (event.key) {
        .escape => {
            closeEditor();
            state.markDirty();
            return true;
        },
        .up, .down => {
            movePick(state, event.key == .down);
            return true;
        },
        .@"return", .kp_enter => {
            pickHighlighted(state);
            return true;
        },
        .tab => {
            const companion = &state.companion_controller;
            search_focused = false;
            const stops = companion.main_stops[0..companion.main_stop_count];
            for (stops, 0..) |stop, position| {
                if (stop.action != .rule_field or stop.index != 1) continue;
                const next = if (event.mod.shift) (position + stops.len - 1) % stops.len else (position + 1) % stops.len;
                companion.main_focus = stops[next];
                companion.main_focus_visible = true;
                break;
            }
            state.markDirty();
            return true;
        },
        else => {},
    }
    const chord = event.mod.primary() or event.mod.alt;
    const result = search.handleKeyWithClipboard(state, event.key, event.mod) catch return true;
    if (result == .unhandled and chord) return false;
    if (result == .changed) pick_index = 0;
    state.markDirty();
    return true;
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!wantsTextInput(state)) return false;
    if (search_focused) {
        if (search.insert(state.allocator, text) catch false) pick_index = 0;
        state.markDirty();
        return true;
    }
    if (field.insert(state.allocator, text) catch false) editor_note = "";
    state.markDirty();
    return true;
}

// ---- selectable text routing -----------------------------------------------------------

fn pointerAllowed(state: *const runtime.AppState) bool {
    return state.isCompanionEnabled() and state.companion_controller.menu == .none and state.companion_controller.full_tab == .rules;
}

pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!selection.ownsPointer() and !pointerAllowed(state)) return false;
    if (selection.handleMouseButton(state, x, y, button, down, clicks)) {
        if (down) blurField();
        return true;
    }
    return false;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    return selection.dragTo(state, x, y);
}

pub fn handleKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down or !pointerAllowed(state) or field_focused or search_focused) return false;
    return selection.handleKey(state, event);
}

pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!selection.ownsPointer() and !pointerAllowed(state)) return null;
    return selection.systemCursorAt(x, y);
}

// ---- drawing ---------------------------------------------------------------------------

/// Draws the tab into `body` (clipped).
pub fn render(state: *runtime.AppState, body: palette.Rect) void {
    const s = scale();
    const chrome = theme.companionChrome();
    selection.beginFrame(body);
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const hover_ok = state.companion_controller.menu == .none;
    for (build(state, body)) |element| {
        if (element.rect.y > body.y + body.h or element.rect.y + element.rect.h < body.y) continue;
        const hovered = hover_ok and element.action != null and contains(intersect(element.rect, body), mx, my);
        switch (element.kind) {
            .heading => drawText(state, element.rect, element.text, chrome.text_subtle, HEADING_FONT * s, .ui_bold, body),
            .card => {
                const accent = element.tone == .accent;
                const fill = opaqueOver(chrome.surface, theme.withAlpha(chrome.text, if (element.on) 4 else 8));
                const stroke = if (accent) opaqueOver(chrome.surface, theme.withAlpha(chrome.accent, 150)) else chrome.hairline;
                panel(state, element.rect, fill, stroke, CARD_RADIUS * s, body);
            },
            .label => drawText(state, element.rect, element.text, toneColor(element.tone), element.font, if (element.tone == .muted) .ui_bold else .ui, body),
            .note => drawText(state, element.rect, element.text, toneColor(element.tone), element.font, .ui, body),
            .text_line => {
                selection.recordLine(state, element.block, element.rect, element.text, element.font, body);
                drawText(state, element.rect, element.text, toneColor(element.tone), element.font, .ui, body);
            },
            .pill => {
                panel(state, element.rect, opaqueOver(chrome.surface, theme.withAlpha(chrome.warning, 36)), opaqueOver(chrome.surface, theme.withAlpha(chrome.warning, 120)), element.rect.h * 0.5, body);
                centered(state, element.rect, element.text, chrome.warning, PILL_FONT * s, body);
            },
            .link => {
                drawText(state, element.rect, element.text, if (hovered) chrome.accent_hi else chrome.accent, element.font, .ui, body);
                if (hovered) {
                    const stroke = @max(@round(s), 1.0);
                    fillRect(state, .{ .x = element.rect.x, .y = @round(element.rect.y + element.rect.h - stroke), .w = textWidth(.ui, element.font, element.text), .h = stroke }, chrome.accent_hi, body);
                }
            },
            .button => drawButton(state, element.rect, element.text, element.tone, element.on, hovered, body),
            .chip => drawChip(state, element.rect, element.text, element.on, hovered, body),
            .field => renderField(state, element.rect, body),
            .search => renderSearch(state, element.rect, body),
            .pick => {
                const fill = if (element.on) opaqueOver(chrome.surface, chrome.menu_selected) else if (hovered or element.hot) opaqueOver(chrome.surface, chrome.menu_hover) else chrome.surface;
                panel(state, element.rect, fill, if (element.on) chrome.accent else chrome.hairline, 7.0 * s, body);
                const mark = if (element.on) "✓" else "";
                drawText(state, .{ .x = element.rect.x + 8.0 * s, .y = element.rect.y + (element.rect.h - BODY_LINE_H * s) * 0.5, .w = 14.0 * s, .h = BODY_LINE_H * s }, mark, chrome.accent, element.font, .ui_bold, body);
                drawText(state, .{ .x = element.rect.x + 24.0 * s, .y = element.rect.y + (element.rect.h - BODY_LINE_H * s) * 0.5, .w = element.rect.w - 30.0 * s, .h = BODY_LINE_H * s }, element.text, if (element.on or hovered or element.hot) chrome.text else chrome.text_muted, element.font, .ui, body);
            },
        }
    }
    selection.drawMenu(state);
}

fn drawButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, tone: Tone, armed: bool, hovered: bool, clip: palette.Rect) void {
    const s = scale();
    const chrome = theme.companionChrome();
    const primary = tone == .primary or (armed and tone == .danger);
    const fill = if (armed and tone == .danger) chrome.danger else if (primary) chrome.accent else if (hovered) opaqueOver(chrome.surface, chrome.menu_hover) else chrome.surface;
    panel(state, rect, fill, if (primary) fill else chrome.border, 7.0 * s, clip);
    const label_color = if (primary) chrome.accent_fg else switch (tone) {
        .danger => chrome.danger,
        .accent => chrome.accent,
        .muted => chrome.text_muted,
        else => chrome.text,
    };
    centered(state, rect, label, label_color, BUTTON_FONT * s, clip);
}

fn drawChip(state: *runtime.AppState, rect: palette.Rect, label: []const u8, on: bool, hovered: bool, clip: palette.Rect) void {
    const chrome = theme.companionChrome();
    const fill = if (on) opaqueOver(chrome.surface, chrome.menu_selected) else if (hovered) opaqueOver(chrome.surface, chrome.menu_hover) else chrome.surface;
    panel(state, rect, fill, if (on) chrome.accent else chrome.hairline, rect.h * 0.5, clip);
    centered(state, rect, label, if (on or hovered) chrome.text else chrome.text_muted, BUTTON_FONT * scale(), clip);
}

fn hoveredAt(state: *const runtime.AppState, rect: palette.Rect) bool {
    return state.companion_controller.menu == .none and contains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
}

/// Button and chip in the panel's style for the other right-panel tabs.
pub fn panelButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, tone: Tone, clip: palette.Rect) void {
    drawButton(state, rect, label, tone, false, hoveredAt(state, rect), clip);
}

pub fn panelChip(state: *runtime.AppState, rect: palette.Rect, label: []const u8, on: bool, clip: palette.Rect) void {
    drawChip(state, rect, label, on, hoveredAt(state, rect), clip);
}

/// A muted, wrapped message in place of a tab's content.
pub fn panelMessage(state: *runtime.AppState, body: palette.Rect, text: []const u8) void {
    const s = scale();
    var ranges: [MAX_TEXT_LINES]Range = undefined;
    const count = wrap(text, body.w, .ui, BODY_FONT * s, &ranges, true);
    for (ranges[0..count], 0..) |range, index| {
        drawText(state, .{ .x = body.x, .y = body.y + @as(f32, @floatFromInt(index)) * BODY_LINE_H * s, .w = body.w, .h = BODY_LINE_H * s }, text[range.start..range.end], theme.companionChrome().text_muted, BODY_FONT * s, .ui, body);
    }
}

fn renderField(state: *runtime.AppState, box: palette.Rect, clip: palette.Rect) void {
    const s = scale();
    const chrome = theme.companionChrome();
    panel(state, box, chrome.surface_deep, if (field_focused) chrome.accent else chrome.border, 8.0 * s, clip);
    const inner = intersect(.{ .x = box.x + FIELD_PAD * s, .y = box.y + FIELD_PAD * s, .w = box.w - FIELD_PAD * 2.0 * s, .h = box.h - FIELD_PAD * 2.0 * s }, clip);
    const value = field.value();
    const font = BODY_FONT * s;
    const x0 = box.x + FIELD_PAD * s;
    if (value.len == 0 and !field_focused) {
        drawText(state, .{ .x = x0, .y = box.y + FIELD_PAD * s, .w = inner.w, .h = BODY_LINE_H * s }, "e.g. Manual checks only, no watch or Crew link", chrome.text_subtle, font, .ui, inner);
    }
    const lines = fieldLines(box.w);
    const first = fieldFirstLine(&lines);
    const chosen = field.selection();
    const last = @min(first + MAX_FIELD_LINES, lines.count);
    for (lines.ranges[first..last], first..) |range, line| {
        const y = box.y + FIELD_PAD * s + @as(f32, @floatFromInt(line - first)) * BODY_LINE_H * s;
        const segment = value[range.start..range.end];
        if (chosen) |sel| if (sel.end > range.start and sel.start < range.end) {
            const a = @max(sel.start, range.start) - range.start;
            const b = @min(sel.end, range.end) - range.start;
            const sx = x0 + text_measure.textPrefixWidth(.ui, segment, font, a);
            const ex = x0 + text_measure.textPrefixWidth(.ui, segment, font, b);
            fillRect(state, .{ .x = sx, .y = y, .w = @max(ex - sx, 3.0 * s), .h = BODY_LINE_H * s }, chrome.selection, inner);
        };
        drawText(state, .{ .x = x0, .y = y, .w = inner.w, .h = BODY_LINE_H * s }, segment, chrome.text, font, .ui, inner);
        if (field_focused and line == caretLine(&lines)) {
            const cx = x0 + text_measure.textPrefixWidth(.ui, segment, font, field.cursor - range.start);
            fillRect(state, .{ .x = @round(cx), .y = y + 1.0 * s, .w = @max(@round(s), 1.0), .h = BODY_LINE_H * s - 2.0 * s }, chrome.text, inner);
        }
    }
}

fn renderSearch(state: *runtime.AppState, box: palette.Rect, clip: palette.Rect) void {
    const s = scale();
    const chrome = theme.companionChrome();
    panel(state, box, chrome.surface_deep, if (search_focused) chrome.accent else chrome.border, 8.0 * s, clip);
    const inner = intersect(.{ .x = box.x + FIELD_PAD * s, .y = box.y + FIELD_PAD * s, .w = box.w - FIELD_PAD * 2.0 * s, .h = box.h - FIELD_PAD * 2.0 * s }, clip);
    const value = search.value();
    const font = BODY_FONT * s;
    const shift = searchShift(box.w - FIELD_PAD * 2.0 * s);
    const x0 = box.x + FIELD_PAD * s - shift;
    const y = box.y + FIELD_PAD * s;
    if (value.len == 0 and !search_focused) {
        drawText(state, .{ .x = box.x + FIELD_PAD * s, .y = y, .w = inner.w, .h = BODY_LINE_H * s }, "Search chats", chrome.text_subtle, font, .ui, inner);
    }
    if (search.selection()) |sel| {
        const sx = x0 + text_measure.textPrefixWidth(.ui, value, font, sel.start);
        const ex = x0 + text_measure.textPrefixWidth(.ui, value, font, sel.end);
        fillRect(state, .{ .x = sx, .y = y, .w = @max(ex - sx, 3.0 * s), .h = BODY_LINE_H * s }, chrome.selection, inner);
    }
    drawText(state, .{ .x = x0, .y = y, .w = inner.w + shift, .h = BODY_LINE_H * s }, value, chrome.text, font, .ui, inner);
    if (search_focused) {
        const cx = x0 + text_measure.textPrefixWidth(.ui, value, font, search.cursor);
        fillRect(state, .{ .x = @round(cx), .y = y + 1.0 * s, .w = @max(@round(s), 1.0), .h = BODY_LINE_H * s - 2.0 * s }, chrome.text, inner);
    }
}

pub fn toneColor(tone: Tone) [4]f32 {
    const chrome = theme.companionChrome();
    return switch (tone) {
        .normal => chrome.text,
        .muted => chrome.text_muted,
        .subtle => chrome.text_subtle,
        .accent, .primary => chrome.accent,
        .danger => chrome.danger,
        .warning => chrome.warning,
    };
}

pub fn opaqueOver(backdrop: [4]f32, layer: [4]f32) [4]f32 {
    return theme.mix(backdrop, .{ layer[0], layer[1], layer[2], 1.0 }, layer[3]);
}

fn color(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

pub fn drawText(state: *runtime.AppState, area: palette.Rect, value: []const u8, fill: [4]f32, font: f32, role: palette.FontRole, clip: palette.Rect) void {
    if (value.len == 0) return;
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    const visible = intersect(area, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    state.palette_overlay_batch.roleText(state.allocator, area, owned, color(fill), font, role, null, visible) catch |err| log.warn("failed to queue text: {s}", .{@errorName(err)});
}

pub fn centered(state: *runtime.AppState, area: palette.Rect, value: []const u8, fill: [4]f32, font: f32, clip: palette.Rect) void {
    const w = textWidth(.ui_bold, font, value);
    const h = font * 1.4;
    drawText(state, .{ .x = area.x + @max((area.w - w) * 0.5, 0.0), .y = area.y + @max((area.h - h) * 0.5, 0.0), .w = @min(w + 1.0, area.w), .h = @min(h, area.h) }, value, fill, font, .ui_bold, clip);
}

pub fn fillRect(state: *runtime.AppState, area: palette.Rect, fill: [4]f32, clip: palette.Rect) void {
    const visible = intersect(snapped(area), clip);
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    state.palette_overlay_batch.rect(state.allocator, visible, color(fill)) catch {};
}

/// One bordered surface: whole-pixel stroke and edges (crisp chrome); a
/// clipped panel draws the stroke as an underlay with the fill inset.
pub fn panel(state: *runtime.AppState, area: palette.Rect, fill: [4]f32, stroke: [4]f32, radius_in: f32, clip: palette.Rect) void {
    const box = snapped(area);
    if (box.w <= 0.0 or box.h <= 0.0) return;
    const visible = intersect(box, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    const width = @min(@max(@round(scale()), 1.0), @min(box.w, box.h) * 0.5);
    const radius = @min(radius_in, @min(box.w, box.h) * 0.5);
    const batch = &state.palette_overlay_batch;
    if (visible.w == box.w and visible.h == box.h) {
        batch.panel(state.allocator, box, color(fill), color(stroke), radius, width) catch {};
        return;
    }
    const inner: palette.Rect = .{ .x = box.x + width, .y = box.y + width, .w = @max(box.w - width * 2.0, 0.0), .h = @max(box.h - width * 2.0, 0.0) };
    batch.roundedRectClipped(state.allocator, box, color(stroke), radius, snapped(clip)) catch {};
    if (inner.w > 0.0 and inner.h > 0.0) batch.roundedRectClipped(state.allocator, inner, color(fill), @max(radius - width, 0.0), snapped(clip)) catch {};
}

pub fn snapped(area: palette.Rect) palette.Rect {
    const x = @round(area.x);
    const y = @round(area.y);
    return .{ .x = x, .y = y, .w = @max(@round(area.x + area.w) - x, 0.0), .h = @max(@round(area.y + area.h) - y, 0.0) };
}

pub fn contains(area: palette.Rect, x: f32, y: f32) bool {
    return area.w > 0.0 and area.h > 0.0 and x >= area.x and y >= area.y and x < area.x + area.w and y < area.y + area.h;
}

pub fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(@min(a.x + a.w, b.x + b.w) - x, 0.0), .h = @max(@min(a.y + a.h, b.y + b.h) - y, 0.0) };
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "rules panel control codes round-trip" {
    for ([_]Control{ .add, .edit, .delete, .source, .done, .drop, .resolved, .cancel, .save, .flag }) |control| {
        for ([_]usize{ 0, 1, 49, 63 }) |item| {
            const decoded = decode(code(control, item));
            try testing.expectEqual(control, decoded.control);
            try testing.expectEqual(item, decoded.item);
        }
    }
}
