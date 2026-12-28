//! File viewer and editor workspace pane (`WorkspacePaneRef.file`). Files
//! open read-only; text and markdown panes offer Edit (pencil, or E while the
//! pane is focused), which edits the file in place: caret, selection, undo,
//! Ctrl+S saves through the daemon, Escape or Done leaves edit mode. Unsaved
//! edits show a dot by the name, ask Save / Don't save / Cancel before the
//! pane, its tabspace or edit mode closes, and survive restarts as drafts
//! (`state/file_viewer_controller.zig`). The explicit external editors stay:
//! "Edit in Neovim" (terminal icon, Shift+E) and "Open externally".
//!
//! Content comes from `state/file_viewer_controller.zig` (daemon reads on
//! worker threads). By content kind the body is:
//! - text: monospace lines with a line-number gutter and syntax colours,
//!   scrolled both ways, never wrapped; a notice when the daemon truncated;
//! - markdown: rendered with `chat_markdown` into a cached batch;
//! - image: the decoded texture, fitted without upscaling;
//! - binary / external (PDF, Office, SVG) / too large / errors: a placeholder
//!   with "Open externally".
//!
//! Line selection: press or drag on line numbers (Shift extends, Shift+Up/Down
//! from the keyboard); Ctrl+C copies the selected source lines, Ctrl+A selects
//! all, Escape clears. An "Ask agent" chip beside the selection (or Enter)
//! opens `agent_prompt_popover` for those lines.
//!
//! Files opened from the side panel dock there instead: `side_panel.zig`
//! draws them with `renderDockedPane` (no close X; the panel tab has one) and
//! routes their input here, keys through `handlePaneKeyDown`.
//!
//! Hook contract with `main.zig` (pointer input arrives through
//! `workspace_panes.zig`, which owns pane geometry and calls `beginFrame`,
//! `renderPane`, `handleMouseDown/Up/Motion`, `handleWheel`, `systemCursorAt`):
//! - `handleKeyDown` runs for every key-down before pane-level bindings and
//!   app shortcuts. It consumes keys only while a file pane is focused;
//!   return false lets the app see them.
//! - `handleTextInput` / `wantsTextInput` forward to the ask-agent popover,
//!   as do the key and pointer handlers while it is open: a fallback until
//!   (and harmless after) `main.zig` routes the popover directly.

const std = @import("std");
const host = @import("host.zig");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const workspace_strip = @import("workspace_strip.zig");
const file_icons = @import("file_icons.zig");
const chat_markdown = @import("chat_markdown.zig");
const zig_dif = @import("zig_dif");
const platform_runtime = @import("platform_runtime");
const viewer = @import("../state/file_viewer_controller.zig");
const side_panel = @import("side_panel.zig");
const tooltip = @import("tooltip.zig");
const agent_prompt_popover = @import("agent_prompt_popover.zig");
const text_edit = @import("text_edit.zig");
const file_editor = viewer.file_editor;

const Document = viewer.Document;
const WorkspacePaneId = runtime.WorkspacePaneId;

// Geometry tokens (CSS px, scaled with `theme.scaledUi`).
const HEADER_HEIGHT_CSS: f32 = theme.ui.HEADER_H;
/// Shared with workspace_panes' chrome: zoom sits one slot left of the close X.
const CONTROL_SIZE_CSS: f32 = theme.ui.CONTROL_MD;
const CONTROL_GAP_CSS: f32 = 6.0;
const RIGHT_MARGIN_CSS: f32 = 10.0;
const HEADER_PAD_CSS: f32 = theme.ui.SPACE_MD;
const HEADER_FONT_CSS: f32 = theme.ui.FONT_BODY;
const HEADER_ICON_CSS: f32 = 14.0;
const CODE_FONT_CSS: f32 = theme.ui.FONT_BODY;
const CODE_LINE_CSS: f32 = 20.0;
const CODE_PAD_Y_CSS: f32 = 6.0;
const GUTTER_PAD_CSS: f32 = 10.0;
const CODE_GAP_CSS: f32 = theme.ui.SPACE_MD;
const NOTICE_HEIGHT_CSS: f32 = theme.ui.CONTROL_MD;
const MARKDOWN_FONT_CSS: f32 = 15.0;
const MARKDOWN_PAD_CSS: f32 = theme.ui.SPACE_XL;
const MARKDOWN_MAX_WIDTH_CSS: f32 = 880.0;
const IMAGE_PAD_CSS: f32 = theme.ui.SPACE_LG;
const WHEEL_LINES: f32 = 3.0;
const BUTTON_HEIGHT_CSS: f32 = theme.ui.CONTROL_MD;

// Codicons from the bundled Nerd Font (icon role).
const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_REFRESH = "\u{EB37}";
const NF_COD_LINK_EXTERNAL = "\u{EB14}";
const NF_COD_HUBOT = "\u{EB08}";
const NF_COD_EDIT = "\u{EA73}";
const NF_COD_TERMINAL = "\u{EA85}";
/// Prompt / conflict banner above the editor.
const BANNER_HEIGHT_CSS: f32 = 40.0;
const BANNER_FONT_CSS: f32 = 13.0;
const TEXT_BUTTON_FONT_CSS: f32 = 12.5;
const TEXT_BUTTON_PAD_CSS: f32 = 12.0;
const TEXT_BUTTON_H_CSS: f32 = 26.0;
/// Caret stroke width (whole pixels after scaling).
const CARET_W_CSS: f32 = 2.0;
/// Highlighting is skipped while editing files larger than this, so typing
/// stays responsive.
const EDIT_HIGHLIGHT_MAX_BYTES: usize = 512 * 1024;
/// Clicks closer together than this count as double/triple clicks.
const MULTI_CLICK_MS: i64 = 450;
const ASK_CHIP_H_CSS: f32 = 26.0;
const ASK_CHIP_FONT_CSS: f32 = 12.5;

const Action = enum {
    close,
    reload,
    open_external,
    retry,
    ask_agent,
    /// Explicit external editor: Neovim in a terminal pane.
    edit_neovim,
    /// Inline editing in this pane.
    edit_inline,
    save,
    done,
    prompt_save,
    prompt_discard,
    prompt_cancel,
    prompt_overwrite,
    prompt_reload,
};

const ButtonHit = struct {
    action: Action,
    rect: palette.Rect,
};

/// Per-frame geometry of one drawn file pane, for input routing.
const PaneGeometry = struct {
    pane_id: WorkspacePaneId,
    rect: palette.Rect,
    body: palette.Rect,
    /// Text documents only (zero rect otherwise).
    gutter: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// Rendered markdown layout metrics for native character-range selection.
    is_markdown: bool = false,
    md_origin_x: f32 = 0.0,
    md_origin_y: f32 = 0.0,
    md_width: f32 = 0.0,
    line_top: f32 = 0.0,
    line_h: f32 = 1.0,
    line_count: usize = 0,
    max_scroll_y: f32 = 0.0,
    max_scroll_x: f32 = 0.0,
    char_w: f32 = 1.0,
    buttons: [12]ButtonHit = undefined,
    /// Inline editor geometry (drawable px).
    editing: bool = false,
    code_x: f32 = 0.0,
    font: f32 = 0.0,
    /// "Ask agent" chip next to the line selection, when drawn.
    ask_rect: ?palette.Rect = null,
    /// Drawn in the side panel: the panel's tab owns close and pop-out.
    docked: bool = false,
    button_count: usize = 0,

    fn addButton(self: *PaneGeometry, action: Action, rect: palette.Rect) void {
        if (self.button_count >= self.buttons.len) return;
        self.buttons[self.button_count] = .{ .action = action, .rect = rect };
        self.button_count += 1;
    }

    fn buttonAt(self: *const PaneGeometry, x: f32, y: f32) ?Action {
        for (self.buttons[0..self.button_count]) |hit| {
            if (contains(hit.rect, x, y)) return hit.action;
        }
        return null;
    }

    /// Line under `y`, clamped to the document.
    fn lineAt(self: *const PaneGeometry, y: f32) ?u32 {
        if (self.line_count == 0) return null;
        const offset = (y - self.line_top) / self.line_h;
        const clamped = std.math.clamp(@floor(offset), 0.0, @as(f32, @floatFromInt(self.line_count - 1)));
        return @intFromFloat(clamped);
    }
};

const DragState = struct { pane_id: WorkspacePaneId };
const MarkdownSelection = struct {
    pane_id: WorkspacePaneId,
    range: chat_markdown.SelectionRange,
    dragging: bool = false,

    fn isCollapsed(self: MarkdownSelection) bool {
        return self.range.anchor.line_index == self.range.focus.line_index and
            self.range.anchor.column == self.range.focus.column;
    }
};
const HoverState = struct { pane_id: WorkspacePaneId, action: Action };

var geometries: [8]PaneGeometry = undefined;
var geometry_count: usize = 0;
var drag: ?DragState = null;
var md_selection: ?MarkdownSelection = null;
var hovered_button: ?HoverState = null;
/// Caret drag in an editing pane.
var edit_drag: ?WorkspacePaneId = null;
/// Multi-click tracking for the editor (word / line selection).
var last_click: struct { pane_id: WorkspacePaneId = 0, ms: i64 = 0, x: f32 = 0, y: f32 = 0, count: u8 = 0 } = .{};
/// The E that started editing must not also be typed into the buffer.
var swallow_text_once: bool = false;
/// Keyboard focus among the banner buttons (index into the drawn ones),
/// shown as a ring after keyboard input.
var banner_focus: usize = 0;
var banner_focus_visible: bool = false;

/// Called by `workspace_panes` before it draws panes for a frame.
pub fn beginFrame() void {
    geometry_count = 0;
}

pub fn headerHeight() f32 {
    return theme.scaledUi(HEADER_HEIGHT_CSS);
}

fn geometryFor(pane_id: WorkspacePaneId) ?*PaneGeometry {
    for (geometries[0..geometry_count]) |*geometry| {
        if (geometry.pane_id == pane_id) return geometry;
    }
    return null;
}

fn geometryAt(x: f32, y: f32) ?*PaneGeometry {
    var index = geometry_count;
    while (index > 0) {
        index -= 1;
        if (contains(geometries[index].rect, x, y)) return &geometries[index];
    }
    return null;
}

// ------------------------------------------------------------------
// Rendering
// ------------------------------------------------------------------

pub fn renderPane(state: *runtime.AppState, pane_id: WorkspacePaneId, rect: palette.Rect, viewport_clip: ?palette.Rect) void {
    renderPaneChrome(state, pane_id, rect, viewport_clip, false);
}

/// A docked file pane in the side panel body. Its header has no close X
/// (the panel tab has one); input arrives through `side_panel.zig`.
pub fn renderDockedPane(state: *runtime.AppState, pane_id: WorkspacePaneId, rect: palette.Rect) void {
    renderPaneChrome(state, pane_id, rect, null, true);
}

fn renderPaneChrome(state: *runtime.AppState, pane_id: WorkspacePaneId, rect: palette.Rect, viewport_clip: ?palette.Rect, docked: bool) void {
    // File tab: header (icon, name, path, actions) above a kind-specific body.
    const pane_clip = if (viewport_clip) |clip| intersect(rect, clip) else rect;
    if (pane_clip.w <= 0.0 or pane_clip.h <= 0.0) return;
    const doc = state.fileViewerDocument(pane_id) orelse return;
    viewer.noteDocumentRendered(state, doc, platform_runtime.unixTimestampMs());

    if (geometry_count >= geometries.len) return;
    const geometry = &geometries[geometry_count];
    geometry_count += 1;
    const header_h = headerHeight();
    geometry.* = .{
        .pane_id = pane_id,
        .rect = rect,
        .body = .{ .x = rect.x, .y = rect.y + header_h, .w = rect.w, .h = @max(rect.h - header_h, 0.0) },
        .docked = docked,
    };

    queueRect(state, rect, theme.md.code_bg, pane_clip);
    renderHeader(state, doc, geometry, pane_clip);
    const body_clip = intersect(geometry.body, pane_clip);
    if (body_clip.w <= 0.0 or body_clip.h <= 0.0) return;

    if (doc.edit) |buffer| {
        renderEditor(state, doc, buffer, geometry, body_clip);
        return;
    }

    if (!doc.has_content) {
        switch (doc.status) {
            .waiting_roots, .loading => renderCenteredNote(state, geometry.body, "Loading…", body_clip),
            .failed => renderPlaceholder(state, doc, geometry, doc.message, true, body_clip),
            .ready => {},
        }
        return;
    }
    switch (doc.loaded.kind) {
        .text => if (doc.loaded.model.lines.len == 0)
            renderPlaceholder(state, doc, geometry, "This file is empty.", false, body_clip)
        else
            renderText(state, doc, geometry, body_clip),
        .markdown => renderMarkdown(state, doc, geometry, body_clip),
        .image => if (doc.texture) |texture|
            renderImage(state, texture, geometry.body, body_clip)
        else
            renderPlaceholder(state, doc, geometry, doc.loaded.image_error orelse "This image cannot be previewed.", false, body_clip),
        .binary => renderPlaceholder(state, doc, geometry, "This looks like a binary file, so it is not shown here.", false, body_clip),
        .external => renderPlaceholder(state, doc, geometry, "This file type is not previewed here.", false, body_clip),
        .too_large => renderPlaceholder(state, doc, geometry, "This file is too large to preview.", false, body_clip),
    }
}

fn renderHeader(state: *runtime.AppState, doc: *Document, geometry: *PaneGeometry, clip: palette.Rect) void {
    const rect = geometry.rect;
    const header: palette.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = headerHeight() };
    queueRect(state, header, theme.COLOR_PANEL_ALT, clip);
    queueRect(state, .{ .x = header.x, .y = header.y + header.h - 1.0, .w = header.w, .h = 1.0 }, theme.borderMuted(), clip);

    // Right edge: close X in the far slot; workspace_panes draws zoom one slot
    // left of it; open-externally, reload and (text only) edit sit left of
    // zoom. Docked panes have neither close nor zoom, so open-externally takes
    // the far slot.
    const control = theme.scaledUi(CONTROL_SIZE_CSS);
    const gap = theme.scaledUi(CONTROL_GAP_CSS);
    const control_y = header.y + (header.h - control) * 0.5;
    const far_x = header.x + header.w - theme.scaledUi(RIGHT_MARGIN_CSS) - control;
    const open_x = if (geometry.docked) far_x else blk: {
        const close_rect: palette.Rect = .{ .x = far_x, .y = control_y, .w = control, .h = control };
        renderIconButton(state, geometry, .close, close_rect, NF_COD_CLOSE, clip);
        // A lone pane has no zoom control, so its slot collapses.
        if (!state.canToggleCurrentProjectWorkspacePaneMaximized(geometry.pane_id)) break :blk close_rect.x - gap - control;
        const zoom_x = close_rect.x - gap - control;
        break :blk zoom_x - gap - control;
    };
    const open_rect: palette.Rect = .{ .x = open_x, .y = control_y, .w = control, .h = control };
    // A skill is only what its host says it is: there is no file to hand on.
    if (!doc.isSkill()) renderIconButton(state, geometry, .open_external, open_rect, NF_COD_LINK_EXTERNAL, clip);
    const reload_rect: palette.Rect = .{ .x = if (doc.isSkill()) open_rect.x else open_rect.x - gap - control, .y = control_y, .w = control, .h = control };
    renderIconButton(state, geometry, .reload, reload_rect, NF_COD_REFRESH, clip);
    var leftmost = reload_rect.x;
    if (viewer.fileViewerEditable(doc)) {
        const nvim_rect: palette.Rect = .{ .x = leftmost - gap - control, .y = control_y, .w = control, .h = control };
        renderIconButton(state, geometry, .edit_neovim, nvim_rect, NF_COD_TERMINAL, clip);
        leftmost = nvim_rect.x;
    }
    if (doc.edit) |buffer| {
        // Editing: Save (accent while there is something to save), then Done.
        const label_font = theme.scaledUi(TEXT_BUTTON_FONT_CSS);
        const button_h = theme.scaledUi(TEXT_BUTTON_H_CSS);
        const button_y = header.y + (header.h - button_h) * 0.5;
        const pad_x = theme.scaledUi(TEXT_BUTTON_PAD_CSS);
        const save_label = if (buffer.save_state == .saving) "Saving…" else "Save";
        const save_w = text_measure.textWidth(.ui_bold, label_font, save_label) + pad_x * 2.0;
        const save_rect: palette.Rect = .{ .x = leftmost - gap - save_w, .y = button_y, .w = save_w, .h = button_h };
        renderHeaderTextButton(state, geometry, .save, save_rect, save_label, buffer.dirty and buffer.save_state != .saving, clip);
        const done_w = text_measure.textWidth(.ui_bold, label_font, "Done") + pad_x * 2.0;
        const done_rect: palette.Rect = .{ .x = save_rect.x - gap - done_w, .y = button_y, .w = done_w, .h = button_h };
        renderHeaderTextButton(state, geometry, .done, done_rect, "Done", false, clip);
        leftmost = done_rect.x;
    } else if (!geometry.docked and viewer.fileViewerCanEditInline(doc)) {
        const edit_rect: palette.Rect = .{ .x = leftmost - gap - control, .y = control_y, .w = control, .h = control };
        renderIconButton(state, geometry, .edit_inline, edit_rect, NF_COD_EDIT, clip);
        leftmost = edit_rect.x;
    }

    // Left: file-type glyph, name, then the root-relative folder and meta.
    const pad = theme.scaledUi(HEADER_PAD_CSS);
    const icon_size = theme.scaledUi(HEADER_ICON_CSS);
    const font = theme.scaledUi(HEADER_FONT_CSS);
    const text_clip = intersect(clip, .{ .x = header.x, .y = header.y, .w = @max(leftmost - gap - header.x, 0.0), .h = header.h });
    const name = doc.name();
    const icon = file_icons.forFile(if (doc.isSkill()) "SKILL.md" else name);
    const icon_w = text_measure.textWidth(.icon, icon_size, icon.glyph);
    var x = header.x + pad;
    queueRoleText(state, .{ .x = x, .y = header.y + (header.h - icon_size * 1.3) * 0.5, .w = icon_w, .h = icon_size * 1.3 }, icon.glyph, theme.legibleOn(icon.color, theme.COLOR_PANEL_ALT), icon_size, .icon, text_clip);
    x += icon_w + theme.scaledUi(8.0);
    const text_h = font * 1.4;
    const text_y = header.y + (header.h - text_h) * 0.5;
    const text_right = text_clip.x + text_clip.w;
    const arena = state.palette_frame_text_arena.allocator();
    var name_buf: [256]u8 = undefined;
    const shown_name = workspace_strip.ellipsize(&name_buf, name, @max(text_right - x, 0.0), font, .ui_bold);
    const name_w = text_measure.textWidth(.ui_bold, font, shown_name);
    queueRoleText(state, .{ .x = x, .y = text_y, .w = name_w, .h = text_h }, shown_name, theme.COLOR_WHITE, font, .ui_bold, text_clip);
    x += name_w + theme.scaledUi(10.0);
    if (viewer.fileViewerHasUnsavedEdits(doc)) {
        // Unsaved-edits dot beside the name.
        const dot = @round(theme.scaledUi(7.0));
        queueRounded(state, .{ .x = x - theme.scaledUi(3.0), .y = @round(header.y + (header.h - dot) * 0.5), .w = dot, .h = dot }, theme.COLOR_WHITE, dot * 0.5, text_clip);
        x += dot + theme.scaledUi(8.0);
    }

    const display: []const u8 = doc.displayPath(arena) catch doc.path;
    const directory = std.fs.path.dirname(display) orelse "";
    const meta: []const u8 = headerMeta(arena, doc) catch "";
    // While editing, the save state and caret position matter more than the
    // folder, so they lead and the folder is what gets elided.
    const detail: []const u8 = if (directory.len > 0 and meta.len > 0)
        (if (doc.edit != null)
            std.fmt.allocPrint(arena, "{s}  ·  {s}", .{ meta, directory })
        else
            std.fmt.allocPrint(arena, "{s}  ·  {s}", .{ directory, meta })) catch directory
    else if (directory.len > 0) directory else meta;
    const detail_max = text_right - x;
    if (detail.len > 0 and detail_max > font * 2.0) {
        var detail_buf: [1024]u8 = undefined;
        const shown = workspace_strip.ellipsize(&detail_buf, detail, detail_max, font, .ui);
        const detail_w = text_measure.textWidth(.ui, font, shown);
        queueRoleText(state, .{ .x = x, .y = text_y, .w = detail_w, .h = text_h }, shown, theme.COLOR_TEXT_SUBTLE, font, .ui, text_clip);
    }
}

fn headerMeta(arena: std.mem.Allocator, doc: *const Document) ![]const u8 {
    if (doc.edit) |buffer| {
        const value = buffer.text();
        const cursor = @min(buffer.field.cursor, value.len);
        const line_start = text_edit.lineStart(value, cursor);
        const column = (std.unicode.utf8CountCodepoints(value[line_start..cursor]) catch cursor - line_start) + 1;
        const state_label: []const u8 = switch (buffer.save_state) {
            .saving => "saving…",
            .failed, .conflict => "not saved",
            .idle => if (buffer.dirty) "unsaved" else "editing",
        };
        return try std.fmt.allocPrint(arena, "{s}  ·  Ln {d}, Col {d}", .{ state_label, buffer.lineOf(cursor) + 1, column });
    }
    if (!doc.has_content) return if (doc.loading) "loading…" else "";
    var size_buf: [32]u8 = undefined;
    const size = formatSize(&size_buf, doc.loaded.size);
    return switch (doc.loaded.kind) {
        .text => try std.fmt.allocPrint(arena, "{d} lines  ·  {s}{s}", .{ doc.loaded.model.lines.len, size, if (doc.loaded.truncated) " (truncated)" else "" }),
        .image => if (doc.texture) |texture|
            try std.fmt.allocPrint(arena, "{d}×{d}  ·  {s}", .{ texture.width, texture.height, size })
        else
            try arena.dupe(u8, size),
        else => try arena.dupe(u8, size),
    };
}

fn actionTooltip(action: Action) []const u8 {
    return switch (action) {
        .close => "Close file",
        .reload, .retry => "Reload file",
        .open_external => "Open externally",
        .edit_neovim => "Edit in Neovim (Shift+E)",
        .edit_inline => "Edit here (E)",
        .save => "Save (Ctrl+S)",
        .done => "Stop editing (Esc)",
        .ask_agent => "Ask agent about selection",
        .prompt_save, .prompt_discard, .prompt_cancel, .prompt_overwrite, .prompt_reload => "",
    };
}

fn renderIconButton(state: *runtime.AppState, geometry: *PaneGeometry, action: Action, rect: palette.Rect, glyph: []const u8, clip: palette.Rect) void {
    geometry.addButton(action, rect);
    const hovered = isHovered(geometry.pane_id, action);
    if (hovered) queueRounded(state, rect, theme.withAlpha(theme.COLOR_WHITE, 26), theme.scaledUi(6.0), clip);
    const size = theme.scaledUi(15.0);
    const glyph_w = text_measure.textWidth(.icon, size, glyph);
    const fill = if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    queueRoleText(state, .{ .x = rect.x + (rect.w - glyph_w) * 0.5, .y = rect.y + (rect.h - size * 1.3) * 0.5, .w = glyph_w, .h = size * 1.3 }, glyph, fill, size, .icon, clip);
    tooltip.queueAvoiding(state, rect, actionTooltip(action), &.{clip});
}

fn isHovered(pane_id: WorkspacePaneId, action: Action) bool {
    const hover = hovered_button orelse return false;
    return hover.pane_id == pane_id and hover.action == action;
}

/// Scroll offset in drawable px from the pane's persisted CSS value, clamped
/// (the clamp is written back so the saved layout stays in range).
fn scrollY(state: *runtime.AppState, pane_id: WorkspacePaneId, max_scroll: f32) f32 {
    const ref = state.filePaneRef(pane_id) orelse return 0.0;
    const scale = theme.scaledUi(1.0);
    const scroll = std.math.clamp(ref.scroll_y * scale, 0.0, max_scroll);
    ref.scroll_y = scroll / scale;
    return scroll;
}

fn renderText(state: *runtime.AppState, doc: *Document, geometry: *PaneGeometry, clip: palette.Rect) void {
    // Code view: gutter of right-aligned line numbers, then token runs.
    const lines = doc.loaded.model.lines;
    var body = geometry.body;
    if (doc.loaded.truncated) {
        const notice_h = theme.scaledUi(NOTICE_HEIGHT_CSS);
        body.h = @max(body.h - notice_h, 0.0);
        renderTruncationNotice(state, doc, geometry, .{ .x = body.x, .y = body.y + body.h, .w = body.w, .h = notice_h }, clip);
    }
    geometry.body = body;
    const body_clip = intersect(body, clip);
    const font = theme.scaledUi(CODE_FONT_CSS);
    const line_h = theme.scaledUi(CODE_LINE_CSS);
    const pad_y = theme.scaledUi(CODE_PAD_Y_CSS);
    const char_w = @max(text_measure.textWidth(.mono, font, "0"), 1.0);
    var digits: usize = 1;
    var count = lines.len;
    while (count >= 10) : (count /= 10) digits += 1;
    const gutter_w = @as(f32, @floatFromInt(@max(digits, 3))) * char_w + theme.scaledUi(GUTTER_PAD_CSS) * 2.0;
    const code_x = body.x + gutter_w + theme.scaledUi(CODE_GAP_CSS);
    const code_w = @max(body.x + body.w - code_x, 0.0);

    const content_h = @as(f32, @floatFromInt(lines.len)) * line_h + pad_y * 2.0;
    geometry.max_scroll_y = @max(content_h - body.h, 0.0);
    const content_w = @as(f32, @floatFromInt(doc.loaded.model.max_cols)) * char_w + theme.scaledUi(CODE_GAP_CSS);
    geometry.max_scroll_x = @max(content_w - code_w, 0.0);
    doc.scroll_x = std.math.clamp(doc.scroll_x, 0.0, geometry.max_scroll_x);
    const scroll = scrollY(state, geometry.pane_id, geometry.max_scroll_y);
    geometry.gutter = .{ .x = body.x, .y = body.y, .w = gutter_w, .h = body.h };
    geometry.line_top = body.y + pad_y - scroll;
    geometry.line_h = line_h;
    geometry.line_count = lines.len;
    geometry.char_w = char_w;

    queueRect(state, geometry.gutter, theme.COLOR_PANEL_ALT, body_clip);
    queueRect(state, .{ .x = body.x + gutter_w, .y = body.y, .w = 1.0, .h = body.h }, theme.borderMuted(), body_clip);
    const code_clip = intersect(body_clip, .{ .x = body.x + gutter_w + 1.0, .y = body.y, .w = @max(body.w - gutter_w - 1.0, 0.0), .h = body.h });

    const first_visible: usize = @intFromFloat(@max(@floor((scroll - pad_y) / line_h), 0.0));
    const visible_count: usize = @intFromFloat(@ceil(body.h / line_h) + 2.0);
    const last_visible = @min(first_visible + visible_count, lines.len);
    const selection = doc.selection;
    const arena = state.palette_frame_text_arena.allocator();
    var index = first_visible;
    while (index < last_visible) : (index += 1) {
        const line = lines[index];
        const y = geometry.line_top + @as(f32, @floatFromInt(index)) * line_h;
        const selected = if (selection) |range| index >= range.first() and index <= range.last() else false;
        if (selected) {
            queueRect(state, .{ .x = body.x, .y = y, .w = body.w, .h = line_h }, theme.withAlpha(theme.selection(), 70), body_clip);
        }
        // Line number, right-aligned in the gutter.
        const number = std.fmt.allocPrint(arena, "{d}", .{index + 1}) catch continue;
        const number_w = text_measure.textWidth(.mono, font, number);
        queueRoleText(state, .{
            .x = body.x + gutter_w - theme.scaledUi(GUTTER_PAD_CSS) - number_w,
            .y = y,
            .w = number_w,
            .h = line_h,
        }, number, if (selected) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, font, .mono, body_clip);

        var x = code_x - doc.scroll_x;
        if (line.token_count == 0) {
            if (line.display.len == 0) continue;
            const width = text_measure.textWidth(.mono, font, line.display);
            queueRoleText(state, .{ .x = x, .y = y, .w = @max(width, 1.0), .h = line_h }, line.display, theme.md.tok_plain, font, .mono, code_clip);
            continue;
        }
        const tokens = doc.loaded.model.tokens[line.token_start..][0..line.token_count];
        for (tokens) |token| {
            if (x > code_clip.x + code_clip.w) break;
            const width = text_measure.textWidth(.mono, font, token.text);
            const token_x = x;
            x += width;
            if (token_x + width < code_clip.x or token.text.len == 0 or isBlank(token.text)) continue;
            queueRoleText(state, .{ .x = token_x, .y = y, .w = @max(width, 1.0), .h = line_h }, token.text, tokenColor(token.kind), font, .mono, code_clip);
        }
    }
    if (selection) |range| {
        const dragging = if (drag) |active| active.pane_id == geometry.pane_id else false;
        if (!dragging) renderAskChip(state, geometry, range.first(), range.last(), body_clip);
    }
}

/// "Ask agent" chip at the right edge, just below the selection (above it
/// when the selection ends at the bottom of the view).
fn renderAskChip(state: *runtime.AppState, geometry: *PaneGeometry, first: u32, last: u32, clip: palette.Rect) void {
    const font = theme.scaledUi(ASK_CHIP_FONT_CSS);
    const chip_h = theme.scaledUi(ASK_CHIP_H_CSS);
    const gap = theme.scaledUi(4.0);
    const label = "Ask agent";
    const icon_w = theme.scaledUi(16.0);
    const pad_x = theme.scaledUi(10.0);
    const chip_w = pad_x * 2.0 + icon_w + theme.scaledUi(4.0) + text_measure.textWidth(.ui_bold, font, label);
    const body = geometry.body;
    var y = geometry.line_top + @as(f32, @floatFromInt(last + 1)) * geometry.line_h + gap;
    if (y + chip_h > body.y + body.h - gap) y = geometry.line_top + @as(f32, @floatFromInt(first)) * geometry.line_h - chip_h - gap;
    y = std.math.clamp(y, body.y + gap, @max(body.y + body.h - chip_h - gap, body.y + gap));
    const rect: palette.Rect = .{ .x = body.x + body.w - chip_w - theme.scaledUi(16.0), .y = y, .w = chip_w, .h = chip_h };
    if (rect.x < body.x + geometry.gutter.w) return;
    geometry.ask_rect = rect;
    geometry.addButton(.ask_agent, rect);
    const hovered = if (hovered_button) |hover| hover.pane_id == geometry.pane_id and hover.action == .ask_agent else false;
    const fill = if (hovered) theme.raise(theme.accent(), 0.08) else theme.accent();
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, paletteColor(fill), chip_h * 0.5, clip) catch {};
    const on_accent = theme.legibleOn(theme.COLOR_WHITE, theme.accent());
    const glyph_font = theme.scaledUi(13.0);
    const glyph_w = text_measure.textWidth(.icon, glyph_font, NF_COD_HUBOT);
    queueRoleText(state, .{ .x = rect.x + pad_x + (icon_w - glyph_w) * 0.5, .y = rect.y + (chip_h - glyph_font * 1.3) * 0.5, .w = @max(glyph_w, 1.0), .h = glyph_font * 1.3 }, NF_COD_HUBOT, on_accent, glyph_font, .icon, clip);
    const text_h = font * 1.4;
    queueRoleText(state, .{ .x = rect.x + pad_x + icon_w + theme.scaledUi(4.0), .y = rect.y + (chip_h - text_h) * 0.5, .w = chip_w, .h = text_h }, label, on_accent, font, .ui_bold, clip);
}

/// Opens the shared ask-agent popover for the pane's line selection.
fn openAskAgent(state: *runtime.AppState, pane_id: WorkspacePaneId) void {
    const geometry = geometryFor(pane_id) orelse return;
    const doc = state.fileViewerDocument(pane_id) orelse return;
    const selection = doc.selection orelse return;
    if (!doc.has_content or doc.loaded.kind != .text) return;
    const text = viewer.sourceForLines(doc.loaded.text, doc.loaded.model.lines, selection.first(), selection.last());
    const anchor = geometry.ask_rect orelse palette.Rect{
        .x = geometry.body.x + geometry.gutter.w,
        .y = geometry.line_top + @as(f32, @floatFromInt(selection.last())) * geometry.line_h,
        .w = geometry.line_h,
        .h = geometry.line_h,
    };
    agent_prompt_popover.open(state, .{
        .anchor = anchor,
        .path = doc.path,
        .first_line = selection.first() + 1,
        .last_line = selection.last() + 1,
        .selection_text = text,
    });
}

fn renderTruncationNotice(state: *runtime.AppState, doc: *const Document, geometry: *PaneGeometry, rect: palette.Rect, clip: palette.Rect) void {
    const notice_clip = intersect(rect, clip);
    queueRect(state, rect, theme.COLOR_PANEL_ALT, notice_clip);
    queueRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = 1.0 }, theme.borderMuted(), notice_clip);
    var shown_buf: [32]u8 = undefined;
    var total_buf: [32]u8 = undefined;
    const shown = formatSize(&shown_buf, @min(@as(u64, doc.loaded.text.len), doc.loaded.size));
    const total = formatSize(&total_buf, doc.loaded.size);
    const arena = state.palette_frame_text_arena.allocator();
    const message = std.fmt.allocPrint(arena, "Showing the first {s} of {s}.", .{ shown, total }) catch return;
    const font = theme.scaledUi(12.5);
    const pad = theme.scaledUi(HEADER_PAD_CSS);
    const text_h = font * 1.4;
    const message_w = text_measure.textWidth(.ui, font, message);
    queueRoleText(state, .{ .x = rect.x + pad, .y = rect.y + (rect.h - text_h) * 0.5, .w = message_w, .h = text_h }, message, theme.COLOR_YELLOW, font, .ui, notice_clip);
    const label = "Open externally";
    const label_w = text_measure.textWidth(.ui_bold, font, label);
    const link: palette.Rect = .{ .x = rect.x + pad + message_w + theme.scaledUi(10.0), .y = rect.y, .w = label_w, .h = rect.h };
    geometry.addButton(.open_external, link);
    const fill = if (isHovered(geometry.pane_id, .open_external)) theme.COLOR_WHITE else theme.md.link;
    queueRoleText(state, .{ .x = link.x, .y = rect.y + (rect.h - text_h) * 0.5, .w = label_w, .h = text_h }, label, fill, font, .ui_bold, notice_clip);
}

fn markdownOptions() chat_markdown.RenderOptions {
    const font = theme.scaledUi(MARKDOWN_FONT_CSS);
    return .{
        .base_font_size = font,
        .line_height = font * 1.5,
        .glyph_width = font * 0.53,
        .code_font_size = font * 0.88,
    };
}

fn extractMarkdownSelectionAlloc(
    allocator: std.mem.Allocator,
    view: chat_markdown.BodyView,
    width: f32,
    range: chat_markdown.SelectionRange,
) !?[]u8 {
    var batch: palette.RenderBatch = .{};
    defer batch.deinit(allocator);
    var frame_text: std.ArrayList(u8) = .empty;
    defer frame_text.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var context: chat_markdown.PaletteRenderContext = .{
        .allocator = allocator,
        .batch = &batch,
        .frame_text = &frame_text,
        .text_arena = &arena,
        .cursor = .{ .x = 0.0, .y = 0.0, .w = width, .h = 1_000_000.0 },
        .available_width = width,
    };
    var output = chat_markdown.renderSelectablePaletteBody(&context, allocator, view, markdownOptions(), range, true);
    defer output.deinit(allocator);
    if (output.copied_text) |copied| {
        if (copied.len == 0) return null;
        return try allocator.dupe(u8, copied);
    }
    return null;
}

fn renderMarkdown(state: *runtime.AppState, doc: *Document, geometry: *PaneGeometry, clip: palette.Rect) void {
    // Rendered markdown: built once per width/scale into the document's
    // origin-relative batch, then replayed translated by the scroll offset.
    // When native character-range selection is active on this pane, draw
    // through `chat_markdown.renderSelectablePaletteBody` so highlights stay exact.
    if (doc.markdown == null and !doc.markdown_failed) {
        doc.markdown = chat_markdown.buildBodyView(state.allocator, doc.loaded.text) catch blk: {
            doc.markdown_failed = true;
            break :blk null;
        };
    }
    const view = doc.markdown orelse return renderPlaceholder(state, doc, geometry, "This markdown file could not be rendered.", false, clip);
    var body = geometry.body;
    if (doc.loaded.truncated) {
        const notice_h = theme.scaledUi(NOTICE_HEIGHT_CSS);
        body.h = @max(body.h - notice_h, 0.0);
        renderTruncationNotice(state, doc, geometry, .{ .x = body.x, .y = body.y + body.h, .w = body.w, .h = notice_h }, clip);
    }
    geometry.body = body;
    const body_clip = intersect(body, clip);
    const pad = theme.scaledUi(MARKDOWN_PAD_CSS);
    const width = @max(@min(body.w - pad * 2.0, theme.scaledUi(MARKDOWN_MAX_WIDTH_CSS)), theme.scaledUi(120.0));
    const scale = theme.uiScaleFactor();
    const options = markdownOptions();
    if (!doc.md_valid or @abs(doc.md_width - width) > 0.5 or @abs(doc.md_scale - scale) > 0.001) {
        doc.invalidateMarkdownCache();
        var context: chat_markdown.PaletteRenderContext = .{
            .allocator = state.allocator,
            .batch = &doc.md_batch,
            .frame_text = &doc.md_frame_text,
            .text_arena = &doc.md_text_arena,
            .cursor = .{ .x = 0.0, .y = 0.0, .w = width, .h = 1_000_000.0 },
            .available_width = width,
        };
        chat_markdown.renderPaletteBody(&context, view, options);
        doc.md_height = @max(context.cursor.y, chat_markdown.measureBodyHeight(view, width, options));
        doc.md_width = width;
        doc.md_scale = scale;
        doc.md_valid = true;
    }
    geometry.max_scroll_y = @max(doc.md_height + pad * 2.0 - body.h, 0.0);
    geometry.line_h = theme.scaledUi(CODE_LINE_CSS);
    const scroll = scrollY(state, geometry.pane_id, geometry.max_scroll_y);
    const x = @round(body.x + @max((body.w - width) * 0.5, pad));
    const y = @round(body.y + pad - scroll);
    geometry.is_markdown = true;
    geometry.md_origin_x = x;
    geometry.md_origin_y = y;
    geometry.md_width = width;
    if (md_selection) |active| {
        if (active.pane_id == geometry.pane_id and !active.isCollapsed()) {
            var context: chat_markdown.PaletteRenderContext = .{
                .allocator = state.allocator,
                .batch = &state.palette_overlay_batch,
                .frame_text = &state.palette_frame_text,
                .text_arena = &state.palette_frame_text_arena,
                .cursor = .{ .x = x, .y = y, .w = width, .h = 1_000_000.0 },
                .available_width = width,
                .clip = body_clip,
            };
            var output = chat_markdown.renderSelectablePaletteBody(&context, state.allocator, view, options, active.range, false);
            output.deinit(state.allocator);
            return;
        }
    }
    state.palette_overlay_batch.appendTranslatedBatch(state.allocator, &doc.md_batch, .{ .x = x, .y = y }, body_clip) catch {};
}

fn renderImage(state: *runtime.AppState, texture: anytype, body: palette.Rect, clip: palette.Rect) void {
    // Image: natural size when it fits, else scaled down to fit; centred.
    if (!texture.valid or texture.width <= 0 or texture.height <= 0) return;
    const pad = theme.scaledUi(IMAGE_PAD_CSS);
    const max_w = @max(body.w - pad * 2.0, 1.0);
    const max_h = @max(body.h - pad * 2.0, 1.0);
    const width: f32 = @floatFromInt(texture.width);
    const height: f32 = @floatFromInt(texture.height);
    const fit = @min(1.0, @min(max_w / width, max_h / height));
    const w = width * fit;
    const h = height * fit;
    const rect: palette.Rect = .{ .x = body.x + (body.w - w) * 0.5, .y = body.y + (body.h - h) * 0.5, .w = w, .h = h };
    state.palette_overlay_batch.image(
        state.allocator,
        snap(rect),
        palette.TextureId.init(texture.texture_id),
        .{ .x = 0, .y = 0, .w = 1, .h = 1 },
        .{},
        clip,
    ) catch {};
}

fn renderCenteredNote(state: *runtime.AppState, body: palette.Rect, message: []const u8, clip: palette.Rect) void {
    const font = theme.scaledUi(13.0);
    const width = text_measure.textWidth(.ui, font, message);
    const h = font * 1.4;
    queueRoleText(state, .{ .x = body.x + (body.w - width) * 0.5, .y = body.y + (body.h - h) * 0.5, .w = width, .h = h }, message, theme.COLOR_TEXT_MUTED, font, .ui, clip);
}

fn renderPlaceholder(state: *runtime.AppState, doc: *const Document, geometry: *PaneGeometry, message: []const u8, retry: bool, clip: palette.Rect) void {
    // Placeholder: large file glyph, message, size, and action buttons, as
    // one centred column.
    const body = geometry.body;
    const icon_size = theme.scaledUi(40.0);
    const font = theme.scaledUi(13.5);
    const line_h = font * 1.5;
    const button_h = theme.scaledUi(BUTTON_HEIGHT_CSS);
    const gap = theme.scaledUi(12.0);
    const column_h = icon_size * 1.3 + gap + line_h * 2.0 + gap + button_h;
    var y = body.y + @max((body.h - column_h) * 0.5, gap);
    const cx = body.x + body.w * 0.5;

    const icon = file_icons.forFile(doc.name());
    const icon_w = text_measure.textWidth(.icon, icon_size, icon.glyph);
    queueRoleText(state, .{ .x = cx - icon_w * 0.5, .y = y, .w = icon_w, .h = icon_size * 1.3 }, icon.glyph, theme.legibleOn(icon.color, theme.md.code_bg), icon_size, .icon, clip);
    y += icon_size * 1.3 + gap;
    const message_w = text_measure.textWidth(.ui, font, message);
    queueRoleText(state, .{ .x = cx - message_w * 0.5, .y = y, .w = message_w, .h = line_h }, message, theme.COLOR_WHITE, font, .ui, clip);
    y += line_h;
    if (doc.has_content) {
        var size_buf: [32]u8 = undefined;
        const arena = state.palette_frame_text_arena.allocator();
        const detail = std.fmt.allocPrint(arena, "{s}{s}{s}", .{
            formatSize(&size_buf, doc.loaded.size),
            if (doc.loaded.mime != null) "  ·  " else "",
            doc.loaded.mime orelse "",
        }) catch "";
        const detail_w = text_measure.textWidth(.ui, font, detail);
        queueRoleText(state, .{ .x = cx - detail_w * 0.5, .y = y, .w = detail_w, .h = line_h }, detail, theme.COLOR_TEXT_SUBTLE, font, .ui, clip);
    }
    y += line_h + gap;

    const open_label = "Open externally";
    const retry_label = "Retry";
    const button_pad = theme.scaledUi(14.0);
    // A skill is read through its chat, so no other app can open it.
    const external = !doc.isSkill();
    const open_w = if (external) text_measure.textWidth(.ui_bold, font, open_label) + button_pad * 2.0 else 0.0;
    const retry_w = if (retry) text_measure.textWidth(.ui_bold, font, retry_label) + button_pad * 2.0 else 0.0;
    const total_w = open_w + retry_w + if (external and retry) gap else 0.0;
    var x = cx - total_w * 0.5;
    if (retry) {
        renderTextButton(state, geometry, .retry, .{ .x = x, .y = y, .w = retry_w, .h = button_h }, retry_label, font, clip);
        x += retry_w + gap;
    }
    if (external) renderTextButton(state, geometry, .open_external, .{ .x = x, .y = y, .w = open_w, .h = button_h }, open_label, font, clip);
}

fn renderTextButton(state: *runtime.AppState, geometry: *PaneGeometry, action: Action, rect: palette.Rect, label: []const u8, font: f32, clip: palette.Rect) void {
    geometry.addButton(action, rect);
    const hovered = isHovered(geometry.pane_id, action);
    const radius = theme.scaledUi(6.0);
    const inset = @max(theme.scaledUi(1.0), 1.0);
    // Bordered pill: border-coloured shape with the fill inset by 1px.
    queueRounded(state, rect, theme.borderMuted(), radius, clip);
    const fill = if (hovered) theme.COLOR_PANEL_MUTED else theme.COLOR_PANEL_ALT;
    queueRounded(state, .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - inset * 2.0, .h = rect.h - inset * 2.0 }, fill, @max(radius - inset, 0.0), clip);
    const label_w = text_measure.textWidth(.ui_bold, font, label);
    const h = font * 1.4;
    queueRoleText(state, .{ .x = rect.x + (rect.w - label_w) * 0.5, .y = rect.y + (rect.h - h) * 0.5, .w = label_w, .h = h }, label, theme.COLOR_WHITE, font, .ui_bold, clip);
}

/// Header text button: bordered pill, or an accent fill when `primary`.
fn renderHeaderTextButton(state: *runtime.AppState, geometry: *PaneGeometry, action: Action, rect: palette.Rect, label: []const u8, primary: bool, clip: palette.Rect) void {
    const font = theme.scaledUi(TEXT_BUTTON_FONT_CSS);
    if (!primary) return renderTextButton(state, geometry, action, rect, label, font, clip);
    geometry.addButton(action, rect);
    const hovered = isHovered(geometry.pane_id, action);
    const fill = if (hovered) theme.raise(theme.accent(), 0.08) else theme.accent();
    queueRounded(state, rect, fill, theme.scaledUi(6.0), clip);
    const label_w = text_measure.textWidth(.ui_bold, font, label);
    const h = font * 1.4;
    queueRoleText(state, .{ .x = rect.x + (rect.w - label_w) * 0.5, .y = rect.y + (rect.h - h) * 0.5, .w = label_w, .h = h }, label, theme.legibleOn(theme.COLOR_WHITE, theme.accent()), font, .ui_bold, clip);
    tooltip.queueAvoiding(state, rect, actionTooltip(action), &.{clip});
}

// ------------------------------------------------------------------
// Inline editor
// ------------------------------------------------------------------

/// Line model of an editing buffer, rebuilt when its revision moves. Kept
/// per buffer id so drawing and hit testing share one layout.
const EditModel = struct {
    id: u64 = 0,
    revision: u32 = 0,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    model: viewer.TextModel = .{},
    stamp: u64 = 0,
};
var edit_models: [6]EditModel = @splat(.{});
var edit_model_stamp: u64 = 0;

fn editModel(doc: *const Document, buffer: *const file_editor.Buffer) ?*const viewer.TextModel {
    edit_model_stamp += 1;
    var slot: *EditModel = &edit_models[0];
    for (&edit_models) |*entry| {
        if (entry.id == buffer.id) {
            slot = entry;
            break;
        }
        if (entry.stamp < slot.stamp) slot = entry;
    } else {
        slot.id = 0;
    }
    slot.stamp = edit_model_stamp;
    if (slot.id == buffer.id and slot.revision == buffer.revision) return &slot.model;
    _ = slot.arena.reset(.retain_capacity);
    const arena = slot.arena.allocator();
    const value = buffer.text();
    const language = if (value.len <= EDIT_HIGHLIGHT_MAX_BYTES) viewer.highlightLanguage(doc.name()) else null;
    var model = viewer.buildTextModel(arena, value, language) catch return null;
    // The caret may sit on the empty line after a final newline (or in an
    // empty file): give it a line to draw on.
    if (value.len == 0 or value[value.len - 1] == '\n') {
        const lines = arena.alloc(viewer.Line, model.lines.len + 1) catch return null;
        @memcpy(lines[0..model.lines.len], model.lines);
        lines[model.lines.len] = .{ .start = @intCast(value.len), .len = 0, .display = "", .token_start = @intCast(model.tokens.len) };
        model.lines = lines;
    }
    slot.model = model;
    slot.id = buffer.id;
    slot.revision = buffer.revision;
    return &slot.model;
}

/// Index of the line holding byte `offset`.
fn lineIndexFor(lines: []const viewer.Line, offset: usize) usize {
    if (lines.len == 0) return 0;
    var low: usize = 0;
    var high: usize = lines.len;
    while (high - low > 1) {
        const mid = (low + high) / 2;
        if (lines[mid].start <= offset) low = mid else high = mid;
    }
    return low;
}

/// Tab-expanded display text of `source` (columns counted from its start),
/// in `out` when it fits.
fn expandPrefix(out: []u8, source: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, source, '\t') == null) return source;
    var len: usize = 0;
    var col: usize = 0;
    for (source) |byte| {
        if (byte == '\t') {
            const spaces = viewer.TAB_WIDTH - (col % viewer.TAB_WIDTH);
            if (len + spaces > out.len) return null;
            @memset(out[len..][0..spaces], ' ');
            len += spaces;
            col += spaces;
            continue;
        }
        if (len + 1 > out.len) return null;
        out[len] = byte;
        len += 1;
        if (byte & 0xC0 != 0x80) col += 1;
    }
    return out[0..len];
}

/// Measured width of a line's source prefix as drawn (tabs expanded).
fn prefixWidth(source: []const u8, font: f32, char_w: f32) f32 {
    var buffer: [4096]u8 = undefined;
    const display = expandPrefix(&buffer, source) orelse {
        // Pathologically long line: fall back to whole columns.
        const cols = std.unicode.utf8CountCodepoints(source) catch source.len;
        return @as(f32, @floatFromInt(cols)) * char_w;
    };
    return text_measure.textWidth(.mono, font, display);
}

fn lineSource(value: []const u8, line: viewer.Line) []const u8 {
    const start = @min(@as(usize, line.start), value.len);
    return value[start..@min(start + line.len, value.len)];
}

/// X of byte `offset` within `line`, relative to the code origin.
fn xForOffset(value: []const u8, line: viewer.Line, offset: usize, font: f32, char_w: f32) f32 {
    const source = lineSource(value, line);
    const rel = std.math.clamp(offset, @as(usize, line.start), @as(usize, line.start) + source.len) - line.start;
    return prefixWidth(source[0..rel], font, char_w);
}

const MeasureContext = struct { font: f32, char_w: f32 };

fn measurePrefix(context: MeasureContext, value: []const u8, end: usize) f32 {
    return prefixWidth(value[0..end], context.font, context.char_w);
}

/// Byte offset in the buffer nearest `x` (relative to the code origin) on
/// `line`.
fn offsetAtX(value: []const u8, line: viewer.Line, x: f32, font: f32, char_w: f32) usize {
    const source = lineSource(value, line);
    return line.start + text_edit.offsetAtX(source, x, MeasureContext{ .font = font, .char_w = char_w }, measurePrefix);
}

fn renderEditor(state: *runtime.AppState, doc: *Document, buffer: *file_editor.Buffer, geometry: *PaneGeometry, clip: palette.Rect) void {
    // Editor: optional prompt banner, then the code view with a caret and
    // selection over the working copy.
    var body = geometry.body;
    if (bannerFor(buffer) != null) {
        const banner_h = theme.scaledUi(BANNER_HEIGHT_CSS);
        renderBanner(state, doc, buffer, geometry, .{ .x = body.x, .y = body.y, .w = body.w, .h = banner_h }, clip);
        body.y += banner_h;
        body.h = @max(body.h - banner_h, 0.0);
    }
    geometry.body = body;
    geometry.editing = true;
    const body_clip = intersect(body, clip);
    if (body_clip.w <= 0.0 or body_clip.h <= 0.0) return;
    const model = editModel(doc, buffer) orelse return;
    const lines = model.lines;
    const value = buffer.text();
    const font = theme.scaledUi(CODE_FONT_CSS);
    const line_h = theme.scaledUi(CODE_LINE_CSS);
    const pad_y = theme.scaledUi(CODE_PAD_Y_CSS);
    const char_w = @max(text_measure.textWidth(.mono, font, "0"), 1.0);
    var digits: usize = 1;
    var count = lines.len;
    while (count >= 10) : (count /= 10) digits += 1;
    const gutter_w = @as(f32, @floatFromInt(@max(digits, 3))) * char_w + theme.scaledUi(GUTTER_PAD_CSS) * 2.0;
    const code_x = body.x + gutter_w + theme.scaledUi(CODE_GAP_CSS);
    const code_w = @max(body.x + body.w - code_x, 0.0);

    // Room for one more line below the last so the end is easy to click.
    const content_h = @as(f32, @floatFromInt(lines.len + 1)) * line_h + pad_y * 2.0;
    geometry.max_scroll_y = @max(content_h - body.h, 0.0);
    const content_w = @as(f32, @floatFromInt(model.max_cols + 4)) * char_w + theme.scaledUi(CODE_GAP_CSS);
    geometry.max_scroll_x = @max(content_w - code_w, 0.0);

    const cursor = @min(buffer.field.cursor, value.len);
    const caret_line = lineIndexFor(lines, cursor);
    const caret_x = if (lines.len > 0) xForOffset(value, lines[caret_line], cursor, font, char_w) else 0.0;
    if (buffer.reveal_caret) {
        // Keep the caret in view after typing or caret moves.
        buffer.reveal_caret = false;
        if (state.filePaneRef(geometry.pane_id)) |ref| {
            const scale = theme.scaledUi(1.0);
            const scroll_now = ref.scroll_y * scale;
            const top = pad_y + @as(f32, @floatFromInt(caret_line)) * line_h;
            var target = scroll_now;
            if (top < scroll_now) target = top else if (top + line_h > scroll_now + body.h) target = top + line_h - body.h;
            ref.scroll_y = std.math.clamp(target, 0.0, geometry.max_scroll_y) / scale;
        }
        const margin = char_w * 2.0;
        if (caret_x < doc.scroll_x) doc.scroll_x = @max(caret_x - margin, 0.0) else if (caret_x > doc.scroll_x + code_w - margin) doc.scroll_x = caret_x - code_w + margin;
    }
    doc.scroll_x = std.math.clamp(doc.scroll_x, 0.0, geometry.max_scroll_x);
    const scroll = scrollY(state, geometry.pane_id, geometry.max_scroll_y);
    geometry.gutter = .{ .x = body.x, .y = body.y, .w = gutter_w, .h = body.h };
    geometry.line_top = body.y + pad_y - scroll;
    geometry.line_h = line_h;
    geometry.line_count = lines.len;
    geometry.char_w = char_w;
    geometry.code_x = code_x;
    geometry.font = font;

    queueRect(state, geometry.gutter, theme.COLOR_PANEL_ALT, body_clip);
    queueRect(state, .{ .x = body.x + gutter_w, .y = body.y, .w = 1.0, .h = body.h }, theme.borderMuted(), body_clip);
    const code_clip = intersect(body_clip, .{ .x = body.x + gutter_w + 1.0, .y = body.y, .w = @max(body.w - gutter_w - 1.0, 0.0), .h = body.h });

    const selection = buffer.field.selection();
    const focused = editorHasKeyboard(state, geometry.pane_id);
    const first_visible: usize = @intFromFloat(@max(@floor((scroll - pad_y) / line_h), 0.0));
    const visible_count: usize = @intFromFloat(@ceil(body.h / line_h) + 2.0);
    const last_visible = @min(first_visible + visible_count, lines.len);
    const arena = state.palette_frame_text_arena.allocator();
    var index = first_visible;
    while (index < last_visible) : (index += 1) {
        const line = lines[index];
        const y = geometry.line_top + @as(f32, @floatFromInt(index)) * line_h;
        const origin = code_x - doc.scroll_x;
        if (selection == null and index == caret_line) {
            queueRect(state, .{ .x = body.x + gutter_w + 1.0, .y = y, .w = body.w - gutter_w - 1.0, .h = line_h }, theme.withAlpha(theme.COLOR_WHITE, 10), body_clip);
        }
        if (selection) |range| {
            const line_end = @as(usize, line.start) + line.len;
            if (range.start <= line_end and range.end > line.start or (range.start == line.start and range.end > range.start)) {
                const from = @max(range.start, @as(usize, line.start));
                const to = @min(range.end, line_end);
                const x0 = xForOffset(value, line, from, font, char_w);
                var x1 = xForOffset(value, line, to, font, char_w);
                // The newline itself is selected: show a sliver past the end.
                if (range.end > line_end) x1 += char_w * 0.6;
                if (x1 > x0) queueRect(state, .{ .x = origin + x0, .y = y, .w = x1 - x0, .h = line_h }, theme.withAlpha(theme.selection(), 110), code_clip);
            }
        }
        const number = std.fmt.allocPrint(arena, "{d}", .{index + 1}) catch continue;
        const number_w = text_measure.textWidth(.mono, font, number);
        queueRoleText(state, .{
            .x = body.x + gutter_w - theme.scaledUi(GUTTER_PAD_CSS) - number_w,
            .y = y,
            .w = number_w,
            .h = line_h,
        }, number, if (index == caret_line) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, font, .mono, body_clip);

        var x = origin;
        if (line.token_count == 0) {
            if (line.display.len == 0) continue;
            const width = text_measure.textWidth(.mono, font, line.display);
            queueRoleText(state, .{ .x = x, .y = y, .w = @max(width, 1.0), .h = line_h }, line.display, theme.md.tok_plain, font, .mono, code_clip);
            continue;
        }
        const tokens = model.tokens[line.token_start..][0..line.token_count];
        for (tokens) |token| {
            if (x > code_clip.x + code_clip.w) break;
            const width = text_measure.textWidth(.mono, font, token.text);
            const token_x = x;
            x += width;
            if (token_x + width < code_clip.x or token.text.len == 0 or isBlank(token.text)) continue;
            queueRoleText(state, .{ .x = token_x, .y = y, .w = @max(width, 1.0), .h = line_h }, token.text, tokenColor(token.kind), font, .mono, code_clip);
        }
    }
    if (lines.len > 0 and caret_line >= first_visible and caret_line < last_visible) {
        // Caret: a whole-pixel bar, dimmed while another surface has the keyboard.
        const caret_w = @max(@round(theme.scaledUi(CARET_W_CSS)), 1.0);
        const y = geometry.line_top + @as(f32, @floatFromInt(caret_line)) * line_h;
        const color = if (focused) theme.accent() else theme.withAlpha(theme.COLOR_TEXT_MUTED, 160);
        queueRect(state, .{ .x = @round(code_x - doc.scroll_x + caret_x), .y = y + theme.scaledUi(2.0), .w = caret_w, .h = line_h - theme.scaledUi(4.0) }, color, code_clip);
    }
}

const BannerButton = struct { action: Action, label: []const u8, primary: bool = false };
const Banner = struct {
    message: []const u8,
    warning: bool = false,
    buttons: [3]BannerButton = undefined,
    count: usize = 0,
};

/// What the banner above the editor asks or reports, if anything.
fn bannerFor(buffer: *const file_editor.Buffer) ?Banner {
    if (buffer.close_prompt) |intent| {
        var banner: Banner = .{ .message = switch (intent) {
            .pane, .tab => "Save your changes before closing?",
            .stop_editing => "Save your changes?",
            .reload => "Reload from disk and lose your changes?",
        } };
        if (intent == .reload) {
            banner.buttons[0] = .{ .action = .prompt_discard, .label = "Reload", .primary = true };
            banner.buttons[1] = .{ .action = .prompt_cancel, .label = "Cancel" };
            banner.count = 2;
        } else {
            banner.buttons[0] = .{ .action = .prompt_save, .label = "Save", .primary = true };
            banner.buttons[1] = .{ .action = .prompt_discard, .label = "Don't save" };
            banner.buttons[2] = .{ .action = .prompt_cancel, .label = "Cancel" };
            banner.count = 3;
        }
        return banner;
    }
    if (buffer.save_state == .conflict or buffer.disk_changed) {
        var banner: Banner = .{ .message = "Changed on disk since you started editing.", .warning = true };
        banner.buttons[0] = .{ .action = .prompt_overwrite, .label = "Overwrite" };
        banner.buttons[1] = .{ .action = .prompt_reload, .label = "Reload from disk" };
        banner.count = 2;
        return banner;
    }
    if (buffer.save_state == .failed) {
        var banner: Banner = .{ .message = buffer.save_message, .warning = true };
        banner.buttons[0] = .{ .action = .save, .label = "Try again" };
        banner.count = 1;
        return banner;
    }
    return null;
}

fn renderBanner(state: *runtime.AppState, doc: *const Document, buffer: *const file_editor.Buffer, geometry: *PaneGeometry, rect: palette.Rect, clip: palette.Rect) void {
    const banner = bannerFor(buffer) orelse return;
    const banner_clip = intersect(rect, clip);
    queueRect(state, rect, theme.COLOR_PANEL_ALT, banner_clip);
    queueRect(state, .{ .x = rect.x, .y = rect.y + rect.h - 1.0, .w = rect.w, .h = 1.0 }, theme.borderMuted(), banner_clip);
    const stripe_w = @max(@round(theme.scaledUi(3.0)), 2.0);
    queueRect(state, .{ .x = rect.x, .y = rect.y, .w = stripe_w, .h = rect.h - 1.0 }, if (banner.warning) theme.COLOR_YELLOW else theme.accent(), banner_clip);

    // Buttons right-aligned (primary rightmost), message on the left.
    const font = theme.scaledUi(TEXT_BUTTON_FONT_CSS);
    const pad_x = theme.scaledUi(TEXT_BUTTON_PAD_CSS);
    const gap = theme.scaledUi(8.0);
    const button_h = theme.scaledUi(TEXT_BUTTON_H_CSS);
    const button_y = rect.y + (rect.h - button_h) * 0.5;
    var right = rect.x + rect.w - theme.scaledUi(HEADER_PAD_CSS);
    var rects: [3]palette.Rect = undefined;
    var index: usize = 0;
    while (index < banner.count) : (index += 1) {
        const button = banner.buttons[index];
        const w = text_measure.textWidth(.ui_bold, font, button.label) + pad_x * 2.0;
        rects[index] = .{ .x = right - w, .y = button_y, .w = w, .h = button_h };
        right = rects[index].x - gap;
    }
    // Draw left to right so keyboard order matches reading order.
    index = banner.count;
    while (index > 0) {
        index -= 1;
        const button = banner.buttons[index];
        renderHeaderTextButton(state, geometry, button.action, rects[index], button.label, button.primary, banner_clip);
    }
    if (banner_focus_visible and banner.count > 0) {
        // Focus order: left to right, i.e. reverse of `buttons`.
        const focused_index = banner.count - 1 - @min(banner_focus, banner.count - 1);
        const ring = theme.ui.focusRingRect(rects[focused_index], 1.0);
        state.palette_overlay_batch.panel(state.allocator, ring, .{ .a = 0 }, paletteColor(theme.ui.focusRingColor()), theme.scaledUi(6.0) + 1.0, theme.ui.focusRingWidth()) catch {};
    }

    const message_font = theme.scaledUi(BANNER_FONT_CSS);
    const text_h = message_font * 1.4;
    const arena = state.palette_frame_text_arena.allocator();
    const message = std.fmt.allocPrint(arena, "{s}: {s}", .{ doc.name(), banner.message }) catch banner.message;
    const text_x = rect.x + stripe_w + theme.scaledUi(HEADER_PAD_CSS);
    const text_clip = intersect(banner_clip, .{ .x = text_x, .y = rect.y, .w = @max(right - text_x, 0.0), .h = rect.h });
    const message_w = text_measure.textWidth(.ui, message_font, message);
    queueRoleText(state, .{ .x = text_x, .y = rect.y + (rect.h - text_h) * 0.5, .w = message_w, .h = text_h }, message, theme.COLOR_WHITE, message_font, .ui, text_clip);
}

/// The editing pane owns the keyboard: focused, and no other caret.
fn editorHasKeyboard(state: *runtime.AppState, pane_id: WorkspacePaneId) bool {
    const focused = state.focusedFilePaneId() orelse return false;
    if (focused != pane_id) return false;
    if (state.composer_controller.focused or state.terminal_controller.focused or state.browser_controller.address_focused) return false;
    return !side_panel.bodyHasKeyboard(state);
}

/// Editing buffer of the focused pane when it has the keyboard.
fn focusedEditor(state: *runtime.AppState) ?struct { pane_id: WorkspacePaneId, doc: *Document, buffer: *file_editor.Buffer } {
    const pane_id = state.focusedFilePaneId() orelse return null;
    if (!editorHasKeyboard(state, pane_id)) return null;
    const doc = state.fileViewerDocument(pane_id) orelse return null;
    const buffer = doc.edit orelse return null;
    return .{ .pane_id = pane_id, .doc = doc, .buffer = buffer };
}

/// Neovim edits the file on disk, so unsaved inline edits must land first.
fn openInNeovim(state: *runtime.AppState, pane_id: WorkspacePaneId) void {
    if (state.fileViewerDocument(pane_id)) |doc| {
        if (viewer.fileViewerHasUnsavedEdits(doc)) {
            state.setSidebarNotice("Save or discard your edits here before opening the file in Neovim.");
            return;
        }
    }
    state.editFileViewerInNeovim(pane_id);
}

/// Caret placement from a press in the code area (with multi-click word and
/// line selection) or the gutter (whole line).
fn editorMouseDown(state: *runtime.AppState, geometry: *const PaneGeometry, doc: *Document, buffer: *file_editor.Buffer, x: f32, y: f32, shift: bool) void {
    const model = editModel(doc, buffer) orelse return;
    const lines = model.lines;
    if (lines.len == 0) return;
    const line_index = geometry.lineAt(y) orelse return;
    const line = lines[line_index];
    const value = buffer.text();
    const now = platform_runtime.unixTimestampMs();
    const repeat = last_click.pane_id == geometry.pane_id and now - last_click.ms <= MULTI_CLICK_MS and
        @abs(last_click.x - x) < 6.0 and @abs(last_click.y - y) < 6.0;
    last_click = .{ .pane_id = geometry.pane_id, .ms = now, .x = x, .y = y, .count = if (repeat) @min(last_click.count + 1, 3) else 1 };
    buffer.goal_x = null;
    if (contains(geometry.gutter, x, y)) {
        // Gutter: select the whole line, newline included.
        const next_start = if (line_index + 1 < lines.len) @as(usize, lines[line_index + 1].start) else value.len;
        if (shift) buffer.field.moveTo(next_start, true) else {
            buffer.field.anchor = line.start;
            buffer.field.cursor = next_start;
        }
        edit_drag = geometry.pane_id;
        state.markDirty();
        return;
    }
    const offset = offsetAtX(value, line, x - geometry.code_x + doc.scroll_x, geometry.font, geometry.char_w);
    switch (last_click.count) {
        2 => buffer.field.selectWordAt(offset),
        3 => buffer.field.selectLineAt(offset),
        else => buffer.field.moveTo(offset, shift),
    }
    edit_drag = geometry.pane_id;
    state.markDirty();
}

fn editorDragTo(state: *runtime.AppState, geometry: *const PaneGeometry, doc: *Document, buffer: *file_editor.Buffer, x: f32, y: f32) void {
    const model = editModel(doc, buffer) orelse return;
    if (model.lines.len == 0) return;
    const line_index = geometry.lineAt(y) orelse return;
    const value = buffer.text();
    const offset = offsetAtX(value, model.lines[line_index], x - geometry.code_x + doc.scroll_x, geometry.font, geometry.char_w);
    if (buffer.field.cursor != offset) {
        buffer.field.moveTo(offset, true);
        state.markDirty();
    }
}

/// Up/Down/PageUp/PageDown: `delta` lines, keeping the remembered column x.
fn editorMoveVertical(geometry: *const PaneGeometry, doc: *Document, buffer: *file_editor.Buffer, delta: i64, extend: bool) void {
    const model = editModel(doc, buffer) orelse return;
    const lines = model.lines;
    if (lines.len == 0) return;
    const value = buffer.text();
    const cursor = @min(buffer.field.cursor, value.len);
    const current = lineIndexFor(lines, cursor);
    const goal = buffer.goal_x orelse xForOffset(value, lines[current], cursor, geometry.font, geometry.char_w);
    const target_signed = @as(i64, @intCast(current)) + delta;
    const target: usize = if (target_signed < 0) 0 else @min(@as(usize, @intCast(target_signed)), lines.len - 1);
    const offset = if (target_signed < 0)
        0
    else if (target_signed >= @as(i64, @intCast(lines.len)))
        value.len
    else
        offsetAtX(value, lines[target], goal, geometry.font, geometry.char_w);
    buffer.field.moveTo(offset, extend);
    buffer.goal_x = goal;
    buffer.reveal_caret = true;
}

/// One indent step: a tab where the file indents with tabs, else spaces to
/// the next tab stop.
fn indentText(buffer: *const file_editor.Buffer, out: *[8]u8) []const u8 {
    const value = buffer.text();
    if (std.mem.indexOf(u8, buffer.base.items, "\n\t") != null or (buffer.base.items.len > 0 and buffer.base.items[0] == '\t')) return "\t";
    const start = text_edit.lineStart(value, buffer.field.cursor);
    const cols = std.unicode.utf8CountCodepoints(value[start..@min(buffer.field.cursor, value.len)]) catch 0;
    const spaces = viewer.TAB_WIDTH - (cols % viewer.TAB_WIDTH);
    @memset(out[0..spaces], ' ');
    return out[0..spaces];
}

fn handleBannerKey(state: *runtime.AppState, pane_id: WorkspacePaneId, buffer: *file_editor.Buffer, event: *const palette.event.KeyEvent) bool {
    if (buffer.close_prompt == null) return false;
    const banner = bannerFor(buffer) orelse return false;
    switch (event.key) {
        .tab => {
            banner_focus_visible = true;
            banner_focus = if (event.mod.shift) (banner_focus + banner.count - 1) % banner.count else (banner_focus + 1) % banner.count;
        },
        .left, .right => {
            banner_focus_visible = true;
            banner_focus = if (event.key == .left) (banner_focus + banner.count - 1) % banner.count else (banner_focus + 1) % banner.count;
        },
        .@"return", .kp_enter, .space => {
            // Without a visible focus Enter takes the primary (Save) answer.
            const ordered = banner.count - 1 - @min(banner_focus, banner.count - 1);
            const action = if (banner_focus_visible) banner.buttons[ordered].action else banner.buttons[0].action;
            activate(state, pane_id, action);
            banner_focus_visible = false;
        },
        .escape => {
            state.answerFileViewerPrompt(pane_id, .cancel);
            banner_focus_visible = false;
        },
        .s => {
            if (!event.mod.primary()) return true;
            state.answerFileViewerPrompt(pane_id, .save);
        },
        else => {},
    }
    state.markDirty();
    // The prompt is modal for its pane: nothing else edits meanwhile.
    return true;
}

fn handleEditorKey(state: *runtime.AppState, pane_id: WorkspacePaneId, geometry: *const PaneGeometry, doc: *Document, buffer: *file_editor.Buffer, event: *const palette.event.KeyEvent) bool {
    swallow_text_once = false;
    if (handleBannerKey(state, pane_id, buffer, event)) return true;
    const mod = event.mod;
    const primary = mod.primary();
    const shift = mod.shift;
    const now = platform_runtime.unixTimestampMs();
    const allocator = state.allocator;
    const page_lines: i64 = @intFromFloat(@max(@floor(geometry.body.h / geometry.line_h) - 1.0, 1.0));
    switch (event.key) {
        .s => {
            if (!primary) return false;
            state.saveFileViewerDocument(pane_id);
        },
        .z => {
            if (!primary) return false;
            _ = buffer.step(shift, now) catch false;
        },
        .y => {
            if (!primary) return false;
            _ = buffer.step(true, now) catch false;
        },
        .c, .x => {
            if (!primary) return false;
            const selected = buffer.field.selectedText();
            if (selected.len == 0) return true;
            const terminated = allocator.dupeSentinel(u8, selected, 0) catch return true;
            defer allocator.free(terminated);
            host.setClipboardText(terminated) catch {};
            if (event.key == .x) _ = buffer.deleteSelection(now) catch false;
        },
        .v => {
            if (!primary) return false;
            const pasted = state.readClipboardTextForPaste() orelse return true;
            defer allocator.free(pasted);
            _ = buffer.insert(pasted, now) catch false;
        },
        .a => {
            if (!primary) return false;
            buffer.field.selectAll();
        },
        .@"return", .kp_enter => {
            if (primary) return false;
            _ = buffer.newline(now) catch false;
        },
        .tab => {
            if (primary) return false;
            if (shift) return true;
            var indent_buffer: [8]u8 = undefined;
            _ = buffer.insert(indentText(buffer, &indent_buffer), now) catch false;
        },
        .up, .down => {
            if (primary) return false;
            editorMoveVertical(geometry, doc, buffer, if (event.key == .up) -1 else 1, shift);
        },
        .pageup, .pagedown => editorMoveVertical(geometry, doc, buffer, if (event.key == .pageup) -page_lines else page_lines, shift),
        .left, .right, .home, .end => {
            _ = buffer.field.handleKey(allocator, event.key, mod) catch {};
            buffer.goal_x = null;
            buffer.reveal_caret = true;
        },
        .backspace, .delete => _ = buffer.deleteKey(event.key, mod, now) catch false,
        .escape => {
            if (buffer.field.selection() != null) {
                buffer.field.anchor = null;
            } else state.stopFileViewerEdit(pane_id);
        },
        .f5 => state.reloadFileViewerDocument(pane_id),
        // Typed characters arrive as text input; keep bare Space from
        // reaching app bindings.
        .space => if (primary or mod.alt) return false,
        else => return false,
    }
    state.markDirty();
    return true;
}

// ------------------------------------------------------------------
// Input
// ------------------------------------------------------------------

pub fn handleMouseDown(state: *runtime.AppState, pane_id: WorkspacePaneId, x: f32, y: f32, shift: bool) bool {
    if (agent_prompt_popover.isOpen() and agent_prompt_popover.handleMouseButton(state, x, y, true, 1)) return true;
    const geometry = geometryFor(pane_id) orelse return false;
    if (!contains(geometry.rect, x, y)) return false;
    state.focusFilePane();
    if (geometry.buttonAt(x, y)) |action| {
        activate(state, pane_id, action);
        return true;
    }
    const doc = state.fileViewerDocument(pane_id) orelse return true;
    if (doc.edit) |buffer| {
        if (geometry.editing and contains(geometry.body, x, y) and buffer.close_prompt == null) editorMouseDown(state, geometry, doc, buffer, x, y, shift);
        return true;
    }
    if (geometry.is_markdown and contains(geometry.body, x, y)) {
        if (doc.markdown) |view| {
            const md_rect: palette.Rect = .{ .x = geometry.md_origin_x, .y = geometry.md_origin_y, .w = geometry.md_width, .h = 1_000_000.0 };
            if (chat_markdown.hitTestSelectablePaletteBody(state.allocator, view, markdownOptions(), md_rect, geometry.md_width, x, y) catch null) |point| {
                if (shift and md_selection != null and md_selection.?.pane_id == pane_id) {
                    md_selection.?.range.focus = point;
                    md_selection.?.dragging = true;
                } else {
                    md_selection = .{ .pane_id = pane_id, .range = .{ .anchor = point, .focus = point }, .dragging = true };
                }
                state.markDirty();
                return true;
            }
        }
        if (md_selection != null and md_selection.?.pane_id == pane_id) {
            md_selection = null;
            state.markDirty();
        }
        return true;
    }
    if (geometry.line_count > 0 and contains(geometry.gutter, x, y)) {
        const line = geometry.lineAt(y) orelse return true;
        if (shift and doc.selection != null) {
            doc.selection.?.head = line;
        } else {
            doc.selection = .{ .anchor = line, .head = line };
        }
        drag = .{ .pane_id = pane_id };
        state.markDirty();
        return true;
    }
    if (doc.selection != null and contains(geometry.body, x, y)) {
        doc.selection = null;
        state.markDirty();
    }
    return true;
}

pub fn handleMouseUp(state: *runtime.AppState) bool {
    if (agent_prompt_popover.endDrag()) return true;
    if (md_selection) |*active| {
        if (active.dragging) {
            active.dragging = false;
            if (active.isCollapsed()) md_selection = null;
            state.markDirty();
            return true;
        }
    }
    if (edit_drag != null) {
        edit_drag = null;
        return true;
    }
    if (drag == null) return false;
    drag = null;
    return true;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (agent_prompt_popover.isOpen() and agent_prompt_popover.handleMouseMotion(state, x, y)) return true;
    if (md_selection) |*active| {
        if (active.dragging) {
            const geometry = geometryFor(active.pane_id) orelse {
                active.dragging = false;
                return false;
            };
            const doc = state.fileViewerDocument(active.pane_id) orelse return true;
            if (doc.markdown) |view| {
                const md_rect: palette.Rect = .{ .x = geometry.md_origin_x, .y = geometry.md_origin_y, .w = geometry.md_width, .h = 1_000_000.0 };
                if (chat_markdown.hitTestSelectablePaletteBody(state.allocator, view, markdownOptions(), md_rect, geometry.md_width, x, y) catch null) |point| {
                    active.range.focus = point;
                    state.markDirty();
                }
            }
            if (y < geometry.body.y or y > geometry.body.y + geometry.body.h) {
                const direction: f32 = if (y < geometry.body.y) 1.0 else -1.0;
                _ = scrollBy(state, active.pane_id, geometry, 0.0, direction);
            }
            return true;
        }
    }
    if (edit_drag) |pane_id| {
        const geometry = geometryFor(pane_id) orelse {
            edit_drag = null;
            return false;
        };
        const doc = state.fileViewerDocument(pane_id) orelse return true;
        const buffer = doc.edit orelse {
            edit_drag = null;
            return true;
        };
        editorDragTo(state, geometry, doc, buffer, x, y);
        // Dragging past the body edge scrolls toward the pointer.
        if (y < geometry.body.y or y > geometry.body.y + geometry.body.h) {
            const direction: f32 = if (y < geometry.body.y) 1.0 else -1.0;
            _ = scrollBy(state, pane_id, geometry, 0.0, direction);
        }
        return true;
    }
    if (drag) |active| {
        const geometry = geometryFor(active.pane_id) orelse {
            drag = null;
            return false;
        };
        const doc = state.fileViewerDocument(active.pane_id) orelse return true;
        const line = geometry.lineAt(y) orelse return true;
        if (doc.selection) |*selection| {
            if (selection.head != line) {
                selection.head = line;
                state.markDirty();
            }
        }
        // Dragging past the body edge scrolls toward the pointer.
        if (y < geometry.body.y or y > geometry.body.y + geometry.body.h) {
            const direction: f32 = if (y < geometry.body.y) 1.0 else -1.0;
            _ = scrollBy(state, active.pane_id, geometry, 0.0, direction);
        }
        return true;
    }
    // Hover feedback for header and placeholder buttons.
    var next: ?HoverState = null;
    if (geometryAt(x, y)) |geometry| {
        if (geometry.buttonAt(x, y)) |action| next = .{ .pane_id = geometry.pane_id, .action = action };
    }
    const changed = if (next) |value|
        if (hovered_button) |current| current.pane_id != value.pane_id or current.action != value.action else true
    else
        hovered_button != null;
    if (changed) {
        hovered_button = next;
        state.markDirty();
    }
    return false;
}

pub fn handleWheel(state: *runtime.AppState, pane_id: WorkspacePaneId, x: f32, y: f32, wheel_x: f32, wheel_y: f32) bool {
    const geometry = geometryFor(pane_id) orelse return false;
    if (!contains(geometry.body, x, y)) return false;
    _ = scrollBy(state, pane_id, geometry, wheel_x * WHEEL_LINES, wheel_y * WHEEL_LINES);
    return true;
}

/// Scrolls by whole lines (positive `lines_y` moves toward the top, like
/// the wheel). Returns true when the offset changed.
fn scrollBy(state: *runtime.AppState, pane_id: WorkspacePaneId, geometry: *const PaneGeometry, lines_x: f32, lines_y: f32) bool {
    const ref = state.filePaneRef(pane_id) orelse return false;
    const step = theme.scaledUi(CODE_LINE_CSS);
    const scale = theme.scaledUi(1.0);
    var changed = false;
    if (lines_y != 0.0) {
        const current = ref.scroll_y * scale;
        const next = std.math.clamp(current - lines_y * step, 0.0, geometry.max_scroll_y);
        if (@abs(next - current) > 0.01) {
            ref.scroll_y = next / scale;
            changed = true;
        }
    }
    if (lines_x != 0.0) {
        if (state.fileViewerDocument(pane_id)) |doc| {
            const next = std.math.clamp(doc.scroll_x + lines_x * geometry.char_w * 4.0, 0.0, geometry.max_scroll_x);
            if (@abs(next - doc.scroll_x) > 0.01) {
                doc.scroll_x = next;
                changed = true;
            }
        }
    }
    if (changed) state.markDirty();
    return changed;
}

fn scrollTo(state: *runtime.AppState, pane_id: WorkspacePaneId, geometry: *const PaneGeometry, offset: f32) void {
    const ref = state.filePaneRef(pane_id) orelse return;
    const scale = theme.scaledUi(1.0);
    ref.scroll_y = std.math.clamp(offset, 0.0, geometry.max_scroll_y) / scale;
    state.markDirty();
}

/// Keeps `line` inside the visible body.
fn revealLine(state: *runtime.AppState, pane_id: WorkspacePaneId, geometry: *const PaneGeometry, line: u32) void {
    const ref = state.filePaneRef(pane_id) orelse return;
    const scale = theme.scaledUi(1.0);
    const scroll = ref.scroll_y * scale;
    // Content-space top of the line (line_top already includes -scroll).
    const top = geometry.line_top + scroll - geometry.body.y + @as(f32, @floatFromInt(line)) * geometry.line_h;
    if (top < scroll) {
        scrollTo(state, pane_id, geometry, top);
    } else if (top + geometry.line_h > scroll + geometry.body.h) {
        scrollTo(state, pane_id, geometry, top + geometry.line_h - geometry.body.h);
    }
}

fn activate(state: *runtime.AppState, pane_id: WorkspacePaneId, action: Action) void {
    hovered_button = null;
    switch (action) {
        .close => _ = state.closeCurrentProjectWorkspacePane(pane_id),
        .reload, .retry => state.reloadFileViewerDocument(pane_id),
        .open_external => state.openFileViewerExternally(pane_id),
        .ask_agent => openAskAgent(state, pane_id),
        .edit_neovim => openInNeovim(state, pane_id),
        .edit_inline => _ = state.beginFileViewerEdit(pane_id),
        .save => state.saveFileViewerDocument(pane_id),
        .done => state.stopFileViewerEdit(pane_id),
        .prompt_save => state.answerFileViewerPrompt(pane_id, .save),
        .prompt_discard => state.answerFileViewerPrompt(pane_id, .discard),
        .prompt_cancel => state.answerFileViewerPrompt(pane_id, .cancel),
        .prompt_overwrite => state.answerFileViewerPrompt(pane_id, .overwrite),
        .prompt_reload => state.answerFileViewerPrompt(pane_id, .reload),
    }
    banner_focus = 0;
    state.markDirty();
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (md_selection) |active| if (active.dragging) return .text;
    if (edit_drag != null) return .text;
    if (drag != null) return .pointer;
    const geometry = geometryAt(x, y) orelse return null;
    if (geometry.buttonAt(x, y) != null) return .pointer;
    if (geometry.line_count > 0 and contains(geometry.gutter, x, y)) return .pointer;
    if ((geometry.line_count > 0 or geometry.is_markdown) and contains(geometry.body, x, y)) return .text;
    return null;
}

pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    // Fallback routing for the ask-agent popover (main.zig routes it first
    // once hooked; then it is closed or has already consumed the key).
    if (agent_prompt_popover.isOpen()) return agent_prompt_popover.handleKeyDown(state, event);
    if (!event.down) return false;
    const pane_id = state.focusedFilePaneId() orelse return false;
    // Another surface holds a caret (composer, terminal, address bar).
    if (state.composer_controller.focused or state.terminal_controller.focused or state.browser_controller.address_focused) return false;
    // The side panel body (explorer filter, tree, docked file) owns the keyboard.
    if (side_panel.bodyHasKeyboard(state)) return false;
    return handlePaneKeyDown(state, pane_id, event);
}

/// Navigation, selection and copy keys for one drawn file pane. The side
/// panel calls this for its docked file while its body has the keyboard.
pub fn handlePaneKeyDown(state: *runtime.AppState, pane_id: WorkspacePaneId, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    const geometry = geometryFor(pane_id) orelse return false;
    const doc = state.fileViewerDocument(pane_id) orelse return false;
    if (doc.edit) |buffer| return handleEditorKey(state, pane_id, geometry, doc, buffer, event);
    const primary = isPrimaryModifierPressed(event.mod);
    const shift = isShiftPressed(event.mod);
    const page_lines = @max(@floor(geometry.body.h / geometry.line_h) - 1.0, 1.0);
    switch (event.key) {
        .up, .down => {
            if (primary) return false;
            const delta: i64 = if (event.key == .up) -1 else 1;
            if (shift and geometry.line_count > 0) {
                const max_line: i64 = @intCast(geometry.line_count - 1);
                if (doc.selection) |current| {
                    const head: u32 = @intCast(std.math.clamp(@as(i64, current.head) + delta, 0, max_line));
                    doc.selection = .{ .anchor = current.anchor, .head = head };
                    revealLine(state, pane_id, geometry, head);
                } else {
                    const start = firstVisibleLine(geometry);
                    doc.selection = .{ .anchor = start, .head = start };
                }
                state.markDirty();
                return true;
            }
            _ = scrollBy(state, pane_id, geometry, 0.0, @floatFromInt(-delta));
        },
        .pageup => _ = scrollBy(state, pane_id, geometry, 0.0, page_lines),
        .pagedown => _ = scrollBy(state, pane_id, geometry, 0.0, -page_lines),
        .home => {
            if (!primary and doc.scroll_x > 0.0) {
                doc.scroll_x = 0.0;
                state.markDirty();
            } else scrollTo(state, pane_id, geometry, 0.0);
        },
        .end => scrollTo(state, pane_id, geometry, geometry.max_scroll_y),
        .left, .right => {
            if (primary) return false;
            _ = scrollBy(state, pane_id, geometry, if (event.key == .left) -1.0 else 1.0, 0.0);
        },
        .escape => {
            if (md_selection) |active| {
                if (active.pane_id == pane_id) {
                    md_selection = null;
                    state.markDirty();
                    return true;
                }
            }
            if (doc.selection == null) return false;
            doc.selection = null;
            state.markDirty();
        },
        .f5 => state.reloadFileViewerDocument(pane_id),
        // Keyboard path to the header's edit buttons: E edits here,
        // Shift+E (or a docked pane) in Neovim.
        .e => {
            if (primary or !viewer.fileViewerEditable(doc)) return false;
            if (shift or geometry.docked or !viewer.fileViewerCanEditInline(doc)) {
                openInNeovim(state, pane_id);
            } else if (state.beginFileViewerEdit(pane_id)) {
                swallow_text_once = true;
            }
        },
        .@"return", .kp_enter => {
            if (primary or doc.selection == null) return false;
            openAskAgent(state, pane_id);
        },
        .a => {
            if (!primary) return false;
            if (geometry.is_markdown) {
                const view = doc.markdown orelse return false;
                const last = chat_markdown.lastSelectablePointInBody(state.allocator, view, geometry.md_width, markdownOptions()) catch return false;
                md_selection = .{ .pane_id = pane_id, .range = .{ .anchor = .{ .line_index = 0, .column = 0 }, .focus = last } };
                state.markDirty();
                return true;
            }
            if (geometry.line_count == 0) return false;
            doc.selection = .{ .anchor = 0, .head = @intCast(geometry.line_count - 1) };
            state.markDirty();
        },
        .c => {
            if (!primary) return false;
            if (md_selection) |active| {
                if (active.pane_id == pane_id and !active.isCollapsed()) {
                    const view = doc.markdown orelse return false;
                    const copied = (extractMarkdownSelectionAlloc(state.allocator, view, geometry.md_width, active.range) catch null) orelse return false;
                    defer state.allocator.free(copied);
                    copyToClipboard(state, copied);
                    return true;
                }
            }
            const selection = doc.selection orelse return false;
            const text = viewer.sourceForLines(doc.loaded.text, doc.loaded.model.lines, selection.first(), selection.last());
            copyToClipboard(state, text);
        },
        else => return false,
    }
    return true;
}

fn firstVisibleLine(geometry: *const PaneGeometry) u32 {
    return geometry.lineAt(geometry.body.y + 1.0) orelse 0;
}

fn copyToClipboard(state: *runtime.AppState, text: []const u8) void {
    const terminated = state.allocator.dupeSentinel(u8, text, 0) catch return;
    defer state.allocator.free(terminated);
    host.setClipboardText(terminated) catch {
        state.setSidebarNotice("Could not copy the selected lines.");
        return;
    };
    state.setSidebarNotice("Copied the selected lines.");
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (agent_prompt_popover.handleTextInput(state, text)) return true;
    const editor = focusedEditor(state) orelse return false;
    if (swallow_text_once) {
        swallow_text_once = false;
        if (std.ascii.eqlIgnoreCase(text, "e")) return true;
    }
    // An open prompt is modal for its pane.
    if (editor.buffer.close_prompt != null) return true;
    _ = editor.buffer.insert(text, platform_runtime.unixTimestampMs()) catch false;
    state.markDirty();
    return true;
}

pub fn wantsTextInput(state: *runtime.AppState) bool {
    return agent_prompt_popover.wantsTextInput() or focusedEditor(state) != null;
}

// ------------------------------------------------------------------
// Helpers
// ------------------------------------------------------------------

/// "12 B", "3.4 KB", "2.0 MB" (1024-based, matching web/mobile).
pub fn formatSize(buffer: []u8, bytes: u64) []const u8 {
    const value: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "";
    if (bytes < 1024 * 1024) return std.fmt.bufPrint(buffer, "{d:.1} KB", .{value / 1024.0}) catch "";
    if (bytes < 1024 * 1024 * 1024) return std.fmt.bufPrint(buffer, "{d:.1} MB", .{value / (1024.0 * 1024.0)}) catch "";
    return std.fmt.bufPrint(buffer, "{d:.1} GB", .{value / (1024.0 * 1024.0 * 1024.0)}) catch "";
}

fn tokenColor(kind: zig_dif.TokenKind) [4]f32 {
    return switch (kind) {
        .plain => theme.md.tok_plain,
        .keyword => theme.md.tok_keyword,
        .string => theme.md.tok_string,
        .number => theme.md.tok_number,
        .comment => theme.md.tok_comment,
        .type_name => theme.md.tok_type,
        .function_name => theme.md.tok_function,
        .property_name => theme.md.tok_property,
        .variable_name => theme.md.tok_variable,
        .constant_name => theme.md.tok_constant,
        .operator, .punctuation => theme.md.tok_punct,
    };
}

fn isBlank(text: []const u8) bool {
    for (text) |byte| if (byte != ' ') return false;
    return true;
}

fn isPrimaryModifierPressed(modifier_state: palette.event.Mods) bool {
    return modifier_state.primary();
}

fn isShiftPressed(modifier_state: palette.event.Mods) bool {
    return modifier_state.shift;
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn snap(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, fill: [4]f32, clip: palette.Rect) void {
    state.palette_overlay_batch.rectClipped(state.allocator, snap(rect), paletteColor(fill), clip) catch {};
}

fn queueRounded(state: *runtime.AppState, rect: palette.Rect, fill: [4]f32, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, snap(rect), paletteColor(fill), radius, clip) catch {};
}

fn queueRoleText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, fill: [4]f32, font_size: f32, role: palette.FontRole, clip: palette.Rect) void {
    if (value.len == 0) return;
    // Batches outlive this call; a reload can swap document memory before
    // the frame is drawn, so text is copied into the frame arena.
    const stable = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, rect, stable, paletteColor(fill), font_size, role, null, clip) catch {};
}

test "file viewer native markdown range selection extracts selected text and selects all" {
    const allocator = std.testing.allocator;
    const source = "# Heading\n\nAlpha beta gamma.\n";
    var view = try chat_markdown.buildBodyView(allocator, source);
    defer view.deinit(allocator);
    const width: f32 = 480.0;
    const last = try chat_markdown.lastSelectablePointInBody(allocator, view, width, markdownOptions());
    const full = (try extractMarkdownSelectionAlloc(allocator, view, width, .{
        .anchor = .{ .line_index = 0, .column = 0 },
        .focus = last,
    })).?;
    defer allocator.free(full);
    try std.testing.expect(std.mem.indexOf(u8, full, "Heading") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "Alpha beta gamma.") != null);
}

test "native file opens land in the active tabspace; edits save, guard closes and survive restarts" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const layout_ui = @import("layout.zig");
    const workspace_panes = @import("workspace_panes.zig");
    const native_state = @import("../state.zig");
    const workspace_tabs = runtime.workspace_tabs;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const tmp_path = path_buf[0..path_len];
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, tmp_path);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    const drafts_dir = try std.fs.path.join(allocator, &.{ tmp_path, "drafts" });
    defer allocator.free(drafts_dir);
    viewer.test_hold_requests = true;
    viewer.test_drafts_dir = drafts_dir;
    defer {
        viewer.test_hold_requests = false;
        viewer.test_drafts_dir = null;
        viewer.testResetRequests();
        edit_drag = null;
        banner_focus_visible = false;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    const home = "/tmp/verde-files-ws";
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_files", "Files", home, 0));
    state.project_controller.selected_index = 0;
    state.createThreadForProject(0);
    state.selectThreadForProject(0, 0);
    try viewer.testSetReadyRoots(&state, &.{.{ .id = "home", .name = "verde-files-ws", .path = home }});
    const layout = &state.project_controller.projects.items[0].workspace_layout;
    const alpha_pane = layout.visibleChatPaneIdForThread(0).?;
    const beta_pane = layout.visibleChatPaneIdForThread(1).?;
    const alpha_tab = workspace_tabs.tabIdForPane(layout, alpha_pane).?;
    const beta_tab = workspace_tabs.tabIdForPane(layout, beta_pane).?;
    _ = state.focusCurrentProjectWorkspacePane(alpha_pane);

    const W: f32 = 1600.0;
    const H: f32 = 960.0;
    const Helpers = struct {
        fn frame(s: *runtime.AppState) void {
            s.palette_overlay_batch.clear();
            layout_ui.renderRoot(s, W, H);
        }
        fn key(s: *runtime.AppState, code: palette.event.Keycode, mod: palette.event.Mods) bool {
            const event: palette.event.KeyEvent = .{ .key = code, .mod = mod };
            return handleKeyDown(s, &event);
        }
        fn tabCount(l: *const runtime.WorkspaceLayout) usize {
            var buf: [16]workspace_tabs.WorkspaceTab = undefined;
            return workspace_tabs.collect(l, &buf).len;
        }
        fn filePane(l: *const runtime.WorkspaceLayout, path: []const u8) runtime.WorkspacePaneId {
            return l.filePaneIdForPath(path).?;
        }
        fn lastRequest(kind: anytype) []const u8 {
            var index = viewer.test_requests.items.len;
            while (index > 0) {
                index -= 1;
                if (viewer.test_requests.items[index].kind == kind) return viewer.test_requests.items[index].params_json;
            }
            return "";
        }
        fn click(s: *runtime.AppState, pane_id: runtime.WorkspacePaneId, action: Action) !void {
            const geometry = geometryFor(pane_id) orelse return error.PaneNotDrawn;
            for (geometry.buttons[0..geometry.button_count]) |hit| {
                if (hit.action != action) continue;
                const x = hit.rect.x + hit.rect.w * 0.5;
                const y = hit.rect.y + hit.rect.h * 0.5;
                _ = workspace_panes.handlePaletteMouseButton(s, x, y, 1, true, false, false);
                _ = workspace_panes.handlePaletteMouseButton(s, x, y, 1, false, false, false);
                return;
            }
            return error.ButtonNotDrawn;
        }
    };
    const ctrl: palette.event.Mods = .{ .ctrl = true };
    const sha_a: [64]u8 = @splat('a');
    const sha_b: [64]u8 = @splat('b');
    const sha_c: [64]u8 = @splat('c');
    const sha_d: [64]u8 = @splat('d');

    // 1. A plain open (explorer click / chat link) splits into the ACTIVE
    //    tabspace as a preview; the next plain open reuses that pane.
    state.openFileInViewer(home ++ "/src/a.zig");
    const preview = Helpers.filePane(layout, home ++ "/src/a.zig");
    try std.testing.expectEqual(alpha_tab, workspace_tabs.tabIdForPane(layout, preview).?);
    try std.testing.expectEqual(@as(usize, 2), Helpers.tabCount(layout));
    try std.testing.expect(state.filePaneRef(preview).?.preview);
    state.openFileInViewer(home ++ "/src/b.zig");
    try std.testing.expectEqual(preview, Helpers.filePane(layout, home ++ "/src/b.zig"));
    try std.testing.expect(layout.filePaneIdForPath(home ++ "/src/a.zig") == null);
    Helpers.frame(&state);
    try viewer.testFinishRead(&state, preview, "const b = 1;\n", &sha_a);
    const chat_rect = workspace_panes.recordedPaneRect(alpha_pane).?;
    const preview_rect = workspace_panes.recordedPaneRect(preview).?;
    try std.testing.expect(preview_rect.x > chat_rect.x); // to the right of the chat

    // 2. Explicit placements: below the focused pane (same tabspace), and a
    //    tabspace of its own whose first content is the file.
    state.openFileInViewerWith(home ++ "/src/c.zig", .split_down);
    const below = Helpers.filePane(layout, home ++ "/src/c.zig");
    try std.testing.expectEqual(alpha_tab, workspace_tabs.tabIdForPane(layout, below).?);
    try std.testing.expect(!state.filePaneRef(below).?.preview);
    Helpers.frame(&state);
    const below_rect = workspace_panes.recordedPaneRect(below).?;
    try std.testing.expect(below_rect.y > workspace_panes.recordedPaneRect(preview).?.y);
    state.openFileInViewerWith(home ++ "/notes.md", .new_tab);
    const own_tab_pane = Helpers.filePane(layout, home ++ "/notes.md");
    try std.testing.expectEqual(@as(usize, 3), Helpers.tabCount(layout));
    var tab_buf: [16]workspace_tabs.WorkspaceTab = undefined;
    const tabs = workspace_tabs.collect(layout, &tab_buf);
    try std.testing.expectEqual(alpha_tab, tabs[0].id);
    try std.testing.expectEqual(beta_tab, tabs[1].id);
    try std.testing.expectEqual(workspace_tabs.tabIdForPane(layout, own_tab_pane).?, tabs[2].id);
    // Opening a file that already has a pane focuses it, never a duplicate.
    const pane_count = layout.panes.items.len;
    state.openFileInViewer(home ++ "/src/b.zig");
    try std.testing.expectEqual(pane_count, layout.panes.items.len);
    try std.testing.expectEqual(preview, layout.focused_pane_id.?);

    // 3. E edits in place (the E is not typed); typing marks it unsaved and
    //    pins the preview; Ctrl+S saves against the read's hash.
    Helpers.frame(&state);
    try std.testing.expect(Helpers.key(&state, .e, .{}));
    try std.testing.expect(handleTextInput(&state, "e"));
    const doc = state.fileViewerDocument(preview).?;
    const buffer = doc.edit.?;
    try std.testing.expectEqualStrings("const b = 1;\n", buffer.text());
    try std.testing.expect(!state.filePaneRef(preview).?.preview);
    try std.testing.expect(wantsTextInput(&state));
    try std.testing.expect(Helpers.key(&state, .end, .{}));
    try std.testing.expect(handleTextInput(&state, " // two"));
    try std.testing.expect(buffer.dirty);
    try std.testing.expect(state.fileViewerPaneUnsaved(0, preview));
    Helpers.frame(&state);
    try std.testing.expect(Helpers.key(&state, .s, ctrl));
    const write_params = Helpers.lastRequest(.write);
    try std.testing.expect(std.mem.indexOf(u8, write_params, "\"content\":\"const b = 1; // two\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, write_params, &sha_a) != null);
    try viewer.testFinishWrite(&state, preview, null, &sha_b);
    try std.testing.expect(!buffer.dirty);
    try std.testing.expectEqualStrings(&sha_b, &buffer.base_sha);

    // 4. Closing with unsaved edits asks; Escape cancels and the pane stays;
    //    "Don't save" closes it.
    try std.testing.expect(handleTextInput(&state, "!"));
    try std.testing.expect(!state.closeCurrentProjectWorkspacePane(preview));
    try std.testing.expect(layout.paneById(preview) != null);
    try std.testing.expect(buffer.close_prompt != null and buffer.close_prompt.? == .pane);
    Helpers.frame(&state);
    // The prompt is modal for its pane: typing does not reach the buffer.
    try std.testing.expect(handleTextInput(&state, "x"));
    try std.testing.expect(std.mem.indexOfScalar(u8, buffer.text(), 'x') == null);
    try std.testing.expect(Helpers.key(&state, .escape, .{}));
    try std.testing.expect(buffer.close_prompt == null);
    try std.testing.expect(!state.closeCurrentProjectWorkspacePane(preview));
    Helpers.frame(&state);
    try Helpers.click(&state, preview, .prompt_discard);
    try std.testing.expect(layout.paneById(preview) == null);

    // 5. A save that lost a race reports the conflict; Overwrite re-reads the
    //    disk hash and saves over it.
    _ = state.focusCurrentProjectWorkspacePane(below);
    Helpers.frame(&state);
    try viewer.testFinishRead(&state, below, "fn c() void {}\n", &sha_a);
    try std.testing.expect(state.beginFileViewerEdit(below));
    const below_buffer = state.fileViewerDocument(below).?.edit.?;
    // Ctrl+End lands on the empty line after the final newline.
    try std.testing.expect(Helpers.key(&state, .end, ctrl));
    try std.testing.expect(handleTextInput(&state, "\tfn d() void {}"));
    try std.testing.expectEqualStrings("fn c() void {}\n\tfn d() void {}", below_buffer.text());
    try std.testing.expect(Helpers.key(&state, .s, ctrl));
    try viewer.testFinishWrite(&state, below, "conflict", "");
    try std.testing.expectEqual(viewer.file_editor.SaveState.conflict, below_buffer.save_state);
    Helpers.frame(&state);
    try Helpers.click(&state, below, .prompt_overwrite);
    try viewer.testFinishRead(&state, below, "fn c() void { changed(); }\n", &sha_c);
    try std.testing.expect(std.mem.indexOf(u8, Helpers.lastRequest(.write), &sha_c) != null);
    try viewer.testFinishWrite(&state, below, null, &sha_d);
    try std.testing.expect(!below_buffer.dirty);
    try std.testing.expectEqual(viewer.file_editor.SaveState.idle, below_buffer.save_state);

    // 6. Unsaved edits survive a restart as a draft and come back marked
    //    unsaved; discarding them deletes the draft.
    try std.testing.expect(Helpers.key(&state, .home, ctrl));
    try std.testing.expect(handleTextInput(&state, "// draft\n"));
    state.flushFileDrafts();
    var drafts = try std.Io.Dir.cwd().openDir(std.testing.io, drafts_dir, .{ .iterate = true });
    var draft_count: usize = 0;
    {
        var it = drafts.iterate();
        while (try it.next(std.testing.io)) |_| draft_count += 1;
    }
    drafts.close(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), draft_count);
    viewer.testForgetDocuments(&state);
    Helpers.frame(&state);
    try viewer.testFinishRead(&state, below, "fn c() void {}\n\tfn d() void {}", &sha_d);
    const restored = state.fileViewerDocument(below).?.edit orelse return error.DraftNotRestored;
    try std.testing.expect(restored.dirty);
    try std.testing.expect(std.mem.startsWith(u8, restored.text(), "// draft\n"));
    try std.testing.expect(!restored.disk_changed);

    // 7. Closing the whole tabspace asks too; Save then closes it.
    try std.testing.expect(!state.closeWorkspaceTab(0, alpha_tab));
    try std.testing.expect(restored.close_prompt != null);
    Helpers.frame(&state);
    try Helpers.click(&state, below, .prompt_save);
    try viewer.testFinishWrite(&state, below, null, &sha_a);
    try std.testing.expect(layout.paneById(below) == null);
    try std.testing.expect(layout.paneById(alpha_pane) == null);
    try std.testing.expectEqual(@as(usize, 2), Helpers.tabCount(layout));
    // The saved draft is gone once the edits reached disk.
    drafts = try std.Io.Dir.cwd().openDir(std.testing.io, drafts_dir, .{ .iterate = true });
    defer drafts.close(std.testing.io);
    var remaining: usize = 0;
    var it = drafts.iterate();
    while (try it.next(std.testing.io)) |_| remaining += 1;
    try std.testing.expectEqual(@as(usize, 0), remaining);
}

test "an opened skill is read through its chat, read-only, and a late answer opens nothing" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const layout_ui = @import("layout.zig");
    const native_state = @import("../state.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    viewer.test_hold_requests = true;
    defer {
        viewer.test_hold_requests = false;
        viewer.testResetRequests();
        md_selection = null;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_skill", "Skills", "/tmp/verde-skill-ws", 0));
    state.project_controller.selected_index = 0;
    state.createThreadForProject(0);
    state.selectThreadForProject(0, 0);
    const layout = &state.project_controller.projects.items[0].workspace_layout;
    const chat_pane = layout.visibleChatPaneIdForThread(0).?;
    _ = state.focusCurrentProjectWorkspacePane(chat_pane);

    const skill_uses = native_state.skill_uses;
    const target: skill_uses.Target = .{ .profile_id = "local", .workspace_id = "ws_chat", .thread_id = "thr", .tool_call_id = "call/7", .name = "deploy", .open = .file };
    state.openSkillInViewer(target);
    const path = try skill_uses.panePathAlloc(allocator, target);
    defer allocator.free(path);
    const pane = layout.filePaneIdForPath(path).?;
    const doc = state.fileViewerDocument(pane).?;
    // The tab is there at once, titled by the skill, and asks by recorded
    // use: no path is sent and no workspace folder is needed.
    try std.testing.expectEqual(viewer.DocumentStatus.loading, doc.status);
    try std.testing.expectEqualStrings("deploy", doc.name());
    try std.testing.expectEqual(@as(usize, 1), viewer.test_requests.items.len);
    try std.testing.expect(viewer.test_requests.items[0].kind == .skill);
    try std.testing.expectEqualStrings("{\"workspace_id\":\"ws_chat\",\"local_thread_id\":\"thr\",\"tool_call_id\":\"call/7\",\"name\":\"deploy\"}", viewer.test_requests.items[0].params_json);

    // An answer to an older request changes nothing.
    try viewer.testFinishSkill(&state, "ws_skill", pane, path, "{\"result\":{\"name\":\"deploy\",\"path\":\"/s\",\"content\":\"old\"}}", 1);
    try std.testing.expect(!doc.has_content);
    try viewer.testFinishSkill(&state, "ws_skill", pane, path, "{\"result\":{\"name\":\"deploy\",\"path\":\"/srv/skills/deploy/SKILL.md\",\"content\":\"# Deploy\\n\\nShip it.\\n\"}}", 0);
    try std.testing.expectEqual(viewer.DocumentStatus.ready, doc.status);
    try std.testing.expectEqual(viewer.ContentKind.markdown, doc.loaded.kind);
    state.palette_overlay_batch.clear();
    layout_ui.renderRoot(&state, 1600.0, 960.0);
    const geometry = geometryFor(pane).?;
    var saw_text = false;
    var saw_folder = false;
    for (state.palette_overlay_batch.commands.items) |command| {
        if (command.kind != .text) continue;
        if (std.mem.indexOf(u8, command.text, "Ship it.") != null) saw_text = true;
        if (std.mem.indexOf(u8, command.text, "/srv/skills/deploy") != null) saw_folder = true;
    }
    try std.testing.expect(saw_text and saw_folder);
    for (geometry.buttons[0..geometry.button_count]) |hit| {
        try std.testing.expect(hit.action != .edit_inline and hit.action != .edit_neovim and hit.action != .open_external);
    }
    const edit_key: palette.event.KeyEvent = .{ .key = .e };
    _ = handleKeyDown(&state, &edit_key);
    try std.testing.expect(!state.beginFileViewerEdit(pane) and doc.edit == null);
    // Selecting and copying work as for any Markdown file.
    const all: palette.event.KeyEvent = .{ .key = .a, .mod = .{ .ctrl = true } };
    try std.testing.expect(handleKeyDown(&state, &all));
    try std.testing.expect(md_selection != null);

    // Opening it again reads the current text in the same tab; what the host
    // refuses replaces the text with its own sentence.
    state.openSkillInViewer(target);
    try std.testing.expectEqual(pane, layout.filePaneIdForPath(path).?);
    try std.testing.expectEqual(@as(usize, 2), viewer.test_requests.items.len);
    const cases = [_]struct { ?[]const u8, []const u8 }{
        .{ "{\"error\":{\"code\":\"forbidden\",\"message\":\"This skill belongs to a companion and opens only in its own chat.\"}}", "This skill belongs to a companion and opens only in its own chat." },
        .{ "{\"error\":{\"code\":\"not_found\",\"message\":\"This skill file is no longer there.\"}}", "This skill file is no longer there." },
        .{ "{\"error\":{\"code\":\"skill_too_large\",\"message\":\"SKILL.md is larger than 64 KB.\"}}", "SKILL.md is larger than 64 KB." },
        .{ "{\"error\":{\"code\":\"skill_unreadable\",\"message\":\"SKILL.md could not be read as text.\"}}", "SKILL.md could not be read as text." },
        .{ "{\"error\":{\"code\":\"unknown_method\",\"message\":\"x\"}}", @import("../daemon/features.zig").UPDATE_NEEDED_REASON },
        .{ null, "Could not reach this chat's device." },
    };
    for (cases) |case| {
        try viewer.testFinishSkill(&state, "ws_skill", pane, path, case[0], 0);
        try std.testing.expectEqual(viewer.DocumentStatus.failed, doc.status);
        try std.testing.expectEqualStrings(case[1], doc.message);
        try std.testing.expect(!doc.has_content);
        // The error screen offers only Retry, centred.
        state.palette_overlay_batch.clear();
        layout_ui.renderRoot(&state, 1600.0, 960.0);
        const failed = geometryFor(pane).?;
        var retry: ?palette.Rect = null;
        for (failed.buttons[0..failed.button_count]) |hit| {
            try std.testing.expect(hit.action != .open_external);
            if (hit.action == .retry) retry = hit.rect;
        }
        try std.testing.expectApproxEqAbs(failed.body.x + failed.body.w * 0.5, retry.?.x + retry.?.w * 0.5, 0.5);
        for (state.palette_overlay_batch.commands.items) |command| {
            if (command.kind == .text) try std.testing.expect(std.mem.indexOf(u8, command.text, "Open externally") == null);
        }
    }

    // Closed before the answer came: nothing opens and focus stays put.
    state.reloadFileViewerDocument(pane);
    _ = state.closeWorkspacePane(0, pane);
    _ = state.focusCurrentProjectWorkspacePane(chat_pane);
    const panes_before = layout.panes.items.len;
    try viewer.testFinishSkill(&state, "ws_skill", pane, path, "{\"result\":{\"name\":\"deploy\",\"path\":\"/s\",\"content\":\"late\"}}", 0);
    state.pollFileViewer();
    try std.testing.expectEqual(panes_before, layout.panes.items.len);
    try std.testing.expectEqual(chat_pane, layout.focused_pane_id.?);
}
