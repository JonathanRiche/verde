//! Files tab of the companion right panel: the files and media shared in the
//! companion's chat, newest first, behind three filter chips.
//!
//! Rows open what the chat opens for the same thing, and thumbnails are the
//! chat's own (`media_previews`), asked for on-screen rows only. Daemon calls
//! live in `state/companion_files.zig`. Controls register as `shared_file_row`
//! (index in the list), `shared_file_filter` (index = `Filter`) and
//! `shared_file_retry`; one layout feeds hits, keyboard stops and drawing.

const std = @import("std");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const chat_panel = @import("chat_panel.zig");
const companion_ui = @import("companion.zig");
const controller = @import("../state/companion_controller.zig");
const media_previews = @import("../state/media_previews.zig");
const store = @import("../state/companion_files.zig");
const draw = @import("companion_rules_panel.zig");
const file_icons = @import("file_icons.zig");
const file_viewer = @import("file_viewer.zig");
const runtime = @import("runtime.zig");
const skills_panel = @import("companion_skills_panel.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

// Geometry tokens (CSS px, times the display scale).
const GAP: f32 = 8.0;
const CHIP_H: f32 = 26.0;
const THUMB: f32 = 56.0;
const ROW_PAD: f32 = 6.0;
const ROW_GAP: f32 = 2.0;
const ROW_H: f32 = THUMB + ROW_PAD * 2.0;
const NAME_FONT: f32 = 13.0;
const NAME_H: f32 = 19.0;
const TEXT_FONT: f32 = 12.0;
const TEXT_H: f32 = 16.0;
/// Below the last row: "Loading more", or an error with Retry.
const TAIL_H: f32 = 64.0;

const FILTERS = std.enums.values(store.Filter);

var filter: store.Filter = .all;
var scroll_y: f32 = 0.0;
/// The companion was working in the last frame.
var was_working: bool = false;

/// Drops everything (tests).
pub fn reset() void {
    filter = .all;
    scroll_y = 0.0;
    was_working = false;
}

// ---- per frame -------------------------------------------------------------------------

/// Once per frame. `shown` is true while the Files tab is on screen.
pub fn tick(state: *runtime.AppState, shown: bool) void {
    const companion = &state.companion_controller;
    const wanted = skills_panel.activeTarget(state);
    if (!store.target().eql(&wanted)) {
        filter = .all;
        scroll_y = 0.0;
    }
    // A finished reply may have shared something; someone reading further down
    // keeps their place instead.
    const working = companion.presentation.working;
    if (shown and was_working and !working and scroll_y == 0.0) store.requestRefresh();
    was_working = working;
    if (shown and store.loaded() and store.hasMore() and endReached(companion_ui.filesTabBody(state), state)) store.requestMore();

    // Rows move when a new list lands; the keyboard stays on its file.
    const focused = if (companion.main_focus) |focus| focus.action == .shared_file_row and focus.index < store.files().len else false;
    const key = if (focused) std.hash.Wyhash.hash(0, store.files()[companion.main_focus.?.index].key) else 0;
    if (!store.tick(.{
        .pref_path = if (@import("builtin").is_test) "" else state.storage.pref_path,
        .service = state.runtime_service,
        .now_ms = platform_runtime.unixTimestampMs(),
    }, wanted, filter, shown)) return;
    state.markDirty();
    if (!focused) return;
    companion.main_focus.?.index = for (store.files(), 0..) |*file, index| {
        if (std.hash.Wyhash.hash(0, file.key) == key) break index;
    } else 0;
}

/// Also true while the rows so far (maybe none) leave room on screen.
fn endReached(body: palette.Rect, state: *runtime.AppState) bool {
    if (body.h <= 0.0) return false;
    const view = layout(state, body);
    return view.tail.y < view.list.y + view.list.h * 1.5;
}

// ---- actions ---------------------------------------------------------------------------

pub fn isControl(action: controller.HitAction) bool {
    return action == .shared_file_row or action == .shared_file_filter or action == .shared_file_retry;
}

/// A click, or Enter/Space on the control's keyboard stop.
pub fn activate(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    switch (action) {
        .shared_file_row => if (index < store.files().len) open(state, &store.files()[index]),
        .shared_file_filter => if (index < FILTERS.len) setFilter(FILTERS[index]),
        .shared_file_retry => store.retry(),
        else => {},
    }
    state.markDirty();
}

fn setFilter(value: store.Filter) void {
    if (filter == value) return;
    filter = value;
    scroll_y = 0.0;
}

/// Left/Right on the chips, which are one keyboard stop.
pub fn moveFilter(forward: bool) void {
    const index: usize = @backingInt(filter);
    setFilter(FILTERS[if (forward) @min(index + 1, FILTERS.len - 1) else index -| 1]);
}

/// Up/Down on a row move to the next one that opens.
pub fn moveRow(state: *runtime.AppState, body: palette.Rect, down: bool) void {
    const companion = &state.companion_controller;
    var index = (companion.main_focus orelse return).index;
    while (true) {
        if (if (down) index + 1 >= store.files().len else index == 0) return;
        index = if (down) index + 1 else index - 1;
        if (opens(&store.files()[index])) break;
    }
    companion.main_focus = .{ .action = .shared_file_row, .index = index, .rect = rowRect(layout(state, body).list, index) };
}

/// Files of a companion on a paired machine are not on this one, so nothing
/// here can show or open them (and the same path here is another file).
fn isLocal() bool {
    return store.target().host.isEmpty();
}

fn opens(file: *const store.File) bool {
    if (!isLocal() or file.missing or file.source.len == 0) return false;
    // As in the chat: of attached files only videos have a player.
    return file.kind != .attachment or file.media == .video;
}

fn open(state: *runtime.AppState, file: *const store.File) void {
    if (!opens(file)) return;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    switch (file.kind) {
        .path => state.openTranscriptFileReferenceWith(file.source, if (file.media == .video) .system_handler else .default),
        .image => state.openImageModal(file.source),
        .attachment => if (preview(state, file)) |entry| chat_panel.openMediaTile(state, entry),
    }
}

/// The chat's preview of `file`; a row on screen only.
fn preview(state: *runtime.AppState, file: *const store.File) ?*media_previews.Entry {
    const media = file.media orelse return null;
    if (!isLocal() or file.missing or file.source.len == 0) return null;
    const now_ms = platform_runtime.unixTimestampMs();
    const previews = &state.media_previews;
    if (file.kind == .attachment) return previews.touchStored(state.storage.pref_path, file.source, media, storedName(file.name), now_ms);
    const attachment_protocol = @import("headless").attachment_protocol;
    if (attachment_protocol.referenceAttachmentId(file.source)) |id| return previews.touchStored(state.storage.pref_path, id, media, file.name, now_ms);
    return previews.touch(file.source, std.fs.path.dirname(file.source) orelse return null, media, now_ms);
}

/// The name becomes a file name when the video is opened.
fn storedName(name: []const u8) []const u8 {
    return if (@import("headless").attachment_protocol.isValidAttachmentName(name)) name else "Video";
}

// ---- layout ----------------------------------------------------------------------------

const Layout = struct {
    chips: [FILTERS.len]palette.Rect,
    labels: [FILTERS.len][]const u8,
    /// Where the files are, for a companion on a paired machine.
    note: []const u8,
    note_rect: palette.Rect,
    /// Set while the last request failed.
    failure_rect: ?palette.Rect,
    retry_rect: palette.Rect,
    /// The scrolling part, and the rows in it that are on screen.
    list: palette.Rect,
    first: usize,
    end: usize,
    tail: palette.Rect,
};

fn layout(state: *runtime.AppState, body: palette.Rect) Layout {
    const s = theme.displayScaleFactor();
    var view: Layout = undefined;
    const name = state.companion_controller.identity.name.slice();
    view.labels = .{ "All", draw.truncate(state, .ui_bold, draw.BUTTON_FONT * s, @max(body.w - 24.0 * s, 0.0), draw.frameText(state, "From {s}", .{name})), "From you" };
    var x = body.x;
    var y = body.y;
    for (&view.chips, view.labels) |*chip, label| {
        const w = text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * s, label) + 22.0 * s;
        if (x > body.x and x + w > body.x + body.w) {
            x = body.x;
            y += (CHIP_H + 6.0) * s;
        }
        chip.* = .{ .x = x, .y = y, .w = w, .h = CHIP_H * s };
        x += w + 6.0 * s;
    }
    y += (CHIP_H + GAP) * s;
    view.note = "";
    view.note_rect = .{};
    if (!isLocal()) if (state.companion_roster.activeConst()) |active| {
        view.note = draw.frameText(state, "These files are on {s}. Open them in Verde there or on your phone.", .{active.hostLabelSlice()});
        view.note_rect = .{ .x = body.x, .y = y, .w = body.w, .h = TEXT_H * 2.0 * s };
        y += (TEXT_H * 2.0 + GAP) * s;
    };
    view.failure_rect = null;
    view.retry_rect = .{};
    const failed = store.failure().len > 0;
    if (failed and !store.failedMore()) y = placeFailure(&view, body, y);
    view.list = .{ .x = body.x, .y = y, .w = body.w, .h = @max(body.y + body.h - y, 0.0) };
    const count: f32 = @floatFromInt(store.files().len);
    const tail_h: f32 = if (failed and store.failedMore() or store.hasMore()) TAIL_H * s else 0.0;
    const rows_h = count * (ROW_H + ROW_GAP) * s;
    scroll_y = std.math.clamp(scroll_y, 0.0, @max(rows_h + tail_h - view.list.h, 0.0));
    view.tail = .{ .x = body.x, .y = y + rows_h - scroll_y, .w = body.w, .h = tail_h };
    if (failed and store.failedMore()) _ = placeFailure(&view, body, view.tail.y + 4.0 * s);
    const step = (ROW_H + ROW_GAP) * s;
    view.first = @min(@as(usize, @intFromFloat(scroll_y / step)), store.files().len);
    view.end = @min(@as(usize, @intFromFloat((scroll_y + view.list.h) / step)) + 1, store.files().len);
    return view;
}

fn placeFailure(view: *Layout, body: palette.Rect, y: f32) f32 {
    const s = theme.displayScaleFactor();
    view.failure_rect = .{ .x = body.x, .y = y, .w = body.w, .h = TEXT_H * s };
    const w = text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * s, "Retry") + 18.0 * s;
    view.retry_rect = .{ .x = body.x, .y = y + (TEXT_H + 6.0) * s, .w = w, .h = CHIP_H * s };
    return view.retry_rect.y + view.retry_rect.h + GAP * s;
}

fn rowRect(list: palette.Rect, index: usize) palette.Rect {
    const s = theme.displayScaleFactor();
    return .{ .x = list.x, .y = list.y - scroll_y + @as(f32, @floatFromInt(index)) * (ROW_H + ROW_GAP) * s, .w = list.w, .h = ROW_H * s };
}

/// Text shown instead of the tab; null when there is a list to show.
fn unavailable(state: *runtime.AppState) ?[]const u8 {
    const active = state.companion_roster.activeConst() orelse return "Choose a companion to see its files.";
    if (active.is_remote and store.target().isEmpty()) return "This companion's home device is not connected.";
    if (store.supported()) return null;
    if (active.is_remote) return draw.frameText(state, "Update Verde on {s} to see shared files.", .{active.hostLabelSlice()});
    return "Update Verde on this machine to see shared files.";
}

/// Registers hits (clipped to what is on screen) and keyboard stops: the
/// chips as one, the rows on screen, the one after them so Tab goes on, and
/// the focused row wherever it is.
pub fn registerHits(state: *runtime.AppState, body: palette.Rect) void {
    if (unavailable(state) != null) return;
    const companion = &state.companion_controller;
    const view = layout(state, body);
    for (view.chips, 0..) |chip, index| companion.addIndexedHit(draw.intersect(chip, body), .shared_file_filter, index);
    draw.addStop(companion, view.chips[@backingInt(filter)], .shared_file_filter, 0);
    const failed = view.failure_rect != null;
    if (failed and !store.failedMore()) draw.addControl(companion, view.retry_rect, .shared_file_retry, 0);
    const focused: ?usize = if (companion.main_focus) |focus| (if (focus.action == .shared_file_row) focus.index else null) else null;
    var beyond = false;
    for (store.files(), 0..) |*file, index| {
        if (!opens(file)) continue;
        const on_screen = index >= view.first and index < view.end;
        const next = index >= view.end and !beyond;
        if (next) beyond = true;
        if (!on_screen and !next and focused != index) continue;
        const rect = rowRect(view.list, index);
        companion.addIndexedHit(draw.intersect(rect, view.list), .shared_file_row, index);
        draw.addStop(companion, rect, .shared_file_row, index);
    }
    if (failed and store.failedMore()) {
        companion.addIndexedHit(draw.intersect(view.retry_rect, view.list), .shared_file_retry, 0);
        draw.addStop(companion, view.retry_rect, .shared_file_retry, 0);
    }
}

/// Scrolls a row or Retry focused with the keyboard into view.
pub fn revealFocus(state: *runtime.AppState, body: palette.Rect, action: controller.HitAction, rect: palette.Rect) void {
    if (action != .shared_file_row and !(action == .shared_file_retry and store.failedMore())) return;
    const list = layout(state, body).list;
    const margin = 4.0 * theme.displayScaleFactor();
    if (rect.y < list.y) scroll_y = @max(scroll_y - (list.y - rect.y + margin), 0.0) else if (rect.y + rect.h > list.y + list.h) scroll_y += rect.y + rect.h - (list.y + list.h) + margin;
}

pub fn scrollBy(delta: f32) void {
    scroll_y = @max(scroll_y + delta, 0.0);
}

// ---- drawing ---------------------------------------------------------------------------

pub fn render(state: *runtime.AppState, body: palette.Rect) void {
    if (unavailable(state)) |text| return draw.panelMessage(state, body, text);
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    const view = layout(state, body);
    for (view.chips, view.labels, FILTERS) |chip, label, value| draw.panelChip(state, chip, label, value == filter, body);
    drawLines(state, view.note_rect, view.note, chrome.text_muted, body);
    if (view.failure_rect) |rect| {
        const clip = if (store.failedMore()) view.list else body;
        draw.drawText(state, rect, draw.truncate(state, .ui, TEXT_FONT * s, rect.w, store.failure()), draw.toneColor(.danger), TEXT_FONT * s, .ui, clip);
        draw.panelButton(state, view.retry_rect, "Retry", .normal, clip);
    }
    if (store.files().len == 0) {
        if (store.failure().len > 0) return;
        // Pages may hold only rows that are hidden here: keep reading first.
        if (!store.loaded() or store.hasMore()) return draw.panelMessage(state, view.list, "Loading files…");
        const name = state.companion_controller.identity.name.slice();
        return switch (filter) {
            .all => companion_ui.renderTabEmpty(state, view.list, "No files yet", "Files and media shared in this chat show up here."),
            .companion => companion_ui.renderTabEmpty(state, view.list, draw.frameText(state, "Nothing from {s} yet", .{name}), ""),
            .user => companion_ui.renderTabEmpty(state, view.list, "Nothing from you yet", ""),
        };
    }
    for (view.first..view.end) |index| renderRow(state, &store.files()[index], rowRect(view.list, index), view.list);
    if (store.hasMore() and view.failure_rect == null) draw.drawText(state, .{ .x = view.tail.x, .y = view.tail.y + GAP * s, .w = view.tail.w, .h = TEXT_H * s }, "Loading more…", chrome.text_muted, TEXT_FONT * s, .ui, view.list);
}

// Thumbnail or file icon, then the name over who, type, size and time.
fn renderRow(state: *runtime.AppState, file: *const store.File, row: palette.Rect, clip: palette.Rect) void {
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    const mouse = &state.transcript_controller;
    if (opens(file) and state.companion_controller.menu == .none and draw.contains(draw.intersect(row, clip), mouse.palette_mouse_x, mouse.palette_mouse_y))
        draw.panel(state, row, draw.opaqueOver(chrome.surface, chrome.menu_hover), draw.opaqueOver(chrome.surface, chrome.menu_hover), theme.ui.RADIUS_MD * s, clip);
    const pad = ROW_PAD * s;
    const thumb = draw.snapped(.{ .x = row.x + pad, .y = row.y + pad, .w = THUMB * s, .h = THUMB * s });
    const entry = preview(state, file);
    if (entry) |value| state.media_previews.want(value);
    const texture = if (entry) |value| value.texture else null;
    const pictured = texture != null and texture.?.valid;
    const plain_video = !pictured and entry != null and entry.?.status == .plain;
    const back = if (pictured or plain_video) [4]f32{ 0.07, 0.08, 0.09, 1.0 } else draw.opaqueOver(chrome.surface, theme.withAlpha(chrome.text, if (file.missing) 5 else 10));
    draw.panel(state, thumb, back, chrome.hairline, theme.ui.RADIUS_MD * s, clip);
    if (pictured) {
        renderPicture(state, texture.?, thumb, clip);
    } else if (!plain_video) {
        const icon = file_icons.forFile(file.name);
        const font = 24.0 * s;
        const w = text_measure.textWidth(.icon, font, icon.glyph);
        const tint = if (file.missing) theme.withAlpha(chrome.text_subtle, 130) else theme.legibleOn(icon.color, chrome.surface);
        draw.drawText(state, .{ .x = thumb.x + (thumb.w - w) * 0.5, .y = thumb.y + (thumb.h - font * 1.3) * 0.5, .w = w + 1.0, .h = font * 1.3 }, icon.glyph, tint, font, .icon, clip);
    }
    if (file.media == .video and (pictured or plain_video)) renderPlayBadge(state, thumb, clip);

    const x = thumb.x + thumb.w + 10.0 * s;
    const w = @max(row.x + row.w - pad - x, 0.0);
    const detail = detailText(state, file);
    var ranges: [3]draw.Range = undefined;
    const lines: f32 = @floatFromInt(@min(draw.wrap(detail, w, .ui, TEXT_FONT * s, &ranges, true), 2));
    const top = row.y + (row.h - (NAME_H + TEXT_H * lines) * s) * 0.5;
    draw.drawText(state, .{ .x = x, .y = top, .w = w, .h = NAME_H * s }, draw.truncate(state, .ui_bold, NAME_FONT * s, w, file.name), if (file.missing) chrome.text_subtle else chrome.text, NAME_FONT * s, .ui_bold, clip);
    drawLines(state, .{ .x = x, .y = top + NAME_H * s, .w = w, .h = TEXT_H * 2.0 * s }, detail, if (file.missing) chrome.text_subtle else chrome.text_muted, clip);
}

/// The middle of the picture, filling the square inside its border.
fn renderPicture(state: *runtime.AppState, texture: @FieldType(media_previews.Entry, "texture"), thumb: palette.Rect, clip: palette.Rect) void {
    const visible = draw.intersect(thumb, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0 or texture.width <= 0 or texture.height <= 0) return;
    const inset = theme.ui.hairlineWidth();
    const w: f32 = @floatFromInt(texture.width);
    const h: f32 = @floatFromInt(texture.height);
    const side = @min(w, h);
    state.palette_overlay_batch.image(
        state.allocator,
        .{ .x = thumb.x + inset, .y = thumb.y + inset, .w = thumb.w - inset * 2.0, .h = thumb.h - inset * 2.0 },
        palette.TextureId.init(texture.texture_id),
        .{ .x = (w - side) * 0.5 / w, .y = (h - side) * 0.5 / h, .w = side / w, .h = side / h },
        palette.Color.white,
        visible,
    ) catch {};
}

fn renderPlayBadge(state: *runtime.AppState, thumb: palette.Rect, clip: palette.Rect) void {
    const visible = draw.intersect(thumb, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    const size = @round(24.0 * theme.displayScaleFactor());
    const cx = thumb.x + thumb.w * 0.5;
    const cy = thumb.y + thumb.h * 0.5;
    const batch = &state.palette_overlay_batch;
    batch.roundedRectClipped(state.allocator, draw.snapped(.{ .x = cx - size * 0.5, .y = cy - size * 0.5, .w = size, .h = size }), .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.6 }, size * 0.5, visible) catch {};
    const reach = size * 0.2;
    const left = cx - reach * 0.7;
    batch.triangleClipped(state.allocator, .{ .x = left, .y = cy - reach }, .{ .x = left, .y = cy + reach }, .{ .x = left + reach * 1.8, .y = cy }, .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 0.96 }, visible) catch {};
}

/// Up to two wrapped lines; more text ends in an ellipsis.
fn drawLines(state: *runtime.AppState, area: palette.Rect, text: []const u8, fill: [4]f32, clip: palette.Rect) void {
    if (text.len == 0) return;
    const s = theme.displayScaleFactor();
    var ranges: [2]draw.Range = undefined;
    const count = draw.wrap(text, area.w, .ui, TEXT_FONT * s, &ranges, true);
    for (ranges[0..count], 0..) |range, index| {
        const line = draw.truncate(state, .ui, TEXT_FONT * s, area.w, text[range.start..range.end]);
        draw.drawText(state, .{ .x = area.x, .y = area.y + @as(f32, @floatFromInt(index)) * TEXT_H * s, .w = area.w, .h = TEXT_H * s }, line, fill, TEXT_FONT * s, .ui, clip);
    }
}

/// "Hazel · PNG · 120.0 KB · 2h ago · Earlier conversation", without what is
/// not known.
fn detailText(state: *runtime.AppState, file: *const store.File) []const u8 {
    var size_buffer: [24]u8 = undefined;
    var type_buffer: [8]u8 = undefined;
    const who = switch (file.shared_by) {
        .companion => state.companion_controller.identity.name.slice(),
        .user => "You",
        .other => file.sender_name,
    };
    const parts = if (file.missing) [_][]const u8{ who, "No longer available", "", "", "" } else [_][]const u8{
        who,
        typeLabel(&type_buffer, file.mime, file.name),
        if (file.size) |size| file_viewer.formatSize(&size_buffer, size) else "",
        if (file.shared_at_ms) |at| draw.ago(state, at) else "",
        if (file.earlier) "Earlier conversation" else "",
    };
    var text: []const u8 = "";
    for (parts) |part| if (part.len > 0) {
        text = if (text.len == 0) draw.frameText(state, "{s}", .{part}) else draw.frameText(state, "{s} · {s}", .{ text, part });
    };
    return text;
}

/// The extension, else the kind of content ("PDF"); empty when unknown.
fn typeLabel(buffer: *[8]u8, mime: []const u8, name: []const u8) []const u8 {
    const extension = std.fs.path.extension(name);
    const wanted = if (std.mem.eql(u8, mime, "application/pdf"))
        "pdf"
    else if (extension.len > 1 and extension.len <= 7)
        extension[1..]
    else if (std.mem.indexOfScalar(u8, mime, '/')) |slash|
        mime[slash + 1 ..][0..@min(mime.len - slash - 1, 6)]
    else
        "";
    for (wanted) |byte| if (!std.ascii.isAlphanumeric(byte)) return "";
    return std.ascii.upperString(buffer, wanted);
}
