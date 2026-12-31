//! "Rewind to here…" review sheet state and its daemon calls.
//!
//! The sheet previews a rewind to before one user message (`chat.rewind.preview`),
//! lets the user tick which files to put back (only files the daemon marks
//! restorable; restorable files this chat clearly owns start ticked), and
//! applies it (`chat.rewind.apply`). An applied rewind leaves a one-line note
//! in the transcript whose Undo calls `chat.rewind.undo` until the next send.
//! It talks only to the daemon client, never to the store or providers.
//! Daemon calls run on a worker thread; `pollRewind` applies results on the
//! UI thread.

const std = @import("std");
const headless = @import("headless");
const loop_wakeup = @import("loop_wakeup");

const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const chat_controller = @import("chat_controller.zig");
const state_sync = @import("sync.zig");
const workspace_layout = @import("workspace_layout.zig");

const protocol = headless.rewind_protocol;
const Mutex = state_sync.Mutex;
const WorkspacePaneId = workspace_layout.WorkspacePaneId;
const log = std.log.scoped(.native_shell);

/// Rewind writes files and forks a provider session; give it longer than an
/// ordinary daemon read.
const REWIND_REQUEST_TIMEOUT_MS: u32 = 180_000;
const MAX_ID_BYTES: usize = 160;

pub const Phase = enum { closed, loading, ready, applying };

/// Sheet controls in Tab order. `file` carries the file index.
pub const Control = enum { earlier, later, file, put_back, conversation_only, cancel, apply };

pub const Focus = struct {
    control: Control = .apply,
    index: usize = 0,

    pub fn eql(a: Focus, b: Focus) bool {
        return a.control == b.control and (a.control != .file or a.index == b.index);
    }
};

const JobKind = enum { preview, apply, undo };

const Job = struct {
    arena_state: std.heap.ArenaAllocator,
    kind: JobKind,
    pref_path: []const u8,
    preview: protocol.PreviewRequest = undefined,
    apply: protocol.ApplyRequest = undefined,
    undo: protocol.UndoRequest = undefined,
    /// Generation of the sheet that started the job; results for an older
    /// generation (the sheet moved on or closed) are dropped.
    generation: u64,
    mutex: Mutex = .{},
    done: bool = false,
    response: ?headless.protocol.ParsedResponse = null,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,

    fn destroy(self: *Job) void {
        if (self.response) |*response| response.deinit();
        var arena = self.arena_state;
        std.heap.page_allocator.destroy(self);
        arena.deinit();
    }
};

pub const State = struct {
    phase: Phase = .closed,
    /// Project shown when the sheet opened; switching away closes it.
    project_index: usize = 0,
    /// Pane the sheet docks over.
    pane_id: WorkspacePaneId = 0,
    workspace_id: [MAX_ID_BYTES]u8 = undefined,
    workspace_id_len: usize = 0,
    local_thread_id: [MAX_ID_BYTES]u8 = undefined,
    local_thread_id_len: usize = 0,
    message_id: [MAX_ID_BYTES]u8 = undefined,
    message_id_len: usize = 0,
    preview: ?std.json.Parsed(protocol.PreviewResult) = null,
    selected: std.ArrayList(bool) = .empty,
    /// "Edit from here": put the rewound message back in the composer.
    put_back: bool = true,
    focus: Focus = .{},
    /// The focus ring shows only after keyboard input.
    keyboard_focus: bool = false,
    /// First file row shown (the list scrolls by whole rows).
    file_scroll: usize = 0,
    error_text: [256]u8 = undefined,
    error_len: usize = 0,
    generation: u64 = 0,
    jobs: std.ArrayList(*Job) = .empty,

    pub fn workspaceId(self: *const State) []const u8 {
        return self.workspace_id[0..self.workspace_id_len];
    }

    pub fn localThreadId(self: *const State) []const u8 {
        return self.local_thread_id[0..self.local_thread_id_len];
    }

    pub fn messageId(self: *const State) []const u8 {
        return self.message_id[0..self.message_id_len];
    }

    pub fn errorText(self: *const State) ?[]const u8 {
        return if (self.error_len == 0) null else self.error_text[0..self.error_len];
    }

    pub fn open(self: *const State) bool {
        return self.phase != .closed;
    }

    pub fn files(self: *const State) []const protocol.PreviewFile {
        const parsed = self.preview orelse return &.{};
        return parsed.value.files;
    }

    pub fn result(self: *const State) ?*const protocol.PreviewResult {
        if (self.preview) |*parsed| return &parsed.value;
        return null;
    }

    pub fn selectedCount(self: *const State) usize {
        var count: usize = 0;
        for (self.selected.items) |value| {
            if (value) count += 1;
        }
        return count;
    }

    fn setError(self: *State, text: []const u8) void {
        const len = @min(text.len, self.error_text.len);
        @memcpy(self.error_text[0..len], text[0..len]);
        self.error_len = len;
    }

    fn clearPreview(self: *State, allocator: std.mem.Allocator) void {
        if (self.preview) |*parsed| parsed.deinit();
        self.preview = null;
        self.selected.clearAndFree(allocator);
        self.file_scroll = 0;
        self.error_len = 0;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.clearPreview(allocator);
        for (self.jobs.items) |job| {
            if (job.thread) |thread| thread.join();
            job.destroy();
        }
        self.jobs.deinit(allocator);
    }
};

fn copyId(buffer: *[MAX_ID_BYTES]u8, len: *usize, value: []const u8) bool {
    if (value.len > buffer.len) return false;
    @memcpy(buffer[0..value.len], value);
    len.* = value.len;
    return true;
}

/// Human user rows ("You") with a durable id are rewind targets.
pub fn isRewindTarget(message: anytype) bool {
    if (message.role != .user) return false;
    if (!std.mem.eql(u8, message.author, "You")) return false;
    const id = message.message_id orelse return false;
    if (@import("delegation_events.zig").isEvent(id)) return false;
    return id.len != 0 and id.len <= MAX_ID_BYTES;
}

/// Why the chat cannot be rewound right now (null: it can).
pub fn rewindBlockedReason(thread: anytype) ?[]const u8 {
    if (daemon_features.current().unavailableReason(.rewind)) |reason| return reason;
    if (thread.provider != .claude) return "Rewind is available for Claude chats for now.";
    if (!thread.committed) return "Send a message first.";
    if (thread.isSendPendingForUi()) return "Stop the running turn before rewinding.";
    return null;
}

const Located = struct { project_index: usize, thread_index: usize };

fn locate(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) ?Located {
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return .{ .project_index = project_index, .thread_index = thread_index };
        }
    }
    return null;
}

/// Opens the sheet for the user message at `message_index` of a chat.
pub fn openRewindForMessage(self: anytype, pane_id: WorkspacePaneId, project_index: usize, thread_index: usize, message_index: usize) void {
    if (project_index >= self.project_controller.projects.items.len) return;
    const project = &self.project_controller.projects.items[project_index];
    if (thread_index >= project.threads.items.len) return;
    const thread = &project.threads.items[thread_index];
    if (rewindBlockedReason(thread)) |reason| {
        self.setSidebarNotice(reason);
        return;
    }
    if (message_index >= thread.messages.items.len) return;
    const message = thread.messages.items[message_index];
    if (!isRewindTarget(message)) return;
    const controller = &self.rewind_controller;
    if (!copyId(&controller.workspace_id, &controller.workspace_id_len, project.id) or
        !copyId(&controller.local_thread_id, &controller.local_thread_id_len, thread.local_thread_id) or
        !copyId(&controller.message_id, &controller.message_id_len, message.message_id.?))
    {
        self.setSidebarNotice("This message cannot be rewound.");
        return;
    }
    controller.pane_id = pane_id;
    controller.project_index = project_index;
    controller.put_back = true;
    controller.focus = .{ .control = .apply };
    controller.keyboard_focus = false;
    startPreview(self);
}

/// Transcript "Rewind" button: the chat is identified by its local id (the
/// hit copied it), the sheet docks over the clicked pane.
pub fn openRewindForThreadMessage(self: anytype, pane_id: ?WorkspacePaneId, local_thread_id: []const u8, message_index: usize) void {
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (!std.mem.eql(u8, thread.local_thread_id, local_thread_id)) continue;
            const pane = pane_id orelse project.workspace_layout.focused_pane_id orelse project.workspace_layout.firstVisiblePaneId() orelse 0;
            openRewindForMessage(self, pane, project_index, thread_index, message_index);
            return;
        }
    }
}

/// Transcript "Undo rewind" on the note row.
pub fn undoRewindForThread(self: anytype, local_thread_id: []const u8, note_message_id: []const u8) void {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            if (!std.mem.eql(u8, thread.local_thread_id, local_thread_id)) continue;
            if (thread.isSendPendingForUi()) {
                self.setSidebarNotice("Stop the running turn before undoing the rewind.");
                return;
            }
            undoRewindFromNote(self, project.id, local_thread_id, note_message_id);
            return;
        }
    }
}

/// Opens the sheet for the focused chat's latest message the user typed
/// (command palette; the sheet's Earlier/Later step from there).
pub fn openRewindForCurrentChat(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) return;
    const project_index = self.project_controller.selected_index;
    const project = &self.project_controller.projects.items[project_index];
    const thread_index = project.selected_thread_index;
    if (thread_index >= project.threads.items.len) return;
    const thread = &project.threads.items[thread_index];
    var index = thread.messages.items.len;
    while (index > 0) {
        index -= 1;
        if (!isRewindTarget(thread.messages.items[index])) continue;
        const pane_id = project.workspace_layout.focused_pane_id orelse project.workspace_layout.firstVisiblePaneId() orelse 0;
        openRewindForMessage(self, pane_id, project_index, thread_index, index);
        return;
    }
    self.setSidebarNotice("No message of yours to rewind to in this chat.");
}

pub fn canRewindCurrentChat(self: anytype) bool {
    if (self.project_controller.projects.items.len == 0) return false;
    const project = &self.project_controller.projects.items[self.project_controller.selected_index];
    if (project.selected_thread_index >= project.threads.items.len) return false;
    return rewindBlockedReason(&project.threads.items[project.selected_thread_index]) == null;
}

/// Moves the target to the previous (`-1`) or next (`+1`) message the user
/// typed and previews again.
pub fn rewindStepTarget(self: anytype, delta: i32) void {
    const controller = &self.rewind_controller;
    if (controller.phase == .closed or controller.phase == .applying) return;
    const located = locate(self, controller.workspaceId(), controller.localThreadId()) orelse return;
    const thread = &self.project_controller.projects.items[located.project_index].threads.items[located.thread_index];
    const current = for (thread.messages.items, 0..) |message, index| {
        if (message.message_id) |id| if (std.mem.eql(u8, id, controller.messageId())) break index;
    } else return;
    var index: isize = @intCast(current);
    while (true) {
        index += delta;
        if (index < 0 or index >= thread.messages.items.len) return;
        const message = thread.messages.items[@intCast(index)];
        if (!isRewindTarget(message)) continue;
        _ = copyId(&controller.message_id, &controller.message_id_len, message.message_id.?);
        startPreview(self);
        return;
    }
}

pub fn rewindHasEarlier(self: anytype) bool {
    return stepAvailable(self, -1);
}

pub fn rewindHasLater(self: anytype) bool {
    return stepAvailable(self, 1);
}

fn stepAvailable(self: anytype, delta: i32) bool {
    const controller = &self.rewind_controller;
    const located = locate(self, controller.workspaceId(), controller.localThreadId()) orelse return false;
    const thread = &self.project_controller.projects.items[located.project_index].threads.items[located.thread_index];
    const current = for (thread.messages.items, 0..) |message, index| {
        if (message.message_id) |id| if (std.mem.eql(u8, id, controller.messageId())) break index;
    } else return false;
    var index: isize = @intCast(current);
    while (true) {
        index += delta;
        if (index < 0 or index >= thread.messages.items.len) return false;
        if (isRewindTarget(thread.messages.items[@intCast(index)])) return true;
    }
}

pub fn cancelRewind(self: anytype) void {
    const controller = &self.rewind_controller;
    if (controller.phase == .applying) return;
    controller.generation +%= 1;
    controller.clearPreview(self.allocator);
    controller.phase = .closed;
    self.markDirty();
}

pub fn toggleRewindFile(self: anytype, index: usize) void {
    const controller = &self.rewind_controller;
    controller.focus = .{ .control = .file, .index = index };
    if (controller.phase != .ready or index >= controller.selected.items.len) return;
    if (!controller.files()[index].selectable) return;
    controller.selected.items[index] = !controller.selected.items[index];
    self.markDirty();
}

pub fn toggleRewindPutBack(self: anytype) void {
    self.rewind_controller.focus = .{ .control = .put_back };
    self.rewind_controller.put_back = !self.rewind_controller.put_back;
    self.markDirty();
}

/// "Conversation only": keep every file as it is.
pub fn rewindConversationOnly(self: anytype) void {
    const controller = &self.rewind_controller;
    controller.focus = .{ .control = .conversation_only };
    for (controller.selected.items) |*value| value.* = false;
    self.markDirty();
}

pub fn rewindConversationAvailable(self: anytype) bool {
    const value = self.rewind_controller.result() orelse return false;
    return value.conversation_mode == .native;
}

/// Apply the previewed rewind with the ticked files.
pub fn applyRewind(self: anytype) void {
    const controller = &self.rewind_controller;
    if (controller.phase != .ready) return;
    const value = controller.result() orelse return;
    const conversation = value.conversation_mode == .native;
    if (!conversation and controller.selectedCount() == 0) {
        controller.setError("Nothing to rewind: tick a file, or use a Claude chat to rewind the conversation.");
        self.markDirty();
        return;
    }
    const job = newJob(self, .apply) catch return failStart(self);
    const arena = job.arena_state.allocator();
    var files: std.ArrayList(protocol.ApplyFile) = .empty;
    for (value.files, controller.selected.items) |file, selected| {
        if (!selected) continue;
        files.append(arena, .{
            .root = arena.dupe(u8, file.root) catch return failJob(self, job),
            .path = arena.dupe(u8, file.path) catch return failJob(self, job),
        }) catch return failJob(self, job);
    }
    job.apply = .{
        .workspace_id = arena.dupe(u8, controller.workspaceId()) catch return failJob(self, job),
        .local_thread_id = arena.dupe(u8, controller.localThreadId()) catch return failJob(self, job),
        .plan_id = arena.dupe(u8, value.plan_id) catch return failJob(self, job),
        .conversation = conversation,
        .files = files.items,
    };
    controller.phase = .applying;
    controller.error_len = 0;
    spawnJob(self, job);
}

/// Undo the rewind whose transcript note row is `note_message_id`.
pub fn undoRewindFromNote(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, note_message_id: []const u8) void {
    const rewind_id = rewindIdFromNote(note_message_id) orelse return;
    const job = newJob(self, .undo) catch return failStart(self);
    const arena = job.arena_state.allocator();
    job.undo = .{
        .workspace_id = arena.dupe(u8, workspace_id) catch return failJob(self, job),
        .local_thread_id = arena.dupe(u8, local_thread_id) catch return failJob(self, job),
        .rewind_id = arena.dupe(u8, rewind_id) catch return failJob(self, job),
    };
    self.setSidebarNotice("Undoing the rewind...");
    spawnJob(self, job);
}

/// The daemon names a rewind's transcript note `<rewind_id>:note`.
pub fn rewindIdFromNote(note_message_id: []const u8) ?[]const u8 {
    const suffix = ":note";
    if (!std.mem.startsWith(u8, note_message_id, "rewind-") or !std.mem.endsWith(u8, note_message_id, suffix)) return null;
    return note_message_id[0 .. note_message_id.len - suffix.len];
}

fn startPreview(self: anytype) void {
    const controller = &self.rewind_controller;
    controller.generation +%= 1;
    controller.clearPreview(self.allocator);
    controller.phase = .loading;
    const job = newJob(self, .preview) catch return failStart(self);
    const arena = job.arena_state.allocator();
    job.preview = .{
        .workspace_id = arena.dupe(u8, controller.workspaceId()) catch return failJob(self, job),
        .local_thread_id = arena.dupe(u8, controller.localThreadId()) catch return failJob(self, job),
        .message_id = arena.dupe(u8, controller.messageId()) catch return failJob(self, job),
    };
    spawnJob(self, job);
    self.markDirty();
}

fn newJob(self: anytype, kind: JobKind) !*Job {
    const job = try std.heap.page_allocator.create(Job);
    job.* = .{
        .arena_state = .init(std.heap.page_allocator),
        .kind = kind,
        .pref_path = "",
        .generation = self.rewind_controller.generation,
    };
    job.pref_path = job.arena_state.allocator().dupe(u8, self.storage.pref_path) catch {
        job.destroy();
        return error.OutOfMemory;
    };
    return job;
}

fn failStart(self: anytype) void {
    if (self.rewind_controller.phase == .loading) self.rewind_controller.phase = .ready;
    self.rewind_controller.setError("Could not start the rewind request.");
    self.markDirty();
}

fn failJob(self: anytype, job: *Job) void {
    job.destroy();
    failStart(self);
}

fn spawnJob(self: anytype, job: *Job) void {
    self.rewind_controller.jobs.append(self.allocator, job) catch {
        failJob(self, job);
        return;
    };
    job.thread = std.Thread.spawn(.{}, jobWorker, .{job}) catch {
        _ = self.rewind_controller.jobs.pop();
        failJob(self, job);
        return;
    };
}

fn jobWorker(job: *Job) void {
    const allocator = std.heap.page_allocator;
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = job.pref_path,
        .timeout_ms = REWIND_REQUEST_TIMEOUT_MS,
    };
    var client = daemon_client.headlessClient(allocator, &transport);
    const response = switch (job.kind) {
        .preview => client.call(protocol.METHOD_PREVIEW, job.preview),
        .apply => client.call(protocol.METHOD_APPLY, job.apply),
        .undo => client.call(protocol.METHOD_UNDO, job.undo),
    };
    job.mutex.lock();
    if (response) |value| {
        job.response = value;
    } else |err| {
        job.failure = err;
    }
    job.done = true;
    job.mutex.unlock();
    loop_wakeup.notify();
}

/// UI thread: apply finished daemon calls.
pub fn pollRewind(self: anytype) void {
    const controller = &self.rewind_controller;
    var index: usize = 0;
    while (index < controller.jobs.items.len) {
        const job = controller.jobs.items[index];
        job.mutex.lock();
        const done = job.done;
        job.mutex.unlock();
        if (!done) {
            index += 1;
            continue;
        }
        _ = controller.jobs.orderedRemove(index);
        if (job.thread) |thread| thread.join();
        job.thread = null;
        defer job.destroy();
        handleJob(self, job);
    }
}

fn remoteError(response: *const headless.protocol.ParsedResponse) ?headless.protocol.Error {
    return response.response.err;
}

/// A daemon that predates rewind answers with the method name as its message;
/// show the update reason instead.
fn remoteErrorText(remote: headless.protocol.Error) []const u8 {
    if (daemon_features.isUnknownMethodCode(remote.code)) return daemon_features.UPDATE_NEEDED_REASON;
    return remote.message;
}

fn handleJob(self: anytype, job: *Job) void {
    const controller = &self.rewind_controller;
    switch (job.kind) {
        .preview => {
            if (job.generation != controller.generation or controller.phase != .loading) return;
            controller.phase = .ready;
            if (job.failure) |err| {
                log.warn("rewind preview failed: {s}", .{@errorName(err)});
                controller.setError("Could not reach the Verde daemon.");
                self.markDirty();
                return;
            }
            const response = &job.response.?;
            if (remoteError(response)) |remote| {
                controller.setError(remoteErrorText(remote));
                self.markDirty();
                return;
            }
            const value = response.response.result orelse {
                controller.setError("The daemon returned no preview.");
                self.markDirty();
                return;
            };
            const parsed = std.json.parseFromValue(protocol.PreviewResult, self.allocator, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
                controller.setError("The daemon returned an unreadable preview.");
                self.markDirty();
                return;
            };
            controller.preview = parsed;
            controller.selected.clearRetainingCapacity();
            for (parsed.value.files) |file| {
                controller.selected.append(self.allocator, file.default_selected and file.selectable) catch break;
            }
            self.markDirty();
        },
        .apply => {
            if (controller.phase == .applying) controller.phase = .ready;
            if (job.failure) |err| {
                log.warn("rewind apply failed: {s}", .{@errorName(err)});
                controller.setError("Could not reach the Verde daemon; nothing was confirmed. Reopen the sheet to check.");
                self.markDirty();
                return;
            }
            const response = &job.response.?;
            if (remoteError(response)) |remote| {
                controller.setError(remoteErrorText(remote));
                self.markDirty();
                return;
            }
            const value = response.response.result orelse return;
            if (!applyResultApplied(value)) {
                // Files only and every ticked file changed since the preview:
                // the daemon recorded nothing, so there is nothing to undo.
                controller.setError("Nothing was rewound: the ticked files changed since the preview. Reopen the sheet to check.");
                self.markDirty();
                return;
            }
            const put_back = controller.put_back and job.apply.conversation;
            applyThreadResult(self, job.apply.workspace_id, job.apply.local_thread_id, value);
            const restored = countArray(value, "restored");
            const skipped = countArray(value, "skipped");
            var notice_buf: [160]u8 = undefined;
            const notice = if (skipped == 0)
                std.fmt.bufPrint(&notice_buf, "Rewound. Restored {d} file{s}. Undo is on the note until your next message.", .{ restored, if (restored == 1) "" else "s" }) catch "Rewound."
            else
                std.fmt.bufPrint(&notice_buf, "Rewound. Restored {d} file{s}; {d} kept as they are (changed since).", .{ restored, if (restored == 1) "" else "s", skipped }) catch "Rewound.";
            controller.generation +%= 1;
            controller.clearPreview(self.allocator);
            controller.phase = .closed;
            if (put_back) {
                if (value.object.get("prompt_text")) |text| if (text == .string) putBackPrompt(self, job.apply.workspace_id, job.apply.local_thread_id, text.string);
            }
            self.setSidebarNotice(notice);
            self.markDirty();
        },
        .undo => {
            if (job.failure) |err| {
                log.warn("rewind undo failed: {s}", .{@errorName(err)});
                self.setSidebarNotice("Could not reach the Verde daemon to undo the rewind.");
                return;
            }
            const response = &job.response.?;
            if (remoteError(response)) |remote| {
                self.setSidebarNotice(remoteErrorText(remote));
                return;
            }
            const value = response.response.result orelse return;
            applyThreadResult(self, job.undo.workspace_id, job.undo.local_thread_id, value);
            const kept = countArray(value, "kept");
            self.setSidebarNotice(if (kept == 0) "Rewind undone." else "Rewind undone; files changed since the rewind were left as they are.");
            self.markDirty();
        },
    }
}

/// Older daemons omit `applied`; their applies always recorded a rewind.
fn applyResultApplied(value: std.json.Value) bool {
    if (value != .object) return true;
    const flag = value.object.get("applied") orelse return true;
    return flag != .bool or flag.bool;
}

fn countArray(value: std.json.Value, field: []const u8) usize {
    if (value != .object) return 0;
    const items = value.object.get(field) orelse return 0;
    return if (items == .array) items.array.items.len else 0;
}

/// Replace the chat's transcript with the daemon's tail (same path as a
/// provider thread sync) and adopt the provider session the daemon chose.
fn applyThreadResult(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, value: std.json.Value) void {
    if (value != .object) return;
    if (value.object.get("store_revision")) |revision_value| {
        if (revision_value == .integer and revision_value.integer >= 0) {
            const revision: u64 = @intCast(revision_value.integer);
            self.provider_sync_store_revision = @max(self.provider_sync_store_revision, revision);
            self.storage.noteStoreRevision(revision);
            _ = self.requestDaemonProjectionForPresentation(revision);
        }
    }
    const thread_value = value.object.get("thread") orelse return;
    if (thread_value != .object) return;
    const located = locate(self, workspace_id, local_thread_id) orelse return;
    const project = &self.project_controller.projects.items[located.project_index];
    const thread = &project.threads.items[located.thread_index];
    if (thread.isSendPending()) return;
    if (thread_value.object.get("messages")) |rows| if (rows == .array) {
        chat_controller.replaceThreadTranscriptFromStoreMessages(self.allocator, thread, rows.array.items) catch {
            self.setSidebarNotice("Rewind applied; waiting for the view to reload.");
        };
        if (thread_value.object.get("message_offset")) |offset_value| {
            if (offset_value == .integer and offset_value.integer >= 0) thread.persisted_message_offset = @intCast(offset_value.integer);
        }
    };
    // The next turn must resume the session the daemon chose (the daemon
    // also enforces this, see turn_rewind.authoritativeProviderThread).
    const provider_thread = thread_value.object.get("provider_thread_id");
    const next: ?[:0]const u8 = if (provider_thread) |id| switch (id) {
        .string => |text| self.allocator.dupeSentinel(u8, text, 0) catch return,
        else => null,
    } else null;
    if (thread.provider_thread_id) |old| self.allocator.free(old);
    thread.provider_thread_id = next;
    thread.transcript_scroll_valid = false;
    project.workspace_layout.resetChatTranscriptScrollForThread(located.thread_index);
    if (self.currentThreadMutable() == thread) self.requestTranscriptScrollToBottom();
}

/// "Edit from here": the rewound message goes back into the composer.
fn putBackPrompt(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, text: []const u8) void {
    const located = locate(self, workspace_id, local_thread_id) orelse return;
    if (self.project_controller.selected_index != located.project_index) return;
    const project = &self.project_controller.projects.items[located.project_index];
    if (project.selected_thread_index != located.thread_index) return;
    if (self.currentDraft().len != 0) return;
    self.setDraft(text);
    self.resetComposerInputWidget();
    self.composer_controller.composer.focused = true;
    self.composer_controller.focused = true;
}

test "rewind note ids name their rewind" {
    try std.testing.expectEqualStrings("rewind-12-ab", rewindIdFromNote("rewind-12-ab:note").?);
    try std.testing.expect(rewindIdFromNote("turn:sync:1:msg:2") == null);
    try std.testing.expect(rewindIdFromNote("rewind-12-ab") == null);
}
