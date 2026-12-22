//! Companions v2 R10: the "what changed" popover for a companion's
//! self-change chips (personality, what it knows about you, Remembered,
//! Forgot, profile, autonomy, scope, rules, skills) in its own thread.
//!
//! The popover floats over the transcript next to its chip, so the
//! transcript's layout and scroll offset never change when it opens or
//! closes; it follows the chip while the transcript scrolls. It shows a
//! header (what, when), `+` added lines in green, `−` removed lines in red
//! (a replacement is a −/+ pair), loading / error / unavailable / legacy
//! states, and Copy, the chip's old action (Open Memory, Edit look, Open
//! Rules, Open Skills) and Close. Text is selectable (`line_selection`); Escape, a click
//! outside, or the chip again closes it. Data: `state/companion_changes.zig`.

const std = @import("std");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const context_menu = @import("context_menu.zig");
const tooltip = @import("tooltip.zig");
const LineSelection = @import("line_selection.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const companion_changes = @import("../state/companion_changes.zig");
const composer_mentions = @import("../state/composer_mentions.zig");
const companion_roster = @import("../state/companion_roster.zig");

pub const CHIP_HINT = "Show what changed";

const MAX_W_CSS: f32 = 560.0;
const MIN_W_CSS: f32 = 260.0;
const MAX_H_CSS: f32 = 380.0;
const PAD_CSS: f32 = 14.0;
const GAP_CSS: f32 = 6.0;
const BODY_FONT_CSS: f32 = 13.0;
const TITLE_FONT_CSS: f32 = 13.5;
const META_FONT_CSS: f32 = 12.0;
const BUTTON_H_CSS: f32 = 28.0;
/// Visual (wrapped) lines kept per frame.
const MAX_VISUAL: usize = 512;

/// What the chip's secondary button does (the chip's pre-R10 action).
pub const Secondary = enum { none, memory, edit_look, rules, skills };

pub const Button = enum { copy, secondary, retry, close };

const Open = struct {
    active: bool = false,
    /// Chip identity: the hit kind and transcript item index.
    hit_kind: companion_chat_bits.HitKind = .self_tool,
    extra_index: usize = 0,
    /// Thread (by address) and the tool row's message index.
    thread: usize = 0,
    message_index: usize = 0,
    title: companion_roster.Text(160) = .{},
    secondary: Secondary = .none,
    is_forget: bool = false,
    companion_id: companion_roster.Text(64) = .{},
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    change_id: companion_roster.Text(64) = .{},
    tool_call_id: companion_roster.Ref = .{},
    /// Last seen chip and transcript clip (the popover follows them).
    chip: palette.Rect = .{},
    clip: palette.Rect = .{},
    scroll: f32 = 0.0,
    /// Keyboard focus inside the popover (set when opened from the keyboard).
    focus: ?Button = null,
    /// A press outside closed the popover; its release is swallowed too.
    swallow_release: bool = false,
    /// Drawn in the last pass (input acts only on a visible popover).
    drawn: bool = false,
    drawing: bool = false,
};

var open: Open = .{};
var sel: LineSelection = .{};

const Layout = struct {
    panel: palette.Rect,
    body: palette.Rect,
    content_h: f32,
    buttons: [4]?palette.Rect,
};

var last_layout: ?Layout = null;

// ---- API -------------------------------------------------------------------------

pub fn isOpen() bool {
    return open.active;
}

pub fn isOpenFor(kind: companion_chat_bits.HitKind, extra_index: usize) bool {
    return open.active and open.hit_kind == kind and open.extra_index == extra_index;
}

/// What a chip passes when it is activated.
pub const Target = struct {
    hit_kind: companion_chat_bits.HitKind,
    extra_index: usize,
    thread: usize,
    message_index: usize,
    title: []const u8,
    secondary: Secondary,
    is_forget: bool = false,
    companion_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    /// The tool row: its result's `change_id`, else its tool call id.
    body: []const u8,
    tool_call_id: []const u8,
    chip: palette.Rect = .{},
    clip: palette.Rect = .{},
};

/// Chip click / Enter: opens its detail, or closes it when it is open.
pub fn toggle(state: *runtime.AppState, target: Target) void {
    if (isOpenFor(target.hit_kind, target.extra_index) and open.thread == target.thread) {
        close(state);
        return;
    }
    open = .{
        .active = true,
        .hit_kind = target.hit_kind,
        .extra_index = target.extra_index,
        .thread = target.thread,
        .message_index = target.message_index,
        .secondary = target.secondary,
        .is_forget = target.is_forget,
        .chip = target.chip,
        .clip = target.clip,
        // Opened from the keyboard: the keyboard moves into the popover.
        .focus = if (companion_chat_bits.keyboardFocus() != null) .close else null,
        .drawn = true,
    };
    open.title.set(target.title);
    open.companion_id.set(target.companion_id);
    open.workspace_id.set(target.workspace_id);
    open.thread_id.set(target.thread_id);
    open.change_id.set(companion_changes.extractChangeId(target.body) orelse "");
    open.tool_call_id.set(target.tool_call_id);
    sel.reset();
    var key_buf: [96]u8 = undefined;
    _ = companion_changes.load(state.storage.pref_path, request(), &key_buf);
    state.markDirty();
}

pub fn close(state: *runtime.AppState) void {
    if (!open.active) return;
    open.active = false;
    open.focus = null;
    sel.reset();
    last_layout = null;
    state.markDirty();
}

/// Closes without a state (tests, thread switches).
pub fn reset() void {
    open = .{};
    sel.reset();
    last_layout = null;
}

fn request() companion_changes.Request {
    return .{
        .companion_id = open.companion_id.slice(),
        .change_id = open.change_id.slice(),
        .workspace_id = open.workspace_id.slice(),
        .thread_id = open.thread_id.slice(),
        .tool_call_id = open.tool_call_id.slice(),
    };
}

/// The current detail, or a legacy one when there is nothing to look up.
fn currentDetail() companion_changes.Detail {
    var key_buf: [96]u8 = undefined;
    const key = companion_changes.keyFor(request(), &key_buf) orelse return .{ .status = .legacy };
    const entry = companion_changes.get(key) orelse return .{ .status = .loading };
    return entry.detail;
}

/// Called once per workspace pass: a popover no pass draws is closed.
pub fn beginFrame() void {
    if (open.active and !open.drawing and !open.drawn) {
        open.active = false;
        sel.reset();
        last_layout = null;
    }
    open.drawn = open.drawing;
    open.drawing = false;
    sel.beginFrame(.{});
}

/// Queues the chip's hover hint (call where the chip registers its hit).
pub fn chipHint(state: *runtime.AppState, chip: palette.Rect, hovered: bool, kind: companion_chat_bits.HitKind, extra_index: usize) void {
    if (!hovered or isOpenFor(kind, extra_index)) return;
    tooltip.queue(state, chip, CHIP_HINT);
}

// ---- layout + drawing --------------------------------------------------------------

/// Heading ("Requested change") and plain body text use their own colors.
const Style = enum { line, heading, plain };

const Visual = struct {
    kind: companion_changes.LineKind,
    style: Style = .line,
    text: []const u8,
    first: bool,
};

fn bodyFont() f32 {
    return theme.scaledUi(BODY_FONT_CSS);
}

fn lineHeight() f32 {
    return @round(bodyFont() * 1.5);
}

/// Wraps `text` to `width` (greedy at spaces, hard breaks for long words),
/// appending visual lines.
fn wrapInto(arena: std.mem.Allocator, out: *std.ArrayList(Visual), kind: companion_changes.LineKind, style: Style, text: []const u8, width: f32) void {
    const font = bodyFont();
    if (text.len == 0) {
        out.append(arena, .{ .kind = kind, .style = style, .text = "", .first = true }) catch {};
        return;
    }
    const advances = arena.alloc(f32, text.len) catch return;
    text_measure.textGlyphAdvances(.ui, text, font, advances);
    var start: usize = 0;
    var first = true;
    while (start < text.len and out.items.len < MAX_VISUAL) {
        var w: f32 = 0.0;
        var index = start;
        var last_space: ?usize = null;
        var end = text.len;
        while (index < text.len) {
            const step = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
            const next = @min(index + step, text.len);
            w += advances[index];
            if (index > start and (w > width or next - start > LineSelection.MAX_LINE_BYTES)) {
                end = if (last_space) |space| space + 1 else index;
                break;
            }
            if (text[index] == ' ') last_space = index;
            index = next;
        }
        if (end <= start) end = @min(start + (std.unicode.utf8ByteSequenceLength(text[start]) catch 1), text.len);
        out.append(arena, .{ .kind = kind, .style = style, .text = std.mem.trimEnd(u8, text[start..end], " "), .first = first }) catch return;
        first = false;
        start = end;
    }
}

fn visualLines(state: *runtime.AppState, detail: *const companion_changes.Detail, width: f32) []const Visual {
    const arena = state.palette_frame_text_arena.allocator();
    var out: std.ArrayList(Visual) = .empty;
    const text_w = width - prefixWidth();
    switch (detail.status) {
        .loading => wrapInto(arena, &out, .note, .plain, "Loading what changed…", width),
        .failed => {
            const message = if (detail.error_code.len > 0)
                std.fmt.allocPrint(arena, "Couldn't load this change ({s}).", .{detail.error_code}) catch "Couldn't load this change."
            else
                "Couldn't load this change. Verde's background service did not answer.";
            wrapInto(arena, &out, .note, .plain, message, width);
        },
        .redacted => wrapInto(arena, &out, .note, .plain, companion_changes.REDACTED_TEXT, width),
        .expired => wrapInto(arena, &out, .note, .plain, companion_changes.EXPIRED_TEXT, width),
        .legacy => {
            wrapInto(arena, &out, .note, .plain, companion_changes.LEGACY_TEXT, width);
            const requested = legacyRequested(state);
            if (requested.len > 0) {
                wrapInto(arena, &out, .note, .heading, "Requested change", width);
                var lines = std.mem.splitScalar(u8, requested, '\n');
                while (lines.next()) |line| wrapInto(arena, &out, .context, .plain, line, width);
            }
        },
        .ready => for (detail.lines) |line| {
            switch (line.kind) {
                .note, .gap => wrapInto(arena, &out, line.kind, .line, line.text, width),
                else => wrapInto(arena, &out, line.kind, .line, line.text, text_w),
            }
        },
    }
    return out.items;
}

/// The tool call's own input (legacy rows): never a reconstructed diff.
fn legacyRequested(state: *runtime.AppState) []const u8 {
    if (state.project_controller.projects.items.len == 0) return "";
    const thread = state.currentThread();
    if (@intFromPtr(thread) != open.thread or open.message_index >= thread.messages.items.len) return "";
    const body = thread.messages.items[open.message_index].body;
    return companion_changes.requestedChangeAlloc(state.palette_frame_text_arena.allocator(), open.is_forget, body) catch "";
}

fn prefixWidth() f32 {
    return text_measure.textWidth(.ui, bodyFont(), "− ") + theme.scaledUi(2.0);
}

fn buttonLabel(button: Button) []const u8 {
    return switch (button) {
        .copy => "Copy",
        .secondary => switch (open.secondary) {
            .memory => "Open Memory",
            .edit_look => "Edit look",
            .rules => "Open Rules",
            .skills => "Open Skills",
            .none => "",
        },
        .retry => "Retry",
        .close => "Close",
    };
}

fn buttonShown(button: Button, detail: *const companion_changes.Detail) bool {
    return switch (button) {
        .copy => detail.status == .ready,
        .secondary => open.secondary != .none,
        .retry => detail.status == .failed,
        .close => true,
    };
}

fn headerHeight() f32 {
    return @round(theme.scaledUi(TITLE_FONT_CSS) * 1.45 + theme.scaledUi(META_FONT_CSS) * 1.45 + theme.scaledUi(GAP_CSS));
}

/// Popover rect next to the chip: below it, else above, else clamped.
pub fn placement(chip: palette.Rect, clip: palette.Rect, content_h: f32) palette.Rect {
    const pad = theme.scaledUi(PAD_CSS);
    const gap = theme.scaledUi(GAP_CSS);
    const margin = theme.scaledUi(8.0);
    const w = @max(@min(theme.scaledUi(MAX_W_CSS), clip.w - margin * 2.0), @min(theme.scaledUi(MIN_W_CSS), clip.w));
    const chrome = pad * 2.0 + headerHeight() + theme.scaledUi(BUTTON_H_CSS) + gap * 2.0;
    const h = @min(chrome + content_h, @min(theme.scaledUi(MAX_H_CSS), clip.h - margin * 2.0));
    const x = std.math.clamp(chip.x, clip.x + margin, @max(clip.x + clip.w - margin - w, clip.x + margin));
    const below = chip.y + chip.h + gap;
    const above = chip.y - gap - h;
    const y = if (below + h <= clip.y + clip.h - margin)
        below
    else if (above >= clip.y + margin)
        above
    else
        std.math.clamp(below, clip.y + margin, @max(clip.y + clip.h - margin - h, clip.y + margin));
    return snap(.{ .x = x, .y = y, .w = w, .h = @max(h, 0.0) });
}

/// Draws the popover over the transcript of `thread` (after its items, so
/// their hits from this pass give the chip's position).
pub fn draw(state: *runtime.AppState) void {
    if (companion_changes.poll()) state.markDirty();
    if (!open.active or state.project_controller.projects.items.len == 0) return;
    const thread = state.currentThread();
    if (@intFromPtr(thread) != open.thread) return;
    for (companion_chat_bits.chipHits()) |hit| {
        if (hit.kind != open.hit_kind or hit.index != open.extra_index or hit.clip == null) continue;
        open.chip = hit.rect;
        open.clip = hit.clip.?;
        break;
    }
    if (open.clip.w <= 0.0 or open.clip.h <= 0.0) return;
    open.drawing = true;
    const detail = currentDetail();
    const pad = theme.scaledUi(PAD_CSS);
    const margin = theme.scaledUi(8.0);
    const panel_w = @max(@min(theme.scaledUi(MAX_W_CSS), open.clip.w - margin * 2.0), @min(theme.scaledUi(MIN_W_CSS), open.clip.w));
    const inner_w = panel_w - pad * 2.0;
    const visual = visualLines(state, &detail, inner_w);
    const line_h = lineHeight();
    const content_h = @as(f32, @floatFromInt(visual.len)) * line_h;
    const panel = context_menu.queuePanel(state, placement(open.chip, open.clip, content_h));
    sel.beginFrame(panel);
    var layout: Layout = .{ .panel = panel, .body = .{}, .content_h = content_h, .buttons = .{ null, null, null, null } };

    // Header: what changed, then file and when.
    const title_font = theme.scaledUi(TITLE_FONT_CSS);
    const meta_font = theme.scaledUi(META_FONT_CSS);
    var y = panel.y + pad;
    const title = if (detail.summary.len > 0) detail.summary else open.title.slice();
    selectable(state, 1, .{ .x = panel.x + pad, .y = y, .w = inner_w, .h = title_font * 1.45 }, title, theme.COLOR_WHITE, title_font, panel);
    y += title_font * 1.45;
    var time_buf: [32]u8 = undefined;
    const when = companion_changes.relativeTime(&time_buf, detail.created_at_ms, platform_runtime.unixTimestampMs());
    const meta = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s}{s}{s}", .{ detail.file, if (detail.file.len > 0 and when.len > 0) " · " else "", when }) catch "";
    if (meta.len > 0) selectable(state, 2, .{ .x = panel.x + pad, .y = y, .w = inner_w, .h = meta_font * 1.45 }, meta, theme.COLOR_TEXT_MUTED, meta_font, panel);
    y = panel.y + pad + headerHeight();

    // Body: the lines, scrolled inside the popover.
    const button_h = theme.scaledUi(BUTTON_H_CSS);
    const body_bottom = panel.y + panel.h - pad - button_h - theme.scaledUi(GAP_CSS);
    const body = snap(.{ .x = panel.x + pad, .y = y, .w = inner_w, .h = @max(body_bottom - y, 0.0) });
    layout.body = body;
    open.scroll = std.math.clamp(open.scroll, 0.0, @max(content_h - body.h, 0.0));
    const font = bodyFont();
    const prefix_w = prefixWidth();
    for (visual, 0..) |line, index| {
        const line_y = body.y - open.scroll + @as(f32, @floatFromInt(index)) * line_h;
        if (line_y + line_h <= body.y or line_y >= body.y + body.h) continue;
        const block: u32 = @intCast(index + 8);
        switch (line.kind) {
            .add, .remove => {
                const accent = if (line.kind == .add) theme.success() else theme.danger();
                // Tinted row behind added/removed lines, like a diff.
                state.palette_overlay_batch.rectClipped(state.allocator, snap(.{ .x = body.x - theme.scaledUi(4.0), .y = line_y, .w = body.w + theme.scaledUi(8.0), .h = line_h }), color(theme.withAlpha(accent, 34)), body) catch {};
                if (line.first) label(state, .{ .x = body.x, .y = line_y, .w = prefix_w, .h = line_h }, if (line.kind == .add) "+" else "−", accent, font, body);
                selectable(state, block, .{ .x = body.x + prefix_w, .y = line_y, .w = body.w - prefix_w, .h = line_h }, line.text, theme.mix(theme.COLOR_WHITE, accent, 0.35), font, body);
            },
            .context => selectable(state, block, .{ .x = body.x + if (line.style == .line) prefix_w else 0.0, .y = line_y, .w = body.w, .h = line_h }, line.text, if (line.style == .line) theme.COLOR_TEXT_MUTED else theme.COLOR_WHITE, font, body),
            .gap => label(state, .{ .x = body.x + prefix_w, .y = line_y, .w = body.w, .h = line_h }, line.text, theme.COLOR_TEXT_SUBTLE, font, body),
            .note => selectable(state, block, .{ .x = body.x, .y = line_y, .w = body.w, .h = line_h }, line.text, if (line.style == .heading) theme.COLOR_TEXT_MUTED else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.3), font, body),
        }
    }

    // Buttons, right-aligned: [Copy] [Open …] [Retry] [Close].
    // Clamp proportionally on narrow popovers so no button clips past the left edge.
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const by = panel.y + panel.h - pad - button_h;
    const order = [_]Button{ .close, .retry, .secondary, .copy };
    const btn_gap = theme.scaledUi(8.0);
    var natural_widths: [4]f32 = .{ 0, 0, 0, 0 };
    var visible_buttons: usize = 0;
    var total_w: f32 = 0.0;
    for (order, 0..) |button, oi| {
        if (!buttonShown(button, &detail)) continue;
        natural_widths[oi] = textWidth(font, buttonLabel(button)) + theme.scaledUi(22.0);
        if (visible_buttons > 0) total_w += btn_gap;
        total_w += natural_widths[oi];
        visible_buttons += 1;
    }
    const width_scale: f32 = if (total_w > inner_w and total_w > 0.0) @max(inner_w / total_w, 0.5) else 1.0;
    var bx = panel.x + panel.w - pad;
    for (order, 0..) |button, oi| {
        if (!buttonShown(button, &detail)) continue;
        const text = buttonLabel(button);
        const bw = @max(natural_widths[oi] * width_scale, theme.scaledUi(44.0));
        bx -= bw;
        const rect = snap(.{ .x = @max(bx, panel.x + pad), .y = by, .w = @min(bw, @max(panel.x + panel.w - pad - @max(bx, panel.x + pad), 0.0)), .h = button_h });
        bx -= btn_gap;
        layout.buttons[@backingInt(button)] = rect;
        const hovered = contains(rect, mx, my);
        const fill = theme.mix(theme.COLOR_PANEL_ALT, theme.COLOR_WHITE, if (hovered) 0.12 else 0.06);
        state.palette_overlay_batch.panel(state.allocator, rect, color(fill), color(theme.borderMuted()), theme.scaledUi(7.0), @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
        const tw = @min(textWidth(font, text), @max(rect.w - theme.scaledUi(6.0), 0.0));
        label(state, .{ .x = rect.x + @max((rect.w - tw) * 0.5, theme.scaledUi(3.0)), .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = tw + 1.0, .h = font * 1.4 }, text, theme.COLOR_WHITE, font, rect);
        if (open.focus == button) {
            const ring_w = @max(1.0, @round(theme.scaledUi(2.0)));
            const ring_gap = @max(@round(theme.scaledUi(2.0)), ring_w);
            state.palette_overlay_batch.rectBorder(state.allocator, snap(.{ .x = rect.x - ring_gap, .y = rect.y - ring_gap, .w = rect.w + ring_gap * 2.0, .h = rect.h + ring_gap * 2.0 }), color(theme.accent()), theme.scaledUi(7.0) + ring_gap, ring_w) catch {};
        }
    }
    // A focused button that vanished (Retry after a reload) falls back to Close.
    if (open.focus) |focus| if (layout.buttons[@backingInt(focus)] == null) {
        open.focus = .close;
    };
    last_layout = layout;
    sel.drawMenu(state);
}

// ---- input -----------------------------------------------------------------------

fn visibleLayout() ?Layout {
    if (!open.active or !(open.drawn or open.drawing)) return null;
    return last_layout;
}

/// Pointer buttons: the popover's buttons and text; a press outside closes
/// it (and is swallowed with its release).
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!down and open.swallow_release) {
        open.swallow_release = false;
        return true;
    }
    const layout = visibleLayout() orelse return false;
    if (sel.ownsPointer()) return sel.handleMouseButton(state, x, y, button, down, clicks) or true;
    if (!contains(layout.panel, x, y)) {
        if (!down) return false;
        close(state);
        open.swallow_release = true;
        return true;
    }
    if (down and button == 1) {
        for (layout.buttons, 0..) |rect, index| {
            const r = rect orelse continue;
            if (!contains(r, x, y)) continue;
            open.focus = null;
            activateButton(state, @fromBackingInt(@intCast(index)));
            state.noteInteraction();
            return true;
        }
    }
    _ = sel.handleMouseButton(state, x, y, button, down, clicks);
    return true;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, left_down: bool) bool {
    if (!open.active) return false;
    if (!left_down) sel.dragging = false;
    if (!sel.dragTo(state, x, y)) return false;
    // Dragging past the body's edge scrolls it.
    if (last_layout) |layout| {
        if (y < layout.body.y) open.scroll -= theme.scaledUi(12.0) else if (y > layout.body.y + layout.body.h) open.scroll += theme.scaledUi(12.0);
    }
    return true;
}

pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    const layout = visibleLayout() orelse return false;
    if (!contains(layout.panel, x, y)) return false;
    open.scroll = std.math.clamp(open.scroll - wheel_y * theme.scaledUi(48.0), 0.0, @max(layout.content_h - layout.body.h, 0.0));
    state.markDirty();
    return true;
}

/// Escape closes (after clearing a selection); primary+C copies; with the
/// keyboard inside, Tab/arrows move between buttons, Enter/Space activate,
/// Up/Down and Page keys scroll.
pub fn handleKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    const layout = visibleLayout() orelse return false;
    if (event.mod.primary()) {
        if (event.key == .c and (sel.hasSelection() or open.focus != null)) {
            if (sel.hasSelection()) return sel.handleKey(state, event);
            activateButton(state, .copy);
            return true;
        }
        if (event.key == .a and sel.surface_clicked) return sel.handleKey(state, event);
        return false;
    }
    if (event.key == .escape) {
        if (sel.handleKey(state, event)) return true;
        close(state);
        return true;
    }
    switch (event.key) {
        .up, .down, .pageup, .pagedown => {
            const step = if (event.key == .pageup or event.key == .pagedown) layout.body.h * 0.9 else lineHeight() * 2.0;
            const sign: f32 = if (event.key == .up or event.key == .pageup) -1.0 else 1.0;
            open.scroll = std.math.clamp(open.scroll + step * sign, 0.0, @max(layout.content_h - layout.body.h, 0.0));
            state.markDirty();
            return true;
        },
        .tab, .left, .right => {
            const backwards = event.key == .left or (event.key == .tab and event.mod.shift);
            if (open.focus) |focus| {
                open.focus = nextButton(layout, focus, backwards);
            } else {
                open.focus = nextButton(layout, if (backwards) .copy else .close, backwards);
            }
            state.markDirty();
            return true;
        },
        .@"return", .kp_enter, .space => {
            if (open.focus) |focus| {
                if (!event.repeat) activateButton(state, focus);
                return true;
            }
            return true;
        },
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => return !event.mod.primary() and !event.mod.alt,
    }
}

fn nextButton(layout: Layout, current: Button, backwards: bool) Button {
    // Visual order, left to right.
    const order = [_]Button{ .copy, .secondary, .retry, .close };
    var shown: [4]Button = undefined;
    var count: usize = 0;
    for (order) |button| if (layout.buttons[@backingInt(button)] != null) {
        shown[count] = button;
        count += 1;
    };
    if (count == 0) return current;
    const position = for (shown[0..count], 0..) |button, index| {
        if (button == current) break index;
    } else 0;
    return shown[if (backwards) (position + count - 1) % count else (position + 1) % count];
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    const layout = visibleLayout() orelse return null;
    if (sel.systemCursorAt(x, y)) |cursor| return cursor;
    if (!contains(layout.panel, x, y)) return null;
    for (layout.buttons) |rect| if (rect) |r| if (contains(r, x, y)) return .pointer;
    return .default;
}

fn activateButton(state: *runtime.AppState, button: Button) void {
    switch (button) {
        .copy => {
            const detail = currentDetail();
            const text = companion_changes.plainTextAlloc(state.allocator, &detail) catch return;
            defer state.allocator.free(text);
            state.setSidebarNotice(if (state.setClipboardText(text)) "Copied the change." else "Failed to copy the change.");
        },
        .retry => {
            var key_buf: [96]u8 = undefined;
            companion_changes.retry(state.storage.pref_path, request(), &key_buf);
        },
        .close => close(state),
        .secondary => {
            const secondary = open.secondary;
            close(state);
            runSecondary(state, secondary);
        },
    }
    state.markDirty();
}

fn runSecondary(state: *runtime.AppState, secondary: Secondary) void {
    const companion_ui = @import("companion.zig");
    const index = state.companion_roster.indexForId(open.companion_id.slice()) orelse return;
    switch (secondary) {
        .none => {},
        .memory => {
            companion_ui.openFullView(state, index, .memory);
            state.requestCompanionReads();
        },
        .edit_look => companion_ui.openEditSheet(state),
        .rules => {
            companion_ui.openFullView(state, index, .rules);
            @import("companion_rules_panel.zig").showRules(state);
        },
        .skills => {
            companion_ui.openFullView(state, index, .skills);
            @import("companion_skills_panel.zig").showSkills(state);
        },
    }
}

// ---- drawing helpers ---------------------------------------------------------------

fn selectable(state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    if (value.len == 0 or rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    sel.recordLine(state, block, snap(rect), value, font, intersect(rect, clip));
    label(state, rect, value, value_color, font, clip);
}

fn label(state: *runtime.AppState, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), owned, color(value_color), font, .ui, null, intersect(rect, clip)) catch {};
}

fn textWidth(font: f32, value: []const u8) f32 {
    return text_measure.textWidth(.ui, font, value);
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

// ---- test access -----------------------------------------------------------------

/// Visible lines recorded in the last draw (tests).
pub fn recordedLines() []const LineSelection.Line {
    return sel.lines[0..sel.line_count];
}

pub fn lastPanel() ?palette.Rect {
    return if (last_layout) |layout| layout.panel else null;
}

pub fn lastButton(button: Button) ?palette.Rect {
    return if (last_layout) |layout| layout.buttons[@backingInt(button)] else null;
}
