//! Decisions tab of the companion right panel: what the companion may decide
//! for good (one kind of question in one workspace; turn off, rename, delete),
//! then the log of what it decided and why, newest first.
//!
//! One layout pass (`build`) places every element; hits, keyboard stops and
//! drawing all read it. Controls register as `decision_control` (index =
//! `code(control, item)`) and `decision_field` (the rename field). Text is
//! selectable through a `LineSelection`, which gets on-screen lines only.
//! Data and daemon calls live in `state/companion_delegations.zig`.

const std = @import("std");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const companion_ui = @import("companion.zig");
const controller = @import("../state/companion_controller.zig");
const daemon_features = @import("../daemon/features.zig");
const draw = @import("companion_rules_panel.zig");
const LineSelection = @import("line_selection.zig");
const runtime = @import("runtime.zig");
const skills_panel = @import("companion_skills_panel.zig");
const store = @import("../state/companion_delegations.zig");
const text_edit = @import("text_edit.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

// Geometry tokens (CSS px, times the display scale).
const HEADING_H: f32 = 18.0;
const PAD: f32 = 10.0;
const GAP: f32 = theme.ui.SPACE_SM;
const SECTION_GAP: f32 = 18.0;
const BODY_FONT: f32 = theme.ui.FONT_BODY;
const LINE_H: f32 = 18.0;
const META_FONT: f32 = theme.ui.FONT_META;
const META_H: f32 = 16.0;
const BUTTON_H: f32 = theme.ui.CONTROL_SM;
const FIELD_PAD: f32 = 6.0;
/// Lines one text may take; the rest of it goes on the last.
const MAX_LINES: usize = 24;

pub const Control = enum(u8) { toggle, rename, delete, cancel, save, more, retry, open_chat };

/// `decision_control` hit index: the control and its item (a preference ID
/// tag, or a log entry index for `.open_chat`/`.more`/`.retry`).
pub fn code(control: Control, item: usize) usize {
    return item * 16 + @backingInt(control);
}

fn prefTag(id: []const u8) usize {
    return @as(usize, @truncate(std.hash.Wyhash.hash(0xDE1E_9A7E, id) >> 4));
}

fn prefCode(control: Control, id: []const u8) usize {
    return code(control, prefTag(id));
}

fn findByTag(tag: usize) ?*const store.Preference {
    for (store.preferences()) |*item| if (prefTag(item.id.slice()) == tag) return item;
    return null;
}

fn decode(index: usize) ?struct { control: Control, item: usize } {
    const raw = index % 16;
    if (raw > @backingInt(Control.open_chat)) return null;
    return .{ .control = @fromBackingInt(@intCast(raw)), .item = index / 16 };
}

// ---- module state (per process; UI hit caches live like this elsewhere) -----------------

var selection: LineSelection = .{};
var scroll_y: f32 = 0.0;
var content_h: f32 = 0.0;
/// First Delete click arms "Delete?" for this preference; the second deletes.
var confirm_delete: store.Id = .{};
/// The preference whose name is being edited.
var editing: store.Id = .{};
var field: text_edit.Field = .{ .max_bytes = store.MAX_LABEL_BYTES };
var field_focused: bool = false;
var field_dragging: bool = false;
var saving_edit: bool = false;

/// Clears everything (tests).
pub fn reset(allocator: std.mem.Allocator) void {
    selection.reset();
    scroll_y = 0.0;
    content_h = 0.0;
    confirm_delete = .{};
    closeField();
    field.deinit(allocator);
}

fn closeField() void {
    editing = .{};
    field_focused = false;
    field_dragging = false;
    saving_edit = false;
    field.clear();
}

// ---- per frame -------------------------------------------------------------------------

/// Once per frame. `shown` is true while the Decisions tab is on screen.
pub fn tick(state: *runtime.AppState, shown: bool) void {
    const wanted = skills_panel.activeTarget(state);
    if (!store.target().eql(&wanted)) {
        scroll_y = 0.0;
        confirm_delete = .{};
        closeField();
        selection.reset();
    }
    if (!shown) blurField();
    const changed = store.tick(.{
        .pref_path = if (@import("builtin").is_test) "" else state.storage.pref_path,
        .service = state.runtime_service,
        .now_ms = platform_runtime.unixTimestampMs(),
    }, wanted, shown);
    // Keep the rename field open with the typed text when the daemon refuses a rename.
    if (saving_edit and store.changing() == null) {
        saving_edit = false;
        if (store.changeError().len == 0) {
            closeField();
        } else if (shown and !editing.isEmpty()) {
            focusField(state);
        }
        state.markDirty();
    } else if (changed) {
        state.markDirty();
    }
}

pub fn beginFrame() void {
    selection.beginFrame(.{});
}

pub fn blurField() void {
    field_focused = false;
    field_dragging = false;
}

pub fn wantsTextInput(state: *const runtime.AppState) bool {
    return field_focused and !editing.isEmpty() and state.companion_controller.full_tab == .decisions;
}

pub fn isControl(action: controller.HitAction) bool {
    return action == .decision_control or action == .decision_field;
}

/// Text shown instead of the tab; null when there is something to show.
fn unavailable(state: *runtime.AppState) ?[]const u8 {
    const active = state.companion_roster.activeConst() orelse return "Choose a companion to see its decisions.";
    if (active.is_remote and store.target().isEmpty()) return "This companion's home device is not connected.";
    if (store.supported()) return null;
    if (active.is_remote) return draw.frameText(state, "Update Verde on {s} to see decisions.", .{active.hostLabelSlice()});
    return daemon_features.UPDATE_NEEDED_REASON;
}

// ---- layout ----------------------------------------------------------------------------

const Element = struct {
    kind: enum { heading, card, text, note, button, link, field },
    rect: palette.Rect,
    text: []const u8 = "",
    tone: draw.Tone = .normal,
    bold: bool = false,
    font: f32 = 0.0,
    /// Set for text that can be selected.
    block: ?u32 = null,
    control: ?usize = null,
};

const Builder = struct {
    state: *runtime.AppState,
    list: std.ArrayList(Element) = .empty,
    x: f32,
    w: f32,
    y: f32,
    s: f32,

    fn push(self: *Builder, element: Element) void {
        self.list.append(self.state.palette_frame_text_arena.allocator(), element) catch {};
    }

    fn heading(self: *Builder, text: []const u8) void {
        self.push(.{ .kind = .heading, .rect = .{ .x = self.x, .y = self.y, .w = self.w, .h = HEADING_H * self.s }, .text = text });
        self.y += (HEADING_H + 8.0) * self.s;
    }

    /// Wrapped text at the current line; `block` makes it selectable and
    /// moves on past the lines used.
    fn lines(self: *Builder, x: f32, w: f32, text: []const u8, tone: draw.Tone, bold: bool, block: ?*u32) void {
        if (text.len == 0) return;
        const font = BODY_FONT * self.s;
        var ranges: [MAX_LINES]draw.Range = undefined;
        for (ranges[0..draw.wrap(text, w, if (bold) .ui_bold else .ui, font, &ranges, true)]) |range| {
            self.push(.{ .kind = if (block == null) .note else .text, .rect = .{ .x = x, .y = self.y, .w = w, .h = LINE_H * self.s }, .text = text[range.start..range.end], .tone = tone, .bold = bold, .font = font, .block = if (block) |next| next.* else null });
            if (block) |next| next.* += 1;
            self.y += LINE_H * self.s;
        }
    }

    fn note(self: *Builder, text: []const u8, tone: draw.Tone) void {
        self.lines(self.x, self.w, text, tone, false, null);
        self.y += GAP * self.s;
    }

    fn button(self: *Builder, x: f32, label: []const u8, tone: draw.Tone, index: usize) f32 {
        const w = text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * self.s, label) + 18.0 * self.s;
        self.push(.{ .kind = .button, .rect = .{ .x = x, .y = self.y, .w = w, .h = BUTTON_H * self.s }, .text = label, .tone = tone, .control = index });
        return x + w + 6.0 * self.s;
    }

    fn meta(self: *Builder, x: f32, w: f32, text: []const u8) void {
        const font = META_FONT * self.s;
        self.push(.{ .kind = .note, .rect = .{ .x = x, .y = self.y, .w = w, .h = META_H * self.s }, .text = draw.truncate(self.state, .ui, font, w, text), .tone = .subtle, .font = font });
        self.y += META_H * self.s;
    }

    /// Opens a card; `closeCard` sizes it to what was put in.
    fn openCard(self: *Builder) usize {
        self.push(.{ .kind = .card, .rect = .{ .x = self.x, .y = self.y, .w = self.w, .h = 0.0 } });
        self.y += PAD * self.s;
        return self.list.items.len -| 1;
    }

    fn closeCard(self: *Builder, card: usize) void {
        self.y += PAD * self.s;
        if (card < self.list.items.len) self.list.items[card].rect.h = self.y - self.list.items[card].rect.y;
        self.y += GAP * self.s;
    }
};

/// Lays the tab out from `body`, scrolled by `scroll_y`.
fn build(state: *runtime.AppState, body: palette.Rect) []const Element {
    scroll_y = std.math.clamp(scroll_y, 0.0, @max(content_h - body.h, 0.0));
    var b: Builder = .{ .state = state, .x = body.x, .w = body.w, .y = body.y - scroll_y, .s = theme.displayScaleFactor() };
    const name = state.companion_controller.identity.name.slice();
    const failed = store.readError().len > 0;
    if (failed) {
        b.lines(b.x, b.w, store.readError(), .danger, false, null);
        b.y += 4.0 * b.s;
        _ = b.button(b.x, "Retry", .normal, code(.retry, 0));
        b.y += (BUTTON_H + GAP) * b.s;
    }

    b.heading("PREFERENCES");
    if (store.changeError().len > 0) b.note(store.changeError(), .danger);
    const list = store.preferences();
    if (!store.loaded()) {
        if (!failed) b.note("Loading preferences…", .muted);
    } else if (list.len == 0) {
        b.note(draw.frameText(state, "Nothing remembered yet. When you let {s} decide a question, you can tick \u{201C}Remember for similar decisions\u{201D}, and it lands here.", .{name}), .muted);
    } else {
        b.note(draw.frameText(state, "{s} decides these itself instead of asking you. They never cover approvals or anything you must allow.", .{name}), .muted);
        for (list) |*item| preferenceCard(&b, item);
    }
    b.y += (SECTION_GAP - GAP) * b.s;

    b.heading("DECISION LOG");
    const entries = store.entries();
    if (!store.auditLoaded()) {
        if (!failed) b.note("Loading the log…", .muted);
    } else if (entries.len == 0) {
        b.note(draw.frameText(state, "No decisions yet. What {s} decides, asks you or was refused shows up here with the reason.", .{name}), .muted);
    }
    for (entries, 0..) |*entry, index| entryCard(&b, entry, index);
    if (store.hasMore()) {
        if (store.loadingMore()) b.note("Loading more…", .muted) else {
            _ = b.button(b.x, "Show older", .normal, code(.more, 0));
            b.y += (BUTTON_H + GAP) * b.s;
        }
    }
    content_h = b.y + scroll_y - body.y;
    return b.list.items;
}

fn preferenceCard(b: *Builder, item: *const store.Preference) void {
    const card = b.openCard();
    const x = b.x + PAD * b.s;
    const w = b.w - PAD * 2.0 * b.s;
    var block = blockOf(item.id.slice());
    const renaming = editing.eql(item.id.slice());
    if (renaming) {
        b.push(.{ .kind = .field, .rect = .{ .x = x, .y = b.y, .w = w, .h = (LINE_H + FIELD_PAD * 2.0) * b.s } });
        b.y += (LINE_H + FIELD_PAD * 2.0 + 6.0) * b.s;
    } else b.lines(x, w, item.title(), if (item.enabled) .normal else .muted, true, &block);
    const where = placeLabel(b.state, item.workspace_id.slice(), item.workspace_label.slice(), item.runtime_id.slice());
    b.lines(x, w, draw.frameText(b.state, "Only in {s}{s}", .{ where, if (item.enabled) "" else " · Turned off: it asks you again" }), .muted, false, &block);
    const when = draw.ago(b.state, item.updated_at_ms);
    b.meta(x, w, draw.frameText(b.state, "{s}{s}{s}", .{ item.decision_type.slice(), if (when.len > 0) " · changed " else "", when }));
    b.y += 6.0 * b.s;
    if (renaming and saving_edit) {
        b.meta(x, w, "Saving…");
    } else if (renaming) {
        const next = b.button(x, "Save", .primary, prefCode(.save, item.id.slice()));
        _ = b.button(next, "Cancel", .normal, prefCode(.cancel, item.id.slice()));
        b.y += BUTTON_H * b.s;
    } else if (if (store.changing()) |id| item.id.eql(id) else false) {
        b.meta(x, w, "Saving…");
    } else {
        var next = b.button(x, if (item.enabled) "Turn off" else "Turn on", if (item.enabled) .normal else .accent, prefCode(.toggle, item.id.slice()));
        next = b.button(next, "Rename", .normal, prefCode(.rename, item.id.slice()));
        _ = b.button(next, if (confirm_delete.eql(item.id.slice())) "Delete?" else "Delete", .danger, prefCode(.delete, item.id.slice()));
        b.y += BUTTON_H * b.s;
    }
    b.closeCard(card);
}

fn entryCard(b: *Builder, entry: *const store.Entry, index: usize) void {
    const state = b.state;
    const card = b.openCard();
    const x = b.x + PAD * b.s;
    const w = b.w - PAD * 2.0 * b.s;
    var block = blockOf(entry.id);
    b.lines(x, w, eventText(state, entry.event, state.companion_controller.identity.name.slice()), .muted, true, &block);
    b.lines(x, w, entry.title, .normal, false, &block);
    if (!std.mem.eql(u8, entry.summary, entry.title)) b.lines(x, w, entry.summary, .muted, false, &block);
    if (entry.reason.len > 0) b.lines(x, w, draw.frameText(state, "Why: {s}", .{reasonText(state, entry.reason)}), .muted, false, &block);
    var meta: []const u8 = draw.ago(state, entry.created_at_ms);
    if (entry.workspace_id.len > 0) meta = draw.frameText(state, "{s} · {s}", .{ placeLabel(state, entry.workspace_id, entry.workspace_label, entry.runtime_id), meta });
    if (entry.decision_type.len > 0) meta = draw.frameText(state, "{s} · {s}", .{ meta, entry.decision_type });
    const openable = sourceChat(state, entry) != null;
    const label = "Open chat";
    const font = META_FONT * b.s;
    const link_w = if (openable) text_measure.textWidth(.ui, font, label) + 2.0 * b.s else 0.0;
    if (openable) b.push(.{ .kind = .link, .rect = .{ .x = x + w - link_w, .y = b.y, .w = link_w, .h = META_H * b.s }, .text = label, .tone = .accent, .font = font, .control = code(.open_chat, index) });
    b.meta(x, w - link_w - (if (openable) 8.0 * b.s else 0.0), meta);
    b.closeCard(card);
}

/// A row keeps its selection while new rows push it down.
fn blockOf(id: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(0, id))) & ~@as(u32, 255);
}

fn eventText(state: *runtime.AppState, event: []const u8, name: []const u8) []const u8 {
    const Event = enum { delegated_once, decided_delegated, decided_by_preference, decided_autonomy, resolved_by_companion, escalated, escalation_refused, returned, review_stalled, preference_created, preference_changed, preference_revoked };
    return switch (std.meta.stringToEnum(Event, event) orelse return "Decision") {
        .delegated_once => draw.frameText(state, "You let {s} decide", .{name}),
        .decided_delegated => draw.frameText(state, "{s} decided, as you asked", .{name}),
        .decided_by_preference => draw.frameText(state, "{s} decided from a preference", .{name}),
        .decided_autonomy => draw.frameText(state, "{s} decided on its own", .{name}),
        .resolved_by_companion => draw.frameText(state, "{s} closed your question", .{name}),
        .escalated => draw.frameText(state, "{s} asked you", .{name}),
        .escalation_refused => draw.frameText(state, "{s} was told to decide itself", .{name}),
        .returned => draw.frameText(state, "{s} handed it back to you", .{name}),
        .review_stalled => draw.frameText(state, "{s} did not decide in time", .{name}),
        .preference_created => "Preference remembered",
        .preference_changed => "Preference changed",
        .preference_revoked => "Preference deleted",
    };
}

/// The daemon stores a short name for its usual reasons ("user_fact").
fn reasonText(state: *runtime.AppState, reason: []const u8) []const u8 {
    for (reason) |byte| if (!std.ascii.isLower(byte) and byte != '_') return reason;
    const text = state.palette_frame_text_arena.allocator().dupe(u8, reason) catch return reason;
    std.mem.replaceScalar(u8, text, '_', ' ');
    return text;
}

/// "Game" or "Game on Studio"; ids are never shown.
fn placeLabel(state: *runtime.AppState, workspace_id: []const u8, label: []const u8, runtime_id: []const u8) []const u8 {
    const local = store.target().host.isEmpty() and runtime_id.len == 0;
    const workspace = if (label.len > 0) label else if (local) (for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, workspace_id)) break project.label;
    } else "another workspace") else "another workspace";
    if (runtime_id.len == 0) return workspace;
    const needs = &state.remote_companion_sync.needs;
    for (needs.hosts[0..needs.count]) |*host| {
        if (host.runtime_id.eql(runtime_id)) return draw.frameText(state, "{s} on {s}", .{ workspace, host.label.slice() });
    }
    return draw.frameText(state, "{s} on another device", .{workspace});
}

const Chat = struct { project_index: usize, thread_index: usize };

/// The chat an entry came from, when it is on this machine.
fn sourceChat(state: *runtime.AppState, entry: *const store.Entry) ?Chat {
    if (!store.target().host.isEmpty() or entry.runtime_id.len > 0 or entry.source_thread_id.len == 0) return null;
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (std.mem.eql(u8, thread.local_thread_id, entry.source_thread_id)) return .{ .project_index = project_index, .thread_index = thread_index };
        }
    }
    return null;
}

// ---- hits, keyboard and actions --------------------------------------------------------

/// Registers hits (clipped to `body`) and keyboard stops: those near the
/// screen, so a long log can't crowd out the ones after it, and the focused
/// one wherever it is.
pub fn registerHits(state: *runtime.AppState, body: palette.Rect) void {
    if (unavailable(state) != null) return;
    const companion = &state.companion_controller;
    const focus = companion.main_focus;
    for (build(state, body)) |element| {
        const action: controller.HitAction = if (element.kind == .field) .decision_field else .decision_control;
        const index = if (element.kind == .field) 0 else element.control orelse continue;
        companion.addIndexedHit(draw.intersect(element.rect, body), action, index);
        const near = element.rect.y + element.rect.h > body.y - body.h and element.rect.y < body.y + body.h * 2.0;
        const focused = if (focus) |stop| stop.action == action and stop.index == index else false;
        if (near or focused) draw.addStop(companion, element.rect, action, index);
    }
}

/// Scrolls a control focused with the keyboard into view.
pub fn revealFocus(rect: palette.Rect, body: palette.Rect) void {
    const margin = 8.0 * theme.displayScaleFactor();
    if (rect.y < body.y) scroll_y -= body.y - rect.y + margin else if (rect.y + rect.h > body.y + body.h) scroll_y += rect.y + rect.h - (body.y + body.h) + margin;
    scroll_y = @max(scroll_y, 0.0);
}

pub fn scrollBy(delta: f32) void {
    scroll_y = @max(scroll_y + delta, 0.0);
}

/// A click on a control (`x` places the caret in the field).
pub fn press(state: *runtime.AppState, body: palette.Rect, action: controller.HitAction, index: usize, x: f32, clicks: u8) void {
    if (action != .decision_field) {
        field_focused = false;
        return activate(state, action, index);
    }
    const rect = fieldRect(state, body) orelse return;
    focusField(state);
    const offset = offsetAt(rect, x);
    if (clicks >= 3) field.selectAll() else if (clicks == 2) field.selectWordAt(offset) else {
        field.moveTo(offset, false);
        field_dragging = true;
    }
    state.markDirty();
}

pub fn dragField(state: *runtime.AppState, body: palette.Rect, x: f32) bool {
    if (!field_dragging) return false;
    field.moveTo(offsetAt(fieldRect(state, body) orelse return false, x), true);
    state.markDirty();
    return true;
}

pub fn endFieldDrag() bool {
    defer field_dragging = false;
    return field_dragging;
}

/// Enter/Space on a stop, or a click: the same action.
pub fn activate(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    defer state.markDirty();
    if (action == .decision_field) return focusField(state);
    const hit = decode(index) orelse return;
    if (hit.control != .delete) confirm_delete = .{};
    switch (hit.control) {
        .retry => store.requestRefresh(),
        .more => store.requestMore(),
        .cancel => closeField(),
        .save => save(state),
        .open_chat => if (hit.item < store.entries().len) {
            const chat = sourceChat(state, &store.entries()[hit.item]) orelse return;
            state.selectThreadForProject(chat.project_index, chat.thread_index);
        },
        .toggle, .rename, .delete => {
            const item = findByTag(hit.item) orelse return;
            switch (hit.control) {
                .toggle => submitted(state, store.update(item, item.title(), !item.enabled)),
                .rename => {
                    editing = item.id;
                    saving_edit = false;
                    field.setText(state.allocator, item.title()) catch {};
                    field.moveTo(field.value().len, false);
                    focusField(state);
                },
                else => if (confirm_delete.eql(item.id.slice())) {
                    confirm_delete = .{};
                    submitted(state, store.delete(item));
                } else {
                    confirm_delete = item.id;
                },
            }
        },
    }
}

fn submitted(state: *runtime.AppState, ok: bool) void {
    if (!ok) state.setSidebarNotice("The last change is still being saved. Try again in a moment.");
}

fn save(state: *runtime.AppState) void {
    const item = store.find(editing.slice()) orelse return closeField();
    const label = std.mem.trim(u8, field.value(), " ");
    if (label.len == 0) return;
    if (std.mem.eql(u8, label, item.title())) return closeField();
    if (!store.update(item, label, item.enabled)) return submitted(state, false);
    saving_edit = true;
    field_focused = false;
}

fn focusField(state: *runtime.AppState) void {
    field_focused = true;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    state.companion_controller.main_focus = null;
    state.companion_controller.main_focus_visible = false;
}

/// Escape on a control: the armed Delete, then the rename, then the tab.
pub fn escape(state: *runtime.AppState) bool {
    if (confirm_delete.isEmpty() and editing.isEmpty()) return false;
    if (!confirm_delete.isEmpty()) confirm_delete = .{} else closeField();
    state.markDirty();
    return true;
}

/// Keys for the rename field: Enter saves, Escape cancels, Tab moves on.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down or !wantsTextInput(state)) return false;
    defer state.markDirty();
    switch (event.key) {
        .escape => closeField(),
        .@"return", .kp_enter => save(state),
        .tab => {
            field_focused = false;
            draw.focusStop(&state.companion_controller, .decision_field, 0, if (event.mod.shift) .previous else .next);
        },
        else => {
            const result = field.handleKeyWithClipboard(state, event.key, event.mod) catch return true;
            if (result == .unhandled and (event.mod.primary() or event.mod.alt)) return false;
        },
    }
    return true;
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!wantsTextInput(state)) return false;
    _ = field.insert(state.allocator, text) catch false;
    state.markDirty();
    return true;
}

fn fieldRect(state: *runtime.AppState, body: palette.Rect) ?palette.Rect {
    for (build(state, body)) |element| if (element.kind == .field) return element.rect;
    return null;
}

/// How far a long name is scrolled left to keep the caret in view.
fn fieldShift(w: f32) f32 {
    const s = theme.displayScaleFactor();
    return @max(measure(BODY_FONT * s, field.value(), field.cursor) - (w - FIELD_PAD * 2.0 * s) + 2.0 * s, 0.0);
}

fn offsetAt(rect: palette.Rect, x: f32) usize {
    const s = theme.displayScaleFactor();
    return text_edit.offsetAtX(field.value(), x - rect.x - FIELD_PAD * s + fieldShift(rect.w), BODY_FONT * s, measure);
}

fn measure(font: f32, text: []const u8, end: usize) f32 {
    return text_measure.textPrefixWidth(.ui, text, font, end);
}

// ---- selectable text -------------------------------------------------------------------

fn pointerAllowed(state: *const runtime.AppState) bool {
    return state.isCompanionEnabled() and state.companion_controller.menu == .none and state.companion_controller.full_tab == .decisions;
}

pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!selection.ownsPointer() and !pointerAllowed(state)) return false;
    if (!selection.handleMouseButton(state, x, y, button, down, clicks)) return false;
    if (down) blurField();
    return true;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    return selection.dragTo(state, x, y);
}

pub fn handleKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    return event.down and pointerAllowed(state) and !field_focused and selection.handleKey(state, event);
}

pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!selection.ownsPointer() and !pointerAllowed(state)) return null;
    return selection.systemCursorAt(x, y);
}

// ---- drawing ---------------------------------------------------------------------------

pub fn render(state: *runtime.AppState, body: palette.Rect) void {
    if (unavailable(state)) |text| return draw.panelMessage(state, body, text);
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    selection.beginFrame(body);
    for (build(state, body)) |element| {
        const rect = element.rect;
        if (rect.y > body.y + body.h or rect.y + rect.h < body.y) continue;
        const role: palette.FontRole = if (element.bold) .ui_bold else .ui;
        switch (element.kind) {
            .heading => draw.drawText(state, rect, element.text, chrome.text_subtle, theme.ui.FONT_MICRO * s, .ui_bold, body),
            .card => draw.panel(state, rect, draw.opaqueOver(chrome.surface, theme.withAlpha(chrome.text, 8)), chrome.hairline, theme.ui.RADIUS_MD * s, body),
            .text, .note => {
                if (element.block) |block| selection.recordRoleLine(state, block, rect, element.text, element.font, role, body);
                draw.drawText(state, rect, element.text, draw.toneColor(element.tone), element.font, role, body);
            },
            .button => draw.panelButton(state, rect, element.text, element.tone, body),
            .link => {
                const mouse = &state.transcript_controller;
                const hovered = state.companion_controller.menu == .none and draw.contains(draw.intersect(rect, body), mouse.palette_mouse_x, mouse.palette_mouse_y);
                draw.drawText(state, rect, element.text, if (hovered) chrome.accent_hi else chrome.accent, element.font, .ui, body);
            },
            .field => renderField(state, rect, body),
        }
    }
    selection.drawMenu(state);
}

fn renderField(state: *runtime.AppState, box: palette.Rect, clip: palette.Rect) void {
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    const font = BODY_FONT * s;
    draw.panel(state, box, chrome.surface_deep, if (field_focused) chrome.accent else chrome.border, 8.0 * s, clip);
    const inner = draw.intersect(.{ .x = box.x + FIELD_PAD * s, .y = box.y + FIELD_PAD * s, .w = box.w - FIELD_PAD * 2.0 * s, .h = LINE_H * s }, clip);
    const shift = fieldShift(box.w);
    const line: palette.Rect = .{ .x = box.x + FIELD_PAD * s - shift, .y = box.y + FIELD_PAD * s, .w = inner.w + shift, .h = LINE_H * s };
    if (field.selection()) |range| {
        const start = measure(font, field.value(), range.start);
        draw.fillRect(state, .{ .x = line.x + start, .y = line.y, .w = measure(font, field.value(), range.end) - start, .h = line.h }, chrome.selection, inner);
    }
    draw.drawText(state, line, field.value(), chrome.text, font, .ui, inner);
    if (field_focused) draw.fillRect(state, .{ .x = @round(line.x + measure(font, field.value(), field.cursor)), .y = line.y + s, .w = @max(@round(s), 1.0), .h = line.h - 2.0 * s }, chrome.text, inner);
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "Decisions tab: preferences first, each change is asked for once, the log hides ids" {
    const allocator = testing.allocator;
    theme.applyTheme(1.0);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    store.reset();
    defer {
        reset(allocator);
        store.reset();
        daemon_features.resetForTesting();
        state.lifecycle.clearDirty();
        state.deinit();
    }
    store.captureRequests();
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    state.companion_roster.entries[0].id.set("cmp_m");
    state.companion_roster.entries[0].name.set("Moss");
    state.companion_controller.identity.name.set("Moss");
    state.companion_controller.full_tab = .decisions;
    _ = daemon_features.publish(.{ .known = true, .store = true, .companion_delegation = true });
    tick(&state, true);
    store.deliver(
        \\{"result":{"items":[{"id":"dlg_1","workspace_id":"w","workspace_label":"Game","decision_type":"map-defaults","label":"Map defaults","enabled":true,"revision":1},
        \\{"id":"dlg_2","workspace_id":"w","workspace_label":"Game","decision_type":"names","label":"Names","enabled":false,"revision":2}]}}
    );
    tick(&state, true);
    store.deliver(
        \\{"result":{"items":[{"id":"aud_1","event":"escalated","workspace_id":"w","workspace_label":"Game","decision_type":"map-defaults","decision_id":"dec_9","title":"Which map?","summary":"Two fit.","reason":"material_tradeoff","source_thread_id":"gone","created_at_ms":5}],"has_more":true}}
    );
    const companion = &state.companion_controller;
    for ([_]f32{ 260, 700 }) |width| {
        const body: palette.Rect = .{ .x = 0, .y = 0, .w = width, .h = 1200 };
        companion.hit_count = 0;
        companion.main_stop_count = 0;
        registerHits(&state, body);
        // Turn off/on, Rename and Delete per preference, then Show older.
        try testing.expectEqual(@as(usize, 7), companion.main_stop_count);
        for (companion.main_stops[0..companion.main_stop_count]) |stop| try testing.expect(stop.rect.x >= 0 and stop.rect.x + stop.rect.w <= width);
        render(&state, body);
    }
    var said: usize = 0;
    for (selection.lines[0..selection.line_count]) |*line| {
        for ([_][]const u8{ "Moss asked you", "Which map?", "Why: material tradeoff", "Only in Game · Turned off" }) |want| {
            if (std.mem.startsWith(u8, line.value(), want)) said += 1;
        }
        for ([_][]const u8{ "dec_", "aud_", "dlg_", "gone" }) |id| try testing.expect(std.mem.indexOf(u8, line.value(), id) == null);
    }
    try testing.expectEqual(@as(usize, 4), said);

    // Delete asks first; Escape takes the question back.
    activate(&state, .decision_control, prefCode(.delete, "dlg_1"));
    try testing.expect(store.changing() == null and escape(&state) and !escape(&state));
    activate(&state, .decision_control, prefCode(.delete, "dlg_1"));
    activate(&state, .decision_control, prefCode(.delete, "dlg_1"));
    try testing.expectEqualStrings("dlg_1", store.changing().?);
    tick(&state, true);
    store.deliver("{\"result\":{\"deleted\":true}}");
    try testing.expectEqual(@as(usize, 1), store.preferences().len);

    // Rename by keyboard: a refused rename keeps the typed text open; success closes it.
    activate(&state, .decision_control, prefCode(.rename, "dlg_2"));
    try testing.expect(wantsTextInput(&state) and handleTextInput(&state, "!"));
    try testing.expect(handleKeyDown(&state, &.{ .key = .@"return", .down = true }));
    try testing.expect(!wantsTextInput(&state));
    tick(&state, true);
    try testing.expect(std.mem.indexOf(u8, store.lastRequest().?.params_json, "\"decision_type\":\"names\",\"label\":\"Names!\",\"enabled\":false,\"revision\":2") != null);
    store.deliver("{\"error\":{\"code\":\"conflict\",\"message\":\"changed\"}}");
    tick(&state, true);
    try testing.expect(wantsTextInput(&state));
    try testing.expectEqualStrings("Names!", field.value());
    try testing.expect(handleKeyDown(&state, &.{ .key = .@"return", .down = true }));
    tick(&state, true);
    store.deliver("{\"result\":{\"item\":{\"id\":\"dlg_2\",\"workspace_id\":\"w\",\"decision_type\":\"names\",\"label\":\"Names!\",\"enabled\":false,\"revision\":3}}}");
    tick(&state, true);
    try testing.expect(!wantsTextInput(&state));

    // An older background service says what to do instead.
    _ = daemon_features.publish(.{ .known = true, .store = true });
    try testing.expectEqualStrings(daemon_features.UPDATE_NEEDED_REASON, unavailable(&state).?);
    companion.hit_count = 0;
    companion.main_stop_count = 0;
    registerHits(&state, .{ .x = 0, .y = 0, .w = 300, .h = 400 });
    try testing.expectEqual(@as(usize, 0), companion.main_stop_count);
}
