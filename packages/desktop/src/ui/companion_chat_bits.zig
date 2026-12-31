//! Companion bits inside a workspace chat (Companions v2 R2.2 §5): the
//! "Companions here" strip under the chat header, with a chip per companion
//! that has crew in this workspace ("Juniper · 1 chat"), the session's
//! "Asked <Name>" chips for this chat, and "<Name> can't work here (limited
//! to …)" for out-of-scope companions. Chips open that companion.
//!
//! Keyboard: F6 from the focused chat's composer moves focus onto its strip
//! chips (Tab/Shift+Tab and Left/Right move, Enter/Space open, Escape or F6
//! return to the composer). The chat header has no Tab chain of its own, so
//! the strip owns this small one.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const companion_ui = @import("companion.zig");
const crew_exchange = @import("crew_exchange.zig");
const skill_use_chips = @import("skill_use_chips.zig");
const composer_mentions = @import("../state/composer_mentions.zig");

/// Strip height in CSS px (mockup `.here`: 8px padding around 20px chips).
const STRIP_H_CSS: f32 = 36.0;
const CHIP_H_CSS: f32 = 24.0;
const MAX_HITS: usize = 512;
const MAX_ASKED_CHIPS: usize = 3;

/// Strip chips, the header's "↩ Back to <Name>" pill, and the buttons of a
/// companion thread's inline transcript items (`companion_transcript`).
/// `skill_use` is a "🧩 Using skill" chip of any chat (`skill_use_chips`).
/// `exchange` is a folded companion ↔ crew exchange's line (`crew_exchange`);
/// its index is the exchange's key.
/// `delegation` is a "Delegated to Moss" line (index = message index): a stop
/// for the keyboard only, the pointer selects its text.
/// `change` is a Remembered chip's "🧠 Remembered" label (R10: opens what changed).
pub const HitKind = enum { here, asked, back, crew, undo, approve, deny, open_chat, self_tool, live_status, reaction, react_add, rule, change, skill_use, exchange, delegation };

pub const Hit = struct {
    rect: palette.Rect,
    kind: HitKind,
    /// Roster index (here, asked, back) or the transcript item's index.
    index: usize,
    /// Drawn in the pane that owns the live composer (keyboard stops).
    live: bool = false,
    /// Visible part for transcript items (they scroll); null for chrome.
    clip: ?palette.Rect = null,

    fn visibleRect(self: Hit) palette.Rect {
        const clip = self.clip orelse return self.rect;
        const x = @max(self.rect.x, clip.x);
        const y = @max(self.rect.y, clip.y);
        return .{ .x = x, .y = y, .w = @max(@min(self.rect.x + self.rect.w, clip.x + clip.w) - x, 0.0), .h = @max(@min(self.rect.y + self.rect.h, clip.y + clip.h) - y, 0.0) };
    }
};

var hits: [MAX_HITS]Hit = undefined;
var hit_count: usize = 0;

/// Keyboard focus on a live strip chip, by identity; null while the
/// keyboard is elsewhere. Only set by keys, so the ring shows with it.
pub const Focus = struct { kind: HitKind, index: usize };
var keyboard_focus: ?Focus = null;

/// Cleared with the chat header hits at the start of each workspace pass.
pub fn resetHits() void {
    hit_count = 0;
    skill_use_chips.resetFrame();
}

pub fn chipHits() []const Hit {
    return hits[0..hit_count];
}

/// Adds a hit (and keyboard stop when `live`) for chrome outside the strip.
pub fn registerHit(hit: Hit) void {
    if (hit_count == MAX_HITS) return;
    hits[hit_count] = hit;
    hit_count += 1;
}

/// The header's "↩ Back to <Name>" pill: a click target there already; this
/// makes it the first keyboard stop of the live pane and draws its ring.
pub fn registerBackPill(state: *runtime.AppState, rect: palette.Rect, companion_index: usize, live: bool) void {
    if (rect.w <= 0.0) return;
    const start = hit_count;
    registerHit(.{ .rect = rect, .kind = .back, .index = companion_index, .live = live });
    if (live) drawFocusRing(state, hits[start..hit_count]);
}

/// Draws the ring for a live transcript item stop (they register mid-pass).
/// Skill chips draw their own: live rows come after this pass.
pub fn drawItemFocusRing(state: *runtime.AppState) void {
    for (hits[0..hit_count]) |hit| {
        if (hit.clip != null and hit.kind != .skill_use) drawHitFocusRing(state, hit);
    }
}

pub fn drawHitFocusRing(state: *runtime.AppState, hit: Hit) void {
    if (hit.live) drawFocusRing(state, &.{hit});
}

/// What the strip shows for the chat being rendered.
pub const Content = struct {
    here: companion_ui.Here = .{},
    asked: [MAX_ASKED_CHIPS]usize = undefined,
    asked_count: usize = 0,

    pub fn empty(self: *const Content) bool {
        return self.here.count == 0 and self.asked_count == 0;
    }
};

/// Strip content for the chat `state.currentThread()` (chat panes select
/// their thread while rendering). Empty with companions off, in the
/// Companions workspace or a companion's own chat.
pub fn content(state: *runtime.AppState) Content {
    var out: Content = .{};
    if (!state.isCompanionEnabled() or state.companion_roster.count == 0) return out;
    if (state.project_controller.projects.items.len == 0) return out;
    const workspace_id = state.currentProject().id;
    const thread = state.currentThread();
    const thread_id: []const u8 = if (thread.committed) thread.local_thread_id else "";
    if (composer_mentions.isCompanionChat(&state.companion_roster, workspace_id, thread_id)) return out;
    const raw_here = companion_ui.companionsHere(state, workspace_id);
    // Ordinary chats drop the generic "Companions here · Juniper · N chats"
    // sub-header (it duplicates the sidebar). Keep only per-chat context:
    // out-of-scope warnings and "Asked <Name>" chips.
    for (raw_here.entries[0..raw_here.count]) |entry| {
        if (!entry.blocked) continue;
        out.here.entries[out.here.count] = entry;
        out.here.count += 1;
    }
    var ids: [MAX_ASKED_CHIPS][]const u8 = undefined;
    const asked = composer_mentions.askedFrom(workspace_id, thread_id, &ids);
    for (ids[0..asked]) |id| {
        const index = state.companion_roster.indexForId(id) orelse continue;
        out.asked[out.asked_count] = index;
        out.asked_count += 1;
    }
    return out;
}

/// Height the chat pane gives the strip (zero when it has nothing to show).
pub fn stripHeight(state: *runtime.AppState) f32 {
    const shown = content(state);
    return if (shown.empty()) 0.0 else theme.scaledUi(STRIP_H_CSS);
}

/// Strip: "Companions here" + crew chips, "Asked <Name>" chips, then the
/// out-of-scope note right-aligned when it fits.
pub fn renderStrip(state: *runtime.AppState, rect: palette.Rect, live: bool) void {
    const shown = content(state);
    if (shown.empty()) return;
    const first_hit = hit_count;
    defer {
        for (hits[first_hit..hit_count]) |*hit| hit.live = live;
        if (live) drawFocusRing(state, hits[first_hit..hit_count]);
    }
    const fill = theme.mix(theme.ui.surfaceCanvas(), theme.COLOR_WHITE, 0.03);
    queueRect(state, rect, color(fill));
    const stroke = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = rect.x, .y = @round(rect.y + rect.h) - stroke, .w = rect.w, .h = stroke }, color(theme.ui.dividerColor()));

    const font = theme.scaledUi(12.5);
    const chip_h = theme.scaledUi(CHIP_H_CSS);
    const gap = theme.scaledUi(8.0);
    const pad_x = theme.scaledUi(28.0);
    const right = rect.x + rect.w - pad_x;
    const chip_y = rect.y + (rect.h - chip_h) * 0.5;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const mouse_ok = state.transcript_controller.palette_mouse_in_workspace;
    const arena = state.palette_frame_text_arena.allocator();
    var x = rect.x + pad_x;

    var crew_here = false;
    for (shown.here.entries[0..shown.here.count]) |entry| if (!entry.blocked) {
        crew_here = true;
    };
    if (crew_here) {
        const label = "Companions here";
        const w = textWidth(font, label);
        if (x + w <= right) queueLabel(state, .{ .x = x, .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = w + 1.0, .h = font * 1.4 }, label, color(theme.COLOR_WHITE), font, rect);
        x += w + gap * 1.5;
    }
    for (shown.here.entries[0..shown.here.count]) |entry| {
        if (entry.blocked) continue;
        const label = std.fmt.allocPrint(arena, "{s} · {d} chat{s}", .{ entry.name, entry.chats, if (entry.chats == 1) "" else "s" }) catch continue;
        x = chip(state, x, chip_y, right, .here, entry.index, label, entry.appearance, rect, mouse_ok, mx, my) orelse break;
    }
    for (shown.asked[0..shown.asked_count]) |index| {
        const companion = &state.companion_roster.entries[index];
        const label = std.fmt.allocPrint(arena, "Asked {s}", .{companion.name.slice()}) catch continue;
        x = chip(state, x, chip_y, right, .asked, index, label, companion.appearance(), rect, mouse_ok, mx, my) orelse break;
    }
    for (shown.here.entries[0..shown.here.count]) |entry| {
        if (!entry.blocked) continue;
        const note = std.fmt.allocPrint(arena, "{s} can't work here (limited to {s})", .{ entry.name, entry.limited_to }) catch break;
        const note_font = theme.scaledUi(11.5);
        const w = textWidth(note_font, note);
        if (right - w < x + gap) break;
        queueLabel(state, .{ .x = right - w, .y = rect.y + (rect.h - note_font * 1.4) * 0.5, .w = w + 1.0, .h = note_font * 1.4 }, note, color(theme.COLOR_TEXT_SUBTLE), note_font, rect);
        break;
    }
}

/// One pill chip (avatar + label); returns the next x, or null when it no
/// longer fits.
fn chip(state: *runtime.AppState, x: f32, y: f32, right: f32, kind: HitKind, index: usize, label: []const u8, appearance: anytype, clip: palette.Rect, mouse_ok: bool, mx: f32, my: f32) ?f32 {
    const font = theme.scaledUi(12.5);
    const chip_h = theme.scaledUi(CHIP_H_CSS);
    const avatar = theme.scaledUi(18.0);
    const w = theme.scaledUi(4.0) + avatar + theme.scaledUi(6.0) + textWidth(font, label) + theme.scaledUi(10.0);
    if (x + w > right) return null;
    const rect = snap(.{ .x = x, .y = y, .w = w, .h = chip_h });
    const hovered = mouse_ok and contains(rect, mx, my);
    const accent_mix: f32 = if (kind == .asked) 0.16 else 0.0;
    const base = theme.mix(theme.background(), theme.COLOR_WHITE, 0.08);
    const fill = theme.mix(base, theme.accent(), accent_mix + @as(f32, if (hovered) 0.1 else 0.0));
    const border = theme.mix(theme.mix(theme.background(), theme.COLOR_WHITE, 0.18), theme.accent(), 0.17);
    state.palette_overlay_batch.panel(state.allocator, rect, color(fill), color(border), chip_h * 0.5, @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
    companion_ui.drawChipAvatar(state, appearance, .{ .x = rect.x + theme.scaledUi(4.0), .y = rect.y + (chip_h - avatar) * 0.5, .w = avatar, .h = avatar }, clip);
    const text_x = rect.x + theme.scaledUi(4.0) + avatar + theme.scaledUi(6.0);
    queueLabel(state, .{ .x = text_x, .y = rect.y + (chip_h - font * 1.4) * 0.5, .w = rect.x + rect.w - text_x, .h = font * 1.4 }, label, color(if (hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.2)), font, clip);
    if (hit_count < MAX_HITS) {
        hits[hit_count] = .{ .rect = rect, .kind = kind, .index = index };
        hit_count += 1;
    }
    return x + w + theme.scaledUi(8.0);
}

/// A click runs the hit's action: chips open that companion, transcript
/// item buttons resolve their item.
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32) bool {
    const hit = hitAt(x, y) orelse return false;
    keyboard_focus = null;
    activate(state, hit);
    state.noteInteraction();
    return true;
}

fn activate(state: *runtime.AppState, hit: Hit) void {
    switch (hit.kind) {
        .here, .asked, .back => companion_ui.openFullView(state, hit.index, null),
        .skill_use => skill_use_chips.activate(state, hit.index),
        .exchange => crew_exchange.toggle(state, hit.index),
        .delegation => @import("needs_you_view.zig").activateDelegationRow(state, hit.index),
        .reaction, .react_add => @import("reaction_picker.zig").activate(state, hit.kind, hit.index, hit.rect),
        else => @import("companion_transcript.zig").activate(state, hit.kind, hit.index),
    }
}

pub fn keyboardFocus() ?Focus {
    return keyboard_focus;
}

fn liveStops(out: *[MAX_HITS]Hit) usize {
    var count: usize = 0;
    for (hits[0..hit_count]) |hit| {
        if (!hit.live) continue;
        out[count] = hit;
        count += 1;
    }
    // Several passes register transcript items, so Tab follows the page: the
    // chrome first, then top to bottom.
    std.mem.sort(Hit, out[0..count], {}, stopBefore);
    return count;
}

fn stopBefore(_: void, a: Hit, b: Hit) bool {
    if (a.clip == null or b.clip == null) return a.clip == null and b.clip != null;
    return if (a.rect.y != b.rect.y) a.rect.y < b.rect.y else a.rect.x < b.rect.x;
}

/// Where F6 enters: the first stop on screen, so a long chat doesn't jump
/// back to its oldest item.
fn entryStop(stops: []const Hit) Hit {
    for (stops) |hit| {
        const visible = hit.visibleRect();
        if (visible.w > 0.0 and visible.h > 0.0) return hit;
    }
    return stops[stops.len - 1];
}

/// Tab from the header of a companion's own view, whose F6 enters there: on to
/// the first button of the chat, or with `backwards` to the last. False
/// without one.
pub fn enterFromHeader(state: *runtime.AppState, backwards: bool) bool {
    var stops_buf: [MAX_HITS]Hit = undefined;
    const stops = stops_buf[0..liveStops(&stops_buf)];
    if (stops.len == 0) return false;
    const stop = if (backwards) stops[stops.len - 1] else entryStop(stops);
    keyboard_focus = .{ .kind = stop.kind, .index = stop.index };
    scrollIntoView(state, stop);
    state.markDirty();
    return true;
}

fn focusPosition(stops: []const Hit) ?usize {
    const focus = keyboard_focus orelse return null;
    for (stops, 0..) |hit, index| {
        if (hit.kind == focus.kind and hit.index == focus.index) return index;
    }
    return null;
}

fn leaveFocus(state: *runtime.AppState, back_to_composer: bool) void {
    keyboard_focus = null;
    if (back_to_composer) state.requestComposerFocus();
    state.markDirty();
}

/// F6 from the chat composer enters the strip; then Tab/arrows move,
/// Enter/Space open, Escape/F6 return to the composer.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    var stops_buf: [MAX_HITS]Hit = undefined;
    const stops = stops_buf[0..liveStops(&stops_buf)];
    if (keyboard_focus == null) {
        if (event.key != .f6 or event.mod.shift or event.mod.primary() or event.mod.alt) return false;
        if (!state.composer_controller.focused or stops.len == 0) return false;
        if (event.repeat) return true;
        const entry = entryStop(stops);
        keyboard_focus = .{ .kind = entry.kind, .index = entry.index };
        scrollIntoView(state, entry);
        state.blurPaletteComposer();
        state.markDirty();
        return true;
    }
    // A click back into the composer (or the strip vanished) takes the keyboard back.
    const current = focusPosition(stops) orelse {
        keyboard_focus = null;
        return false;
    };
    if (state.composer_controller.focused) {
        keyboard_focus = null;
        return false;
    }
    switch (event.key) {
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => {},
    }
    if (event.mod.primary() or event.mod.alt) {
        leaveFocus(state, false);
        return false;
    }
    switch (event.key) {
        .escape, .f6 => leaveFocus(state, true),
        .tab, .left, .right, .up, .down => {
            const backwards = event.key == .left or event.key == .up or (event.key == .tab and event.mod.shift);
            // A companion's own view: Tab goes on to its header, see `enterFromHeader`.
            const past_end = if (backwards) current == 0 else current + 1 == stops.len;
            if (event.key == .tab and past_end and companion_ui.focusMainStop(state, backwards)) {
                keyboard_focus = null;
                return true;
            }
            const next = if (backwards) (current + stops.len - 1) % stops.len else (current + 1) % stops.len;
            keyboard_focus = .{ .kind = stops[next].kind, .index = stops[next].index };
            scrollIntoView(state, stops[next]);
            state.markDirty();
        },
        .@"return", .kp_enter, .space => {
            if (event.repeat) return true;
            const hit = stops[current];
            // Item buttons keep focus (the transcript stays); chips leave for the companion.
            if (hit.clip == null or hit.kind == .crew or hit.kind == .open_chat or hit.kind == .skill_use) keyboard_focus = null;
            activate(state, hit);
            state.markDirty();
        },
        else => {},
    }
    return true;
}

/// A transcript item stop outside the viewport scrolls the transcript.
fn scrollIntoView(state: *runtime.AppState, hit: Hit) void {
    const clip = hit.clip orelse return;
    const margin = theme.scaledUi(12.0);
    if (hit.rect.y < clip.y) {
        state.transcript_controller.pending_scroll_px += hit.rect.y - clip.y - margin;
    } else if (hit.rect.y + hit.rect.h > clip.y + clip.h) {
        state.transcript_controller.pending_scroll_px += hit.rect.y + hit.rect.h - clip.y - clip.h + margin;
    }
}

/// Accent ring around the keyboard-focused chip (crisp, outside the pill).
fn drawFocusRing(state: *runtime.AppState, drawn: []const Hit) void {
    const focus = keyboard_focus orelse return;
    for (drawn) |hit| {
        if (hit.kind != focus.kind or hit.index != focus.index) continue;
        const ring_w = theme.ui.focusRingWidth();
        const gap = theme.ui.focusRingGap();
        const ring = theme.ui.focusRingRect(hit.rect, gap);
        const radius = if (hit.clip == null) ring.h * 0.5 else theme.scaledUi(theme.ui.RADIUS_SM) + gap;
        if (hit.clip) |clip| {
            state.palette_overlay_batch.rectBorderClipped(state.allocator, ring, color(theme.ui.focusRingColor()), radius, ring_w, clip) catch {};
        } else {
            state.palette_overlay_batch.rectBorder(state.allocator, ring, color(theme.ui.focusRingColor()), radius, ring_w) catch {};
        }
        return;
    }
}

pub fn wantsPointerAt(x: f32, y: f32) bool {
    return hitAt(x, y) != null;
}

fn hitAt(x: f32, y: f32) ?Hit {
    var index = hit_count;
    while (index > 0) {
        index -= 1;
        if (hits[index].kind != .delegation and contains(hits[index].visibleRect(), x, y)) return hits[index];
    }
    return null;
}

// ---- drawing helpers ---------------------------------------------------------------

fn textWidth(font: f32, value: []const u8) f32 {
    return text_measure.textWidth(.ui, font, value);
}

fn queueLabel(state: *runtime.AppState, rect: palette.Rect, value: []const u8, value_color: palette.Color, font: f32, clip: palette.Rect) void {
    const text = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), text, value_color, font, .ui, null, clip) catch {};
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, value: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, snap(rect), value) catch {};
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

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;

fn testAppState(allocator: std.mem.Allocator, storage: anytype) !runtime.AppState {
    const app_config = @import("../app/config.zig");
    return runtime.AppState.init(allocator, storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
}

test "Companions here strip renders crew chips and the out-of-scope note" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try testAppState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_verde", "verde", "/tmp/verde", 0));
    state.project_controller.selected_index = 0;
    const workspace_id = state.currentProject().id;

    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 2;
    roster.entries[0].id.set("cmp_juniper");
    roster.entries[0].name.set("Juniper");
    roster.entries[1].id.set("cmp_kai");
    roster.entries[1].name.set("Kai");
    roster.entries[1].scope = .selected;
    roster.entries[1].scope_workspace_ids[0].set("ws_site");
    roster.entries[1].scope_workspace_count = 1;
    const panel = &state.companion_controller;
    panel.crew_index[0].companion_id.set("cmp_juniper");
    panel.crew_index[0].workspace_id.set(workspace_id);
    panel.crew_index[0].thread_id.set("thr_fix");
    panel.crew_index_count = 1;

    const shown = content(&state);
    // Ordinary in-scope crew chats no longer add a redundant "Companions here"
    // strip above the composer; only out-of-scope warnings and explicit @mention
    // Asked chips appear.
    try testing.expectEqual(@as(usize, 1), shown.here.count);
    try testing.expect(shown.here.entries[0].blocked);
    try testing.expect(stripHeight(&state) > 0.0);

    resetHits();
    state.palette_overlay_batch.clear();
    renderStrip(&state, .{ .x = 0, .y = 0, .w = 1100, .h = theme.scaledUi(STRIP_H_CSS) }, false);
    try testing.expectEqual(@as(usize, 0), hit_count);
    try testing.expectEqualStrings("ws_site", shown.here.entries[0].limited_to);

    // Explicit @mention Asked chip renders and is clickable.
    state.currentProject().threads.items[0].committed = true;
    composer_mentions.noteAsked("cmp_juniper", "ws_verde", state.currentProject().threads.items[0].local_thread_id);
    resetHits();
    renderStrip(&state, .{ .x = 0, .y = 0, .w = 1100, .h = theme.scaledUi(STRIP_H_CSS) }, false);
    try testing.expectEqual(@as(usize, 1), hit_count);
    try testing.expectEqual(HitKind.asked, hits[0].kind);
    try testing.expectEqual(@as(usize, 0), hits[0].index);
    try testing.expect(wantsPointerAt(hits[0].rect.x + 2.0, hits[0].rect.y + 2.0));
    composer_mentions.reset();

    // Only an out-of-scope companion: the strip still explains it.
    panel.crew_index_count = 0;
    try testing.expectEqual(@as(usize, 1), content(&state).here.count);
    roster.entries[1].scope = .all;
    try testing.expect(content(&state).empty());
    try testing.expectEqual(@as(f32, 0.0), stripHeight(&state));
}

test "Companions here chips are keyboard stops: F6 enters, Tab moves, Enter opens" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try testAppState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    defer keyboard_focus = null;
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_verde", "verde", "/tmp/verde", 0));
    state.project_controller.selected_index = 0;

    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 2;
    roster.entries[0].id.set("cmp_juniper");
    roster.entries[0].name.set("Juniper");
    roster.entries[1].id.set("cmp_otto");
    roster.entries[1].name.set("Otto");
    state.currentProject().threads.items[0].committed = true;
    const thread_id = state.currentProject().threads.items[0].local_thread_id;
    composer_mentions.noteAsked("cmp_otto", "ws_verde", thread_id);
    composer_mentions.noteAsked("cmp_juniper", "ws_verde", thread_id);

    const strip: palette.Rect = .{ .x = 0, .y = 0, .w = 1100, .h = theme.scaledUi(STRIP_H_CSS) };
    resetHits();
    renderStrip(&state, strip, true);
    try testing.expectEqual(@as(usize, 2), hit_count);

    // F6 does nothing unless the chat composer has the keyboard.
    var f6: palette.event.KeyEvent = .{ .key = .f6 };
    state.composer_controller.focused = false;
    try testing.expect(!handleKeyDown(&state, &f6));
    state.composer_controller.focused = true;
    try testing.expect(handleKeyDown(&state, &f6));
    try testing.expectEqual(@as(usize, 0), keyboard_focus.?.index);
    try testing.expect(!state.composer_controller.focused);

    // The focus ring is drawn on the next pass.
    resetHits();
    const before = state.palette_overlay_batch.commands.items.len;
    renderStrip(&state, strip, true);
    try testing.expect(state.palette_overlay_batch.commands.items.len > before);

    var tab: palette.event.KeyEvent = .{ .key = .tab };
    try testing.expect(handleKeyDown(&state, &tab));
    try testing.expectEqual(@as(usize, 1), keyboard_focus.?.index);
    var shift_tab: palette.event.KeyEvent = .{ .key = .tab, .mod = .{ .shift = true } };
    try testing.expect(handleKeyDown(&state, &shift_tab));
    try testing.expect(handleKeyDown(&state, &shift_tab));
    try testing.expectEqual(@as(usize, 1), keyboard_focus.?.index);

    // Enter opens Otto's main view, like a click.
    var enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(handleKeyDown(&state, &enter));
    try testing.expect(keyboard_focus == null);
    try testing.expectEqual(@as(usize, 1), roster.active_index);
    try testing.expect(state.companion_controller.expanded);

    // Non-live strips (other panes) are not keyboard stops.
    resetHits();
    renderStrip(&state, strip, false);
    state.composer_controller.focused = true;
    try testing.expect(!handleKeyDown(&state, &f6));
}

test "crew exchange: in a companion's own view Tab goes from the header to the chat's buttons and back" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try testAppState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    defer keyboard_focus = null;
    defer resetHits();
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "verde-companions", "Companions", "/tmp/verde", 0));
    state.project_controller.selected_index = 0;
    state.app_config.companion_enabled = true;
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    state.companion_roster.entries[0].name.set("Juniper");
    const companion = &state.companion_controller;
    // The painted header: every move into it registers its buttons from here.
    const previous_header = companion_ui.main_header_rect;
    defer companion_ui.main_header_rect = previous_header;
    companion_ui.main_header_rect = .{ .x = 0, .y = 0, .w = 800, .h = 56 };
    const clip: palette.Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    resetHits();
    registerHit(.{ .rect = .{ .x = 0, .y = 100, .w = 800, .h = 30 }, .kind = .exchange, .index = 7, .live = true, .clip = clip });
    registerHit(.{ .rect = .{ .x = 0, .y = 200, .w = 800, .h = 30 }, .kind = .exchange, .index = 8, .live = true, .clip = clip });
    state.composer_controller.focused = false;
    const tab: palette.event.KeyEvent = .{ .key = .tab };
    const shift_tab: palette.event.KeyEvent = .{ .key = .tab, .mod = .{ .shift = true } };
    const f6: palette.event.KeyEvent = .{ .key = .f6 };
    // Any move into the header lists its painted buttons; start from that list.
    companion.main_stops[0] = .{ .action = .full_more, .rect = companion_ui.main_header_rect };
    companion.main_stop_count = 1;
    try testing.expect(companion_ui.focusMainStop(&state, false));
    companion.main_focus = null;
    try testing.expectEqual(@as(usize, 2), companion.main_stop_count);
    // F6 enters the header: the name's menu, "⋯", then the chat's first button.
    try testing.expect(companion_ui.handleMainViewKeyDown(&state, &f6));
    try testing.expect(companion.main_focus.?.action == .companion_menu);
    try testing.expect(companion_ui.handleMainViewKeyDown(&state, &tab));
    try testing.expect(companion.main_focus.?.action == .full_more);
    try testing.expect(keyboard_focus == null);
    try testing.expect(companion_ui.handleMainViewKeyDown(&state, &tab));
    try testing.expect(companion.main_focus == null);
    try testing.expectEqual(@as(usize, 7), keyboard_focus.?.index);
    try testing.expect(!companion_ui.handleMainViewKeyDown(&state, &tab));
    try testing.expect(handleKeyDown(&state, &tab));
    try testing.expectEqual(@as(usize, 8), keyboard_focus.?.index);
    // Enter works the line and keeps the keyboard on it.
    const enter_key: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(handleKeyDown(&state, &enter_key));
    try testing.expect(crew_exchange.isOpen(&state, 8));
    try testing.expectEqual(@as(usize, 8), keyboard_focus.?.index);
    try testing.expect(handleKeyDown(&state, &tab));
    try testing.expect(keyboard_focus == null);
    try testing.expect(companion.main_focus.?.action == .companion_menu);
    // And backwards: the chat's last button, its first, then the header's last.
    try testing.expect(companion_ui.handleMainViewKeyDown(&state, &shift_tab));
    try testing.expect(companion.main_focus == null);
    try testing.expectEqual(@as(usize, 8), keyboard_focus.?.index);
    try testing.expect(handleKeyDown(&state, &shift_tab));
    try testing.expectEqual(@as(usize, 7), keyboard_focus.?.index);
    try testing.expect(handleKeyDown(&state, &shift_tab));
    try testing.expect(keyboard_focus == null);
    try testing.expect(companion.main_focus.?.action == .full_more);
    try testing.expect(companion_ui.handleMainViewKeyDown(&state, &tab));
    try testing.expectEqual(@as(usize, 7), keyboard_focus.?.index);
    // F6 leaves the chat's buttons instead of entering the header.
    try testing.expect(!companion_ui.handleMainViewKeyDown(&state, &f6));
    try testing.expect(handleKeyDown(&state, &f6));
    try testing.expect(keyboard_focus == null);
}

test "Back to <Name> pill is the first keyboard stop and Enter opens the companion" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try testAppState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    defer keyboard_focus = null;
    state.companion_roster.loaded = true;
    state.companion_roster.count = 2;
    state.companion_roster.entries[0].name.set("Otto");
    state.companion_roster.entries[1].name.set("Juniper");
    resetHits();
    registerBackPill(&state, .{ .x = 600, .y = 10, .w = 140, .h = 28 }, 1, true);
    state.composer_controller.focused = true;
    var f6: palette.event.KeyEvent = .{ .key = .f6 };
    try testing.expect(handleKeyDown(&state, &f6));
    try testing.expectEqual(HitKind.back, keyboard_focus.?.kind);
    // The ring follows on the next pass.
    resetHits();
    const before = state.palette_overlay_batch.commands.items.len;
    registerBackPill(&state, .{ .x = 600, .y = 10, .w = 140, .h = 28 }, 1, true);
    try testing.expect(state.palette_overlay_batch.commands.items.len > before);
    try testing.expect(wantsPointerAt(610, 20));
    var enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(handleKeyDown(&state, &enter));
    try testing.expectEqual(@as(usize, 1), state.companion_roster.active_index);
    try testing.expect(state.companion_controller.expanded);
}
