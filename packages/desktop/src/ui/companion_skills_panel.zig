//! Skills tab of the companion right panel: the companion's private skills
//! (name, description, anything wrong with one), and one skill's whole
//! SKILL.md, selectable, with Edit / Save / Cancel and Remove.
//!
//! A draft is only ever replaced by its owner: Save sends the version the
//! skill was opened at, a conflict or failure keeps the text, background
//! reads skip it, and switching companions stashes it. Daemon calls live in
//! `state/companion_skills.zig`. Controls register as `skill_row` (index in
//! the list), `skill_control` (index = `Control`) and `skill_text`, and one
//! layout pass feeds hits, keyboard stops and drawing.

const std = @import("std");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");

const companion_ui = @import("companion.zig");
const controller = @import("../state/companion_controller.zig");
const daemon_features = @import("../daemon/features.zig");
const store = @import("../state/companion_skills.zig");
const draw = @import("companion_rules_panel.zig");
const Editor = @import("companion_text_editor.zig");
const runtime = @import("runtime.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

const log = std.log.scoped(.companion_skills_panel);

// Geometry tokens (CSS px, times the display scale).
const PAD: f32 = 10.0;
const GAP: f32 = 8.0;
const NAME_FONT: f32 = 13.0;
const NAME_H: f32 = 20.0;
const TEXT_FONT: f32 = 12.0;
const TEXT_H: f32 = 17.0;
const BUTTON_H: f32 = 26.0;
const MAX_DESCRIPTION_LINES: usize = 3;
const MAX_DESCRIPTION_BYTES: usize = 600;
const MAX_NOTE_LINES: usize = 8;

pub const Control = enum { back, edit, cancel, save, remove, keep, remove_confirm, copy_draft, reload, retry };

const Doc = struct {
    name: store.Name,
    /// The editor holds this skill's text.
    shown: bool = false,
    editing: bool = false,
    /// Version the text is based on; every save sends it.
    base: store.Fingerprint = .{},
    /// Editor revision without unsaved edits.
    clean: u64 = 0,
    /// Editor revision of the save in flight.
    saving: ?u64 = null,
    removing: bool = false,
    /// The file changed under the draft.
    conflict: bool = false,
    /// `Opened.reads` when the user asked to reload over the draft.
    reload_after: ?u32 = null,
    /// List fingerprint the open skill was last re-read for.
    checked: store.Fingerprint = .{},
    confirm: enum { none, discard, remove } = .none,
    message: @FieldType(store.Outcome, "message") = .{},
};

const Stash = struct {
    target: store.Target,
    name: store.Name,
    base: store.Fingerprint,
    text: []u8,
    /// Exactly what a save still in flight is writing.
    saving: bool,
};

var editor: Editor = .init(store.MAX_CONTENT_BYTES);
var doc: ?Doc = null;
var target: store.Target = .{};
/// Text of the save in flight.
var sent: std.ArrayListUnmanaged(u8) = .empty;
var stashes: std.ArrayListUnmanaged(Stash) = .empty;
/// A skill asked for from outside the tab, opened once the tab is on its
/// companion (`requestOpen`).
var requested: ?struct { target: store.Target, name: store.Name } = null;
/// Outcome of the last removal, above the list.
var notice: @FieldType(store.Outcome, "message") = .{};
var scroll_y: f32 = 0.0;
var content_h: f32 = 0.0;

/// Drops everything, drafts included (tests).
pub fn reset(allocator: std.mem.Allocator) void {
    editor.deinit(allocator);
    sent.deinit(allocator);
    sent = .empty;
    for (stashes.items) |stash| allocator.free(stash.text);
    stashes.deinit(allocator);
    stashes = .empty;
    doc = null;
    requested = null;
    target = .{};
    notice = .{};
    scroll_y = 0.0;
    content_h = 0.0;
}

pub fn editorText() []const u8 {
    return editor.value();
}

pub fn isEditing() bool {
    return if (doc) |value| value.editing else false;
}

fn dirty() bool {
    const value = doc orelse return false;
    return value.shown and value.editing and editor.revision != value.clean;
}

// ---- per frame -------------------------------------------------------------------------

/// The active companion and the daemon it lives on.
pub fn activeTarget(state: *const runtime.AppState) store.Target {
    var wanted: store.Target = .{};
    const active = state.companion_roster.activeConst() orelse return wanted;
    wanted.companion.set(active.id.slice());
    if (active.is_remote) wanted.host.set(active.profile_id.slice());
    // Without its route a remote companion must not read as a local one.
    return if (active.is_remote and wanted.host.isEmpty()) .{} else wanted;
}

/// Once per frame. `shown` is true while the Skills tab is on screen.
pub fn tick(state: *runtime.AppState, shown: bool) void {
    const wanted = activeTarget(state);
    if (!target.eql(&wanted)) {
        if (!stashDraft(state.allocator)) return;
        closeDoc(state.allocator);
        notice.set("");
        scroll_y = 0.0;
        target = wanted;
        state.markDirty();
    }
    openRequested(state);
    const changed = store.tick(.{
        .pref_path = if (@import("builtin").is_test) "" else state.storage.pref_path,
        .service = state.runtime_service,
        .now_ms = platform_runtime.unixTimestampMs(),
    }, target, shown);
    if (store.takeOutcome()) |outcome| applyOutcome(state, &outcome);
    refreshDoc(state);
    if (changed) state.markDirty();
}

/// Opens skill `name` of roster entry `index` in this tab; the caller shows
/// the tab. Other text being edited is kept, see `openRequested`.
pub fn requestOpen(state: *runtime.AppState, index: usize, name: []const u8) void {
    const entry = &state.companion_roster.entries[index];
    var wanted: store.Target = .{};
    wanted.companion.set(entry.id.slice());
    if (entry.is_remote) wanted.host.set(entry.profile_id.slice());
    requested = .{ .target = wanted, .name = .{} };
    requested.?.name.set(name);
    state.markDirty();
}

fn openRequested(state: *runtime.AppState) void {
    const wanted = requested orelse return;
    // Another companion was picked instead: the click is over.
    requested = null;
    if (!target.eql(&wanted.target)) return;
    if (doc) |value| if (value.name.eql(wanted.name.slice())) return;
    // Unsaved text waits for its own skill, as when switching companions.
    const kept = dirty();
    if (!stashDraft(state.allocator)) return state.setSidebarNotice("Save or cancel your edit before opening the skill.");
    if (kept) state.setSidebarNotice(draw.frameText(state, "Your unsaved edit to “{s}” is kept. Open that skill to continue.", .{doc.?.name.slice()}));
    openNamed(state, wanted.name.slice());
}

/// Keeps an unsaved draft (or one whose save has no answer yet). False when
/// it could not be kept; the caller then stays on it.
fn stashDraft(allocator: std.mem.Allocator) bool {
    const value = &(doc orelse return true);
    if (!dirty()) return true;
    stashes.ensureUnusedCapacity(allocator, 1) catch return false;
    const text = allocator.dupe(u8, editor.value()) catch return false;
    stashes.appendAssumeCapacity(.{ .target = target, .name = value.name, .base = value.base, .text = text, .saving = value.saving == editor.revision });
    return true;
}

fn stashIndex(wanted: *const store.Target, name: []const u8) ?usize {
    for (stashes.items, 0..) |*stash, index| if (stash.target.eql(wanted) and stash.name.eql(name)) return index;
    return null;
}

fn dropStash(allocator: std.mem.Allocator, index: usize) void {
    allocator.free(stashes.items[index].text);
    _ = stashes.orderedRemove(index);
}

fn closeDoc(allocator: std.mem.Allocator) void {
    doc = null;
    store.close();
    editor.blur();
    editor.load(allocator, "") catch {};
}

fn applyOutcome(state: *runtime.AppState, outcome: *const store.Outcome) void {
    defer state.markDirty();
    const name = outcome.name.slice();
    if (doc) |*value| if (outcome.target.eql(&target) and value.name.eql(name)) {
        if (outcome.kind == .remove) {
            value.removing = false;
            value.confirm = .none;
            if (!outcome.ok) return value.message.set(outcome.message.slice());
            closeDoc(state.allocator);
            setNotice(state, name, outcome.legacy_remains);
            focusControl(state, .full_tab, 0);
            return;
        }
        if (value.saving) |saved| {
            value.saving = null;
            value.conflict = outcome.conflict;
            value.message.set(outcome.message.slice());
            if (!outcome.ok) return;
            value.base = outcome.fingerprint;
            value.clean = saved;
            if (!store.adoptWritten(name, sent.items, outcome.fingerprint.slice())) store.reopen();
            // Typing went on during the save: stay in the editor with the rest.
            if (editor.revision == saved) stopEditing(state);
            return;
        }
    };
    if (outcome.kind == .remove) {
        if (outcome.ok and outcome.target.eql(&target)) setNotice(state, name, outcome.legacy_remains);
        return;
    }
    // A save whose companion went off screen: a refused one keeps its draft.
    const index = stashIndex(&outcome.target, name) orelse return;
    const stash = &stashes.items[index];
    if (!outcome.ok) {
        stash.saving = false;
        if (doc) |*value| if (outcome.target.eql(&target) and value.name.eql(name) and !value.editing) {
            value.conflict = outcome.conflict;
            value.message.set(outcome.message.slice());
            if (value.shown) {
                editor.load(state.allocator, stash.text) catch return;
                value.editing = true;
                value.base = stash.base;
                editor.read_only = false;
                dropStash(state.allocator, index);
            }
        };
    } else if (stash.saving) {
        dropStash(state.allocator, index);
        if (doc) |*value| if (outcome.target.eql(&target) and value.name.eql(name)) {
            if (!store.adoptWritten(name, sent.items, outcome.fingerprint.slice())) store.reopen();
        };
    } else stash.base = outcome.fingerprint;
}

fn setNotice(state: *runtime.AppState, name: []const u8, legacy_remains: bool) void {
    notice.set(if (legacy_remains)
        draw.frameText(state, "Removed “{s}”. An older copy of it is now in use.", .{name})
    else
        draw.frameText(state, "Removed “{s}”.", .{name}));
}

/// Brings the open skill's text up to date without touching a draft.
fn refreshDoc(state: *runtime.AppState) void {
    const value = if (doc) |*current| current else return;
    const opened = store.opened() orelse return;
    if (!opened.name.eql(value.name.slice())) return;
    if (value.reload_after) |reads| {
        if (opened.message.slice().len > 0) {
            value.reload_after = null;
            value.message = opened.message;
        } else if (opened.reads != reads) {
            value.reload_after = null;
            value.shown = false;
            value.conflict = false;
            value.message.set("");
            stopEditing(state);
        }
    }
    // The list saw another version than the one that is open.
    if (opened.state == .ready and value.saving == null) if (store.find(value.name.slice())) |row| {
        if (row.fingerprint.len > 0 and !opened.fingerprint.eql(row.fingerprint) and !value.checked.eql(row.fingerprint)) {
            value.checked.set(row.fingerprint);
            store.reopen();
        }
    };
    if (opened.state != .ready or value.saving != null) return;
    if (value.shown and value.base.eql(opened.fingerprint.slice())) return;
    if (value.shown and dirty()) {
        if (std.mem.eql(u8, opened.content, editor.value())) {
            // The file already holds the draft: its save landed, but the
            // answer got lost.
            value.base = opened.fingerprint;
            value.clean = editor.revision;
            value.conflict = false;
            value.message.set("");
            stopEditing(state);
            state.markDirty();
            return;
        }
        if (!value.conflict) {
            value.conflict = true;
            value.message.set("This skill changed since you opened it.");
            state.markDirty();
        }
        return;
    }
    const first = !value.shown;
    editor.load(state.allocator, opened.content) catch {
        value.message.set("There is not enough memory to show this skill.");
        return;
    };
    value.shown = true;
    value.base = opened.fingerprint;
    value.clean = editor.revision;
    editor.read_only = !value.editing;
    state.markDirty();
    if (!first) return;
    const index = stashIndex(&target, value.name.slice()) orelse return;
    const stash = stashes.items[index];
    if (stash.saving) return;
    editor.load(state.allocator, stash.text) catch return;
    value.editing = true;
    value.base = stash.base;
    editor.read_only = false;
    dropStash(state.allocator, index);
}

// ---- actions ---------------------------------------------------------------------------

/// Opens the companion's Skills tab ("Open Skills" on a change).
pub fn showSkills(state: *runtime.AppState) void {
    state.companion_controller.full_tab = .skills;
    if (!isEditing()) closeDoc(state.allocator);
    store.requestRefresh();
    state.markDirty();
}

fn openSkill(state: *runtime.AppState, index: usize) void {
    if (index >= store.skills().len) return;
    openNamed(state, store.skills()[index].name);
}

fn openNamed(state: *runtime.AppState, wanted: []const u8) void {
    var name: store.Name = .{};
    name.set(wanted);
    notice.set("");
    editor.load(state.allocator, "") catch {};
    editor.read_only = true;
    doc = .{ .name = name };
    store.open(name.slice());
    focusControl(state, .skill_control, @backingInt(Control.back));
}

fn back(state: *runtime.AppState) void {
    const value = doc orelse return;
    const row = for (store.skills(), 0..) |*skill, index| {
        if (value.name.eql(skill.name)) break index;
    } else null;
    closeDoc(state.allocator);
    if (row) |index| focusControl(state, .skill_row, index) else focusControl(state, .full_tab, 0);
}

fn stopEditing(state: *runtime.AppState) void {
    const value = &doc.?;
    value.editing = false;
    value.confirm = .none;
    editor.read_only = true;
    editor.refused = false;
    // The keyboard was in the text: hand it on instead of dropping it.
    if (editor.focused) state.companion_controller.main_focus_visible = true;
    editor.blur();
    focusControl(state, .skill_control, @backingInt(Control.edit));
}

fn save(state: *runtime.AppState) void {
    const value = if (doc) |*current| current else return;
    if (!value.editing or !value.shown or value.saving != null or value.reload_after != null) return;
    value.confirm = .none;
    if (!dirty()) return stopEditing(state);
    if (store.mutating()) return value.message.set("Another skill change is still running. Try again in a moment.");
    sent.clearRetainingCapacity();
    sent.appendSlice(state.allocator, editor.value()) catch return value.message.set("There is not enough memory to save this skill.");
    if (!store.write(value.name.slice(), sent.items, value.base.slice())) return value.message.set("This skill could not be sent whole, so it was not saved.");
    value.saving = editor.revision;
    value.message.set("");
}

fn runControl(state: *runtime.AppState, control: Control) void {
    if (control == .retry and doc == null) return store.requestRefresh();
    const value = if (doc) |*current| current else return;
    switch (control) {
        .back => if (!value.editing) back(state),
        .edit => if (value.shown and !value.removing) {
            value.editing = true;
            value.confirm = .none;
            value.message.set("");
            editor.read_only = false;
            focusEditor(state);
        },
        .cancel => {
            if (value.saving != null) return;
            if (dirty() and value.confirm != .discard) {
                value.confirm = .discard;
                return;
            }
            // Back to the newest text read, not the draft's old base.
            value.shown = false;
            value.conflict = false;
            value.reload_after = null;
            value.message.set("");
            stopEditing(state);
        },
        .save => save(state),
        .remove => {
            value.confirm = .remove;
            value.message.set("");
            focusControl(state, .skill_control, @backingInt(Control.keep));
        },
        .keep => {
            value.confirm = .none;
            focusControl(state, .skill_control, @backingInt(Control.remove));
        },
        .remove_confirm => {
            if (value.confirm != .remove or value.removing) return;
            value.confirm = .none;
            value.removing = store.remove(value.name.slice());
            if (!value.removing) value.message.set("Another skill change is still running. Try again in a moment.");
            focusControl(state, .skill_control, @backingInt(Control.back));
        },
        .copy_draft => state.setSidebarNotice(if (state.setClipboardText(editor.value())) "Copied your draft." else "Failed to copy your draft."),
        .reload => {
            const opened = store.opened() orelse return;
            value.reload_after = opened.reads;
            store.reopen();
        },
        .retry => {
            value.message.set("");
            store.reopen();
        },
    }
}

/// A click, or Enter/Space on the control's keyboard stop.
pub fn activate(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    switch (action) {
        .skill_row => openSkill(state, index),
        .skill_control => if (index < std.enums.values(Control).len) runControl(state, @fromBackingInt(@intCast(index))),
        .skill_text => focusEditor(state),
        else => {},
    }
    state.markDirty();
}

pub fn isControl(action: controller.HitAction) bool {
    return action == .skill_row or action == .skill_control or action == .skill_text;
}

/// Moves keyboard focus along with the view; a pointer user has none to move.
fn focusControl(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    const companion = &state.companion_controller;
    if (companion.main_focus == null and !companion.main_focus_visible) return;
    companion.main_focus = .{ .action = action, .index = index, .rect = .{} };
}

fn focusEditor(state: *runtime.AppState) void {
    const value = if (doc) |*current| current else return;
    if (!value.shown) return;
    // Back in the text: no longer about to discard it.
    if (value.confirm == .discard) value.confirm = .none;
    editor.focused = true;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    state.companion_controller.main_focus = null;
    state.companion_controller.main_focus_visible = false;
}

/// Escape on a control peels one layer: a question, then the editor or the
/// open skill. It never discards a draft.
pub fn escape(state: *runtime.AppState) bool {
    const value = if (doc) |*current| current else return false;
    if (value.confirm != .none) {
        value.confirm = .none;
        focusControl(state, .skill_control, @backingInt(if (value.editing) Control.cancel else Control.remove));
    } else runControl(state, if (value.editing) .cancel else .back);
    state.markDirty();
    return true;
}

/// Up/Down on a row move to the next one.
pub fn moveRow(state: *runtime.AppState, down: bool) void {
    const companion = &state.companion_controller;
    const focus = companion.main_focus orelse return;
    if (focus.action != .skill_row or store.skills().len == 0) return;
    const index = if (down) @min(focus.index + 1, store.skills().len - 1) else focus.index -| 1;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .skill_row and stop.index == index) companion.main_focus = stop;
    }
}

// ---- list layout -----------------------------------------------------------------------

const Tone = draw.Tone;

/// One line of wrapped text or one control, positioned.
const Item = union(enum) {
    card: struct { rect: palette.Rect, index: usize },
    text: struct { rect: palette.Rect, value: []const u8, tone: Tone, font: f32, bold: bool = false },
    control: struct { rect: palette.Rect, control: Control, label: []const u8, tone: Tone },
};

const Items = struct {
    list: std.ArrayList(Item) = .empty,
    arena: std.mem.Allocator,

    fn add(self: *Items, item: Item) void {
        self.list.append(self.arena, item) catch |err| log.err("skills layout incomplete: {s}", .{@errorName(err)});
    }

    /// Wrapped lines from `y`; returns the y below them.
    fn lines(self: *Items, value: []const u8, x: f32, y_in: f32, w: f32, max: usize, tone: Tone) f32 {
        const s = theme.displayScaleFactor();
        const font = TEXT_FONT * s;
        var ranges: [MAX_NOTE_LINES + 1]draw.Range = undefined;
        const count = draw.wrap(value, w, .ui, font, ranges[0 .. max + 1], true);
        var y = y_in;
        for (ranges[0..@min(count, max)], 0..) |range, index| {
            var shown = value[range.start..range.end];
            // More text than lines: say so instead of cutting it off.
            if (index + 1 == max and count > max) shown = std.fmt.allocPrint(self.arena, "{s}…", .{shown}) catch shown;
            self.add(.{ .text = .{ .rect = .{ .x = x, .y = y, .w = w, .h = TEXT_H * s }, .value = shown, .tone = tone, .font = font } });
            y += TEXT_H * s;
        }
        return y;
    }

    /// Buttons left to right from `x`, wrapping; returns the y below them.
    fn buttons(self: *Items, x_in: f32, y_in: f32, w: f32, entries: []const Button) f32 {
        const s = theme.displayScaleFactor();
        var x = x_in;
        var y = y_in;
        for (entries) |entry| {
            const bw = buttonWidth(entry.label);
            if (x + bw > x_in + w and x > x_in) {
                x = x_in;
                y += (BUTTON_H + 6.0) * s;
            }
            self.add(.{ .control = .{ .rect = .{ .x = x, .y = y, .w = bw, .h = BUTTON_H * s }, .control = entry.control, .label = entry.label, .tone = entry.tone } });
            x += bw + 6.0 * s;
        }
        return y + BUTTON_H * s;
    }
};

const Button = struct { control: Control, label: []const u8, tone: Tone = .normal };

fn buttonWidth(label: []const u8) f32 {
    const s = theme.displayScaleFactor();
    return text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * s, label) + 18.0 * s;
}

fn problemNote(state: *runtime.AppState, problem: store.Problem) []const u8 {
    const name = state.companion_controller.identity.name.slice();
    return switch (problem) {
        .invalid_frontmatter => draw.frameText(state, "Its name and description can't be read, so {s} may not use it. Open it to fix the name and description at the top.", .{name}),
        .name_mismatch => "The name inside the file doesn't match its folder. Open it to make them the same.",
        .too_large => "The file is over the 64 KB limit, so it can't be shown or edited here.",
        .invalid_utf8 => "The file isn't valid text, so it can't be shown or edited here.",
        .unreadable => "The file can't be read.",
    };
}

fn tidy(state: *runtime.AppState, text: []const u8) []const u8 {
    const copy = state.palette_frame_text_arena.allocator().dupe(u8, text_measure.utf8SafePrefix(text, MAX_DESCRIPTION_BYTES)) catch return "";
    for (copy) |*byte| if (byte.* < 0x20) {
        byte.* = ' ';
    };
    return std.mem.trim(u8, copy, " ");
}

fn buildList(state: *runtime.AppState, body: palette.Rect) Items {
    const s = theme.displayScaleFactor();
    var items: Items = .{ .arena = state.palette_frame_text_arena.allocator() };
    scroll_y = std.math.clamp(scroll_y, 0.0, @max(content_h - body.h, 0.0));
    var y = body.y - scroll_y;
    const failure = store.listError();
    if (failure.len > 0) {
        y = items.lines(failure, body.x, y, body.w, MAX_NOTE_LINES, .danger) + 6.0 * s;
        y = items.buttons(body.x, y, body.w, &.{.{ .control = .retry, .label = "Try again" }}) + GAP * s;
    }
    if (notice.slice().len > 0) y = items.lines(notice.slice(), body.x, y, body.w, MAX_NOTE_LINES, .muted) + GAP * s;
    if (!store.loaded() and failure.len == 0) y = items.lines("Loading skills…", body.x, y, body.w, 1, .muted);
    const pad = PAD * s;
    const x = body.x + pad;
    const w = @max(body.w - pad * 2.0, 0.0);
    for (store.skills(), 0..) |*skill, index| {
        const card = items.list.items.len;
        const top = y;
        items.add(.{ .card = .{ .rect = .{}, .index = index } });
        y += pad;
        items.add(.{ .text = .{ .rect = .{ .x = x, .y = y, .w = w, .h = NAME_H * s }, .value = draw.truncate(state, .ui_bold, NAME_FONT * s, w, skill.name), .tone = .normal, .font = NAME_FONT * s, .bold = true } });
        y += NAME_H * s;
        const description = tidy(state, skill.description);
        if (description.len > 0) y = items.lines(description, x, y, w, MAX_DESCRIPTION_LINES, .muted) else if (skill.problem == null) y = items.lines("No description", x, y, w, 1, .subtle);
        if (skill.problem) |problem| y = items.lines(problemNote(state, problem), x, y + 2.0 * s, w, MAX_NOTE_LINES, .warning);
        if (stashIndex(&target, skill.name) != null) y = items.lines("Unsaved draft", x, y + 2.0 * s, w, 1, .accent);
        y += pad;
        if (card < items.list.items.len) items.list.items[card].card.rect = .{ .x = body.x, .y = top, .w = body.w, .h = y - top };
        y += GAP * s;
    }
    if (store.total() > store.skills().len) y = items.lines(draw.frameText(state, "Showing {d} of {d} skills.", .{ store.skills().len, store.total() }), body.x, y, body.w, 2, .muted);
    content_h = y + scroll_y - body.y;
    return items;
}

// ---- skill layout ----------------------------------------------------------------------

const DocView = struct { items: Items, editor: palette.Rect };

fn docNote(state: *runtime.AppState, value: *const Doc) struct { text: []const u8, tone: Tone } {
    const name = state.companion_controller.identity.name.slice();
    const row = store.find(value.name.slice());
    if (value.confirm == .remove) {
        const others = if (row) |skill| skill.other_files else 0;
        const extra = if (others == 0) "" else draw.frameText(state, " Its folder also holds {d} other file{s}, which will be deleted too.", .{ others, if (others == 1) "" else "s" });
        return .{ .text = draw.frameText(state, "Remove the skill “{s}” from {s}? This can't be undone.{s}", .{ value.name.slice(), name, extra }), .tone = .danger };
    }
    if (value.removing) return .{ .text = "Removing…", .tone = .muted };
    if (value.saving != null) return .{ .text = "Saving…", .tone = .muted };
    if (value.reload_after != null) return .{ .text = "Loading the newer version…", .tone = .muted };
    if (value.conflict) return .{ .text = draw.frameText(state, "{s} Your draft is still here and nothing was overwritten. Reloading shows the newer version and drops the draft, so copy it first if you need it.", .{value.message.slice()}), .tone = .warning };
    if (value.message.slice().len > 0) return .{ .text = if (value.editing) draw.frameText(state, "{s} Your draft is still here.", .{value.message.slice()}) else value.message.slice(), .tone = .danger };
    if (editor.refused) return .{ .text = "That text would go over the 64 KB limit, so it was not added.", .tone = .warning };
    if (value.shown and store.loaded() and row == null and store.total() <= store.skills().len) return .{ .text = draw.frameText(state, "{s} no longer has this skill. Copy the text if you want to keep it.", .{name}), .tone = .warning };
    if (dirty()) return .{ .text = "Unsaved changes · Ctrl+S saves", .tone = .subtle };
    if (row) |skill| if (skill.problem) |problem| return .{ .text = problemNote(state, problem), .tone = .warning };
    return .{ .text = "", .tone = .subtle };
}

fn buildDoc(state: *runtime.AppState, body: palette.Rect) DocView {
    const s = theme.displayScaleFactor();
    const value = &doc.?;
    var items: Items = .{ .arena = state.palette_frame_text_arena.allocator() };
    var y = body.y;
    const removable = !value.removing and value.confirm != .remove;
    const reading = store.opened();
    const failed = !value.shown and reading != null and reading.?.state == .failed;
    // One row: Back left, the skill's actions right after it.
    if (value.editing) {
        y = items.buttons(body.x, y, body.w, &.{
            .{ .control = .cancel, .label = if (value.confirm == .discard) "Discard changes?" else "Cancel", .tone = if (value.confirm == .discard) .danger else .normal },
            .{ .control = .save, .label = "Save", .tone = if (dirty() and value.saving == null) .primary else .muted },
        });
    } else if (removable) {
        const actions = [_]Button{ .{ .control = .back, .label = "‹ Skills" }, .{ .control = .edit, .label = "Edit" }, .{ .control = .remove, .label = "Remove", .tone = .danger } };
        // Nothing to edit until the whole text is here.
        const without_edit = [_]Button{ actions[0], actions[2] };
        y = items.buttons(body.x, y, body.w, if (value.shown) &actions else &without_edit);
    } else y = items.buttons(body.x, y, body.w, &.{.{ .control = .back, .label = "‹ Skills" }});
    y += GAP * s;
    items.add(.{ .text = .{ .rect = .{ .x = body.x, .y = y, .w = body.w, .h = NAME_H * s }, .value = draw.truncate(state, .ui_bold, NAME_FONT * s, body.w, value.name.slice()), .tone = .normal, .font = NAME_FONT * s, .bold = true } });
    y += NAME_H * s + 2.0 * s;
    const note = docNote(state, value);
    if (note.text.len > 0) y = items.lines(note.text, body.x, y, body.w, MAX_NOTE_LINES, note.tone) + 4.0 * s;
    if (value.confirm == .remove) {
        y = items.buttons(body.x, y, body.w, &.{ .{ .control = .keep, .label = "Keep it" }, .{ .control = .remove_confirm, .label = "Remove skill", .tone = .danger } }) + GAP * s;
    } else if (value.conflict and value.saving == null and value.reload_after == null) {
        y = items.buttons(body.x, y, body.w, &.{ .{ .control = .copy_draft, .label = "Copy my draft" }, .{ .control = .reload, .label = "Reload, drop my draft" } }) + GAP * s;
    }
    if (failed) {
        y = items.lines(reading.?.message.slice(), body.x, y, body.w, MAX_NOTE_LINES, .danger) + 6.0 * s;
        y = items.buttons(body.x, y, body.w, &.{.{ .control = .retry, .label = "Try again" }});
    } else if (!value.shown) y = items.lines("Loading skill…", body.x, y, body.w, 1, .muted);
    return .{ .items = items, .editor = if (value.shown) .{ .x = body.x, .y = y, .w = body.w, .h = @max(body.y + body.h - y, 0.0) } else .{} };
}

/// Text shown instead of the list; null when there is a list to show.
fn unavailable(state: *runtime.AppState) ?[]const u8 {
    if (doc != null) return null;
    const active = state.companion_roster.activeConst() orelse return "Choose a companion to see its skills.";
    if (active.is_remote and target.isEmpty()) return "This companion's home device is not connected.";
    if (store.supported()) return null;
    if (active.is_remote) return draw.frameText(state, "{s} needs a newer Verde before its companions' skills can be shown here.", .{active.hostLabelSlice()});
    return daemon_features.UPDATE_NEEDED_REASON;
}

/// Registers hits (clipped to `body`) and keyboard stops (unclipped).
pub fn registerHits(state: *runtime.AppState, body: palette.Rect) void {
    if (unavailable(state) != null) return;
    const companion = &state.companion_controller;
    const view: DocView = if (doc != null) buildDoc(state, body) else .{ .items = buildList(state, body), .editor = .{} };
    for (view.items.list.items) |item| {
        const rect, const action: controller.HitAction, const index = switch (item) {
            .card => |card| .{ card.rect, .skill_row, card.index },
            .control => |entry| .{ entry.rect, .skill_control, @as(usize, @backingInt(entry.control)) },
            .text => continue,
        };
        companion.addIndexedHit(draw.intersect(rect, body), action, index);
        draw.addStop(companion, rect, action, index);
    }
    draw.addControl(companion, view.editor, .skill_text, 0);
}

/// Scrolls a row focused with the keyboard into view.
pub fn revealFocus(rect: palette.Rect, body: palette.Rect) void {
    if (doc != null) return;
    const margin = 8.0 * theme.displayScaleFactor();
    if (rect.y < body.y) scroll_y = @max(scroll_y - (body.y - rect.y + margin), 0.0) else if (rect.y + rect.h > body.y + body.h) scroll_y += rect.y + rect.h - (body.y + body.h) + margin;
}

pub fn scrollBy(delta: f32) void {
    if (doc != null) editor.scrollBy(delta) else scroll_y = @max(scroll_y + delta, 0.0);
}

// ---- text input ------------------------------------------------------------------------

fn editorBox(state: *runtime.AppState, body: palette.Rect) palette.Rect {
    return if (doc != null) buildDoc(state, body).editor else .{};
}

pub fn press(state: *runtime.AppState, body: palette.Rect, action: controller.HitAction, index: usize, x: f32, y: f32, clicks: u8) void {
    if (action != .skill_text) {
        // Save leaves the keyboard in the text; other buttons take it.
        if (action != .skill_control or index != @backingInt(Control.save)) editor.blur();
        return activate(state, action, index);
    }
    focusEditor(state);
    editor.press(state.allocator, editorBox(state, body), x, y, clicks);
    state.markDirty();
}

pub fn openMenu(state: *runtime.AppState, x: f32, y: f32) void {
    focusEditor(state);
    editor.openMenu(x, y);
    state.markDirty();
}

pub fn handleMenuPointer(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32, button: u8, down: bool) bool {
    return editor.handleMenuPointer(state, editorBox(state, body), x, y, button, down);
}

pub fn dragTo(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32) bool {
    if (!editor.dragging or !editor.dragTo(state.allocator, editorBox(state, body), x, y)) return false;
    state.markDirty();
    return true;
}

pub fn endDrag() bool {
    return editor.endDrag();
}

pub fn blur() void {
    editor.blur();
}

/// A drag or the open menu keeps the pointer wherever it is.
pub fn ownsPointer() bool {
    return editor.dragging or editor.menu != null;
}

pub fn wantsTextInput(state: *const runtime.AppState) bool {
    return state.companion_controller.full_tab == .skills and editor.focused and !editor.read_only;
}

pub fn cursorAt(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32) ?palette.platform.CursorShape {
    if (doc == null) return null;
    return editor.cursorAt(state.allocator, editorBox(state, body), x, y);
}

/// Keys for the focused text. Escape returns to its keyboard stop; Tab and
/// Shift+Tab move on through the tab's stops.
pub fn handleKey(state: *runtime.AppState, body: palette.Rect, event: *const palette.event.KeyEvent) bool {
    if (!editor.focused or !event.down or doc == null) return false;
    defer state.markDirty();
    if (event.mod.primary() and event.key == .s) {
        save(state);
        return true;
    }
    const companion = &state.companion_controller;
    if (event.key == .tab) {
        editor.blur();
        draw.focusStop(companion, .skill_text, 0, if (event.mod.shift) .previous else .next);
        return true;
    }
    if (editor.handleKey(state, editorBox(state, body), event)) return true;
    if (event.key != .escape) return false;
    editor.blur();
    draw.focusStop(companion, .skill_text, 0, .same);
    return true;
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!editor.focused or doc == null) return false;
    if (editor.insert(state.allocator, text) catch false) doc.?.confirm = .none;
    state.markDirty();
    return true;
}

// ---- drawing ---------------------------------------------------------------------------

pub fn render(state: *runtime.AppState, body: palette.Rect) void {
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    if (unavailable(state)) |text| return draw.panelMessage(state, body, text);
    if (doc == null and store.loaded() and store.skills().len == 0 and store.listError().len == 0 and notice.slice().len == 0) {
        const name = state.companion_controller.identity.name.slice();
        return companion_ui.renderTabEmpty(state, body, "No skills yet", draw.frameText(state, "A skill is a set of instructions {s} follows for a certain kind of task. Ask {s} to turn something into a skill and it shows up here.", .{ name, name }));
    }
    const view: DocView = if (doc != null) buildDoc(state, body) else .{ .items = buildList(state, body), .editor = .{} };
    for (view.items.list.items) |item| switch (item) {
        .card => |card| {
            const visible = draw.intersect(card.rect, body);
            const hovered = state.companion_controller.menu == .none and draw.contains(visible, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
            draw.panel(state, card.rect, if (hovered) draw.opaqueOver(chrome.surface, chrome.menu_hover) else draw.opaqueOver(chrome.surface, theme.withAlpha(chrome.text, 8)), chrome.hairline, theme.ui.RADIUS_MD * s, body);
        },
        .text => |line| draw.drawText(state, line.rect, line.value, draw.toneColor(line.tone), line.font, if (line.bold) .ui_bold else .ui, body),
        .control => |entry| draw.panelButton(state, entry.rect, entry.label, entry.tone, body),
    };
    if (view.editor.h <= 0.0) return;
    editor.render(state, view.editor);
    editor.renderMenu(state, view.editor);
}

test "reopening a skill during a stashed save resolves its stash on save outcome" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        reset(allocator);
        store.reset();
        state.lifecycle.clearDirty();
        state.deinit();
    }
    reset(allocator);
    store.reset();

    target = .{};
    target.companion.set("cmp-1");
    var skill_name: store.Name = .{};
    skill_name.set("deploy");
    var base_fp: store.Fingerprint = .{};
    base_fp.set("fp-1");

    // Simulate a stashed draft whose save was in flight when the user switched away,
    // followed by reopening the same skill (so doc.?.saving is null) before the outcome returns.
    try stashes.append(allocator, .{
        .target = target,
        .name = skill_name,
        .base = base_fp,
        .text = try allocator.dupe(u8, "updated skill body"),
        .saving = true,
    });
    try editor.load(allocator, "old skill body");
    doc = .{ .name = skill_name, .shown = true, .base = base_fp, .clean = editor.revision, .saving = null };

    // A failed save outcome must clear the stashed save and restore the draft for editing.
    var fail_outcome: store.Outcome = .{
        .kind = .write,
        .target = target,
        .name = skill_name,
        .ok = false,
        .conflict = true,
    };
    fail_outcome.message.set("Conflict saving skill.");
    applyOutcome(&state, &fail_outcome);

    try std.testing.expectEqual(@as(usize, 0), stashes.items.len);
    try std.testing.expect(doc.?.editing);
    try std.testing.expect(doc.?.conflict);
    try std.testing.expectEqualStrings("updated skill body", editor.value());

    // Now test a successful stashed save outcome when the skill was reopened before completion.
    doc.?.editing = false;
    doc.?.saving = null;
    try stashes.append(allocator, .{
        .target = target,
        .name = skill_name,
        .base = base_fp,
        .text = try allocator.dupe(u8, "saved body"),
        .saving = true,
    });
    var ok_outcome: store.Outcome = .{
        .kind = .write,
        .target = target,
        .name = skill_name,
        .ok = true,
    };
    ok_outcome.fingerprint.set("fp-2");
    applyOutcome(&state, &ok_outcome);
    try std.testing.expectEqual(@as(usize, 0), stashes.items.len);
}
