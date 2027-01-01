//! Machines & Usage: a full-page overlay over the workspace panes, showing how
//! every paired machine is doing and what is left of every plan.
//!
//! From 980 logical px both sections stack on one scrolling page; below that a
//! Machines / Usage tab pair shows one at a time. A machine row or an account
//! opens its details: a drawer on wide windows, a full sheet on narrow ones.
//! `state/insights.zig` reads the data; this file only lays out, draws, and
//! routes input.
//!
//! Every interactive rect is recorded as a `Stop` while drawing, in visual
//! order, so clicks, hover, cursors, Tab order, and the focus ring read one
//! layout. Numbers and sentences are selectable (one `LineSelection` per
//! section, which keeps each below its line cap); clicking them selects, while
//! the rest of a row opens it.
//!
//! Keyboard: Tab / Shift+Tab move in visual order, with tabs, range, and
//! reset marks each one stop that Left / Right move within; Up / Down move
//! between rows, or scroll before anything has focus. Escape closes the open
//! filter, then a selection, then the details, then the page.

const std = @import("std");
const headless = @import("headless");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const chat_find = @import("chat_find.zig");
const companion_ui = @import("companion.zig");
const composer_mentions = @import("../state/composer_mentions.zig");
const context_menu = @import("context_menu.zig");
const insights = @import("../state/insights.zig");
const LineSelection = @import("line_selection.zig");
const provider_usage = @import("../state/provider_usage.zig");
const runtime = @import("runtime.zig");
const sidebar = @import("sidebar.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");
const utils = @import("../utils.zig");
const widgets = @import("insights_widgets.zig");
const workspace_strip = @import("workspace_strip.zig");
const wrapped_lines = @import("wrapped_lines.zig");

const protocol = headless.insights_protocol;
const Rect = palette.Rect;

/// Same layer as the needs-you list: over the panes and their popovers, under
/// the Companion (1550) and modals (2000).
pub const VIEW_Z: i32 = 1500;
const SHEET_Z: i32 = VIEW_Z + 10;
const POPUP_Z: i32 = VIEW_Z + 20;
/// Notices such as "Copied selection." while the page covers the panes.
pub const NOTICE_Z: i32 = VIEW_Z + 30;

/// Both sections fit side by side with their numbers from this width.
pub const WIDE_CSS: f32 = 980.0;
const COLUMN_MAX_CSS: f32 = 1240.0;
const SHEET_W_CSS: f32 = 440.0;
const ROW_PAD_CSS: f32 = 14.0;
const MENU_ROWS_MAX: usize = 10;
const MODELS_SHOWN: usize = 5;
const MAX_STOPS: usize = 512;
/// A month of days or two years of months still leaves readable bars.
const MAX_BUCKETS: usize = 60;

const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_CHEVRON_RIGHT = "\u{EAB6}";
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";

pub const Filter = enum { machine, provider, model };

/// What a control does. Rows carry a hash of their stable key, so focus
/// follows the row when a refresh reorders the list.
pub const Action = union(enum) {
    refresh,
    close,
    tab: insights.Tab,
    machine: u64,
    usage_view: insights.UsageView,
    filter: Filter,
    range: insights.Range,
    /// Reset on the timeline, and the same reset in the agenda below it.
    mark: u64,
    agenda: u64,
    account: u64,
    /// Show all of a provider's models, or only the largest.
    models: u64,
    sheet_close,
    manage_pairing,

    /// Members of one group are a single Tab stop with arrows inside.
    fn grouped(self: Action) bool {
        return switch (self) {
            .tab, .usage_view, .range, .mark => true,
            else => false,
        };
    }

    fn row(self: Action) bool {
        return switch (self) {
            .machine, .agenda, .account => true,
            else => false,
        };
    }
};

const Layer = enum { page, sheet };

const Stop = struct {
    rect: Rect,
    /// Where the pointer reaches it (its scroll area).
    clip: Rect,
    action: Action,
    layer: Layer,
    /// Row key for actions that open something. `Ctx.stop` copies it into the
    /// frame: input arrives after a poll may have freed the row it came from.
    key: []const u8 = "",
    /// Current member of its group; Tab enters the group here.
    selected: bool = false,
    /// Rows touch their neighbours, so their focus ring sits inside.
    inset_ring: bool = false,
};

const SectionId = enum(u8) { machines, usage, sheet };

const Section = struct {
    text: LineSelection = .{},
    /// Lines laid out this frame, recorded or not.
    seen: usize = 0,
    /// Of those, the ones on screen.
    visible: usize = 0,
    /// Last frame had more lines than one selection holds: record only those
    /// near the viewport, never just the first ones.
    sparse: bool = false,
    /// How far past the viewport a sparse section still records.
    margin: f32 = 0.0,
};

const Menu = struct { filter: Filter, highlight: usize = 0, first: usize = 0, keyboard: bool = false };
const MenuItem = struct { label: []const u8, value: ?[]const u8, selected: bool };

const TipLine = struct { slot: ?usize = null, label: []const u8, value: []const u8 = "" };
const Tip = struct { x: f32, y: f32, lines: []const TipLine };

const View = struct {
    /// `insights.State.open_seq` this view was reset for.
    seq: u32 = 0,
    rect: Rect = .{},
    body: Rect = .{},
    sheet: Rect = .{},
    sheet_body: Rect = .{},
    wide: bool = true,
    scroll_y: f32 = 0.0,
    max_scroll: f32 = 0.0,
    sheet_scroll_y: f32 = 0.0,
    sheet_max_scroll: f32 = 0.0,
    stops: []Stop = &.{},
    stop_count: usize = 0,
    focus: ?Action = null,
    /// Drawn only once the keyboard moved it.
    focus_visible: bool = false,
    scroll_to_focus: bool = false,
    /// Page focus to come back to when the details close.
    page_focus: ?Action = null,
    page_focus_visible: bool = false,
    menu: ?Menu = null,
    menu_rect: Rect = .{},
    menu_items: []const MenuItem = &.{},
    menu_row_h: f32 = 0.0,
    /// Reset a timeline mark pointed at; its agenda row stays tinted.
    marked: ?u64 = null,
    expanded_provider: ?u64 = null,
    hovered: ?Action = null,
    hovered_bucket: ?usize = null,
    tip: ?Tip = null,
    chart_rects: [2]Rect = .{ .{}, .{} },
    chart_count: usize = 0,
    /// Selection when opened; navigating elsewhere closes the page.
    project_index: usize = 0,
    thread_index: ?usize = null,
};

var view: View = .{};
var sections: [3]Section = @splat(.{});

/// Tests share one process and these statics.
pub fn resetForTesting() void {
    view = .{};
    for (&sections) |*section| section.* = .{};
}

// ---- layout context -----------------------------------------------------------

/// One column being laid out. `y` advances as blocks are added; a copy with
/// `draw = false` measures the same code without drawing or recording.
const Ctx = struct {
    state: *runtime.AppState,
    arena: std.mem.Allocator,
    now: i64,
    section: SectionId,
    layer: Layer,
    clip: Rect,
    x: f32,
    y: f32,
    w: f32,
    draw: bool = true,
    /// Next selection block; advances even while measuring.
    block: u32 = 1,

    fn css(self: *const Ctx) f32 {
        return self.w / theme.scaledUi(1.0);
    }

    fn gap(self: *Ctx, value: f32) void {
        self.y += theme.scaledUi(value);
    }

    fn visible(self: *const Ctx, rect: Rect) bool {
        return rect.y + rect.h > self.clip.y and rect.y < self.clip.y + self.clip.h;
    }

    fn print(self: *const Ctx, comptime fmt: []const u8, args: anytype) []const u8 {
        return self.arena.print(fmt, args) catch "";
    }

    fn dupe(self: *const Ctx, value: []const u8) []const u8 {
        return self.arena.dupe(u8, value) catch "";
    }

    /// Records an interactive rect; true when the pointer is on it.
    fn stop(self: *Ctx, value: Stop) bool {
        if (!self.draw) return false;
        if (view.stop_count < view.stops.len) {
            var owned = value;
            // Without its key a row would open the wrong thing; leave it inert.
            owned.key = self.arena.dupe(u8, value.key) catch return false;
            view.stops[view.stop_count] = owned;
            view.stop_count += 1;
        }
        return hoverable(self.layer) and contains(intersect(value.rect, value.clip), mouseX(self.state), mouseY(self.state));
    }
};

fn mouseX(state: *const runtime.AppState) f32 {
    return state.transcript_controller.palette_mouse_x;
}

fn mouseY(state: *const runtime.AppState) f32 {
    return state.transcript_controller.palette_mouse_y;
}

/// Only the topmost layer reacts to the pointer.
fn hoverable(layer: Layer) bool {
    if (view.menu != null) return false;
    for (&sections) |*section| if (section.text.ownsPointer()) return false;
    return layer == .sheet or view.sheet.w <= 0.0;
}

const Font = struct { size: f32, role: palette.FontRole = .ui };

fn font(css: f32) Font {
    return .{ .size = theme.scaledUi(css) };
}

fn bold(css: f32) Font {
    return .{ .size = theme.scaledUi(css), .role = .ui_bold };
}

fn lineHeight(f: Font) f32 {
    return @round(f.size * 1.35);
}

fn width(f: Font, value: []const u8) f32 {
    return text_measure.textWidth(f.role, f.size, value);
}

/// `value` cut to `max_w` with an ellipsis; frame-lifetime.
fn fitted(ctx: *const Ctx, f: Font, value: []const u8, max_w: f32) []const u8 {
    if (width(f, value) <= max_w) return value;
    const buf = ctx.arena.alloc(u8, value.len + 4) catch return value;
    return workspace_strip.ellipsize(buf, value, max_w, f.size, f.role);
}

/// The first wording that fits, else the last one cut to size.
fn bestFit(ctx: *const Ctx, f: Font, options: []const []const u8, max_w: f32) []const u8 {
    for (options) |option| if (width(f, option) <= max_w) return option;
    return fitted(ctx, f, options[options.len - 1], max_w);
}

fn queueText(state: *runtime.AppState, rect: Rect, value: []const u8, color: [4]f32, f: Font, clip: Rect) void {
    if (value.len == 0 or rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), owned, widgets.paletteColor(color), f.size, f.role, null, clip) catch {};
}

/// Label on a control or chrome: never selectable.
fn label(ctx: *const Ctx, x: f32, y: f32, value: []const u8, color: [4]f32, f: Font) void {
    if (!ctx.draw) return;
    queueText(ctx.state, .{ .x = x, .y = y, .w = width(f, value) + 1.0, .h = lineHeight(f) }, value, color, f, ctx.clip);
}

/// One selectable line.
fn content(ctx: *Ctx, x: f32, y: f32, value: []const u8, color: [4]f32, f: Font) void {
    const block = ctx.block;
    ctx.block += 1;
    if (!ctx.draw or value.len == 0) return;
    const rect: Rect = .{ .x = x, .y = y, .w = width(f, value) + 1.0, .h = lineHeight(f) };
    const section = &sections[@backingInt(ctx.section)];
    section.seen += 1;
    if (rect.y + rect.h > ctx.clip.y and rect.y < ctx.clip.y + ctx.clip.h) section.visible += 1;
    if (!section.sparse or (rect.y + rect.h > ctx.clip.y - section.margin and rect.y < ctx.clip.y + ctx.clip.h + section.margin)) {
        section.text.recordRoleLine(ctx.state, block, snap(rect), value, f.size, f.role, ctx.clip);
    }
    queueText(ctx.state, rect, value, color, f, ctx.clip);
}

/// Selectable sentence wrapped to the column; advances `y`.
fn paragraph(ctx: *Ctx, value: []const u8, color: [4]f32, f: Font) void {
    if (value.len == 0) return;
    const lines = wrapped_lines.wrapAlloc(ctx.arena, f.role, f.size, value, @max(ctx.w, 1.0)) catch return;
    for (lines) |line| {
        content(ctx, ctx.x, ctx.y, std.mem.trimEnd(u8, line, " "), color, f);
        ctx.y += lineHeight(f);
    }
}

fn textColor() [4]f32 {
    return theme.COLOR_WHITE;
}

fn muted() [4]f32 {
    return theme.COLOR_TEXT_MUTED;
}

fn subtle() [4]f32 {
    return theme.COLOR_TEXT_SUBTLE;
}

fn toneText(tone: widgets.Tone) [4]f32 {
    return if (tone == .normal) textColor() else theme.legibleOn(widgets.toneColor(tone), cardFill());
}

fn cardFill() [4]f32 {
    return theme.ui.surfaceChrome();
}

fn divider(ctx: *const Ctx, x: f32, y: f32, w: f32) void {
    if (!ctx.draw) return;
    const h = theme.ui.hairlineWidth();
    ctx.state.palette_overlay_batch.rectClipped(ctx.state.allocator, .{ .x = @round(x), .y = @round(y), .w = @round(x + w) - @round(x), .h = h }, widgets.paletteColor(theme.ui.dividerColor()), ctx.clip) catch {};
}

fn fillRounded(ctx: *const Ctx, rect: Rect, color: [4]f32, radius: f32) void {
    if (!ctx.draw or !ctx.visible(rect)) return;
    ctx.state.palette_overlay_batch.roundedRectClipped(ctx.state.allocator, theme.ui.snapEdges(rect), widgets.paletteColor(color), radius, ctx.clip) catch {};
}

fn bordered(ctx: *const Ctx, rect: Rect, fill: [4]f32, border: [4]f32, radius_css: f32) void {
    if (!ctx.draw or !ctx.visible(rect)) return;
    ctx.state.palette_overlay_batch.panelClipped(ctx.state.allocator, theme.ui.snapEdges(rect), widgets.paletteColor(fill), widgets.paletteColor(border), theme.scaledUi(radius_css), theme.ui.hairlineWidth(), ctx.clip) catch {};
}

/// Bordered surface around `body`, sized by measuring it first. With an
/// action the whole card is one control.
fn card(ctx: *Ctx, pad_css: f32, target: ?Stop, comptime body: anytype, args: anytype) void {
    const pad = theme.scaledUi(pad_css);
    const top = @round(ctx.y);
    var inner = ctx.*;
    inner.x += pad;
    inner.w = @max(inner.w - pad * 2.0, 1.0);
    inner.y = top + pad;
    var probe = inner;
    probe.draw = false;
    @call(.auto, body, .{&probe} ++ args);
    const h = @round(probe.y + pad - top);
    if (ctx.draw) {
        const rect: Rect = .{ .x = ctx.x, .y = top, .w = ctx.w, .h = h };
        var hovered = false;
        if (target) |value| {
            var sized = value;
            sized.rect = rect;
            hovered = ctx.stop(sized);
        }
        const fill = if (hovered) theme.mix(cardFill(), textColor(), 0.03) else cardFill();
        bordered(ctx, rect, fill, if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle(), theme.ui.RADIUS_LG);
        @call(.auto, body, .{&inner} ++ args);
    }
    ctx.block = probe.block;
    ctx.y = top + h;
}

fn heading(ctx: *Ctx, value: []const u8) void {
    const f = bold(theme.ui.FONT_SECTION);
    label(ctx, ctx.x, ctx.y, value, textColor(), f);
    ctx.y += lineHeight(f);
}

fn chevron(ctx: *const Ctx, right: f32, center_y: f32) void {
    const size = theme.scaledUi(14.0);
    label(ctx, right - size, center_y - size * 0.68, NF_COD_CHEVRON_RIGHT, subtle(), .{ .size = size, .role = .icon });
}

const ButtonKind = enum { secondary, ghost };

fn buttonWidth(value: []const u8) f32 {
    return @round(width(font(theme.ui.FONT_BODY), value) + theme.scaledUi(24.0));
}

fn button(ctx: *Ctx, rect: Rect, value: []const u8, action: Action, kind: ButtonKind) void {
    const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = action, .layer = ctx.layer });
    if (kind == .secondary) {
        bordered(ctx, rect, if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl(), if (hovered) theme.ui.borderControlHover() else theme.ui.borderControl(), theme.ui.RADIUS_SM);
    } else if (hovered) fillRounded(ctx, rect, theme.ui.surfaceRowHover(), theme.scaledUi(theme.ui.RADIUS_SM));
    const f = font(theme.ui.FONT_BODY);
    label(ctx, rect.x + (rect.w - width(f, value)) * 0.5, rect.y + (rect.h - lineHeight(f)) * 0.5, value, textColor(), f);
}

fn closeButton(ctx: *Ctx, rect: Rect, action: Action) void {
    const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = action, .layer = ctx.layer });
    if (hovered) fillRounded(ctx, rect, theme.ui.surfaceRowHover(), theme.scaledUi(theme.ui.RADIUS_SM));
    const size = theme.scaledUi(15.0);
    const at = text_measure.centeredGlyphOrigin(.icon, NF_COD_CLOSE, size, rect.x + rect.w * 0.5, rect.y + rect.h * 0.5);
    if (ctx.draw) queueText(ctx.state, .{ .x = at.x, .y = at.y, .w = size * 1.2, .h = size * 1.2 }, NF_COD_CLOSE, if (hovered) textColor() else muted(), .{ .size = size, .role = .icon }, ctx.clip);
}

const Segment = struct { label: []const u8, action: Action, selected: bool };

fn segmentWidth(value: []const u8) f32 {
    return @round(width(font(theme.ui.FONT_BODY), value) + theme.scaledUi(26.0));
}

fn segmentedWidth(segments: []const Segment) f32 {
    var w: f32 = 0.0;
    for (segments) |segment| w += segmentWidth(segment.label);
    return w;
}

/// The app's joined segmented control: one track, the selected part tinted.
fn segmented(ctx: *Ctx, x: f32, y: f32, segments: []const Segment) void {
    const h = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    const base = theme.segmentedTrackFill();
    const radius = theme.ui.RADIUS_SM;
    bordered(ctx, .{ .x = x, .y = y, .w = segmentedWidth(segments), .h = h }, base, theme.segmentedTrackBorder(base), radius);
    const f = font(theme.ui.FONT_BODY);
    var left = @round(x);
    for (segments) |segment| {
        const rect: Rect = .{ .x = left, .y = @round(y), .w = segmentWidth(segment.label), .h = h };
        const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = segment.action, .layer = ctx.layer, .selected = segment.selected });
        if (segment.selected) {
            bordered(ctx, rect, theme.segmentedSelectedFill(base), theme.segmentedSelectedBorder(base), radius);
        } else if (hovered) {
            const inset = theme.ui.hairlineWidth();
            fillRounded(ctx, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - inset * 2.0, .h = rect.h - inset * 2.0 }, theme.segmentedHoverFill(), theme.scaledUi(radius) - inset);
        }
        label(ctx, rect.x + (rect.w - width(f, segment.label)) * 0.5, rect.y + (h - lineHeight(f)) * 0.5, segment.label, if (segment.selected) textColor() else muted(), f);
        left += rect.w;
    }
}

// ---- page ---------------------------------------------------------------------

pub fn isOpen(state: *const runtime.AppState) bool {
    return state.insights.open;
}

fn currentThreadIndex(state: *const runtime.AppState) ?usize {
    const projects = state.project_controller.projects.items;
    if (state.project_controller.selected_index >= projects.len) return null;
    return projects[state.project_controller.selected_index].selected_thread_index;
}

/// Called every frame from `layout.renderRoot` with the workspace content rect.
pub fn render(state: *runtime.AppState, rect: Rect) void {
    if (!state.insights.open) {
        if (view.seq != 0) resetForTesting();
        return;
    }
    if (view.seq != state.insights.open_seq) {
        resetForTesting();
        view.seq = state.insights.open_seq;
        view.project_index = state.project_controller.selected_index;
        view.thread_index = currentThreadIndex(state);
        chat_find.close(state, false);
        // Opened from one of these with Enter: the keyboard now belongs here.
        sidebar.clearKeyboardFocus(state);
        workspace_strip.clearKeyboardFocus(state);
    }
    const companion = &state.companion_controller;
    if (composer_mentions.needsListOpen() or (companion.visibility == .sidecar_open and companion.expanded) or
        state.project_controller.selected_index != view.project_index or !std.meta.eql(currentThreadIndex(state), view.thread_index))
    {
        // The user went somewhere else, which already moved the keyboard.
        state.insights.hide();
        resetForTesting();
        return;
    }

    const arena = state.palette_frame_text_arena.allocator();
    view.stops = arena.alloc(Stop, MAX_STOPS) catch &.{};
    view.stop_count = 0;
    view.chart_count = 0;
    view.tip = null;
    view.rect = rect;
    view.wide = rect.w / theme.scaledUi(1.0) >= WIDE_CSS;
    // Known before the page draws, so its rows don't react under the sheet.
    view.sheet = if (state.insights.drilldown == null) .{} else if (view.wide) blk: {
        const w = @round(@min(theme.scaledUi(SHEET_W_CSS), rect.w));
        break :blk .{ .x = rect.x + rect.w - w, .y = rect.y, .w = w, .h = rect.h };
    } else rect;

    const previous_z = state.palette_overlay_batch.setZIndex(VIEW_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    state.palette_overlay_batch.rect(state.allocator, snap(rect), widgets.paletteColor(theme.background())) catch {};

    var ctx: Ctx = .{
        .state = state,
        .arena = arena,
        .now = platform_runtime.unixTimestampMs(),
        .section = .machines,
        .layer = .page,
        .clip = rect,
        .x = rect.x,
        .y = rect.y,
        .w = rect.w,
    };
    const header_h = header(&ctx, rect);
    view.body = .{ .x = rect.x, .y = rect.y + header_h, .w = rect.w, .h = @max(rect.h - header_h, 0.0) };
    renderBody(&ctx);
    if (view.sheet.w > 0.0) renderSheet(&ctx) else sections[@backingInt(SectionId.sheet)].text.beginFrame(rect);

    if (view.focus) |focus| if (stopFor(focus) == null) {
        // The focused row is gone (removed machine, other tab).
        view.focus = null;
        view.focus_visible = false;
    };
    scrollFocusIntoView(state);
    drawFocusRing(state);
    _ = state.palette_overlay_batch.setZIndex(POPUP_Z);
    renderMenu(&ctx);
    if (view.menu == null) renderTip(&ctx);
    for (&sections) |*section| section.text.drawMenu(state);
}

/// Title, age, Refresh, Close, and the section tabs on narrow windows.
/// Returns the fixed height above the scrolling body.
fn header(ctx: *Ctx, rect: Rect) f32 {
    const state = ctx.state;
    const pad = theme.scaledUi(if (view.wide) 28.0 else 16.0);
    const bar_h = @round(theme.scaledUi(theme.ui.HEADER_H));
    const control = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    const control_y = @round(rect.y + (bar_h - control) * 0.5);
    const close_rect: Rect = .{ .x = @round(rect.x + rect.w - pad - control), .y = control_y, .w = control, .h = control };
    const refresh_w = buttonWidth("Refresh");
    const refresh_rect: Rect = .{ .x = close_rect.x - theme.scaledUi(8.0) - refresh_w, .y = control_y, .w = refresh_w, .h = control };

    const title = bold(theme.ui.FONT_TITLE);
    const meta = font(theme.ui.FONT_META);
    const text_w = @max(refresh_rect.x - theme.scaledUi(12.0) - rect.x - pad, 1.0);
    const top = rect.y + (bar_h - lineHeight(title) - lineHeight(meta)) * 0.5;
    label(ctx, rect.x + pad, top, fitted(ctx, title, "Machines & Usage", text_w), textColor(), title);
    label(ctx, rect.x + pad, top + lineHeight(title), fitted(ctx, meta, freshnessText(ctx), text_w), muted(), meta);
    button(ctx, refresh_rect, "Refresh", .refresh, .secondary);
    closeButton(ctx, close_rect, .close);

    var h = bar_h;
    if (!view.wide) {
        const tab = state.insights.active_tab;
        segmented(ctx, rect.x + pad, rect.y + h, &.{
            .{ .label = "Machines", .action = .{ .tab = .machines }, .selected = tab == .machines },
            .{ .label = "Usage", .action = .{ .tab = .usage }, .selected = tab == .usage },
        });
        h += control + @round(theme.scaledUi(10.0));
    }
    divider(ctx, rect.x, rect.y + h - theme.ui.hairlineWidth(), rect.w);
    return h;
}

/// "Updated 4 m ago" for what is on screen, or that it is being read.
fn freshnessText(ctx: *const Ctx) []const u8 {
    const data = &ctx.state.insights;
    const metrics_at = if (data.machines()) |result| result.generated_at_ms else 0;
    const usage_at = data.usageGeneratedAt();
    const at = if (!view.wide) (if (data.active_tab == .machines) metrics_at else usage_at) else if (metrics_at == 0) usage_at else if (usage_at == 0) metrics_at else @min(metrics_at, usage_at);
    if (at == 0) return if (data.loading()) "Reading…" else "Not read yet";
    // Quiet background polls don't flicker the line; a pressed Refresh shows.
    const refreshing = for ([_]*const insights.Lane{ &data.metrics, &data.limits, &data.measured }) |lane| {
        if (lane.refreshing()) break true;
    } else false;
    if (refreshing) return "Refreshing…";
    var buf: [48]u8 = undefined;
    return ctx.print("Updated {s}", .{widgets.ageText(&buf, ctx.now, at)});
}

fn renderBody(ctx: *Ctx) void {
    const state = ctx.state;
    const body = view.body;
    const pad = theme.scaledUi(if (view.wide) 28.0 else 16.0);
    const column = @round(@min(body.w - pad * 2.0, theme.scaledUi(COLUMN_MAX_CSS)));
    ctx.clip = body;
    ctx.w = @max(column, 1.0);
    ctx.x = @round(body.x + (body.w - column) * 0.5);
    ctx.y = body.y + theme.scaledUi(20.0) - view.scroll_y;

    beginSection(.machines, body);
    beginSection(.usage, body);
    if (view.wide or state.insights.active_tab == .machines) {
        ctx.section = .machines;
        ctx.block = 1;
        machinesSection(ctx);
        ctx.gap(28.0);
    }
    if (view.wide or state.insights.active_tab == .usage) {
        ctx.section = .usage;
        ctx.block = 1;
        usageSection(ctx);
        ctx.gap(28.0);
    }
    const content_h = ctx.y + view.scroll_y - body.y;
    view.max_scroll = @max(content_h - body.h, 0.0);
    view.scroll_y = std.math.clamp(view.scroll_y, 0.0, view.max_scroll);
    scrollbar(state, body, view.scroll_y, view.max_scroll);
}

fn beginSection(id: SectionId, bounds: Rect) void {
    const section = &sections[@backingInt(id)];
    section.sparse = section.seen > LineSelection.MAX_LINES;
    // Lines past the viewport only get what the visible ones leave over: the
    // selection keeps the first lines it is given, so rows above the viewport
    // would otherwise push out rows on screen.
    const spare: f32 = @floatFromInt(LineSelection.MAX_LINES -| section.visible);
    const on_screen: f32 = @floatFromInt(@max(section.visible, 1));
    section.margin = bounds.h * @min(spare / on_screen * 0.25, 0.5);
    section.seen = 0;
    section.visible = 0;
    section.text.beginFrame(bounds);
}

fn scrollbar(state: *runtime.AppState, area: Rect, scroll: f32, max_scroll: f32) void {
    if (max_scroll <= 0.0 or area.h <= 0.0) return;
    const w = @round(theme.scaledUi(4.0));
    const thumb = @max(@round(area.h * area.h / (area.h + max_scroll)), theme.scaledUi(24.0));
    const rect: Rect = .{ .x = @round(area.x + area.w - w * 1.5), .y = @round(area.y + (area.h - thumb) * scroll / max_scroll), .w = w, .h = thumb };
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, widgets.paletteColor(theme.scrollbarThumb(false)), w * 0.5, area) catch {};
}

// ---- machines -----------------------------------------------------------------

fn machinesSection(ctx: *Ctx) void {
    const data = &ctx.state.insights;
    heading(ctx, "Machines");
    ctx.gap(10.0);
    const meta = font(theme.ui.FONT_META);
    const result = data.machines();
    if (data.metrics.failure) |failure| {
        paragraph(ctx, failure, muted(), meta);
        ctx.gap(8.0);
    }
    const hosts = if (result) |value| value.hosts else {
        if (data.metrics.failure == null) paragraph(ctx, "Reading machines…", muted(), meta);
        return;
    };
    if (hosts.len == 0) return paragraph(ctx, "No machines to show.", muted(), meta);
    card(ctx, 0.0, null, machineRows, .{hosts});
}

fn machineRows(ctx: *Ctx, hosts: []const insights.MachineOverviewRow) void {
    for (hosts, 0..) |*host, index| {
        if (index > 0) {
            divider(ctx, ctx.x, ctx.y, ctx.w);
            ctx.y += theme.ui.hairlineWidth();
        }
        machineRow(ctx, host);
    }
}

fn hostColor(state: []const u8) [4]f32 {
    const State = protocol.HostState;
    if (std.mem.eql(u8, state, State.ok)) return theme.success();
    if (std.mem.eql(u8, state, State.access_revoked) or std.mem.eql(u8, state, State.identity_changed)) return theme.danger();
    if (std.mem.eql(u8, state, State.unresponsive) or std.mem.eql(u8, state, State.needs_update)) return theme.warning();
    return subtle();
}

/// The machine's state in words. Old values keep the time they are from.
fn machineStateText(ctx: *const Ctx, host: *const insights.MachineOverviewRow) []const u8 {
    var buf: [128]u8 = undefined;
    const problem = widgets.hostStateText(&buf, host.state, host.last_ok_ms, host.sampled_at_ms, ctx.now);
    if (problem.len > 0) return ctx.dupe(problem);
    if (host.metrics == null) return if (host.pending) "Reading…" else "Status unavailable";
    if (host.stale) if (host.sampled_at_ms) |at| {
        var time_buf: [32]u8 = undefined;
        return ctx.print("Values from {s}", .{widgets.dayTime(&time_buf, ctx.now, at)});
    };
    return if (host.local) "This machine" else "Online";
}

/// What a machine without a fresh answer last reported, on its one line.
fn lastValuesText(ctx: *const Ctx, host: *const insights.MachineOverviewRow) []const u8 {
    const metrics = host.metrics orelse return "";
    const at = host.sampled_at_ms orelse metrics.sampled_at_ms;
    if (at <= 0) return "";
    var parts: std.ArrayList(u8) = .empty;
    var buf: [64]u8 = undefined;
    // "Not answering · values from 14:02" already names the time.
    if (!std.mem.eql(u8, host.state, protocol.HostState.unresponsive)) {
        parts.appendSlice(ctx.arena, ctx.print("at {s}", .{widgets.dayTime(&buf, ctx.now, at)})) catch return "";
    }
    if (metrics.cpu) |cpu| if (widgets.cpuPercent(cpu)) |percent| appendPart(ctx, &parts, ctx.print("CPU {d:.0}%", .{percent}));
    if (metrics.memory) |memory| appendPart(ctx, &parts, ctx.print("memory {d:.0}%", .{widgets.share(memory.used_bytes, memory.total_bytes) * 100.0}));
    if (metrics.disks.len > 0) appendPart(ctx, &parts, ctx.print("{s} free", .{widgets.bytesText(&buf, metrics.disks[0].available_bytes)}));
    return parts.items;
}

fn appendPart(ctx: *const Ctx, parts: *std.ArrayList(u8), value: []const u8) void {
    if (parts.items.len > 0) parts.appendSlice(ctx.arena, " · ") catch return;
    parts.appendSlice(ctx.arena, value) catch return;
}

fn machineRow(ctx: *Ctx, host: *const insights.MachineOverviewRow) void {
    const pad_x = theme.scaledUi(16.0);
    const pad_y = theme.scaledUi(ROW_PAD_CSS);
    const name_font = bold(theme.ui.FONT_BODY);
    const meta = font(theme.ui.FONT_META);
    const full = std.mem.eql(u8, host.state, protocol.HostState.ok) and host.metrics != null;
    const roomy = ctx.css() >= 760.0;
    const key = insights.rowKey(host.*);
    const top = ctx.y;
    const left = ctx.x + pad_x;
    const dot = @round(theme.scaledUi(8.0));
    const text_x = left + dot + theme.scaledUi(10.0);
    const right = ctx.x + ctx.w - pad_x;
    const inner_right = right - theme.scaledUi(22.0);
    const two_lines = lineHeight(name_font) + theme.scaledUi(2.0) + lineHeight(meta);
    const h = @round(if (!full)
        pad_y * 2.0 + (if (roomy) lineHeight(name_font) else two_lines)
    else if (roomy)
        pad_y * 2.0 + @max(meterHeight(), two_lines)
    else
        pad_y * 2.0 + two_lines + theme.scaledUi(12.0) + meterHeight());

    const rect: Rect = .{ .x = ctx.x, .y = top, .w = ctx.w, .h = h };
    const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = .{ .machine = hash(key, "") }, .layer = ctx.layer, .key = key, .inset_ring = true });
    if (hovered) {
        const inset = theme.scaledUi(4.0);
        fillRounded(ctx, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - inset * 2.0, .h = rect.h - inset * 2.0 }, theme.ui.surfaceRowHover(), theme.scaledUi(theme.ui.RADIUS_MD));
    }
    const text_top = if (roomy and full) top + (h - two_lines) * 0.5 else top + pad_y;
    fillRounded(ctx, .{ .x = left, .y = @round(text_top + (lineHeight(name_font) - dot) * 0.5), .w = dot, .h = dot }, hostColor(host.state), dot * 0.5);
    chevron(ctx, right, if (roomy) top + h * 0.5 else text_top + lineHeight(name_font) * 0.5);
    const state_text = machineStateText(ctx, host);

    if (!full) {
        const old = lastValuesText(ctx, host);
        const status = if (old.len > 0) ctx.print("{s} · {s}", .{ state_text, old }) else state_text;
        if (roomy) {
            const name = fitted(ctx, name_font, host.label, (inner_right - text_x) * 0.4);
            label(ctx, text_x, text_top, name, textColor(), name_font);
            const status_x = text_x + width(name_font, name) + theme.scaledUi(14.0);
            content(ctx, status_x, text_top + (lineHeight(name_font) - lineHeight(meta)) * 0.5, bestFit(ctx, meta, &.{ status, state_text }, inner_right - status_x), muted(), meta);
        } else {
            label(ctx, text_x, text_top, fitted(ctx, name_font, host.label, inner_right - text_x), textColor(), name_font);
            content(ctx, text_x, text_top + lineHeight(name_font) + theme.scaledUi(2.0), bestFit(ctx, meta, &.{ status, state_text }, inner_right - text_x), muted(), meta);
        }
        ctx.y = top + h;
        return;
    }

    const metrics = &host.metrics.?;
    var agents_buf: [96]u8 = undefined;
    const agents = ctx.dupe(widgets.agentsText(&agents_buf, metrics.agents));
    const total = right - left;
    const name_w = if (roomy) total * 0.24 else inner_right - text_x;
    const agents_max = if (roomy) total * 0.19 else (inner_right - text_x) * 0.6;
    const chip_text = bestFit(ctx, meta, &.{agents}, agents_max - theme.scaledUi(20.0));
    const chip_w = @round(width(meta, chip_text) + theme.scaledUi(20.0));
    const name_room = if (roomy) name_w - (text_x - left) else name_w - chip_w - theme.scaledUi(8.0);
    label(ctx, text_x, text_top, fitted(ctx, name_font, host.label, name_room), textColor(), name_font);
    const meters_x = if (roomy) left + name_w + theme.scaledUi(16.0) else text_x;
    content(ctx, text_x, text_top + lineHeight(name_font) + theme.scaledUi(2.0), fitted(ctx, meta, state_text, if (roomy) name_room else name_w), muted(), meta);

    const meters_right = if (roomy) inner_right - agents_max - theme.scaledUi(16.0) else right;
    const gap = theme.scaledUi(if (roomy) 24.0 else 14.0);
    const meter_w = @max((meters_right - meters_x - gap * 2.0) / 3.0, 1.0);
    const meters_y = if (roomy) top + (h - meterHeight()) * 0.5 else text_top + two_lines + theme.scaledUi(12.0);
    machineMeters(ctx, metrics, .{ .x = meters_x, .y = meters_y, .w = meter_w, .h = meterHeight() }, gap);

    const chip_h = @round(theme.scaledUi(22.0));
    const chip: Rect = .{ .x = inner_right - chip_w, .y = @round(if (roomy) top + (h - chip_h) * 0.5 else text_top + (lineHeight(name_font) - chip_h) * 0.5), .w = chip_w, .h = chip_h };
    fillRounded(ctx, chip, theme.ui.surfaceRecessed(), chip_h * 0.5);
    label(ctx, chip.x + theme.scaledUi(10.0), chip.y + (chip_h - lineHeight(meta)) * 0.5, chip_text, if (metrics.agents.waiting > 0) textColor() else muted(), meta);
    ctx.y = top + h;
}

fn meterHeight() f32 {
    return lineHeight(font(theme.ui.FONT_META)) + theme.scaledUi(5.0) + @round(theme.scaledUi(4.0)) + theme.scaledUi(5.0) + lineHeight(font(theme.ui.FONT_MICRO));
}

/// CPU, memory, and the home disk side by side; `first` is the CPU cell.
fn machineMeters(ctx: *Ctx, metrics: *const protocol.HostMetrics, first: Rect, gap: f32) void {
    var cell = first;
    cpuMeter(ctx, cell, metrics.cpu);
    cell.x += first.w + gap;
    memoryMeter(ctx, cell, metrics.memory);
    cell.x += first.w + gap;
    diskMeter(ctx, cell, "Disk", if (metrics.disks.len > 0) metrics.disks[0] else null);
}

fn cpuMeter(ctx: *Ctx, cell: Rect, cpu: ?protocol.CpuMetrics) void {
    const value = cpu orelse return unavailableMeter(ctx, cell, "CPU");
    const percent = widgets.cpuPercent(value) orelse return unavailableMeter(ctx, cell, "CPU");
    const busy = widgets.cpuBusy(value);
    meter(ctx, cell, "CPU", &.{ctx.print("{d:.0}%{s}", .{ percent, if (busy) " · high" else "" })}, percent / 100.0, busy, ctx.print("{d} core{s}", .{ value.cores, plural(value.cores) }));
}

fn memoryMeter(ctx: *Ctx, cell: Rect, memory: ?protocol.MemoryMetrics) void {
    const value = memory orelse return unavailableMeter(ctx, cell, "Memory");
    var buf: [64]u8 = undefined;
    const busy = widgets.memoryBusy(value);
    const used = widgets.share(value.used_bytes, value.total_bytes);
    const ratio = ctx.dupe(widgets.ratioText(&buf, value.used_bytes, value.total_bytes));
    const free = value.available_bytes orelse value.total_bytes -| value.used_bytes;
    const available = ctx.print("{s} available{s}", .{ widgets.bytesText(&buf, free), if (value.limited) " · limited" else "" });
    const percent = ctx.print("{d:.0}%", .{used * 100.0});
    if (busy) {
        meter(ctx, cell, "Memory", &.{ ctx.print("{s} · high", .{ratio}), ctx.print("{s} · high", .{percent}) }, used, true, available);
    } else meter(ctx, cell, "Memory", &.{ ratio, percent }, used, false, available);
}

fn diskMeter(ctx: *Ctx, cell: Rect, name: []const u8, disk: ?protocol.DiskMetrics) void {
    const value = disk orelse return unavailableMeter(ctx, cell, name);
    if (value.total_bytes == 0) return unavailableMeter(ctx, cell, name);
    var buf: [64]u8 = undefined;
    const low = widgets.diskLow(value);
    const free = ctx.print("{s} free{s}", .{ widgets.bytesText(&buf, value.available_bytes), if (low) " · low" else "" });
    const short = ctx.dupe(widgets.bytesText(&buf, value.available_bytes));
    meter(ctx, cell, name, &.{ free, short }, 1.0 - widgets.share(value.available_bytes, value.total_bytes), low, ctx.print("of {s}", .{widgets.bytesText(&buf, value.total_bytes)}));
}

/// A reading the machine could not take is missing, never zero.
fn unavailableMeter(ctx: *Ctx, cell: Rect, name: []const u8) void {
    const meta = font(theme.ui.FONT_META);
    label(ctx, cell.x, cell.y, name, muted(), meta);
    content(ctx, cell.x, cell.y + lineHeight(meta) + theme.scaledUi(3.0), fitted(ctx, meta, "Unavailable", cell.w), subtle(), meta);
}

fn meter(ctx: *Ctx, cell: Rect, name: []const u8, values: []const []const u8, fraction: f64, warn: bool, detail: []const u8) void {
    const meta = font(theme.ui.FONT_META);
    const micro = font(theme.ui.FONT_MICRO);
    label(ctx, cell.x, cell.y, name, muted(), meta);
    const value = bestFit(ctx, meta, values, @max(cell.w - width(meta, name) - theme.scaledUi(8.0), 1.0));
    content(ctx, cell.x + cell.w - width(meta, value), cell.y, value, if (warn) toneText(.warning) else textColor(), meta);
    const bar_y = @round(cell.y + lineHeight(meta) + theme.scaledUi(5.0));
    const bar_h = @round(theme.scaledUi(4.0));
    if (ctx.draw) widgets.drawMeter(ctx.state, .{ .x = cell.x, .y = bar_y, .w = cell.w, .h = bar_h }, fraction, warn, ctx.clip);
    content(ctx, cell.x, bar_y + bar_h + theme.scaledUi(5.0), fitted(ctx, micro, detail, cell.w), subtle(), micro);
}

fn plural(count: anytype) []const u8 {
    return if (count == 1) "" else "s";
}

// ---- usage --------------------------------------------------------------------

fn usageSection(ctx: *Ctx) void {
    heading(ctx, "Usage");
    ctx.gap(10.0);
    toolbar(ctx);
    ctx.gap(16.0);
    switch (ctx.state.insights.usage_view) {
        .limits => limitsView(ctx),
        .tokens, .cost => measuredView(ctx),
    }
}

/// View, filters, and range, wrapping onto more rows when they don't fit.
fn toolbar(ctx: *Ctx) void {
    const data = &ctx.state.insights;
    const h = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    const gap = theme.scaledUi(8.0);
    var x = ctx.x;
    const place = struct {
        fn next(c: *Ctx, at: *f32, w: f32, row_h: f32, space: f32) f32 {
            if (at.* > c.x and at.* + w > c.x + c.w) {
                at.* = c.x;
                c.y += row_h + space;
            }
            const result = at.*;
            at.* += w + space;
            return @round(result);
        }
    }.next;

    var views: [3]Segment = undefined;
    for (&views, [_]insights.UsageView{ .limits, .tokens, .cost }) |*segment, value| segment.* = .{ .label = value.label(), .action = .{ .usage_view = value }, .selected = data.usage_view == value };
    segmented(ctx, place(ctx, &x, segmentedWidth(&views), h, gap), ctx.y, &views);

    // A model only narrows measured turns; plan limits are per account.
    const measured = data.usage_view != .limits;
    for ([_]Filter{ .machine, .provider, .model }) |filter| {
        if (filter == .model and !measured) continue;
        const w = filterWidth(ctx, filter);
        filterButton(ctx, .{ .x = place(ctx, &x, w, h, gap), .y = @round(ctx.y), .w = w, .h = h }, filter);
    }
    if (measured) {
        var ranges: [4]Segment = undefined;
        for (&ranges, [_]insights.Range{ .h24, .d7, .d30, .all }) |*segment, value| segment.* = .{ .label = value.label(), .action = .{ .range = value }, .selected = data.range == value };
        segmented(ctx, place(ctx, &x, segmentedWidth(&ranges), h, gap), ctx.y, &ranges);
    }
    ctx.y += h;
}

fn filterValue(data: *const insights.State, filter: Filter) ?[]const u8 {
    return switch (filter) {
        .machine => data.selected_machine,
        .provider => data.selected_provider,
        .model => data.selected_model,
    };
}

fn filterLabel(ctx: *const Ctx, filter: Filter) []const u8 {
    const value = filterValue(&ctx.state.insights, filter) orelse return allLabel(filter);
    const text = switch (filter) {
        .machine => machineLabel(ctx.state, value) orelse "Machine not listed",
        .provider => widgets.providerLabel(value),
        .model => value,
    };
    return fitted(ctx, font(theme.ui.FONT_BODY), text, theme.scaledUi(150.0));
}

fn allLabel(filter: Filter) []const u8 {
    return switch (filter) {
        .machine => "All machines",
        .provider => "All providers",
        .model => "All models",
    };
}

fn filterWidth(ctx: *const Ctx, filter: Filter) f32 {
    return @round(width(font(theme.ui.FONT_BODY), filterLabel(ctx, filter)) + theme.scaledUi(12.0 + 8.0 + 12.0 + 10.0));
}

fn filterButton(ctx: *Ctx, rect: Rect, filter: Filter) void {
    const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = .{ .filter = filter }, .layer = ctx.layer });
    const open = if (view.menu) |menu| menu.filter == filter else false;
    const set = filterValue(&ctx.state.insights, filter) != null;
    const border = if (set) theme.ui.borderSelected() else if (hovered or open) theme.ui.borderControlHover() else theme.ui.borderControl();
    bordered(ctx, rect, if (hovered or open) theme.ui.surfaceControlHover() else theme.ui.surfaceControl(), border, theme.ui.RADIUS_SM);
    const f = font(theme.ui.FONT_BODY);
    label(ctx, rect.x + theme.scaledUi(12.0), rect.y + (rect.h - lineHeight(f)) * 0.5, filterLabel(ctx, filter), textColor(), f);
    const size = theme.scaledUi(12.0);
    label(ctx, rect.x + rect.w - theme.scaledUi(10.0) - size, rect.y + (rect.h - size * 1.35) * 0.5, NF_COD_CHEVRON_DOWN, muted(), .{ .size = size, .role = .icon });
}

fn machineLabel(state: *const runtime.AppState, key: []const u8) ?[]const u8 {
    if (state.insights.machines()) |result| for (result.hosts) |*host| {
        if (std.mem.eql(u8, insights.rowKey(host.*), key)) return host.label;
    };
    if (state.insights.limitsResult()) |result| for (result.hosts) |*host| {
        if (std.mem.eql(u8, insights.rowKey(host.*), key)) return host.label;
    };
    return null;
}

fn accountMatches(data: *const insights.State, account: *const insights.MergedAccountLimit) bool {
    if (data.selected_provider) |provider| if (!std.mem.eql(u8, account.provider, provider)) return false;
    if (data.selected_machine) |machine| return onMachine(account, machine);
    return true;
}

fn onMachine(account: *const insights.MergedAccountLimit, key: []const u8) bool {
    for (account.machines) |machine| if (std.mem.eql(u8, machine, key)) return true;
    return false;
}

/// One line per machine whose part of the answer is missing or old.
fn hostNotes(ctx: *Ctx, result: *const insights.UsageOverviewResult, limits: bool) void {
    const meta = font(theme.ui.FONT_META);
    var any = false;
    for (result.hosts) |*host| {
        if (ctx.state.insights.selected_machine) |key| if (!std.mem.eql(u8, insights.rowKey(host.*), key)) continue;
        const state = if (limits) host.limits_state else host.measured_state;
        var buf: [128]u8 = undefined;
        const problem = widgets.hostStateText(&buf, state, host.last_ok_ms, host.last_ok_ms, ctx.now);
        const pending = if (limits) host.limits_pending else host.measured_pending;
        const text = if (problem.len > 0) problem else if (pending) "Reading…" else continue;
        paragraph(ctx, ctx.print("{s}: {s}", .{ host.label, text }), muted(), meta);
        any = true;
    }
    if (any) ctx.gap(12.0);
}

// ---- limits -------------------------------------------------------------------

fn limitsView(ctx: *Ctx) void {
    const data = &ctx.state.insights;
    const meta = font(theme.ui.FONT_META);
    if (data.limits.failure) |failure| {
        paragraph(ctx, failure, muted(), meta);
        ctx.gap(12.0);
    }
    const result = data.limitsResult() orelse {
        if (data.limits.failure == null) paragraph(ctx, "Reading plan limits…", muted(), meta);
        return;
    };
    hostNotes(ctx, result, true);
    var accounts: std.ArrayList(*const insights.MergedAccountLimit) = .empty;
    for (result.limits) |*account| if (accountMatches(data, account)) accounts.append(ctx.arena, account) catch {};
    if (accounts.items.len == 0) {
        const pending = for (result.hosts) |host| {
            if (host.limits_pending) break true;
        } else false;
        if (!pending) paragraph(ctx, if (result.limits.len == 0) "No plan limits to show." else "No plan limits match these filters.", muted(), meta);
        return;
    }
    const resets = collectResets(ctx, accounts.items);
    if (resets.len > 0) {
        card(ctx, 16.0, null, resetsCard, .{resets});
        ctx.gap(16.0);
    }

    const gap = theme.scaledUi(16.0);
    const columns: usize = if (view.wide and accounts.items.len > 1) 2 else 1;
    const column_w = @round((ctx.w - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns)));
    const top = ctx.y;
    var bottoms: [2]f32 = .{ top, top };
    for (accounts.items, 0..) |account, index| {
        const column = index % columns;
        var cell = ctx.*;
        cell.x = @round(ctx.x + @as(f32, @floatFromInt(column)) * (column_w + gap));
        cell.w = column_w;
        cell.y = bottoms[column];
        card(&cell, 16.0, .{
            .rect = .{},
            .clip = ctx.clip,
            .action = .{ .account = hash(account.account_id, "") },
            .layer = ctx.layer,
            .key = account.account_id,
        }, accountCard, .{account});
        bottoms[column] = cell.y + gap;
        ctx.block = cell.block;
    }
    ctx.y = @max(bottoms[0], bottoms[1]) - gap;
}

const Reset = struct {
    id: u64,
    at: i64,
    account: *const insights.MergedAccountLimit,
    window: *const widgets.UsageWindow,
    /// "Codex 5-hour", naming a machine when the provider appears twice.
    name: []const u8,

    fn lessThan(_: void, a: Reset, b: Reset) bool {
        return if (a.at != b.at) a.at < b.at else a.id < b.id;
    }
};

fn collectResets(ctx: *const Ctx, accounts: []const *const insights.MergedAccountLimit) []Reset {
    var out: std.ArrayList(Reset) = .empty;
    for (accounts) |account| {
        var same: usize = 0;
        for (accounts) |other| if (std.mem.eql(u8, other.provider, account.provider)) {
            same += 1;
        };
        for (account.windows) |*window| {
            const at = window.resets_at_ms orelse continue;
            const suffix = if (same > 1 and account.machine_labels.len > 0) ctx.print(" ({s})", .{account.machine_labels[0]}) else "";
            out.append(ctx.arena, .{
                .id = hash(account.account_id, window.id),
                .at = at,
                .account = account,
                .window = window,
                .name = ctx.print("{s} {s}{s}", .{ account.label, window.label, suffix }),
            }) catch break;
        }
    }
    std.mem.sort(Reset, out.items, {}, Reset.lessThan);
    return out.items;
}

/// Time-ordered resets under Today / Tomorrow / This week / Later, with a
/// slim time axis above on wide windows.
fn resetsCard(ctx: *Ctx, resets: []const Reset) void {
    heading(ctx, "Next resets");
    ctx.gap(10.0);
    if (view.wide) timeline(ctx, resets);
    var groups: [4]usize = @splat(0);
    var used: usize = 0;
    for (resets) |reset| groups[@backingInt(widgets.resetGroup(ctx.now, reset.at))] += 1;
    for (groups) |count| if (count > 0) {
        used += 1;
    };
    const gap = theme.scaledUi(24.0);
    const columns: f32 = if (view.wide) @floatFromInt(used) else 1.0;
    const column_w = (ctx.w - gap * (columns - 1.0)) / columns;
    const top = ctx.y;
    var bottom = top;
    var cell = ctx.*;
    cell.w = column_w;
    var first = true;
    for ([_]widgets.ResetGroup{ .today, .tomorrow, .this_week, .later }) |group| {
        if (groups[@backingInt(group)] == 0) continue;
        if (!first) {
            if (view.wide) {
                cell.x += column_w + gap;
                cell.y = top;
            } else cell.gap(10.0);
        }
        first = false;
        const micro = font(theme.ui.FONT_META);
        label(&cell, cell.x, cell.y, group.label(), muted(), micro);
        cell.y += lineHeight(micro) + theme.scaledUi(4.0);
        for (resets) |*reset| if (widgets.resetGroup(ctx.now, reset.at) == group) agendaRow(&cell, reset, group);
        bottom = @max(bottom, cell.y);
    }
    ctx.block = cell.block;
    ctx.y = bottom;
}

/// "18:40 · Codex 5-hour · 72% left"
fn agendaRow(ctx: *Ctx, reset: *const Reset, group: widgets.ResetGroup) void {
    const f = font(theme.ui.FONT_BODY);
    const h = @round(theme.scaledUi(28.0));
    const outset = theme.scaledUi(8.0);
    const rect: Rect = .{ .x = ctx.x - outset, .y = @round(ctx.y), .w = ctx.w + outset * 2.0, .h = h };
    const hovered = ctx.stop(.{ .rect = rect, .clip = ctx.clip, .action = .{ .agenda = reset.id }, .layer = ctx.layer, .key = reset.account.account_id, .inset_ring = true });
    if (view.marked == reset.id) {
        fillRounded(ctx, rect, theme.ui.surfaceSelected(), theme.scaledUi(theme.ui.RADIUS_SM));
    } else if (hovered) fillRounded(ctx, rect, theme.ui.surfaceRowHover(), theme.scaledUi(theme.ui.RADIUS_SM));

    const dot = @round(theme.scaledUi(8.0));
    fillRounded(ctx, .{ .x = @round(ctx.x), .y = @round(rect.y + (h - dot) * 0.5), .w = dot, .h = dot }, widgets.slotColor(widgets.providerSlot(reset.account.provider)), dot * 0.5);
    var buf: [48]u8 = undefined;
    const time = if (widgets.resetDue(reset.window.*, ctx.now)) "Reset due" else ctx.dupe(if (group == .tomorrow) widgets.clockText(&buf, reset.at) else widgets.dayTime(&buf, ctx.now, reset.at));
    // The due reset says so once; its old percentage is no longer true.
    const left = if (widgets.resetDue(reset.window.*, ctx.now)) "refresh" else ctx.dupe(widgets.leftText(&buf, reset.window.*, ctx.now));
    const x = ctx.x + dot + theme.scaledUi(8.0);
    const full = ctx.print("{s} · {s} · {s}", .{ time, reset.name, left });
    content(ctx, x, rect.y + (h - lineHeight(f)) * 0.5, bestFit(ctx, f, &.{ full, ctx.print("{s} · {s}", .{ time, reset.name }) }, ctx.x + ctx.w - x), textColor(), f);
    ctx.y = rect.y + h;
}

const TIMELINE_DAYS = 7;

/// The next seven days as one line, with a mark per reset. Marks that would
/// touch stack upward instead of hiding each other.
fn timeline(ctx: *Ctx, resets: []const Reset) void {
    const size = @round(theme.scaledUi(10.0));
    const span: f32 = @floatFromInt(@as(i64, TIMELINE_DAYS) * std.time.ms_per_day);
    const left = ctx.x + size;
    const w = @max(ctx.w - size * 2.0, 1.0);
    const Placed = struct { x: f32, level: usize, reset: *const Reset };
    var marks: std.ArrayList(Placed) = .empty;
    var levels: usize = 1;
    for (resets) |*reset| {
        if (reset.at <= ctx.now or reset.at - ctx.now > TIMELINE_DAYS * std.time.ms_per_day) continue;
        const x = @round(left + w * @as(f32, @floatFromInt(reset.at - ctx.now)) / span);
        var level: usize = 0;
        for (marks.items) |mark| {
            if (@abs(mark.x - x) < size + theme.scaledUi(3.0)) level = @max(level, mark.level + 1);
        }
        level = @min(level, 3);
        levels = @max(levels, level + 1);
        marks.append(ctx.arena, .{ .x = x, .level = level, .reset = reset }) catch break;
    }
    if (marks.items.len == 0) return;

    const step = size + theme.scaledUi(3.0);
    const line_y = @round(ctx.y + step * @as(f32, @floatFromInt(levels)));
    divider(ctx, ctx.x, line_y, ctx.w);
    const micro = font(theme.ui.FONT_MICRO);
    const label_y = line_y + theme.scaledUi(6.0);
    label(ctx, ctx.x, label_y, "Now", subtle(), micro);
    // A name at each local midnight, kept clear of "Now".
    const midnight = ctx.now - @mod(ctx.now + @as(i64, insights.offsetMinutes(ctx.now)) * std.time.ms_per_min, std.time.ms_per_day);
    var day: i64 = 1;
    while (day <= TIMELINE_DAYS) : (day += 1) {
        const at = midnight + day * std.time.ms_per_day;
        const x = @round(left + w * @as(f32, @floatFromInt(at - ctx.now)) / span);
        // Noon names the day whatever the clocks did at midnight.
        const name = ctx.print("{s}", .{(widgets.weekdayTime(ctx.arena.alloc(u8, 16) catch return, at + std.time.ms_per_day / 2))[0..3]});
        if (x < ctx.x + width(micro, "Now") + theme.scaledUi(12.0) or x + width(micro, name) > ctx.x + ctx.w) continue;
        if (ctx.draw) ctx.state.palette_overlay_batch.rectClipped(ctx.state.allocator, .{ .x = x, .y = line_y, .w = theme.ui.hairlineWidth(), .h = @round(theme.scaledUi(5.0)) }, widgets.paletteColor(theme.ui.borderControl()), ctx.clip) catch {};
        label(ctx, x, label_y, name, subtle(), micro);
    }
    for (marks.items) |mark| {
        const rect: Rect = .{ .x = mark.x - size * 0.5, .y = @round(line_y - step * @as(f32, @floatFromInt(mark.level)) - size - theme.scaledUi(2.0)), .w = size, .h = size };
        const reach = theme.scaledUi(1.0);
        const hit: Rect = .{ .x = rect.x - reach, .y = rect.y - reach, .w = size + reach * 2.0, .h = size + reach * 2.0 };
        const hovered = ctx.stop(.{ .rect = hit, .clip = ctx.clip, .action = .{ .mark = mark.reset.id }, .layer = ctx.layer, .selected = view.marked == mark.reset.id });
        const grow = if (hovered or view.marked == mark.reset.id) theme.scaledUi(1.0) else 0.0;
        fillRounded(ctx, .{ .x = rect.x - grow, .y = rect.y - grow, .w = size + grow * 2.0, .h = size + grow * 2.0 }, widgets.slotColor(widgets.providerSlot(mark.reset.account.provider)), size);
        if (hovered) {
            var buf: [96]u8 = undefined;
            const lines = ctx.arena.alloc(TipLine, 2) catch continue;
            lines[0] = .{ .label = mark.reset.name, .value = ctx.dupe(widgets.leftText(&buf, mark.reset.window.*, ctx.now)) };
            lines[1] = .{ .label = ctx.dupe(widgets.resetText(&buf, mark.reset.window.*, ctx.now)) };
            view.tip = .{ .x = rect.x + size * 0.5, .y = rect.y, .lines = lines };
        }
    }
    ctx.y = label_y + lineHeight(micro) + theme.scaledUi(14.0);
}

/// Provider logo at `x`; returns the space it takes, 0 without a bitmap.
fn providerLogo(ctx: *const Ctx, provider: []const u8, x: f32, y: f32, row_h: f32) f32 {
    const known = std.meta.stringToEnum(runtime.Provider, provider) orelse return 0.0;
    const cached = ctx.state.providerLogoTexture(known) orelse return 0.0;
    if (!cached.valid or cached.texture_id == 0) return 0.0;
    const slot = theme.scaledUi(16.0);
    if (ctx.draw) {
        const r = utils.snapImageRectToPixels(utils.imageRectContain(cached.width, cached.height, x, y + (row_h - slot) * 0.5, slot, slot));
        const tint = widgets.paletteColor(theme.providerLogoTint(provider));
        ctx.state.palette_overlay_batch.image(ctx.state.allocator, snap(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }), palette.TextureId.init(cached.texture_id), .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 }, tint, ctx.clip) catch {};
    }
    return slot + theme.scaledUi(8.0);
}

fn joined(ctx: *const Ctx, values: []const []const u8) []const u8 {
    return std.mem.join(ctx.arena, ", ", values) catch "";
}

fn accountCard(ctx: *Ctx, account: *const insights.MergedAccountLimit) void {
    const title = bold(theme.ui.FONT_BODY);
    const meta = font(theme.ui.FONT_META);
    const right = ctx.x + ctx.w;
    chevron(ctx, right, ctx.y + lineHeight(title) * 0.5);
    const name_x = ctx.x + providerLogo(ctx, account.provider, ctx.x, ctx.y, lineHeight(title));
    const name = fitted(ctx, title, account.label, right - name_x - theme.scaledUi(28.0));
    label(ctx, name_x, ctx.y, name, textColor(), title);
    if (account.plan) |plan| {
        const plan_x = name_x + width(title, name) + theme.scaledUi(8.0);
        label(ctx, plan_x, ctx.y + (lineHeight(title) - lineHeight(meta)) * 0.5, fitted(ctx, meta, plan, right - plan_x - theme.scaledUi(28.0)), muted(), meta);
    }
    ctx.y += lineHeight(title) + theme.scaledUi(2.0);
    accountFacts(ctx, account);
    accountLimits(ctx, account);
}

/// Where the account is signed in, how old its numbers are, and whether it may
/// be counted twice.
fn accountFacts(ctx: *Ctx, account: *const insights.MergedAccountLimit) void {
    const meta = font(theme.ui.FONT_META);
    var facts: std.ArrayList(u8) = .empty;
    if (account.machine_labels.len > 0) appendPart(ctx, &facts, joined(ctx, account.machine_labels));
    if (account.stale and account.fetched_at_ms > 0) {
        var buf: [32]u8 = undefined;
        appendPart(ctx, &facts, ctx.print("last reading {s}", .{widgets.ageText(&buf, ctx.now, account.fetched_at_ms)}));
    }
    paragraph(ctx, facts.items, subtle(), meta);
    if (account.shared_uncertain) paragraph(ctx, "May be the same account as another machine", muted(), meta);
}

fn accountLimits(ctx: *Ctx, account: *const insights.MergedAccountLimit) void {
    const meta = font(theme.ui.FONT_META);
    for (account.windows) |*window| {
        ctx.gap(12.0);
        windowBlock(ctx, window.*);
    }
    const ok = std.mem.eql(u8, account.status, provider_usage.Status.ok);
    if (!ok or account.windows.len == 0 or account.message != null) {
        ctx.gap(10.0);
        paragraph(ctx, provider_usage.statusLine(.{ .provider = account.provider, .label = account.label, .status = account.status, .message = account.message }), muted(), meta);
    }
    if (account.credits) |credits| {
        ctx.gap(12.0);
        label(ctx, ctx.x, ctx.y, "Account spend", muted(), meta);
        ctx.y += lineHeight(meta) + theme.scaledUi(2.0);
        const buf = ctx.arena.alloc(u8, 320) catch return;
        paragraph(ctx, provider_usage.creditsText(buf, credits), textColor(), meta);
    }
}

/// Label and "N% left", the bar with its even-pace tick, then pace and reset
/// in words.
fn windowBlock(ctx: *Ctx, window: widgets.UsageWindow) void {
    const f = font(theme.ui.FONT_BODY);
    const meta = font(theme.ui.FONT_META);
    var buf: [192]u8 = undefined;
    const left = ctx.dupe(widgets.leftText(&buf, window, ctx.now));
    const left_w = width(f, left);
    content(ctx, ctx.x, ctx.y, fitted(ctx, f, window.label, @max(ctx.w - left_w - theme.scaledUi(10.0), 1.0)), textColor(), f);
    const due = widgets.resetDue(window, ctx.now);
    content(ctx, ctx.x + ctx.w - left_w, ctx.y, left, if (due) muted() else toneText(widgets.windowTone(window)), f);
    ctx.y += lineHeight(f) + theme.scaledUi(7.0);
    const bar_h = @round(theme.scaledUi(6.0));
    if (ctx.draw) widgets.drawWindowBar(ctx.state, .{ .x = ctx.x, .y = ctx.y, .w = ctx.w, .h = bar_h }, window, ctx.now, ctx.clip);
    ctx.y += bar_h + theme.scaledUi(7.0);
    paragraph(ctx, ctx.dupe(widgets.paceText(&buf, window, ctx.now)), muted(), meta);
    paragraph(ctx, ctx.dupe(widgets.resetText(&buf, window, ctx.now)), subtle(), meta);
}

// ---- tokens and cost ----------------------------------------------------------

const Metric = enum { tokens, estimated, reported };

fn measuredView(ctx: *Ctx) void {
    const data = &ctx.state.insights;
    const meta = font(theme.ui.FONT_META);
    const cost = data.usage_view == .cost;
    if (data.measured.failure) |failure| {
        paragraph(ctx, failure, muted(), meta);
        ctx.gap(12.0);
    }
    if (data.measuredResult()) |result| {
        hostNotes(ctx, result, false);
        card(ctx, 16.0, null, totalsCard, .{ &result.measured, cost });
        if (result.measured.totals.turns > 0) {
            ctx.gap(16.0);
            chartsCard(ctx, &result.measured, cost);
            breakdowns(ctx, &result.measured, cost);
        }
    } else if (data.measured.failure == null) paragraph(ctx, "Reading usage…", muted(), meta);
    if (cost) accountSpend(ctx);
}

fn coverage(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    const meta = font(theme.ui.FONT_META);
    var buf: [64]u8 = undefined;
    paragraph(ctx, ctx.print("{s}. Terminal sessions aren't included.", .{widgets.sinceText(&buf, ctx.now, measured.since_ms)}), muted(), meta);
    const totals = &measured.totals;
    if (totals.turns > 0) {
        if (cost) {
            const missing = totals.turns -| totals.turns_with_cost;
            if (missing > 0) paragraph(ctx, ctx.print("{d} of {d} turn{s} {s} no cost.", .{ missing, totals.turns, plural(totals.turns), if (missing == 1) "has" else "have" }), muted(), meta);
        } else {
            const partial = if (totals.turns_partial > 0) ctx.print("; {d} only in part", .{totals.turns_partial}) else "";
            paragraph(ctx, ctx.print("{d} of {d} turn{s} reported tokens{s}.", .{ totals.turns_measured, totals.turns, plural(totals.turns), partial }), muted(), meta);
        }
    }
    if (measured.hosts_reporting < measured.hosts_total) paragraph(ctx, ctx.print("{d} of {d} machines reported.", .{ measured.hosts_reporting, measured.hosts_total }), muted(), meta);
}

fn totalsCard(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    const big = bold(28.0);
    const meta = font(theme.ui.FONT_META);
    const totals = &measured.totals;
    var buf: [64]u8 = undefined;
    if (cost) {
        // Two figures, never a sum: one is measured in money, one is a guess.
        const half = @round((ctx.w - theme.scaledUi(24.0)) * 0.5);
        const stacked = ctx.css() < 420.0;
        for ([_]Metric{ .estimated, .reported }, 0..) |metric, index| {
            const x = if (stacked or index == 0) ctx.x else ctx.x + half + theme.scaledUi(24.0);
            const y = if (stacked) ctx.y + @as(f32, @floatFromInt(index)) * (lineHeight(meta) + lineHeight(big) + theme.scaledUi(8.0)) else ctx.y;
            const amount = moneyList(ctx, totals.cost, metric);
            label(ctx, x, y, if (metric == .estimated) "Estimated" else "Reported", muted(), meta);
            const none = if (metric == .reported) "No cost reported" else "No estimate";
            const w = if (stacked) ctx.w else half;
            if (amount.len > 0) {
                const size = if (width(big, amount) <= w) big else bold(theme.ui.FONT_SECTION);
                content(ctx, x, y + lineHeight(meta), fitted(ctx, size, amount, w), textColor(), size);
            } else content(ctx, x, y + lineHeight(meta) + theme.scaledUi(6.0), fitted(ctx, font(theme.ui.FONT_SECTION), none, w), muted(), font(theme.ui.FONT_SECTION));
        }
        ctx.y += (lineHeight(meta) + lineHeight(big)) * @as(f32, if (stacked) 2.0 else 1.0) + theme.scaledUi(if (stacked) 16.0 else 8.0);
        paragraph(ctx, "Not a bill.", textColor(), meta);
    } else {
        label(ctx, ctx.x, ctx.y, "Total tokens", muted(), meta);
        ctx.y += lineHeight(meta);
        content(ctx, ctx.x, ctx.y, ctx.dupe(widgets.tokensText(&buf, totals.totalTokens())), textColor(), big);
        ctx.y += lineHeight(big) + theme.scaledUi(6.0);
        const parts = [_]struct { []const u8, u64 }{
            .{ "Input", totals.input },             .{ "Output", totals.output },       .{ "Cache read", totals.cache_read },
            .{ "Cache write", totals.cache_write }, .{ "Reasoning", totals.reasoning },
        };
        const per_row: usize = @intFromFloat(std.math.clamp(@floor(ctx.css() / 110.0), 2.0, 5.0));
        const cell_w = ctx.w / @as(f32, @floatFromInt(per_row));
        const row_h = lineHeight(meta) + lineHeight(font(theme.ui.FONT_BODY)) + theme.scaledUi(8.0);
        for (parts, 0..) |part, index| {
            const x = ctx.x + cell_w * @as(f32, @floatFromInt(index % per_row));
            const y = ctx.y + row_h * @as(f32, @floatFromInt(index / per_row));
            label(ctx, x, y, part[0], subtle(), meta);
            content(ctx, x, y + lineHeight(meta), ctx.dupe(widgets.tokensText(&buf, part[1])), textColor(), font(theme.ui.FONT_BODY));
        }
        ctx.y += row_h * @as(f32, @floatFromInt((parts.len + per_row - 1) / per_row));
    }
    coverage(ctx, measured, cost);
}

fn basisOf(metric: Metric) []const u8 {
    return if (metric == .reported) protocol.CostBasis.reported else protocol.CostBasis.estimated;
}

/// "$12.30 + 4.00 CAD": one basis, currencies side by side.
fn moneyList(ctx: *const Ctx, amounts: []const protocol.CostAmount, metric: Metric) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (amounts) |amount| {
        if (!std.mem.eql(u8, amount.basis, basisOf(metric))) continue;
        if (out.items.len > 0) out.appendSlice(ctx.arena, " + ") catch return "";
        var buf: [48]u8 = undefined;
        out.appendSlice(ctx.arena, widgets.moneyText(&buf, amount.micros, amount.currency)) catch return "";
    }
    return out.items;
}

/// The one currency of a basis, or null when a single chart would mix them.
fn chartCurrency(amounts: []const protocol.CostAmount, metric: Metric) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (amounts) |amount| {
        if (!std.mem.eql(u8, amount.basis, basisOf(metric)) or amount.micros == 0) continue;
        if (found) |currency| if (!std.mem.eql(u8, currency, amount.currency)) return null;
        found = amount.currency;
    }
    return found;
}

fn chartsCard(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    const meta = font(theme.ui.FONT_META);
    if (ctx.state.insights.selected_model != null) {
        paragraph(ctx, "The chart covers every model, so it is hidden while one is selected.", muted(), meta);
        ctx.gap(16.0);
        return;
    }
    const metrics: []const Metric = if (cost) &.{ .estimated, .reported } else &.{.tokens};
    for (metrics) |metric| {
        const currency = if (metric == .tokens) "" else chartCurrency(measured.totals.cost, metric) orelse continue;
        const buckets = buildBuckets(ctx.arena, measured, ctx.now, ctx.state.insights.range, metric) orelse continue;
        card(ctx, 16.0, null, chart, .{ buckets, metric, currency });
        ctx.gap(16.0);
    }
}

const Buckets = struct {
    first: i64,
    range: insights.Range,
    /// One row per bucket, one value per provider slot.
    values: []const [widgets.SLOT_COUNT]f64,
    present: [widgets.SLOT_COUNT]bool,
    peak: f64,
};

/// Sums the series into calendar buckets. Empty buckets stay, so a quiet day
/// reads as a gap instead of vanishing. Null when there is nothing to draw.
///
/// The axis never runs past `now_ms`: one machine with a wrong clock would
/// otherwise push every other machine's bars off it. Its later points count in
/// the newest bucket, as they do in the totals.
fn buildBuckets(arena: std.mem.Allocator, measured: *const protocol.MeasuredOverview, now_ms: i64, range: insights.Range, metric: Metric) ?Buckets {
    if (measured.series.len == 0) return null;
    const last = widgets.bucketIndex(if (measured.to_ms > 0) @min(measured.to_ms, now_ms) else now_ms, range);
    var earliest: i64 = last;
    for (measured.series) |point| earliest = @min(earliest, widgets.bucketIndex(point.start_ms, range));
    const nominal: i64 = switch (range) {
        .h24 => 24,
        .d7 => 7,
        .d30 => 30,
        .all => 1,
    };
    // A fixed range can start partway into one more bucket. Anything older is
    // a clock that runs behind, and must not squeeze the rest.
    const most: i64 = if (range == .all) MAX_BUCKETS else nominal + 1;
    const first = @max(@min(last - nominal + 1, earliest), last - most + 1);
    const values = arena.alloc([widgets.SLOT_COUNT]f64, @intCast(last - first + 1)) catch return null;
    for (values) |*row| row.* = @splat(0.0);
    var out: Buckets = .{ .first = first, .range = range, .values = values, .present = @splat(false), .peak = 0.0 };
    for (measured.series) |point| {
        const index = @min(widgets.bucketIndex(point.start_ms, range), last) - first;
        if (index < 0) continue;
        const value: f64 = switch (metric) {
            .tokens => @floatFromInt(point.tokens),
            .estimated => @floatFromInt(point.cost_estimated_micros),
            .reported => @floatFromInt(point.cost_reported_micros),
        };
        if (value <= 0.0) continue;
        const slot = widgets.providerSlot(point.provider);
        values[@intCast(index)][slot] += value;
        out.present[slot] = true;
    }
    for (values) |row| {
        var sum: f64 = 0.0;
        for (row) |value| sum += value;
        out.peak = @max(out.peak, sum);
    }
    return if (out.peak > 0.0) out else null;
}

/// Smallest 1 / 2 / 2.5 / 5 step at or above `value`.
fn niceCeil(value: f64) f64 {
    if (value <= 0.0 or !std.math.isFinite(value)) return 1.0;
    const power = std.math.pow(f64, 10.0, @floor(std.math.log10(value)));
    for ([_]f64{ 1.0, 2.0, 2.5, 5.0, 10.0 }) |step| if (step * power >= value * 0.999999) return step * power;
    return value;
}

fn metricText(ctx: *const Ctx, metric: Metric, value: f64, currency: []const u8) []const u8 {
    var buf: [48]u8 = undefined;
    // Sums and axis tops are floats and can pass what an integer holds.
    if (metric == .tokens) return ctx.dupe(widgets.tokensText(&buf, std.math.lossyCast(u64, value)));
    return ctx.dupe(widgets.moneyText(&buf, std.math.lossyCast(i64, value), currency));
}

/// Stacked columns per bucket with a recessive axis, a legend for two or more
/// providers, and a tooltip with the exact values. The table below repeats
/// every number in text.
fn chart(ctx: *Ctx, buckets: Buckets, metric: Metric, currency: []const u8) void {
    const meta = font(theme.ui.FONT_META);
    const micro = font(theme.ui.FONT_MICRO);
    var present: usize = 0;
    var only: usize = 0;
    for (buckets.present, 0..) |shown, slot| if (shown) {
        present += 1;
        only = slot;
    };
    const what = switch (metric) {
        .tokens => "Tokens",
        .estimated => "Estimated cost",
        .reported => "Reported cost",
    };
    const every = switch (buckets.range) {
        .h24 => "hour",
        .d7, .d30 => "day",
        .all => "month",
    };
    const single = if (present == 1) ctx.print(" · {s}", .{widgets.slotLabel(only)}) else "";
    label(ctx, ctx.x, ctx.y, ctx.print("{s} per {s}{s}", .{ what, every, single }), muted(), meta);
    ctx.y += lineHeight(meta) + theme.scaledUi(6.0);
    if (present > 1) {
        const swatch = @round(theme.scaledUi(8.0));
        var x = ctx.x;
        for (buckets.present, 0..) |shown, slot| {
            if (!shown) continue;
            const w = swatch + theme.scaledUi(6.0) + width(micro, widgets.slotLabel(slot));
            if (x > ctx.x and x + w > ctx.x + ctx.w) {
                x = ctx.x;
                ctx.y += lineHeight(micro) + theme.scaledUi(2.0);
            }
            fillRounded(ctx, .{ .x = @round(x), .y = @round(ctx.y + (lineHeight(micro) - swatch) * 0.5), .w = swatch, .h = swatch }, widgets.slotColor(slot), theme.scaledUi(2.0));
            label(ctx, x + swatch + theme.scaledUi(6.0), ctx.y, widgets.slotLabel(slot), muted(), micro);
            x += w + theme.scaledUi(16.0);
        }
        ctx.y += lineHeight(micro) + theme.scaledUi(6.0);
    }

    const top_value = niceCeil(buckets.peak);
    const top_text = metricText(ctx, metric, top_value, currency);
    const mid_text = metricText(ctx, metric, top_value * 0.5, currency);
    const axis_w = @ceil(@max(width(micro, top_text), width(micro, mid_text)) + theme.scaledUi(10.0));
    const plot: Rect = .{
        .x = @round(ctx.x + axis_w),
        .y = @round(ctx.y + lineHeight(micro) * 0.5),
        .w = @max(@round(ctx.w - axis_w), 1.0),
        .h = @round(theme.scaledUi(150.0)),
    };
    for ([_][]const u8{ top_text, mid_text, "0" }, 0..) |tick, index| {
        const y = @round(plot.y + plot.h * @as(f32, @floatFromInt(index)) * 0.5);
        divider(ctx, plot.x, y, plot.w);
        label(ctx, plot.x - theme.scaledUi(8.0) - width(micro, tick), y - lineHeight(micro) * 0.5, tick, subtle(), micro);
    }

    const count: f32 = @floatFromInt(buckets.values.len);
    const slot_w = plot.w / count;
    const bar_w = @max(@round(@min(slot_w * 0.72, theme.scaledUi(24.0))), 1.0);
    var hovered: ?usize = null;
    if (ctx.draw) {
        if (view.chart_count < view.chart_rects.len) {
            view.chart_rects[view.chart_count] = intersect(plot, ctx.clip);
            view.chart_count += 1;
        }
        if (hoverable(ctx.layer) and contains(intersect(plot, ctx.clip), mouseX(ctx.state), mouseY(ctx.state))) {
            hovered = @min(@as(usize, @intFromFloat(@max((mouseX(ctx.state) - plot.x) / slot_w, 0.0))), buckets.values.len - 1);
        }
    }
    for (buckets.values, 0..) |row, index| {
        const center = plot.x + slot_w * (@as(f32, @floatFromInt(index)) + 0.5);
        const x = @round(center - bar_w * 0.5);
        if (hovered == index) fillRounded(ctx, .{ .x = plot.x + slot_w * @as(f32, @floatFromInt(index)), .y = plot.y, .w = slot_w, .h = plot.h }, theme.ui.surfaceRowHover(), 0.0);
        stackedBar(ctx, row, .{ .x = x, .y = plot.y, .w = bar_w, .h = plot.h }, top_value);
    }

    // As many bucket names as fit without touching, always the newest.
    const label_y = plot.y + plot.h + theme.scaledUi(6.0);
    var label_buf: [32]u8 = undefined;
    const sample = width(micro, widgets.bucketLabel(&label_buf, buckets.first, buckets.range)) + theme.scaledUi(18.0);
    const every_n: usize = @max(@as(usize, @intFromFloat(@ceil(sample / slot_w))), 1);
    var from_end: usize = 0;
    while (from_end < buckets.values.len) : (from_end += every_n) {
        const index = buckets.values.len - 1 - from_end;
        const name = ctx.dupe(widgets.bucketLabel(&label_buf, buckets.first + @as(i64, @intCast(index)), buckets.range));
        const w = width(micro, name);
        const center = plot.x + slot_w * (@as(f32, @floatFromInt(index)) + 0.5);
        const x = @min(center - w * 0.5, plot.x + plot.w - w);
        if (x < plot.x - axis_w) break;
        label(ctx, x, label_y, name, subtle(), micro);
    }
    ctx.y = label_y + lineHeight(micro);

    if (hovered) |index| {
        var lines: std.ArrayList(TipLine) = .empty;
        var sum: f64 = 0.0;
        for (buckets.values[index]) |value| sum += value;
        lines.append(ctx.arena, .{ .label = ctx.dupe(widgets.bucketLabel(&label_buf, buckets.first + @as(i64, @intCast(index)), buckets.range)), .value = if (sum > 0.0) metricText(ctx, metric, sum, currency) else "None" }) catch return;
        if (present > 1) for (buckets.values[index], 0..) |value, slot| {
            if (value > 0.0) lines.append(ctx.arena, .{ .slot = slot, .label = widgets.slotLabel(slot), .value = metricText(ctx, metric, value, currency) }) catch break;
        };
        view.tip = .{ .x = plot.x + slot_w * (@as(f32, @floatFromInt(index)) + 0.5), .y = plot.y + theme.scaledUi(8.0), .lines = lines.items };
    }
}

/// One stacked bar from the baseline up: slots in fixed order, a 2 px gap of
/// surface between parts, only the top end rounded.
fn stackedBar(ctx: *Ctx, row: [widgets.SLOT_COUNT]f64, area: Rect, top_value: f64) void {
    if (!ctx.draw) return;
    const gap = @max(@round(theme.scaledUi(2.0)), 1.0);
    var last: ?usize = null;
    for (row, 0..) |value, slot| if (value > 0.0) {
        last = slot;
    };
    const base = area.y + area.h;
    var running: f64 = 0.0;
    for (row, 0..) |value, slot| {
        if (value <= 0.0) continue;
        const bottom = @round(base - area.h * @as(f32, @floatCast(running / top_value)));
        running += value;
        const top = @round(base - area.h * @as(f32, @floatCast(running / top_value)));
        const is_top = slot == last.?;
        // The gap comes out of the lower part, which keeps at least a pixel.
        const y = if (is_top) top else @min(top + gap, bottom - 1.0);
        const rect: Rect = .{ .x = area.x, .y = @min(y, bottom - 1.0), .w = area.w, .h = @max(bottom - y, 1.0) };
        const color = widgets.slotColor(slot);
        const radius = if (is_top) @min(theme.scaledUi(4.0), @min(rect.h, rect.w * 0.5)) else 0.0;
        fillRounded(ctx, rect, color, radius);
        if (radius > 0.0) {
            const square = @ceil(@min(radius, rect.h));
            fillRounded(ctx, .{ .x = rect.x, .y = rect.y + rect.h - square, .w = rect.w, .h = square }, color, if (rect.h > radius * 2.0) 0.0 else @min(radius, rect.h * 0.5));
        }
    }
}

fn breakdowns(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    if (measured.by_provider.len > 0) card(ctx, 16.0, null, providerTable, .{ measured, cost });
    // With one machine selected this would repeat the total.
    if (measured.by_machine.len > 0 and ctx.state.insights.selected_machine == null) {
        ctx.gap(16.0);
        card(ctx, 16.0, null, machineTable, .{ measured, cost });
    }
}

fn tableValue(ctx: *const Ctx, totals: *const protocol.UsageTotals, cost: bool) []const u8 {
    var buf: [48]u8 = undefined;
    if (!cost) return if (totals.turns_measured == 0) "Not reported" else ctx.dupe(widgets.tokensText(&buf, totals.totalTokens()));
    const estimated = moneyList(ctx, totals.cost, .estimated);
    const reported = moneyList(ctx, totals.cost, .reported);
    if (estimated.len > 0 and reported.len > 0) return ctx.print("{s} est. · {s} reported", .{ estimated, reported });
    if (estimated.len > 0) return ctx.print("{s} est.", .{estimated});
    if (reported.len > 0) return ctx.print("{s} reported", .{reported});
    return "No cost";
}

const TableRow = struct { name: []const u8, totals: *const protocol.UsageTotals, slot: ?usize = null, indent: bool = false };

/// Name, share of the largest row as a quiet bar, turns, and the value.
fn tableRow(ctx: *Ctx, row: TableRow, cost: bool, largest: u64) void {
    const f = if (row.indent) font(theme.ui.FONT_META) else font(theme.ui.FONT_BODY);
    const meta = font(theme.ui.FONT_META);
    const h = @round(theme.scaledUi(if (row.indent) 24.0 else 30.0));
    const y = ctx.y + (h - lineHeight(f)) * 0.5;
    var x = ctx.x;
    const dot = @round(theme.scaledUi(8.0));
    if (row.slot) |slot| fillRounded(ctx, .{ .x = @round(x), .y = @round(ctx.y + (h - dot) * 0.5), .w = dot, .h = dot }, widgets.slotColor(slot), theme.scaledUi(2.0));
    if (row.slot != null or row.indent) x += dot + theme.scaledUi(8.0);

    const value = tableValue(ctx, row.totals, cost);
    const value_w = width(f, value);
    const right = ctx.x + ctx.w;
    content(ctx, right - value_w, y, value, if (row.indent) muted() else textColor(), f);
    var room = right - value_w - theme.scaledUi(12.0);
    if (ctx.css() >= 520.0) {
        const turns = ctx.print("{d} turn{s}", .{ row.totals.turns, plural(row.totals.turns) });
        const turns_right = right - @max(value_w + theme.scaledUi(16.0), theme.scaledUi(if (cost) 220.0 else 100.0));
        content(ctx, turns_right - width(meta, turns), ctx.y + (h - lineHeight(meta)) * 0.5, turns, subtle(), meta);
        room = turns_right - theme.scaledUi(90.0);
        // Costs of different kinds share no scale, so only tokens get a bar.
        if (!cost and largest > 0 and ctx.css() >= 760.0) {
            const bar_x = ctx.x + ctx.w * 0.38;
            const bar_h = @round(theme.scaledUi(4.0));
            if (ctx.draw and ctx.visible(.{ .x = bar_x, .y = ctx.y, .w = 1.0, .h = h })) {
                widgets.drawMeter(ctx.state, .{ .x = bar_x, .y = ctx.y + (h - bar_h) * 0.5, .w = @max(room - bar_x, 1.0), .h = bar_h }, widgets.share(row.totals.totalTokens(), largest), false, ctx.clip);
            }
            room = bar_x - theme.scaledUi(16.0);
        }
    }
    content(ctx, x, y, fitted(ctx, f, row.name, @max(room - x, 1.0)), if (row.indent) muted() else textColor(), f);
    ctx.y += h;
}

fn sortByTokens(comptime Row: type) fn (void, Row, Row) bool {
    return struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            const x = a.totals.totalTokens();
            const y = b.totals.totalTokens();
            return if (x != y) x > y else a.totals.turns > b.totals.turns;
        }
    }.lessThan;
}

fn sorted(ctx: *const Ctx, rows: anytype) @TypeOf(rows) {
    const Row = std.meta.Elem(@TypeOf(rows));
    const copy = ctx.arena.dupe(Row, rows) catch return rows;
    std.mem.sort(Row, copy, {}, sortByTokens(Row));
    return copy;
}

fn providerTable(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    heading(ctx, "By provider and model");
    ctx.gap(6.0);
    const rows = sorted(ctx, measured.by_provider);
    const largest = if (rows.len > 0) rows[0].totals.totalTokens() else 0;
    for (rows, 0..) |*row, index| {
        if (index > 0) ctx.gap(6.0);
        tableRow(ctx, .{ .name = widgets.providerLabel(row.provider), .totals = &row.totals, .slot = widgets.providerSlot(row.provider) }, cost, largest);
        modelRows(ctx, measured, row.provider, cost, largest);
    }
}

fn modelRows(ctx: *Ctx, measured: *const protocol.MeasuredOverview, provider: []const u8, cost: bool, largest: u64) void {
    var models: std.ArrayList(protocol.ModelUsageRow) = .empty;
    for (measured.by_model) |row| if (std.mem.eql(u8, row.provider, provider)) models.append(ctx.arena, row) catch {};
    const list = sorted(ctx, @as([]const protocol.ModelUsageRow, models.items));
    const id = hash(provider, "");
    const expanded = view.expanded_provider == id;
    const shown = if (expanded) list.len else @min(list.len, MODELS_SHOWN);
    for (list[0..shown]) |*row| tableRow(ctx, .{ .name = row.model, .totals = &row.totals, .indent = true }, cost, largest);
    if (list.len <= MODELS_SHOWN) return;
    const text = if (expanded) "Show fewer" else ctx.print("{d} more", .{list.len - shown});
    const h = @round(theme.scaledUi(theme.ui.CONTROL_SM));
    button(ctx, .{ .x = @round(ctx.x + theme.scaledUi(8.0)), .y = @round(ctx.y), .w = buttonWidth(text), .h = h }, text, .{ .models = id }, .ghost);
    ctx.y += h;
}

fn machineTable(ctx: *Ctx, measured: *const protocol.MeasuredOverview, cost: bool) void {
    heading(ctx, "By machine");
    ctx.gap(6.0);
    const rows = sorted(ctx, measured.by_machine);
    const largest = if (rows.len > 0) rows[0].totals.totalTokens() else 0;
    for (rows) |*row| tableRow(ctx, .{ .name = row.label, .totals = &row.totals }, cost, largest);
}

/// Provider credits are what an account was charged, a third thing besides the
/// two cost figures, so they get their own heading.
fn accountSpend(ctx: *Ctx) void {
    const result = ctx.state.insights.limitsResult() orelse return;
    const any = for (result.limits) |*account| {
        if (account.credits != null and accountMatches(&ctx.state.insights, account)) break true;
    } else false;
    if (!any) return;
    ctx.gap(16.0);
    card(ctx, 16.0, null, accountSpendCard, .{result});
}

fn accountSpendCard(ctx: *Ctx, result: *const insights.UsageOverviewResult) void {
    heading(ctx, "Account spend");
    ctx.gap(6.0);
    for (result.limits) |*account| {
        const credits = account.credits orelse continue;
        if (!accountMatches(&ctx.state.insights, account)) continue;
        const buf = ctx.arena.alloc(u8, 320) catch return;
        paragraph(ctx, ctx.print("{s} · {s}", .{ account.label, provider_usage.creditsText(buf, credits) }), textColor(), font(theme.ui.FONT_BODY));
        ctx.gap(4.0);
    }
}

// ---- details ------------------------------------------------------------------

fn renderSheet(page: *const Ctx) void {
    const state = page.state;
    const sheet = view.sheet;
    _ = state.palette_overlay_batch.setZIndex(SHEET_Z);
    if (view.wide) state.palette_overlay_batch.rect(state.allocator, snap(view.rect), widgets.paletteColor(theme.scrim(theme.ui.SCRIM_ALPHA))) catch {};
    state.palette_overlay_batch.rect(state.allocator, snap(sheet), widgets.paletteColor(theme.background())) catch {};
    var ctx = page.*;
    ctx.layer = .sheet;
    ctx.section = .sheet;
    ctx.block = 1;
    ctx.clip = sheet;
    if (view.wide) state.palette_overlay_batch.rect(state.allocator, .{ .x = @round(sheet.x), .y = @round(sheet.y), .w = theme.ui.hairlineWidth(), .h = @round(sheet.h) }, widgets.paletteColor(theme.ui.dividerColor())) catch {};

    const pad = theme.scaledUi(if (view.wide) 20.0 else 16.0);
    const bar_h = @round(theme.scaledUi(theme.ui.HEADER_H));
    const control = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    const close_rect: Rect = .{ .x = @round(sheet.x + sheet.w - pad - control), .y = @round(sheet.y + (bar_h - control) * 0.5), .w = control, .h = control };
    const title = bold(theme.ui.FONT_TITLE);
    const drill = state.insights.drilldown.?;
    const account = switch (drill) {
        .provider => |id| findAccount(state, id),
        .machine => null,
    };
    const name = switch (drill) {
        .machine => |key| machineLabel(state, key) orelse "Machine",
        .provider => if (account) |value| value.label else "Account",
    };
    label(&ctx, sheet.x + pad, sheet.y + (bar_h - lineHeight(title)) * 0.5, fitted(&ctx, title, name, close_rect.x - sheet.x - pad * 1.5), textColor(), title);
    closeButton(&ctx, close_rect, .sheet_close);
    divider(&ctx, sheet.x, sheet.y + bar_h - theme.ui.hairlineWidth(), sheet.w);

    const body: Rect = .{ .x = sheet.x, .y = sheet.y + bar_h, .w = sheet.w, .h = @max(sheet.h - bar_h, 0.0) };
    view.sheet_body = body;
    beginSection(.sheet, body);
    ctx.clip = body;
    ctx.x = @round(sheet.x + pad);
    ctx.w = @max(@round(sheet.w - pad * 2.0), 1.0);
    ctx.y = body.y + theme.scaledUi(16.0) - view.sheet_scroll_y;
    switch (drill) {
        .machine => |key| machineDetails(&ctx, key),
        .provider => if (account) |value| accountDetails(&ctx, value) else paragraph(&ctx, "This account is no longer listed.", muted(), font(theme.ui.FONT_BODY)),
    }
    ctx.gap(20.0);
    view.sheet_max_scroll = @max(ctx.y + view.sheet_scroll_y - body.y - body.h, 0.0);
    view.sheet_scroll_y = std.math.clamp(view.sheet_scroll_y, 0.0, view.sheet_max_scroll);
    scrollbar(state, body, view.sheet_scroll_y, view.sheet_max_scroll);
}

fn findAccount(state: *const runtime.AppState, id: []const u8) ?*const insights.MergedAccountLimit {
    const result = state.insights.limitsResult() orelse return null;
    for (result.limits) |*account| if (std.mem.eql(u8, account.account_id, id)) return account;
    return null;
}

fn fact(ctx: *Ctx, name: []const u8, value: []const u8) void {
    if (value.len == 0) return;
    const f = font(theme.ui.FONT_BODY);
    label(ctx, ctx.x, ctx.y, name, muted(), f);
    const x = ctx.x + theme.scaledUi(120.0);
    content(ctx, x, ctx.y, fitted(ctx, f, value, @max(ctx.x + ctx.w - x, 1.0)), textColor(), f);
    ctx.y += lineHeight(f) + theme.scaledUi(6.0);
}

fn subheading(ctx: *Ctx, value: []const u8) void {
    ctx.gap(14.0);
    heading(ctx, value);
    ctx.gap(8.0);
}

fn machineDetails(ctx: *Ctx, key: []const u8) void {
    const state = ctx.state;
    const body_font = font(theme.ui.FONT_BODY);
    const meta = font(theme.ui.FONT_META);
    const host: ?*const insights.MachineOverviewRow = if (state.insights.machines()) |result| for (result.hosts) |*row| {
        if (std.mem.eql(u8, insights.rowKey(row.*), key)) break row;
    } else null else null;
    const row = host orelse return paragraph(ctx, "This machine is no longer listed.", muted(), body_font);

    paragraph(ctx, machineStateText(ctx, row), textColor(), body_font);
    if (row.message) |message| paragraph(ctx, message, muted(), meta);
    ctx.gap(10.0);
    if (row.metrics) |*metrics| {
        var buf: [96]u8 = undefined;
        fact(ctx, "System", widgets.osLabel(metrics.os));
        fact(ctx, "Architecture", metrics.arch);
        fact(ctx, "Verde", metrics.server_version);
        if (metrics.sampled_at_ms > 0) fact(ctx, "Read at", ctx.dupe(widgets.dayTime(&buf, ctx.now, metrics.sampled_at_ms)));

        subheading(ctx, "Resources");
        cpuMeter(ctx, detailCell(ctx), metrics.cpu);
        ctx.y += meterHeight() + theme.scaledUi(10.0);
        memoryMeter(ctx, detailCell(ctx), metrics.memory);
        ctx.y += meterHeight() + theme.scaledUi(10.0);
        if (metrics.disks.len == 0) {
            unavailableMeter(ctx, detailCell(ctx), "Disk");
            ctx.y += meterHeight() + theme.scaledUi(10.0);
        }
        for (metrics.disks) |disk| {
            diskMeter(ctx, detailCell(ctx), ctx.print("Disk · {s}", .{disk.label}), disk);
            ctx.y += meterHeight() + theme.scaledUi(10.0);
        }

        subheading(ctx, "Agents");
        const least = if (metrics.agents.terminal_known) "" else "at least ";
        fact(ctx, "Working", ctx.print("{s}{d}", .{ least, metrics.agents.working }));
        fact(ctx, "Waiting", ctx.print("{s}{d}", .{ least, metrics.agents.waiting }));
        fact(ctx, "Queued", ctx.print("{d}", .{metrics.agents.queued}));
        if (!metrics.agents.terminal_known) paragraph(ctx, "This system can't confirm which terminal agents are still running.", muted(), meta);
    }

    machineLimits(ctx, key);
    machineUsage(ctx, key);
    subheading(ctx, "Pairing");
    const h = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    button(ctx, .{ .x = ctx.x, .y = @round(ctx.y), .w = buttonWidth("Manage pairing"), .h = h }, "Manage pairing", .manage_pairing, .secondary);
    ctx.y += h;
}

fn detailCell(ctx: *const Ctx) Rect {
    return .{ .x = ctx.x, .y = ctx.y, .w = ctx.w, .h = meterHeight() };
}

fn machineLimits(ctx: *Ctx, key: []const u8) void {
    const result = ctx.state.insights.limitsResult() orelse return;
    var any = false;
    for (result.limits) |*account| {
        if (!onMachine(account, key)) continue;
        if (!any) subheading(ctx, "Plan limits") else ctx.gap(16.0);
        any = true;
        const title = bold(theme.ui.FONT_BODY);
        const plan = if (account.plan) |plan| ctx.print(" · {s}", .{plan}) else "";
        const x = ctx.x + providerLogo(ctx, account.provider, ctx.x, ctx.y, lineHeight(title));
        content(ctx, x, ctx.y, fitted(ctx, title, ctx.print("{s}{s}", .{ account.label, plan }), ctx.x + ctx.w - x), textColor(), title);
        ctx.y += lineHeight(title);
        accountLimits(ctx, account);
    }
}

fn machineUsage(ctx: *Ctx, key: []const u8) void {
    const data = &ctx.state.insights;
    const result = data.measuredResult() orelse return;
    const row = for (result.measured.by_machine) |*row| {
        if (std.mem.eql(u8, row.runtime_id, key)) break row;
    } else return;
    subheading(ctx, ctx.print("Usage · {s}", .{data.range.label()}));
    usageFacts(ctx, &row.totals);
    // The page's filters narrow this too; say so instead of looking complete.
    if (data.selected_provider != null or data.selected_model != null) paragraph(ctx, "Narrowed by the filters on the page.", muted(), font(theme.ui.FONT_META));
}

fn usageFacts(ctx: *Ctx, totals: *const protocol.UsageTotals) void {
    var buf: [48]u8 = undefined;
    fact(ctx, "Turns", ctx.print("{d}", .{totals.turns}));
    fact(ctx, "Tokens", if (totals.turns_measured == 0) "Not reported" else ctx.dupe(widgets.tokensText(&buf, totals.totalTokens())));
    const estimated = moneyList(ctx, totals.cost, .estimated);
    const reported = moneyList(ctx, totals.cost, .reported);
    fact(ctx, "Estimated", if (estimated.len > 0) estimated else "No estimate");
    fact(ctx, "Reported", if (reported.len > 0) reported else "No cost reported");
}

fn accountDetails(ctx: *Ctx, account: *const insights.MergedAccountLimit) void {
    const meta = font(theme.ui.FONT_META);
    var buf: [48]u8 = undefined;
    if (account.plan) |plan| fact(ctx, "Plan", plan);
    fact(ctx, if (account.machine_labels.len == 1) "Machine" else "Machines", joined(ctx, account.machine_labels));
    if (account.fetched_at_ms > 0) fact(ctx, if (account.stale) "Last reading" else "Read", ctx.dupe(widgets.ageText(&buf, ctx.now, account.fetched_at_ms)));
    if (account.shared_uncertain) paragraph(ctx, "May be the same account as another machine", muted(), meta);
    subheading(ctx, "Limits");
    ctx.y -= theme.scaledUi(12.0);
    accountLimits(ctx, account);

    const data = &ctx.state.insights;
    const result = data.measuredResult() orelse return;
    const row = for (result.measured.by_provider) |*row| {
        if (std.mem.eql(u8, row.provider, account.provider)) break row;
    } else return;
    subheading(ctx, ctx.print("Usage · {s}", .{data.range.label()}));
    usageFacts(ctx, &row.totals);
    // Turns are measured per provider; which account paid is not recorded.
    paragraph(ctx, ctx.print("All {s} turns Verde measured, whichever account ran them.", .{widgets.providerLabel(account.provider)}), muted(), meta);
    ctx.gap(6.0);
    var models: std.ArrayList(protocol.ModelUsageRow) = .empty;
    for (result.measured.by_model) |model| if (std.mem.eql(u8, model.provider, account.provider)) models.append(ctx.arena, model) catch {};
    const list = sorted(ctx, @as([]const protocol.ModelUsageRow, models.items));
    for (list) |*model| tableRow(ctx, .{ .name = model.model, .totals = &model.totals }, false, 0);
}

// ---- filter menu, tooltip, focus ------------------------------------------------

fn menuItems(ctx: *const Ctx, filter: Filter) []const MenuItem {
    const data = &ctx.state.insights;
    const current = filterValue(data, filter);
    var out: std.ArrayList(MenuItem) = .empty;
    out.append(ctx.arena, .{ .label = allLabel(filter), .value = null, .selected = current == null }) catch return &.{};
    const add = struct {
        fn run(c: *const Ctx, list: *std.ArrayList(MenuItem), now: ?[]const u8, text: []const u8, value: []const u8) void {
            for (list.items) |item| if (item.value) |known| if (std.mem.eql(u8, known, value)) return;
            list.append(c.arena, .{ .label = c.dupe(text), .value = c.dupe(value), .selected = if (now) |v| std.mem.eql(u8, v, value) else false }) catch {};
        }
    }.run;
    switch (filter) {
        .machine => {
            if (data.machines()) |result| for (result.hosts) |*host| add(ctx, &out, current, host.label, insights.rowKey(host.*));
            if (data.limitsResult()) |result| for (result.hosts) |*host| add(ctx, &out, current, host.label, insights.rowKey(host.*));
            if (current) |key| add(ctx, &out, current, "Machine not listed", key);
        },
        .provider => {
            for (data.providers.items()) |item| add(ctx, &out, current, widgets.providerLabel(item.value), item.value);
            if (current) |key| add(ctx, &out, current, widgets.providerLabel(key), key);
        },
        .model => {
            for (data.models.items()) |item| {
                if (data.selected_provider) |provider| if (!std.mem.eql(u8, provider, item.provider)) continue;
                add(ctx, &out, current, item.value, item.value);
            }
            if (current) |key| add(ctx, &out, current, key, key);
        },
    }
    return out.items;
}

fn renderMenu(ctx: *const Ctx) void {
    const menu = if (view.menu) |*value| value else return;
    const anchor = stopFor(.{ .filter = menu.filter }) orelse {
        view.menu = null;
        return;
    };
    const state = ctx.state;
    view.menu_items = menuItems(ctx, menu.filter);
    const count = view.menu_items.len;
    menu.highlight = @min(menu.highlight, count -| 1);
    const row_h = @round(theme.scaledUi(context_menu.ROW_HEIGHT_UI));
    const pad = @round(theme.scaledUi(context_menu.PAD_UI));
    const f = font(context_menu.FONT_SIZE_UI);
    var w = anchor.rect.w;
    for (view.menu_items) |item| w = @max(w, width(f, item.label) + theme.scaledUi(context_menu.LABEL_INSET_UI * 2.0 + context_menu.CHECK_SLOT_UI) + pad * 2.0);
    w = @round(@min(@min(w, theme.scaledUi(340.0)), view.rect.w - theme.scaledUi(16.0)));

    // Below the button, or above it when that side has more room.
    const gap = theme.scaledUi(4.0);
    const below = view.rect.y + view.rect.h - (anchor.rect.y + anchor.rect.h) - gap * 2.0;
    const above = anchor.rect.y - view.rect.y - gap * 2.0;
    const wanted = @as(f32, @floatFromInt(@min(count, MENU_ROWS_MAX))) * row_h + pad * 2.0;
    const up = below < wanted and above > below;
    const fits = @floor((@max(if (up) above else below, row_h + pad * 2.0) - pad * 2.0) / row_h);
    const rows: usize = @min(@min(count, MENU_ROWS_MAX), @as(usize, @intFromFloat(@max(fits, 1.0))));
    const h = @as(f32, @floatFromInt(rows)) * row_h + pad * 2.0;
    if (menu.keyboard) {
        if (menu.highlight < menu.first) menu.first = menu.highlight;
        if (menu.highlight >= menu.first + rows) menu.first = menu.highlight + 1 - rows;
    }
    menu.first = @min(menu.first, count - rows);
    const x = std.math.clamp(anchor.rect.x, view.rect.x + gap, @max(view.rect.x + view.rect.w - w - gap, view.rect.x + gap));
    const panel = context_menu.queuePanel(state, .{ .x = x, .y = if (up) anchor.rect.y - gap - h else anchor.rect.y + anchor.rect.h + gap, .w = w, .h = h });
    view.menu_rect = .{ .x = panel.x + pad, .y = panel.y + pad, .w = panel.w - pad * 2.0, .h = @as(f32, @floatFromInt(rows)) * row_h };
    view.menu_row_h = row_h;
    for (view.menu_items[menu.first..][0..rows], 0..) |item, offset| {
        const index = menu.first + offset;
        const rect: Rect = .{ .x = view.menu_rect.x, .y = view.menu_rect.y + @as(f32, @floatFromInt(offset)) * row_h, .w = view.menu_rect.w, .h = row_h };
        const hovered = contains(rect, mouseX(state), mouseY(state)) and !menu.keyboard;
        context_menu.queueRowState(state, rect, hovered, menu.keyboard and index == menu.highlight);
        if (item.selected) context_menu.queueCheck(state, rect, theme.accent(), panel);
        context_menu.queueLabel(state, rect, item.label, context_menu.labelColor(true, hovered), theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, panel);
    }
    if (count > rows) scrollbar(state, .{ .x = panel.x, .y = view.menu_rect.y, .w = panel.w, .h = view.menu_rect.h }, @floatFromInt(menu.first), @floatFromInt(count - rows));
}

fn renderTip(ctx: *const Ctx) void {
    const tip = view.tip orelse return;
    const state = ctx.state;
    const f = font(theme.ui.FONT_META);
    const pad = @round(theme.scaledUi(9.0));
    const swatch = @round(theme.scaledUi(8.0));
    const row_h = lineHeight(f) + theme.scaledUi(2.0);
    var w: f32 = 0.0;
    for (tip.lines) |line| {
        const mark = if (line.slot != null) swatch + theme.scaledUi(6.0) else 0.0;
        const value = if (line.value.len > 0) theme.scaledUi(16.0) + width(f, line.value) else 0.0;
        w = @max(w, mark + width(f, line.label) + value);
    }
    w = @round(w + pad * 2.0);
    const h = @round(row_h * @as(f32, @floatFromInt(tip.lines.len)) + pad * 2.0);
    const gap = theme.scaledUi(10.0);
    // Beside the mark so it never covers it; flips at the page edge.
    const x = if (tip.x + gap + w <= view.rect.x + view.rect.w) tip.x + gap else tip.x - gap - w;
    const y = std.math.clamp(tip.y, view.rect.y, @max(view.rect.y + view.rect.h - h, view.rect.y));
    const panel = context_menu.queuePanel(state, .{ .x = @max(x, view.rect.x), .y = y, .w = w, .h = h });
    for (tip.lines, 0..) |line, index| {
        const line_y = panel.y + pad + row_h * @as(f32, @floatFromInt(index));
        var left = panel.x + pad;
        if (line.slot) |slot| {
            state.palette_overlay_batch.roundedRect(state.allocator, snap(.{ .x = left, .y = line_y + (lineHeight(f) - swatch) * 0.5, .w = swatch, .h = swatch }), widgets.paletteColor(widgets.slotColor(slot)), theme.scaledUi(2.0)) catch {};
            left += swatch + theme.scaledUi(6.0);
        }
        queueText(state, .{ .x = left, .y = line_y, .w = width(f, line.label) + 1.0, .h = lineHeight(f) }, line.label, if (index == 0) textColor() else muted(), f, panel);
        const value_w = width(f, line.value);
        queueText(state, .{ .x = panel.x + panel.w - pad - value_w, .y = line_y, .w = value_w + 1.0, .h = lineHeight(f) }, line.value, textColor(), f, panel);
    }
}

fn activeLayer() Layer {
    return if (view.sheet.w > 0.0) .sheet else .page;
}

fn stops() []const Stop {
    return view.stops[0..view.stop_count];
}

fn stopFor(action: Action) ?Stop {
    return if (stopIndex(action)) |index| view.stops[index] else null;
}

fn stopIndex(action: Action) ?usize {
    for (stops(), 0..) |stop, index| if (std.meta.eql(stop.action, action)) return index;
    return null;
}

fn drawFocusRing(state: *runtime.AppState) void {
    if (!view.focus_visible or view.menu != null) return;
    const stop = stopFor(view.focus orelse return) orelse return;
    if (stop.layer != activeLayer()) return;
    const ring_w = theme.ui.focusRingWidth();
    // Inset rows keep the ring clear of their neighbours and the card edge.
    const gap = if (stop.inset_ring) -ring_w else theme.ui.focusRingGap();
    const radius = theme.scaledUi(if (stop.action == .account) theme.ui.RADIUS_LG else theme.ui.RADIUS_SM) + gap;
    const clip = if (stop.inset_ring or stop.action == .account) stop.clip else view.rect;
    state.palette_overlay_batch.rectBorderClipped(state.allocator, theme.ui.focusRingRect(stop.rect, gap), widgets.paletteColor(theme.ui.focusRingColor()), @max(radius, 0.0), ring_w, clip) catch {};
}

fn scrollFocusIntoView(state: *runtime.AppState) void {
    if (!view.scroll_to_focus) return;
    view.scroll_to_focus = false;
    const stop = stopFor(view.focus orelse return) orelse return;
    const sheet = stop.layer == .sheet;
    const area = if (sheet) view.sheet_body else view.body;
    // Header controls sit outside the scroll area.
    if (stop.clip.y != area.y) return;
    const scroll = if (sheet) &view.sheet_scroll_y else &view.scroll_y;
    const margin = theme.scaledUi(12.0);
    const before = scroll.*;
    if (stop.rect.y + stop.rect.h > area.y + area.h) scroll.* += stop.rect.y + stop.rect.h - area.y - area.h + margin;
    if (stop.rect.y + before - scroll.* < area.y) scroll.* = before - (area.y - stop.rect.y) - margin;
    scroll.* = std.math.clamp(scroll.*, 0.0, if (sheet) view.sheet_max_scroll else view.max_scroll);
    if (scroll.* != before) state.markDirty();
}

// ---- actions --------------------------------------------------------------------

fn setFocus(state: *runtime.AppState, action: ?Action, visible: bool) void {
    view.focus = action;
    view.focus_visible = visible and action != null;
    view.scroll_to_focus = view.focus_visible;
    state.markDirty();
}

fn saveFilters(state: *runtime.AppState) void {
    state.insights.saveFilters(state.storage.pref_path);
}

fn openSheet(state: *runtime.AppState, stop: Stop) void {
    if (stop.action == .machine) state.insights.openMachine(stop.key) else state.insights.openAccount(stop.key);
    const keyboard = view.focus_visible;
    view.page_focus = stop.action;
    view.page_focus_visible = keyboard;
    view.sheet_scroll_y = 0.0;
    sections[@backingInt(SectionId.sheet)] = .{};
    setFocus(state, if (keyboard) .sheet_close else null, keyboard);
}

fn closeSheet(state: *runtime.AppState) void {
    state.insights.closeDrilldown();
    sections[@backingInt(SectionId.sheet)].text.reset();
    setFocus(state, if (view.page_focus_visible) view.page_focus else null, view.page_focus_visible);
}

fn openMenu(state: *runtime.AppState, filter: Filter, keyboard: bool) void {
    view.menu = .{ .filter = filter, .keyboard = keyboard };
    const ctx = inputCtx(state);
    for (menuItems(&ctx, filter), 0..) |item, index| if (item.selected) {
        view.menu.?.highlight = index;
        // Start with the current choice in view.
        view.menu.?.first = index -| (MENU_ROWS_MAX - 1);
    };
    state.markDirty();
}

/// Enough context for the pure list builders outside a frame.
fn inputCtx(state: *runtime.AppState) Ctx {
    return .{ .state = state, .arena = state.palette_frame_text_arena.allocator(), .now = 0, .section = .usage, .layer = .page, .clip = .{}, .x = 0, .y = 0, .w = 0, .draw = false };
}

fn chooseMenuItem(state: *runtime.AppState, index: usize) void {
    const menu = view.menu orelse return;
    view.menu = null;
    state.markDirty();
    if (index >= view.menu_items.len) return;
    const value = view.menu_items[index].value;
    switch (menu.filter) {
        .machine => state.insights.setMachine(value),
        .provider => state.insights.setProvider(value),
        .model => state.insights.setModel(value),
    }
    saveFilters(state);
}

fn run(state: *runtime.AppState, stop: Stop) void {
    switch (stop.action) {
        .refresh => state.insights.refresh(),
        .close => return state.closeInsights(),
        .tab => |tab| if (state.insights.active_tab != tab) {
            state.insights.active_tab = tab;
            view.scroll_y = 0.0;
        },
        .usage_view => |value| {
            state.insights.usage_view = value;
            view.marked = null;
            saveFilters(state);
        },
        .range => |value| {
            state.insights.setRange(value);
            saveFilters(state);
        },
        .filter => |filter| openMenu(state, filter, view.focus_visible),
        .mark => |id| {
            view.marked = id;
            // Focus moves with the keyboard; a click only tints and reveals.
            const visible = view.focus_visible;
            setFocus(state, .{ .agenda = id }, visible);
            view.scroll_to_focus = true;
        },
        .machine, .agenda, .account => openSheet(state, stop),
        .models => |id| view.expanded_provider = if (view.expanded_provider == id) null else id,
        .sheet_close => closeSheet(state),
        .manage_pairing => {
            state.closeInsights();
            state.openSettingsToCategory(.connections);
        },
    }
    state.markDirty();
}

// ---- pointer --------------------------------------------------------------------

/// The page owns its rect except where the Companion or an overlaid sidebar
/// is drawn on top of it.
pub fn pointerOver(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!state.insights.open or view.seq == 0 or !contains(view.rect, x, y)) return false;
    if (sidebar.pointerOverSidebar(x, y)) return false;
    const companion = &state.companion_controller;
    if (companion_ui.occupiedRect(state, companion.frame_width, companion.frame_height)) |occupied| if (contains(occupied, x, y)) return false;
    return true;
}

/// Section whose text can be hit: the details cover the page.
fn sectionActive(index: usize) bool {
    return (index == @backingInt(SectionId.sheet)) == (activeLayer() == .sheet);
}

fn textOwner() ?*LineSelection {
    for (&sections) |*section| if (section.text.ownsPointer()) return &section.text;
    return null;
}

fn stopAt(x: f32, y: f32) ?Stop {
    const layer = activeLayer();
    var index = view.stop_count;
    // Last drawn is on top: a button inside a card wins over the card.
    while (index > 0) {
        index -= 1;
        const stop = view.stops[index];
        if (stop.layer == layer and contains(intersect(stop.rect, stop.clip), x, y)) return stop;
    }
    return null;
}

pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button_index: u8, down: bool, clicks: u8) bool {
    if (!state.insights.open or view.seq == 0) return false;
    // A running drag or the copy menu owns the pointer wherever it is.
    if (textOwner()) |text| {
        const dragging = text.dragging;
        _ = text.handleMouseButton(state, x, y, button_index, down, clicks);
        if (dragging) extendSelection(text, x, y);
        return true;
    }
    const over = pointerOver(state, x, y);
    if (view.menu != null) {
        if (!down) return over;
        if (contains(view.menu_rect, x, y)) {
            if (button_index == 1) chooseMenuItem(state, menuIndexAt(y));
            return true;
        }
        const filter = view.menu.?.filter;
        view.menu = null;
        state.markDirty();
        // The press that dismisses a menu does nothing else on the page, but
        // still reaches whatever is outside it.
        if (stopAt(x, y)) |stop| if (button_index == 1 and stop.action == .filter and stop.action.filter != filter) openMenu(state, stop.action.filter, false);
        return over;
    }
    if (!over) return false;
    if (!down) return true;
    state.blurCompanionComposer();
    workspace_strip.clearKeyboardFocus(state);

    const hit: ?usize = for (&sections, 0..) |*section, index| {
        if (sectionActive(index) and section.text.handleMouseButton(state, x, y, button_index, down, clicks)) break index;
    } else null;
    if (hit) |owner| {
        // One selection on the page at a time.
        for (&sections, 0..) |*section, index| if (index != owner and section.text.anchor != null) {
            section.text.anchor = null;
            section.text.focus = null;
            section.text.surface_clicked = false;
        };
        setFocus(state, null, false);
        return true;
    }
    if (button_index != 1) return true;
    if (stopAt(x, y)) |stop| {
        setFocus(state, stop.action, false);
        run(state, stop);
    } else {
        setFocus(state, null, false);
        if (activeLayer() == .sheet and !contains(view.sheet, x, y)) closeSheet(state);
    }
    return true;
}

fn menuIndexAt(y: f32) usize {
    const menu = view.menu orelse return 0;
    return menu.first + @as(usize, @intFromFloat(@max(@floor((y - view.menu_rect.y) / view.menu_row_h), 0.0)));
}

/// `LineSelection` picks a dragged line by height alone, which is right for
/// one column. Rows here put several texts side by side, so choose the
/// nearest in both directions instead.
fn extendSelection(text: *LineSelection, x: f32, y: f32) void {
    var best: ?*const LineSelection.Line = null;
    var best_distance = std.math.inf(f32);
    for (text.lines[0..text.line_count]) |*line| {
        const box = line.box();
        if (box.w <= 0.0 or box.h <= 0.0) continue;
        const dx = @max(@max(box.x - x, x - box.x - box.w), 0.0);
        const dy = @max(@max(box.y - y, y - box.y - box.h), 0.0);
        // Height decides first; sideways distance only separates one row.
        const distance = dy * 1000.0 + dx;
        if (distance < best_distance) {
            best_distance = distance;
            best = line;
        }
    }
    const line = best orelse return;
    text.focus = .{ .block = line.block, .offset = offsetAt(line, x) };
}

fn offsetAt(line: *const LineSelection.Line, x: f32) usize {
    const value = line.value();
    var previous: usize = 0;
    var previous_w: f32 = 0.0;
    var index: usize = 0;
    while (index < value.len) {
        index = @min(index + (std.unicode.utf8ByteSequenceLength(value[index]) catch 1), value.len);
        const w = text_measure.textPrefixWidth(line.role, value, line.font, index);
        if (line.x + (previous_w + w) * 0.5 >= x) return previous;
        previous = index;
        previous_w = w;
    }
    return value.len;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, left_down: bool) bool {
    if (!state.insights.open or view.seq == 0) return false;
    for (&sections, 0..) |*section, index| {
        if (!section.text.dragging) continue;
        if (!left_down) {
            // A release another surface consumed still ends the drag.
            section.text.dragging = false;
            continue;
        }
        const sheet = index == @backingInt(SectionId.sheet);
        const area = if (sheet) view.sheet_body else view.body;
        const scroll = if (sheet) &view.sheet_scroll_y else &view.scroll_y;
        const max = if (sheet) view.sheet_max_scroll else view.max_scroll;
        if (y < area.y) scroll.* = @max(scroll.* - (area.y - y) * 0.5, 0.0);
        if (y > area.y + area.h) scroll.* = @min(scroll.* + (y - area.y - area.h) * 0.5, max);
        extendSelection(&section.text, x, y);
        state.markDirty();
        return true;
    }
    const over = pointerOver(state, x, y);
    if (view.menu) |*menu| {
        menu.keyboard = false;
        if (contains(view.menu_rect, x, y)) menu.highlight = menuIndexAt(y);
        state.markDirty();
    }
    // Redraw only when something under the pointer changes.
    const hovered: ?Action = if (over and view.menu == null) (if (stopAt(x, y)) |stop| stop.action else null) else null;
    const bucket: ?usize = if (over) for (view.chart_rects[0..view.chart_count]) |plot| {
        if (contains(plot, x, y)) break @intFromFloat((x - plot.x) / @max(plot.w, 1.0) * 1000.0);
    } else null else null;
    if (!std.meta.eql(hovered, view.hovered) or bucket != view.hovered_bucket) {
        view.hovered = hovered;
        view.hovered_bucket = bucket;
        state.markDirty();
    }
    return over;
}

pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (!pointerOver(state, x, y)) return false;
    if (view.menu) |*menu| {
        const rows: usize = @intFromFloat(@max(@round(view.menu_rect.h / @max(view.menu_row_h, 1.0)), 1.0));
        const last = view.menu_items.len -| rows;
        menu.keyboard = false;
        menu.first = if (wheel_y > 0.0) menu.first -| 1 else @min(menu.first + 1, last);
    } else scrollBy(-wheel_y * theme.scaledUi(48.0));
    state.markDirty();
    return true;
}

fn scrollBy(delta: f32) void {
    if (activeLayer() == .sheet) {
        view.sheet_scroll_y = std.math.clamp(view.sheet_scroll_y + delta, 0.0, view.sheet_max_scroll);
    } else view.scroll_y = std.math.clamp(view.scroll_y + delta, 0.0, view.max_scroll);
}

/// I-beam over text, hand over controls, arrow over the rest of the page; null
/// where the page isn't.
pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!state.insights.open or view.seq == 0) return null;
    if (textOwner()) |text| return text.systemCursorAt(x, y) orelse .default;
    if (!pointerOver(state, x, y)) return null;
    if (view.menu != null) return if (contains(view.menu_rect, x, y)) .pointer else .default;
    for (&sections, 0..) |*section, index| if (sectionActive(index)) if (section.text.systemCursorAt(x, y)) |cursor| return cursor;
    return if (stopAt(x, y) != null) .pointer else .default;
}

// ---- keyboard -------------------------------------------------------------------

/// Tab order over the active layer: a group is entered at its selected member
/// and left as one.
fn nextTabStop(backwards: bool) ?Action {
    const layer = activeLayer();
    const list = stops();
    const start = if (view.focus) |focus| stopIndex(focus) else null;
    const count = list.len;
    var step: usize = 1;
    while (step <= count) : (step += 1) {
        const index = if (start) |at|
            (if (backwards) (at + count - step % count) % count else (at + step) % count)
        else if (backwards) count - step else step - 1;
        const stop = list[index];
        if (stop.layer != layer) continue;
        if (!stop.action.grouped()) return stop.action;
        if (start) |at| if (std.meta.activeTag(list[at].action) == std.meta.activeTag(stop.action)) continue;
        return groupEntry(stop.action);
    }
    return null;
}

fn groupEntry(action: Action) Action {
    const tag = std.meta.activeTag(action);
    var first: ?Action = null;
    for (stops()) |stop| {
        if (std.meta.activeTag(stop.action) != tag) continue;
        if (stop.selected) return stop.action;
        if (first == null) first = stop.action;
    }
    return first orelse action;
}

/// Left / Right inside a tab-list group; choices apply as focus moves, marks
/// wait for Enter.
fn moveInGroup(state: *runtime.AppState, forward: bool) bool {
    const focus = view.focus orelse return false;
    if (!focus.grouped()) return false;
    const list = stops();
    const start = stopIndex(focus) orelse return false;
    const tag = std.meta.activeTag(focus);
    var index = start;
    while (true) {
        index = if (forward) (index + 1) % list.len else (index + list.len - 1) % list.len;
        if (std.meta.activeTag(list[index].action) == tag) break;
    }
    const stop = list[index];
    setFocus(state, stop.action, true);
    if (tag != .mark) run(state, stop);
    return true;
}

fn moveRow(state: *runtime.AppState, forward: bool) void {
    const list = stops();
    const layer = activeLayer();
    var index = stopIndex(view.focus.?) orelse return;
    while (if (forward) index + 1 < list.len else index > 0) {
        index = if (forward) index + 1 else index - 1;
        if (list[index].layer == layer and list[index].action.row()) return setFocus(state, list[index].action, true);
    }
}

fn handleMenuKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const menu = &view.menu.?;
    const count = view.menu_items.len;
    switch (event.key) {
        .escape => view.menu = null,
        .up, .down, .home, .end, .pageup, .pagedown => if (count > 0) {
            menu.highlight = switch (event.key) {
                .up => if (menu.highlight == 0) count - 1 else menu.highlight - 1,
                .down => (menu.highlight + 1) % count,
                .home => 0,
                .end => count - 1,
                .pageup => menu.highlight -| MENU_ROWS_MAX,
                else => @min(menu.highlight + MENU_ROWS_MAX, count - 1),
            };
            menu.keyboard = true;
        },
        .@"return", .kp_enter, .space => {
            if (event.repeat) return true;
            chooseMenuItem(state, menu.highlight);
            if (event.key == .space) state.prefix_swallow_text_input = true;
        },
        .tab => {
            // Tab closes the menu and moves on from its button.
            view.menu = null;
            setFocus(state, nextTabStop(event.mod.shift), true);
        },
        else => {},
    }
    state.markDirty();
    return true;
}

/// Page keys. Chords other than copy and select-all belong to the app, as do
/// all keys while another surface has keyboard focus.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.insights.open or view.seq == 0 or !event.down) return false;
    if (sidebar.hasKeyboardFocus() or workspace_strip.hasKeyboardFocus()) return false;
    const chord = event.mod.primary() or event.mod.alt;
    if (view.menu != null and !chord) return handleMenuKey(state, event);
    for (&sections, 0..) |*section, index| if (sectionActive(index) and section.text.handleKey(state, event)) return true;
    if (chord) return false;
    switch (event.key) {
        .escape => if (activeLayer() == .sheet) closeSheet(state) else state.closeInsights(),
        .tab => setFocus(state, nextTabStop(event.mod.shift), true),
        .left, .right => _ = moveInGroup(state, event.key == .right),
        .up, .down => {
            const down = event.key == .down;
            const focus = view.focus;
            if (focus != null and view.focus_visible) {
                if (down and focus.? == .filter) openMenu(state, focus.?.filter, true) else moveRow(state, down);
            } else scrollBy(theme.scaledUi(if (down) 60.0 else -60.0));
        },
        .pageup, .pagedown => {
            const area = if (activeLayer() == .sheet) view.sheet_body else view.body;
            scrollBy(area.h * @as(f32, if (event.key == .pagedown) 0.85 else -0.85));
        },
        .home => scrollBy(-std.math.floatMax(f32) * 0.5),
        .end => scrollBy(std.math.floatMax(f32) * 0.5),
        .@"return", .kp_enter, .space => {
            if (event.key == .space) state.prefix_swallow_text_input = true;
            if (event.repeat) return true;
            const focus = view.focus orelse return true;
            // A click left focus here without a ring; from now on it is the
            // keyboard's.
            view.focus_visible = true;
            if (stopFor(focus)) |stop| run(state, stop);
        },
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => return false,
        else => {},
    }
    state.markDirty();
    return true;
}

// ---- helpers --------------------------------------------------------------------

fn hash(a: []const u8, b: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(a);
    hasher.update(&.{0});
    hasher.update(b);
    return hasher.final();
}

fn snap(rect: Rect) Rect {
    return theme.ui.snapEdges(rect);
}

fn contains(rect: Rect, x: f32, y: f32) bool {
    return rect.w > 0.0 and rect.h > 0.0 and x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

fn intersect(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(@min(a.x + a.w, b.x + b.w) - x, 0.0), .h = @max(@min(a.y + a.h, b.y + b.h) - y, 0.0) };
}

// ---- tests ----------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    storage: @import("../state/storage.zig").Storage,
    state: runtime.AppState,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try self.tmp.dir.realPath(testing.io, &path_buf);
        self.storage = try @import("../state/storage.zig").Storage.initWithPrefPath(testing.allocator, path_buf[0..path_len]);
        self.state = try runtime.AppState.init(testing.allocator, &self.storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
        resetForTesting();
        self.state.openInsights(.machines);
    }

    fn deinit(self: *Fixture) void {
        resetForTesting();
        self.state.lifecycle.clearDirty();
        self.state.deinit();
        self.storage.deinit();
        self.tmp.cleanup();
    }

    fn draw(self: *Fixture, w_css: f32, h_css: f32) void {
        self.state.palette_overlay_batch.clear();
        render(&self.state, .{ .x = 0, .y = 0, .w = theme.scaledUi(w_css), .h = theme.scaledUi(h_css) });
    }

    fn moveTo(self: *Fixture, x: f32, y: f32) void {
        self.state.transcript_controller.palette_mouse_x = x;
        self.state.transcript_controller.palette_mouse_y = y;
        _ = handleMouseMotion(&self.state, x, y, false);
    }

    fn click(self: *Fixture, action: Action) !void {
        const stop = stopFor(action) orelse return error.TestStopMissing;
        // Beside the text, where a row is a control.
        const x = stop.rect.x + theme.scaledUi(4.0);
        const y = stop.rect.y + stop.rect.h - theme.scaledUi(3.0);
        try testing.expect(handleMouseButton(&self.state, x, y, 1, true, 1));
        _ = handleMouseButton(&self.state, x, y, 1, false, 1);
    }

    fn key(self: *Fixture, code: palette.event.Keycode) bool {
        return handleKeyDown(&self.state, &.{ .key = code, .down = true });
    }

    fn drew(self: *const Fixture, needle: []const u8) bool {
        for (self.state.palette_overlay_batch.commands.items) |command| {
            if (command.kind == .text and std.mem.indexOf(u8, command.text, needle) != null) return true;
        }
        return false;
    }
};

const gib: u64 = 1024 * 1024 * 1024;

const test_hosts = [_]insights.MachineOverviewRow{
    .{ .runtime_id = "rt-1", .label = "Studio", .local = true, .state = "ok", .sampled_at_ms = 1, .metrics = .{
        .runtime_id = "rt-1",
        .sampled_at_ms = 1,
        .os = "linux",
        .arch = "x86_64",
        .server_version = "0.1.140",
        .cpu = .{ .used_percent = 31, .cores = 16 },
        .memory = .{ .used_bytes = 60 * gib, .total_bytes = 64 * gib },
        .disks = &.{ .{ .id = "home", .label = "Home", .available_bytes = 120 * gib, .total_bytes = 500 * gib }, .{ .id = "sys", .label = "System", .available_bytes = 2 * gib, .total_bytes = 50 * gib } },
        .agents = .{ .working = 2, .waiting = 1 },
    } },
    .{ .runtime_id = "rt-2", .label = "Build box", .state = "offline" },
    .{ .profile_id = "ssh-3", .label = "Old laptop", .state = "needs_update" },
};

/// Limits relative to the real clock, which `render` reads.
fn installLimits(state: *runtime.AppState, arena: std.mem.Allocator) !void {
    const now = platform_runtime.unixTimestampMs();
    const windows = try arena.dupe(widgets.UsageWindow, &.{
        .{ .id = "five_hour", .label = "5-hour", .used_percent = 28, .resets_at_ms = now + 2 * std.time.ms_per_hour, .window_minutes = 300 },
        .{ .id = "weekly", .label = "Weekly", .used_percent = 80, .resets_at_ms = now + 3 * std.time.ms_per_day, .window_minutes = 7 * 24 * 60 },
    });
    const limits = try arena.dupe(insights.MergedAccountLimit, &.{
        .{ .account_id = "codex-1", .provider = "codex", .label = "Codex", .status = "ok", .plan = "Plus", .windows = windows, .machines = &.{"rt-1"}, .machine_labels = &.{"Studio"}, .fetched_at_ms = now },
        .{ .account_id = "claude-1", .provider = "claude", .label = "Claude Code", .status = "ok", .windows = windows[1..], .machines = &.{ "rt-1", "rt-2" }, .machine_labels = &.{ "Studio", "Build box" }, .shared_uncertain = true, .fetched_at_ms = now, .credits = .{ .label = "Extra usage", .used = 4, .currency = "USD" } },
        .{ .account_id = "cursor-1", .provider = "cursor", .label = "Cursor", .status = "not_signed_in", .machines = &.{"rt-1"}, .machine_labels = &.{"Studio"} },
    });
    insights.installForTesting(&state.insights, .limits, insights.UsageOverviewResult{ .generated_at_ms = now, .limits = limits });
}

fn installMeasured(state: *runtime.AppState, arena: std.mem.Allocator, model_count: usize) !void {
    const now = platform_runtime.unixTimestampMs();
    const cost = [_]protocol.CostAmount{ .{ .basis = "estimated", .currency = "USD", .micros = 12_300_000 }, .{ .basis = "reported", .currency = "USD", .micros = 4_000_000 } };
    const totals: protocol.UsageTotals = .{ .turns = 41, .turns_measured = 38, .turns_with_cost = 32, .input = 1_000_000, .output = 200_000, .cost = try arena.dupe(protocol.CostAmount, &cost) };
    const models = try arena.alloc(protocol.ModelUsageRow, model_count);
    for (models, 0..) |*model, index| model.* = .{ .provider = "codex", .model = try arena.print("model-{d}", .{index}), .totals = totals };
    insights.installForTesting(&state.insights, .measured, insights.UsageOverviewResult{ .generated_at_ms = now, .measured = .{
        .since_ms = now - 3 * std.time.ms_per_day,
        .to_ms = now,
        .hosts_reporting = 1,
        .hosts_total = 2,
        .totals = totals,
        .by_provider = try arena.dupe(protocol.ProviderUsageRow, &.{ .{ .provider = "codex", .totals = totals }, .{ .provider = "claude", .totals = totals } }),
        .by_model = models,
        .by_machine = try arena.dupe(protocol.MachineUsageRow, &.{.{ .runtime_id = "rt-1", .label = "Studio", .totals = totals }}),
        .series = try arena.dupe(protocol.UsageSeriesPoint, &.{
            .{ .start_ms = now, .provider = "codex", .tokens = 900_000, .cost_estimated_micros = 12_300_000 },
            .{ .start_ms = now, .provider = "claude", .tokens = 300_000, .cost_reported_micros = 4_000_000 },
            .{ .start_ms = now - 2 * std.time.ms_per_day, .provider = "codex", .tokens = 100_000 },
        }),
    } });
}

fn countRows() usize {
    var count: usize = 0;
    for (stops()) |stop| if (stop.action == .machine) {
        count += 1;
    };
    return count;
}

test "insights page stacks both sections when wide and offers tabs when narrow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &test_hosts });
    try installLimits(state, arena_state.allocator());

    fixture.draw(1200, 1600);
    try testing.expect(view.wide);
    try testing.expect(stopFor(.{ .tab = .machines }) == null);
    try testing.expectEqual(@as(usize, 3), countRows());
    try testing.expect(stopFor(.{ .account = hash("codex-1", "") }) != null);
    // Resets are marks on a line only where there is room for one.
    try testing.expect(stopFor(.{ .mark = hash("codex-1", "weekly") }) != null);
    try testing.expect(fixture.drew("72% left"));
    try testing.expect(fixture.drew("Reading…") == false);
    try testing.expect(fixture.drew("May be the same account as another machine"));
    try testing.expect(fixture.drew("Account spend"));
    // Nothing collapses into a fake number: offline and old machines say why.
    try testing.expect(fixture.drew("Offline"));
    try testing.expect(fixture.drew("Update Verde on this machine"));

    fixture.draw(700, 900);
    try testing.expect(!view.wide);
    try testing.expectEqual(@as(usize, 3), countRows());
    try testing.expect(stopFor(.{ .filter = .provider }) == null);
    try fixture.click(.{ .tab = .usage });
    fixture.draw(700, 900);
    try testing.expectEqual(insights.Tab.usage, state.insights.active_tab);
    try testing.expectEqual(@as(usize, 0), countRows());
    try testing.expect(stopFor(.{ .filter = .provider }) != null);
    try testing.expect(stopFor(.{ .mark = hash("codex-1", "weekly") }) == null);
    // Controls never leave the page, even on a phone-sized window.
    for ([_]f32{ 360, 520, 979 }) |w| {
        fixture.draw(w, 900);
        for (stops()) |stop| try testing.expect(stop.rect.x >= -theme.scaledUi(9.0) and stop.rect.x + stop.rect.w <= view.rect.w + theme.scaledUi(9.0));
    }
}

test "insights page draws controls and card edges on whole pixels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &test_hosts });
    try installLimits(state, arena_state.allocator());
    try installMeasured(state, arena_state.allocator(), 3);
    for ([_]insights.UsageView{ .limits, .tokens, .cost }) |value| {
        state.insights.usage_view = value;
        state.palette_overlay_batch.clear();
        // A fractional origin and size, as a dragged sidebar produces.
        render(state, .{ .x = 260.4, .y = 0.3, .w = theme.scaledUi(1100.0) + 0.6, .h = theme.scaledUi(900.0) });
        for (state.palette_overlay_batch.commands.items) |command| {
            if (command.kind == .text) continue;
            for ([_]f32{ command.rect.x, command.rect.y, command.rect.w, command.rect.h }) |edge| try testing.expectEqual(@round(edge), edge);
        }
    }
}

test "insights rows open details, their numbers select, and cursors match" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &test_hosts });
    try installLimits(state, arena_state.allocator());
    fixture.draw(1200, 1600);

    const row = stopFor(.{ .machine = hash("rt-1", "") }).?;
    const row_x = row.rect.x + theme.scaledUi(4.0);
    const row_y = row.rect.y + row.rect.h - theme.scaledUi(3.0);
    try testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(state, row_x, row_y).?);
    try testing.expectEqual(palette.platform.CursorShape.default, systemCursorAt(state, view.rect.w * 0.5, view.body.y + theme.scaledUi(4.0)).?);
    try testing.expect(systemCursorAt(state, view.rect.w + 50.0, 10.0) == null);

    // A number in the row: I-beam, and a double click selects instead of
    // opening the machine.
    const machines_text = &sections[@backingInt(SectionId.machines)].text;
    const cpu = for (machines_text.lines[0..machines_text.line_count]) |*line| {
        if (std.mem.eql(u8, line.value(), "31%")) break line;
    } else return error.TestLineMissing;
    const box = cpu.box();
    try testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(state, box.x + 2.0, box.y + box.h * 0.5).?);
    try testing.expect(handleMouseButton(state, box.x + 2.0, box.y + box.h * 0.5, 1, true, 2));
    try testing.expect(machines_text.hasSelection());
    try testing.expect(state.insights.drilldown == null);
    // Selecting in the other section drops the first selection.
    const usage_text = &sections[@backingInt(SectionId.usage)].text;
    const other = usage_text.lines[0].box();
    try testing.expect(handleMouseButton(state, other.x + 2.0, other.y + other.h * 0.5, 1, true, 2));
    try testing.expect(!machines_text.hasSelection());
    try testing.expect(usage_text.hasSelection());

    try fixture.click(.{ .machine = hash("rt-1", "") });
    try testing.expectEqualStrings("rt-1", state.insights.drilldown.?.machine);
    // A mouse click shows no ring.
    try testing.expect(!view.focus_visible);
    fixture.draw(1200, 1600);
    try testing.expect(view.sheet.w > 0.0 and view.sheet.w < view.rect.w);
    try testing.expect(fixture.drew("Architecture"));
    try testing.expect(fixture.drew("Disk · System"));
    // The page under the drawer is inert; clicking it closes the drawer.
    try testing.expectEqual(palette.platform.CursorShape.default, systemCursorAt(state, row_x, row_y).?);
    try testing.expect(handleMouseButton(state, row_x, row_y, 1, true, 1));
    try testing.expect(state.insights.drilldown == null);
    try testing.expect(state.insights.open);

    // Narrow windows give the details the whole page.
    fixture.draw(700, 900);
    try fixture.click(.{ .machine = hash("rt-1", "") });
    fixture.draw(700, 900);
    try testing.expectEqual(view.rect.w, view.sheet.w);
    state.settings_controller.persist_to_disk = false;
    view.sheet_scroll_y = view.sheet_max_scroll;
    fixture.draw(700, 900);
    try fixture.click(.manage_pairing);
    try testing.expect(!state.insights.open);
    try testing.expect(state.settings_controller.modal_visible);
    try testing.expectEqual(.connections, state.settings_controller.active_category);
}

test "insights dragging stays in the column the pointer is in" {
    var text: LineSelection = .{};
    text.line_count = 2;
    const clip: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 100 };
    for (text.lines[0..2], [_]f32{ 0.0, 500.0 }, 1..) |*line, x, block| {
        line.* = .{ .block = @intCast(block), .x = x, .y = 10, .h = 20, .font = 14, .clip = clip, .len = 5, .bytes = undefined };
        @memcpy(line.bytes[0..5], "12345");
    }
    extendSelection(&text, 900.0, 15.0);
    try testing.expectEqual(@as(u32, 2), text.focus.?.block);
    try testing.expectEqual(@as(usize, 5), text.focus.?.offset);
    extendSelection(&text, 1.0, 90.0);
    try testing.expectEqual(@as(u32, 1), text.focus.?.block);
}

test "insights keyboard walks groups as one stop and shows a ring only then" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &test_hosts });
    try installLimits(state, arena_state.allocator());
    fixture.draw(1200, 700);
    try testing.expect(view.focus == null);

    const expected = [_]Action{
        .refresh, .close, .{ .machine = hash("rt-1", "") }, .{ .machine = hash("rt-2", "") }, .{ .machine = hash("ssh-3", "") }, .{ .usage_view = .limits }, .{ .filter = .machine }, .{ .filter = .provider },
    };
    for (expected) |action| {
        try testing.expect(fixture.key(.tab));
        fixture.draw(1200, 700);
        try testing.expectEqual(action, view.focus.?);
        try testing.expect(view.focus_visible);
        // Scrolled into view.
        const rect = stopFor(action).?.rect;
        if (action != .refresh and action != .close) try testing.expect(rect.y + rect.h <= view.body.y + view.body.h + 1.0);
    }
    try testing.expect(handleKeyDown(state, &.{ .key = .tab, .down = true, .mod = .{ .shift = true } }));
    try testing.expect(handleKeyDown(state, &.{ .key = .tab, .down = true, .mod = .{ .shift = true } }));
    try testing.expectEqual(Action{ .usage_view = .limits }, view.focus.?);
    // Arrows choose inside the group.
    try testing.expect(fixture.key(.right));
    try testing.expectEqual(insights.UsageView.tokens, state.insights.usage_view);
    fixture.draw(1200, 700);
    try testing.expectEqual(Action{ .usage_view = .tokens }, view.focus.?);
    try testing.expect(fixture.key(.left));
    fixture.draw(1200, 700);

    // Up reaches the row above; Enter opens it with focus inside; Escape
    // returns to the row, then leaves the page.
    try testing.expect(fixture.key(.up));
    try testing.expectEqual(Action{ .machine = hash("ssh-3", "") }, view.focus.?);
    fixture.draw(1200, 700);
    try testing.expect(fixture.key(.@"return"));
    fixture.draw(1200, 700);
    try testing.expectEqual(@as(Action, .sheet_close), view.focus.?);
    // Tab stays inside the details.
    try testing.expect(fixture.key(.tab));
    fixture.draw(1200, 700);
    try testing.expectEqual(@as(Action, .manage_pairing), view.focus.?);
    try testing.expect(fixture.key(.tab));
    try testing.expectEqual(@as(Action, .sheet_close), view.focus.?);
    try testing.expect(fixture.key(.escape));
    fixture.draw(1200, 700);
    try testing.expect(state.insights.open);
    try testing.expectEqual(Action{ .machine = hash("ssh-3", "") }, view.focus.?);
    try testing.expect(view.focus_visible);
    try testing.expect(fixture.key(.escape));
    try testing.expect(!state.insights.open);
}

test "insights filter menu: keyboard, pointer, and Escape before anything else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &test_hosts });
    try installLimits(state, arena_state.allocator());
    fixture.draw(1200, 1600);

    setFocus(state, .{ .filter = .provider }, true);
    try testing.expect(fixture.key(.down));
    fixture.draw(1200, 1600);
    try testing.expectEqual(@as(usize, 4), view.menu_items.len); // All + three
    try testing.expect(fixture.key(.down));
    try testing.expect(fixture.key(.@"return"));
    try testing.expect(view.menu == null);
    try testing.expectEqualStrings("codex", state.insights.selected_provider.?);
    fixture.draw(1200, 1600);
    // Applied at once, without a new read, and still offering every provider.
    try testing.expect(stopFor(.{ .account = hash("claude-1", "") }) == null);
    try testing.expect(stopFor(.{ .account = hash("codex-1", "") }) != null);
    try fixture.click(.{ .filter = .provider });
    fixture.draw(1200, 1600);
    try testing.expectEqual(@as(usize, 4), view.menu_items.len);

    // Escape: the menu, then a selection, then the page.
    const usage_text = &sections[@backingInt(SectionId.usage)].text;
    usage_text.anchor = .{ .block = usage_text.lines[0].block, .offset = 0 };
    usage_text.focus = .{ .block = usage_text.lines[0].block, .offset = 2 };
    try testing.expect(fixture.key(.escape));
    try testing.expect(view.menu == null and usage_text.hasSelection() and state.insights.open);
    try testing.expect(fixture.key(.escape));
    try testing.expect(!usage_text.hasSelection() and state.insights.open);

    // Pointer: the first row clears the filter; a press outside only closes.
    fixture.draw(1200, 1600);
    try fixture.click(.{ .filter = .provider });
    fixture.draw(1200, 1600);
    try testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(state, view.menu_rect.x + 5.0, view.menu_rect.y + 5.0).?);
    try testing.expect(handleMouseButton(state, view.menu_rect.x + 5.0, view.menu_rect.y + 5.0, 1, true, 1));
    try testing.expect(state.insights.selected_provider == null);
    fixture.draw(1200, 1600);
    try fixture.click(.{ .filter = .machine });
    fixture.draw(1200, 1600);
    const row = stopFor(.{ .machine = hash("rt-2", "") }).?.rect;
    try testing.expect(handleMouseButton(state, row.x + 5.0, row.y + 3.0, 1, true, 1));
    try testing.expect(view.menu == null and state.insights.drilldown == null);
    // Tab closes the menu and moves on.
    fixture.draw(1200, 1600);
    openMenu(state, .machine, true);
    setFocus(state, .{ .filter = .machine }, true);
    fixture.draw(1200, 1600);
    try testing.expect(fixture.key(.tab));
    try testing.expect(view.menu == null);
    try testing.expectEqual(Action{ .filter = .provider }, view.focus.?);
}

test "insights a reset mark points at its agenda row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try installLimits(state, arena_state.allocator());
    fixture.draw(1200, 1600);
    const id = hash("codex-1", "weekly");
    const mark = stopFor(.{ .mark = id }).?.rect;
    fixture.moveTo(mark.x + mark.w * 0.5, mark.y + mark.h * 0.5);
    fixture.draw(1200, 1600);
    try testing.expect(view.tip != null);
    try testing.expect(handleMouseButton(state, mark.x + mark.w * 0.5, mark.y + mark.h * 0.5, 1, true, 1));
    try testing.expectEqual(@as(?u64, id), view.marked);
    try testing.expectEqual(Action{ .agenda = id }, view.focus.?);
    try testing.expect(!view.focus_visible);
    fixture.draw(1200, 1600);
    try fixture.click(.{ .agenda = id });
    try testing.expectEqualStrings("codex-1", state.insights.drilldown.?.provider);
    fixture.draw(1200, 1600);
    try testing.expect(fixture.drew("Plus"));
}

test "insights tokens and cost keep the two cost figures apart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try installLimits(state, arena_state.allocator());
    try installMeasured(state, arena_state.allocator(), 8);
    state.insights.usage_view = .tokens;
    fixture.draw(1200, 2400);
    try testing.expect(fixture.drew("1.2M"));
    try testing.expect(fixture.drew("38 of 41 turns reported tokens."));
    try testing.expect(fixture.drew("Terminal sessions aren't included."));
    try testing.expect(fixture.drew("1 of 2 machines reported."));
    try testing.expectEqual(@as(usize, 1), view.chart_count);
    // Five of eight models, until asked for the rest.
    try testing.expect(!fixture.drew("model-7"));
    try fixture.click(.{ .models = hash("codex", "") });
    fixture.draw(1200, 2400);
    try testing.expect(fixture.drew("model-7"));
    // The hovered day names each provider's share.
    const plot = view.chart_rects[0];
    fixture.moveTo(plot.x + plot.w - 3.0, plot.y + plot.h * 0.5);
    fixture.draw(1200, 2400);
    try testing.expectEqual(@as(usize, 3), view.tip.?.lines.len);

    state.insights.usage_view = .cost;
    fixture.draw(1200, 2400);
    try testing.expectEqual(@as(usize, 2), view.chart_count);
    try testing.expect(fixture.drew("Estimated") and fixture.drew("Reported"));
    try testing.expect(fixture.drew("$12.30") and fixture.drew("$4.00") and !fixture.drew("$16.30"));
    try testing.expect(fixture.drew("Not a bill."));
    try testing.expect(fixture.drew("9 of 41 turns have no cost."));
    try testing.expect(fixture.drew("Account spend"));

    // Numbers never stay under filters they were not read for.
    state.insights.setRange(.d30);
    fixture.draw(1200, 2400);
    try testing.expect(!fixture.drew("$12.30"));
    try testing.expect(fixture.drew("Reading usage…"));
}

test "insights chart buckets keep quiet days and stack in a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const day = std.time.ms_per_day;
    const now: i64 = 1_796_212_800_000;
    const measured: protocol.MeasuredOverview = .{ .to_ms = now, .series = &.{
        .{ .start_ms = now, .provider = "claude", .tokens = 30 },
        .{ .start_ms = now, .provider = "codex", .tokens = 10 },
        .{ .start_ms = now - 3 * day, .provider = "brand_new", .tokens = 5 },
    } };
    const buckets = buildBuckets(arena, &measured, now, .d7, .tokens).?;
    try testing.expectEqual(@as(usize, 7), buckets.values.len);
    try testing.expectEqual(@as(f64, 40.0), buckets.peak);
    try testing.expectEqual(@as(f64, 10.0), buckets.values[6][0]);
    try testing.expectEqual(@as(f64, 30.0), buckets.values[6][1]);
    try testing.expectEqual(@as(f64, 5.0), buckets.values[3][widgets.OTHER_SLOT]);
    try testing.expect(buildBuckets(arena, &measured, now, .d7, .reported) == null);
    try testing.expectEqual(@as(f64, 50.0), niceCeil(40.0));
    try testing.expectEqual(@as(f64, 2_500_000.0), niceCeil(2_100_000.0));
    try testing.expectEqual(@as(f64, 100.0), niceCeil(100.0));
}

test "insights text past one selection's capacity stays selectable where it is visible" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try installMeasured(state, arena_state.allocator(), 80);
    state.insights.usage_view = .tokens;
    fixture.draw(1200, 900);
    view.expanded_provider = hash("codex", "");
    fixture.draw(1200, 900);
    fixture.draw(1200, 900);
    const usage = &sections[@backingInt(SectionId.usage)];
    try testing.expect(usage.seen > LineSelection.MAX_LINES);
    view.scroll_y = view.max_scroll;
    fixture.draw(1200, 900);
    fixture.draw(1200, 900);
    try testing.expect(usage.text.line_count < LineSelection.MAX_LINES);
    const last = usage.text.lines[usage.text.line_count - 1].box();
    try testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(state, last.x + 1.0, last.y + last.h * 0.5).?);
}

test "insights page hides the native browser, yields to navigation, and returns focus" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try testing.expect(state.browserBlockedByPaletteOverlay());
    fixture.draw(1200, 900);
    try testing.expect(fixture.drew("Reading machines…"));
    // Typing never reaches what is underneath.
    try testing.expect(handleKeyDown(state, &.{ .key = .x, .down = true, .codepoint = 'x' }));
    // App chords still work.
    try testing.expect(!handleKeyDown(state, &.{ .key = .p, .down = true, .mod = .{ .ctrl = true } }));
    try testing.expect(!state.composer_controller.focused);

    // The needs-you list takes the same place; the newer one wins.
    composer_mentions.setNeedsListOpen(true);
    defer composer_mentions.setNeedsListOpen(false);
    fixture.draw(1200, 900);
    try testing.expect(!state.insights.open);
    state.openInsights(null);
    try testing.expect(!composer_mentions.needsListOpen());
    state.closeInsights();
    try testing.expect(!state.browserBlockedByPaletteOverlay());

    // Closing hands the keyboard back; opening from the terminal took it.
    state.terminal_controller.focused = true;
    state.openInsights(.usage);
    try testing.expect(!state.terminal_controller.focused);
    try testing.expectEqual(insights.Tab.usage, state.insights.active_tab);
    fixture.draw(1200, 900);
    try testing.expect(fixture.key(.escape));
    try testing.expect(state.terminal_controller.focused);
    fixture.draw(1200, 900);
    try testing.expect(!handleKeyDown(state, &.{ .key = .escape, .down = true }));
    try testing.expect(!handleMouseButton(state, 50, 50, 1, true, 1));
}

test "insights a row still opens after a poll freed the answer it was drawn from" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    const id = try testing.allocator.dupe(u8, "rt-owned");
    var freed = false;
    defer if (!freed) testing.allocator.free(id);
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 1, .hosts = &.{.{ .runtime_id = id, .label = "Studio", .state = "offline" }} });
    fixture.draw(1200, 900);

    // The main loop collects a newer answer between this frame and the click.
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = 2, .hosts = &.{} });
    @memset(id, 'x');
    testing.allocator.free(id);
    freed = true;
    const action: Action = .{ .machine = hash("rt-owned", "") };
    try testing.expectEqualStrings("rt-owned", stopFor(action).?.key);
    try fixture.click(action);
    try testing.expectEqualStrings("rt-owned", state.insights.drilldown.?.machine);
}

test "insights page draws whatever numbers a machine sends" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    const late = std.math.maxInt(i64);
    const most = std.math.maxInt(u64);
    const hosts = [_]insights.MachineOverviewRow{
        .{ .runtime_id = "bad", .label = "Bad", .state = "ok", .metrics = .{
            .runtime_id = "bad",
            .sampled_at_ms = late,
            .os = "linux",
            .arch = "x86_64",
            .cpu = .{ .used_percent = std.math.nan(f64), .cores = 0 },
            .memory = .{ .used_bytes = most, .total_bytes = 1, .available_bytes = most },
            .disks = &.{.{ .id = "d", .label = "D", .available_bytes = most, .total_bytes = 1 }},
            .agents = .{ .working = std.math.maxInt(u32), .waiting = std.math.maxInt(u32), .terminal_known = false },
        } },
        .{ .runtime_id = "old", .label = "Old", .state = "unresponsive", .sampled_at_ms = std.math.minInt(i64), .last_ok_ms = late, .metrics = .{
            .runtime_id = "old",
            .sampled_at_ms = late,
            .os = "linux",
            .arch = "x86_64",
            .cpu = .{ .used_percent = std.math.inf(f64), .cores = 1 },
        } },
    };
    const totals: protocol.UsageTotals = .{ .turns = most, .turns_measured = most, .turns_partial = most, .input = most, .output = most, .cost = &.{
        .{ .basis = "estimated", .currency = "USD", .micros = late },
        .{ .basis = "reported", .currency = "USD", .micros = std.math.minInt(i64) },
    } };
    const point: protocol.UsageSeriesPoint = .{ .start_ms = late, .provider = "codex", .tokens = most, .cost_estimated_micros = late, .cost_reported_micros = late };
    const usage: insights.UsageOverviewResult = .{
        .generated_at_ms = std.math.minInt(i64),
        .limits = &.{.{
            .account_id = "a",
            .provider = "codex",
            .label = "Codex",
            .status = "ok",
            .machines = &.{"bad"},
            .windows = &.{
                .{ .id = "x", .label = "X", .used_percent = std.math.inf(f64), .resets_at_ms = late, .window_minutes = std.math.maxInt(i64) },
                .{ .id = "y", .label = "Y", .used_percent = -1e300, .resets_at_ms = std.math.minInt(i64), .window_minutes = -1 },
            },
        }},
        // Every sum below is past what a u64 holds.
        .measured = .{ .since_ms = late, .to_ms = late, .totals = totals, .by_provider = &.{.{ .provider = "codex", .totals = totals }}, .series = &.{ point, point, point } },
    };
    insights.installForTesting(&state.insights, .metrics, insights.MachinesOverviewResult{ .generated_at_ms = late, .hosts = &hosts });
    insights.installForTesting(&state.insights, .limits, usage);
    insights.installForTesting(&state.insights, .measured, usage);
    for ([_]f32{ 1200, 700 }) |w| {
        for ([_]insights.Tab{ .machines, .usage }) |tab| {
            state.insights.active_tab = tab;
            for ([_]insights.UsageView{ .limits, .tokens, .cost }) |value| {
                state.insights.usage_view = value;
                fixture.draw(w, 1600);
                // The hovered bucket prints its exact sum.
                if (view.chart_count > 0) {
                    const plot = view.chart_rects[0];
                    fixture.moveTo(plot.x + plot.w - 3.0, plot.y + plot.h * 0.5);
                    fixture.draw(w, 1600);
                }
            }
        }
        state.insights.active_tab = .machines;
        state.insights.openMachine("bad");
        fixture.draw(w, 1600);
        try testing.expect(fixture.drew("Unavailable"));
        state.insights.openAccount("a");
        fixture.draw(w, 1600);
        state.insights.closeDrilldown();
    }
}

test "insights chart axis stays on its range whatever time a machine reports" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const now: i64 = 1_796_212_800_000;
    const measured: protocol.MeasuredOverview = .{ .to_ms = std.math.maxInt(i64), .series = &.{
        .{ .start_ms = now - std.time.ms_per_day, .provider = "claude", .tokens = 30 },
        .{ .start_ms = std.math.maxInt(i64), .provider = "codex", .tokens = 10 },
        .{ .start_ms = std.math.minInt(i64), .provider = "codex", .tokens = 5 },
    } };
    const buckets = buildBuckets(arena_state.allocator(), &measured, now, .d7, .tokens).?;
    try testing.expectEqual(@as(usize, 8), buckets.values.len);
    try testing.expectEqual(widgets.bucketIndex(now, .d7), buckets.first + 7);
    try testing.expectEqual(@as(f64, 30.0), buckets.values[6][1]);
    try testing.expectEqual(@as(f64, 10.0), buckets.values[7][0]);
    const all = buildBuckets(arena_state.allocator(), &measured, now, .all, .tokens).?;
    try testing.expectEqual(MAX_BUCKETS, all.values.len);
}
