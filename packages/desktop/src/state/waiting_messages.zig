//! Keeps on disk what the person sent but no agent has yet, so a crash or a
//! power cut does not lose it. After the next start it is in the composer,
//! never sent by itself.

const std = @import("std");
const chat_controller = @import("chat_controller.zig");
const chat_types = @import("chat_types.zig");
const daemon_client = @import("../daemon/client.zig");
const platform_runtime = @import("platform_runtime");
const project_state = @import("project.zig");
const storage_mod = @import("storage.zig");

const log = std.log.scoped(.native_shell);
const ChatImageAttachment = chat_types.ChatImageAttachment;
const ChatThread = chat_types.ChatThread;
const PendingFollowup = chat_types.PendingFollowup;

const FILE_NAME = "waiting-messages.json";
const RETRY_MS: i64 = 5_000;
const RETRY_MAX_MS: i64 = 60_000;
const ASK_TIMEOUT_MS = 500;

const Image = struct { path: []const u8, mime: []const u8, byte_size: usize };

const Kind = enum {
    /// A composer Verde put messages back into, until the draft itself is saved.
    composer,
    /// On its way to the daemon as `turn_id`; it may have started.
    starting,
    /// Offered to the running turn `turn_id`; it may have joined it.
    joining,
    waiting,
};

pub const Record = struct {
    kind: Kind,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    text: []const u8,
    images: []const Image = &.{},
    turn_id: ?[]const u8 = null,
    /// Names the transcript row the message became once an agent had it.
    message_id: ?[]const u8 = null,
    /// It may have arrived, so only the person sends it again.
    unconfirmed: ?bool = null,
    /// A composer the daemon never got, since another device closed the chat
    /// first. Only an open chat can have it.
    unsaved: ?bool = null,

    fn inChat(self: Record, other: Record) bool {
        return std.mem.eql(u8, self.workspace_id, other.workspace_id) and std.mem.eql(u8, self.local_thread_id, other.local_thread_id);
    }
};

/// One entry of the file. What this version cannot read, a later one wrote.
const Entry = union(enum) {
    record: Record,
    foreign: std.json.Value,

    pub fn jsonStringify(self: Entry, writer: anytype) !void {
        switch (self) {
            inline else => |value| try writer.write(value),
        }
    }
};

/// What the daemon says about a turn. Without an answer nothing is decided.
pub const TurnFate = enum { started, running, not_started, unknown, no_answer };
pub const ChatFate = enum { exists, gone, unknown, no_answer };

pub const State = struct {
    /// The file holds something.
    on_disk: bool = false,
    /// Of the file's content, so an unchanged list is not written again.
    hash: u64 = 0,
    /// The file does not say yet what the window shows; `poll` writes it.
    behind: bool = false,
    next_save_ms: i64 = 0,
    told_unsaved: bool = false,
    /// Chats whose refilled composer is not in the saved drafts yet.
    refilled: std.ArrayList(Chat) = .empty,
    /// Records without a place yet: their chat is not open, or the daemon has
    /// not said whether the message started. Strings live in `arena`, as those
    /// of `foreign`.
    unplaced: std.ArrayList(Record) = .empty,
    foreign: []const std.json.Value = &.{},
    arena: ?std.heap.ArenaAllocator = null,
    next_try_ms: i64 = 0,
    retry_ms: i64 = RETRY_MS,
    /// This chat's composer holds a message that is being sent.
    sending: ?Sending = null,
    joining: ?Joining = null,
    /// Where a file nobody can read was put, until the person is told.
    damaged_path: ?[]u8 = null,
    /// A file nobody has read is still there, so nothing may replace it.
    blocked: bool = false,
    /// Ends with the process, however that ends.
    lock: ?std.Io.File = null,
    /// Another window has the lock, so this one leaves the file alone.
    elsewhere: bool = false,
    /// Apart from `next_try_ms`, or waiting for the lock would hold up `place`.
    next_lock_ms: i64 = 0,

    const Chat = struct {
        workspace_id: []u8,
        local_thread_id: []u8,

        fn deinit(self: Chat, allocator: std.mem.Allocator) void {
            allocator.free(self.workspace_id);
            allocator.free(self.local_thread_id);
        }
    };
    /// `own` is what the person typed there, set aside for the moment.
    const Sending = struct { thread: *const ChatThread, own: ?*const chat_controller.ThreadDraftSnapshot };
    const Joining = struct { followup_id: u64, turn_id: []const u8, message_id: []const u8 };

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.clearRefilled(allocator);
        self.refilled.deinit(allocator);
        self.unplaced.deinit(allocator);
        if (self.damaged_path) |path| allocator.free(path);
        if (self.arena) |*arena| arena.deinit();
        if (self.lock) |lock| lock.close(std.Io.Threaded.global_single_threaded.io());
        self.* = .{};
    }

    fn strings(self: *State, allocator: std.mem.Allocator) std.mem.Allocator {
        if (self.arena == null) self.arena = .init(allocator);
        return self.arena.?.allocator();
    }

    fn clearRefilled(self: *State, allocator: std.mem.Allocator) void {
        while (self.refilled.pop()) |chat| chat.deinit(allocator);
    }

    fn forgetRefilled(self: *State, allocator: std.mem.Allocator, local_thread_id: []const u8) void {
        var index = self.refilled.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, self.refilled.items[index].local_thread_id, local_thread_id)) self.refilled.orderedRemove(index).deinit(allocator);
        }
    }
};

/// Remembers that this chat's composer holds messages until its draft is saved.
pub fn noteRefilled(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) void {
    const saved = &self.chat_controller.waiting_messages;
    for (saved.refilled.items) |chat| {
        if (std.mem.eql(u8, chat.workspace_id, workspace_id) and std.mem.eql(u8, chat.local_thread_id, local_thread_id)) return;
    }
    saved.refilled.ensureUnusedCapacity(self.allocator, 1) catch return;
    const workspace = self.allocator.dupe(u8, workspace_id) catch return;
    const thread = self.allocator.dupe(u8, local_thread_id) catch {
        self.allocator.free(workspace);
        return;
    };
    saved.refilled.appendAssumeCapacity(.{ .workspace_id = workspace, .local_thread_id = thread });
}

/// Writes what waits now. Called on every change, so the file never knows
/// less than the window shows.
pub fn save(self: anytype) void {
    const saved = &self.chat_controller.waiting_messages;
    if (saved.elsewhere) return;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    if (write(self, arena.allocator())) {
        saved.behind = false;
        saved.told_unsaved = false;
    } else |err| {
        log.warn("failed to save the waiting messages: {s}", .{@errorName(err)});
        saved.behind = true;
        saved.next_save_ms = platform_runtime.unixTimestampMs() + RETRY_MS;
        if (!saved.told_unsaved) self.setSidebarNotice("Verde couldn't save the waiting messages. Until it can, a crash would lose them.");
        saved.told_unsaved = true;
    }
}

fn write(self: anytype, arena: std.mem.Allocator) !void {
    const saved = &self.chat_controller.waiting_messages;
    if (saved.blocked) return error.UnreadFileInTheWay;
    var entries: std.ArrayList(Entry) = .empty;
    for (saved.unplaced.items) |record| try entries.append(arena, .{ .record = record });
    for (self.chat_controller.acceptance_dispatches.items) |dispatch| {
        if (dispatch.waiting_record) |record| try entries.append(arena, .{ .record = record });
    }
    inline for (.{ &self.project_controller.projects, &self.project_controller.archived_projects }) |projects| for (projects.items) |*project| {
        inline for (.{ &project.threads, &project.archived_threads }) |threads| for (threads.items) |*thread| {
            for (thread.send_state.pending_followups.items) |followup| {
                var record = try waitingRecord(arena, project, thread, followup);
                if (saved.joining) |joining| if (joining.followup_id == followup.id) {
                    record.kind = .joining;
                    record.turn_id = joining.turn_id;
                    record.message_id = joining.message_id;
                };
                try entries.append(arena, .{ .record = record });
            }
        };
    };
    // After the messages, as in the composer they would come back to.
    var composers: std.ArrayList(*const ChatThread) = .empty;
    for (saved.refilled.items) |chat| {
        const found = findThread(self, chat.workspace_id, chat.local_thread_id, .any) orelse continue;
        // Noted twice when it moved to another workspace in between.
        if (std.mem.findScalar(*const ChatThread, composers.items, found.thread) != null) continue;
        try composers.append(arena, found.thread);
        var record: Record = .{ .kind = .composer, .workspace_id = found.project.id, .local_thread_id = found.thread.local_thread_id, .text = "" };
        const sending = if (saved.sending) |sending| sending.thread == found.thread else false;
        if (!sending) {
            record.text = found.thread.currentDraft();
            record.images = try draftImages(arena, found.thread);
        } else if (saved.sending.?.own) |own| {
            record.text = own.text();
            record.images = try imagesOf(arena, own.images.items);
        }
        if (record.text.len > 0 or record.images.len > 0) try entries.append(arena, .{ .record = record });
    }
    for (saved.foreign) |value| try entries.append(arena, .{ .foreign = value });
    if (entries.items.len == 0) {
        if (!saved.on_disk) return;
        try deleteFile(self.allocator, self.storage.pref_path);
        saved.on_disk = false;
        return;
    }
    const bytes = try std.json.Stringify.valueAlloc(arena, entries.items, .{ .emit_null_optional_fields = false });
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (saved.on_disk and saved.hash == hash) return;
    try storage_mod.writeJsonDurably(self.allocator, self.storage.pref_path, FILE_NAME, Raw{ .json = bytes });
    saved.on_disk = true;
    saved.hash = hash;
}

const Raw = struct {
    json: []const u8,

    pub fn jsonStringify(self: Raw, writer: anytype) !void {
        try writer.print("{s}", .{self.json});
    }
};

fn waitingRecord(arena: std.mem.Allocator, project: *const project_state.Project, thread: *const ChatThread, followup: PendingFollowup) !Record {
    return .{
        .kind = .waiting,
        .workspace_id = project.id,
        .local_thread_id = thread.local_thread_id,
        .text = followup.prompt,
        .images = try imagesOf(arena, followup.images.items),
        .unconfirmed = if (followup.state == .unconfirmed) true else null,
    };
}

fn imagesOf(arena: std.mem.Allocator, attachments: []const ChatImageAttachment) ![]const Image {
    const images = try arena.alloc(Image, attachments.len);
    for (attachments, images) |image, *copy| copy.* = .{ .path = image.path, .mime = image.mime, .byte_size = image.byte_size };
    return images;
}

fn draftImages(arena: std.mem.Allocator, thread: *const ChatThread) ![]const Image {
    const images = try arena.alloc(Image, thread.draftImageCount());
    for (images, 0..) |*copy, index| {
        const image = thread.draftImageAt(index).?;
        copy.* = .{ .path = try arena.dupe(u8, image.path), .mime = try arena.dupe(u8, image.mime), .byte_size = image.byte_size };
    }
    return images;
}

/// A message that is not the person's draft takes its place in the composer
/// until it is sent. `own` is that draft; the file keeps it. `sent` ends it.
pub fn setAside(self: anytype, workspace_id: []const u8, thread: *const ChatThread, own: *const chat_controller.ThreadDraftSnapshot) void {
    const saved = &self.chat_controller.waiting_messages;
    saved.sending = .{ .thread = thread, .own = own };
    if (saved.on_disk and (own.text().len > 0 or own.images.items.len > 0)) noteRefilled(self, workspace_id, thread.local_thread_id);
}

/// The composer holds the person's own text again. A start that failed is
/// still in the file; whoever has the message puts it back first.
pub fn sent(self: anytype, started: bool) void {
    const saved = &self.chat_controller.waiting_messages;
    saved.sending = null;
    if (started) self.saveWaitingMessages() else noteBehind(self);
}

/// A start came to nothing; the next `poll` writes what is left of it.
pub fn noteBehind(self: anytype) void {
    const saved = &self.chat_controller.waiting_messages;
    if (!saved.on_disk) return;
    saved.behind = true;
    saved.next_save_ms = 0;
}

/// Called before a message goes to the daemon. While the file is in use it
/// says that this one may have started; the composer still holds its pictures.
pub fn noteStarting(self: anytype, thread: *const ChatThread, dispatch: *chat_controller.AcceptanceDispatch) void {
    const saved = &self.chat_controller.waiting_messages;
    if (!saved.on_disk) return;
    const images = draftImages(dispatch.arena.allocator(), thread) catch return;
    dispatch.waiting_record = .{
        .kind = .starting,
        .workspace_id = dispatch.project_id,
        .local_thread_id = dispatch.local_thread_id,
        .text = dispatch.prompt,
        .images = images,
        // Another computer's daemon cannot be asked after a restart.
        .turn_id = if (dispatch.runtime_id == null) dispatch.turn_id else null,
        .message_id = dispatch.message_id,
    };
    const outer = saved.sending;
    defer saved.sending = outer;
    if (outer == null) saved.sending = .{ .thread = thread, .own = null };
    self.saveWaitingMessages();
}

/// Called before a message is offered to the running turn. The strings stay
/// valid until the daemon has answered and `joining` is null again.
pub fn beginJoin(self: anytype, followup_id: u64, turn_id: []const u8, message_id: []const u8) void {
    self.chat_controller.waiting_messages.joining = .{ .followup_id = followup_id, .turn_id = turn_id, .message_id = message_id };
    self.saveWaitingMessages();
}

/// Another device may close, archive or move a chat, or close its workspace.
/// Called before `next` replaces the chats: what waits in one that is not open
/// there, and a composer that is not saved yet, is kept until the chat is open
/// again. When this fails nothing has changed.
pub fn keepFromReplacedChats(self: anytype, next: anytype) !void {
    const saved = &self.chat_controller.waiting_messages;
    const allocator = self.allocator;
    var kept: std.ArrayList(Record) = .empty;
    defer kept.deinit(allocator);
    var emptied: std.ArrayList(*ChatThread) = .empty;
    defer emptied.deinit(allocator);
    const controller = &self.project_controller;
    inline for (.{ &controller.projects, &controller.archived_projects }, 0..) |projects, closed| for (projects.items) |*project| {
        if (project.projection_borrowed) continue;
        inline for (.{ &project.threads, &project.archived_threads }, 0..) |threads, archived| for (threads.items) |*thread| {
            if (thread.projection_borrowed) continue;
            const place_there = placeIn(next, project.id, thread.local_thread_id);
            if (place_there == .open) continue;
            try appendOwnedRecords(self, &kept, project, thread);
            try emptied.append(allocator, thread);
            const unsaved = closed + archived == 0 and hasUnsavedComposer(thread);
            if (unsaved or (place_there == .missing and isRefilled(saved, thread.local_thread_id))) {
                var record = try ownedComposer(saved.strings(allocator), project, thread);
                if (unsaved) record.unsaved = true;
                try kept.append(allocator, record);
            }
        };
    };
    if (kept.items.len == 0) return;
    try saved.unplaced.appendSlice(allocator, kept.items);
    // An archived chat would take its list along.
    for (emptied.items) |thread| emptyList(allocator, thread);
    for (kept.items) |record| if (record.kind == .composer) saved.forgetRefilled(allocator, record.local_thread_id);
    changedUnplaced(saved);
}

/// The person archived the chat in this window. What waits in it is kept until
/// the chat is open again, and so is a refilled composer nobody has saved:
/// opened from the history, the chat is loaded anew. Without memory for that it
/// stays in the chat's own list, which the file has too and the next refresh
/// takes over.
pub fn keepFromArchivedChat(self: anytype, project: *const project_state.Project, thread: *ChatThread) void {
    const saved = &self.chat_controller.waiting_messages;
    const refilled = isRefilled(saved, thread.local_thread_id);
    if (!refilled and !thread.hasWaitingMessages()) return;
    var kept: std.ArrayList(Record) = .empty;
    defer kept.deinit(self.allocator);
    appendOwnedRecords(self, &kept, project, thread) catch return;
    if (refilled) {
        const composer = ownedComposer(saved.strings(self.allocator), project, thread) catch return;
        kept.append(self.allocator, composer) catch return;
    }
    saved.unplaced.appendSlice(self.allocator, kept.items) catch return;
    emptyList(self.allocator, thread);
    if (refilled) saved.forgetRefilled(self.allocator, thread.local_thread_id);
    changedUnplaced(saved);
}

/// What was typed since the last save. A message on its way is kept by itself.
fn hasUnsavedComposer(thread: *const ChatThread) bool {
    if (thread.draft_mutation_generation == 0 or thread.draft_mutation_ack_revision != 0) return false;
    if (thread.isSendAcceptancePending()) return false;
    return thread.currentDraft().len > 0 or thread.draftImageCount() > 0;
}

fn ownedComposer(arena: std.mem.Allocator, project: *const project_state.Project, thread: *const ChatThread) !Record {
    return ownedRecord(arena, .{
        .kind = .composer,
        .workspace_id = project.id,
        .local_thread_id = thread.local_thread_id,
        .text = thread.currentDraft(),
        .images = try draftImages(arena, thread),
    });
}

fn appendOwnedRecords(self: anytype, records: *std.ArrayList(Record), project: *const project_state.Project, thread: *const ChatThread) !void {
    const arena = self.chat_controller.waiting_messages.strings(self.allocator);
    for (thread.send_state.pending_followups.items) |followup| {
        try records.append(self.allocator, try ownedRecord(arena, try waitingRecord(arena, project, thread, followup)));
    }
}

fn emptyList(allocator: std.mem.Allocator, thread: *ChatThread) void {
    while (thread.send_state.pending_followups.items.len > 0) {
        var followup = chat_controller.takeFollowup(thread, thread.send_state.pending_followups.items[0].id).?;
        followup.deinit(allocator);
    }
}

/// The chat a start belongs to is not here any more. Refused, the message is
/// the person's again; without an answer the daemon is asked about it.
pub fn keepUnansweredStart(self: anytype, dispatch: *const chat_controller.AcceptanceDispatch) void {
    if (dispatch.outcome == .accepted or !dispatch.typed) return;
    const saved = &self.chat_controller.waiting_messages;
    const arena = saved.strings(self.allocator);
    var record: Record = .{
        .kind = .waiting,
        .workspace_id = dispatch.project_id,
        .local_thread_id = dispatch.local_thread_id,
        .text = dispatch.prompt,
    };
    if (dispatch.outcome == .ambiguous) {
        record.kind = .starting;
        record.turn_id = if (dispatch.runtime_id == null) dispatch.turn_id else null;
        record.message_id = dispatch.message_id;
    }
    keep: {
        const first = if (dispatch.submitted_image) |image| imagesOf(arena, &.{image}) catch break :keep else &.{};
        const others = imagesOf(arena, dispatch.submitted_extra_images.items) catch break :keep;
        record.images = std.mem.concat(arena, Image, &.{ first, others }) catch break :keep;
        saved.unplaced.append(self.allocator, ownedRecord(arena, record) catch break :keep) catch break :keep;
        changedUnplaced(saved);
        return;
    }
    log.warn("no memory to keep a message whose chat is gone", .{});
}

/// `poll` writes the file and looks for the chats right away.
fn changedUnplaced(saved: *State) void {
    saved.behind = true;
    saved.next_save_ms = 0;
    saved.next_try_ms = 0;
}

fn ownedRecord(arena: std.mem.Allocator, record: Record) !Record {
    var copy = record;
    copy.workspace_id = try arena.dupe(u8, record.workspace_id);
    copy.local_thread_id = try arena.dupe(u8, record.local_thread_id);
    copy.text = try arena.dupe(u8, record.text);
    if (record.turn_id) |id| copy.turn_id = try arena.dupe(u8, id);
    if (record.message_id) |id| copy.message_id = try arena.dupe(u8, id);
    const images = try arena.dupe(Image, record.images);
    for (images) |*image| {
        image.path = try arena.dupe(u8, image.path);
        image.mime = try arena.dupe(u8, image.mime);
    }
    copy.images = images;
    return copy;
}

fn isRefilled(saved: *const State, local_thread_id: []const u8) bool {
    for (saved.refilled.items) |chat| if (std.mem.eql(u8, chat.local_thread_id, local_thread_id)) return true;
    return false;
}

fn placeIn(next: anytype, workspace_id: []const u8, local_thread_id: []const u8) enum { open, put_away, missing } {
    inline for (.{ &next.projects, &next.archived_projects }, 0..) |projects, closed| for (projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        inline for (.{ &project.threads, &project.archived_threads }, 0..) |threads, archived| for (threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return if (closed + archived == 0) .open else .put_away;
        };
    };
    return .missing;
}

/// Whether the file has all that waits, so a chat can end with its list.
pub fn isUpToDate(self: anytype) bool {
    const saved = &self.chat_controller.waiting_messages;
    return saved.on_disk and !saved.behind;
}

fn deleteFile(allocator: std.mem.Allocator, pref_path: []const u8) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var dir = try std.Io.Dir.openDirAbsolute(threaded.io(), pref_path, .{});
    defer dir.close(threaded.io());
    dir.deleteFile(threaded.io(), FILE_NAME) catch |err| if (err != error.FileNotFound) return err;
}

fn takeLock(self: anytype) !std.Io.File {
    const path = try std.fs.path.join(self.allocator, &.{ self.storage.pref_path, "waiting-messages.lock" });
    defer self.allocator.free(path);
    return std.Io.Dir.createFileAbsolute(std.Io.Threaded.global_single_threaded.io(), path, .{ .lock = .exclusive, .lock_nonblocking = true });
}

/// Reads what the last run left behind and gives it back. While another
/// window has the file, `poll` tries again: that one may just be closing. A
/// folder that cannot lock at all is used as if this were the only window.
pub fn load(self: anytype) void {
    const saved = &self.chat_controller.waiting_messages;
    saved.lock = takeLock(self) catch |err| lock: {
        // Once another window had the lock, no other error means there is none.
        saved.elsewhere = saved.elsewhere or err == error.WouldBlock;
        if (saved.elsewhere) return log.debug("another window has the waiting messages", .{});
        log.warn("the waiting messages cannot be locked ({s}); they are saved without a lock", .{@errorName(err)});
        break :lock null;
    };
    saved.elsewhere = false;
    read(self) catch |err| {
        log.warn("failed to read the waiting messages: {s}", .{@errorName(err)});
        // Unread, it must not be replaced.
        saved.blocked = true;
        return;
    };
    saved.behind = !saved.blocked;
    place(self, Daemon);
}

/// Neither reading nor writing has a size limit, so no list is ever cut.
pub fn read(self: anytype) !void {
    const saved = &self.chat_controller.waiting_messages;
    const arena = saved.strings(self.allocator);
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    var dir = try std.Io.Dir.openDirAbsolute(threaded.io(), self.storage.pref_path, .{});
    defer dir.close(threaded.io());
    const bytes = dir.readFileAlloc(threaded.io(), FILE_NAME, arena, .unlimited) catch |err| {
        if (err == error.FileNotFound) return;
        return moveDamagedFile(self, dir, threaded.io(), err);
    };
    const content = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err|
        return moveDamagedFile(self, dir, threaded.io(), err);
    if (content != .array) return moveDamagedFile(self, dir, threaded.io(), error.NotAList);
    var foreign: std.ArrayList(std.json.Value) = .empty;
    try foreign.ensureTotalCapacity(arena, content.array.items.len);
    try saved.unplaced.ensureUnusedCapacity(self.allocator, content.array.items.len);
    for (content.array.items) |value| {
        if (std.json.parseFromValueLeaky(Record, arena, value, .{ .ignore_unknown_fields = true })) |record| {
            saved.unplaced.appendAssumeCapacity(record);
        } else |_| foreign.appendAssumeCapacity(value);
    }
    saved.foreign = foreign.items;
    saved.on_disk = true;
    saved.hash = std.hash.Wyhash.hash(0, bytes);
}

/// Whoever knows how can still get the text out of it, so nothing is written
/// over it.
fn moveDamagedFile(self: anytype, dir: std.Io.Dir, io: std.Io, reason: anyerror) !void {
    const saved = &self.chat_controller.waiting_messages;
    var name_buf: [64]u8 = undefined;
    var name: []const u8 = std.fmt.bufPrint(&name_buf, "waiting-messages.damaged-{d}.json", .{platform_runtime.unixTimestampMs()}) catch unreachable;
    dir.rename(FILE_NAME, dir, name, io) catch {
        saved.blocked = true;
        name = FILE_NAME;
    };
    log.warn("the waiting messages cannot be read ({s}); the file is {s}", .{ @errorName(reason), name });
    saved.damaged_path = try std.fs.path.join(self.allocator, &.{ self.storage.pref_path, name });
}

/// Keeps the file in step with the drafts and retries what has no place yet.
pub fn poll(self: anytype) void {
    const saved = &self.chat_controller.waiting_messages;
    if (saved.damaged_path) |path| {
        var notice_buf: [1024]u8 = undefined;
        self.setSidebarNotice(std.fmt.bufPrint(&notice_buf, "Verde couldn't read the messages that were waiting. They are kept in {s}", .{path}) catch path);
        self.allocator.free(path);
        saved.damaged_path = null;
    }
    const now_ms = platform_runtime.unixTimestampMs();
    if (saved.elsewhere and now_ms >= saved.next_lock_ms) {
        saved.next_lock_ms = now_ms + RETRY_MS;
        load(self);
    }
    if (saved.unplaced.items.len > 0 and now_ms >= saved.next_try_ms) place(self, Daemon);
    if ((!self.lifecycle.dirty or self.lifecycle.dirty_spooled) and (dropSavedComposers(self) or saved.refilled.items.len > 0)) {
        saved.clearRefilled(self.allocator);
        self.saveWaitingMessages();
    } else if (saved.behind and now_ms >= saved.next_save_ms) self.saveWaitingMessages();
}

/// With the drafts saved, a chat archived here has its composer in its draft.
/// Kept, it would come back after another device has sent it.
fn dropSavedComposers(self: anytype) bool {
    const saved = &self.chat_controller.waiting_messages;
    const before = saved.unplaced.items.len;
    var index = before;
    while (index > 0) {
        index -= 1;
        const record = saved.unplaced.items[index];
        if (record.kind != .composer or record.unsaved != null) continue;
        const found = findThread(self, record.workspace_id, record.local_thread_id, .any) orelse continue;
        if (composerHolds(found.thread, record)) _ = saved.unplaced.orderedRemove(index);
    }
    return saved.unplaced.items.len < before;
}

const Daemon = struct {
    /// Past all events, or a page that has more would call a turn running.
    fn turnFate(self: anytype, turn_id: []const u8) TurnFate {
        const response = daemon_client.requestAllocWithTimeout(self.allocator, self.storage.pref_path, "chat.turn.tail", .{ .turn_id = turn_id, .after_seq = std.math.maxInt(i64), .max_bytes = 4096 }, 2, ASK_TIMEOUT_MS) catch return .no_answer;
        defer self.allocator.free(response);
        return switch (readAnswer(self.allocator, response)) {
            .found => .started,
            .running => .running,
            .not_found => .not_started,
            .unclear => .unknown,
        };
    }

    /// A chat this window does not have may only be closed, or not loaded yet.
    fn chatFate(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) ChatFate {
        if (!self.storage.daemonProjectionEverSynced()) return .unknown;
        const response = daemon_client.requestAllocWithTimeout(self.allocator, self.storage.pref_path, "chat.thread.get", .{ .workspace_id = workspace_id, .local_thread_id = local_thread_id, .message_limit = 1 }, 2, ASK_TIMEOUT_MS) catch return .no_answer;
        defer self.allocator.free(response);
        return switch (readAnswer(self.allocator, response)) {
            .found, .running => .exists,
            .not_found => .gone,
            .unclear => .unknown,
        };
    }
};

fn readAnswer(allocator: std.mem.Allocator, response: []const u8) enum { found, running, not_found, unclear } {
    const Reply = struct { result: ?std.json.Value = null, @"error": ?struct { code: std.json.Value = .null } = null };
    const parsed = std.json.parseFromSlice(Reply, allocator, response, .{ .ignore_unknown_fields = true }) catch return .unclear;
    defer parsed.deinit();
    if (parsed.value.result) |result| {
        const status = if (result == .object) result.object.get("status") orelse .null else .null;
        if (status != .string) return .found;
        for ([_][]const u8{ "completed", "failed", "aborted", "interrupted" }) |over| if (std.mem.eql(u8, status.string, over)) return .found;
        return .running;
    }
    const failure = parsed.value.@"error" orelse return .unclear;
    if (failure.code != .string) return .unclear;
    for ([_][]const u8{ "not_found", "resource_not_found" }) |code| if (std.mem.eql(u8, failure.code.string, code)) return .not_found;
    return .unclear;
}

/// `answers` for one pass: a daemon that did not answer is not asked again.
fn Asking(comptime answers: type) type {
    return struct {
        silent: bool = false,

        fn turn(self: *@This(), app: anytype, turn_id: []const u8) TurnFate {
            if (self.silent) return .no_answer;
            const fate = answers.turnFate(app, turn_id);
            self.silent = fate == .no_answer;
            return fate;
        }

        fn chat(self: *@This(), app: anytype, record: Record) ChatFate {
            if (self.silent) return .no_answer;
            const fate = answers.chatFate(app, record.workspace_id, record.local_thread_id);
            self.silent = fate == .no_answer;
            return fate;
        }
    };
}

/// Puts records into their chats' composers once these are open. A message an
/// agent has is dropped, and so is one whose chat is gone; one the daemon can
/// still settle stays in the file. One that may have arrived gets its card
/// back, which says so and never starts by itself.
pub fn place(self: anytype, comptime answers: type) void {
    const saved = &self.chat_controller.waiting_messages;
    const allocator = self.allocator;
    const before = saved.unplaced.items.len;
    var asking: Asking(answers) = .{};
    var index: usize = 0;
    while (index < saved.unplaced.items.len) {
        const chat = saved.unplaced.items[index];
        const found = findThread(self, chat.workspace_id, chat.local_thread_id, .open) orelse {
            const known = (index > 0 and saved.unplaced.items[index - 1].inChat(chat)) or
                findThread(self, chat.workspace_id, chat.local_thread_id, .any) != null;
            if (known or asking.chat(self, chat) != .gone) {
                index += 1;
                continue;
            }
            log.warn("dropped a waiting message whose chat is gone", .{});
            _ = saved.unplaced.orderedRemove(index);
            continue;
        };
        const thread = found.thread;
        var returned: std.ArrayList(PendingFollowup) = .empty;
        defer returned.deinit(allocator);
        var refilled = false;
        var kept: usize = 0;
        var next = index;
        while (next < saved.unplaced.items.len) {
            const record = saved.unplaced.items[next];
            const settled = settled: {
                if (!record.inChat(chat)) break :settled false;
                if (record.message_id) |message_id| if (transcriptHas(thread, message_id)) break :settled true;
                var unconfirmed = record.unconfirmed orelse false;
                switch (record.kind) {
                    .starting => if (record.turn_id) |turn_id| switch (asking.turn(self, turn_id)) {
                        .started, .running => break :settled true,
                        .unknown, .no_answer => break :settled false,
                        .not_started => {},
                    } else {
                        unconfirmed = true;
                    },
                    // While the turn runs, its transcript may still say it.
                    // Afterwards nobody can be asked for a single message.
                    .joining => {
                        if (thread.isSendPending()) break :settled false;
                        if (record.turn_id) |turn_id| switch (asking.turn(self, turn_id)) {
                            .running, .unknown, .no_answer => break :settled false,
                            .started, .not_started => {},
                        };
                        if (asking.chat(self, record) != .exists) break :settled false;
                        unconfirmed = true;
                    },
                    .composer, .waiting => {},
                }
                // The draft was saved before the crash.
                if (composerHolds(thread, record)) break :settled true;
                // The refilled composer as it was, with what was typed since.
                if (record.kind == .composer and isEarlierDraft(thread, record)) {
                    thread.clearDraft();
                    thread.clearDraftImage(allocator);
                }
                var followup = pendingFollowup(allocator, record) catch break :settled false;
                if (unconfirmed) {
                    followup.state = .unconfirmed;
                    chat_controller.appendFollowup(allocator, thread, &followup) catch {
                        followup.deinit(allocator);
                        break :settled false;
                    };
                    break :settled true;
                }
                returned.append(allocator, followup) catch {
                    followup.deinit(allocator);
                    break :settled false;
                };
                refilled = true;
                break :settled true;
            };
            if (settled) {
                _ = saved.unplaced.orderedRemove(next);
            } else {
                if (next == index) kept = 1;
                next += 1;
            }
        }
        index += kept;
        if (!refilled) continue;
        _ = chat_controller.moveToComposer(allocator, thread, &returned);
        // What the composer cannot hold waits above it.
        for (returned.items) |*followup| {
            chat_controller.appendFollowup(allocator, thread, followup) catch followup.deinit(allocator);
        }
        chat_controller.noteComposerRefilled(self, found.project_index, thread);
    }
    saved.retry_ms = if (asking.silent) @min(saved.retry_ms * 2, RETRY_MAX_MS) else RETRY_MS;
    saved.next_try_ms = platform_runtime.unixTimestampMs() + saved.retry_ms;
    if (saved.unplaced.items.len == before) return;
    self.saveWaitingMessages();
    if (saved.unplaced.items.len == 0 and saved.foreign.len == 0) if (saved.arena) |*arena| {
        arena.deinit();
        saved.arena = null;
    };
}

fn pendingFollowup(allocator: std.mem.Allocator, record: Record) !PendingFollowup {
    var followup: PendingFollowup = .{
        .id = PendingFollowup.nextId(),
        .kind = .queue,
        .prompt = try allocator.dupe(u8, record.text),
    };
    errdefer followup.deinit(allocator);
    try followup.images.ensureTotalCapacity(allocator, record.images.len);
    for (record.images) |image| followup.images.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
    return followup;
}

/// Whether the composer already has this message as whole paragraphs, with
/// its pictures; or, for a composer, the same text with more typed after it.
fn composerHolds(thread: *const ChatThread, record: Record) bool {
    for (record.images) |image| {
        for (0..thread.draftImageCount()) |index| {
            if (std.mem.eql(u8, thread.draftImageAt(index).?.path, image.path)) break;
        } else return false;
    }
    if (record.text.len == 0) return record.images.len > 0;
    const draft = thread.currentDraft();
    if (record.kind == .composer and std.mem.startsWith(u8, draft, record.text)) return true;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, draft, from, record.text)) |start| : (from = start + 1) {
        const end = start + record.text.len;
        if ((start == 0 or std.mem.endsWith(u8, draft[0..start], "\n\n")) and
            (end == draft.len or std.mem.startsWith(u8, draft[end..], "\n\n"))) return true;
    }
    return false;
}

/// Whether the saved draft is this composer before messages came back to it or
/// more was typed, so the record has everything the draft has.
fn isEarlierDraft(thread: *const ChatThread, record: Record) bool {
    for (0..thread.draftImageCount()) |index| {
        for (record.images) |image| {
            if (std.mem.eql(u8, thread.draftImageAt(index).?.path, image.path)) break;
        } else return false;
    }
    const draft = thread.currentDraft();
    return std.mem.startsWith(u8, record.text, draft) or std.mem.endsWith(u8, record.text, draft);
}

/// The daemon writes a turn's first row as it accepts the turn, so this holds
/// even when it lost the running turn in the same power cut.
fn transcriptHas(thread: *const ChatThread, message_id: []const u8) bool {
    for (thread.messages.items) |message| {
        if (std.mem.eql(u8, message.message_id orelse continue, message_id)) return true;
    }
    // A message that joined the turn is there until the turn is over.
    thread.send_state.mutex.lock();
    defer thread.send_state.mutex.unlock();
    for (thread.send_state.pending_events.items) |event| {
        if (std.mem.eql(u8, event.message_id orelse continue, message_id)) return true;
    }
    return false;
}

/// `project_index` counts in the open workspaces or in the closed ones.
const Found = struct { project_index: usize, project: *project_state.Project, thread: *ChatThread };

/// The chat, also when it has moved to another workspace since. `any` finds it
/// archived or in a closed workspace too.
fn findThread(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, comptime where: enum { open, any }) ?Found {
    var elsewhere: ?Found = null;
    const controller = &self.project_controller;
    inline for (.{ &controller.projects, &controller.archived_projects }, 0..) |projects, closed| for (projects.items, 0..) |*project, project_index| {
        inline for (.{ &project.threads, &project.archived_threads }, 0..) |threads, archived| for (threads.items) |*thread| {
            if (where == .open and closed + archived > 0) continue;
            if (!std.mem.eql(u8, thread.local_thread_id, local_thread_id)) continue;
            const found: Found = .{ .project_index = project_index, .project = project, .thread = thread };
            if (std.mem.eql(u8, project.id, workspace_id)) return found;
            elsewhere = found;
        };
    };
    return elsewhere;
}

test "waiting messages: the daemon's answer is read as it is meant" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(.found, readAnswer(allocator,
        \\{"jsonrpc":"2.0","id":2,"result":{"status":"completed"}}
    ));
    try std.testing.expectEqual(.found, readAnswer(allocator,
        \\{"jsonrpc":"2.0","id":2,"result":{"thread":{"title":"Chat"}}}
    ));
    try std.testing.expectEqual(.running, readAnswer(allocator,
        \\{"jsonrpc":"2.0","id":2,"result":{"status":"waiting_approval"}}
    ));
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","id":2,"error":{"code":"not_found","message":"turn not found"}}
        ,
        \\{"jsonrpc":"2.0","id":2,"error":{"code":"resource_not_found","message":"resource not found"}}
    }) |response| try std.testing.expectEqual(.not_found, readAnswer(allocator, response));
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","id":2,"error":{"code":"internal_error","message":"DatabaseBusy"}}
        ,
        "",
    }) |response| try std.testing.expectEqual(.unclear, readAnswer(allocator, response));
}
