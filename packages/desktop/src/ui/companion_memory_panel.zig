//! Memory tab of the companion right panel. SOUL, USER and MEMORY open whole
//! in an editable field (Ctrl/Cmd+S or Save writes); "Topics & journal" is a
//! read-only view. Each file keeps its own draft: a background read, another
//! file, another companion or a failed save never drops one. A file that is
//! not held completely is read-only and says why. A save names the version its
//! draft started from, so it never replaces something the companion wrote since.

const std = @import("std");
const palette = @import("palette");

const controller = @import("../state/companion_controller.zig");
const companion_log = @import("../daemon/companion_log.zig");
const memory_docs = @import("../state/companion_memory.zig");
const draw = @import("companion_rules_panel.zig");
const Editor = @import("companion_text_editor.zig");
const runtime = @import("runtime.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");

const log = std.log.scoped(.companion_memory_panel);

const LABELS = [_][]const u8{ "SOUL", "USER", "MEMORY", "Topics & journal" };
const FILE_COUNT = memory_docs.FILES.len;
const NOTES = FILE_COUNT;
const CHIP_H: f32 = 24.0;
const STATUS_FONT: f32 = 11.0;
const STATUS_LINE_H: f32 = 16.0;
const MAX_STATUS_LINES: usize = 4;
const SAVE_W: f32 = 72.0;
const SAVE_H: f32 = 28.0;
/// Indexes of the `.memory_save` controls.
const SAVE = 0;
const COPY_DRAFT = 1;
const RELOAD = 2;
const CONFLICT_LABELS = [_][]const u8{ "Copy my draft", "Reload, drop my draft" };
const CHANGED = "This file changed since you started editing, so it was not saved over. Your draft is still here. Reloading shows the newer text and drops the draft, so copy it first if you need it.";
/// The daemon's version of a file body.
const Fingerprint = [16]u8;

var editors: [LABELS.len]Editor = blk: {
    var all: [LABELS.len]Editor = @splat(Editor.init(memory_docs.MAX_FILE_BYTES));
    all[NOTES].read_only = true;
    break :blk all;
};
/// Companion whose text the editors hold.
var owner: memory_docs.CompanionId = .{};
/// Read each editor was last filled from; null while it holds nothing real.
var generations: [LABELS.len]?u32 = @splat(null);
/// Editor revision that matches the file; anything else is a draft.
var clean: [LABELS.len]u64 = @splat(0);
/// Version of the file body each draft started from; every save sends it.
var bases: [LABELS.len]Fingerprint = @splat(@splat(0));
var save_errors: [FILE_COUNT][]const u8 = @splat("");
/// Copy and editor revision of the save in flight.
var sent: std.ArrayListUnmanaged(u8) = .empty;
var sent_revision: u64 = 0;

/// Drafts of companions that are not on screen.
const Stash = struct { owner: memory_docs.CompanionId, file: usize, base: Fingerprint, text: []u8 };
var stashes: std.ArrayListUnmanaged(Stash) = .empty;

/// Drops all text, drafts included (tests).
pub fn reset(allocator: std.mem.Allocator) void {
    for (&editors) |*editor| editor.deinit(allocator);
    editors[NOTES].read_only = true;
    for (stashes.items) |stash| allocator.free(stash.text);
    stashes.deinit(allocator);
    stashes = .empty;
    sent.deinit(allocator);
    sent = .empty;
    owner = .{};
    generations = @splat(null);
    clean = @splat(0);
    save_errors = @splat("");
}

pub fn editorFor(file: usize) *Editor {
    return &editors[file];
}

fn currentFile(state: *const runtime.AppState) usize {
    return @min(state.companion_controller.memory_file, NOTES);
}

fn dirty(file: usize) bool {
    return editors[file].revision != clean[file];
}

const hash = companion_log.fingerprint;

/// `file` holds a draft and is no longer the text the draft started from.
fn conflicted(state: *const runtime.AppState, file: usize) bool {
    const docs = &state.companion_controller.memory_docs;
    if (file >= FILE_COUNT or !dirty(file) or docs.saving != null or !docs.loadedFor(owner.slice())) return false;
    return !std.mem.eql(u8, &bases[file], &hash(docs.bodies[file].items));
}

/// Shows the file as it is now instead of the draft.
fn reload(state: *runtime.AppState, file: usize) void {
    const docs = &state.companion_controller.memory_docs;
    if (!conflicted(state, file)) return;
    editors[file].load(state.allocator, docs.bodies[file].items) catch |err| {
        log.err("could not reload a memory file: {s}", .{@errorName(err)});
        return;
    };
    clean[file] = editors[file].revision;
    bases[file] = hash(docs.bodies[file].items);
    save_errors[file] = "";
    state.companion_controller.main_focus = null;
    focus(state);
}

/// Follows the active companion, a finished save and the last read.
pub fn sync(state: *runtime.AppState) void {
    const allocator = state.allocator;
    const docs = &state.companion_controller.memory_docs;
    const active = state.companion_roster.activeConst();
    const id = if (active) |entry| (if (entry.is_remote) "" else entry.id.slice()) else "";
    if (!owner.eql(id)) {
        stashDrafts(allocator) catch |err| {
            // Keep the drafts and their owner on screen rather than lose them.
            log.err("could not keep memory drafts: {s}", .{@errorName(err)});
            return;
        };
        owner.set(id);
        generations = @splat(null);
        save_errors = @splat("");
        for (&editors, &clean) |*editor, *revision| {
            editor.blur();
            editor.load(allocator, "") catch {};
            revision.* = editor.revision;
        }
    }
    if (docs.takeSaveResult()) |result| if (owner.eql(result.id.slice())) {
        const file = result.file;
        save_errors[file] = if (result.ok) "" else result.message;
        // The saved text is now the file; edits made since stay a draft.
        if (result.ok and docs.loadedFor(id)) if (docs.setBody(allocator, file, sent.items)) |_| {
            bases[file] = hash(sent.items);
            if (editors[file].revision == sent_revision) clean[file] = sent_revision;
        } else |err| log.warn("saved memory shows again after the next read: {s}", .{@errorName(err)});
    };
    if (!docs.loadedFor(id)) return;
    for (&editors, 0..) |*editor, file| {
        const body = if (file == NOTES) docs.notes.items else docs.bodies[file].items;
        if (file != NOTES) editor.read_only = docs.problems[file] != .none and !dirty(file);
        if (generations[file] == docs.generation) continue;
        const first = generations[file] == null;
        if (dirty(file) and !std.mem.eql(u8, editor.value(), body)) {
            generations[file] = docs.generation;
            continue;
        }
        editor.load(allocator, body) catch |err| {
            log.err("could not load a memory file: {s}", .{@errorName(err)});
            continue;
        };
        clean[file] = editor.revision;
        bases[file] = hash(body);
        generations[file] = docs.generation;
        if (first and file != NOTES) restoreDraft(allocator, file);
    }
}

fn stashDrafts(allocator: std.mem.Allocator) !void {
    for (0..FILE_COUNT) |file| {
        if (!dirty(file) or owner.isEmpty()) continue;
        const text = try allocator.dupe(u8, editors[file].value());
        errdefer allocator.free(text);
        try stashes.append(allocator, .{ .owner = owner, .file = file, .base = bases[file], .text = text });
        // Stashed: a retry after a later failure must not add it twice.
        clean[file] = editors[file].revision;
    }
}

fn restoreDraft(allocator: std.mem.Allocator, file: usize) void {
    for (stashes.items, 0..) |stash, index| {
        if (stash.file != file or !stash.owner.eql(owner.slice())) continue;
        editors[file].load(allocator, stash.text) catch return;
        editors[file].read_only = false;
        bases[file] = stash.base;
        allocator.free(stash.text);
        _ = stashes.orderedRemove(index);
        return;
    }
}

/// Why `file` cannot be saved right now; empty when it can.
fn refusal(state: *const runtime.AppState, file: usize) []const u8 {
    if (file >= FILE_COUNT) return "Topics and journal are read-only.";
    const docs = &state.companion_controller.memory_docs;
    const active = state.companion_roster.activeConst() orelse return "No companion is selected.";
    if (generations[file] == null or !owner.eql(active.id.slice()) or !docs.loadedFor(owner.slice())) return "This file has not loaded completely yet, so it can't be saved.";
    if (docs.problems[file] != .none) return docs.problems[file].reason();
    if (editors[file].value().len > memory_docs.MAX_FILE_BYTES) return memory_docs.Problem.too_large.reason();
    if (conflicted(state, file)) return CHANGED;
    return "";
}

pub fn save(state: *runtime.AppState) void {
    const file = currentFile(state);
    sync(state);
    if (file >= FILE_COUNT or state.companion_controller.memory_docs.saving != null) return;
    state.markDirty();
    save_errors[file] = refusal(state, file);
    if (save_errors[file].len > 0) return;
    sent.clearRetainingCapacity();
    sent.appendSlice(state.allocator, editors[file].value()) catch {
        save_errors[file] = "There is not enough memory to save this file.";
        return;
    };
    sent_revision = editors[file].revision;
    if (!state.writeCompanionMemory(file, sent.items, &bases[file])) save_errors[file] = "Too many companion changes at once. Try again in a moment.";
}

const Status = struct { text: []const u8, warning: bool = false };

fn status(state: *runtime.AppState, file: usize) Status {
    const docs = &state.companion_controller.memory_docs;
    if (file == NOTES) return .{ .text = "Read-only" };
    if (docs.problems[file] != .none) return .{ .text = docs.problems[file].reason(), .warning = true };
    if (conflicted(state, file)) return .{ .text = CHANGED, .warning = true };
    if (save_errors[file].len > 0) return .{ .text = draw.frameText(state, "Not saved. {s}", .{save_errors[file]}), .warning = true };
    if (editors[file].refused) return .{ .text = "That text would go over the 64 KB limit, so it was not added.", .warning = true };
    if (docs.saving) |saving| if (saving.file == file and saving.id.eql(owner.slice())) return .{ .text = "Saving…" };
    if (dirty(file)) return .{ .text = "Unsaved changes · Ctrl+S saves" };
    return .{ .text = draw.frameText(state, "{s}.md", .{LABELS[file]}) };
}

// ---- layout ----------------------------------------------------------------------------

const Layout = struct {
    chips: [LABELS.len]palette.Rect,
    editor: palette.Rect,
    status: palette.Rect,
    save: palette.Rect,
    /// `CONFLICT_LABELS`; empty unless the file has a conflict.
    conflict: [CONFLICT_LABELS.len]palette.Rect = @splat(.{}),
};

fn layoutTab(state: *runtime.AppState, body: palette.Rect) Layout {
    const s = theme.displayScaleFactor();
    var out: Layout = .{ .chips = undefined, .editor = undefined, .status = undefined, .save = undefined };
    var x = body.x;
    var y = body.y;
    for (LABELS, &out.chips) |label, *chip| {
        const w = text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * s, label) + 16.0 * s;
        if (x + w > body.x + body.w and x > body.x) {
            x = body.x;
            y += (CHIP_H + 4.0) * s;
        }
        chip.* = .{ .x = x, .y = y, .w = w, .h = CHIP_H * s };
        x += w + 4.0 * s;
    }
    const file = currentFile(state);
    const save_w: f32 = if (file == NOTES) 0.0 else SAVE_W * s;
    out.status = .{ .x = body.x, .y = 0.0, .w = @max(body.w - save_w - 8.0 * s, 0.0), .h = 0.0 };
    var ranges: [MAX_STATUS_LINES]draw.Range = undefined;
    const lines = draw.wrap(status(state, file).text, out.status.w, .ui, STATUS_FONT * s, &ranges, true);
    out.status.h = @as(f32, @floatFromInt(lines)) * STATUS_LINE_H * s;
    const footer_h = @max(out.status.h, SAVE_H * s);
    const footer_y = body.y + body.h - footer_h;
    out.status.y = footer_y + (footer_h - out.status.h) * 0.5;
    out.save = .{ .x = body.x + body.w - save_w, .y = footer_y, .w = save_w, .h = SAVE_H * s };
    const top = y + (CHIP_H + 8.0) * s;
    var bottom = footer_y - 8.0 * s;
    if (conflicted(state, file)) {
        // Above the footer, wrapping when the panel is narrow.
        var row_x = body.x;
        var row: f32 = 0.0;
        for (CONFLICT_LABELS, &out.conflict) |label, *rect| {
            const w = @min(text_measure.textWidth(.ui_bold, draw.BUTTON_FONT * s, label) + 16.0 * s, body.w);
            if (row_x + w > body.x + body.w and row_x > body.x) {
                row_x = body.x;
                row += 1.0;
            }
            rect.* = .{ .x = row_x, .y = row * (SAVE_H + 4.0) * s, .w = w, .h = SAVE_H * s };
            row_x += w + 6.0 * s;
        }
        bottom -= (row + 1.0) * (SAVE_H + 4.0) * s;
        for (&out.conflict) |*rect| rect.y += bottom + 4.0 * s;
    }
    out.editor = .{ .x = body.x, .y = top, .w = body.w, .h = @max(bottom - top, 0.0) };
    return out;
}

fn ready(state: *const runtime.AppState) bool {
    return !owner.isEmpty() and generations[currentFile(state)] != null;
}

/// Memory lives with the companion; another device's can't be read here.
fn elsewhere(state: *runtime.AppState) ?[]const u8 {
    const active = state.companion_roster.activeConst() orelse return null;
    if (!active.is_remote) return null;
    return draw.frameText(state, "{s}'s memory lives on {s}. Open Verde there to read or edit it.", .{ active.name.slice(), active.hostLabelSlice() });
}

pub fn registerHits(state: *runtime.AppState, body: palette.Rect) void {
    if (elsewhere(state) != null) return;
    sync(state);
    const companion = &state.companion_controller;
    const tab = layoutTab(state, body);
    for (tab.chips, 0..) |rect, index| draw.addControl(companion, rect, .memory_file, index);
    if (!ready(state)) return;
    draw.addControl(companion, tab.editor, .memory_text, 0);
    if (conflicted(state, currentFile(state))) for (tab.conflict, 0..) |rect, index| draw.addControl(companion, rect, .memory_save, COPY_DRAFT + index);
    draw.addControl(companion, tab.save, .memory_save, SAVE);
}

// ---- input -----------------------------------------------------------------------------

/// A click, or Enter/Space on the control's keyboard stop.
pub fn activate(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    switch (action) {
        .memory_file => {
            blur();
            state.companion_controller.memory_file = @min(index, NOTES);
        },
        .memory_save => switch (index) {
            COPY_DRAFT => state.setSidebarNotice(if (state.setClipboardText(editors[currentFile(state)].value())) "Copied your draft." else "Failed to copy your draft."),
            RELOAD => reload(state, currentFile(state)),
            else => save(state),
        },
        .memory_text => focus(state),
        else => {},
    }
    state.markDirty();
}

fn focus(state: *runtime.AppState) void {
    editors[currentFile(state)].focused = true;
    state.blurPaletteComposer();
    state.blurCompanionComposer();
    state.companion_controller.main_focus = null;
    state.companion_controller.main_focus_visible = false;
}

pub fn press(state: *runtime.AppState, body: palette.Rect, action: controller.HitAction, index: usize, x: f32, y: f32, clicks: u8) void {
    if (action != .memory_text) return activate(state, action, index);
    focus(state);
    editors[currentFile(state)].press(state.allocator, layoutTab(state, body).editor, x, y, clicks);
    state.markDirty();
}

pub fn openMenu(state: *runtime.AppState, x: f32, y: f32) void {
    focus(state);
    editors[currentFile(state)].openMenu(x, y);
    state.markDirty();
}

pub fn handleMenuPointer(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32, button: u8, down: bool) bool {
    return editors[currentFile(state)].handleMenuPointer(state, layoutTab(state, body).editor, x, y, button, down);
}

pub fn dragTo(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32) bool {
    const editor = &editors[currentFile(state)];
    if (!editor.dragging or !editor.dragTo(state.allocator, layoutTab(state, body).editor, x, y)) return false;
    state.markDirty();
    return true;
}

pub fn endDrag() bool {
    var ended = false;
    for (&editors) |*editor| ended = editor.endDrag() or ended;
    return ended;
}

pub fn scrollBy(state: *runtime.AppState, delta: f32) void {
    editors[currentFile(state)].scrollBy(delta);
}

pub fn blur() void {
    for (&editors) |*editor| editor.blur();
}

pub fn focused(state: *const runtime.AppState) bool {
    return editors[currentFile(state)].focused;
}

pub fn wantsTextInput(state: *const runtime.AppState) bool {
    return state.companion_controller.full_tab == .memory and focused(state) and !editors[currentFile(state)].read_only;
}

/// A drag or the open menu keeps the pointer wherever it is.
pub fn ownsPointer(state: *const runtime.AppState) bool {
    const editor = &editors[currentFile(state)];
    return editor.dragging or editor.menu != null;
}

pub fn cursorAt(state: *runtime.AppState, body: palette.Rect, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!ready(state)) return null;
    return editors[currentFile(state)].cursorAt(state.allocator, layoutTab(state, body).editor, x, y);
}

/// Keys for the focused text. Escape returns to its keyboard stop; Tab and
/// Shift+Tab move on through the tab's stops.
pub fn handleKey(state: *runtime.AppState, body: palette.Rect, event: *const palette.event.KeyEvent) bool {
    if (!focused(state) or !event.down) return false;
    if (event.mod.primary() and event.key == .s) {
        save(state);
        return true;
    }
    const editor = &editors[currentFile(state)];
    if (event.key == .tab) {
        blur();
        draw.focusStop(&state.companion_controller, .memory_text, 0, if (event.mod.shift) .previous else .next);
        state.markDirty();
        return true;
    }
    if (editor.handleKey(state, layoutTab(state, body).editor, event)) return true;
    if (event.key != .escape) return false;
    blur();
    draw.focusStop(&state.companion_controller, .memory_text, 0, .same);
    state.markDirty();
    return true;
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!focused(state)) return false;
    _ = editors[currentFile(state)].insert(state.allocator, text) catch |err| log.err("typing failed: {s}", .{@errorName(err)});
    state.markDirty();
    return true;
}

// ---- drawing ---------------------------------------------------------------------------

pub fn render(state: *runtime.AppState, body: palette.Rect) void {
    const s = theme.displayScaleFactor();
    const chrome = theme.companionChrome();
    if (elsewhere(state)) |text| return draw.panelMessage(state, body, text);
    sync(state);
    const file = currentFile(state);
    const tab = layoutTab(state, body);
    for (LABELS, tab.chips, 0..) |label, rect, index| draw.panelChip(state, rect, label, index == file, body);
    if (!ready(state)) return draw.panelMessage(state, tab.editor, if (state.companion_controller.memory_docs.read_failed) "Memory could not be loaded. Switch tabs to try again." else "Loading memory…");
    const editor = &editors[file];
    if (file == NOTES and editor.value().len == 0) return draw.panelMessage(state, tab.editor, "No topics or journal entries yet.");
    editor.render(state, tab.editor);
    const note = status(state, file);
    var ranges: [MAX_STATUS_LINES]draw.Range = undefined;
    const count = draw.wrap(note.text, tab.status.w, .ui, STATUS_FONT * s, &ranges, true);
    for (ranges[0..count], 0..) |range, index| {
        const line: palette.Rect = .{ .x = tab.status.x, .y = tab.status.y + @as(f32, @floatFromInt(index)) * STATUS_LINE_H * s, .w = tab.status.w, .h = STATUS_LINE_H * s };
        draw.drawText(state, line, note.text[range.start..range.end], if (note.warning) chrome.warning else chrome.text_subtle, STATUS_FONT * s, .ui, body);
    }
    if (conflicted(state, file)) for (CONFLICT_LABELS, tab.conflict) |label, rect| draw.panelButton(state, rect, label, .normal, body);
    if (file != NOTES) draw.panelButton(state, tab.save, "Save", if (dirty(file) and refusal(state, file).len == 0) .primary else .muted, body);
    editor.renderMenu(state, tab.editor);
}
