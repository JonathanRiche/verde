//! Inline editing buffer of a file viewer pane (`Document.edit`).
//!
//! Holds the working copy of one text or markdown file next to the version
//! it was read (or last saved) as, so the pane knows when it has unsaved
//! work. Line endings are normalized to LF while editing and restored on
//! save (`saveContentAlloc`) when the file used CRLF, so the caret never
//! sits between a CR and its LF.
//!
//! Caret, selection and the keyboard behaviour `ui/AGENTS.md` asks of text
//! fields come from `ui/text_edit.zig`'s `Field`; this adds what a code
//! editor needs on top: raw inserts that keep tabs, Enter with the current
//! line's indentation, and snapshot undo/redo. Drawing, hit testing and
//! vertical caret motion (which need measured text) live in
//! `ui/file_viewer.zig`; saving and drafts in `file_viewer_controller.zig`.

const std = @import("std");
const text_edit = @import("../ui/text_edit.zig");
const workspace_files_protocol = @import("headless").workspace_files_protocol;

pub const Field = text_edit.Field;
pub const SHA256_HEX_LEN = workspace_files_protocol.SHA256_HEX_LEN;
pub const MAX_BYTES: usize = @intCast(workspace_files_protocol.MAX_WRITE_BYTES);

/// Undo history bounds: entries and total snapshot bytes.
const MAX_UNDO_ENTRIES: usize = 200;
const MAX_UNDO_BYTES: usize = 32 * 1024 * 1024;
/// Typing within this long of the previous keystroke joins its undo step.
const UNDO_COALESCE_MS: i64 = 1000;

/// What a pending "unsaved changes" prompt resumes once the user answers.
pub const CloseIntent = union(enum) {
    /// Close this pane.
    pane,
    /// Close the whole tabspace with this tab id.
    tab: @import("workspace_layout.zig").WorkspacePaneId,
    /// Leave edit mode (back to the read-only preview).
    stop_editing,
    /// Re-read the file from disk.
    reload,
};

pub const SaveState = enum { idle, saving, failed, conflict };

const EditKind = enum { none, typing, deleting, other };

const Snapshot = struct {
    text: []u8,
    cursor: usize,
};

var next_buffer_id: u64 = 1;

pub const Buffer = struct {
    allocator: std.mem.Allocator,
    /// Unique per buffer, so caches keyed on it never mistake a new buffer
    /// at a reused address for an old one.
    id: u64 = 0,
    field: Field = .{ .multiline = true, .max_bytes = MAX_BYTES },
    /// LF-normalized content as last read from or written to disk.
    base: std.ArrayList(u8) = .empty,
    base_sha: [SHA256_HEX_LEN]u8 = @splat('0'),
    /// The file on disk used CRLF line endings.
    crlf: bool = false,
    /// Bumped on every content change; drawing rebuilds its line model and
    /// drafts are written when it moves.
    revision: u32 = 1,
    dirty: bool = false,
    /// Remembered caret x (drawable px) for Up/Down through short lines.
    goal_x: ?f32 = null,
    /// Bring the caret into view on the next draw.
    reveal_caret: bool = true,
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
    undo_bytes: usize = 0,
    last_edit: EditKind = .none,
    last_edit_ms: i64 = 0,
    last_change_ms: i64 = 0,
    save_state: SaveState = .idle,
    /// Static text explaining `.failed` / `.conflict`.
    save_message: []const u8 = "",
    save_generation: u32 = 0,
    /// The file changed on disk under unsaved edits.
    disk_changed: bool = false,
    /// "Unsaved changes" prompt shown in the pane, and what it resumes.
    close_prompt: ?CloseIntent = null,
    /// Run `close_prompt`'s intent once the save in flight succeeds.
    close_after_save: bool = false,
    /// Overwrite was chosen on a conflict: the next read refreshes
    /// `base_sha` and saves again.
    overwrite_pending: bool = false,
    /// Revision last written to the draft file (0: none on disk).
    draft_revision: u32 = 0,

    /// A buffer holding `disk_text` (as read) with base hash `sha`.
    pub fn init(allocator: std.mem.Allocator, disk_text: []const u8, sha: []const u8) !*Buffer {
        const self = try allocator.create(Buffer);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .id = next_buffer_id };
        next_buffer_id += 1;
        errdefer self.field.deinit(allocator);
        errdefer self.base.deinit(allocator);
        try self.resetToDisk(disk_text, sha);
        return self;
    }

    pub fn destroy(self: *Buffer) void {
        const allocator = self.allocator;
        self.field.deinit(allocator);
        self.base.deinit(allocator);
        self.clearHistory(&self.undo);
        self.undo.deinit(allocator);
        self.clearHistory(&self.redo);
        self.redo.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn text(self: *const Buffer) []const u8 {
        return self.field.text.items;
    }

    /// Replaces both the working copy and the base with `disk_text`
    /// (discarding edits and history), keeping the caret where it fits.
    pub fn resetToDisk(self: *Buffer, disk_text: []const u8, sha: []const u8) !void {
        self.crlf = std.mem.indexOf(u8, disk_text, "\r\n") != null;
        self.base.clearRetainingCapacity();
        try appendNormalized(self.allocator, &self.base, disk_text);
        self.field.text.clearRetainingCapacity();
        try self.field.text.appendSlice(self.allocator, self.base.items);
        self.field.cursor = clampToBoundary(self.field.text.items, self.field.cursor);
        self.field.anchor = null;
        self.setBaseSha(sha);
        self.clearHistory(&self.undo);
        self.clearHistory(&self.redo);
        self.undo_bytes = 0;
        self.last_edit = .none;
        self.dirty = false;
        self.disk_changed = false;
        self.revision +%= 1;
        self.reveal_caret = true;
    }

    /// Restores a saved draft over the current base: `draft` becomes the
    /// working copy (one undo step back to the disk version).
    pub fn restoreDraft(self: *Buffer, draft: []const u8, cursor: usize) !void {
        try self.pushUndo(.other, 0);
        self.field.text.clearRetainingCapacity();
        try appendNormalized(self.allocator, &self.field.text, draft);
        self.field.cursor = clampToBoundary(self.field.text.items, @min(cursor, self.field.text.items.len));
        self.field.anchor = null;
        self.changed(0);
        self.reveal_caret = true;
    }

    pub fn setBaseSha(self: *Buffer, sha: []const u8) void {
        if (sha.len == SHA256_HEX_LEN) @memcpy(&self.base_sha, sha);
    }

    /// Marks the working copy as saved: `saved` (LF-normalized) is now the
    /// disk version with hash `sha`.
    pub fn markSaved(self: *Buffer, saved: []const u8, sha: []const u8) !void {
        self.base.clearRetainingCapacity();
        try self.base.appendSlice(self.allocator, saved);
        self.setBaseSha(sha);
        self.dirty = !std.mem.eql(u8, self.text(), self.base.items);
        self.disk_changed = false;
        self.save_state = .idle;
        self.save_message = "";
    }

    /// Bytes to write: the working copy with the file's line endings.
    pub fn saveContentAlloc(self: *const Buffer, allocator: std.mem.Allocator) ![]u8 {
        if (!self.crlf) return allocator.dupe(u8, self.text());
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.text()) |byte| {
            if (byte == '\n') try out.append(allocator, '\r');
            try out.append(allocator, byte);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Records a content change made directly through `field`.
    pub fn changed(self: *Buffer, now_ms: i64) void {
        self.revision +%= 1;
        self.dirty = !std.mem.eql(u8, self.text(), self.base.items);
        self.goal_x = null;
        self.reveal_caret = true;
        self.last_change_ms = now_ms;
        if (self.save_state == .failed) {
            self.save_state = .idle;
            self.save_message = "";
        }
    }

    /// Snapshot for undo before an edit of `kind`; consecutive typing (or
    /// deleting) within `UNDO_COALESCE_MS` shares one step.
    pub fn beginEdit(self: *Buffer, kind: EditKind, now_ms: i64) !void {
        const coalesce = kind != .other and kind == self.last_edit and now_ms - self.last_edit_ms <= UNDO_COALESCE_MS;
        self.last_edit_ms = now_ms;
        if (coalesce) return;
        try self.pushUndo(kind, now_ms);
    }

    fn pushUndo(self: *Buffer, kind: EditKind, now_ms: i64) !void {
        const copy = try self.allocator.dupe(u8, self.text());
        errdefer self.allocator.free(copy);
        try self.undo.append(self.allocator, .{ .text = copy, .cursor = self.field.cursor });
        self.undo_bytes += copy.len;
        self.clearHistory(&self.redo);
        self.last_edit = kind;
        self.last_edit_ms = now_ms;
        while (self.undo.items.len > 1 and (self.undo.items.len > MAX_UNDO_ENTRIES or self.undo_bytes > MAX_UNDO_BYTES)) {
            const dropped = self.undo.orderedRemove(0);
            self.undo_bytes -= dropped.text.len;
            self.allocator.free(dropped.text);
        }
    }

    /// Undo (`redo_step` false) or redo one step. False when there is none.
    pub fn step(self: *Buffer, redo_step: bool, now_ms: i64) !bool {
        const from = if (redo_step) &self.redo else &self.undo;
        const to = if (redo_step) &self.undo else &self.redo;
        if (from.items.len == 0) return false;
        const snapshot = from.items[from.items.len - 1];
        try to.ensureUnusedCapacity(self.allocator, 1);
        try self.field.text.ensureTotalCapacity(self.allocator, snapshot.text.len);
        const current = try self.allocator.dupe(u8, self.text());
        _ = from.pop();
        if (!redo_step) self.undo_bytes -|= snapshot.text.len;
        to.appendAssumeCapacity(.{ .text = current, .cursor = self.field.cursor });
        if (redo_step) self.undo_bytes += current.len;
        self.field.text.clearRetainingCapacity();
        self.field.text.appendSliceAssumeCapacity(snapshot.text);
        self.allocator.free(snapshot.text);
        self.field.cursor = clampToBoundary(self.field.text.items, snapshot.cursor);
        self.field.anchor = null;
        self.last_edit = .none;
        self.changed(now_ms);
        return true;
    }

    /// Typed or pasted text over the selection. Tabs and newlines are kept
    /// (CR/CRLF become LF); other control characters are dropped. Stops at
    /// the save size limit. True when the text changed.
    pub fn insert(self: *Buffer, bytes: []const u8, now_ms: i64) !bool {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        try appendNormalized(self.allocator, &clean, bytes);
        var write: usize = 0;
        for (clean.items) |byte| {
            if ((byte < 0x20 and byte != '\n' and byte != '\t') or byte == 0x7f) continue;
            clean.items[write] = byte;
            write += 1;
        }
        clean.shrinkRetainingCapacity(write);
        const valid = utf8ValidPrefix(clean.items);
        if (valid.len == 0 and self.field.selection() == null) return false;
        const kind: EditKind = if (valid.len <= 4 and std.mem.indexOfScalar(u8, valid, '\n') == null) .typing else .other;
        try self.beginEdit(kind, now_ms);
        _ = self.field.deleteSelection();
        const room = MAX_BYTES -| self.field.text.items.len;
        const fitted = utf8ValidPrefix(valid[0..@min(valid.len, room)]);
        try self.field.text.insertSlice(self.allocator, self.field.cursor, fitted);
        self.field.cursor += fitted.len;
        self.field.anchor = null;
        self.changed(now_ms);
        return true;
    }

    /// Enter: a newline carrying the current line's leading whitespace.
    pub fn newline(self: *Buffer, now_ms: i64) !bool {
        const value = self.text();
        const start = text_edit.lineStart(value, self.field.cursor);
        var indent_end = start;
        while (indent_end < value.len and indent_end < self.field.cursor and (value[indent_end] == ' ' or value[indent_end] == '\t')) indent_end += 1;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        try line.append(self.allocator, '\n');
        try line.appendSlice(self.allocator, value[start..indent_end]);
        const sel_len = if (self.field.selection()) |sel| sel.end - sel.start else 0;
        const room = MAX_BYTES -| (self.field.text.items.len - sel_len);
        if (room < line.items.len) return false;
        try self.beginEdit(.other, now_ms);
        _ = self.field.deleteSelection();
        try self.field.text.insertSlice(self.allocator, self.field.cursor, line.items);
        self.field.cursor += line.items.len;
        self.field.anchor = null;
        self.changed(now_ms);
        return true;
    }

    /// Backspace/Delete (and their word forms) through `Field`, with undo.
    pub fn deleteKey(self: *Buffer, key: @import("palette").event.Keycode, mod: @import("palette").event.Mods, now_ms: i64) !bool {
        const before = self.field.text.items.len;
        const has_selection = self.field.selection() != null;
        const at_edge = if (key == .backspace) self.field.cursor == 0 else self.field.cursor >= before;
        if (!has_selection and at_edge) return false;
        try self.beginEdit(if (has_selection) .other else .deleting, now_ms);
        _ = try self.field.handleKey(self.allocator, key, mod);
        self.changed(now_ms);
        return true;
    }

    /// Cut: removes the selection (the caller copied it). True when it did.
    pub fn deleteSelection(self: *Buffer, now_ms: i64) !bool {
        if (self.field.selection() == null) return false;
        try self.beginEdit(.other, now_ms);
        _ = self.field.deleteSelection();
        self.changed(now_ms);
        return true;
    }

    /// Puts the caret at the start of 0-based `line` (clamped).
    pub fn moveCaretToLine(self: *Buffer, line: u32) void {
        const value = self.text();
        var offset: usize = 0;
        var remaining = line;
        while (remaining > 0) : (remaining -= 1) {
            const next = std.mem.indexOfScalarPos(u8, value, offset, '\n') orelse break;
            offset = next + 1;
        }
        self.field.moveTo(offset, false);
        self.goal_x = null;
        self.reveal_caret = true;
    }

    /// 0-based line of byte `offset`.
    pub fn lineOf(self: *const Buffer, offset: usize) u32 {
        const value = self.text();
        return @intCast(std.mem.count(u8, value[0..@min(offset, value.len)], "\n"));
    }

    fn clearHistory(self: *Buffer, list: *std.ArrayList(Snapshot)) void {
        for (list.items) |snapshot| self.allocator.free(snapshot.text);
        list.clearRetainingCapacity();
    }
};

/// Appends `bytes` with CRLF and lone CR turned into LF.
fn appendNormalized(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, bytes.len);
    var index: usize = 0;
    while (index < bytes.len) : (index += 1) {
        const byte = bytes[index];
        if (byte == '\r') {
            if (index + 1 < bytes.len and bytes[index + 1] == '\n') continue;
            out.appendAssumeCapacity('\n');
            continue;
        }
        out.appendAssumeCapacity(byte);
    }
}

fn clampToBoundary(value: []const u8, offset: usize) usize {
    var index = @min(offset, value.len);
    while (index > 0 and index < value.len and (value[index] & 0xC0) == 0x80) index -= 1;
    return index;
}

fn utf8ValidPrefix(bytes: []const u8) []const u8 {
    var index: usize = 0;
    while (index < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return bytes[0..index];
        if (index + length > bytes.len) return bytes[0..index];
        _ = std.unicode.utf8Decode(bytes[index .. index + length]) catch return bytes[0..index];
        index += length;
    }
    return bytes;
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;
const sha_a_bytes: [SHA256_HEX_LEN]u8 = @splat('a');
const sha_b_bytes: [SHA256_HEX_LEN]u8 = @splat('b');
const sha_a: []const u8 = &sha_a_bytes;
const sha_b: []const u8 = &sha_b_bytes;

test "edits track dirtiness against the disk version and keep tabs" {
    const buffer = try Buffer.init(testing.allocator, "fn main() {\n}\n", sha_a);
    defer buffer.destroy();
    try testing.expect(!buffer.dirty);
    buffer.field.moveTo(11, false);
    try testing.expect(try buffer.newline(0));
    try testing.expect(try buffer.insert("\treturn;", 10));
    try testing.expectEqualStrings("fn main() {\n\treturn;\n}\n", buffer.text());
    try testing.expect(buffer.dirty);
    // Enter keeps the line's indentation.
    try testing.expect(try buffer.newline(20));
    try testing.expectEqualStrings("fn main() {\n\treturn;\n\t\n}\n", buffer.text());
    try testing.expect(try buffer.step(false, 30));
    try testing.expectEqualStrings("fn main() {\n\treturn;\n}\n", buffer.text());
    // Each step goes back one edit.
    try testing.expect(try buffer.step(false, 40));
    try testing.expectEqualStrings("fn main() {\n\n}\n", buffer.text());
    try testing.expect(try buffer.step(false, 50));
    try testing.expectEqualStrings("fn main() {\n}\n", buffer.text());
    try testing.expect(!buffer.dirty);
    try testing.expect(try buffer.step(true, 60));
    try testing.expect(buffer.dirty);
}

test "CRLF files edit as LF and save with CRLF; saving clears dirty" {
    const buffer = try Buffer.init(testing.allocator, "one\r\ntwo\r\n", sha_a);
    defer buffer.destroy();
    try testing.expect(buffer.crlf);
    try testing.expectEqualStrings("one\ntwo\n", buffer.text());
    buffer.field.moveTo(3, false);
    _ = try buffer.insert("!\r\nx", 0);
    try testing.expectEqualStrings("one!\nx\ntwo\n", buffer.text());
    const content = try buffer.saveContentAlloc(testing.allocator);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("one!\r\nx\r\ntwo\r\n", content);
    try buffer.markSaved(buffer.text(), sha_b);
    try testing.expect(!buffer.dirty);
    try testing.expectEqualStrings(sha_b, &buffer.base_sha);
}

test "drafts restore over the disk text and undo back to it" {
    const buffer = try Buffer.init(testing.allocator, "disk\n", sha_a);
    defer buffer.destroy();
    try buffer.restoreDraft("draft\n", 3);
    try testing.expect(buffer.dirty);
    try testing.expectEqual(@as(usize, 3), buffer.field.cursor);
    try testing.expect(try buffer.step(false, 0));
    try testing.expectEqualStrings("disk\n", buffer.text());
    try testing.expect(!buffer.dirty);
}

test "control characters are dropped and caret lines are found" {
    const buffer = try Buffer.init(testing.allocator, "a\nb\nc", sha_a);
    defer buffer.destroy();
    buffer.moveCaretToLine(2);
    try testing.expectEqual(@as(usize, 4), buffer.field.cursor);
    try testing.expectEqual(@as(u32, 2), buffer.lineOf(buffer.field.cursor));
    _ = try buffer.insert("\x01z\x7f", 0);
    try testing.expectEqualStrings("a\nb\nzc", buffer.text());
    buffer.moveCaretToLine(99);
    try testing.expectEqual(@as(usize, 4), buffer.field.cursor);
}

test "undo step keeps text, stacks, and undo_bytes intact on allocation failure" {
    const gpa = testing.allocator;
    const buffer = try Buffer.init(gpa, "alpha", sha_a);
    defer buffer.destroy();
    buffer.field.moveTo(5, false);
    try testing.expect(try buffer.insert(" beta", 1000));
    const bytes_before = buffer.undo_bytes;
    const undo_len_before = buffer.undo.items.len;

    var fail_index: usize = 0;
    while (fail_index < 4) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const orig = buffer.allocator;
        buffer.allocator = failing.allocator();
        const res = buffer.step(false, 2000);
        buffer.allocator = orig;
        if (res) |_| {
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqualStrings("alpha beta", buffer.text());
            try testing.expectEqual(undo_len_before, buffer.undo.items.len);
            try testing.expectEqual(@as(usize, 0), buffer.redo.items.len);
            try testing.expectEqual(bytes_before, buffer.undo_bytes);
        }
    }
}

test "newline at the size limit leaves selection and undo history untouched" {
    const gpa = testing.allocator;
    const initial = try gpa.alloc(u8, MAX_BYTES);
    defer gpa.free(initial);
    @memset(initial, 'a');
    initial[0] = ' ';
    initial[1] = ' ';

    const buffer = try Buffer.init(gpa, initial, sha_a);
    defer buffer.destroy();
    // Create a redo entry so we verify newline refusal does not wipe redo.
    buffer.field.anchor = 2;
    buffer.field.cursor = 3;
    try testing.expect(try buffer.insert("b", 10));
    try testing.expect(try buffer.step(false, 20));
    try testing.expectEqual(@as(usize, 1), buffer.redo.items.len);
    const undo_before = buffer.undo.items.len;
    const rev_before = buffer.revision;

    // Caret after leading two-space indent (indent is 2 bytes, so newline needs 3 bytes);
    // selecting 1 byte leaves room = 1 < 3.
    buffer.field.anchor = 2;
    buffer.field.cursor = 3;
    try testing.expect(!(try buffer.newline(30)));
    try testing.expectEqual(MAX_BYTES, buffer.text().len);
    try testing.expectEqual(undo_before, buffer.undo.items.len);
    try testing.expectEqual(@as(usize, 1), buffer.redo.items.len);
    try testing.expectEqual(rev_before, buffer.revision);
    try testing.expect(!buffer.dirty);
}
