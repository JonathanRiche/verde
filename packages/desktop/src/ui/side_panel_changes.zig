//! Changes view of the right side panel: uncommitted git changes across the
//! workspace's repositories, filterable by the chat that made them.
//!
//! Hook contract with `side_panel.zig`, which owns the panel chrome, routes
//! input here only while this view is selected, and passes body-local rects:
//! - `render` draws into `rect` (the panel body) each frame. `focused` is
//!   true while the panel body owns the keyboard.
//! - `handleMouseButton` / `handleMouseMotion` / `handleWheel` get window
//!   coordinates already known to lie in the body (button-up and motion also
//!   arrive while a drag that started here is in progress). Return true when
//!   consumed; the panel swallows body clicks either way.
//! - `handleKey` / `handleTextInput` run only while the body is focused.
//!   Return false to let the panel and app shortcuts see the key.
//! - `wantsTextInput` keeps SDL text input on while a field here is focused.
//! - `systemCursorAt` picks the pointer shape over the body.
//! - `resetHitCache` runs at the start of every panel render.
//!
//! Data and fetching live in `state/workspace_changes_controller.zig`; the
//! patch drawing is the shared `diff_render.zig`. Everything here is
//! read-only: rows expand, paths open in the file viewer, and dragging over
//! diff lines selects them (`state.workspace_changes.selection`). An "Ask
//! agent" chip beside the selection, or Enter, opens `agent_prompt_popover`
//! for those lines; Escape or a click on empty space clears it. A "Comment"
//! chip beside it, Shift+Enter, or the "Comment" button on each hunk's
//! header/gap row instead starts a draft in the composer of the chat that
//! made the change (`commentOnWorkspaceChangesSelection`), quoting the lines.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const tooltip = @import("tooltip.zig");
const text_measure = @import("text_measure.zig");
const file_icons = @import("file_icons.zig");
const diff_render = @import("diff_render.zig");
const agent_prompt_popover = @import("agent_prompt_popover.zig");
const changes = @import("../state/workspace_changes_controller.zig");

const AppState = runtime.AppState;

const PAD_UI: f32 = theme.ui.SPACE_MD;
const TITLE_ROW_UI: f32 = theme.ui.SUBHEADER_H;
const STATS_ROW_UI: f32 = 24.0;
const CHIP_H_UI: f32 = 28.0;
const CHIP_GAP_UI: f32 = 6.0;
const REPO_ROW_UI: f32 = 28.0;
const FILE_ROW_UI: f32 = 30.0;
const DIFF_PAD_UI: f32 = 6.0;
const NOTE_H_UI: f32 = 34.0;
const CODE_FONT_UI: f32 = 12.0;
const CODE_LINE_UI: f32 = 19.0;
const LABEL_FONT_UI: f32 = theme.ui.FONT_BODY;
const SMALL_FONT_UI: f32 = theme.ui.FONT_META;
const WHEEL_STEP_UI: f32 = 48.0;
const BAR_BLOCKS: usize = 5;

const NF_REFRESH = "\u{eb37}";
const NF_COD_HUBOT = "\u{EB08}";
const NF_COD_COMMENT = "\u{EA6B}";
const NF_CHEVRON_RIGHT = "\u{eab6}";
const NF_CHEVRON_DOWN = "\u{eab4}";

// ------------------------------------------------------------------
// Frame-local hit state (rebuilt every render)
// ------------------------------------------------------------------

/// A file of the listing: indices into `result.repos[repo].files[file]`,
/// valid while `serial` equals `workspace_changes.data_serial`.
const FileRef = struct {
    repo: u32,
    file: u32,
    serial: u64,

    fn eql(a: FileRef, b: FileRef) bool {
        return a.repo == b.repo and a.file == b.file and a.serial == b.serial;
    }
};

const HitKind = union(enum) {
    refresh,
    chips_previous,
    chips_next,
    commit,
    retry,
    layout: diff_render.Layout,
    chip: u32,
    toggle_file: FileRef,
    open_file: FileRef,
    expand_all,
    ask_agent,
    comment_selection,
    comment_hunk: HunkRef,
};

/// One change block of a drawn diff (view indices, see
/// `diff_render.ChangeBlock`) in the layout and collapse it was drawn with.
const HunkRef = struct {
    file: FileRef,
    layout: diff_render.Layout,
    context_lines: u32,
    first: u32,
    last: u32,
};

const Hit = struct { rect: palette.Rect, kind: HitKind };

const MAX_HITS: usize = 512;
var hits: [MAX_HITS]Hit = undefined;
var hit_count: usize = 0;

/// Diff rows drawn this frame, grouped per file.
const MAX_ROWS: usize = 1024;
var row_buffer: [MAX_ROWS]diff_render.Row = undefined;
var row_used: usize = 0;

const FileRows = struct {
    file: FileRef,
    first: usize,
    len: usize,
    layout: diff_render.Layout,
    context_lines: usize,
    /// The drawn patch is the whole-file one (context gaps expand); else
    /// git's hunks (hunk headers expand).
    full: bool,
    rect: palette.Rect,
};
const MAX_FILE_ROWS: usize = 64;
var file_rows: [MAX_FILE_ROWS]FileRows = undefined;
var file_rows_count: usize = 0;

var mouse: ?diff_render.Point = null;
var list_rect: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var max_scroll: f32 = 0.0;
var chip_viewport: palette.Rect = .{};
var chip_scroll_x: f32 = 0.0;
var chip_max_scroll: f32 = 0.0;
var painted_chip_scroll_x: f32 = 0.0;
var painted_list_scroll_y: f32 = 0.0;
var chip_generation: u64 = 0;
var focus_stops: [MAX_HITS]Hit = undefined;
var focus_count: usize = 0;
var keyboard_focus: ?HitKind = null;
var keyboard_active = false;
var body_keyboard_focused = false;

/// Line selection in one file's diff (view indices), while dragging and
/// after; mirrored into `workspace_changes.selection` on release.
const LineSelection = struct {
    file: FileRef,
    layout: diff_render.Layout,
    context_lines: usize,
    anchor: usize,
    focus: usize,

    fn range(self: LineSelection) diff_render.Selection {
        return .{ .first = @min(self.anchor, self.focus), .last = @max(self.anchor, self.focus) };
    }
};
var selection: ?LineSelection = null;
var dragging = false;

// Same chip geometry as the file viewer's.
const ASK_CHIP_H_UI: f32 = 26.0;
const ASK_CHIP_FONT_UI: f32 = 12.5;

/// Selection span of this frame's drawn block, for placing the chip.
const AskSpan = struct { top: f32, bottom: f32, left: f32, right: f32 };
var ask_span: ?AskSpan = null;
/// "Ask agent" chip drawn last frame; anchors the popover.
var ask_rect: ?palette.Rect = null;

const HUNK_BUTTON_FONT_UI: f32 = 10.5;
const MAX_FILE_HUNKS: usize = 64;

pub fn resetHitCache() void {
    hit_count = 0;
    focus_count = 0;
    chip_viewport = .{};
    row_used = 0;
    file_rows_count = 0;
    ask_span = null;
    ask_rect = null;
}

fn recordFocus(rect: palette.Rect, kind: HitKind) void {
    for (focus_stops[0..focus_count]) |*existing| {
        if (std.meta.eql(existing.kind, kind)) {
            existing.rect = rect;
            return;
        }
    }
    if (focus_count == focus_stops.len) return;
    focus_stops[focus_count] = .{ .rect = rect, .kind = kind };
    focus_count += 1;
}

fn pushHit(rect: palette.Rect, kind: HitKind) void {
    recordFocus(rect, kind);
    if (hit_count >= MAX_HITS) return;
    hits[hit_count] = .{ .rect = rect, .kind = kind };
    hit_count += 1;
}

/// Hit limited to `clip`, so rows scrolled under the header stay inert.
fn pushClippedHit(rect: palette.Rect, kind: HitKind, clip: palette.Rect) void {
    const x0 = @max(rect.x, clip.x);
    const y0 = @max(rect.y, clip.y);
    const x1 = @min(rect.x + rect.w, clip.x + clip.w);
    const y1 = @min(rect.y + rect.h, clip.y + clip.h);
    recordFocus(rect, kind);
    if (x1 <= x0 or y1 <= y0 or hit_count >= MAX_HITS) return;
    hits[hit_count] = .{ .rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 }, .kind = kind };
    hit_count += 1;
}

// ------------------------------------------------------------------
// Render
// ------------------------------------------------------------------

pub fn render(state: *AppState, rect: palette.Rect, focused: bool) void {
    // Header filters and scrolling file list share keyboard focus identities.
    body_keyboard_focused = focused;
    if (!focused) keyboard_active = false;
    defer renderKeyboardFocus(state, rect);
    const model = &state.workspace_changes;
    const pad = theme.scaledUi(PAD_UI);
    const clip = rect;

    var y = rect.y;
    const data = model.result();
    y = renderTitleRow(state, rect, y, data, clip);
    if (data) |result| {
        y = renderStatsRow(state, rect, y, result, clip);
        y = renderChips(state, rect, y, clip);
        y += theme.scaledUi(4.0);
    }
    const divider_h = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = rect.x, .y = @round(y), .w = rect.w, .h = divider_h }, paletteColor(theme.ui.dividerColor()), clip);
    y = @round(y) + divider_h;

    list_rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = @max(rect.y + rect.h - y, 0.0) };
    const result = data orelse {
        renderEmpty(state, list_rect, if (model.errorText()) |text| text else "Loading changes…", model.errorText() != null);
        max_scroll = 0.0;
        return;
    };
    const totals = changes.totals(result, model.filter());
    if (totals.files == 0) {
        const message: []const u8 = if (result.repos.len == 0)
            "No git repositories in this workspace."
        else if (model.filter_kind == .all)
            "No uncommitted changes."
        else
            "No uncommitted changes for this filter.";
        renderEmpty(state, list_rect, message, false);
        if (model.errorText()) |text| renderErrorStrip(state, list_rect, text);
        max_scroll = 0.0;
        return;
    }
    renderList(state, list_rect, result, pad);
    if (model.errorText()) |text| {
        // Draw after the listing so the slim error strip is never painted over.
        renderErrorStrip(state, list_rect, text);
    }
}

fn renderTitleRow(state: *AppState, rect: palette.Rect, y: f32, data: ?changes.WorkspaceResult, clip: palette.Rect) f32 {
    const model = &state.workspace_changes;
    const pad = theme.scaledUi(PAD_UI);
    const row_h = theme.scaledUi(TITLE_ROW_UI);
    const button_h = theme.scaledUi(theme.ui.CONTROL_MD);
    const button_y = y + (row_h - button_h) * 0.5;

    const commit_w = theme.scaledUi(98.0);
    const commit_rect = theme.ui.snapEdges(palette.Rect{ .x = rect.x + rect.w - pad - commit_w, .y = button_y, .w = commit_w, .h = button_h });
    // Match the chat header's Git control; this opens the workspace commit sheet.
    const commit_hovered = pointIn(commit_rect);
    state.palette_overlay_batch.panel(
        state.allocator,
        commit_rect,
        paletteColor(if (commit_hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl()),
        paletteColor(if (commit_hovered) theme.ui.borderControlHover() else theme.ui.borderControl()),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    const commit_icon_w = theme.scaledUi(14.0);
    queueIcon(state, .{ .x = commit_rect.x + theme.scaledUi(10.0), .y = commit_rect.y, .w = commit_icon_w, .h = commit_rect.h }, "\u{EAFC}", paletteColor(theme.accent()), commit_icon_w, clip);
    const commit_font = theme.scaledUi(12.5);
    queueLabel(state, .{ .x = commit_rect.x + theme.scaledUi(30.0), .y = commit_rect.y + (commit_rect.h - commit_font * 1.4) * 0.5, .w = commit_rect.w - theme.scaledUi(38.0), .h = commit_font * 1.4 }, "Commit…", paletteColor(if (commit_hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.25)), commit_font, clip);
    const commit_tip = if (data) |result|
        std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "Commit workspace changes · {d} files total. The chat header counts files changed by that chat.", .{changes.totals(result, .{}).files}) catch "Commit workspace changes"
    else
        "Commit workspace changes. The chat header counts files changed by that chat.";
    tooltip.queueAvoiding(state, commit_rect, commit_tip, &.{.{ .x = rect.x, .y = y, .w = rect.w, .h = row_h }});

    const refresh_rect = palette.Rect{ .x = commit_rect.x - theme.scaledUi(6.0) - button_h, .y = button_y, .w = button_h, .h = button_h };
    const refresh_hovered = pointIn(refresh_rect);
    if (refresh_hovered) queueRounded(state, refresh_rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 220)), theme.scaledUi(6.0), clip);
    queueIcon(state, refresh_rect, NF_REFRESH, paletteColor(if (model.loading) theme.accent() else if (refresh_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(14.0), clip);
    pushHit(refresh_rect, .refresh);
    pushHit(commit_rect, .commit);

    // "repo · branch" for one repository with changes, else "N repositories".
    var buf: [256]u8 = undefined;
    var title: []const u8 = "Changes";
    var subtitle: []const u8 = "";
    if (data) |result| {
        var with_files: usize = 0;
        var only: ?changes.WorkspaceRepo = null;
        const active = model.filter();
        for (result.repos) |repo| {
            var visible = repo.too_many_files and model.filter_kind == .all;
            for (repo.files) |file| {
                if (active.matches(file)) {
                    visible = true;
                    break;
                }
            }
            if (visible) {
                with_files += 1;
                only = repo;
            }
        }
        if (with_files <= 1 and result.repos.len > 0) {
            const repo = only orelse result.repos[0];
            title = repo.name;
            subtitle = repo.branch orelse "detached";
        } else if (with_files > 1) {
            title = std.fmt.bufPrint(&buf, "{d} repositories", .{with_files}) catch "Repositories";
        }
    }
    const text_x = rect.x + pad;
    const text_right = refresh_rect.x - theme.scaledUi(8.0);
    const font = theme.scaledUi(13.5);
    const title_w = @min(text_measure.textWidth(.ui, font, title), @max(text_right - text_x, 0.0));
    queueLabel(state, .{ .x = text_x, .y = y + (row_h - font * 1.4) * 0.5, .w = title_w, .h = font * 1.4 }, title, paletteColor(theme.COLOR_WHITE), font, clip);
    if (subtitle.len > 0) {
        const sub_font = theme.scaledUi(LABEL_FONT_UI);
        const branch_x = text_x + title_w + theme.scaledUi(8.0);
        const branch_w = @max(text_right - branch_x, 0.0);
        const shown = elideEnd(state, subtitle, sub_font, branch_w);
        queueLabel(state, .{ .x = branch_x, .y = y + (row_h - sub_font * 1.4) * 0.5, .w = branch_w, .h = sub_font * 1.4 }, shown, paletteColor(theme.COLOR_TEXT_SUBTLE), sub_font, clip);
    }
    return y + row_h;
}

fn diffAreaWidth(panel_w: f32) f32 {
    return @max(panel_w - theme.scaledUi(PAD_UI) * 2.0, 0.0);
}

fn renderStatsRow(state: *AppState, rect: palette.Rect, y: f32, result: changes.WorkspaceResult, clip: palette.Rect) f32 {
    const first_focus = focus_count;
    // Right-anchored controls paint from right to left, but Tab follows the
    // visible order (Expand all, then the layout segments).
    defer std.mem.sort(Hit, focus_stops[first_focus..focus_count], {}, struct {
        fn less(_: void, a: Hit, b: Hit) bool {
            return a.rect.x < b.rect.x;
        }
    }.less);
    const model = &state.workspace_changes;
    const pad = theme.scaledUi(PAD_UI);
    const row_h = theme.scaledUi(STATS_ROW_UI);
    const font = theme.scaledUi(LABEL_FONT_UI);
    const totals = changes.totals(result, model.filter());
    var buf: [64]u8 = undefined;
    var x = rect.x + pad;
    const text_y = y + (row_h - font * 1.4) * 0.5;
    const files = std.fmt.bufPrint(&buf, "{d} file{s}", .{ totals.files, if (totals.files == 1) "" else "s" }) catch "";
    x = queueLabelRun(state, x, text_y, files, theme.COLOR_TEXT_MUTED, font, clip) + theme.scaledUi(10.0);
    var add_buf: [32]u8 = undefined;
    const adds = std.fmt.bufPrint(&add_buf, "+{d}", .{totals.additions}) catch "";
    x = queueLabelRun(state, x, text_y, adds, theme.statusSuccess(), font, clip) + theme.scaledUi(6.0);
    var del_buf: [32]u8 = undefined;
    const dels = std.fmt.bufPrint(&del_buf, "-{d}", .{totals.deletions}) catch "";
    x = queueLabelRun(state, x, text_y, dels, theme.danger(), font, clip) + theme.scaledUi(10.0);

    var right = rect.x + rect.w - pad;
    const list_w = diffAreaWidth(rect.w);
    if (diff_render.canSplit(list_w)) {
        const toggle_w = theme.scaledUi(124.0);
        const toggle_rect = palette.Rect{ .x = right - toggle_w, .y = y + theme.scaledUi(1.0), .w = toggle_w, .h = row_h - theme.scaledUi(2.0) };
        const segments = diff_render.renderLayoutToggle(state, toggle_rect, diff_render.layoutForWidth(state, list_w), clip, mouse);
        pushHit(segments[0], .{ .layout = .stacked });
        pushHit(segments[1], .{ .layout = .split });
        right = toggle_rect.x - theme.scaledUi(8.0);
    }
    // Expand / collapse every file of the filter.
    const all_label = if (allExpanded(state, result)) "Collapse all" else "Expand all";
    const all_w = text_measure.textWidth(.ui, theme.scaledUi(SMALL_FONT_UI), all_label) + theme.scaledUi(12.0);
    if (right - all_w > x) {
        const all_rect = palette.Rect{ .x = right - all_w, .y = y + theme.scaledUi(2.0), .w = all_w, .h = row_h - theme.scaledUi(4.0) };
        const hovered = pointIn(all_rect);
        if (hovered) queueRounded(state, all_rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 200)), theme.scaledUi(5.0), clip);
        queueCenteredLabel(state, all_rect, all_label, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), theme.scaledUi(SMALL_FONT_UI), clip);
        pushHit(all_rect, .expand_all);
    }
    return y + row_h;
}

fn allExpanded(state: *AppState, result: changes.WorkspaceResult) bool {
    const model = &state.workspace_changes;
    const active = model.filter();
    for (result.repos) |repo| {
        for (repo.files) |file| {
            if (active.matches(file) and !model.isExpanded(repo.root, file.path)) return false;
        }
    }
    return true;
}

fn renderChips(state: *AppState, rect: palette.Rect, y_start: f32, clip: palette.Rect) f32 {
    const model = &state.workspace_changes;
    if (model.chips.len <= 1) {
        chip_max_scroll = 0;
        return y_start;
    }
    if (chip_generation != model.generation) {
        chip_generation = model.generation;
        chip_scroll_x = 0;
        keyboard_focus = null;
    }
    const pad = theme.scaledUi(PAD_UI);
    const chip_h = theme.scaledUi(CHIP_H_UI);
    const gap = theme.scaledUi(CHIP_GAP_UI);
    const font = theme.scaledUi(12.0);
    const max_label_w = theme.scaledUi(150.0);
    const y = y_start + theme.scaledUi(4.0);
    const button = chip_h;
    const full_viewport = palette.Rect{ .x = rect.x + pad, .y = y, .w = @max(rect.w - pad * 2.0, 1.0), .h = chip_h };
    const previous = palette.Rect{ .x = rect.x + pad, .y = y, .w = button, .h = chip_h };
    const next = palette.Rect{ .x = rect.x + rect.w - pad - button, .y = y, .w = button, .h = chip_h };
    // Measure total natural chip width first so scroll arrows only appear when
    // the strip actually overflows its available width.
    var total_w: f32 = 0;
    for (model.chips) |chip| {
        var count_buf: [16]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "{d}", .{chip.files}) catch "";
        const count_w = text_measure.textWidth(.ui, font, count);
        const raw: []const u8 = switch (chip.kind) {
            .all => "All",
            .unassigned => "Unassigned",
            .thread => chip.title,
        };
        const label = elideEnd(state, raw, font, @min(max_label_w, @max(full_viewport.w - count_w - theme.scaledUi(26.0), 1)));
        total_w += text_measure.textWidth(.ui, font, label) + count_w + theme.scaledUi(26.0) + gap;
    }
    const needs_scroll = total_w - gap > full_viewport.w + 0.5;
    chip_viewport = if (needs_scroll)
        .{ .x = previous.x + button + gap, .y = y, .w = @max(next.x - gap - previous.x - button - gap, 1.0), .h = chip_h }
    else
        full_viewport;
    // Re-measure against the final viewport when scroll arrows take width.
    var content_w: f32 = 0;
    for (model.chips) |chip| {
        var count_buf: [16]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "{d}", .{chip.files}) catch "";
        const count_w = text_measure.textWidth(.ui, font, count);
        const raw: []const u8 = switch (chip.kind) {
            .all => "All",
            .unassigned => "Unassigned",
            .thread => chip.title,
        };
        const label = elideEnd(state, raw, font, @min(max_label_w, @max(chip_viewport.w - count_w - theme.scaledUi(26.0), 1)));
        content_w += text_measure.textWidth(.ui, font, label) + count_w + theme.scaledUi(26.0) + gap;
    }
    chip_max_scroll = if (needs_scroll) @max(content_w - gap - chip_viewport.w, 0) else 0;
    chip_scroll_x = std.math.clamp(chip_scroll_x, 0, chip_max_scroll);
    painted_chip_scroll_x = chip_scroll_x;
    if (needs_scroll and chip_scroll_x > 0) pushHit(previous, .chips_previous);
    var x = chip_viewport.x - chip_scroll_x;
    for (model.chips, 0..) |chip, index| {
        var count_buf: [16]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "{d}", .{chip.files}) catch "";
        const label_raw: []const u8 = switch (chip.kind) {
            .all => "All",
            .unassigned => "Unassigned",
            .thread => chip.title,
        };
        const count_w = text_measure.textWidth(.ui, font, count);
        const label = elideEnd(state, label_raw, font, @min(max_label_w, @max(chip_viewport.w - count_w - theme.scaledUi(26.0), 1)));
        const label_w = text_measure.textWidth(.ui, font, label);
        const chip_w = label_w + count_w + theme.scaledUi(26.0);
        const chip_rect = palette.Rect{ .x = x, .y = y, .w = chip_w, .h = chip_h };
        const selected = switch (chip.kind) {
            .all => model.filter_kind == .all,
            .unassigned => model.filter_kind == .unassigned,
            .thread => model.filter_kind == .thread and std.mem.eql(u8, model.filter_thread orelse "", chip.thread_id),
        };
        const hovered = pointIn(chip_rect) and pointIn(chip_viewport);
        const fill = if (selected) theme.ui.surfaceSelected() else if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl();
        const border = if (selected) theme.ui.borderSelected() else if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle();
        queueShell(state, chip_rect, paletteColor(fill), paletteColor(border), chip_h * 0.5, chip_viewport);
        const text_y = y + (chip_h - font * 1.4) * 0.5;
        const label_x = x + theme.scaledUi(10.0);
        queueLabel(state, .{ .x = label_x, .y = text_y, .w = label_w, .h = font * 1.4 }, label, paletteColor(if (selected or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, chip_viewport);
        queueLabel(state, .{ .x = label_x + label_w + theme.scaledUi(6.0), .y = text_y, .w = count_w, .h = font * 1.4 }, count, paletteColor(if (selected) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), font, chip_viewport);
        pushClippedHit(chip_rect, .{ .chip = @intCast(index) }, chip_viewport);
        if (hovered) tooltip.queue(state, clippedRect(chip_rect, chip_viewport), label_raw);
        x += chip_w + gap;
    }
    if (needs_scroll) {
        for ([_]struct { rect: palette.Rect, glyph: []const u8, kind: HitKind, enabled: bool }{
            .{ .rect = previous, .glyph = NF_CHEVRON_RIGHT, .kind = .chips_previous, .enabled = chip_scroll_x > 0 },
            .{ .rect = next, .glyph = NF_CHEVRON_RIGHT, .kind = .chips_next, .enabled = chip_scroll_x < chip_max_scroll },
        }, 0..) |entry, index| {
            if (entry.enabled and pointIn(entry.rect)) queueRounded(state, entry.rect, paletteColor(theme.ui.surfaceControlHover()), theme.scaledUi(theme.ui.RADIUS_SM), clip);
            queueIcon(state, entry.rect, if (index == 0) "\u{EAB5}" else entry.glyph, paletteColor(if (entry.enabled) theme.COLOR_TEXT_MUTED else theme.borderMuted()), theme.scaledUi(14), clip);
            if (entry.enabled and index == 1) pushHit(entry.rect, entry.kind);
        }
    }
    return y + chip_h + theme.scaledUi(2.0);
}

fn clippedRect(rect: palette.Rect, clip: palette.Rect) palette.Rect {
    const x = @max(rect.x, clip.x);
    const y = @max(rect.y, clip.y);
    return .{ .x = x, .y = y, .w = @max(@min(rect.x + rect.w, clip.x + clip.w) - x, 0), .h = @max(@min(rect.y + rect.h, clip.y + clip.h) - y, 0) };
}

fn renderEmpty(state: *AppState, rect: palette.Rect, message: []const u8, is_error: bool) void {
    const font = theme.scaledUi(LABEL_FONT_UI);
    const pad = theme.scaledUi(16.0);
    queueLabel(state, .{
        .x = rect.x + pad,
        .y = rect.y + pad,
        .w = @max(rect.w - pad * 2.0, 0.0),
        .h = font * 1.4,
    }, elideEnd(state, message, font, @max(rect.w - pad * 2.0, 0.0)), paletteColor(if (is_error) theme.danger() else theme.COLOR_TEXT_MUTED), font, rect);
    if (is_error) {
        const retry = palette.Rect{ .x = rect.x + pad, .y = rect.y + pad + font * 1.4 + theme.scaledUi(10.0), .w = theme.scaledUi(64.0), .h = theme.scaledUi(26.0) };
        diff_render.renderActionButton(state, retry, "Retry", false, rect, mouse);
        pushHit(retry, .retry);
    }
}

fn renderErrorStrip(state: *AppState, rect: palette.Rect, message: []const u8) void {
    const font = theme.scaledUi(SMALL_FONT_UI);
    const h = theme.scaledUi(22.0);
    const strip = palette.Rect{ .x = rect.x, .y = rect.y + rect.h - h, .w = rect.w, .h = h };
    queueRect(state, strip, paletteColor(theme.withAlpha(theme.danger(), 40)), rect);
    const pad = theme.scaledUi(PAD_UI);
    queueLabel(state, .{ .x = strip.x + pad, .y = strip.y + (h - font * 1.4) * 0.5, .w = strip.w - pad * 2.0, .h = font * 1.4 }, elideEnd(state, message, font, strip.w - pad * 2.0), paletteColor(theme.danger()), font, rect);
}

/// One expanded file's diff block: what to draw and how tall it is.
const Block = struct {
    height: f32,
    patch: ?[]const u8 = null,
    note: ?[]const u8 = null,
    layout: diff_render.Layout = .stacked,
    context_lines: usize = changes.BASE_CONTEXT_LINES,
    full: bool = false,
    line_count: usize = 0,
};

fn diffBlock(state: *AppState, repo: changes.WorkspaceRepo, file: changes.WorkspaceFile, layout: diff_render.Layout, line_h: f32) Block {
    const pad = theme.scaledUi(DIFF_PAD_UI);
    const note_h = theme.scaledUi(NOTE_H_UI);
    if (file.binary) return .{ .height = note_h, .note = "Binary file not shown." };
    const entry = state.workspaceChangesPatch(repo.root, file.path) orelse return .{ .height = note_h, .note = "Loading diff…" };
    const result = entry.result() orelse {
        if (entry.err_message) |message| return .{ .height = note_h, .note = message };
        return .{ .height = note_h, .note = "Loading diff…" };
    };
    if (result.clean) return .{ .height = note_h, .note = "No longer changed. Refresh to update the list." };
    if (result.binary) return .{ .height = note_h, .note = "Binary file not shown." };
    if (result.truncated) return .{ .height = note_h, .note = result.preview_note orelse "Diff is too large to show here. Open the file instead." };
    const text = result.patch orelse return .{ .height = note_h, .note = "No textual changes." };
    const expanded = state.workspace_changes.expandedEntry(repo.root, file.path);
    const context_lines = if (entry.full) changes.viewContextLines(if (expanded) |value| value.level else 1) else changes.BASE_CONTEXT_LINES;
    const split = layout == .split;
    const count = entry.cachedCount(split, context_lines) orelse blk: {
        const value = diff_render.displayLineCountWithContext(state, text, layout, context_lines);
        entry.storeCount(split, context_lines, value);
        break :blk value;
    };
    return .{
        .height = @as(f32, @floatFromInt(count)) * line_h + pad * 2.0,
        .patch = text,
        .layout = layout,
        .context_lines = context_lines,
        .full = entry.full,
        .line_count = count,
    };
}

fn renderList(state: *AppState, rect: palette.Rect, result: changes.WorkspaceResult, pad: f32) void {
    const model = &state.workspace_changes;
    const active = model.filter();
    const serial = model.data_serial;
    const repo_h = theme.scaledUi(REPO_ROW_UI);
    const row_h = theme.scaledUi(FILE_ROW_UI);
    const line_h = theme.scaledUi(CODE_LINE_UI);
    const code_font = theme.scaledUi(CODE_FONT_UI);
    const layout = diff_render.layoutForWidth(state, diffAreaWidth(rect.w));
    const totals = changes.totals(result, active);
    const show_repo_headers = totals.repos_with_files > 1;

    // Clamp scroll against last frame's content height first so a shrinking
    // list never leaves the view scrolled into empty space.
    model.scroll_y = std.math.clamp(model.scroll_y, 0.0, max_scroll);
    painted_list_scroll_y = model.scroll_y;
    const top = rect.y - model.scroll_y;
    var y = top;

    var sticky: ?struct { repo: changes.WorkspaceRepo, file: changes.WorkspaceFile, ref: FileRef, block_bottom: f32 } = null;

    for (result.repos, 0..) |repo, repo_index| {
        var any = false;
        for (repo.files) |file| {
            if (active.matches(file)) {
                any = true;
                break;
            }
        }
        if (!any and !(repo.too_many_files and model.filter_kind == .all)) continue;
        if (show_repo_headers or repo.too_many_files) {
            if (y + repo_h >= rect.y and y <= rect.y + rect.h) renderRepoHeader(state, .{ .x = rect.x, .y = y, .w = rect.w, .h = repo_h }, repo, rect);
            y += repo_h;
        }
        if (repo.too_many_files) {
            if (y + row_h >= rect.y and y <= rect.y + rect.h) {
                queueLabel(state, .{ .x = rect.x + pad, .y = y + theme.scaledUi(6.0), .w = rect.w - pad * 2.0, .h = theme.scaledUi(18.0) }, "Too many changed files to list here.", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(LABEL_FONT_UI), rect);
            }
            y += row_h;
            continue;
        }
        for (repo.files, 0..) |file, file_index| {
            if (!active.matches(file)) continue;
            const ref = FileRef{ .repo = @intCast(repo_index), .file = @intCast(file_index), .serial = serial };
            const expanded = model.isExpanded(repo.root, file.path);
            const row_rect = palette.Rect{ .x = rect.x, .y = y, .w = rect.w, .h = row_h };
            if (y + row_h >= rect.y and y <= rect.y + rect.h) {
                renderFileRow(state, row_rect, repo, file, ref, expanded, rect);
            } else {
                // Keep off-screen controls in the same focus order as their rows.
                recordFocus(row_rect, .{ .toggle_file = ref });
                recordFocus(row_rect, .{ .open_file = ref });
            }
            y += row_h;
            if (!expanded) continue;
            const block = diffBlock(state, repo, file, layout, line_h);
            const block_rect = palette.Rect{ .x = rect.x + pad, .y = y, .w = rect.w - pad * 2.0, .h = block.height };
            if (block_rect.y + block_rect.h >= rect.y and block_rect.y <= rect.y + rect.h) {
                renderBlock(state, block_rect, block, ref, code_font, line_h, rect);
            }
            // The file whose row scrolled off while its diff is still in view
            // gets a pinned header.
            if (row_rect.y < rect.y and y + block.height > rect.y + row_h * 0.5) {
                sticky = .{ .repo = repo, .file = file, .ref = ref, .block_bottom = y + block.height };
            }
            y += block.height + theme.scaledUi(6.0);
        }
    }
    y += theme.scaledUi(16.0);
    const content_h = y - top;
    max_scroll = @max(content_h - rect.h, 0.0);

    if (sticky) |pinned| {
        // Push the pinned header up as its diff's end arrives.
        const pinned_y = @min(rect.y, pinned.block_bottom - row_h);
        const pinned_rect = palette.Rect{ .x = rect.x, .y = pinned_y, .w = rect.w, .h = row_h };
        queueRect(state, pinned_rect, paletteColor(theme.COLOR_PANEL), rect);
        renderFileRow(state, pinned_rect, pinned.repo, pinned.file, pinned.ref, true, rect);
        queueRect(state, .{ .x = rect.x, .y = pinned_y + row_h - 1.0, .w = rect.w, .h = 1.0 }, paletteColor(theme.borderMuted()), rect);
    }
    if (ask_span) |span| renderAskChip(state, rect, span);
    renderScrollbar(state, rect, content_h);
}

fn renderRepoHeader(state: *AppState, rect: palette.Rect, repo: changes.WorkspaceRepo, clip: palette.Rect) void {
    const pad = theme.scaledUi(PAD_UI);
    const font = theme.scaledUi(SMALL_FONT_UI + 0.5);
    queueRect(state, rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 180)), clip);
    const text_y = rect.y + (rect.h - font * 1.4) * 0.5;
    var x = queueLabelRun(state, rect.x + pad, text_y, repo.name, theme.COLOR_WHITE, font, clip) + theme.scaledUi(8.0);
    if (repo.branch) |branch| {
        x = queueLabelRun(state, x, text_y, elideEnd(state, branch, font, @max(rect.x + rect.w - pad - x, 0.0)), theme.COLOR_TEXT_SUBTLE, font, clip);
    }
}

fn renderFileRow(
    state: *AppState,
    rect: palette.Rect,
    repo: changes.WorkspaceRepo,
    file: changes.WorkspaceFile,
    ref: FileRef,
    expanded: bool,
    clip: palette.Rect,
) void {
    const pad = theme.scaledUi(PAD_UI);
    const font = theme.scaledUi(LABEL_FONT_UI);
    const small = theme.scaledUi(SMALL_FONT_UI);
    const hovered = pointIn(rect);
    if (hovered) queueRect(state, rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 110)), clip);
    pushClippedHit(rect, .{ .toggle_file = ref }, clip);

    const text_y = rect.y + (rect.h - font * 1.4) * 0.5;
    var x = rect.x + pad - theme.scaledUi(2.0);
    // Chevron.
    const chevron_w = theme.scaledUi(14.0);
    queueIcon(state, .{ .x = x, .y = rect.y, .w = chevron_w, .h = rect.h }, if (expanded) NF_CHEVRON_DOWN else NF_CHEVRON_RIGHT, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), clip);
    x += chevron_w + theme.scaledUi(4.0);
    // Status letter.
    const letter = changes.statusLetter(file);
    const letter_color = theme.COLOR_TEXT_MUTED;
    const letter_w = theme.scaledUi(12.0);
    queueCenteredLabel(state, .{ .x = x, .y = rect.y, .w = letter_w, .h = rect.h }, letter, paletteColor(letter_color), small, clip);
    x += letter_w + theme.scaledUi(6.0);
    // File icon.
    const name = std.fs.path.basename(file.path);
    const icon = file_icons.forFile(name);
    const icon_w = theme.scaledUi(16.0);
    queueIcon(state, .{ .x = x, .y = rect.y, .w = icon_w, .h = rect.h }, icon.glyph, paletteColor(theme.legibleOn(icon.color, theme.COLOR_PANEL)), theme.scaledUi(14.0), clip);
    x += icon_w + theme.scaledUi(6.0);

    // Keep the trailing column for the diff counts.
    var right = rect.x + rect.w - pad;
    if (!file.binary) {
        const bar_w = theme.scaledUi(5.0) * @as(f32, @floatFromInt(BAR_BLOCKS)) + theme.scaledUi(1.5) * @as(f32, @floatFromInt(BAR_BLOCKS - 1));
        if (rect.w >= theme.scaledUi(480.0)) {
            renderChangeBar(state, right - bar_w, rect.y + rect.h * 0.5, file.additions, file.deletions, clip);
            right -= bar_w + theme.scaledUi(6.0);
        }
        var del_buf: [24]u8 = undefined;
        const dels = std.fmt.bufPrint(&del_buf, "-{d}", .{file.deletions}) catch "";
        const del_w = text_measure.textWidth(.ui, small, dels);
        if (file.deletions > 0) {
            queueLabel(state, .{ .x = right - del_w, .y = rect.y + (rect.h - small * 1.4) * 0.5, .w = del_w, .h = small * 1.4 }, dels, paletteColor(theme.danger()), small, clip);
            right -= del_w + theme.scaledUi(4.0);
        }
        var add_buf: [24]u8 = undefined;
        const adds = std.fmt.bufPrint(&add_buf, "+{d}", .{file.additions}) catch "";
        const add_w = text_measure.textWidth(.ui, small, adds);
        if (file.additions > 0) {
            queueLabel(state, .{ .x = right - add_w, .y = rect.y + (rect.h - small * 1.4) * 0.5, .w = add_w, .h = small * 1.4 }, adds, paletteColor(theme.statusSuccess()), small, clip);
            right -= add_w;
        }
        right -= theme.scaledUi(8.0);
    } else {
        const bin_w = text_measure.textWidth(.ui, small, "binary");
        queueLabel(state, .{ .x = right - bin_w, .y = rect.y + (rect.h - small * 1.4) * 0.5, .w = bin_w, .h = small * 1.4 }, "binary", paletteColor(theme.COLOR_TEXT_SUBTLE), small, clip);
        right -= bin_w + theme.scaledUi(8.0);
    }

    // Path: filename-first in bold so scanning stays aligned at narrow widths,
    // followed by the dimmed relative directory (which elides first).
    const path_w = @max(right - x, 0.0);
    const dir = if (std.fs.path.dirname(file.path)) |value| value else "";
    const name_shown = elideFilename(state.palette_frame_text_arena.allocator(), name, font, path_w);
    const name_w = @min(text_measure.textWidth(.ui_bold, font, name_shown), path_w);
    const dir_gap = theme.scaledUi(6.0);
    const dir_room = @max(path_w - name_w - dir_gap, 0.0);
    var dir_shown: []const u8 = "";
    if (dir.len > 0 and dir_room > theme.scaledUi(24.0)) {
        dir_shown = elideDirectory(state.palette_frame_text_arena.allocator(), dir, small, dir_room);
    }
    const dir_w = if (dir_shown.len > 0) @min(text_measure.textWidth(.ui, small, dir_shown), dir_room) else 0.0;
    const total_path_w = if (dir_w > 0.0) name_w + dir_gap + dir_w else name_w;
    const path_rect = palette.Rect{ .x = x, .y = rect.y + theme.scaledUi(4.0), .w = total_path_w, .h = rect.h - theme.scaledUi(8.0) };
    const path_hovered = pointIn(path_rect);
    if (!std.mem.eql(u8, name_shown, name) or (dir.len > 0 and !std.mem.eql(u8, dir_shown, dir))) tooltip.queue(state, path_rect, file.path);
    state.palette_overlay_batch.roleText(state.allocator, snapRect(.{
        .x = x,
        .y = text_y,
        .w = name_w + 1.0,
        .h = font * 1.4,
    }), stableText(state, name_shown), paletteColor(if (path_hovered) theme.accent() else theme.COLOR_WHITE), font, .ui_bold, null, clip) catch {};
    if (path_hovered) {
        queueRect(state, .{ .x = x, .y = text_y + font * 1.3, .w = name_w, .h = @max(theme.scaledUi(1.0), 1.0) }, paletteColor(theme.withAlpha(theme.accent(), 160)), clip);
    }
    if (dir_shown.len > 0) {
        const dir_y = rect.y + (rect.h - small * 1.4) * 0.5;
        queueLabel(state, .{ .x = x + name_w + dir_gap, .y = dir_y, .w = dir_w, .h = small * 1.4 }, dir_shown, paletteColor(theme.COLOR_TEXT_SUBTLE), small, clip);
    }
    // Pushed after the row hit so it wins the lookup (hits search backwards).
    pushClippedHit(path_rect, .{ .open_file = ref }, clip);
    _ = repo;
}

/// GitHub-style five-block bar: green share of additions, red of deletions.
fn renderChangeBar(state: *AppState, x: f32, center_y: f32, additions: u32, deletions: u32, clip: palette.Rect) void {
    const block = theme.scaledUi(5.0);
    const gap = theme.scaledUi(1.5);
    const total: u64 = @as(u64, additions) + deletions;
    var green: usize = 0;
    var red: usize = 0;
    if (total > 0) {
        // Small changes fill fewer blocks; five once the change is large.
        const filled: usize = @intCast(@min(@as(u64, BAR_BLOCKS), @max(@as(u64, 1), (total + 9) / 10)));
        green = @intCast((@as(u64, additions) * filled + total / 2) / total);
        if (additions > 0 and green == 0) green = 1;
        red = filled -| green;
        if (deletions > 0 and red == 0 and filled > 1) {
            red = 1;
            green = filled - 1;
        }
    }
    var index: usize = 0;
    while (index < BAR_BLOCKS) : (index += 1) {
        const color = if (index < green) theme.statusSuccess() else if (index < green + red) theme.danger() else theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 70);
        queueRounded(state, .{
            .x = x + @as(f32, @floatFromInt(index)) * (block + gap),
            .y = center_y - block * 0.5,
            .w = block,
            .h = block,
        }, paletteColor(color), theme.scaledUi(1.0), clip);
    }
}

fn renderBlock(state: *AppState, rect: palette.Rect, block: Block, ref: FileRef, code_font: f32, line_h: f32, clip: palette.Rect) void {
    const pad = theme.scaledUi(DIFF_PAD_UI);
    if (block.note) |note| {
        const font = theme.scaledUi(SMALL_FONT_UI + 0.5);
        queueShell(state, rect, paletteColor(theme.md.code_bg), paletteColor(theme.md.code_border), theme.scaledUi(6.0), clip);
        queueLabel(state, .{
            .x = rect.x + theme.scaledUi(10.0),
            .y = rect.y + (rect.h - font * 1.4) * 0.5,
            .w = rect.w - theme.scaledUi(20.0),
            .h = font * 1.4,
        }, elideEnd(state, note, font, rect.w - theme.scaledUi(20.0)), paletteColor(theme.COLOR_TEXT_MUTED), font, clip);
        return;
    }
    const patch = block.patch orelse return;
    const patch_rect = palette.Rect{ .x = rect.x, .y = rect.y + pad, .w = rect.w, .h = rect.h - pad * 2.0 };
    const first_row = row_used;
    var sink: diff_render.RowSink = .{ .rows = row_buffer[row_used..] };
    const selected: ?diff_render.Selection = if (selection) |current|
        if (current.file.eql(ref) and current.layout == block.layout and current.context_lines == block.context_lines) current.range() else null
    else
        null;
    diff_render.renderPatch(state, patch_rect, patch, .{
        .font_size = code_font,
        .line_h = line_h,
        .layout = block.layout,
        .clip = clip,
        .context_lines = block.context_lines,
        .mouse = mouse,
        .rows = &sink,
        .selection = selected,
    });
    row_used += sink.len;
    renderHunkButtons(state, patch_rect, patch, block, ref, line_h, clip);
    if (selected) |range| {
        if (!dragging and state.workspace_changes.selection != null) ask_span = .{
            .top = patch_rect.y + @as(f32, @floatFromInt(range.first)) * line_h,
            .bottom = patch_rect.y + @as(f32, @floatFromInt(range.last + 1)) * line_h,
            .left = patch_rect.x,
            .right = patch_rect.x + patch_rect.w,
        };
    }
    if (file_rows_count < MAX_FILE_ROWS) {
        file_rows[file_rows_count] = .{
            .file = ref,
            .first = first_row,
            .len = sink.len,
            .layout = block.layout,
            .context_lines = block.context_lines,
            .full = block.full,
            .rect = patch_rect,
        };
        file_rows_count += 1;
    }
}

/// Per-hunk "Comment" buttons at the right end of the separator row above
/// each change block (hunk header or context gap). Every block of a drawn
/// diff gets a Tab stop, even rows scrolled out of the list.
fn renderHunkButtons(state: *AppState, patch_rect: palette.Rect, patch: []const u8, block: Block, ref: FileRef, line_h: f32, clip: palette.Rect) void {
    var blocks: [MAX_FILE_HUNKS]diff_render.ChangeBlock = undefined;
    const count = diff_render.changeBlocks(state, patch, block.layout, block.context_lines, &blocks);
    const font = theme.scaledUi(HUNK_BUTTON_FONT_UI);
    const label = "Comment";
    const inset = theme.scaledUi(2.0);
    const button_w = text_measure.textWidth(.ui, font, label) + theme.scaledUi(14.0);
    const max_index: usize = std.math.maxInt(u32);
    for (blocks[0..count]) |change| {
        if (change.last > max_index) break;
        const row_y = patch_rect.y + @as(f32, @floatFromInt(change.anchor)) * line_h;
        const rect: palette.Rect = .{
            .x = patch_rect.x + patch_rect.w - button_w - theme.scaledUi(6.0),
            .y = row_y + inset,
            .w = button_w,
            .h = @max(line_h - inset * 2.0, 1.0),
        };
        pushClippedHit(rect, .{ .comment_hunk = .{
            .file = ref,
            .layout = block.layout,
            .context_lines = @intCast(@min(block.context_lines, max_index)),
            .first = @intCast(change.first),
            .last = @intCast(change.last),
        } }, clip);
        if (rect.y > clip.y + clip.h or rect.y + rect.h < clip.y) continue;
        const hovered = pointIn(rect);
        queueRounded(state, rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, if (hovered) 255 else 210)), theme.scaledUi(4.0), clip);
        queueCenteredLabel(state, rect, label, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
        if (hovered) tooltip.queue(state, rect, "Comment on this hunk in its chat's composer");
    }
}

/// "Comment" and "Ask agent" chips at the diff's right edge, just below the
/// selection (above it when there is no room), kept inside the list.
/// Comment sits left of Ask agent and is dropped when both do not fit.
fn renderAskChip(state: *AppState, list: palette.Rect, span: AskSpan) void {
    const font = theme.scaledUi(ASK_CHIP_FONT_UI);
    const chip_h = theme.scaledUi(ASK_CHIP_H_UI);
    const gap = theme.scaledUi(4.0);
    const label = "Ask agent";
    const icon_w = theme.scaledUi(16.0);
    const pad_x = theme.scaledUi(10.0);
    const chip_w = pad_x * 2.0 + icon_w + theme.scaledUi(4.0) + text_measure.textWidth(.ui_bold, font, label);
    var y = span.bottom + gap;
    if (y + chip_h > list.y + list.h - gap) y = span.top - chip_h - gap;
    y = std.math.clamp(y, list.y + gap, @max(list.y + list.h - chip_h - gap, list.y + gap));
    const rect: palette.Rect = .{ .x = span.right - chip_w - theme.scaledUi(10.0), .y = y, .w = chip_w, .h = chip_h };
    if (rect.x < span.left) return;
    ask_rect = rect;
    renderCommentChip(state, list, rect, span.left);
    pushHit(rect, .ask_agent);
    const fill = if (pointIn(rect)) theme.raise(theme.accent(), 0.08) else theme.accent();
    queueRounded(state, rect, paletteColor(fill), chip_h * 0.5, list);
    const on_accent = paletteColor(theme.legibleOn(theme.COLOR_WHITE, theme.accent()));
    queueIcon(state, .{ .x = rect.x + pad_x, .y = rect.y, .w = icon_w, .h = chip_h }, NF_COD_HUBOT, on_accent, theme.scaledUi(13.0), list);
    const text_h = font * 1.4;
    state.palette_overlay_batch.roleText(state.allocator, snapRect(.{
        .x = rect.x + pad_x + icon_w + theme.scaledUi(4.0),
        .y = rect.y + (chip_h - text_h) * 0.5,
        .w = chip_w,
        .h = text_h,
    }), label, on_accent, font, .ui_bold, null, list) catch {};
}

/// Secondary (outlined) "Comment" chip just left of the Ask agent chip.
fn renderCommentChip(state: *AppState, list: palette.Rect, ask: palette.Rect, left: f32) void {
    const font = theme.scaledUi(ASK_CHIP_FONT_UI);
    const label = "Comment";
    const icon_w = theme.scaledUi(16.0);
    const pad_x = theme.scaledUi(10.0);
    const chip_w = pad_x * 2.0 + icon_w + theme.scaledUi(4.0) + text_measure.textWidth(.ui_bold, font, label);
    const rect: palette.Rect = .{ .x = ask.x - theme.scaledUi(6.0) - chip_w, .y = ask.y, .w = chip_w, .h = ask.h };
    if (rect.x < left) return;
    pushHit(rect, .comment_selection);
    const hovered = pointIn(rect);
    queueShell(state, rect, paletteColor(if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.08) else theme.COLOR_PANEL_ALT), paletteColor(theme.withAlpha(theme.accent(), 170)), rect.h * 0.5, list);
    const text_color = paletteColor(if (hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.2));
    queueIcon(state, .{ .x = rect.x + pad_x, .y = rect.y, .w = icon_w, .h = rect.h }, NF_COD_COMMENT, text_color, theme.scaledUi(13.0), list);
    const text_h = font * 1.4;
    state.palette_overlay_batch.roleText(state.allocator, snapRect(.{
        .x = rect.x + pad_x + icon_w + theme.scaledUi(4.0),
        .y = rect.y + (rect.h - text_h) * 0.5,
        .w = chip_w,
        .h = text_h,
    }), label, text_color, font, .ui_bold, null, list) catch {};
    if (hovered) tooltip.queue(state, rect, "Comment on these lines in the composer of the chat that made the change");
}

/// Starts a comment on one change block: selects its rows (so the quoted
/// lines stay highlighted) and hands them to the owning chat's composer.
fn commentOnHunk(state: *AppState, hunk: HunkRef) void {
    selection = .{
        .file = hunk.file,
        .layout = hunk.layout,
        .context_lines = hunk.context_lines,
        .anchor = hunk.first,
        .focus = hunk.last,
    };
    dragging = false;
    publishSelection(state);
    if (state.workspace_changes.selection == null) return;
    state.commentOnWorkspaceChangesSelection();
}

/// Opens the shared ask-agent popover for the published diff selection,
/// anchored to the chip (or the list's top-right corner when it is hidden).
fn openAskAgent(state: *AppState) void {
    const current = state.workspace_changes.selection orelse return;
    const lines = current.promptLines() orelse return;
    const abs_path = std.fs.path.join(std.heap.page_allocator, &.{ current.root, current.path }) catch return;
    defer std.heap.page_allocator.free(abs_path);
    const fallback_h = theme.scaledUi(ASK_CHIP_H_UI);
    const anchor = ask_rect orelse palette.Rect{
        .x = list_rect.x + list_rect.w * 0.5,
        .y = list_rect.y,
        .w = list_rect.w * 0.5,
        .h = fallback_h,
    };
    const max_line: usize = std.math.maxInt(u32);
    agent_prompt_popover.open(state, .{
        .anchor = anchor,
        .path = abs_path,
        .first_line = @intCast(@min(lines.first, max_line)),
        .last_line = @intCast(@min(lines.last, max_line)),
        .side = switch (lines.side) {
            .new => .new,
            .old => .old,
        },
        .selection_text = current.text,
    });
}

fn renderScrollbar(state: *AppState, rect: palette.Rect, content_h: f32) void {
    if (content_h <= rect.h or rect.h <= 0.0) return;
    const model = &state.workspace_changes;
    const track_w = theme.scaledUi(4.0);
    const thumb_h = @max(rect.h * rect.h / content_h, theme.scaledUi(24.0));
    const travel = rect.h - thumb_h;
    const ratio = if (max_scroll > 0.0) model.scroll_y / max_scroll else 0.0;
    const thumb = palette.Rect{ .x = rect.x + rect.w - track_w - theme.scaledUi(2.0), .y = rect.y + travel * ratio, .w = track_w, .h = thumb_h };
    queueRounded(state, thumb, paletteColor(theme.withAlpha(if (pointIn(thumb)) theme.COLOR_TEXT_SUBTLE else theme.borderMuted(), if (pointIn(thumb)) 220 else 128)), track_w * 0.5, rect);
}

// ------------------------------------------------------------------
// Input
// ------------------------------------------------------------------

fn hitAt(x: f32, y: f32) ?Hit {
    var index = hit_count;
    while (index > 0) {
        index -= 1;
        const hit = hits[index];
        if (rectContains(hit.rect, x, y)) return hit;
    }
    return null;
}

const RowHit = struct { group: FileRows, row: diff_render.Row };

fn diffRowAt(x: f32, y: f32) ?RowHit {
    if (!rectContains(list_rect, x, y)) return null;
    for (file_rows[0..file_rows_count]) |group| {
        if (!rectContains(group.rect, x, y)) continue;
        for (row_buffer[group.first .. group.first + group.len]) |row| {
            if (y >= row.y and y < row.y + row.h) return .{ .group = group, .row = row };
        }
    }
    return null;
}

/// Nearest drawn row of `file` to `y`, for drags past the visible rows.
fn nearestRowIndex(file: FileRef, layout: diff_render.Layout, y: f32) ?usize {
    for (file_rows[0..file_rows_count]) |group| {
        if (!group.file.eql(file) or group.layout != layout or group.len == 0) continue;
        const rows = row_buffer[group.first .. group.first + group.len];
        if (y < rows[0].y) return rows[0].index;
        for (rows) |row| {
            if (y < row.y + row.h) return row.index;
        }
        return rows[rows.len - 1].index;
    }
    return null;
}

fn fileFor(state: *AppState, ref: FileRef) ?struct { repo: changes.WorkspaceRepo, file: changes.WorkspaceFile } {
    const model = &state.workspace_changes;
    if (ref.serial != model.data_serial) return null;
    const result = model.result() orelse return null;
    if (ref.repo >= result.repos.len) return null;
    const repo = result.repos[ref.repo];
    if (ref.file >= repo.files.len) return null;
    return .{ .repo = repo, .file = repo.files[ref.file] };
}

pub fn handleMouseButton(state: *AppState, x: f32, y: f32, down: bool, clicks: u8) bool {
    _ = clicks;
    mouse = .{ .x = x, .y = y };
    keyboard_active = false;
    if (!down) {
        if (dragging) {
            dragging = false;
            publishSelection(state);
        }
        return true;
    }
    // Chrome hits first: the pinned header and the Ask agent chip sit over
    // diff rows.
    if (hitAt(x, y)) |hit| {
        keyboard_focus = hit.kind;
        activate(state, hit.kind);
        state.markDirty();
        return true;
    }
    if (diffRowAt(x, y)) |hit| {
        switch (hit.row.kind) {
            .context_gap => if (hit.group.full) {
                if (fileFor(state, hit.group.file)) |found| state.expandWorkspaceChangesContext(found.repo.root, found.file.path);
                return true;
            },
            .hunk_header => if (!hit.group.full) {
                // git's hunks: the first expansion fetches the whole file.
                if (fileFor(state, hit.group.file)) |found| state.expandWorkspaceChangesContext(found.repo.root, found.file.path);
                return true;
            },
            else => {},
        }
        selection = .{
            .file = hit.group.file,
            .layout = hit.group.layout,
            .context_lines = hit.group.context_lines,
            .anchor = hit.row.index,
            .focus = hit.row.index,
        };
        dragging = true;
        state.markDirty();
        return true;
    }
    if (selection != null) clearSelection(state);
    return true;
}

fn activate(state: *AppState, kind: HitKind) void {
    switch (kind) {
        .chips_previous => scrollChips(state, -chip_viewport.w * 0.8),
        .chips_next => scrollChips(state, chip_viewport.w * 0.8),
        .refresh, .retry => state.refreshWorkspaceChangesNow(),
        .commit => state.openWorkspaceChangesCommit(),
        .expand_all => state.toggleAllWorkspaceChangesFiles(),
        .layout => |layout| state.setDiffLayoutPreference(if (layout == .split) .split else .stacked),
        .chip => |index| {
            const chips = state.workspace_changes.chips;
            if (index < chips.len) {
                const chip = chips[index];
                state.setWorkspaceChangesFilter(chip.kind, if (chip.kind == .thread) chip.thread_id else null);
            }
        },
        .toggle_file => |ref| if (fileFor(state, ref)) |found| {
            state.toggleWorkspaceChangesFile(found.repo.root, found.file.path);
        },
        .open_file => |ref| if (fileFor(state, ref)) |found| {
            state.openChangedFileInViewer(found.repo.root, found.file.path);
        },
        .ask_agent => openAskAgent(state),
        .comment_selection => state.commentOnWorkspaceChangesSelection(),
        .comment_hunk => |hunk| commentOnHunk(state, hunk),
    }
}

pub fn handleMouseMotion(state: *AppState, x: f32, y: f32) bool {
    const previous = mouse;
    mouse = .{ .x = x, .y = y };
    if (dragging) {
        if (selection) |*current| {
            if (nearestRowIndex(current.file, current.layout, y)) |index| {
                if (index != current.focus) {
                    current.focus = index;
                    state.markDirty();
                }
            }
        }
        // Drag past the edges scrolls.
        if (y < list_rect.y) scrollBy(state, -theme.scaledUi(12.0));
        if (y > list_rect.y + list_rect.h) scrollBy(state, theme.scaledUi(12.0));
        return true;
    }
    const before = if (previous) |point| hoverKey(point.x, point.y) else 0;
    if (hoverKey(x, y) != before) state.markDirty();
    return true;
}

/// Identity of whatever is under the pointer, so motion repaints only when
/// the hover target changes.
fn hoverKey(x: f32, y: f32) u64 {
    var index = hit_count;
    while (index > 0) {
        index -= 1;
        if (rectContains(hits[index].rect, x, y)) return index + 1;
    }
    if (diffRowAt(x, y)) |hit| {
        return 0x1000_0000 | (@as(u64, @backingInt(hit.row.kind)) << 20) | (hit.row.index & 0xFFFFF);
    }
    return 0;
}

pub fn handleWheel(state: *AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (rectContains(chip_viewport, x, y)) {
        scrollChips(state, -wheel_y * theme.scaledUi(WHEEL_STEP_UI));
        return true;
    }
    scrollBy(state, -wheel_y * theme.scaledUi(WHEEL_STEP_UI));
    return true;
}

fn scrollChips(state: *AppState, delta: f32) void {
    chip_scroll_x = std.math.clamp(chip_scroll_x + delta, 0, chip_max_scroll);
    state.markDirty();
}

fn renderKeyboardFocus(state: *AppState, rect: palette.Rect) void {
    if (!keyboard_active or !body_keyboard_focused) return;
    const focused = keyboard_focus orelse return;
    for (focus_stops[0..focus_count]) |stop| {
        if (!std.meta.eql(stop.kind, focused)) continue;
        const clip = switch (stop.kind) {
            .chip => chip_viewport,
            .toggle_file, .open_file, .comment_hunk => list_rect,
            else => rect,
        };
        state.palette_overlay_batch.rectBorderClipped(state.allocator, snapRect(stop.rect), paletteColor(theme.accent()), theme.scaledUi(5), @max(@round(theme.scaledUi(1)), 1), clip) catch {};
        break;
    }
}

fn revealControl(state: *AppState, hit: Hit) void {
    switch (hit.kind) {
        .chip => {
            // Several navigation keys can arrive before the next paint. Hits
            // still use the painted offset, so translate to the current one.
            const x = hit.rect.x + painted_chip_scroll_x - chip_scroll_x;
            if (x < chip_viewport.x) scrollChips(state, x - chip_viewport.x) else if (x + hit.rect.w > chip_viewport.x + chip_viewport.w) scrollChips(state, x + hit.rect.w - chip_viewport.x - chip_viewport.w);
        },
        .toggle_file, .open_file, .comment_hunk => {
            const y = hit.rect.y + painted_list_scroll_y - state.workspace_changes.scroll_y;
            if (y < list_rect.y) scrollBy(state, y - list_rect.y) else if (y + hit.rect.h > list_rect.y + list_rect.h) scrollBy(state, y + hit.rect.h - list_rect.y - list_rect.h);
        },
        else => {},
    }
}

fn handleControlKey(state: *AppState, event: *const palette.event.KeyEvent) bool {
    if (focus_count == 0 or event.mod.primary() or event.mod.alt) return false;
    var current: ?usize = null;
    if (keyboard_focus) |focused| for (focus_stops[0..focus_count], 0..) |stop, index| {
        if (std.meta.eql(stop.kind, focused)) {
            current = index;
            break;
        }
    };
    if (event.key == .tab) {
        const backwards = event.mod.shift;
        var index = if (current) |i| (i + focus_count + (if (backwards) focus_count - 1 else 1)) % focus_count else if (backwards) focus_count - 1 else 0;
        // Filters form one tab stop; arrows traverse the choices within it.
        var seen: usize = 0;
        while (current != null and focus_stops[current.?].kind == .chip and focus_stops[index].kind == .chip and seen < focus_count) : (seen += 1) {
            index = (index + (if (backwards) focus_count - 1 else 1)) % focus_count;
        }
        keyboard_focus = focus_stops[index].kind;
        keyboard_active = true;
        revealControl(state, focus_stops[index]);
    } else if (keyboard_active and current != null) {
        const hit = focus_stops[current.?];
        if (event.key == .escape) {
            keyboard_active = false;
        } else if (event.key == .@"return" or event.key == .kp_enter or event.key == .space) {
            activate(state, hit.kind);
        } else if (hit.kind == .chip and (event.key == .left or event.key == .right or event.key == .home or event.key == .end)) {
            var first = current.?;
            var last = first;
            while (first > 0 and focus_stops[first - 1].kind == .chip) first -= 1;
            while (last + 1 < focus_count and focus_stops[last + 1].kind == .chip) last += 1;
            const index = switch (event.key) {
                .home => first,
                .end => last,
                .left => if (current.? == first) last else current.? - 1,
                else => if (current.? == last) first else current.? + 1,
            };
            keyboard_focus = focus_stops[index].kind;
            revealControl(state, focus_stops[index]);
        } else return false;
    } else return false;
    state.markDirty();
    return true;
}

fn scrollBy(state: *AppState, delta: f32) void {
    const model = &state.workspace_changes;
    const next = std.math.clamp(model.scroll_y + delta, 0.0, max_scroll);
    if (next == model.scroll_y) return;
    model.scroll_y = next;
    state.markDirty();
}

pub fn handleKey(state: *AppState, event: *const palette.event.KeyEvent) bool {
    // The panel routes here only while its body owns keys. Do not wait for
    // another paint after a click before accepting the first Tab in a batch.
    body_keyboard_focused = true;
    if (handleControlKey(state, event)) return true;
    const mods = event.mod;
    const primary = mods.primary();
    switch (event.key) {
        .escape => {
            if (selection == null) return false;
            clearSelection(state);
            return true;
        },
        .@"return", .kp_enter => {
            if (primary or selection == null or state.workspace_changes.selection == null) return false;
            if (mods.shift) state.commentOnWorkspaceChangesSelection() else openAskAgent(state);
            return true;
        },
        .c => {
            if (!primary) return false;
            const current = state.workspace_changes.selection orelse return false;
            _ = state.setClipboardText(current.text);
            return true;
        },
        .r => {
            if (primary or mods.alt) return false;
            state.refreshWorkspaceChangesNow();
            return true;
        },
        .pageup => scrollBy(state, -list_rect.h * 0.9),
        .pagedown => scrollBy(state, list_rect.h * 0.9),
        .up => scrollBy(state, -theme.scaledUi(WHEEL_STEP_UI)),
        .down => scrollBy(state, theme.scaledUi(WHEEL_STEP_UI)),
        .home => scrollBy(state, -state.workspace_changes.scroll_y),
        .end => scrollBy(state, max_scroll),
        else => return false,
    }
    return true;
}

pub fn handleTextInput(state: *AppState, text: []const u8) bool {
    _ = state;
    _ = text;
    return false;
}

pub fn wantsTextInput(state: *AppState) bool {
    _ = state;
    return false;
}

pub fn systemCursorAt(state: *AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    _ = state;
    if (hitAt(x, y) != null) return .pointer;
    if (diffRowAt(x, y)) |hit| {
        return switch (hit.row.kind) {
            .context_gap => if (hit.group.full) .pointer else null,
            .hunk_header => if (!hit.group.full) .pointer else null,
            else => .text,
        };
    }
    return null;
}

fn clearSelection(state: *AppState) void {
    selection = null;
    dragging = false;
    state.workspace_changes.clearSelection();
    state.markDirty();
}

/// Mirrors the drawn line selection into the controller (file, line
/// numbers, text) for the agent prompt popover.
fn publishSelection(state: *AppState) void {
    const current = selection orelse return;
    const found = fileFor(state, current.file) orelse {
        clearSelection(state);
        return;
    };
    const entry = state.workspaceChangesPatch(found.repo.root, found.file.path) orelse return;
    const patch = entry.patchText() orelse return;
    const range = current.range();
    const text = diff_render.selectionText(state, std.heap.page_allocator, patch, current.layout, current.context_lines, range) orelse return;
    defer std.heap.page_allocator.free(text);
    if (text.len == 0) {
        clearSelection(state);
        return;
    }
    // From the whole view, not just the drawn rows: a drag can scroll.
    const lines = diff_render.selectionLines(state, patch, current.layout, current.context_lines, range) orelse diff_render.LineRanges{};
    state.setWorkspaceChangesSelection(found.repo.root, found.file.path, lines.old, lines.new, text);
}

// ------------------------------------------------------------------
// Draw helpers
// ------------------------------------------------------------------

fn pointIn(rect: palette.Rect) bool {
    const point = mouse orelse return false;
    return rectContains(rect, point.x, point.y);
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn stableText(state: *AppState, value: []const u8) []const u8 {
    return state.palette_frame_text_arena.allocator().dupe(u8, value) catch "";
}

fn snapRect(rect: palette.Rect) palette.Rect {
    const x = @round(rect.x);
    const y = @round(rect.y);
    return .{ .x = x, .y = y, .w = @round(rect.x + rect.w) - x, .h = @round(rect.y + rect.h) - y };
}

fn queueRect(state: *AppState, rect: palette.Rect, color: palette.Color, clip: palette.Rect) void {
    state.palette_overlay_batch.rectClipped(state.allocator, snapRect(rect), color, clip) catch {};
}

fn queueRounded(state: *AppState, rect: palette.Rect, color: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, color, radius, clip) catch {};
}

fn queueShell(state: *AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.panelClipped(state.allocator, snapRect(rect), fill, border, radius, @max(@round(theme.scaledUi(1.0)), 1.0), clip) catch {};
}

fn queueLabel(state: *AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    if (value.len == 0 or rect.w <= 0.0) return;
    state.palette_overlay_batch.roleText(state.allocator, snapRect(rect), stableText(state, value), color, font_size, .ui, null, clip) catch {};
}

/// Draws a label at `x` and returns its right edge.
fn queueLabelRun(state: *AppState, x: f32, y: f32, value: []const u8, color: [4]f32, font_size: f32, clip: palette.Rect) f32 {
    const width = text_measure.textWidth(.ui, font_size, value);
    queueLabel(state, .{ .x = x, .y = y, .w = width, .h = font_size * 1.4 }, value, paletteColor(color), font_size, clip);
    return x + width;
}

fn queueCenteredLabel(state: *AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    const label_w = @min(text_measure.textWidth(.ui, font_size, value), rect.w);
    const label_h = font_size * 1.4;
    queueLabel(state, .{
        .x = rect.x + (rect.w - label_w) * 0.5,
        .y = rect.y + (rect.h - label_h) * 0.5,
        .w = label_w,
        .h = label_h,
    }, value, color, font_size, clip);
}

fn queueIcon(state: *AppState, rect: palette.Rect, glyph: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    const glyph_w = text_measure.textWidth(.icon, font_size, glyph);
    const glyph_h = font_size * 1.3;
    state.palette_overlay_batch.roleText(state.allocator, snapRect(.{
        .x = rect.x + (rect.w - glyph_w) * 0.5,
        .y = rect.y + (rect.h - glyph_h) * 0.5,
        .w = @max(glyph_w, 1.0),
        .h = glyph_h,
    }), stableText(state, glyph), color, font_size, .icon, null, clip) catch {};
}

/// `value` cut at the end with "…" to fit `max_w` (frame arena).
fn elideEnd(state: *AppState, value: []const u8, font_size: f32, max_w: f32) []const u8 {
    if (max_w <= 0.0) return "";
    if (text_measure.textWidth(.ui, font_size, value) <= max_w) return value;
    const ellipsis = "…";
    var end = value.len;
    while (end > 0) {
        end -= 1;
        while (end > 0 and (value[end] & 0xC0) == 0x80) end -= 1;
        const candidate = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s}{s}", .{ value[0..end], ellipsis }) catch return "";
        if (text_measure.textWidth(.ui, font_size, candidate) <= max_w) return candidate;
    }
    return ellipsis;
}

/// Keep the filename intact before spending any width on directories. In very
/// narrow columns keep its extension and a Unicode-safe stem prefix visible.
fn elideFilename(allocator: std.mem.Allocator, name: []const u8, font_size: f32, max_w: f32) []const u8 {
    if (max_w <= 0) return "";
    if (text_measure.textWidth(.ui, font_size, name) <= max_w) return name;
    const extension = std.fs.path.extension(name);
    var end = name.len - extension.len;
    while (true) {
        const shown = std.fmt.allocPrint(allocator, "{s}…{s}", .{ name[0..end], extension }) catch return "";
        if (text_measure.textWidth(.ui, font_size, shown) <= max_w) return shown;
        if (end == 0) break;
        end -= 1;
        while (end > 0 and (name[end] & 0xC0) == 0x80) end -= 1;
    }
    return if (text_measure.textWidth(.ui, font_size, "…") <= max_w) "…" else "";
}

/// Hide only whole directory segments, with one ellipsis and separator.
fn elideDirectory(allocator: std.mem.Allocator, value: []const u8, font_size: f32, max_w: f32) []const u8 {
    if (max_w <= 0.0) return "";
    if (text_measure.textWidth(.ui, font_size, value) <= max_w) return value;
    const prefix = "…/";
    if (text_measure.textWidth(.ui, font_size, prefix) > max_w) return "";
    for (value, 0..) |byte, index| {
        if (byte != '/' or index + 1 == value.len) continue;
        const candidate = std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, value[index + 1 ..] }) catch return "";
        if (text_measure.textWidth(.ui, font_size, candidate) <= max_w) return candidate;
    }
    return prefix;
}

test "changes paths elide whole directory segments and preserve unicode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const font: f32 = 13;
    const path = "packages/desktop/src/ui/";
    const filename = "chat_panel.zig";
    const filename_w = text_measure.textWidth(.ui, font, filename);
    const directory_w = text_measure.textWidth(.ui, font, "…/ui/");
    try std.testing.expectEqualStrings(filename, elideFilename(allocator, filename, font, filename_w));
    try std.testing.expectEqualStrings("…/ui/", elideDirectory(allocator, path, font, directory_w + 0.1));
    const narrow_name = elideFilename(allocator, "日本語の長いファイル名.zig", font, filename_w);
    try std.testing.expect(std.unicode.utf8ValidateSlice(narrow_name));
    try std.testing.expect(std.mem.endsWith(u8, narrow_name, ".zig"));
    try std.testing.expect(text_measure.textWidth(.ui, font, narrow_name) <= filename_w);
    try std.testing.expectEqualStrings("", elideFilename(allocator, filename, font, 0));
    try std.testing.expectEqualStrings(path, elideDirectory(allocator, path, font, text_measure.textWidth(.ui, font, path)));
    const suffix = "…/src/ui/";
    try std.testing.expectEqualStrings(suffix, elideDirectory(allocator, path, font, text_measure.textWidth(.ui, font, suffix) + 0.1));
    const unicode_suffix = "…/日本語/";
    try std.testing.expectEqualStrings(unicode_suffix, elideDirectory(allocator, "packages/日本語/", font, text_measure.textWidth(.ui, font, unicode_suffix) + 0.1));
    const prefix_w = text_measure.textWidth(.ui, font, "…/");
    try std.testing.expectEqualStrings("…/", elideDirectory(allocator, path, font, prefix_w));
    try std.testing.expectEqualStrings("", elideDirectory(allocator, path, font, prefix_w - 1));
    try std.testing.expectEqualStrings("", elideDirectory(allocator, path, font, 0));
}

test "changes filters scroll one row reveal keyboard focus and clamp after shrinking" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.workspace_changes.chips = &.{};
        state.lifecycle.clearDirty();
        state.deinit();
        resetHitCache();
        chip_scroll_x = 0;
        chip_max_scroll = 0;
        keyboard_focus = null;
        keyboard_active = false;
        body_keyboard_focused = false;
    }
    var chips = [_]changes.Chip{
        .{ .kind = .all, .files = 23 },
        .{ .kind = .thread, .thread_id = "a", .title = "A long conversation about the UI", .files = 21 },
        .{ .kind = .thread, .thread_id = "b", .title = "Another long conversation", .files = 2 },
    };
    state.workspace_changes.chips = &chips;
    mouse = null;
    chip_generation = state.workspace_changes.generation;
    chip_scroll_x = 9000;
    chip_max_scroll = 9000;
    const rect: palette.Rect = .{ .x = 400, .y = 30, .w = 320, .h = 600 };
    resetHitCache();
    const bottom = renderChips(&state, rect, 90, rect);
    try std.testing.expectApproxEqAbs(@as(f32, 90) + theme.scaledUi(4 + CHIP_H_UI + 2), bottom, 0.01);
    try std.testing.expect(chip_max_scroll > 0);
    try std.testing.expect(chip_scroll_x <= chip_max_scroll);
    // Every filter retains one y coordinate; only horizontal clipping varies.
    var chip_y: ?f32 = null;
    for (focus_stops[0..focus_count]) |stop| {
        if (stop.kind != .chip) continue;
        if (chip_y) |y| try std.testing.expectEqual(y, stop.rect.y) else chip_y = stop.rect.y;
    }
    body_keyboard_focused = true;
    try std.testing.expect(handleControlKey(&state, &.{ .key = .tab }));
    try std.testing.expect(keyboard_focus.? == .chips_previous);
    const before_scroll = chip_scroll_x;
    try std.testing.expect(handleControlKey(&state, &.{ .key = .@"return" }));
    try std.testing.expect(chip_scroll_x < before_scroll);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(@as(u32, 0), keyboard_focus.?.chip);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .tab, .mod = .{ .shift = true } }));
    try std.testing.expect(keyboard_focus.? == .chips_previous);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(@as(u32, 0), keyboard_focus.?.chip);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .end }));
    try std.testing.expectEqual(@as(u32, 2), keyboard_focus.?.chip);
    try std.testing.expect(chip_scroll_x > 0);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .home }));
    try std.testing.expectEqual(@as(f32, 0), chip_scroll_x);
    try std.testing.expect(handleControlKey(&state, &.{ .key = .end }));
    try std.testing.expect(chip_scroll_x > 0);
    try std.testing.expect(!handleControlKey(&state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(!handleControlKey(&state, &.{ .key = .tab, .mod = .{ .ctrl = true } }));
    // Data shrinking is clamped before painting, not one frame afterwards.
    state.workspace_changes.chips = chips[0..2];
    chips[1].title = "One";
    resetHitCache();
    _ = renderChips(&state, rect, 90, rect);
    try std.testing.expectEqual(@as(f32, 0), chip_max_scroll);
    try std.testing.expectEqual(@as(f32, 0), chip_scroll_x);
    for (hits[0..hit_count]) |hit| {
        if (hit.kind != .chip) continue;
        try std.testing.expect(hit.rect.x >= chip_viewport.x);
        try std.testing.expect(hit.rect.x + hit.rect.w <= chip_viewport.x + chip_viewport.w);
    }
    // The first Tab after a pointer focus change need not wait for a paint.
    body_keyboard_focused = false;
    keyboard_focus = null;
    keyboard_active = false;
    try std.testing.expect(handleKey(&state, &.{ .key = .tab }));
    try std.testing.expect(keyboard_active);
}

test "changes layout toggle matches the padded diff list split threshold" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{ .diff_layout_preference = .split }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
        resetHitCache();
    }

    const files = [_]changes.WorkspaceFile{.{
        .path = "src/main.zig",
        .status = "modified",
        .ownership = "unassigned",
        .additions = 3,
        .deletions = 1,
        .binary = false,
    }};
    const repos = [_]changes.WorkspaceRepo{.{
        .root = "/tmp",
        .name = "repo",
        .branch = "main",
        .files = &files,
        .too_many_files = false,
    }};
    const result: changes.WorkspaceResult = .{ .workspace_id = "ws-1", .repos = &repos };

    // Inside the 2*pad band: panel is >= SPLIT_MIN_WIDTH_UI, but the padded diff area is stacked.
    const narrow_w = theme.scaledUi(diff_render.SPLIT_MIN_WIDTH_UI + PAD_UI);
    const narrow_rect: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = narrow_w, .h = 400.0 };
    try std.testing.expect(diff_render.canSplit(narrow_w));
    try std.testing.expect(!diff_render.canSplit(diffAreaWidth(narrow_w)));
    try std.testing.expectEqual(diff_render.Layout.stacked, diff_render.layoutForWidth(&state, diffAreaWidth(narrow_w)));

    resetHitCache();
    _ = renderStatsRow(&state, narrow_rect, 30.0, result, narrow_rect);
    for (hits[0..hit_count]) |hit| {
        try std.testing.expect(hit.kind != .layout);
    }

    // Wide enough after subtracting 2*pad: toggle appears and diffs split.
    const wide_w = theme.scaledUi(diff_render.SPLIT_MIN_WIDTH_UI + PAD_UI * 2.0 + 10.0);
    const wide_rect: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = wide_w, .h = 400.0 };
    try std.testing.expect(diff_render.canSplit(diffAreaWidth(wide_w)));
    try std.testing.expectEqual(diff_render.Layout.split, diff_render.layoutForWidth(&state, diffAreaWidth(wide_w)));

    resetHitCache();
    _ = renderStatsRow(&state, wide_rect, 30.0, result, wide_rect);
    var layout_hits: usize = 0;
    for (hits[0..hit_count]) |hit| {
        if (hit.kind == .layout) layout_hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), layout_hits);
}

test "sticky file header updates focus rects in place without duplicate stops" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
        resetHitCache();
        max_scroll = 0.0;
    }

    const files = [_]changes.WorkspaceFile{
        .{
            .path = "src/a.zig",
            .status = "modified",
            .ownership = "unassigned",
            .binary = true,
        },
        .{
            .path = "src/b.zig",
            .status = "modified",
            .ownership = "unassigned",
            .binary = false,
        },
    };
    const repos = [_]changes.WorkspaceRepo{.{
        .root = "/tmp",
        .name = "repo",
        .branch = "main",
        .files = &files,
        .too_many_files = false,
    }};
    const result: changes.WorkspaceResult = .{ .workspace_id = "ws-1", .repos = &repos };

    changes.toggleWorkspaceChangesFile(&state, "/tmp", "src/a.zig");
    list_rect = .{ .x = 0.0, .y = 100.0, .w = 400.0, .h = 60.0 };
    max_scroll = 100.0;
    state.workspace_changes.scroll_y = 32.0;

    resetHitCache();
    renderList(&state, list_rect, result, theme.scaledUi(PAD_UI));

    const ref0: FileRef = .{ .repo = 0, .file = 0, .serial = state.workspace_changes.data_serial };
    var toggle0_count: usize = 0;
    var open0_count: usize = 0;
    for (focus_stops[0..focus_count]) |stop| {
        if (std.meta.eql(stop.kind, HitKind{ .toggle_file = ref0 })) {
            toggle0_count += 1;
            try std.testing.expectEqual(list_rect.y, stop.rect.y);
        } else if (std.meta.eql(stop.kind, HitKind{ .open_file = ref0 })) {
            open0_count += 1;
            try std.testing.expect(stop.rect.y >= list_rect.y);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), toggle0_count);
    try std.testing.expectEqual(@as(usize, 1), open0_count);
    try std.testing.expectEqual(@as(usize, 4), focus_count);
}
