//! "Report a bug" sheet: describe, review the drafted report, submit.
//!
//! A window-centred modal with four looks, one per phase of
//! `state/bug_report_controller.zig`: a description field, a waiting note,
//! the drafted issue (title and scrollable body) with an explicit Submit
//! button, and the created issue's link. The description field is drawn and
//! edited by layout.zig's shared modal text field; hits are appended to the
//! shared palette modal-hit list from `refreshPaletteModalHits`.
//!
//! Keyboard: Tab / Shift+Tab (and Left/Right between buttons) move through
//! the field and buttons; Enter or Space runs the focused button and Enter in
//! the field drafts; Up/Down/PageUp/PageDown/Home/End scroll the draft;
//! Escape closes. Every line of content (notes, draft, errors, the link) is
//! selectable text with a right-click Copy menu.

const std = @import("std");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const bug_report_controller = @import("../state/bug_report_controller.zig");
const settings_text = @import("settings_text_selection.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

const Control = bug_report_controller.Control;
const log = std.log.scoped(.native_shell);

const CARD_MARGIN_CSS: f32 = 24.0;
const CARD_PAD_CSS: f32 = 18.0;
const CARD_MIN_W_CSS: f32 = 420.0;
const CARD_MAX_W_CSS: f32 = 760.0;
const REVIEW_MAX_H_CSS: f32 = 700.0;
const TITLE_H_CSS: f32 = 26.0;
const LINE_H_CSS: f32 = 19.0;
const FIELD_H_CSS: f32 = 34.0;
const BUTTON_H_CSS: f32 = 32.0;
const BUTTON_PAD_X_CSS: f32 = 16.0;
const BUTTON_MIN_W_CSS: f32 = 84.0;
const GAP_CSS: f32 = 12.0;
const TITLE_FONT_CSS: f32 = 16.0;
const BODY_FONT_CSS: f32 = 13.0;
const BUTTON_FONT_CSS: f32 = 13.0;
/// Rows scrolled per wheel notch or arrow key.
const SCROLL_LINES: f32 = 3.0;
/// The shared selection layer holds 192 lines; leave room for the others.
const MAX_BODY_LINES: usize = 168;
const MAX_NOTE_LINES: usize = 6;
/// Text measured and drawn with the face the selection layer measures.
const TEXT_ROLE: palette.FontRole = .prose_bold;

/// Selectable text blocks (settings_text_selection ids).
const TEXT_NOTE: u32 = 60;
const TEXT_META: u32 = 61;
const TEXT_TITLE: u32 = 62;
const TEXT_BODY: u32 = 63;
const TEXT_ERROR: u32 = 64;
const TEXT_LINK: u32 = 65;

const SHEET_TITLE = "Report a bug";
pub const DESCRIBE_HINT = "What went wrong? (optional)";
const COMPOSE_NOTE = "Verde reads its own recent log lines, removes secrets and personal paths, and asks your default provider to triage them. You review the draft before anything is sent to GitHub.";
const DRAFTING_NOTE = "Collecting diagnostics and asking your default provider for a triage. This can take a minute or two. Closing stops waiting; the draft is still saved and listed by `verde bug-report list`.";
const SUBMIT_NOTE = "Submitting creates a public issue in JonathanRiche/verde.";

const Span = struct { start: usize, end: usize };

const Button = struct {
    control: Control,
    label: []const u8,
    rect: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 },
    primary: bool = false,
    enabled: bool = true,
};

const Notes = struct {
    spans: [MAX_NOTE_LINES]Span = undefined,
    count: usize = 0,
};

const Geometry = struct {
    card: palette.Rect,
    content_x: f32,
    content_w: f32,
    title_y: f32,
    note_y: f32,
    note: []const u8,
    note_lines: Notes,
    field: ?palette.Rect = null,
    meta_y: f32 = 0.0,
    draft_title_y: f32 = 0.0,
    body: ?palette.Rect = null,
    link_y: f32 = 0.0,
    error_y: f32 = 0.0,
    error_lines: Notes = .{},
    buttons: [3]Button = undefined,
    button_count: usize = 0,
};

/// Window size of the last hit pass (it runs every loop before input), for
/// the key, motion and cursor handlers that are not given one.
var frame_w: f32 = 0.0;
var frame_h: f32 = 0.0;

pub fn isOpen(state: *const runtime.AppState) bool {
    return state.bug_report.open();
}

/// The sheet takes input only when no modal drawn above it is open.
pub fn ownsInput(state: *const runtime.AppState) bool {
    return isOpen(state) and
        !state.command_controller.open and
        !state.settings_controller.modal_visible and
        !state.folder_browser.open and
        !state.custom_agent_form.open and
        !state.runtime_connections.wizard_open and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null;
}

fn scaled(value: f32) f32 {
    return theme.scaledUi(value);
}

// ---------------------------------------------------------------------------
// Layout

fn phaseNote(controller: *const bug_report_controller.State) []const u8 {
    return switch (controller.phase) {
        .closed => "",
        .compose => COMPOSE_NOTE,
        .drafting => DRAFTING_NOTE,
        .review, .submitting => SUBMIT_NOTE,
        .submitted => if (controller.already_submitted)
            "This report was already filed. Nothing new was created."
        else
            "Issue created in JonathanRiche/verde.",
    };
}

fn phaseButtons(controller: *const bug_report_controller.State, out: *[3]Button) usize {
    switch (controller.phase) {
        .closed => return 0,
        .compose => {
            out[0] = .{ .control = .cancel, .label = "Cancel" };
            out[1] = .{ .control = .draft, .label = "Draft report", .primary = true };
            return 2;
        },
        .drafting => {
            out[0] = .{ .control = .cancel, .label = "Close" };
            return 1;
        },
        .review, .submitting => {
            const sending = controller.phase == .submitting;
            out[0] = .{ .control = .close, .label = "Close", .enabled = !sending };
            out[1] = .{ .control = .copy, .label = "Copy draft" };
            out[2] = .{ .control = .submit, .label = if (sending) "Submitting\u{2026}" else "Submit to GitHub", .primary = true, .enabled = !sending };
            return 3;
        },
        .submitted => {
            out[0] = .{ .control = .close, .label = "Close" };
            out[1] = .{ .control = .copy_link, .label = "Copy link" };
            out[2] = .{ .control = .open_link, .label = "Open issue", .primary = true };
            return 3;
        },
    }
}

fn geometry(state: *const runtime.AppState, width: f32, height: f32) Geometry {
    const controller = &state.bug_report;
    const margin = scaled(CARD_MARGIN_CSS);
    const pad = scaled(CARD_PAD_CSS);
    const gap = scaled(GAP_CSS);
    const line_h = scaled(LINE_H_CSS);
    const button_h = scaled(BUTTON_H_CSS);
    const font = scaled(BODY_FONT_CSS);
    const reviewing = controller.phase == .review or controller.phase == .submitting;

    const card_w = theme.clampf(width * (if (reviewing) @as(f32, 0.62) else 0.44), scaled(CARD_MIN_W_CSS), @max(@min(scaled(CARD_MAX_W_CSS), width - margin * 2.0), scaled(CARD_MIN_W_CSS)));
    const content_w = card_w - pad * 2.0;

    var geo: Geometry = .{
        .card = undefined,
        .content_x = 0.0,
        .content_w = content_w,
        .title_y = 0.0,
        .note_y = 0.0,
        .note = phaseNote(controller),
        .note_lines = .{},
    };
    geo.note_lines.count = wrapSpans(geo.note, content_w, font, &geo.note_lines.spans);
    if (controller.errorText()) |text| geo.error_lines.count = wrapSpans(text, content_w, font, &geo.error_lines.spans);
    const note_h = line_h * @as(f32, @floatFromInt(geo.note_lines.count));
    const error_h = line_h * @as(f32, @floatFromInt(geo.error_lines.count));
    const error_block = if (geo.error_lines.count != 0) error_h + gap else 0.0;

    const head_h = pad + scaled(TITLE_H_CSS) + gap * 0.5;
    const foot_h = gap + button_h + pad;
    const card_h: f32 = switch (controller.phase) {
        .closed => 0.0,
        .compose => head_h + note_h + gap + scaled(FIELD_H_CSS) + (if (error_block != 0.0) gap + error_h else 0.0) + foot_h,
        .drafting => head_h + note_h + foot_h,
        .review, .submitting => @min(@max(height - margin * 2.0, scaled(260.0)), scaled(REVIEW_MAX_H_CSS)),
        .submitted => head_h + note_h + gap * 0.5 + line_h + foot_h,
    };
    geo.card = .{ .x = @round((width - card_w) * 0.5), .y = @round(@max((height - card_h) * 0.5, 0.0)), .w = card_w, .h = card_h };
    geo.content_x = geo.card.x + pad;
    geo.title_y = geo.card.y + pad;
    var y = geo.card.y + head_h;
    const button_y = geo.card.y + geo.card.h - pad - button_h;

    switch (controller.phase) {
        .closed => {},
        .compose => {
            geo.note_y = y;
            y += note_h + gap;
            geo.field = .{ .x = geo.content_x, .y = y, .w = content_w, .h = scaled(FIELD_H_CSS) };
            y += scaled(FIELD_H_CSS) + gap;
            geo.error_y = y;
        },
        .drafting => geo.note_y = y,
        .review, .submitting => {
            geo.meta_y = y;
            y += line_h;
            geo.draft_title_y = y;
            y += line_h + gap * 0.5;
            // Bottom up: buttons, the public-issue note, then any error.
            geo.note_y = button_y - gap - note_h;
            geo.error_y = geo.note_y - error_block;
            const body_bottom = geo.error_y - gap * 0.5;
            geo.body = .{ .x = geo.content_x, .y = y, .w = content_w, .h = @max(body_bottom - y, line_h) };
        },
        .submitted => {
            geo.note_y = y;
            y += note_h + gap * 0.5;
            geo.link_y = y;
        },
    }

    // Buttons right-aligned, primary last.
    geo.button_count = phaseButtons(controller, &geo.buttons);
    var right = geo.content_x + content_w;
    var index = geo.button_count;
    while (index > 0) {
        index -= 1;
        const w = buttonWidth(geo.buttons[index].label);
        geo.buttons[index].rect = .{ .x = right - w, .y = button_y, .w = w, .h = button_h };
        right -= w + scaled(8.0);
    }
    return geo;
}

/// The description field's rect while it is shown; layout.zig draws the
/// shared modal text field into it.
pub fn describeField(state: *const runtime.AppState, width: f32, height: f32) ?palette.Rect {
    if (state.bug_report.phase != .compose) return null;
    return geometry(state, width, height).field;
}

fn buttonWidth(label: []const u8) f32 {
    const natural = text_measure.textWidth(.ui, scaled(BUTTON_FONT_CSS), label) + scaled(BUTTON_PAD_X_CSS) * 2.0;
    return @max(natural, scaled(BUTTON_MIN_W_CSS));
}

// ---------------------------------------------------------------------------
// Wrapping

/// Greedy word wrap with measured text, one measurement per word. Appends
/// byte spans of `text` (offset by `base`); a word wider than the line is
/// cut at codepoint boundaries.
fn wrapLine(text: []const u8, base: usize, max_w: f32, font: f32, out: []Span, count: *usize) void {
    var line_start: usize = 0;
    var line_end: usize = 0;
    var line_w: f32 = 0.0;
    var pos: usize = 0;
    while (pos < text.len and count.* < out.len) {
        var word_start = pos;
        while (word_start < text.len and text[word_start] == ' ') word_start += 1;
        var word_end = word_start;
        while (word_end < text.len and text[word_end] != ' ') word_end += 1;
        // Leading spaces count on a line's first word (indentation) and as
        // the gap before every later one.
        const chunk_w = text_measure.textWidth(TEXT_ROLE, font, text[pos..word_end]);
        if (line_w + chunk_w <= max_w) {
            line_w += chunk_w;
            line_end = word_end;
            pos = word_end;
            continue;
        }
        if (line_end > line_start) {
            out[count.*] = .{ .start = base + line_start, .end = base + line_end };
            count.* += 1;
            line_start = word_start;
            line_end = word_start;
            line_w = 0.0;
            pos = word_start;
            continue;
        }
        // One word wider than the line: cut it by codepoints.
        var cut = pos;
        var cut_w: f32 = 0.0;
        while (cut < word_end) {
            const step = std.unicode.utf8ByteSequenceLength(text[cut]) catch 1;
            const next = @min(cut + step, word_end);
            const glyph_w = text_measure.textWidth(TEXT_ROLE, font, text[cut..next]);
            if (cut_w + glyph_w > max_w and cut > line_start) break;
            cut_w += glyph_w;
            cut = next;
        }
        out[count.*] = .{ .start = base + line_start, .end = base + cut };
        count.* += 1;
        line_start = cut;
        line_end = cut;
        line_w = 0.0;
        pos = cut;
    }
    // The last line, or the one line of an empty paragraph.
    if (count.* < out.len and (line_end > line_start or text.len == 0)) {
        out[count.*] = .{ .start = base + line_start, .end = base + line_end };
        count.* += 1;
    }
}

fn wrapSpans(text: []const u8, max_w: f32, font: f32, out: []Span) usize {
    var count: usize = 0;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        wrapLine(std.mem.trimEnd(u8, line, "\r"), offset, max_w, font, out, &count);
        offset += line.len + 1;
    }
    return count;
}

/// Wrapped draft body, recomputed only when the draft or the width changes.
const BodyWrap = struct {
    generation: u64 = 0,
    body_ptr: usize = 0,
    body_len: usize = 0,
    width: f32 = 0.0,
    font: f32 = 0.0,
    spans: [MAX_BODY_LINES]Span = undefined,
    count: usize = 0,
    /// Wrapped lines that did not fit the selection layer.
    overflow: bool = false,
};

var body_wrap: BodyWrap = .{};

fn wrappedBody(state: *const runtime.AppState, body: []const u8, width: f32, font: f32) []const Span {
    const generation = state.bug_report.generation;
    if (body_wrap.generation != generation or body_wrap.body_ptr != @intFromPtr(body.ptr) or body_wrap.body_len != body.len or
        body_wrap.width != width or body_wrap.font != font)
    {
        body_wrap.generation = generation;
        body_wrap.body_ptr = @intFromPtr(body.ptr);
        body_wrap.body_len = body.len;
        body_wrap.width = width;
        body_wrap.font = font;
        // One spare slot detects overflow without a second pass.
        var scratch: [MAX_BODY_LINES + 1]Span = undefined;
        const total = wrapSpans(body, width, font, &scratch);
        body_wrap.overflow = total > MAX_BODY_LINES;
        body_wrap.count = @min(total, MAX_BODY_LINES);
        @memcpy(body_wrap.spans[0..body_wrap.count], scratch[0..body_wrap.count]);
    }
    return body_wrap.spans[0..body_wrap.count];
}

fn bodyContentHeight(state: *const runtime.AppState, geo: *const Geometry) f32 {
    const draft = state.bug_report.draftValue() orelse return 0.0;
    const body = geo.body orelse return 0.0;
    const lines = wrappedBody(state, draft.body, body.w - scaled(10.0), scaled(BODY_FONT_CSS));
    const extra: usize = if (body_wrap.overflow) 2 else 0;
    return scaled(LINE_H_CSS) * @as(f32, @floatFromInt(lines.len + extra)) + scaled(8.0);
}

fn clampScroll(state: *runtime.AppState, geo: *const Geometry) void {
    const body = geo.body orelse {
        state.bug_report.scroll_y = 0.0;
        return;
    };
    const max_scroll = @max(bodyContentHeight(state, geo) - body.h, 0.0);
    state.bug_report.scroll_y = theme.clampf(state.bug_report.scroll_y, 0.0, max_scroll);
}

fn scrollBy(state: *runtime.AppState, width: f32, height: f32, delta: f32) void {
    const geo = geometry(state, width, height);
    if (geo.body == null) return;
    state.bug_report.scroll_y += delta;
    clampScroll(state, &geo);
    state.markDirty();
}

// ---------------------------------------------------------------------------
// Hits, pointer and wheel

pub fn registerHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!isOpen(state)) return;
    frame_w = width;
    frame_h = height;
    const geo = geometry(state, width, height);
    // The scrim blocks but never dismisses: a stray click must not drop a
    // drafted report.
    appendHit(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, .modal_block, 0);
    appendHit(state, geo.card, .modal_block, 0);
    if (geo.field) |rect| appendHit(state, rect, .bug_report_describe_input, 0);
    for (geo.buttons[0..geo.button_count]) |button| {
        if (button.enabled) appendHit(state, button.rect, .bug_report_control, @intFromEnum(button.control));
    }
}

fn appendHit(state: *runtime.AppState, rect: palette.Rect, action: runtime.PaletteModalAction, index: usize) void {
    state.palette_modal_hits.append(state.allocator, .{ .rect = rect, .action = action, .index = index }) catch |err| {
        log.warn("failed to retain bug report sheet hit: {s}", .{@errorName(err)});
    };
}

/// Runs a clicked or keyboard-activated control.
pub fn applyControl(state: *runtime.AppState, index: usize) void {
    if (index >= std.meta.fields(Control).len) return;
    activate(state, @enumFromInt(index));
}

fn activate(state: *runtime.AppState, control: Control) void {
    switch (control) {
        .describe => {},
        .cancel, .close => bug_report_controller.closeBugReport(state),
        .draft => bug_report_controller.bugReportStartDraft(state),
        .copy => bug_report_controller.bugReportCopyDraft(state),
        .submit => bug_report_controller.bugReportSubmit(state),
        .copy_link => bug_report_controller.bugReportCopyLink(state),
        .open_link => bug_report_controller.bugReportOpenLink(state),
    }
    state.markDirty();
}

/// Mouse focus moves with clicks but never shows the ring.
pub fn noteClickedHit(state: *runtime.AppState, action: runtime.PaletteModalAction, index: usize) void {
    const controller = &state.bug_report;
    switch (action) {
        .bug_report_describe_input => controller.focus = .describe,
        .bug_report_control => if (index < std.meta.fields(Control).len) {
            controller.focus = @enumFromInt(index);
        },
        else => return,
    }
    controller.keyboard_focus = false;
}

/// Selection is shared with Settings and the command palette; the sheet only
/// records text while it is the top layer.
fn textSelectionAvailable(state: *const runtime.AppState) bool {
    return ownsInput(state);
}

pub fn handleTextMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!textSelectionAvailable(state)) return false;
    if (!settings_text.handleMouseButton(state, x, y, button, down, clicks)) return false;
    // Selecting text takes keyboard focus away from the description field,
    // so copy and select-all act on the selection.
    if (down and state.palette_modal_text_focus == .bug_report_description) {
        state.palette_modal_text_focus = .none;
        state.modal_text_selection_anchor = null;
    }
    return true;
}

pub fn handleTextMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!textSelectionAvailable(state)) return false;
    const width = frame_w;
    const height = frame_h;
    // The shared layer scrolls Settings while dragging; that is not ours.
    const settings_scroll = state.settings_controller.scroll_y;
    const dragging = settings_text.handleMouseMotion(state, x, y);
    state.settings_controller.scroll_y = settings_scroll;
    if (!dragging) return false;
    // Dragging past the draft's edge scrolls it.
    const geo = geometry(state, width, height);
    if (geo.body) |body| {
        if (y < body.y) scrollBy(state, width, height, (y - body.y) * 0.5) else if (y > body.y + body.h) scrollBy(state, width, height, (y - body.y - body.h) * 0.5);
    }
    return true;
}

/// OS cursor for the whole window while the sheet is the top layer.
pub fn systemCursorAt(state: *const runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!ownsInput(state)) return null;
    if (settings_text.systemCursorAt(x, y)) |cursor| return cursor;
    const geo = geometry(state, frame_w, frame_h);
    if (geo.field) |rect| if (pointInRect(x, y, rect)) return .text;
    for (geo.buttons[0..geo.button_count]) |button| {
        if (button.enabled and pointInRect(x, y, button.rect)) return .pointer;
    }
    return .default;
}

/// The wheel scrolls the draft; the sheet swallows it everywhere else.
pub fn handleWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!ownsInput(state)) return false;
    const geo = geometry(state, width, height);
    if (geo.body) |body| {
        if (pointInRect(x, y, body)) scrollBy(state, width, height, -wheel_y * scaled(LINE_H_CSS) * SCROLL_LINES);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Keyboard

/// Keys while the sheet is the top layer. Editing keys for the description
/// field fall through to the shared modal text path; everything else is
/// consumed so nothing reaches the surface underneath. Escape is left to the
/// shared dismiss path.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const controller = &state.bug_report;
    const width = frame_w;
    const height = frame_h;
    const editing = state.palette_modal_text_focus == .bug_report_description;
    if (!editing and textSelectionAvailable(state) and settings_text.handleKey(state, event)) return true;
    switch (event.key) {
        .escape => return false,
        .tab => {
            moveFocus(state, if (event.mod.shift) -1 else 1);
            return true;
        },
        .@"return", .kp_enter => {
            controller.keyboard_focus = true;
            if (editing) activate(state, .draft) else activateFocused(state);
            return true;
        },
        .space => {
            if (editing) return false;
            controller.keyboard_focus = true;
            activateFocused(state);
            return true;
        },
        .left, .right => {
            if (editing) return false;
            moveFocus(state, if (event.key == .left) -1 else 1);
            return true;
        },
        .up, .down, .pageup, .pagedown, .home, .end => {
            if (editing) return false;
            const geo = geometry(state, width, height);
            const body = geo.body orelse return true;
            const line = scaled(LINE_H_CSS);
            switch (event.key) {
                .up => scrollBy(state, width, height, -line * SCROLL_LINES),
                .down => scrollBy(state, width, height, line * SCROLL_LINES),
                .pageup => scrollBy(state, width, height, -(body.h - line)),
                .pagedown => scrollBy(state, width, height, body.h - line),
                .home => scrollBy(state, width, height, -std.math.floatMax(f32) * 0.5),
                else => scrollBy(state, width, height, std.math.floatMax(f32) * 0.5),
            }
            return true;
        },
        else => return !editing,
    }
}

/// Tab stops in visual order, from the same rules as the hit pass.
fn tabStops(state: *const runtime.AppState, out: *[4]Control) []Control {
    var count: usize = 0;
    if (state.bug_report.phase == .compose) {
        out[count] = .describe;
        count += 1;
    }
    var buttons: [3]Button = undefined;
    const button_count = phaseButtons(&state.bug_report, &buttons);
    for (buttons[0..button_count]) |button| {
        if (!button.enabled) continue;
        out[count] = button.control;
        count += 1;
    }
    return out[0..count];
}

fn currentFocus(state: *const runtime.AppState) Control {
    if (state.palette_modal_text_focus == .bug_report_description) return .describe;
    return state.bug_report.focus;
}

fn moveFocus(state: *runtime.AppState, delta: i32) void {
    const controller = &state.bug_report;
    var buffer: [4]Control = undefined;
    const stops = tabStops(state, &buffer);
    controller.keyboard_focus = true;
    if (stops.len == 0) return;
    const current = currentFocus(state);
    const at: ?usize = for (stops, 0..) |stop, index| {
        if (stop == current) break index;
    } else null;
    const next: usize = if (at) |index|
        @intCast(@mod(@as(i32, @intCast(index)) + delta, @as(i32, @intCast(stops.len))))
    else if (delta > 0) 0 else stops.len - 1;
    controller.focus = stops[next];
    if (controller.focus == .describe) {
        state.palette_modal_text_focus = .bug_report_description;
        controller.description_cursor = controller.description().len;
    } else if (state.palette_modal_text_focus == .bug_report_description) {
        state.palette_modal_text_focus = .none;
    }
    state.modal_text_selection_anchor = null;
    state.markDirty();
}

fn activateFocused(state: *runtime.AppState) void {
    var buffer: [4]Control = undefined;
    const stops = tabStops(state, &buffer);
    const focus = state.bug_report.focus;
    // Only a control that is present and enabled in this phase can run.
    for (stops) |stop| {
        if (stop == focus) return activate(state, focus);
    }
}

// ---------------------------------------------------------------------------
// Drawing

pub fn render(state: *runtime.AppState, width: f32, height: f32) void {
    // Scrim and card, title, then the phase's notes, draft and buttons.
    if (!isOpen(state)) return;
    const controller = &state.bug_report;
    const geo = geometry(state, width, height);
    clampScroll(state, &geo);
    const window: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = width, .h = height };
    const card = geo.card;
    const radius = scaled(12.0);
    roundedRect(state, window, theme.scrim(0.68), 0.0, window);
    panel(state, card, theme.COLOR_PANEL, theme.withAlpha(theme.borderMuted(), 110), radius, window);

    const own_text = textSelectionAvailable(state);
    if (own_text) settings_text.beginFrame(width, height);
    const line_h = scaled(LINE_H_CSS);
    const font = scaled(BODY_FONT_CSS);
    labelText(state, .{ .x = geo.content_x, .y = geo.title_y, .w = geo.content_w, .h = scaled(TITLE_H_CSS) }, SHEET_TITLE, theme.COLOR_WHITE, scaled(TITLE_FONT_CSS), .ui_bold, card);

    if (controller.phase == .review or controller.phase == .submitting) drawDraft(state, &geo, own_text);
    drawSpans(state, own_text, TEXT_NOTE, geo.note, geo.note_lines, geo.content_x, geo.note_y, geo.content_w, theme.COLOR_TEXT_MUTED, card);
    if (controller.errorText()) |text| {
        drawSpans(state, own_text, TEXT_ERROR, text, geo.error_lines, geo.content_x, geo.error_y, geo.content_w, theme.danger(), card);
    }
    if (controller.phase == .submitted) {
        selectableLine(state, own_text, TEXT_LINK, 0, .{ .x = geo.content_x, .y = geo.link_y, .w = geo.content_w, .h = line_h }, controller.url(), theme.accent(), font, card);
    }
    for (geo.buttons[0..geo.button_count]) |button| {
        drawButton(state, button, controller.keyboard_focus and controller.focus == button.control and state.palette_modal_text_focus != .bug_report_description, card);
    }
    if (own_text) settings_text.drawMenu(state);
}

fn drawDraft(state: *runtime.AppState, geo: *const Geometry, own_text: bool) void {
    // Draft id and triage source, the issue title, then the scrolling body.
    const controller = &state.bug_report;
    const draft = controller.draftValue() orelse return;
    const body = geo.body orelse return;
    const line_h = scaled(LINE_H_CSS);
    const font = scaled(BODY_FONT_CSS);
    const card = geo.card;

    var meta_buf: [420]u8 = undefined;
    const meta = if (std.mem.eql(u8, draft.triage, "ok"))
        std.fmt.bufPrint(&meta_buf, "Draft {s} \u{00B7} triage by {s}{s}{s}", .{
            draft.id,
            if (draft.provider.len != 0) draft.provider else "your default provider",
            if (draft.model.len != 0) " / " else "",
            utf8SafePrefix(draft.model, 80),
        }) catch draft.id
    else
        std.fmt.bufPrint(&meta_buf, "Draft {s} \u{00B7} no model triage: {s}", .{ draft.id, utf8SafePrefix(draft.triage_note, 300) }) catch draft.id;
    selectableLine(state, own_text, TEXT_META, 0, .{ .x = geo.content_x, .y = geo.meta_y, .w = geo.content_w, .h = line_h }, meta, theme.COLOR_TEXT_SUBTLE, scaled(BODY_FONT_CSS - 1.0), card);
    selectableLine(state, own_text, TEXT_TITLE, 0, .{ .x = geo.content_x, .y = geo.draft_title_y, .w = geo.content_w, .h = line_h }, draft.title, theme.COLOR_WHITE, scaled(BODY_FONT_CSS + 1.0), card);

    panel(state, body, theme.sink(theme.COLOR_PANEL_ALT, 0.03), theme.COLOR_PANEL_MUTED, scaled(7.0), card);
    const inset = scaled(5.0);
    const viewport: palette.Rect = .{ .x = body.x + inset, .y = body.y + scaled(4.0), .w = body.w - inset * 2.0, .h = body.h - scaled(8.0) };
    const spans = wrappedBody(state, draft.body, body.w - inset * 2.0, font);
    var y = viewport.y - controller.scroll_y;
    for (spans, 0..) |span, index| {
        defer y += line_h;
        const text = draft.body[span.start..span.end];
        if (text.len == 0) continue;
        const rect: palette.Rect = .{ .x = viewport.x, .y = y, .w = viewport.w, .h = line_h };
        const visible = y + line_h > viewport.y and y < viewport.y + viewport.h;
        // Every line is recorded, visible or not, so a selection survives
        // scrolling; only visible lines are queued for drawing.
        const text_rect: palette.Rect = .{ .x = rect.x, .y = rect.y + (rect.h - font * 1.3) * 0.5, .w = rect.w, .h = font * 1.3 };
        if (own_text) settings_text.recordLine(state, TEXT_BODY, index, text_rect, text, font, viewport);
        if (visible) labelText(state, text_rect, text, theme.COLOR_WHITE, font, TEXT_ROLE, viewport);
    }
    if (body_wrap.overflow) {
        y += line_h * 0.5;
        if (y + line_h > viewport.y and y < viewport.y + viewport.h) {
            labelText(state, .{ .x = viewport.x, .y = y, .w = viewport.w, .h = line_h }, "\u{2026} the rest of the report is not shown here. Copy draft copies all of it.", theme.COLOR_TEXT_SUBTLE, font, .ui, viewport);
        }
    }
    drawScrollbar(state, geo, body);
}

fn drawScrollbar(state: *runtime.AppState, geo: *const Geometry, body: palette.Rect) void {
    const content_h = bodyContentHeight(state, geo);
    if (content_h <= body.h) return;
    const track_h = body.h - scaled(8.0);
    const thumb_h = @max(track_h * (body.h / content_h), scaled(24.0));
    const travel = track_h - thumb_h;
    const progress = state.bug_report.scroll_y / (content_h - body.h);
    const thumb: palette.Rect = .{ .x = body.x + body.w - scaled(5.0), .y = body.y + scaled(4.0) + travel * progress, .w = scaled(3.0), .h = thumb_h };
    roundedRect(state, thumb, theme.withAlpha(theme.COLOR_WHITE, 60), scaled(1.5), body);
}

fn drawSpans(state: *runtime.AppState, own_text: bool, block: u32, text: []const u8, notes: Notes, x: f32, y: f32, w: f32, color: [4]f32, clip: palette.Rect) void {
    const line_h = scaled(LINE_H_CSS);
    for (notes.spans[0..notes.count], 0..) |span, index| {
        selectableLine(state, own_text, block, index, .{ .x = x, .y = y + line_h * @as(f32, @floatFromInt(index)), .w = w, .h = line_h }, text[span.start..span.end], color, scaled(BODY_FONT_CSS), clip);
    }
}

fn drawButton(state: *runtime.AppState, button: Button, has_focus: bool, clip: palette.Rect) void {
    const rect = button.rect;
    const hovered = button.enabled and pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    const radius = scaled(7.0);
    const font = scaled(BUTTON_FONT_CSS);
    if (button.primary and button.enabled) {
        const accent = theme.accent();
        const fill = if (hovered) theme.mix(accent, theme.foregroundOn(accent), 0.10) else accent;
        roundedRect(state, rect, fill, radius, clip);
        centeredLabel(state, rect, button.label, theme.foregroundOn(fill), font, clip);
    } else {
        const base = theme.mix(theme.COLOR_PANEL, theme.COLOR_WHITE, if (hovered) 0.18 else 0.11);
        panel(state, rect, base, theme.withAlpha(theme.COLOR_WHITE, 30), radius, clip);
        centeredLabel(state, rect, button.label, if (button.enabled) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, font, clip);
    }
    if (has_focus) focusRing(state, rect, clip);
}

/// Accent ring outside the control, whole-pixel per crisp-chrome rules.
fn focusRing(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect) void {
    const inset = scaled(2.0);
    const ring = snapRect(.{ .x = rect.x - inset, .y = rect.y - inset, .w = rect.w + inset * 2.0, .h = rect.h + inset * 2.0 });
    state.palette_overlay_batch.rectBorderClipped(state.allocator, ring, paletteColor(theme.accent()), scaled(9.0), @max(@round(scaled(1.5)), 1.0), clip) catch |err| {
        log.warn("failed to queue bug report focus ring: {s}", .{@errorName(err)});
    };
}

/// One line of selectable content text, recorded before it is queued so the
/// highlight sits beneath it.
fn selectableLine(state: *runtime.AppState, own_text: bool, block: u32, index: usize, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, clip: palette.Rect) void {
    if (value.len == 0) return;
    var buffer: [512]u8 = undefined;
    const fitted = truncatedLabel(&buffer, value, rect.w, font_size, TEXT_ROLE);
    const text_rect: palette.Rect = .{ .x = rect.x, .y = rect.y + (rect.h - font_size * 1.3) * 0.5, .w = rect.w, .h = font_size * 1.3 };
    if (own_text) settings_text.recordLine(state, block, index, text_rect, fitted, font_size, clip);
    labelText(state, text_rect, fitted, color, font_size, TEXT_ROLE, clip);
}

fn centeredLabel(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, clip: palette.Rect) void {
    const text_w = @min(text_measure.textWidth(.ui, font_size, value), rect.w - scaled(8.0));
    const text_h = font_size * 1.25;
    labelText(state, .{ .x = rect.x + (rect.w - text_w) * 0.5, .y = rect.y + (rect.h - text_h) * 0.5, .w = text_w + scaled(2.0), .h = text_h }, value, color, font_size, .ui, intersect(clip, rect));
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
        log.warn("failed to queue bug report sheet text: {s}", .{@errorName(err)});
    };
}

fn roundedRect(state: *runtime.AppState, rect: palette.Rect, color: [4]f32, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, snapRect(rect), paletteColor(color), radius, clip) catch |err| {
        log.warn("failed to queue bug report sheet rect: {s}", .{@errorName(err)});
    };
}

/// A bordered surface as one command (fill and whole-pixel border composited
/// together), on an edge-snapped rect.
fn panel(state: *runtime.AppState, rect: palette.Rect, fill: [4]f32, border: [4]f32, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.panelClipped(state.allocator, snapRect(rect), paletteColor(fill), paletteColor(border), radius, @max(@round(scaled(1.0)), 1.0), clip) catch |err| {
        log.warn("failed to queue bug report sheet panel: {s}", .{@errorName(err)});
    };
}

fn pointInRect(x: f32, y: f32, rect: palette.Rect) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn snapRect(rect: palette.Rect) palette.Rect {
    const x0 = @round(rect.x);
    const y0 = @round(rect.y);
    return .{ .x = x0, .y = y0, .w = @round(rect.x + rect.w) - x0, .h = @round(rect.y + rect.h) - y0 };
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

// ---------------------------------------------------------------------------
// Tests

fn testButton(controller: *const bug_report_controller.State, control: Control) ?Button {
    var buttons: [3]Button = undefined;
    const count = phaseButtons(controller, &buttons);
    for (buttons[0..count]) |button| if (button.control == control) return button;
    return null;
}

test "bug report sheet offers Submit only on a drafted report and never while sending" {
    inline for (.{ bug_report_controller.Phase.closed, bug_report_controller.Phase.compose, bug_report_controller.Phase.drafting, bug_report_controller.Phase.submitted }) |phase| {
        try std.testing.expect(testButton(&.{ .phase = phase }, .submit) == null);
    }
    try std.testing.expect(testButton(&.{ .phase = .review }, .submit).?.enabled);
    try std.testing.expect(!testButton(&.{ .phase = .submitting }, .submit).?.enabled);
    // A submission in flight cannot be closed out from under its result.
    try std.testing.expect(!testButton(&.{ .phase = .submitting }, .close).?.enabled);
    try std.testing.expect(testButton(&.{ .phase = .submitted }, .open_link).?.primary);
}
