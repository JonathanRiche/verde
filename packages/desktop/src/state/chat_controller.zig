//! Cross-thread send accounting and approval state transitions.

const std = @import("std");
const crew_exchanges = @import("crew_exchanges.zig");
const delegation_events = @import("delegation_events.zig");
const message_senders = @import("message_senders.zig");
const message_reactions = @import("message_reactions.zig");
const message_videos = @import("message_videos.zig");
const skill_uses = @import("skill_uses.zig");
const builtin = @import("builtin");
const headless = @import("headless");
const provider_types = headless.provider_types;
const app_config = @import("../app/config.zig");
const bang_commands = @import("../workspace/bang_commands.zig");
const chat_threads = @import("../chat/threads.zig");
const quiet_markers = @import("../chat/quiet_markers.zig");
const db_types = @import("../db/types.zig");
const notifier = @import("../app/notifier.zig");
const runtime_log = @import("../runtime/log.zig");
const zig_markdown = @import("zig_markdown");
const RuntimeService = @import("../runtime/service.zig");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const session_protocol = @import("headless").session_protocol;
const loop_wakeup = @import("loop_wakeup");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const chat_types = @import("chat_types.zig");
const issue_controller = @import("issue_controller.zig");
const command_controller = @import("command_controller.zig");
const herdr_types = @import("herdr_types.zig");
const project_state = @import("project.zig");
const provider_models = @import("provider_models.zig");
const storage_mod = @import("storage.zig");
const utils = @import("../utils.zig");
const waiting_messages = @import("waiting_messages.zig");

const log = std.log.scoped(.native_shell);
const ChatMessage = chat_types.ChatMessage;
const ChatImageAttachment = chat_types.ChatImageAttachment;
const ChatThread = chat_types.ChatThread;
const BackgroundTask = chat_types.BackgroundTask;
const OpeningExchange = chat_types.OpeningExchange;
const PendingApproval = chat_types.PendingApproval;
const PendingDiffFile = chat_types.PendingDiffFile;
const PendingTimelineEvent = chat_types.PendingTimelineEvent;
const SendResultPayload = chat_types.SendResultPayload;
const SendState = chat_types.SendState;
const SendStatus = chat_types.SendStatus;
const FollowupKind = chat_types.FollowupKind;
const FollowupState = chat_types.FollowupState;
const PendingFollowup = chat_types.PendingFollowup;
const FollowupCard = chat_types.FollowupCard;
const TitleGenerationState = chat_types.TitleGenerationState;
const TitleGenerationRequest = chat_types.TitleGenerationRequest;
const Provider = provider_models.Provider;
const ProviderExecutionTarget = herdr_types.ProviderExecutionTarget;
const Project = project_state.Project;
const SlashCommandStatus = command_controller.SlashCommandStatus;
const PendingSlashCommandDetails = command_controller.PendingSlashCommandDetails;
const freePendingApprovalLocked = utils.freePendingApprovalLocked;
const freePendingDiffFiles = utils.freePendingDiffFiles;
const freePendingDiffFilesLocked = utils.freePendingDiffFilesLocked;
const freePendingTimelineEvents = utils.freePendingTimelineEvents;
const freePendingTimelineEventsLocked = utils.freePendingTimelineEventsLocked;
const cancelLingeringToolCallEvents = utils.cancelLingeringToolCallEvents;
const flushPendingAssistantTextLocked = utils.flushPendingAssistantTextLocked;
const hasPendingToolCallEvent = utils.hasPendingToolCallEvent;
const transientThinkStatus = utils.transientThinkStatus;
const upsertPendingToolCallEvent = utils.upsertPendingToolCallEvent;
const slashCommandFallbackName = command_controller.slashCommandFallbackName;
const pendingTimelineEventsContainAssistant = utils.pendingTimelineEventsContainAssistant;
const BACKGROUND_TASK_POLL_MS: i64 = 1000;
const CODEX_BACKGROUND_TASK_POLL_MS: i64 = 2000;
const CODEX_BACKGROUND_TASK_POLL_MAX_MS: i64 = 60_000;
// Daemon tailing is synchronous IPC. Bounding it to Verde's active frame tier
// preserves every display opportunity while avoiding duplicate RPCs in event bursts.
const DAEMON_CHAT_POLL_INTERVAL_MS: i64 = 16;
/// Streamed-text reveal pacing. Each frame reveals a fraction of the unshown
/// backlog (first-order lag with this time constant) with a floor so the last
/// characters do not trickle; a backlog past the cap shows at once (reconnect
/// catch-up, pasted-size chunks). Completion consumes the whole text at
/// once: the send lifecycle (refresh guards, stop/steer, adoption) keys on
/// the status, so the reveal never holds a completed turn open.
const STREAM_REVEAL_TAU_MS: f32 = 140.0;
const STREAM_REVEAL_MIN_CHARS_PER_MS: f32 = 0.09;
const STREAM_REVEAL_MAX_BACKLOG: usize = 4096;
// Time budget for that synchronous tail: the next poll waits at least
// FACTOR× the last round trip's measured cost, so a slow daemon consumes at
// most ~1/FACTOR of the render thread instead of stalling every frame.
const DAEMON_CHAT_POLL_BUDGET_FACTOR: i64 = 4;
// Backoff ceiling. Matches the ~1Hz "Working - mm:ss" repaint floor so a
// flapping daemon (e.g. 250ms connect timeouts) still gets tailed about once
// a second rather than being abandoned.
const DAEMON_CHAT_POLL_BACKOFF_MAX_MS: i64 = 1000;
// Re-attached turns can carry megabytes of Cursor edit events. Ask the daemon
// for bounded replay pages so one synchronous tail cannot exceed the IPC cap
// or monopolize the render thread.
const DAEMON_CHAT_TAIL_PAGE_BYTES: usize = 1024 * 1024;
// Local tails long-poll: the daemon parks the request until the turn has
// events past `after_seq` or reaches a terminal status, so deltas reach the
// GUI on arrival instead of on the next pull. Well under the 5s client
// request timeout, and it bounds how long a shutdown join can wait.
const DAEMON_CHAT_TAIL_WAIT_MS: u32 = 250;
// Retry spacing after an empty reply that came back well before the wait
// elapsed: that is the daemon's over-cap degradation (it refused to park), so
// re-arming at frame rate would hammer an already saturated daemon.
const DAEMON_CHAT_TAIL_HEARTBEAT_RETRY_MS: i64 = 100;
const REMOTE_CHAT_TAIL_PAGE_BYTES: usize = 256 * 1024;
const MAX_REMOTE_CONTROL_DISPATCHES: usize = 64;
const OPENCODE_LOGO_BYTES = @embedFile("../assets/opencode-logo-dark.png");
const CODEX_LOGO_BYTES = @embedFile("../assets/OpenAI-white-monoblossom.png");
const CLAUDE_LOGO_BYTES = @embedFile("../assets/claude-logo.png");
const CURSOR_LOGO_BYTES = @embedFile("../assets/editor_logos/cursor.png");
const PI_LOGO_BYTES = @embedFile("../assets/pi-logo.png");
const FX_LOGO_BYTES = @embedFile("../assets/fx-logo.png");
const GROK_LOGO_BYTES = @embedFile("../assets/grok-logo.png");
const ANTIGRAVITY_LOGO_BYTES = @embedFile("../assets/antigravity-logo.png");

const ActiveSendRef = struct {
    project_index: usize,
    thread_index: usize,
    send_state: *SendState,
};

const ActiveTitleRef = struct {
    archived_project: bool,
    archived_thread: bool,
    project_index: usize,
    thread_index: usize,
    title_state: *TitleGenerationState,
};

pub const InitialSendSnapshot = struct {
    message_count: usize,
    committed: bool,
    last_activity_at: i64,
    title: ?[:0]u8,

    pub fn init(allocator: std.mem.Allocator, thread: *const ChatThread) !InitialSendSnapshot {
        return .{
            .message_count = thread.messages.items.len,
            .committed = thread.committed,
            .last_activity_at = thread.last_activity_at,
            .title = if (thread.committed) null else try allocator.dupeSentinel(u8, thread.title, 0),
        };
    }

    pub fn deinit(self: *InitialSendSnapshot, allocator: std.mem.Allocator) void {
        if (self.title) |title| allocator.free(title);
        self.title = null;
    }

    pub fn restore(self: *InitialSendSnapshot, state: anytype, thread: *ChatThread) void {
        var popped = false;
        while (thread.messages.items.len > self.message_count) {
            state.releaseMessage(thread.messages.pop().?);
            popped = true;
        }
        if (popped) {
            const generation = if (@hasField(@TypeOf(state.*), "lifecycle"))
                state.lifecycle.dirty_generation +% 1
            else
                0;
            thread.noteLocalMessageTruncation(
                thread.persisted_message_offset + thread.messages.items.len,
                generation,
            );
        }
        if (self.title) |title| {
            state.allocator.free(thread.title);
            thread.title = title;
            self.title = null;
        }
        thread.committed = self.committed;
        thread.last_activity_at = self.last_activity_at;
    }
};

fn harnessProviderForDbProvider(provider: Provider) provider_types.Provider {
    return switch (provider) {
        .opencode => .opencode,
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

fn dbProviderForChatTitleProvider(provider: app_config.ChatTitleProvider) Provider {
    return switch (provider) {
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .opencode => .opencode,
    };
}

fn ensureJsonRpcOk(allocator: std.mem.Allocator, response: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    _ = try jsonRpcResult(parsed.value);
}

pub fn initialSendStartFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RemoteWorkspaceBindingMissing => "The selected repository is not bound on this runtime. Bind it, then send again; your draft and attachments were restored.",
        error.RemoteProviderUnavailable => "The selected provider is unavailable on this runtime. Install or configure it, then send again; your draft and attachments were restored.",
        error.RemoteProviderNotAuthenticated => "The selected provider is not authenticated on this runtime. Sign in there, then send again; your draft and attachments were restored.",
        error.RemoteAttachmentsUnsupported => "The selected runtime does not support image attachments yet. Update its Verde daemon or remove the attachments; your draft was kept.",
        error.RemoteAttachmentTooMany => "This message has more attached images than one turn supports. Remove some and send again; your draft was kept.",
        error.RemoteAttachmentTooLarge => "An attached image exceeds the runtime's attachment size limit. Remove or shrink it; your draft was kept.",
        error.RemoteAttachmentInvalid => "An attached file is not a supported image (PNG, JPEG, WebP, or GIF). Remove it; your draft was kept.",
        error.RemoteAttachmentUnreadable => "An attached image could not be read from disk. Re-attach it, then send again; your draft was kept.",
        error.RemoteAttachmentUploadFailed => "Verde could not upload the attachments to the selected runtime. Check the connection, then try Send again; your draft and attachments were restored.",
        error.RuntimeServiceUnavailable => "The runtime connection service is unavailable, so this message could not be sent. Your draft and attachments were restored.",
        else => "Verde could not start this message. Your draft and attachments are still in the composer; try Send again.",
    };
}

fn ambiguousInitialSendFailureMessage() []const u8 {
    return "Verde could not confirm that the provider request started. Your submitted message is preserved above; copy it before retrying.";
}

fn persistenceContention(err: anyerror) bool {
    return err == error.Busy or err == error.BusyRecovery or err == error.BusySnapshot or err == error.BusyTimeout;
}

fn jsonRpcResult(value: std.json.Value) !std.json.Value {
    if (value != .object) return error.InvalidDaemonResponse;
    if (value.object.get("error")) |_| return error.DaemonRequestFailed;
    return value.object.get("result") orelse return error.InvalidDaemonResponse;
}

fn jsonValueI64(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |int| int,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn jsonValueU64(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |int| if (int >= 0) @intCast(int) else null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

fn replacePageOwned(slot: *?[]u8, value: []const u8) !void {
    if (slot.*) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    const next = try std.heap.page_allocator.dupe(u8, value);
    if (slot.*) |existing| std.heap.page_allocator.free(existing);
    slot.* = next;
}

fn daemonPayloadStringAlloc(payload_json: []const u8, field: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, payload_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = jsonValueString(parsed.value.object.get(field) orelse .null) orelse return null;
    return std.heap.page_allocator.dupe(u8, value) catch null;
}

/// M5-P4 Amendment 1 display-time filter: background bookkeeping rows are now
/// COMMITTED to the transcript (matching the daemon reducer, so adoption's
/// role+body row compare holds) and hidden only at render time. Hides the
/// codex background snapshot marker unconditionally, and background-command
/// system rows whose body maps to a tracked background task (mirroring the
/// rows the pre-M5-P4 reducer used to skip appending).
pub fn shouldHideBackgroundTranscriptRow(thread: *const ChatThread, author: []const u8, body: []const u8) bool {
    if (ChatThread.isCodexBackgroundSnapshotEvent(author)) return true;
    if (!ChatThread.isBackgroundCommandEvent(author)) return false;
    // Read-only membership probe: backgroundTaskForEventBody returns mutable
    // task pointers for its other callers, so cast away const here instead of
    // duplicating its four identity-matching rules.
    return backgroundTaskForEventBody(@constCast(thread), body) != null;
}

pub fn backgroundTaskForEventBody(thread: *ChatThread, body: []const u8) ?*BackgroundTask {
    for (thread.background_tasks.items) |*task| {
        if (task.matchesEventBody(body)) return task;
    }
    return null;
}

pub const BangCommandRequest = struct {
    send_state: *SendState,
    command: []u8,
    cwd: []u8,
    require_confirmation: bool,
};

pub const BangPipeReader = struct {
    send_state: *SendState,
    file: std.Io.File,
    label: []const u8,
};

fn bangPipeReader(context: BangPipeReader) void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    var read_buffer: [16 * 1024]u8 = undefined;
    var reader = context.file.reader(threaded.io(), &read_buffer);
    var first_chunk = true;
    while (true) {
        var chunk_buffer: [4096]u8 = undefined;
        const count = reader.interface.readSliceShort(&chunk_buffer) catch break;
        if (count == 0) break;
        context.send_state.mutex.lock();
        if (context.send_state.partial_text.items.len < 2 * 1024 * 1024) {
            if (first_chunk) {
                context.send_state.partial_text.appendSlice(std.heap.page_allocator, context.label) catch {};
                first_chunk = false;
            }
            context.send_state.partial_text.appendSlice(std.heap.page_allocator, chunk_buffer[0..count]) catch {};
            context.send_state.ui_revision +%= 1;
        }
        context.send_state.mutex.unlock();
        loop_wakeup.notify();
    }
}

pub fn bangCommandWorker(request: *BangCommandRequest) void {
    const page_alloc = std.heap.page_allocator;
    const state = request.send_state;
    defer {
        page_alloc.free(request.command);
        page_alloc.free(request.cwd);
        page_alloc.destroy(request);
        state.worker_done.store(true, .release);
    }

    if (request.require_confirmation) {
        state.mutex.lock();
        while (state.status == .pending and state.approval_decision == null and !state.stop_requested) {
            state.condition.wait(&state.mutex);
        }
        const approved = state.approval_decision == .approve and !state.stop_requested;
        state.approval_decision = null;
        state.mutex.unlock();
        if (!approved) {
            state.mutex.lock();
            state.status = .aborted;
            state.mutex.unlock();
            loop_wakeup.notify();
            return;
        }
    }

    var threaded: std.Io.Threaded = .init(page_alloc, .{});
    defer threaded.deinit();
    const argv = bang_commands.shellArgv(request.command);
    const child_ptr = page_alloc.create(platform_process.OwnedChild) catch {
        state.mutex.lock();
        state.status = .failed;
        state.error_message = std.fmt.allocPrint(page_alloc, "Could not start command.", .{}) catch null;
        state.mutex.unlock();
        loop_wakeup.notify();
        return;
    };
    child_ptr.* = platform_process.spawn(page_alloc, threaded.io(), .{
        .argv = &argv,
        .cwd = .{ .path = request.cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        page_alloc.destroy(child_ptr);
        state.mutex.lock();
        state.status = .failed;
        state.error_message = std.fmt.allocPrint(page_alloc, "Could not start command: {s}", .{@errorName(err)}) catch null;
        state.mutex.unlock();
        loop_wakeup.notify();
        return;
    };

    state.mutex.lock();
    state.active_local_child = child_ptr;
    const stop_before_register = state.stop_requested;
    state.mutex.unlock();
    if (stop_before_register) child_ptr.terminateTree();

    const stdout_thread = std.Thread.spawn(.{}, bangPipeReader, .{BangPipeReader{
        .send_state = state,
        .file = child_ptr.child.stdout.?,
        .label = "stdout:\n",
    }}) catch null;
    const stderr_thread = std.Thread.spawn(.{}, bangPipeReader, .{BangPipeReader{
        .send_state = state,
        .file = child_ptr.child.stderr.?,
        .label = "\nstderr:\n",
    }}) catch null;
    const term = child_ptr.wait(threaded.io()) catch null;
    if (stdout_thread) |worker| worker.join();
    if (stderr_thread) |worker| worker.join();
    child_ptr.child.stdout = null;
    child_ptr.child.stderr = null;

    state.mutex.lock();
    state.active_local_child = null;
    const cancelled = state.stop_requested;
    const duration_ms = @max(unixTimestampMs() - state.started_at_ms, 0);
    const output = state.partial_text.items;
    const exit_code: ?u8 = if (term) |value| switch (value) {
        .exited => |code| code,
        else => null,
    } else null;
    const status: provider_types.ToolCallStatus = if (cancelled)
        .cancelled
    else if (exit_code != null and exit_code.? == 0)
        .completed
    else
        .failed;
    const author = if (status == .completed) "Ran command" else "Command failed";
    var exit_buffer: [16]u8 = undefined;
    const exit_label = if (exit_code) |code|
        std.fmt.bufPrint(&exit_buffer, "{d}", .{code}) catch "unknown"
    else
        "terminated";
    const body = std.fmt.allocPrint(page_alloc, "$ {s}\n\nWorkspace: {s}\nShell: {s}\nExit: {s}\nDuration: {d} ms\nStatus: {s}\n\n{s}", .{
        request.command,
        request.cwd,
        bang_commands.shellName(),
        exit_label,
        duration_ms,
        if (cancelled) "cancelled" else "finished",
        if (output.len > 0) output else "(no output)",
    }) catch null;
    if (body) |owned_body| {
        if (page_alloc.dupe(u8, author)) |owned_author| {
            if (state.pending_events.items.len > 0) {
                const event = &state.pending_events.items[0];
                page_alloc.free(event.author);
                page_alloc.free(event.body);
                event.author = owned_author;
                event.body = owned_body;
                event.tool_call_status = status;
            } else {
                state.pending_events.append(page_alloc, .{
                    .role = .system,
                    .author = owned_author,
                    .body = owned_body,
                    .tool_call_kind = .execute,
                    .tool_call_status = status,
                    .tool_call_title = page_alloc.dupe(u8, request.command) catch null,
                }) catch {
                    page_alloc.free(owned_author);
                    page_alloc.free(owned_body);
                };
            }
        } else |_| {
            page_alloc.free(owned_body);
        }
    }
    state.partial_text.clearRetainingCapacity();
    const empty_thread = page_alloc.dupe(u8, "") catch null;
    const empty_reply = page_alloc.dupe(u8, "") catch null;
    if (empty_thread != null and empty_reply != null) {
        state.result = .{ .provider_thread_id = empty_thread.?, .reply_text = empty_reply.? };
        state.status = if (cancelled) .aborted else .completed;
    } else {
        if (empty_thread) |value| page_alloc.free(value);
        if (empty_reply) |value| page_alloc.free(value);
        state.status = .failed;
    }
    state.ui_revision +%= 1;
    state.mutex.unlock();
    page_alloc.destroy(child_ptr);
    loop_wakeup.notify();
}

fn unixTimestampMs() i64 {
    return platform_runtime.unixTimestampMs();
}

fn monotonicMs() i64 {
    return @intCast(@divTrunc(platform_runtime.monotonicTimestampNs(), std.time.ns_per_ms));
}

/// Notice text naming the provider ("Claude request failed.") with the
/// generic wording as the fallback when the formatted text cannot be built.
fn providerNotice(buf: []u8, provider: Provider, suffix: []const u8, fallback: []const u8) []const u8 {
    const label = chat_threads.providerLabel(provider);
    if (label.len == 0) return fallback;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ label, suffix }) catch fallback;
}

/// Mid-sentence form: `fmt` holds one `{s}` for the provider label
/// ("Waiting for {s} reply...").
fn providerNoticeFmt(buf: []u8, provider: Provider, comptime fmt: []const u8, fallback: []const u8) []const u8 {
    const label = chat_threads.providerLabel(provider);
    if (label.len == 0) return fallback;
    return std.fmt.bufPrint(buf, fmt, .{label}) catch fallback;
}

fn workerCleanupPending(terminal: bool, has_worker: bool, worker_done: bool) bool {
    return terminal and has_worker and !worker_done;
}

pub fn titleGenerationWorker(request: *TitleGenerationRequest) void {
    const page_alloc = std.heap.page_allocator;
    const state = request.state;
    defer {
        page_alloc.free(request.pref_path);
        page_alloc.free(request.project_path);
        page_alloc.free(request.user_text);
        page_alloc.free(request.assistant_text);
        page_alloc.free(request.model_ref);
        if (request.chat_model_ref) |model| page_alloc.free(model);
        page_alloc.free(request.workspace_id);
        page_alloc.free(request.local_thread_id);
        page_alloc.destroy(request);
        loop_wakeup.notify();
        state.worker_done.store(true, .release);
    }

    var transport: daemon_client.HeadlessTransport = .{ .allocator = page_alloc, .pref_path = request.pref_path };
    var client = daemon_client.headlessClient(page_alloc, &transport);
    var parsed = client.callProviderTitleGenerate(headless.Capabilities.phase1(), .{
        .provider = request.provider,
        .model_ref = request.model_ref,
        .fast = request.provider == .codex,
        .access_mode = .supervised,
        .cwd = request.project_path,
        .user_text = request.user_text,
        .assistant_text = request.assistant_text,
        .workspace_id = if (request.workspace_id.len > 0) request.workspace_id else null,
        .local_thread_id = if (request.local_thread_id.len > 0) request.local_thread_id else null,
        .chat_provider = request.chat_provider,
        .chat_model_ref = request.chat_model_ref,
    }) catch |err| {
        finishTitleGenerationFailure(request.state, @errorName(err));
        return;
    };
    defer parsed.deinit();
    const response = client.decodeProviderTitleGenerate(&parsed) catch |err| {
        finishTitleGenerationFailure(request.state, @errorName(err));
        return;
    };
    defer if (response.title) |title| page_alloc.free(title);
    defer if (response.description) |description| page_alloc.free(description);
    defer if (response.error_message) |message| page_alloc.free(message);
    if (response.error_message) |message| {
        finishTitleGenerationFailure(request.state, message);
        return;
    }
    const title_text = response.title orelse {
        finishTitleGenerationFailure(request.state, "The model returned an empty title.");
        return;
    };
    const title = page_alloc.dupeSentinel(u8, title_text, 0) catch |err| {
        finishTitleGenerationFailure(request.state, @errorName(err));
        return;
    };

    request.state.mutex.lock();
    defer request.state.mutex.unlock();
    request.state.result = title;
    request.state.status = .completed;
}

fn finishTitleGenerationFailure(state: *TitleGenerationState, message: []const u8) void {
    const owned_message = std.heap.page_allocator.dupe(u8, message) catch null;
    state.mutex.lock();
    defer state.mutex.unlock();
    state.error_message = owned_message;
    state.status = .failed;
}

const OwnedRemoteTurnTarget = struct {
    workspace_id: []u8,
    local_thread_id: []u8,
    profile_id: []u8,
    runtime_id: []u8,
    repository_id: []u8,
    relative_cwd: ?[]u8,
    turn_id: []u8,
    started_at_ms: i64,

    fn init(
        allocator: std.mem.Allocator,
        workspace_id: []const u8,
        thread: *const ChatThread,
        turn_id: []const u8,
        started_at_ms: i64,
    ) !OwnedRemoteTurnTarget {
        const route = thread.pinnedRuntimeRoute() orelse return error.RemoteRuntimeRouteNotPinned;
        if (std.mem.eql(u8, route.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID)) {
            return error.RemoteRuntimeRouteNotPinned;
        }
        const runtime_id = route.runtime_id orelse return error.RemoteRuntimeRouteNotPinned;
        const owned_workspace_id = try allocator.dupe(u8, workspace_id);
        errdefer allocator.free(owned_workspace_id);
        const owned_local_thread_id = try allocator.dupe(u8, thread.local_thread_id);
        errdefer allocator.free(owned_local_thread_id);
        const owned_profile_id = try allocator.dupe(u8, route.profile_id);
        errdefer allocator.free(owned_profile_id);
        const owned_runtime_id = try allocator.dupe(u8, runtime_id);
        errdefer allocator.free(owned_runtime_id);
        const owned_repository_id = try allocator.dupe(u8, route.repository_id);
        errdefer allocator.free(owned_repository_id);
        const owned_relative_cwd = if (route.relative_cwd) |cwd| try allocator.dupe(u8, cwd) else null;
        errdefer if (owned_relative_cwd) |cwd| allocator.free(cwd);
        const owned_turn_id = try allocator.dupe(u8, turn_id);
        return .{
            .workspace_id = owned_workspace_id,
            .local_thread_id = owned_local_thread_id,
            .profile_id = owned_profile_id,
            .runtime_id = owned_runtime_id,
            .repository_id = owned_repository_id,
            .relative_cwd = owned_relative_cwd,
            .turn_id = owned_turn_id,
            .started_at_ms = started_at_ms,
        };
    }

    fn deinit(self: *OwnedRemoteTurnTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.workspace_id);
        allocator.free(self.local_thread_id);
        allocator.free(self.profile_id);
        allocator.free(self.runtime_id);
        allocator.free(self.repository_id);
        if (self.relative_cwd) |cwd| allocator.free(cwd);
        allocator.free(self.turn_id);
        self.* = undefined;
    }
};

const RemoteTailDispatch = struct {
    target: OwnedRemoteTurnTarget,
    ticket: RuntimeService.RpcTicket,
    after_seq: u64,
    rpc_started_at_ms: i64,

    fn deinit(self: *RemoteTailDispatch, allocator: std.mem.Allocator) void {
        self.target.deinit(allocator);
        self.* = undefined;
    }
};

const RemoteControlAction = union(enum) {
    /// `via_agent`: asked for by an agent, which the other machine then judges.
    cancel: struct { via_agent: bool = false },
    approve: struct {
        call_id: []u8,
        decision: provider_types.ApprovalDecision,
    },
    /// Asks for the real text of a request, to copy it.
    copy: struct { call_id: []u8 },
};

const RemoteControlDispatch = struct {
    target: OwnedRemoteTurnTarget,
    action: RemoteControlAction,
    ticket: ?RuntimeService.RpcTicket = null,

    fn deinit(self: *RemoteControlDispatch, allocator: std.mem.Allocator) void {
        switch (self.action) {
            .cancel => {},
            .approve => |approval| allocator.free(approval.call_id),
            .copy => |copy| allocator.free(copy.call_id),
        }
        self.target.deinit(allocator);
        self.* = undefined;
    }
};

pub const State = struct {
    pending_send_count: usize = 0,
    pending_title_generation_count: usize = 0,
    active_send_refs: std.ArrayListUnmanaged(ActiveSendRef) = .empty,
    active_title_refs: std.ArrayListUnmanaged(ActiveTitleRef) = .empty,
    codex_background_poll: CodexBackgroundPollState = .{},
    daemon_tail_response_buffer: ?[]u8 = null,
    daemon_tail_connection: daemon_client.ReusableRequestConnection = .{},
    /// In-flight chat.turn.start acceptance workers (7.5): the RPC runs off
    /// the event thread; outcomes commit on the main thread in pollSend.
    acceptance_dispatches: std.ArrayListUnmanaged(*AcceptanceDispatch) = .empty,
    waiting_messages: waiting_messages.State = .{},
    mid_task_requests: std.ArrayListUnmanaged(*MidTaskRequest) = .empty,
    /// In-flight chat.turn.tail long-polls, one per tailed daemon turn: each
    /// RPC parks off the render thread and its response commits on the main
    /// thread in pollSend. A slot per turn keeps one parked tail from
    /// starving the other pending threads.
    daemon_tail_slots: std.ArrayListUnmanaged(DaemonTailSlot) = .empty,
    /// Manager-targeted remote RPCs have no controller-owned workers. Every
    /// ticket remains here until the SDL owner drains and validates it.
    remote_tail_dispatches: std.ArrayListUnmanaged(RemoteTailDispatch) = .empty,
    remote_control_dispatches: std.ArrayListUnmanaged(RemoteControlDispatch) = .empty,

    /// Releases chat-controller-owned polling scratch space.
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.daemon_tail_slots.items) |*slot| {
            if (slot.worker) |worker| worker.join();
            slot.args.destroy();
        }
        self.daemon_tail_slots.deinit(std.heap.page_allocator);
        for (self.acceptance_dispatches.items) |dispatch| {
            if (dispatch.worker) |worker| worker.join();
            dispatch.destroy(allocator);
        }
        self.acceptance_dispatches.deinit(std.heap.page_allocator);
        self.waiting_messages.deinit(allocator);
        for (self.mid_task_requests.items) |request| request.destroy();
        self.mid_task_requests.deinit(std.heap.page_allocator);
        for (self.remote_tail_dispatches.items) |*dispatch| dispatch.deinit(allocator);
        self.remote_tail_dispatches.deinit(allocator);
        for (self.remote_control_dispatches.items) |*dispatch| dispatch.deinit(allocator);
        self.remote_control_dispatches.deinit(allocator);
        self.active_send_refs.deinit(allocator);
        self.active_title_refs.deinit(allocator);
        self.daemon_tail_connection.deinit();
        if (self.daemon_tail_response_buffer) |buffer| allocator.free(buffer);
        self.daemon_tail_response_buffer = null;
    }

    /// The turn just dispatched came over the desktop's socket.
    pub fn noteLastSendNotTyped(self: *State) void {
        if (self.acceptance_dispatches.items.len == 0) return;
        self.acceptance_dispatches.items[self.acceptance_dispatches.items.len - 1].typed = false;
    }

    pub fn beginSend(self: *State) void {
        self.pending_send_count += 1;
    }

    pub fn finishSend(self: *State) void {
        if (self.pending_send_count > 0) self.pending_send_count -= 1;
    }

    pub fn hasPending(self: State) bool {
        return self.pending_send_count > 0;
    }

    fn daemonTailResponseBuffer(self: *State, allocator: std.mem.Allocator) ![]u8 {
        if (self.daemon_tail_response_buffer) |buffer| return buffer;
        const buffer = try allocator.alloc(u8, daemon_client.MAX_RESPONSE_BYTES);
        self.daemon_tail_response_buffer = buffer;
        return buffer;
    }
};

const CodexBackgroundPollStatus = enum {
    idle,
    pending,
    completed,
};

const CodexBackgroundPollRequest = struct {
    local_thread_id: []u8,
    provider_thread_id: []u8,
    process_id: []u8,
    pref_path: []u8,
    cwd: []u8,
    terminate: bool = false,

    fn deinit(self: *CodexBackgroundPollRequest) void {
        const allocator = std.heap.page_allocator;
        allocator.free(self.local_thread_id);
        allocator.free(self.provider_thread_id);
        allocator.free(self.process_id);
        allocator.free(self.pref_path);
        allocator.free(self.cwd);
        allocator.destroy(self);
    }
};

const CodexBackgroundPollState = struct {
    mutex: std.Io.Mutex = .init,
    worker: ?std.Thread = null,
    request: ?*CodexBackgroundPollRequest = null,
    status: CodexBackgroundPollStatus = .idle,
    running: ?bool = null,
};

fn codexBackgroundPollWorker(state: *CodexBackgroundPollState, request: *const CodexBackgroundPollRequest) void {
    const allocator = std.heap.page_allocator;
    var running: ?bool = null;
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = request.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    const response = if (request.terminate)
        client.callProviderCodexBackgroundTerminate(headless.Capabilities.phase1(), .{
            .project_path = request.cwd,
            .thread_id = request.provider_thread_id,
            .process_id = request.process_id,
        })
    else
        client.callProviderCodexBackgroundStatus(headless.Capabilities.phase1(), .{
            .project_path = request.cwd,
            .thread_id = request.provider_thread_id,
            .process_id = request.process_id,
        });
    if (response) |parsed_value| {
        var parsed = parsed_value;
        defer parsed.deinit();
        running = if (request.terminate)
            if (client.decodeProviderCodexBackgroundTerminate(&parsed)) |result|
                if (result.terminated) false else null
            else |err| blk: {
                runtime_log.diagnostic("bg-stop codex terminate rejected process={s}: {s}", .{ request.process_id, @errorName(err) });
                break :blk null;
            }
        else if (client.decodeProviderCodexBackgroundStatus(&parsed)) |result|
            result.running
        else |err| blk: {
            runtime_log.diagnostic("bg-poll codex status rejected process={s}: {s}", .{ request.process_id, @errorName(err) });
            break :blk null;
        };
    } else |err| {
        runtime_log.diagnostic("bg-poll codex daemon call failed terminate={} process={s}: {s}", .{ request.terminate, request.process_id, @errorName(err) });
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    state.mutex.lockUncancelable(io);
    state.running = running;
    state.status = .completed;
    state.mutex.unlock(io);
    loop_wakeup.notify();
}

pub fn resolveApprovalLocked(send_state: *SendState, decision: provider_types.ApprovalDecision) bool {
    if (send_state.pending_approval == null) return false;
    send_state.approval_decision = decision;
    send_state.ui_revision +%= 1;
    send_state.condition.broadcast();
    return true;
}

pub fn syncDaemonPendingApprovalLocked(send_state: *SendState, approval_value: std.json.Value) !bool {
    const page_alloc = std.heap.page_allocator;
    if (approval_value == .null) {
        if (send_state.pending_approval == null) return false;
        chat_types.freePendingApproval(page_alloc, &send_state.pending_approval);
        send_state.approval_decision = null;
        return true;
    }
    if (approval_value != .object) return error.InvalidDaemonResponse;

    const call_id = jsonValueString(approval_value.object.get("call_id") orelse .null) orelse "";
    const title = jsonValueString(approval_value.object.get("title") orelse .null) orelse "Approval requested";
    const body = jsonValueString(approval_value.object.get("body") orelse .null) orelse "";
    if (send_state.pending_approval) |current| {
        if (std.mem.eql(u8, current.call_id, call_id) and
            std.mem.eql(u8, current.title, title) and
            std.mem.eql(u8, current.body, body))
        {
            // Keep an existing `rest` offer across `chat.turn.list` polls, and
            // adopt one when a `chat.turn.tail` with `wants_rest: true` arrives.
            if (current.request == null or current.request.?.restOffer() == null) {
                if (chat_types.ApprovalParts.read(approval_value.object.get("request"))) |parts| {
                    if (parts.restOffer() != null) {
                        if (current.request) |old| old.release();
                        send_state.pending_approval.?.request = parts;
                        return true;
                    }
                    parts.release();
                }
            }
            return false;
        }
    }

    const owned_call_id = try page_alloc.dupe(u8, call_id);
    errdefer page_alloc.free(owned_call_id);
    const owned_title = try page_alloc.dupe(u8, title);
    errdefer page_alloc.free(owned_title);
    const owned_body = try page_alloc.dupe(u8, body);
    errdefer page_alloc.free(owned_body);
    chat_types.freePendingApproval(page_alloc, &send_state.pending_approval);
    send_state.pending_approval = .{
        .call_id = owned_call_id,
        .title = owned_title,
        .body = owned_body,
        .request = chat_types.ApprovalParts.read(approval_value.object.get("request")),
    };
    send_state.approval_decision = null;
    return true;
}

fn jsonValueString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

test "approval transitions replace clear and resolve pending state" {
    const allocator = std.testing.allocator;
    var send_state: SendState = .{};
    defer chat_types.freePendingApproval(allocator, &send_state.pending_approval);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"call_id":"call-1","title":"Run command","body":"Allow?"}
    , .{});
    defer parsed.deinit();

    // The production transition uses page-owned payloads.
    try std.testing.expect(try syncDaemonPendingApprovalLocked(&send_state, parsed.value));
    defer chat_types.freePendingApproval(std.heap.page_allocator, &send_state.pending_approval);
    try std.testing.expect(resolveApprovalLocked(&send_state, .approve));
    try std.testing.expectEqual(provider_types.ApprovalDecision.approve, send_state.approval_decision.?);
    // The next one, with the same words, comes at once: the yes isn't for it.
    var next = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"call_id":"call-2","title":"Run command","body":"Allow?"}
    , .{});
    defer next.deinit();
    try std.testing.expect(try syncDaemonPendingApprovalLocked(&send_state, next.value));
    try std.testing.expectEqualStrings("call-2", send_state.pending_approval.?.call_id);
    try std.testing.expect(send_state.approval_decision == null);
    try std.testing.expect(try syncDaemonPendingApprovalLocked(&send_state, .null));
    try std.testing.expect(send_state.pending_approval == null);
    try std.testing.expect(send_state.approval_decision == null);
    try std.testing.expect(!try syncDaemonPendingApprovalLocked(&send_state, .null));

    // The parts are kept as sent, and shared by copies. A form this version
    // doesn't know leaves title and body.
    for ([_]struct { json: []const u8, text: ?[]const u8 }{
        .{ .json =
        \\{"call_id":"2","title":"Claude wants to run a command","body":"make all\nClaude says: Build","request":{"kind":"command","text":"make all","exact":true,"whole":true,"speaker":"Claude","says":"Build","notes":["Runs in the background."],"later":1}}
        , .text = "make all" },
        .{ .json =
        \\{"call_id":"3","title":"Claude wants to fly","body":"up","request":{"kind":"flight","text":"up","exact":true,"whole":true,"speaker":"Claude"}}
        , .text = null },
    }) |case| {
        var sent = try std.json.parseFromSlice(std.json.Value, allocator, case.json, .{});
        defer sent.deinit();
        try std.testing.expect(try syncDaemonPendingApprovalLocked(&send_state, sent.value));
        const copy = try send_state.pending_approval.?.clone(allocator);
        defer copy.deinit(allocator);
        chat_types.freePendingApproval(std.heap.page_allocator, &send_state.pending_approval);
        const text = case.text orelse {
            try std.testing.expect(copy.request == null);
            continue;
        };
        const view = copy.request.?.view();
        try std.testing.expectEqualStrings(text, view.text);
        try std.testing.expectEqualStrings("Build", view.says.?);
        try std.testing.expectEqualStrings("Runs in the background.", view.notes[0]);
        try std.testing.expect(view.card.cut);
    }
}

test "real addressed control seams roll back missing daemon prerequisites" {
    const allocator = std.testing.allocator;
    const FakeState = struct {
        const ApprovalMutation = enum { none, replace, clear };
        allocator: std.mem.Allocator,
        reject_cancel: bool = false,
        reject_approval: bool = false,
        replace_cancel_turn: bool = false,
        claim_cancel: bool = false,
        cancelled_via_agent: ?bool = null,
        allow_execution_target: bool = false,
        reject_interrupt: bool = false,
        replace_interrupt_turn: bool = false,
        claim_interrupt: bool = false,
        approval_mutation: ApprovalMutation = .none,
        thread: ?*ChatThread = null,

        pub fn cancelDaemonChatTurn(self: *@This(), _: []const u8, via_agent: bool) !void {
            self.cancelled_via_agent = via_agent;
            if (self.replace_cancel_turn) {
                const send_state = self.thread.?.send_state;
                send_state.mutex.lock();
                if (send_state.daemon_turn_id) |old| std.heap.page_allocator.free(old);
                send_state.daemon_turn_id = std.heap.page_allocator.dupe(u8, "new-turn") catch null;
                send_state.started_at_ms += 1;
                send_state.stop_requested = true;
                send_state.stop_signal_sent = false;
                send_state.mutex.unlock();
            }
            if (self.claim_cancel) {
                const send_state = self.thread.?.send_state;
                send_state.mutex.lock();
                send_state.stop_signal_sent = true;
                send_state.mutex.unlock();
            }
            if (self.reject_cancel) return error.DaemonRequestFailed;
        }
        pub fn approveDaemonChatTurn(self: *@This(), _: []const u8, _: []const u8, _: provider_types.ApprovalDecision) !void {
            if (self.reject_approval) return error.DaemonRequestFailed;
            if (self.approval_mutation != .none) {
                const send_state = self.thread.?.send_state;
                send_state.mutex.lock();
                chat_types.freePendingApproval(std.heap.page_allocator, &send_state.pending_approval);
                if (self.approval_mutation == .replace) {
                    send_state.pending_approval = .{
                        .call_id = std.heap.page_allocator.dupe(u8, "new-call") catch unreachable,
                        .title = std.heap.page_allocator.dupe(u8, "New approval") catch unreachable,
                        .body = std.heap.page_allocator.dupe(u8, "New request") catch unreachable,
                    };
                }
                send_state.approval_decision = null;
                send_state.mutex.unlock();
            }
        }
        pub fn providerExecutionTargetForProjectThread(self: *@This(), _: usize, _: *const ChatThread, _: usize) ?ProviderExecutionTarget {
            return if (self.allow_execution_target) .{ .local = "/tmp" } else null;
        }
        pub fn interruptThreadViaHarness(self: *@This(), _: ProviderExecutionTarget, _: Provider, _: []const u8, _: ?[]u8) !void {
            const thread = self.thread.?;
            const send_state = thread.send_state;
            if (self.replace_interrupt_turn) {
                send_state.mutex.lock();
                send_state.started_at_ms += 1;
                if (thread.provider_thread_id) |old| self.allocator.free(old);
                thread.provider_thread_id = self.allocator.dupeSentinel(u8, "replacement-provider", 0) catch null;
                send_state.stop_requested = true;
                send_state.stop_signal_sent = false;
                send_state.mutex.unlock();
            }
            if (self.claim_interrupt) {
                send_state.mutex.lock();
                send_state.stop_signal_sent = true;
                send_state.mutex.unlock();
            }
            if (self.reject_interrupt) return error.InterruptRejected;
        }
        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}
    };
    var fake: FakeState = .{ .allocator = allocator };
    var thread = try ChatThread.init(allocator, "Companion");
    defer thread.deinit(allocator);
    fake.thread = &thread;

    // The addressed stop seam must ignore every non-actionable state.
    const no_op_cases = [_]struct {
        status: SendStatus,
        stop_requested: bool,
        stop_signal_sent: bool,
    }{
        .{ .status = .idle, .stop_requested = true, .stop_signal_sent = false },
        .{ .status = .completed, .stop_requested = true, .stop_signal_sent = false },
        .{ .status = .pending, .stop_requested = false, .stop_signal_sent = false },
        .{ .status = .pending, .stop_requested = true, .stop_signal_sent = true },
    };
    for (no_op_cases) |case| {
        thread.send_state.status = case.status;
        thread.send_state.stop_requested = case.stop_requested;
        thread.send_state.stop_signal_sent = case.stop_signal_sent;
        const ui_revision = thread.send_state.ui_revision;
        issuePendingThreadStop(&fake, null, "/tmp", &thread);
        try std.testing.expectEqual(case.status, thread.send_state.status);
        try std.testing.expectEqual(case.stop_requested, thread.send_state.stop_requested);
        try std.testing.expectEqual(case.stop_signal_sent, thread.send_state.stop_signal_sent);
        try std.testing.expectEqual(ui_revision, thread.send_state.ui_revision);
        try std.testing.expect(thread.send_state.control_error_message == null);
    }

    thread.send_state.status = .pending;
    thread.send_state.daemon_owned = true;
    thread.send_state.stop_requested = true;
    thread.send_state.stop_signal_sent = false;

    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(!thread.send_state.stop_requested);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expectEqualStrings(
        "Could not address the running provider turn. Try again.",
        thread.send_state.control_error_message.?,
    );

    thread.send_state.daemon_owned = false;
    thread.send_state.stop_requested = true;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(!thread.send_state.stop_requested);
    try std.testing.expectEqualStrings(
        "Could not address the running provider turn. Try again.",
        thread.send_state.control_error_message.?,
    );
    thread.send_state.daemon_owned = true;

    thread.send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "turn");
    thread.send_state.stop_requested = true;
    fake.reject_cancel = true;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(!thread.send_state.stop_requested);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.control_error_message != null);
    thread.send_state.stop_requested = true;
    fake.reject_cancel = false;
    fake.replace_cancel_turn = true;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expectEqualStrings("new-turn", thread.send_state.daemon_turn_id.?);
    try std.testing.expect(thread.send_state.stop_requested);
    try std.testing.expect(thread.send_state.control_error_message != null);
    fake.replace_cancel_turn = false;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.control_error_message == null);

    thread.send_state.stop_signal_sent = false;
    thread.send_state.stop_requested = true;
    fake.claim_cancel = true;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expect(thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.stop_requested);
    try std.testing.expect(thread.send_state.control_error_message != null);
    fake.claim_cancel = false;

    thread.send_state.stop_signal_sent = false;
    thread.send_state.stop_requested = true;
    fake.replace_cancel_turn = true;
    fake.reject_cancel = true;
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expectEqualStrings("new-turn", thread.send_state.daemon_turn_id.?);
    try std.testing.expect(thread.send_state.stop_requested);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.control_error_message != null);
    fake.replace_cancel_turn = false;
    fake.reject_cancel = false;

    // An agent's stop is passed on as one, until the person wants it too.
    thread.send_state.stop_requested = false;
    thread.send_state.stop_signal_sent = false;
    try std.testing.expect(abortThreadSend(&fake, &thread, true));
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expectEqual(@as(?bool, true), fake.cancelled_via_agent);
    thread.send_state.stop_signal_sent = false;
    try std.testing.expect(abortThreadSend(&fake, &thread, false));
    issuePendingThreadStop(&fake, null, "/tmp", &thread);
    try std.testing.expectEqual(@as(?bool, false), fake.cancelled_via_agent);

    thread.send_state.stop_requested = false;
    thread.send_state.stop_signal_sent = false;
    thread.send_state.pending_approval = .{
        .call_id = try std.heap.page_allocator.dupe(u8, "call"),
        .title = try std.heap.page_allocator.dupe(u8, "Approve"),
        .body = try std.heap.page_allocator.dupe(u8, "Proceed?"),
    };
    // While the chat waits an agent stops nothing, and the request stays.
    try std.testing.expect(!abortThreadSend(&fake, &thread, true));
    try std.testing.expect(!thread.send_state.stop_requested and thread.send_state.approval_decision == null);
    fake.reject_approval = true;
    try std.testing.expectEqual(chat_types.ApprovalAnswer.failed, answerApproval(&fake, &thread, .approve, approvalKeyLocked(&thread).?));
    try std.testing.expect(thread.send_state.pending_approval != null);
    try std.testing.expect(thread.send_state.approval_decision == null);
    try std.testing.expect(thread.send_state.control_error_message != null);
    fake.reject_approval = false;
    fake.approval_mutation = .replace;
    const reviewed = approvalKeyLocked(&thread).?;
    // The answer counted; the request that came meanwhile waits for its own.
    try std.testing.expectEqual(chat_types.ApprovalAnswer.sent, answerApproval(&fake, &thread, .approve, reviewed));
    try std.testing.expectEqualStrings("new-call", thread.send_state.pending_approval.?.call_id);
    try std.testing.expect(thread.send_state.approval_decision == null);
    try std.testing.expect(thread.send_state.control_error_message == null);
    fake.approval_mutation = .clear;
    // A stale Needs you control must not dispatch to the replacement call.
    try std.testing.expectEqual(chat_types.ApprovalAnswer.gone, answerApproval(&fake, &thread, .approve, reviewed));
    try std.testing.expectEqualStrings("new-call", thread.send_state.pending_approval.?.call_id);
    try std.testing.expectEqual(chat_types.ApprovalAnswer.sent, answerApproval(&fake, &thread, .approve, approvalKeyLocked(&thread).?));
    try std.testing.expect(thread.send_state.pending_approval == null);
    try std.testing.expect(thread.send_state.control_error_message == null);
    thread.send_state.pending_approval = .{
        .call_id = try std.heap.page_allocator.dupe(u8, "final-call"),
        .title = try std.heap.page_allocator.dupe(u8, "Final"),
        .body = try std.heap.page_allocator.dupe(u8, "Proceed"),
    };
    fake.approval_mutation = .none;
    try std.testing.expectEqual(chat_types.ApprovalAnswer.sent, answerApproval(&fake, &thread, .approve, approvalKeyLocked(&thread).?));
    try std.testing.expectEqual(provider_types.ApprovalDecision.approve, thread.send_state.approval_decision.?);
    try std.testing.expect(thread.send_state.control_error_message == null);

    thread.send_state.daemon_owned = false;
    thread.send_state.stop_signal_sent = false;
    thread.send_state.stop_requested = true;
    thread.provider_thread_id = try allocator.dupeSentinel(u8, "provider-thread", 0);
    issuePendingThreadStop(&fake, 0, "/tmp", &thread);
    try std.testing.expect(!thread.send_state.stop_requested);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.control_error_message != null);

    thread.send_state.stop_requested = true;
    fake.allow_execution_target = true;
    fake.replace_interrupt_turn = true;
    fake.reject_interrupt = true;
    issuePendingThreadStop(&fake, 0, "/tmp", &thread);
    try std.testing.expectEqualStrings("replacement-provider", thread.provider_thread_id.?);
    try std.testing.expect(thread.send_state.stop_requested);
    try std.testing.expect(!thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.control_error_message != null);
    fake.replace_interrupt_turn = false;
    fake.reject_interrupt = false;

    thread.send_state.stop_requested = true;
    fake.claim_interrupt = true;
    issuePendingThreadStop(&fake, 0, "/tmp", &thread);
    try std.testing.expect(thread.send_state.stop_signal_sent);
    try std.testing.expect(thread.send_state.stop_requested);
    try std.testing.expect(thread.send_state.control_error_message != null);
}

test "answers and stops for a chat on another machine say what became of them" {
    const allocator = std.testing.allocator;
    const Location = struct { project_index: usize, thread_index: usize };
    const FakeState = struct {
        allocator: std.mem.Allocator,
        chat_controller: State = .{},
        runtime_service: void = {},
        notice: []const u8 = "",
        project_controller: struct {
            projects: struct { items: []FakeProject },
        },

        const FakeProject = struct { id: []const u8, threads: struct { items: []ChatThread } };

        pub fn projectThreadIndexByLocalId(_: *const @This(), _: []const u8, _: []const u8) ?Location {
            return .{ .project_index = 0, .thread_index = 0 };
        }
        pub fn cancelDaemonChatTurn(_: *@This(), _: []const u8, _: bool) !void {
            return error.TestUnexpectedLocalStop;
        }
        pub fn providerExecutionTargetForProjectThread(_: *@This(), _: usize, _: *const ChatThread, _: usize) ?ProviderExecutionTarget {
            return null;
        }
        pub fn interruptThreadViaHarness(_: *@This(), _: ProviderExecutionTarget, _: Provider, _: []const u8, _: ?[]u8) !void {
            return error.TestUnexpectedLocalStop;
        }
        pub fn setSidebarNotice(self: *@This(), text: []const u8) void {
            self.notice = text;
        }
        pub fn approveDaemonChatTurn(_: *@This(), _: []const u8, _: []const u8, _: provider_types.ApprovalDecision) !void {
            return error.TestUnexpectedLocalAnswer;
        }
        pub fn threadByLocalId(self: *@This(), _: []const u8, _: []const u8) ?*ChatThread {
            return &self.project_controller.projects.items[0].threads.items[0];
        }

        /// What came of the only answer or stop on its way.
        fn answer(self: *@This(), outcome: RemoteControlOutcome) !void {
            const items = &self.chat_controller.remote_control_dispatches;
            try std.testing.expectEqual(@as(usize, 1), items.items.len);
            _ = applyRemoteControlCompletion(self, &items.items[0], outcome);
            var removed = items.swapRemove(0);
            removed.deinit(self.allocator);
        }
        fn sentAsAgents(self: *@This()) !bool {
            const items = self.chat_controller.remote_control_dispatches.items;
            try std.testing.expectEqual(@as(usize, 1), items.len);
            return items[0].action.cancel.via_agent;
        }
    };
    var threads = [_]ChatThread{try ChatThread.init(allocator, "On B")};
    const thread = &threads[0];
    defer thread.deinit(allocator);
    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = "profile-b",
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));
    try thread.pinRuntimeRoute(allocator, "0123456789abcdef0123456789abcdef");
    var projects = [_]FakeState.FakeProject{.{ .id = "ws", .threads = .{ .items = &threads } }};
    var fake: FakeState = .{ .allocator = allocator, .project_controller = .{ .projects = .{ .items = &projects } } };
    defer fake.chat_controller.deinit(allocator);
    const send_state = thread.send_state;
    send_state.status = .pending;
    send_state.daemon_owned = true;
    send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "turn-b");

    // Refused with nobody else asking, an agent's stop is over.
    try std.testing.expect(abortThreadSend(&fake, thread, true));
    issuePendingThreadStop(&fake, 0, "/tmp", thread);
    try std.testing.expect(try fake.sentAsAgents());
    try fake.answer(.failed);
    try std.testing.expect(!send_state.stop_requested and send_state.control_error_message != null);

    // The person presses Stop while the agent's is on its way.
    try std.testing.expect(abortThreadSend(&fake, thread, true));
    issuePendingThreadStop(&fake, 0, "/tmp", thread);
    try std.testing.expect(abortThreadSend(&fake, thread, false));
    issuePendingThreadStop(&fake, 0, "/tmp", thread);
    try std.testing.expect(try fake.sentAsAgents());
    try fake.answer(.failed);
    try std.testing.expect(send_state.stop_requested and !send_state.stop_signal_sent);
    issuePendingThreadStop(&fake, 0, "/tmp", thread);
    try std.testing.expect(!try fake.sentAsAgents());
    // A failure of their own stop is told, not sent for ever.
    try fake.answer(.failed);
    try std.testing.expect(!send_state.stop_requested and send_state.control_error_message != null);
    try std.testing.expect(abortThreadSend(&fake, thread, false));
    issuePendingThreadStop(&fake, 0, "/tmp", thread);
    try fake.answer(.accepted);
    try std.testing.expect(send_state.stop_signal_sent and send_state.control_error_message == null);

    // An answer names its turn and its request. Any other one answers nothing.
    send_state.pending_approval = .{
        .call_id = try std.heap.page_allocator.dupe(u8, "call"),
        .title = try std.heap.page_allocator.dupe(u8, "Approve"),
        .body = try std.heap.page_allocator.dupe(u8, "Proceed?"),
    };
    defer chat_types.freePendingApproval(std.heap.page_allocator, &send_state.pending_approval);
    for ([_][2][]const u8{ .{ "turn-a", "call" }, .{ "turn-b", "earlier" }, .{ "", "call" }, .{ "turn-b", "" } }) |other|
        try std.testing.expectEqual(chat_types.ApprovalAnswer.gone, answerApprovalById(&fake, "ws", thread.local_thread_id, other[0], other[1], .approve));
    try std.testing.expectEqual(@as(usize, 0), fake.chat_controller.remote_control_dispatches.items.len);
    // The other machine says that it no longer waits there.
    try std.testing.expectEqual(chat_types.ApprovalAnswer.queued, answerApprovalById(&fake, "ws", thread.local_thread_id, "turn-b", "call", .approve));
    try fake.answer(.gone);
    try std.testing.expectEqualStrings(provider_types.APPROVAL_GONE, fake.notice);
    try std.testing.expect(send_state.approval_decision == null);
    try std.testing.expectEqual(chat_types.ApprovalAnswer.queued, answerApprovalById(&fake, "ws", thread.local_thread_id, "turn-b", "call", .deny));
    try fake.answer(.accepted);
    try std.testing.expectEqual(provider_types.ApprovalDecision.deny, send_state.approval_decision.?);
}

test "thread-addressed prompt staging is transactional and alias safe" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "Companion");
    defer thread.deinit(allocator);
    thread.setDraft("prior draft");
    try thread.setDraftImage(allocator, "/tmp/prior.png", "image/png", 7);

    const alias = thread.draft_image.?;
    try stageThreadPrompt(allocator, &thread, "replacement", &.{alias});
    try std.testing.expectEqualStrings("replacement", thread.currentDraft());
    try std.testing.expectEqualStrings("/tmp/prior.png", thread.draft_image.?.path);

    const current_alias = thread.draft_image.?;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, stageThreadPrompt(failing.allocator(), &thread, "lost", &.{current_alias}));
    try std.testing.expectEqualStrings("replacement", thread.currentDraft());
    try std.testing.expectEqualStrings("/tmp/prior.png", thread.draft_image.?.path);

    var second = try ChatImageAttachment.init(allocator, "/tmp/second.png", "image/png", 9);
    defer second.deinit(allocator);
    var fail_after_first = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 4 });
    try std.testing.expectError(error.OutOfMemory, stageThreadPrompt(fail_after_first.allocator(), &thread, "also lost", &.{ current_alias, second }));
    try std.testing.expect(fail_after_first.has_induced_failure);
    try std.testing.expectEqualStrings("replacement", thread.currentDraft());
    try std.testing.expectEqualStrings("/tmp/prior.png", thread.draft_image.?.path);
}

test "prospective prompt preflight rejects before thread staging" {
    const allocator = std.testing.allocator;
    const FakeState = struct {
        allow_target: bool = true,
        allow_images: bool = true,
        daemon_ready: bool = true,
        target_checks: usize = 0,
        daemon_checks: usize = 0,

        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}

        pub fn providerExecutionTargetForProjectThread(
            self: *@This(),
            _: usize,
            _: *const ChatThread,
            image_count: usize,
        ) ?ProviderExecutionTarget {
            self.target_checks += 1;
            if (!self.allow_target or (image_count > 0 and !self.allow_images)) return null;
            return .{ .local = "/tmp" };
        }

        pub fn ensureSessionDaemon(self: *@This()) !void {
            self.daemon_checks += 1;
            if (!self.daemon_ready) return error.DaemonUnavailable;
        }
    };
    var fake: FakeState = .{};
    var prospective = try ChatThread.init(allocator, "Companion");
    defer prospective.deinit(allocator);

    try std.testing.expect(!try preflightThreadPrompt(&fake, 0, &prospective, "  \n", &.{}));
    try std.testing.expectEqual(@as(usize, 0), fake.target_checks);
    try std.testing.expectEqual(@as(usize, 0), fake.daemon_checks);

    prospective.send_state.status = .pending;
    try std.testing.expect(!try preflightThreadPrompt(&fake, 0, &prospective, "send", &.{}));
    prospective.send_state.status = .idle;
    try std.testing.expectEqual(@as(usize, 0), fake.target_checks);

    fake.allow_target = false;
    try std.testing.expect(!try preflightThreadPrompt(&fake, 0, &prospective, "send", &.{}));
    try std.testing.expectEqual(@as(usize, 0), fake.daemon_checks);

    fake.allow_target = true;
    fake.allow_images = false;
    var image = try ChatImageAttachment.init(allocator, "/tmp/image.png", "image/png", 1);
    defer image.deinit(allocator);
    try std.testing.expect(!try preflightThreadPrompt(&fake, 0, &prospective, "send", &.{image}));
    try std.testing.expectEqual(@as(usize, 0), fake.daemon_checks);

    fake.allow_images = true;
    fake.daemon_ready = false;
    try std.testing.expectError(error.DaemonUnavailable, preflightThreadPrompt(&fake, 0, &prospective, "send", &.{image}));
    try std.testing.expectEqual(@as(usize, 1), fake.daemon_checks);

    fake.daemon_ready = true;
    try std.testing.expect(try preflightThreadPrompt(&fake, 0, &prospective, "send", &.{image}));
    try std.testing.expectEqual(@as(usize, 2), fake.daemon_checks);
    try std.testing.expectEqualStrings("", prospective.currentDraft());
    try std.testing.expectEqual(@as(usize, 0), prospective.messages.items.len);
}

test "prospective prompt preflight exercises production project_controller route" {
    const allocator = std.testing.allocator;
    const FakeProject = struct {
        herdr_link: ?[]const u8 = null,
    };
    const FakeState = struct {
        project_controller: struct {
            projects: struct { items: []FakeProject },
        },
        test_remote_route_snapshot: RuntimeService.Snapshot = .{
            .profile_id = "remote-box",
            .label = "Remote",
            .transport = .ssh_tunnel,
            .phase = .ready,
            .failure = null,
            .retry_at_ms = null,
            .local_port = null,
            .tunnel_lifecycle = .stopped,
            .tunnel_pid = null,
            .runtime = .{
                .runtime_id = "0123456789abcdef0123456789abcdef",
                .instance_id = "inst-1",
                .server_version = "1.0.0",
                .protocol_major = 1,
                .protocol_minor = 0,
                .negotiated_headless_protocol_version = 1,
            },
            .identity_pin_required = false,
            .rpc_in_flight = false,
            .last_heartbeat_ms = null,
            .verified_runtime_matches_pin = true,
            .repository_manifest_capable = true,
            .repository_chat_route_capable = true,
            .execution_ready = true,
        },
        daemon_ready: bool = true,
        daemon_checks: usize = 0,
        last_notice: ?[]const u8 = null,

        pub fn setSidebarNotice(self: *@This(), msg: []const u8) void {
            self.last_notice = msg;
        }

        pub fn ensureSessionDaemon(self: *@This()) !void {
            self.daemon_checks += 1;
            if (!self.daemon_ready) return error.DaemonUnavailable;
        }
    };

    var projects = [_]FakeProject{
        .{ .herdr_link = null },
        .{ .herdr_link = "herdr-1" },
    };
    var fake: FakeState = .{
        .project_controller = .{ .projects = .{ .items = &projects } },
    };
    var thread = try ChatThread.init(allocator, "Production preflight");
    defer thread.deinit(allocator);

    // Out-of-bounds project and Herdr-linked project reject before daemon check.
    try std.testing.expect(!try preflightThreadPrompt(&fake, 9, &thread, "hello", &.{}));
    try std.testing.expect(!try preflightThreadPrompt(&fake, 1, &thread, "hello", &.{}));
    try std.testing.expectEqual(@as(usize, 0), fake.daemon_checks);

    // Local route checks the session daemon.
    fake.daemon_ready = false;
    try std.testing.expectError(error.DaemonUnavailable, preflightThreadPrompt(&fake, 0, &thread, "hello", &.{}));
    try std.testing.expectEqual(@as(usize, 1), fake.daemon_checks);

    fake.daemon_ready = true;
    try std.testing.expect(try preflightThreadPrompt(&fake, 0, &thread, "hello", &.{}));
    try std.testing.expectEqual(@as(usize, 2), fake.daemon_checks);

    // Remote route skips the local session daemon when ready and rejects when unready.
    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));
    fake.daemon_ready = false;
    try std.testing.expect(try preflightThreadPrompt(&fake, 0, &thread, "hello", &.{}));
    try std.testing.expectEqual(@as(usize, 2), fake.daemon_checks);

    fake.test_remote_route_snapshot.execution_ready = false;
    try std.testing.expect(!try preflightThreadPrompt(&fake, 0, &thread, "hello", &.{}));
    try std.testing.expectEqual(@as(usize, 2), fake.daemon_checks);
}

test "failed dispatch restores retryable draft; async acceptance arms one addressed turn" {
    // M4-P3 via 7.5: durability is the acceptance receipt, now awaited on a
    // worker. A dispatch failure restores the draft (nothing reached the
    // daemon); a successful dispatch stages exactly one user row, arms one
    // pending send, and clears the visible draft once the worker is running
    // (commitAcceptanceDispatch is covered separately below).
    const allocator = std.testing.allocator;
    const FakeState = struct {
        allocator: std.mem.Allocator,
        project_controller: struct {
            projects: std.ArrayList(Project) = .empty,
            selected_index: usize = 0,
        } = .{},
        handoff_attempts: usize = 0,
        provider_handoffs: usize = 0,
        failure_rows: usize = 0,
        flushes: usize = 0,
        dirty_marks: usize = 0,

        pub fn providerExecutionTargetForProjectThread(_: *@This(), _: usize, _: *const ChatThread, _: usize) ?ProviderExecutionTarget {
            return .{ .local = "/tmp" };
        }

        pub fn ensureSessionDaemon(_: *@This()) !void {}

        pub fn appendMessageToThread(
            self: *@This(),
            thread: *ChatThread,
            role: provider_models.ChatRole,
            author: []const u8,
            body: []const u8,
            _: ?*const ChatImageAttachment,
            _: []const ChatImageAttachment,
        ) !void {
            try thread.messages.append(self.allocator, .{
                .role = role,
                .author = try self.allocator.dupeSentinel(u8, author, 0),
                .body = try self.allocator.dupeSentinel(u8, body, 0),
                .extra_images = try self.allocator.alloc(ChatImageAttachment, 0),
            });
            thread.touch();
        }

        pub fn releaseMessage(self: *@This(), message: ChatMessage) void {
            self.allocator.free(message.author);
            self.allocator.free(message.body);
            self.allocator.free(message.extra_images);
        }

        pub fn dispatchDaemonAcceptance(
            self: *@This(),
            _: usize,
            thread: *ChatThread,
            prompt: []const u8,
            _: ChatExecutionRoute,
            _: *InitialSendSnapshot,
            selected: bool,
        ) !void {
            try std.testing.expectEqualStrings("retryable prompt", prompt);
            self.handoff_attempts += 1;
            if (self.handoff_attempts == 1) return error.DaemonRequestFailed;
            // Mirror production arming: pending send with the acceptance
            // receipt still in flight.
            const send_state = thread.send_state;
            send_state.mutex.lock();
            defer send_state.mutex.unlock();
            send_state.status = .pending;
            send_state.daemon_owned = true;
            send_state.acceptance_pending = true;
            self.provider_handoffs += 1;
            thread.clearDraft();
            self.markDirty();
            if (selected) self.resetComposerInputWidget();
        }

        pub fn appendInitialSendFailure(self: *@This(), _: *ChatThread, _: []const u8) void {
            self.failure_rows += 1;
        }

        pub fn requestTranscriptScrollToBottom(_: *@This()) void {}
        pub fn resetComposerInputWidget(_: *@This()) void {}
        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        pub fn flushDirtyBlocking(self: *@This()) void {
            self.flushes += 1;
        }

        pub fn markDirty(self: *@This()) void {
            self.dirty_marks += 1;
        }
    };

    var state: FakeState = .{ .allocator = allocator };
    var project = try Project.init(allocator, "accept-send", "Accept send", "/tmp/accept-send", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    defer {
        for (state.project_controller.projects.items) |*owned| owned.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }
    const thread = &state.project_controller.projects.items[0].threads.items[0];
    thread.setDraft("retryable prompt");

    try std.testing.expectError(error.DaemonRequestFailed, sendThreadDraft(&state, 0, 0));
    try std.testing.expectEqual(@as(usize, 0), state.provider_handoffs);
    try std.testing.expectEqual(@as(usize, 1), state.handoff_attempts);
    try std.testing.expectEqual(@as(usize, 1), state.failure_rows);
    try std.testing.expectEqual(@as(usize, 1), state.flushes);
    try std.testing.expectEqualStrings("retryable prompt", thread.currentDraft());
    try std.testing.expectEqual(@as(usize, 0), thread.messages.items.len);
    try std.testing.expect(!thread.committed);

    try std.testing.expect(try sendThreadDraft(&state, 0, 0));
    try std.testing.expectEqual(@as(usize, 1), state.provider_handoffs);
    try std.testing.expectEqual(@as(usize, 2), state.handoff_attempts);
    // Async acceptance (7.5): spawning the worker clears the composer without
    // waiting for the receipt, and the pending send blocks a duplicate submit.
    try std.testing.expectEqualStrings("", thread.currentDraft());
    try std.testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    try std.testing.expectEqualStrings("retryable prompt", thread.messages.items[0].body);
    try std.testing.expect(thread.isSendAcceptancePending());
    try std.testing.expect(!try sendThreadDraft(&state, 0, 0));
    try std.testing.expectEqual(@as(usize, 1), state.provider_handoffs);
    thread.send_state.mutex.lock();
    thread.send_state.status = .idle;
    thread.send_state.daemon_owned = false;
    thread.send_state.acceptance_pending = false;
    thread.send_state.mutex.unlock();
}

test "acceptance keeps the optimistic clear, retains message id, and restores rejection" {
    const allocator = std.testing.allocator;
    const FakeState = struct {
        allocator: std.mem.Allocator,
        chat_controller: State = .{},
        project_controller: struct {
            projects: std.ArrayList(Project) = .empty,
            selected_index: usize = 0,
        } = .{},
        failure_rows: usize = 0,
        flushes: usize = 0,
        dirty_marks: usize = 0,
        composer_resets: usize = 0,

        review_at: i64 = 42,

        pub fn sidebarReviewAt(self: *@This(), _: usize, _: usize) i64 {
            return self.review_at;
        }

        pub fn markSidebarReviewed(self: *@This(), _: usize, _: usize, at: i64) void {
            if (at == self.review_at) self.review_at = 0;
        }

        pub fn projectThreadIndexByLocalId(self: *@This(), workspace_id: []const u8, local_thread_id: []const u8) ?ProjectThreadIndex {
            return projectThreadIndexByLocalIdImpl(self, workspace_id, local_thread_id);
        }

        fn projectThreadIndexByLocalIdImpl(self: *@This(), workspace_id: []const u8, local_thread_id: []const u8) ?ProjectThreadIndex {
            for (self.project_controller.projects.items, 0..) |*project, project_index| {
                if (!std.mem.eql(u8, project.id, workspace_id)) continue;
                for (project.threads.items, 0..) |*thread, thread_index| {
                    if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return .{
                        .project_index = project_index,
                        .thread_index = thread_index,
                    };
                }
            }
            return null;
        }

        pub fn releaseMessage(self: *@This(), message: ChatMessage) void {
            self.allocator.free(message.author);
            self.allocator.free(message.body);
            if (message.message_id) |id| self.allocator.free(id);
            self.allocator.free(message.extra_images);
        }

        pub fn appendInitialSendFailure(self: *@This(), _: *ChatThread, _: []const u8) void {
            self.failure_rows += 1;
        }

        pub fn requestTranscriptScrollToBottom(_: *@This()) void {}
        pub fn resetComposerInputWidget(self: *@This()) void {
            self.composer_resets += 1;
        }
        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        pub fn flushDirtyBlocking(self: *@This()) void {
            self.flushes += 1;
        }
        pub fn markDirty(self: *@This()) void {
            self.dirty_marks += 1;
        }
    };

    var state: FakeState = .{ .allocator = allocator };
    var project = try Project.init(allocator, "accept-commit", "Accept commit", "/tmp/accept-commit", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    defer {
        for (state.project_controller.projects.items) |*owned| owned.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }
    const thread = &state.project_controller.projects.items[0].threads.items[0];
    const project_id = state.project_controller.projects.items[0].id;

    const makeDispatch = struct {
        fn call(pid: []const u8, tid: []const u8, prompt: []const u8, outcome: AcceptanceOutcome) !*AcceptanceDispatch {
            const page_alloc = std.heap.page_allocator;
            const dispatch = try page_alloc.create(AcceptanceDispatch);
            dispatch.* = .{
                .arena = std.heap.ArenaAllocator.init(page_alloc),
                .project_id = "",
                .local_thread_id = "",
                .pref_path = "",
                .profile_id = "",
                .repository_id = "",
                .relative_cwd = null,
                .runtime_id = null,
                .turn_id = "",
                .prompt = "",
                .message_id = "",
                .params = undefined,
                .snapshot = .{ .message_count = 0, .committed = false, .last_activity_at = 0, .title = null },
                .outcome = outcome,
            };
            const arena = dispatch.arena.allocator();
            dispatch.project_id = try arena.dupe(u8, pid);
            dispatch.local_thread_id = try arena.dupe(u8, tid);
            dispatch.profile_id = try arena.dupe(u8, chat_types.LOCAL_RUNTIME_PROFILE_ID);
            dispatch.repository_id = try arena.dupe(u8, chat_types.PRIMARY_REPOSITORY_ID);
            dispatch.turn_id = try arena.dupe(u8, "gui:test:turn");
            dispatch.prompt = try arena.dupe(u8, prompt);
            dispatch.message_id = try arena.dupe(u8, "gui-msg:test:turn");
            dispatch.params = .{ .legacy_local = .{
                .turn_id = dispatch.turn_id,
                .workspace_id = dispatch.project_id,
                .local_thread_id = dispatch.local_thread_id,
                .provider = "claude",
                .harness = "cli",
                .project_path = "/tmp/accept-commit",
                .prompt = dispatch.prompt,
                .image_paths = &.{},
                .images = &.{},
                .provider_thread_id = null,
                .thread_title = "",
                .model_ref = null,
                .reasoning_effort = null,
                .opencode_reasoning_variant = null,
                .cursor_model_params_json = null,
                .fast_mode = false,
                .access_mode = "default",
                .message_id = dispatch.message_id,
            } };
            return dispatch;
        }
    }.call;

    const armThread = struct {
        fn call(chat: *State, target: *ChatThread) !void {
            const send_state = target.send_state;
            send_state.mutex.lock();
            defer send_state.mutex.unlock();
            send_state.status = .pending;
            send_state.daemon_owned = true;
            send_state.acceptance_pending = true;
            if (send_state.daemon_turn_id) |old| std.heap.page_allocator.free(old);
            send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "gui:test:turn");
            chat.beginSend();
        }
    }.call;

    // Accepted: the worker-start boundary clears text and image immediately;
    // the later receipt only retains the staged message identity.
    thread.setDraft("submitted prompt");
    try thread.setDraftImage(allocator, "/tmp/submitted.png", "image/png", 17);
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "submitted prompt", 0),
        .extra_images = try allocator.alloc(ChatImageAttachment, 0),
    });
    const accepted = try makeDispatch(project_id, thread.local_thread_id, "submitted prompt", .accepted);
    clearComposerForAcceptance(&state, thread, accepted, true);
    try std.testing.expectEqualStrings("", thread.currentDraft());
    try std.testing.expectEqual(@as(usize, 0), thread.draftImageCount());
    try armThread(&state.chat_controller, thread);
    try std.testing.expect(commitAcceptanceDispatch(&state, accepted));
    accepted.destroy(allocator);
    try std.testing.expectEqual(0, state.review_at);
    try std.testing.expectEqualStrings("", thread.currentDraft());
    try std.testing.expectEqualStrings("gui-msg:test:turn", thread.messages.items[0].message_id.?);
    try std.testing.expectEqual(@as(usize, 1), state.composer_resets);
    try std.testing.expect(!thread.isSendAcceptancePending());
    try std.testing.expect(thread.isSendPending());
    try std.testing.expect(thread.pinnedRuntimeRoute() != null);
    try std.testing.expectEqual(@as(usize, 0), state.failure_rows);

    // Rejected: staged row popped, send disarmed, and the dispatch transfers
    // the submitted text/image back into an otherwise untouched composer.
    thread.send_state.mutex.lock();
    thread.send_state.status = .idle;
    thread.send_state.daemon_owned = false;
    thread.send_state.mutex.unlock();
    state.chat_controller.finishSend();
    state.review_at = 43;
    thread.setDraft("second prompt");
    try thread.setDraftImage(allocator, "/tmp/retry.png", "image/png", 23);
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "second prompt", 0),
        .extra_images = try allocator.alloc(ChatImageAttachment, 0),
    });
    const rejected = try makeDispatch(project_id, thread.local_thread_id, "second prompt", .rejected);
    clearComposerForAcceptance(&state, thread, rejected, true);
    try std.testing.expectEqualStrings("", thread.currentDraft());
    try std.testing.expectEqual(@as(usize, 0), thread.draftImageCount());
    try armThread(&state.chat_controller, thread);
    rejected.snapshot.message_count = 1;
    rejected.snapshot.committed = thread.committed;
    rejected.snapshot.last_activity_at = thread.last_activity_at;
    try std.testing.expect(commitAcceptanceDispatch(&state, rejected));
    rejected.destroy(allocator);
    try std.testing.expectEqual(43, state.review_at);
    try std.testing.expectEqualStrings("second prompt", thread.currentDraft());
    try std.testing.expectEqual(@as(usize, 1), thread.draftImageCount());
    try std.testing.expectEqualStrings("/tmp/retry.png", thread.draft_image.?.path);
    try std.testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    try std.testing.expect(!thread.isSendPending());
    try std.testing.expectEqual(@as(usize, 1), state.failure_rows);
    try std.testing.expectEqual(@as(usize, 1), state.flushes);
    try std.testing.expectEqual(@as(usize, 3), state.dirty_marks);
    try std.testing.expectEqual(@as(usize, 3), state.composer_resets);
    try std.testing.expectEqual(@as(usize, 0), state.chat_controller.pending_send_count);

    // Ambiguous remote acceptance keeps the exact turn armed. Reconnect tail
    // reconciliation can probe it, while pending accounting blocks replay.
    var remote_project = try Project.init(allocator, "ambiguous-remote", "Ambiguous remote", "/tmp/ambiguous-remote", 0);
    state.project_controller.projects.append(allocator, remote_project) catch |err| {
        remote_project.deinit(allocator);
        return err;
    };
    const remote_thread = &state.project_controller.projects.items[1].threads.items[0];
    try std.testing.expectEqual(.updated, try remote_thread.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = "repo-api",
    }));
    try remote_thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "maybe accepted", 0),
        .extra_images = try allocator.alloc(ChatImageAttachment, 0),
    });
    const ambiguous = try makeDispatch(remote_project.id, remote_thread.local_thread_id, "maybe accepted", .ambiguous);
    const ambiguous_arena = ambiguous.arena.allocator();
    ambiguous.profile_id = try ambiguous_arena.dupe(u8, "remote-box");
    ambiguous.repository_id = try ambiguous_arena.dupe(u8, "repo-api");
    ambiguous.runtime_id = try ambiguous_arena.dupe(u8, "0123456789abcdef0123456789abcdef");
    try armThread(&state.chat_controller, remote_thread);
    try std.testing.expect(commitAcceptanceDispatch(&state, ambiguous));
    ambiguous.destroy(allocator);
    try std.testing.expect(remote_thread.isSendPending());
    try std.testing.expect(!remote_thread.isSendAcceptancePending());
    try std.testing.expectEqualStrings("gui:test:turn", remote_thread.send_state.daemon_turn_id.?);
    try std.testing.expectEqual(@as(usize, 1), state.chat_controller.pending_send_count);
    try std.testing.expectEqual(@as(usize, 1), state.failure_rows);
}

test "a binding-missing rejection opens the workspace setup card instead of the failure row" {
    const allocator = std.testing.allocator;
    const FakeState = struct {
        allocator: std.mem.Allocator,
        chat_controller: State = .{},
        project_controller: struct {
            projects: std.ArrayList(Project) = .empty,
            selected_index: usize = 0,
        } = .{},
        failure_rows: usize = 0,
        cards: usize = 0,
        card_profile: []const u8 = "",
        /// Mirrors a runtime that advertises workspace.attach.v1.
        attach_capable: bool = true,

        pub fn projectThreadIndexByLocalId(self: *@This(), workspace_id: []const u8, local_thread_id: []const u8) ?ProjectThreadIndex {
            for (self.project_controller.projects.items, 0..) |*project, project_index| {
                if (!std.mem.eql(u8, project.id, workspace_id)) continue;
                for (project.threads.items, 0..) |*thread, thread_index| {
                    if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return .{
                        .project_index = project_index,
                        .thread_index = thread_index,
                    };
                }
            }
            return null;
        }
        pub fn releaseMessage(self: *@This(), message: ChatMessage) void {
            self.allocator.free(message.author);
            self.allocator.free(message.body);
            self.allocator.free(message.extra_images);
        }
        pub fn openWorkspaceSetupCardForSend(self: *@This(), _: []const u8, _: []const u8, profile_id: []const u8) bool {
            if (!self.attach_capable) return false;
            self.cards += 1;
            self.card_profile = profile_id;
            return true;
        }
        pub fn appendInitialSendFailure(self: *@This(), _: *ChatThread, _: []const u8) void {
            self.failure_rows += 1;
        }
        pub fn requestTranscriptScrollToBottom(_: *@This()) void {}
        pub fn resetComposerInputWidget(_: *@This()) void {}
        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        pub fn flushDirtyBlocking(_: *@This()) void {}
        pub fn markDirty(_: *@This()) void {}
    };

    var state: FakeState = .{ .allocator = allocator };
    var project = try Project.init(allocator, "setup-card", "Setup card", "/tmp/setup-card", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    defer {
        for (state.project_controller.projects.items) |*owned| owned.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }
    const thread = &state.project_controller.projects.items[0].threads.items[0];
    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = "lightning",
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));

    const reject = struct {
        fn call(fake: *FakeState, target: *ChatThread, err: anyerror) !void {
            const dispatch = try std.heap.page_allocator.create(AcceptanceDispatch);
            dispatch.* = .{
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .project_id = "",
                .local_thread_id = "",
                .pref_path = "",
                .profile_id = "lightning",
                .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
                .relative_cwd = null,
                .runtime_id = null,
                .turn_id = "gui:test:setup",
                .prompt = "run there",
                .message_id = "gui-msg:test:setup",
                .params = undefined,
                .snapshot = .{ .message_count = 0, .committed = false, .last_activity_at = 0, .title = null },
                .outcome = .rejected,
                .err = err,
            };
            const arena = dispatch.arena.allocator();
            dispatch.project_id = try arena.dupe(u8, fake.project_controller.projects.items[0].id);
            dispatch.local_thread_id = try arena.dupe(u8, target.local_thread_id);
            clearComposerForAcceptance(fake, target, dispatch, false);
            const send_state = target.send_state;
            send_state.mutex.lock();
            send_state.status = .pending;
            send_state.daemon_owned = true;
            send_state.acceptance_pending = true;
            send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "gui:test:setup");
            send_state.mutex.unlock();
            fake.chat_controller.beginSend();
            try std.testing.expect(commitAcceptanceDispatch(fake, dispatch));
            dispatch.destroy(fake.allocator);
        }
    }.call;

    thread.setDraft("run there");
    try reject(&state, thread, error.RemoteWorkspaceBindingMissing);
    try std.testing.expectEqual(@as(usize, 1), state.cards);
    try std.testing.expectEqualStrings("lightning", state.card_profile);
    try std.testing.expectEqual(@as(usize, 0), state.failure_rows);
    // The draft is kept so the user only has to send again.
    try std.testing.expectEqualStrings("run there", thread.currentDraft());
    try std.testing.expect(!thread.isSendPending());

    // Other rejections, and runtimes that cannot attach, keep the error row.
    try reject(&state, thread, error.DaemonRequestFailed);
    try std.testing.expectEqual(@as(usize, 1), state.cards);
    try std.testing.expectEqual(@as(usize, 1), state.failure_rows);
    state.attach_capable = false;
    try reject(&state, thread, error.RemoteWorkspaceBindingMissing);
    try std.testing.expectEqual(@as(usize, 1), state.cards);
    try std.testing.expectEqual(@as(usize, 2), state.failure_rows);
}

/// Directory a local provider session should run in: the thread's override
/// when the user switched it, otherwise the owning workspace path.
pub fn effectiveThreadCwd(project_path: []const u8, thread: *const ChatThread) []const u8 {
    return if (thread.cwd) |cwd| std.mem.sliceTo(cwd, 0) else project_path;
}

/// Retained terminals belong to the runtime and CWD that emitted them.
/// A pinned Local route can use the local daemon even though it cannot use
/// the legacy send harness. Remote paths must never reach that daemon.
pub fn codexBackgroundTaskCwd(project_path: []const u8, thread: *const ChatThread, task: *const BackgroundTask) ?[]const u8 {
    const route = thread.selectedRuntimeRoute();
    if (!std.mem.eql(u8, route.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID)) return null;
    if (task.cwd) |cwd| {
        if (cwd.len != 0) return cwd;
    }
    if (!std.mem.eql(u8, route.repository_id, chat_types.PRIMARY_REPOSITORY_ID) or route.relative_cwd != null) return null;
    return effectiveThreadCwd(project_path, thread);
}

/// The existing provider harness is local-only. Until the runtime connection
/// manager supplies a verified target, only the exact legacy Local/primary
/// route may reach it; every explicit runtime/repository route fails closed.
pub fn mayUseLegacyLocalExecution(thread: *const ChatThread) bool {
    const route = thread.selectedRuntimeRoute();
    if (!std.mem.eql(u8, route.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID) or
        !std.mem.eql(u8, route.repository_id, chat_types.PRIMARY_REPOSITORY_ID) or
        route.relative_cwd != null)
    {
        return false;
    }
    const pinned = thread.pinnedRuntimeRoute() orelse return true;
    return pinned.runtime_id == null;
}

const RepositoryChatRoute = struct {
    profile_id: []const u8,
    repository_id: []const u8,
    relative_cwd: ?[]const u8,
    runtime_id: ?[]const u8,
};

const ChatExecutionRoute = union(enum) {
    legacy_local,
    repository_local: RepositoryChatRoute,
    remote: RepositoryChatRoute,
};

fn optionalRouteTextEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn remoteSnapshotCanRoute(snapshot: RuntimeService.Snapshot, pinned_runtime_id: ?[]const u8) bool {
    const runtime = snapshot.runtime orelse return false;
    if (!snapshot.execution_ready or !snapshot.verified_runtime_matches_pin or
        !snapshot.repository_manifest_capable or !snapshot.repository_chat_route_capable)
    {
        return false;
    }
    if (pinned_runtime_id) |pinned| {
        return std.mem.eql(u8, pinned, runtime.runtime_id);
    }
    return true;
}

fn runtimeServiceFromState(self: anytype) ?*RuntimeService {
    if (comptime !@hasField(std.meta.Child(@TypeOf(self)), "runtime_service")) return null;
    return self.runtime_service;
}

/// Resolve a chat send without ever turning an unknown/remote selection into
/// local execution. Repository routes deliberately carry only stable IDs;
/// absolute paths remain exclusive to the legacy Local route.
fn resolveChatExecutionRoute(
    self: anytype,
    project_index: usize,
    thread: *const ChatThread,
) ?ChatExecutionRoute {
    if (project_index >= self.project_controller.projects.items.len) return null;
    const project = &self.project_controller.projects.items[project_index];
    if (project.herdr_link != null) {
        self.setSidebarNotice("Local Herdr GUI sends use the Herdr terminal/TUI pane for now.");
        return null;
    }

    const selected = thread.selectedRuntimeRoute();
    const local = std.mem.eql(u8, selected.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID);
    const primary = std.mem.eql(u8, selected.repository_id, chat_types.PRIMARY_REPOSITORY_ID);
    if (local and primary and selected.relative_cwd == null and mayUseLegacyLocalExecution(thread)) {
        return .legacy_local;
    }
    // Attachments no longer gate route resolution: remote routes stage them
    // through chat.attachments.v1 before chat.turn.start, and unsupported
    // combinations reject inside dispatch where the failure is a visible
    // transcript row instead of a silent inert Send.
    if (local) return .{ .repository_local = .{
        .profile_id = selected.profile_id,
        .repository_id = selected.repository_id,
        .relative_cwd = selected.relative_cwd,
        .runtime_id = null,
    } };

    // Fakes inject a routable snapshot the same way they inject
    // `project_controller`; production state always resolves via the service.
    const snapshot: RuntimeService.Snapshot = blk: {
        if (comptime @hasField(std.meta.Child(@TypeOf(self)), "test_remote_route_snapshot"))
            break :blk self.test_remote_route_snapshot;
        const service = runtimeServiceFromState(self) orelse {
            self.setSidebarNotice("The selected remote runtime is unavailable.");
            return null;
        };
        break :blk service.snapshot(selected.profile_id) orelse {
            self.setSidebarNotice("The selected remote runtime is not configured.");
            return null;
        };
    };
    const pinned_runtime_id = if (thread.pinnedRuntimeRoute()) |pinned| pinned.runtime_id else null;
    if (!remoteSnapshotCanRoute(snapshot, pinned_runtime_id)) {
        // The draft is untouched: nothing was dispatched. The composer banner
        // explains the typed state and offers Retry on this same runtime.
        self.setSidebarNotice("The selected remote runtime cannot run this message yet; your draft was kept. Use the banner above the composer to recover.");
        return null;
    }
    return .{ .remote = .{
        .profile_id = selected.profile_id,
        .repository_id = selected.repository_id,
        .relative_cwd = selected.relative_cwd,
        .runtime_id = snapshot.runtime.?.runtime_id,
    } };
}

pub fn providerExecutionTargetForProjectThread(
    self: anytype,
    project_index: usize,
    thread: *const ChatThread,
    image_count: usize,
) ?ProviderExecutionTarget {
    if (project_index >= self.project_controller.projects.items.len) return null;
    const project = &self.project_controller.projects.items[project_index];
    _ = image_count;
    if (project.herdr_link != null) {
        self.setSidebarNotice("Local Herdr GUI sends use the Herdr terminal/TUI pane for now.");
        return null;
    }
    if (!mayUseLegacyLocalExecution(thread)) {
        self.setSidebarNotice("Connect the thread's selected runtime before sending.");
        return null;
    }
    return .{ .local = effectiveThreadCwd(project.path, thread) };
}

/// Provider slash commands run against the local session daemon. Any thread on
/// the Local profile (including pinned local runtime routes such as companions)
/// may run them locally, while remote-profile threads fail closed.
pub fn localSlashCommandExecutionTargetForProjectThread(
    self: anytype,
    project_index: usize,
    thread: *const ChatThread,
) ?ProviderExecutionTarget {
    if (project_index >= self.project_controller.projects.items.len) return null;
    const project = &self.project_controller.projects.items[project_index];
    if (project.herdr_link != null) {
        self.setSidebarNotice("Local Herdr GUI sends use the Herdr terminal/TUI pane for now.");
        return null;
    }
    const route = thread.selectedRuntimeRoute();
    if (!std.mem.eql(u8, route.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID)) {
        self.setSidebarNotice("Connect the thread's selected runtime before sending.");
        return null;
    }
    return .{ .local = effectiveThreadCwd(project.path, thread) };
}

test "local slash command execution allows pinned local threads and rejects remote profiles" {
    const allocator = std.testing.allocator;
    const FakeProject = struct {
        path: []const u8,
        herdr_link: ?[]const u8 = null,
    };
    const FakeState = struct {
        project_controller: struct {
            projects: struct { items: []const FakeProject },
        },
        notice: ?[]const u8 = null,

        fn setSidebarNotice(self: *@This(), msg: []const u8) void {
            self.notice = msg;
        }
    };

    const projects = [_]FakeProject{.{ .path = "/tmp/companions" }};
    var state: FakeState = .{ .project_controller = .{ .projects = .{ .items = projects[0..] } } };

    var local_pinned = try ChatThread.init(allocator, "Juniper");
    defer local_pinned.deinit(allocator);
    try std.testing.expectEqual(.unchanged, try local_pinned.selectRuntimeRoute(allocator, .{
        .profile_id = chat_types.LOCAL_RUNTIME_PROFILE_ID,
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));
    try local_pinned.pinRuntimeRoute(allocator, "6735b118063e752fc6ed2e24ecce3487");
    try std.testing.expect(!mayUseLegacyLocalExecution(&local_pinned));

    const target = localSlashCommandExecutionTargetForProjectThread(&state, 0, &local_pinned);
    try std.testing.expect(target != null);
    try std.testing.expectEqualStrings("/tmp/companions", target.?.cwd());
    try std.testing.expect(state.notice == null);

    var remote_thread = try ChatThread.init(allocator, "Remote");
    defer remote_thread.deinit(allocator);
    try std.testing.expectEqual(.updated, try remote_thread.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));
    try std.testing.expect(localSlashCommandExecutionTargetForProjectThread(&state, 0, &remote_thread) == null);
    try std.testing.expectEqualStrings("Connect the thread's selected runtime before sending.", state.notice.?);
}

test "explicit or unknown runtime routes never fall through to local execution" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "Route guard");
    defer thread.deinit(allocator);
    try std.testing.expect(mayUseLegacyLocalExecution(&thread));

    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = "primary",
    }));
    try std.testing.expect(!mayUseLegacyLocalExecution(&thread));

    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = chat_types.LOCAL_RUNTIME_PROFILE_ID,
        .repository_id = "secondary-repository",
    }));
    try std.testing.expect(!mayUseLegacyLocalExecution(&thread));

    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = chat_types.LOCAL_RUNTIME_PROFILE_ID,
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
        .relative_cwd = "services/api",
    }));
    try std.testing.expect(!mayUseLegacyLocalExecution(&thread));

    try std.testing.expectEqual(.updated, try thread.selectRuntimeRoute(allocator, .{
        .profile_id = chat_types.LOCAL_RUNTIME_PROFILE_ID,
        .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
    }));
    try thread.pinRuntimeRoute(allocator, "0123456789abcdef0123456789abcdef");
    try std.testing.expect(!mayUseLegacyLocalExecution(&thread));
}

pub fn handleBangCommandSubmission(self: anytype) bool {
    const draft = self.currentDraft();
    switch (bang_commands.classifySubmission(draft)) {
        .message => |message| {
            if (message.ptr == draft.ptr) return false;
            self.setDraft(message);
            self.syncPaletteComposerFromDraft();
            return false;
        },
        .command => |command| self.beginBangCommand(command) catch |err| {
            log.err("failed to begin bang command: {s}", .{@errorName(err)});
            self.setSidebarNotice("Could not start the workspace command.");
            return true;
        },
    }
    return true;
}

pub fn beginBangCommand(self: anytype, command: []const u8) !void {
    const thread = self.currentThreadMutable();
    if (thread.draftImageCount() > 0) {
        self.setSidebarNotice("Remove image attachments before running a bang command.");
        return;
    }
    if (thread.isSendPending()) {
        self.setSidebarNotice("This chat already has a running command or provider request.");
        return;
    }
    const execution_target = self.providerExecutionTargetForProjectThread(
        self.project_controller.selected_index,
        thread,
        0,
    ) orelse return;

    if (!thread.committed) try thread.commitFromPrompt(self.allocator, command);
    const submitted = try std.fmt.allocPrint(self.allocator, "!{s}", .{command});
    defer self.allocator.free(submitted);
    try self.appendMessageToThread(thread, .user, "You", submitted, null, &.{});

    const page_alloc = std.heap.page_allocator;
    const destructive = bang_commands.looksDestructive(command);
    const require_confirmation = destructive or thread.access_mode == .supervised;
    const state = thread.send_state;
    state.mutex.lock();
    defer state.mutex.unlock();
    state.status = .pending;
    state.started_at_ms = unixTimestampMs();
    state.result = null;
    state.error_message = null;
    state.provider = null;
    state.local_command = true;
    state.local_command_text = try page_alloc.dupe(u8, command);
    const command_cwd = execution_target.cwd();
    state.local_command_cwd = try page_alloc.dupe(u8, command_cwd);
    state.local_command_shell = try page_alloc.dupe(u8, bang_commands.shellName());
    state.partial_text.clearRetainingCapacity();
    freePendingTimelineEventsLocked(page_alloc, &state.pending_events);
    const preflight_body = try std.fmt.allocPrint(page_alloc, "$ {s}\n\nWorkspace: {s}\nShell: {s}\nWorking directory: {s}\nStatus: waiting to run", .{
        command,
        self.currentProject().label,
        bang_commands.shellName(),
        command_cwd,
    });
    try state.pending_events.append(page_alloc, .{
        .role = .system,
        .author = try page_alloc.dupe(u8, "Running command"),
        .body = preflight_body,
        .tool_call_kind = .execute,
        .tool_call_status = .in_progress,
        .tool_call_title = try page_alloc.dupe(u8, command),
    });
    freePendingApprovalLocked(page_alloc, &state.pending_approval);
    state.approval_decision = null;
    state.stop_requested = false;
    state.stop_signal_sent = false;
    state.ui_revision +%= 1;
    state.polled_ui_revision = 0;
    state.polled_working_seconds = -1;

    if (require_confirmation) {
        const body = try std.fmt.allocPrint(page_alloc, "Command: {s}\nWorkspace: {s}\nShell: {s}\nWorking directory: {s}\nPolicy: {s}", .{
            command,
            self.currentProject().label,
            bang_commands.shellName(),
            command_cwd,
            if (destructive) "destructive command; explicit approval required" else "Supervised workspace; approval required",
        });
        state.pending_approval = .{
            .call_id = try page_alloc.dupe(u8, "bang-command"),
            .title = try page_alloc.dupe(u8, if (destructive) "Confirm destructive command" else "Confirm workspace command"),
            .body = body,
        };
    }

    const request = try page_alloc.create(BangCommandRequest);
    request.* = .{
        .send_state = state,
        .command = try page_alloc.dupe(u8, command),
        .cwd = try page_alloc.dupe(u8, command_cwd),
        .require_confirmation = require_confirmation,
    };
    state.worker_done.store(false, .release);
    state.worker = try std.Thread.spawn(.{}, bangCommandWorker, .{request});
    thread.lockRuntimeRoute();
    self.chat_controller.beginSend();
    self.clearDraft();
    self.resetComposerInputWidget();
    self.requestTranscriptScrollToBottom();
    self.flushDirtyNow();
    self.setSidebarNotice(if (require_confirmation) "Command is waiting for approval." else "Running workspace command...");
}

pub fn retryBangCommand(self: anytype, command: []const u8) void {
    self.beginBangCommand(command) catch |err| {
        log.err("failed to retry bang command: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not retry the workspace command.");
    };
}

pub fn sendDraft(self: anytype) !void {
    _ = try self.sendThreadDraft(self.project_controller.selected_index, self.currentProject().currentThreadIndex());
}

pub fn preflightThreadPrompt(
    self: anytype,
    project_index: usize,
    thread: *const ChatThread,
    prompt: []const u8,
    images: []const ChatImageAttachment,
) !bool {
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0 and images.len == 0) return false;
    if (thread.isSendPending()) {
        self.setSidebarNotice("This chat already has a provider request running.");
        return false;
    }
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "project_controller")) {
        const execution_route = resolveChatExecutionRoute(self, project_index, thread) orelse return false;
        switch (execution_route) {
            .legacy_local, .repository_local => try self.ensureSessionDaemon(),
            .remote => {},
        }
        return true;
    } else {
        if (self.providerExecutionTargetForProjectThread(project_index, thread, images.len) == null) return false;
        try self.ensureSessionDaemon();
        return true;
    }
}

pub fn sendThreadPrompt(
    self: anytype,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    prompt: []const u8,
    images: []const ChatImageAttachment,
) !bool {
    const resolved = self.projectThreadIndexByLocalId(workspace_id, local_thread_id) orelse return false;
    const thread = &self.project_controller.projects.items[resolved.project_index].threads.items[resolved.thread_index];
    if (!try self.preflightThreadPrompt(resolved.project_index, thread, prompt, images)) return false;
    var previous_draft = try ThreadDraftSnapshot.init(self.allocator, thread);
    defer previous_draft.deinit(self.allocator);
    var started = false;
    const saves_waiting = comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages");
    if (saves_waiting) waiting_messages.setAside(self, workspace_id, thread, &previous_draft);
    defer if (saves_waiting) waiting_messages.sent(self, started);
    defer previous_draft.restore(self.allocator, thread);
    try stageThreadPrompt(self.allocator, thread, prompt, images);
    self.markDirty();
    started = try sendThreadDraftWithUiPolicy(self, resolved.project_index, resolved.thread_index, false);
    return started;
}

pub const ThreadDraftSnapshot = struct {
    storage: [chat_types.DRAFT_CAPACITY:0]u8,
    images: std.ArrayList(ChatImageAttachment) = .empty,

    fn init(allocator: std.mem.Allocator, thread: *const ChatThread) !ThreadDraftSnapshot {
        var snapshot: ThreadDraftSnapshot = .{ .storage = thread.draft_storage };
        errdefer snapshot.deinit(allocator);
        try snapshot.images.ensureTotalCapacity(allocator, thread.draftImageCount());
        if (thread.draft_image) |image| {
            snapshot.images.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
        }
        for (thread.draft_extra_images.items) |image| {
            snapshot.images.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
        }
        return snapshot;
    }

    pub fn text(self: *const ThreadDraftSnapshot) []const u8 {
        return std.mem.sliceTo(self.storage[0..], 0);
    }

    fn restore(self: *ThreadDraftSnapshot, allocator: std.mem.Allocator, thread: *ChatThread) void {
        thread.clearDraftImage(allocator);
        thread.draft_storage = self.storage;
        if (self.images.items.len == 0) return;
        thread.draft_image = self.images.orderedRemove(0);
        std.mem.swap(std.ArrayList(ChatImageAttachment), &thread.draft_extra_images, &self.images);
    }

    fn deinit(self: *ThreadDraftSnapshot, allocator: std.mem.Allocator) void {
        for (self.images.items) |*image| image.deinit(allocator);
        self.images.deinit(allocator);
    }
};

fn stageThreadPrompt(allocator: std.mem.Allocator, thread: *ChatThread, prompt: []const u8, images: []const ChatImageAttachment) !void {
    var staged_images: std.ArrayList(ChatImageAttachment) = .empty;
    defer staged_images.deinit(allocator);
    errdefer for (staged_images.items) |*image| image.deinit(allocator);
    try staged_images.ensureTotalCapacity(allocator, images.len);
    for (images) |image| {
        const copy = try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size);
        staged_images.appendAssumeCapacity(copy);
    }

    var staged_draft: [chat_types.DRAFT_CAPACITY:0]u8 = std.mem.zeroes([chat_types.DRAFT_CAPACITY:0]u8);
    const prompt_len = @min(prompt.len, staged_draft.len - 1);
    @memcpy(staged_draft[0..prompt_len], prompt[0..prompt_len]);

    thread.clearDraftImage(allocator);
    thread.draft_storage = staged_draft;
    if (staged_images.items.len > 0) {
        thread.draft_image = staged_images.orderedRemove(0);
        std.mem.swap(std.ArrayList(ChatImageAttachment), &thread.draft_extra_images, &staged_images);
    }
}

pub fn sendThreadDraft(self: anytype, project_index: usize, thread_index: usize) !bool {
    return sendThreadDraftWithUiPolicy(self, project_index, thread_index, true);
}

/// Sends one thread's staged draft while optionally updating the selected composer and scroll position.
pub fn sendThreadDraftWithUiPolicy(self: anytype, project_index: usize, thread_index: usize, update_selected_ui: bool) !bool {
    if (project_index >= self.project_controller.projects.items.len) return error.WorkspaceNotFound;
    const project = &self.project_controller.projects.items[project_index];
    if (thread_index >= project.threads.items.len) return error.ThreadNotFound;
    const selected_target = update_selected_ui and project_index == self.project_controller.selected_index and thread_index == project.currentThreadIndex();
    const thread = &project.threads.items[thread_index];
    const draft = thread.currentDraft();
    const draft_image = thread.draft_image;
    const draft_image_count = thread.draftImageCount();
    if (draft.len == 0 and draft_image_count == 0) return false;

    if (thread.isSendPending()) {
        self.setSidebarNotice("This chat already has a provider request running.");
        return false;
    }
    const execution_route = resolveChatExecutionRoute(
        self,
        project_index,
        thread,
    ) orelse return false;

    switch (execution_route) {
        .legacy_local, .repository_local => {
            // Prove the local daemon is reachable before staging a persisted
            // user turn. Remote readiness was established by the manager and
            // its targeted RPC starts later on this same owner thread.
            self.ensureSessionDaemon() catch |err| {
                self.appendInitialSendFailure(thread, initialSendStartFailureMessage(err));
                project.invalidateSidebarThreadCache();
                if (selected_target) self.requestTranscriptScrollToBottom();
                self.flushDirtyBlocking();
                return err;
            };
        },
        .remote => {},
    }

    const trimmed_title = std.mem.trim(u8, draft, &std.ascii.whitespace);
    var snapshot = try InitialSendSnapshot.init(self.allocator, thread);
    defer snapshot.deinit(self.allocator);
    if (!thread.committed) {
        thread.commitFromPrompt(self.allocator, if (trimmed_title.len > 0) trimmed_title else "Image") catch |err| {
            snapshot.restore(self, thread);
            self.appendInitialSendFailure(thread, initialSendStartFailureMessage(err));
            project.invalidateSidebarThreadCache();
            if (selected_target) self.requestTranscriptScrollToBottom();
            self.flushDirtyBlocking();
            return err;
        };
    }
    var draft_image_copy = draft_image;
    self.appendMessageToThread(thread, .user, "You", draft, if (draft_image_copy) |*image| image else null, thread.draft_extra_images.items) catch |err| {
        snapshot.restore(self, thread);
        self.appendInitialSendFailure(thread, initialSendStartFailureMessage(err));
        project.invalidateSidebarThreadCache();
        if (selected_target) self.requestTranscriptScrollToBottom();
        self.flushDirtyBlocking();
        return err;
    };
    project.invalidateSidebarThreadCache();
    // M4-P3: user-message durability is the daemon acceptance receipt.
    // chat.turn.start stages the user row (keyed by message_id) before
    // provider work; do not pre-flush via persistThreadBlocking. The RPC now
    // runs on an acceptance worker (7.5) so a busy daemon cannot stall the
    // event thread; the receipt commits in pollSend with the same
    // rejected/ambiguous classification. Once the worker exists it clears the
    // composer immediately and owns the submitted attachments for rollback.
    self.dispatchDaemonAcceptance(project_index, thread, draft, execution_route, &snapshot, selected_target) catch |err| {
        // Dispatch failures happen before anything reaches the daemon, so
        // restoring the staged user row is safe and the draft stays intact.
        snapshot.restore(self, thread);
        self.appendInitialSendFailure(thread, initialSendStartFailureMessage(err));
        project.invalidateSidebarThreadCache();
        if (selected_target) self.requestTranscriptScrollToBottom();
        self.flushDirtyBlocking();
        return err;
    };
    if (selected_target) {
        self.requestTranscriptScrollToBottom();
    }
    // The selected chat already shows its own pending/working card, so the
    // wait notice would only repeat it; keep it for sends to a chat that is
    // not on screen.
    if (!selected_target) {
        var notice_buf: [96]u8 = undefined;
        self.setSidebarNotice(providerNoticeFmt(&notice_buf, thread.provider, "Waiting for {s} reply...", "Waiting for provider reply..."));
    }
    return true;
}

pub fn abortCurrentThreadSend(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) return;
    _ = abortThreadSend(self, self.currentThreadMutable(), false);
}

pub fn abortThreadByLocalId(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) bool {
    const thread = self.threadByLocalId(workspace_id, local_thread_id) orelse return false;
    return abortThreadSend(self, thread, false);
}

/// The same for an agent. False, with nothing changed, while the chat waits
/// for an approval: nothing here can tell which agent is asking.
pub fn abortThreadByLocalIdForAgent(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) bool {
    const thread = self.threadByLocalId(workspace_id, local_thread_id) orelse return false;
    return abortThreadSend(self, thread, true);
}

fn abortThreadSend(self: anytype, thread: *ChatThread, via_agent: bool) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();

    if (send_state.status != .pending) {
        self.setSidebarNotice("This chat is not running.");
        return true;
    }
    if (via_agent and send_state.pending_approval != null) return false;

    var notice_buf: [96]u8 = undefined;
    if (send_state.stop_requested) {
        // The person now wants it too.
        if (!via_agent) send_state.stop_via_agent = false;
        self.setSidebarNotice(providerNoticeFmt(&notice_buf, thread.provider, "Stopping {s} reply...", "Stopping provider reply..."));
        return true;
    }

    send_state.stop_requested = true;
    send_state.stop_via_agent = via_agent;
    if (send_state.active_local_child) |child| child.terminateTree();
    if (send_state.pending_approval != null) {
        send_state.approval_decision = .deny;
        send_state.condition.broadcast();
    }
    self.setSidebarNotice(if (send_state.local_command) "Stopping command..." else providerNoticeFmt(&notice_buf, thread.provider, "Stopping {s} reply...", "Stopping provider reply..."));
    return true;
}

/// Providers whose local harness supports mid-turn steering (`chat.turn.steer`).
pub fn providerSupportsSteer(provider: Provider) bool {
    return switch (provider) {
        .codex, .claude, .pi, .fx, .antigravity => true,
        .opencode, .cursor, .grok, .muse, .custom_acp => false,
    };
}

pub fn queueOrSteerDraftDuringSend(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) return;
    const thread = self.currentThreadMutable();
    const kind: FollowupKind = if (providerSupportsSteer(thread.provider)) .steer else .queue;
    self.storeDraftDuringSend(kind);
}

/// Adds a message the person wrote to an explicitly addressed thread's list
/// without selecting it in the desktop UI.
pub fn storeThreadFollowupPrompt(self: anytype, project_index: usize, thread_index: usize, prompt: []const u8) bool {
    if (project_index >= self.project_controller.projects.items.len) return false;
    const project = &self.project_controller.projects.items[project_index];
    if (thread_index >= project.threads.items.len) return false;
    const thread = &project.threads.items[thread_index];
    if (!thread.isSendPending()) return false;
    // The submit's acceptance receipt is still in flight; a follow-up staged
    // now could double-send the same prompt once acceptance commits.
    if (thread.isSendAcceptancePending()) return false;
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return false;
    if (prompt.len >= chat_types.DRAFT_CAPACITY) return false;

    var followup: PendingFollowup = .{
        .id = PendingFollowup.nextId(),
        .kind = if (providerSupportsSteer(thread.provider)) .steer else .queue,
        .prompt = self.allocator.dupe(u8, prompt) catch return false,
    };
    appendFollowup(self.allocator, thread, &followup) catch {
        followup.deinit(self.allocator);
        return false;
    };
    saveWaitingMessages(self);
    self.markDirty();
    return true;
}

/// Every change to what waits reaches the disk.
fn saveWaitingMessages(self: anytype) void {
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) self.saveWaitingMessages();
}

/// Puts `followup` last in the thread's list, which owns it from then on.
pub fn appendFollowup(allocator: std.mem.Allocator, thread: *ChatThread, followup: *PendingFollowup) !void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    // A workspace command takes no input, so everything waits for its end.
    if (send_state.local_command) followup.kind = .queue;
    // Joining the turn would overtake a message that already waits for its end.
    if (followup.kind == .steer) for (send_state.pending_followups.items) |waiting| {
        if (waiting.state == .fallback_next_turn) followup.state = .fallback_next_turn;
    };
    try send_state.pending_followups.append(allocator, followup.*);
    noteFollowupsChangedLocked(send_state);
}

fn noteFollowupsChangedLocked(send_state: *SendState) void {
    send_state.pending_followups_revision +%= 1;
    send_state.ui_revision +%= 1;
}

/// Takes one entry out of the list; the caller owns it.
pub fn takeFollowup(thread: *ChatThread, id: u64) ?PendingFollowup {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    for (send_state.pending_followups.items, 0..) |followup, index| {
        if (followup.id != id) continue;
        noteFollowupsChangedLocked(send_state);
        return send_state.pending_followups.orderedRemove(index);
    }
    return null;
}

/// Steers that have not joined the turn wait for its end like the rest, so
/// none of them overtakes an older one.
fn deferSteersLocked(send_state: *SendState) void {
    for (send_state.pending_followups.items) |*followup| {
        if (followup.kind == .steer and followup.state == .pending) followup.state = .fallback_next_turn;
    }
    noteFollowupsChangedLocked(send_state);
}

/// Moves messages into the thread's composer, oldest first and ahead of what
/// is typed there, a blank line between two. Those the composer cannot hold
/// stay in `followups`. False when nothing moved.
pub fn moveToComposer(allocator: std.mem.Allocator, thread: *ChatThread, followups: *std.ArrayList(PendingFollowup)) bool {
    const draft = thread.currentDraft();

    var text_len = draft.len;
    var image_count = thread.draftImageCount();
    var count: usize = 0;
    for (followups.items) |followup| {
        const gap: usize = if (text_len > 0 and followup.prompt.len > 0) 2 else 0;
        const next_len = text_len + gap + followup.prompt.len;
        const next_images = image_count + followup.images.items.len;
        if (next_len >= chat_types.DRAFT_CAPACITY) break;
        // One message alone fits even with more images than a turn takes:
        // that is how it was written.
        if (next_images > headless.attachment_protocol.MAX_ATTACHMENTS_PER_TURN and image_count > 0) break;
        text_len = next_len;
        image_count = next_images;
        count += 1;
    }
    if (count == 0) return false;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var images: std.ArrayList(ChatImageAttachment) = .empty;
    defer images.deinit(allocator);
    text.ensureTotalCapacity(allocator, text_len) catch return false;
    images.ensureTotalCapacity(allocator, image_count) catch return false;
    // Nothing below can fail, so a message is either here or there.
    for (followups.items[0..count]) |*followup| {
        appendParagraph(&text, followup.prompt);
        images.appendSliceAssumeCapacity(followup.images.items);
        followup.images.clearRetainingCapacity();
        followup.deinit(allocator);
    }
    followups.replaceRangeAssumeCapacity(0, count, &.{});
    appendParagraph(&text, draft);
    if (thread.draft_image) |image| images.appendAssumeCapacity(image);
    images.appendSliceAssumeCapacity(thread.draft_extra_images.items);
    thread.draft_image = null;
    thread.draft_extra_images.clearRetainingCapacity();
    thread.setDraft(text.items);
    if (images.items.len > 0) {
        thread.draft_image = images.orderedRemove(0);
        std.mem.swap(std.ArrayList(ChatImageAttachment), &thread.draft_extra_images, &images);
    }
    return true;
}

fn moveFollowupsToComposer(allocator: std.mem.Allocator, thread: *ChatThread) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (!moveToComposer(allocator, thread, &send_state.pending_followups)) return false;
    noteFollowupsChangedLocked(send_state);
    return true;
}

fn appendParagraph(text: *std.ArrayList(u8), paragraph: []const u8) void {
    if (text.items.len > 0 and paragraph.len > 0) text.appendSliceAssumeCapacity("\n\n");
    text.appendSliceAssumeCapacity(paragraph);
}

/// Gives waiting messages back to the person when no turn will take them.
pub fn returnFollowupsToComposer(self: anytype, project_index: usize, thread: *ChatThread) bool {
    if (!moveFollowupsToComposer(self.allocator, thread)) return false;
    noteComposerRefilled(self, project_index, thread);
    return true;
}

/// Saves a draft Verde wrote and shows it in every composer on that thread.
pub fn noteComposerRefilled(self: anytype, project_index: usize, thread: *ChatThread) void {
    markThreadDraftMutation(self, thread);
    const project = &self.project_controller.projects.items[project_index];
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) {
        waiting_messages.noteRefilled(self, project.id, thread.local_thread_id);
        self.saveWaitingMessages();
    }
    if (project_index == self.project_controller.selected_index and project.threads.items.len > 0 and
        &project.threads.items[project.currentThreadIndex()] == thread)
    {
        self.resetComposerInputWidget();
    }
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "showCompanionDraft")) self.showCompanionDraft(project.id, thread.local_thread_id);
}

/// The app is closing: what still waits goes into the saved drafts.
pub fn returnAllFollowupsForClose(self: anytype) void {
    var moved = false;
    inline for (.{ &self.project_controller.projects, &self.project_controller.archived_projects }) |projects| {
        for (projects.items) |*project| {
            inline for (.{ &project.threads, &project.archived_threads }) |threads| {
                for (threads.items) |*thread| {
                    // A draft would lose the mark of one nobody confirmed; the
                    // file has it, and the rest comes back from there as well.
                    if (hasUnconfirmed(thread) and waiting_messages.isUpToDate(self)) continue;
                    if (!moveFollowupsToComposer(self.allocator, thread)) continue;
                    markThreadDraftMutation(self, thread);
                    waiting_messages.noteRefilled(self, project.id, thread.local_thread_id);
                    moved = true;
                }
            }
        }
    }
    if (!moved) return;
    saveWaitingMessages(self);
    self.resetComposerInputWidget();
}

fn hasUnconfirmed(thread: *const ChatThread) bool {
    for (thread.send_state.pending_followups.items) |followup| if (followup.state == .unconfirmed) return true;
    return false;
}

fn copyFollowupImages(
    allocator: std.mem.Allocator,
    destination: *std.ArrayList(ChatImageAttachment),
    images: []const ChatImageAttachment,
) !void {
    try destination.ensureTotalCapacity(allocator, images.len);
    for (images) |image| {
        destination.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
    }
}

fn copyDraftImagesToFollowup(
    allocator: std.mem.Allocator,
    thread: *const ChatThread,
    destination: *std.ArrayList(ChatImageAttachment),
) !void {
    try destination.ensureTotalCapacity(allocator, thread.draftImageCount());
    if (thread.draft_image) |image| {
        destination.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
    }
    for (thread.draft_extra_images.items) |image| {
        destination.appendAssumeCapacity(try ChatImageAttachment.init(allocator, image.path, image.mime, image.byte_size));
    }
}

const PendingSteerFailureOutcome = enum { queued_next_turn, restored, none };

/// Settles a steer the provider did not take. A steer that provably never
/// reached the provider (it arrived after the turn stopped accepting input,
/// e.g. while Claude was idle but the turn was still closing) becomes the
/// next turn, exactly like Enter-to-queue. Any other failure may have been
/// delivered, so it goes back to the composer rather than risk a duplicate.
fn resolvePendingSteerFailure(self: anytype, project_index: usize, thread: *ChatThread, id: u64, err: anyerror) PendingSteerFailureOutcome {
    const send_state = thread.send_state;
    if (err == error.SteerNotDelivered) {
        send_state.mutex.lock();
        defer send_state.mutex.unlock();
        deferSteersLocked(send_state);
        return .queued_next_turn;
    }
    // Only this one goes back; the others still wait for the turn.
    var steer = [_]PendingFollowup{takeFollowup(thread, id) orelse return .none};
    var single: std.ArrayList(PendingFollowup) = .fromOwnedSlice(&steer);
    if (moveToComposer(self.allocator, thread, &single)) {
        noteComposerRefilled(self, project_index, thread);
        return .restored;
    }
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    steer[0].state = .unconfirmed;
    // Taking it out left room for it.
    send_state.pending_followups.insertAssumeCapacity(0, steer[0]);
    noteFollowupsChangedLocked(send_state);
    return .none;
}

/// Queues the current composer draft as a new turn after the active reply.
/// Tab uses this so steering harnesses still have an explicit queue shortcut.
pub fn queueDraftDuringSend(self: anytype) void {
    self.storeDraftDuringSend(.queue);
}

pub fn storeDraftDuringSend(self: anytype, kind: FollowupKind) void {
    if (self.project_controller.projects.items.len == 0) return;
    const thread = self.currentThreadMutable();
    if (!thread.isSendPending()) {
        self.setSidebarNotice("This chat is not running.");
        return;
    }
    // The just-submitted prompt is staged while its acceptance receipt is in
    // flight (7.5); queueing during this boundary could double-send it.
    if (thread.isSendAcceptancePending()) {
        self.setSidebarNotice("Still confirming the previous send...");
        return;
    }

    const draft = thread.currentDraft();
    if (std.mem.trim(u8, draft, &std.ascii.whitespace).len == 0 and thread.draftImageCount() == 0) {
        self.setSidebarNotice("Type a message or attach an image first.");
        return;
    }

    const expanded_prompt = if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "expandDraftMentionsForTarget"))
        (self.expandDraftMentionsForTarget(.main, draft) catch self.allocator.dupe(u8, draft) catch {
            self.setSidebarNotice("Failed to store the pending follow-up.");
            return;
        })
    else
        (self.allocator.dupe(u8, draft) catch {
            self.setSidebarNotice("Failed to store the pending follow-up.");
            return;
        });

    var next_followup: PendingFollowup = .{
        .id = PendingFollowup.nextId(),
        .kind = kind,
        .prompt = expanded_prompt,
    };
    // Mentions grow when expanded; a turn takes no more than a full composer.
    if (expanded_prompt.len >= chat_types.DRAFT_CAPACITY) {
        next_followup.deinit(self.allocator);
        self.setSidebarNotice("This message is too long to send.");
        return;
    }
    copyDraftImagesToFollowup(self.allocator, thread, &next_followup.images) catch {
        next_followup.deinit(self.allocator);
        self.setSidebarNotice("Failed to store the pending follow-up attachments.");
        return;
    };

    appendFollowup(self.allocator, thread, &next_followup) catch {
        next_followup.deinit(self.allocator);
        self.setSidebarNotice("Failed to store the pending follow-up.");
        return;
    };

    self.clearDraft();
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "clearDraftMentionsForTarget")) {
        self.clearDraftMentionsForTarget(.main);
    }
    thread.clearDraftImage(self.allocator);
    // Only now: the text is in the list and no longer in the composer.
    saveWaitingMessages(self);
    self.resetComposerInputWidget();
    self.setSidebarNotice(switch (if (next_followup.state == .pending) next_followup.kind else .queue) {
        .queue => "Queued. Sends after the current reply.",
        .steer => switch (thread.provider) {
            .claude => "Steer queued. Waiting for Claude to accept it.",
            .codex => "Steer queued. Waiting for Codex to accept it.",
            .pi => "Steer queued. Waiting for Pi to accept it.",
            .fx => "Steer queued. Waiting for FX to accept it.",
            .antigravity => "Steer queued. Waiting for Antigravity to accept it.",
            else => "Steer queued. Waiting for the agent to accept it.",
        },
    });
}

/// Render-thread view of the current thread's waiting messages, cached across
/// frames on the send-state identity and the list's revision. The slice stays
/// valid until the next call; render commands copy text into the frame arena.
pub fn pendingFollowupCards(self: anytype) []const FollowupCard {
    if (self.project_controller.projects.items.len == 0) return &.{};
    const send_state = self.currentThread().send_state;
    const cache = &self.pending_ui_snapshot_cache;
    const identity: usize = @intFromPtr(send_state);
    send_state.mutex.lock();
    defer send_state.mutex.unlock();

    const revision = send_state.pending_followups_revision;
    if (cache.followup_valid and cache.followup_send_state == identity and cache.followup_revision == revision) return cache.followups.items;
    cache.followup_valid = false;
    cache.clearFollowups(self.allocator);
    cache.followups.ensureTotalCapacity(self.allocator, send_state.pending_followups.items.len) catch return &.{};
    for (send_state.pending_followups.items) |followup| {
        var line: []const u8 = followup.prompt[0 .. std.mem.findScalar(u8, followup.prompt, '\n') orelse followup.prompt.len];
        if (line.len > FOLLOWUP_CARD_LINE_MAX) {
            var end: usize = FOLLOWUP_CARD_LINE_MAX;
            while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
            line = line[0..end];
        }
        cache.followups.appendAssumeCapacity(.{
            .id = followup.id,
            .kind = followup.kind,
            .state = followup.state,
            .line = self.allocator.dupe(u8, line) catch return cache.followups.items,
        });
    }
    cache.followup_send_state = identity;
    cache.followup_revision = revision;
    cache.followup_valid = true;
    return cache.followups.items;
}

/// More than any card is wide.
const FOLLOWUP_CARD_LINE_MAX = 512;

// This worker only waits for acceptance. Both sides of the exchange are
// delivered by the running turn's tail, including on other clients.
const MidTaskRequest = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    project_id: []const u8,
    thread_id: []const u8,
    turn_id: []const u8,
    pref_path: []const u8,
    prompt: []const u8,
    worker: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?[]const u8 = null,

    fn destroy(self: *MidTaskRequest) void {
        if (self.worker) |worker| worker.join();
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *MidTaskRequest) void {
        self.failure = self.submit() catch "Could not confirm the mid-task reply. Check the conversation before retrying.";
        self.done.store(true, .release);
        loop_wakeup.notify();
    }

    fn submit(self: *MidTaskRequest) !?[]const u8 {
        const alloc = self.arena.allocator();
        const response = try daemon_client.requestAllocWithTimeout(alloc, self.pref_path, "chat.turn.mid_task_reply", .{
            .turn_id = self.turn_id,
            .steer_id = try alloc.print("gui-mid-task:{d}", .{unixTimestampMs()}),
            .prompt = self.prompt,
        }, 1, 5000);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, response, .{});
        if (parsed.value != .object) return error.InvalidDaemonResponse;
        if (parsed.value.object.get("error")) |err| {
            if (err == .object) return jsonValueString(err.object.get("message") orelse .null) orelse "Mid-task reply declined.";
            return error.InvalidDaemonResponse;
        }
        const result = try jsonRpcResult(parsed.value);
        if (result != .object) return error.InvalidDaemonResponse;
        const accepted = result.object.get("accepted") orelse .null;
        if (accepted != .bool or !accepted.bool) return error.InvalidDaemonResponse;
        return null;
    }
};

/// `mention_target` names the composer whose mention chips feed `thread`
/// (`.main` or `.companion`).
fn midTaskUnavailable(self: anytype, thread: *const ChatThread, mention_target: anytype) ?[]const u8 {
    if (!self.app_config.mid_task_replies) return "Enable mid-task replies in Chat settings.";
    if (threadUsesRemoteRuntime(thread)) return "Mid-task replies are available on local hosts only.";
    if (daemon_features.current().unavailableReason(.mid_task_reply)) |reason| return reason;
    if (thread.draftImageCount() != 0 or self.issues.chipCount(thread.local_thread_id) != 0 or self.hasDraftMentionsForTarget(mention_target))
        return "Mid-task replies support plain text only. Remove attachments and mentions first.";
    return null;
}

/// Send a side question without touching the current send or its queued follow-up.
pub fn requestMidTaskReply(self: anytype) void {
    const thread = self.currentThread();
    if (requestMidTaskReplyFor(self, self.currentProject().id, thread, thread.currentDraft(), .main)) |reason|
        return self.setSidebarNotice(reason);
    self.clearDraft();
    self.resetComposerInputWidget();
    self.updateFileSearch();
}

/// Starts a side question `prompt` on `thread`'s running turn, for composers
/// other than the main one (the Companion sidecar). Returns the user-facing
/// reason when nothing was sent; callers clear their draft only on null.
pub fn requestMidTaskReplyFor(
    self: anytype,
    project_id: []const u8,
    thread: *const ChatThread,
    prompt: []const u8,
    mention_target: anytype,
) ?[]const u8 {
    if (midTaskUnavailable(self, thread, mention_target)) |reason| return reason;
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return "Type a message first.";
    startMidTaskRequest(self, project_id, thread, prompt) catch |err| return switch (err) {
        error.NotRunning => "A running chat turn is required.",
        error.Busy => "Still sending the previous question.",
        else => "Could not send the mid-task question.",
    };
    return null;
}

fn startMidTaskRequest(self: anytype, project_id: []const u8, thread: *const ChatThread, prompt: []const u8) !void {
    const page = std.heap.page_allocator;
    const requests = &self.chat_controller.mid_task_requests;
    try requests.ensureUnusedCapacity(page, 1);
    const request = try page.create(MidTaskRequest);
    request.* = .{ .project_id = "", .thread_id = "", .turn_id = "", .pref_path = "", .prompt = "" };
    errdefer request.destroy();
    const alloc = request.arena.allocator();
    {
        const send = thread.send_state;
        send.mutex.lock();
        defer send.mutex.unlock();
        if (send.status != .pending or !send.daemon_owned or send.stop_requested or send.acceptance_pending) return error.NotRunning;
        const turn_id = send.daemon_turn_id orelse return error.NotRunning;
        for (requests.items) |other| if (std.mem.eql(u8, other.turn_id, turn_id)) return error.Busy;
        request.turn_id = try alloc.dupe(u8, turn_id);
    }
    request.project_id = try alloc.dupe(u8, project_id);
    request.thread_id = try alloc.dupe(u8, thread.local_thread_id);
    request.pref_path = try alloc.dupe(u8, self.storage.pref_path);
    request.prompt = try alloc.dupe(u8, prompt);
    request.worker = try std.Thread.spawn(.{}, MidTaskRequest.run, .{request});
    requests.appendAssumeCapacity(request);
}

fn pollMidTaskRequests(self: anytype) bool {
    const requests = &self.chat_controller.mid_task_requests;
    var changed = false;
    var index: usize = 0;
    while (index < requests.items.len) {
        const request = requests.items[index];
        if (!request.done.load(.acquire)) {
            index += 1;
            continue;
        }
        _ = requests.swapRemove(index);
        defer request.destroy();
        const failure = request.failure orelse continue;
        self.setSidebarNotice(failure);
        changed = true;
        const target = self.projectThreadIndexByLocalId(request.project_id, request.thread_id) orelse continue;
        const project = &self.project_controller.projects.items[target.project_index];
        const thread = &project.threads.items[target.thread_index];
        var question = [_]PendingFollowup{.{
            .id = PendingFollowup.nextId(),
            .kind = .queue,
            .prompt = self.allocator.dupe(u8, request.prompt) catch continue,
        }};
        var single: std.ArrayList(PendingFollowup) = .fromOwnedSlice(&question);
        if (moveToComposer(self.allocator, thread, &single)) {
            noteComposerRefilled(self, target.project_index, thread);
        } else question[0].deinit(self.allocator);
    }
    return changed;
}

const MID_TASK_ASK_HINT = if (builtin.target.os.tag == .macos) "Cmd+Enter to ask" else "Ctrl+Enter to ask";

const MidTaskTurnState = struct { pending: bool, can_ask: bool };

fn midTaskTurnState(thread: *const ChatThread) MidTaskTurnState {
    const send = thread.send_state;
    send.mutex.lock();
    defer send.mutex.unlock();
    return .{
        .pending = send.status == .pending,
        .can_ask = send.daemon_owned and send.daemon_turn_id != null and !send.stop_requested and !send.acceptance_pending,
    };
}

pub fn pendingFollowupHint(self: anytype) ?[:0]const u8 {
    if (self.project_controller.projects.items.len == 0) return null;
    const thread = self.currentThread();
    const turn = midTaskTurnState(thread);
    if (!turn.pending) return null;
    if (turn.can_ask and midTaskUnavailable(self, thread, .main) == null) {
        return if (providerSupportsSteer(thread.provider))
            MID_TASK_ASK_HINT ++ " · Enter to steer · Tab to queue"
        else
            MID_TASK_ASK_HINT ++ " · Enter or Tab to queue";
    }
    return if (providerSupportsSteer(thread.provider))
        "Enter to steer \u{00B7} Tab to queue"
    else
        "Enter to queue";
}

/// Sidecar composer hint while the local Companion turn can take a side
/// question and the draft has text. Null otherwise, including for remote
/// companions (no local thread) and while renaming or editing orders.
pub fn companionFollowupHint(self: anytype) ?[:0]const u8 {
    if (self.companion_controller.editingSettings()) return null;
    if (std.mem.trim(u8, self.companion_composer.text(), &std.ascii.whitespace).len == 0) return null;
    const thread = self.activeCompanionThread() orelse return null;
    const turn = midTaskTurnState(thread);
    if (!turn.pending or !turn.can_ask or midTaskUnavailable(self, thread, .companion) != null) return null;
    return companionAskHint(providerSupportsSteer(thread.provider));
}

/// The sidecar has no Tab-to-queue binding, so only Ask and Enter are listed.
fn companionAskHint(steer: bool) [:0]const u8 {
    return if (steer) MID_TASK_ASK_HINT ++ " · Enter to steer" else MID_TASK_ASK_HINT ++ " · Enter to queue";
}

test "companion ask hint names the primary-modifier ask and Enter's mid-turn action" {
    const ask = if (builtin.target.os.tag == .macos) "Cmd+Enter to ask" else "Ctrl+Enter to ask";
    try std.testing.expectEqualStrings(ask ++ " · Enter to steer", companionAskHint(true));
    try std.testing.expectEqualStrings(ask ++ " · Enter to queue", companionAskHint(false));
    try std.testing.expect(std.mem.indexOf(u8, companionAskHint(true), "Tab") == null);
}

pub fn interruptThreadViaHarness(
    self: anytype,
    execution_target: ProviderExecutionTarget,
    provider: Provider,
    thread_id: []const u8,
    turn_id: ?[]const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{ .allocator = arena.allocator(), .pref_path = self.storage.pref_path };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = try client.callProviderThreadInterrupt(headless.Capabilities.phase1(), .{
        .provider = harnessProviderForDbProvider(provider),
        .project_path = execution_target.cwd(),
        .thread_id = thread_id,
        .turn_id = turn_id,
    });
    defer parsed.deinit();
    const response = try client.decodeProviderThreadInterrupt(&parsed);
    if (response.status != .accepted) return error.UnsupportedOperation;
}

pub fn steerThreadViaHarness(
    self: anytype,
    execution_target: ProviderExecutionTarget,
    provider: Provider,
    thread_id: []const u8,
    turn_id: []const u8,
    prompt: []const u8,
    images: []const ChatImageAttachment,
) !void {
    const image_attachments = try self.allocator.alloc(provider_types.ImageAttachment, images.len);
    defer self.allocator.free(image_attachments);
    for (images, 0..) |image, index| image_attachments[index] = .{ .path = image.path };
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{ .allocator = arena.allocator(), .pref_path = self.storage.pref_path };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = try client.callProviderThreadSteer(headless.Capabilities.phase1(), .{
        .provider = harnessProviderForDbProvider(provider),
        .project_path = execution_target.cwd(),
        .thread_id = thread_id,
        .turn_id = turn_id,
        .prompt = prompt,
        .images = image_attachments,
    });
    defer parsed.deinit();
    const response = try client.decodeProviderThreadSteer(&parsed);
    if (response.status != .accepted) return error.UnsupportedOperation;
}

pub fn steerDaemonChatTurn(
    self: anytype,
    turn_id: []const u8,
    steer_id: []const u8,
    prompt: []const u8,
    images: []const ChatImageAttachment,
    access_mode: []const u8,
) !void {
    var image_paths: std.ArrayList([]const u8) = .empty;
    defer image_paths.deinit(self.allocator);
    for (images) |image| try image_paths.append(self.allocator, image.path);
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.steer", .{
        .turn_id = turn_id,
        // A pending native send may now be waiting behind another turn.
        .followup_if_queued = true,
        .steer_id = steer_id,
        .prompt = prompt,
        .image_paths = image_paths.items,
        // A switch just now may not have been saved in the daemon yet.
        .access_mode = access_mode,
    }, 6);
    defer self.allocator.free(response);
    try classifyDaemonSteerResponse(self.allocator, response);
}

/// Maps a `chat.turn.steer` reply to an error the caller can act on.
/// `error.SteerNotDelivered` means the daemon proved the provider never saw
/// the steer (the turn had already finished its steerable phase), so the
/// prompt can safely become a queued follow-up. Anything else may have
/// reached the provider and must not be resent automatically.
fn classifyDaemonSteerResponse(allocator: std.mem.Allocator, response: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDaemonResponse;
    const rpc_error = parsed.value.object.get("error") orelse {
        _ = try jsonRpcResult(parsed.value);
        return;
    };
    const code = if (rpc_error == .object) jsonValueString(rpc_error.object.get("code") orelse .null) orelse "" else "";
    const message = if (rpc_error == .object) jsonValueString(rpc_error.object.get("message") orelse .null) orelse "" else "";
    if (daemonSteerRefusalIsUndelivered(code, message)) {
        log.info("daemon refused steer before delivery code={s} message={s}", .{ code, message });
        return error.SteerNotDelivered;
    }
    log.warn("daemon steer failed code={s} message={s}", .{ code, message });
    return error.DaemonRequestFailed;
}

/// Daemon refusals that prove the steer never reached the provider. Keep in
/// sync with the `steer_can_fallback` list in client_core/src/rpc.zig, which
/// mobile and web use for the same fallback.
fn daemonSteerRefusalIsUndelivered(code: []const u8, message: []const u8) bool {
    // The turn already left the daemon's live set: nothing was delivered.
    if (std.mem.eql(u8, code, "not_found")) return true;
    if (!std.mem.eql(u8, code, "invalid_state")) return false;
    const undelivered = [_][]const u8{
        "provider does not support daemon steering",
        "turn cannot accept steering now",
        "provider thread is not ready",
        "Codex active turn is not ready",
    };
    for (undelivered) |candidate| {
        if (std.mem.eql(u8, message, candidate)) return true;
    }
    return false;
}

pub const AcceptanceOutcome = enum { accepted, rejected, ambiguous };

const AcceptanceWireAttachment = struct { path: []const u8, mime: []const u8, byte_size: u64 };

/// Legacy Local retains its existing absolute-path chat.turn.start contract.
/// Repository routes use the separate stable-ID shape below, making it
/// impossible for a remote request to accidentally serialize a desktop path.
const AcceptanceLegacyTurnStartParams = struct {
    turn_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    provider: []const u8,
    harness: []const u8,
    project_path: []const u8,
    prompt: []const u8,
    image_paths: []const []const u8,
    images: []const AcceptanceWireAttachment,
    provider_thread_id: ?[]const u8,
    thread_title: []const u8,
    model_ref: ?[]const u8,
    reasoning_effort: ?[]const u8,
    opencode_reasoning_variant: ?[]const u8,
    cursor_model_params_json: ?[]const u8,
    fast_mode: bool,
    access_mode: []const u8,
    /// Thread working-directory override; the daemon falls back to
    /// `project_path` when null.
    cwd: ?[]const u8 = null,
    message_id: []const u8,
    /// Hidden provider-only context appended by the daemon (the machine
    /// Companion's orchestrator persona); never shown in the transcript.
    orchestration_note: ?[]const u8 = null,
};

const AcceptanceRepositoryTurnStartParams = struct {
    turn_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    repository_id: []const u8,
    relative_cwd: ?[]const u8 = null,
    provider: []const u8,
    harness: []const u8,
    prompt: []const u8,
    provider_thread_id: ?[]const u8,
    thread_title: []const u8,
    model_ref: ?[]const u8,
    reasoning_effort: ?[]const u8,
    opencode_reasoning_variant: ?[]const u8,
    cursor_model_params_json: ?[]const u8,
    fast_mode: bool,
    access_mode: []const u8,
    message_id: []const u8,
    /// Remote callers request a bounded installed-provider proof before the
    /// daemon accepts durable work. Repository-local sends leave this false.
    require_provider_ready: bool = false,
    /// Opaque runtime-scoped staged attachment IDs (chat.attachments.v1),
    /// filled only after every upload commits. Never desktop paths.
    attachments: []const []const u8 = &.{},
    /// See AcceptanceLegacyTurnStartParams.orchestration_note.
    orchestration_note: ?[]const u8 = null,
};

const AcceptanceTurnStartParams = union(enum) {
    legacy_local: AcceptanceLegacyTurnStartParams,
    repository: AcceptanceRepositoryTurnStartParams,
};

const AcceptanceTransport = union(enum) {
    local_worker,
    /// Pre-turn attachment staging: the poll loop drives the chunked
    /// chat.attachment.* chain and only then issues chat.turn.start,
    /// switching this transport to `.remote_rpc`.
    remote_upload,
    remote_rpc: struct {
        ticket: RuntimeService.RpcTicket,
    },
};

/// One local image read into the dispatch arena for staged remote upload.
/// `mime` is the canonical static allowlist slice sniffed from magic bytes.
const AcceptanceUploadImage = struct {
    bytes: []const u8,
    mime: []const u8,
};

/// Total wall-clock budget for the whole staged-upload chain, bounding
/// RuntimeRpcBusy retries so a wedged connection rejects visibly instead of
/// leaving Send armed forever.
const REMOTE_ATTACHMENT_UPLOAD_TIMEOUT_MS: i64 = 300_000;

/// Budget for retrying a plain (no-attachment) chat.turn.start whose
/// profile RPC slot was busy with a heartbeat or token refresh.
const REMOTE_TURN_START_BUSY_TIMEOUT_MS: i64 = 15_000;

const AcceptanceUploadState = struct {
    stage: enum { create, append, commit, start_turn } = .create,
    /// No attachments: this chain only retries chat.turn.start after
    /// RuntimeRpcBusy, so a deadline miss is not an upload failure.
    busy_retry_only: bool = false,
    image_index: usize = 0,
    sent_bytes: usize = 0,
    pending_chunk_bytes: usize = 0,
    /// Raw (pre-base64) chunk ceiling derived from the runtime's advertised
    /// max_request_bytes, possibly lowered by the create response.
    chunk_bytes: usize = 0,
    attachment_id: [32]u8 = @splat(0),
    attachment_id_set: bool = false,
    /// Committed IDs (arena-owned) referenced by the final turn start.
    attachment_ids: std.ArrayListUnmanaged([]const u8) = .empty,
    ticket: ?RuntimeService.RpcTicket = null,
    deadline_ms: i64 = 0,
};

/// One in-flight async chat.turn.start acceptance (7.5). The event thread
/// arms the pending send and hands this to a worker; pollSend commits the
/// outcome on the main thread with the same M4-P3 classification the old
/// synchronous path used. Identity guards (project/thread ids + turn id)
/// protect the commit against thread deletion or reset during the window.
pub const AcceptanceDispatch = struct {
    arena: std.heap.ArenaAllocator,
    project_id: []const u8,
    local_thread_id: []const u8,
    pref_path: []const u8,
    profile_id: []const u8,
    repository_id: []const u8,
    relative_cwd: ?[]const u8,
    runtime_id: ?[]const u8,
    turn_id: []const u8,
    prompt: []const u8,
    message_id: []const u8,
    params: AcceptanceTurnStartParams,
    transport: AcceptanceTransport = .local_worker,
    /// Arena-owned image payloads staged for remote upload (empty otherwise).
    upload_images: []const AcceptanceUploadImage = &.{},
    upload: AcceptanceUploadState = .{},
    /// Owned pre-submit rollback state; allocated with the state allocator.
    snapshot: InitialSendSnapshot,
    /// Submitted attachments move here when the visible composer clears.
    /// Keeping ownership in the dispatch makes rejection rollback infallible
    /// without adding allocations or file I/O to the submit path.
    submitted_image: ?ChatImageAttachment = null,
    submitted_extra_images: std.ArrayList(ChatImageAttachment) = .empty,
    /// False for a prompt that came over the desktop's socket: refused, it may
    /// fill an empty composer but never joins what the person typed.
    typed: bool = true,
    /// What the file of waiting messages says about this start.
    waiting_record: ?waiting_messages.Record = null,
    rpc_started_at_ms: i64 = 0,
    rpc_elapsed_ms: i64 = 0,
    outcome: AcceptanceOutcome = .ambiguous,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,

    fn takeSubmittedComposer(self: *AcceptanceDispatch, thread: *ChatThread) void {
        thread.clearDraft();
        self.submitted_image = thread.draft_image;
        thread.draft_image = null;
        std.mem.swap(std.ArrayList(ChatImageAttachment), &self.submitted_extra_images, &thread.draft_extra_images);
    }

    fn restoreSubmittedComposer(self: *AcceptanceDispatch, thread: *ChatThread) bool {
        // A background/MCP caller may have staged another draft while the
        // receipt was in flight. Never replace independently authored input.
        if (thread.currentDraft().len != 0 or thread.draftImageCount() != 0) return false;
        thread.setDraft(self.prompt);
        thread.draft_image = self.submitted_image;
        self.submitted_image = null;
        std.mem.swap(std.ArrayList(ChatImageAttachment), &thread.draft_extra_images, &self.submitted_extra_images);
        return true;
    }

    /// Puts the refused message at the head of the thread's list. False, with
    /// nothing changed, when memory is short.
    fn takeRefusedMessage(self: *AcceptanceDispatch, allocator: std.mem.Allocator, thread: *ChatThread) bool {
        const send_state = thread.send_state;
        send_state.mutex.lock();
        defer send_state.mutex.unlock();
        send_state.pending_followups.ensureUnusedCapacity(allocator, 1) catch return false;
        const image_count = self.submitted_extra_images.items.len + @intFromBool(self.submitted_image != null);
        var images: std.ArrayList(ChatImageAttachment) = std.ArrayList(ChatImageAttachment).initCapacity(allocator, image_count) catch return false;
        const prompt = allocator.dupe(u8, self.prompt) catch {
            images.deinit(allocator);
            return false;
        };
        if (self.submitted_image) |image| images.appendAssumeCapacity(image);
        self.submitted_image = null;
        images.appendSliceAssumeCapacity(self.submitted_extra_images.items);
        self.submitted_extra_images.clearRetainingCapacity();
        send_state.pending_followups.insertAssumeCapacity(0, .{
            .id = PendingFollowup.nextId(),
            .kind = .queue,
            .prompt = prompt,
            .images = images,
        });
        noteFollowupsChangedLocked(send_state);
        return true;
    }

    fn destroy(self: *AcceptanceDispatch, allocator: std.mem.Allocator) void {
        self.snapshot.deinit(allocator);
        if (self.submitted_image) |*image| image.deinit(allocator);
        for (self.submitted_extra_images.items) |*image| image.deinit(allocator);
        self.submitted_extra_images.deinit(allocator);
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

fn markThreadDraftMutation(self: anytype, thread: *ChatThread) void {
    self.markDirty();
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "lifecycle")) {
        thread.draft_mutation_generation = self.lifecycle.dirty_generation;
        thread.draft_mutation_ack_revision = 0;
    }
}

fn clearComposerForAcceptance(self: anytype, thread: *ChatThread, dispatch: *AcceptanceDispatch, selected: bool) void {
    dispatch.takeSubmittedComposer(thread);
    markThreadDraftMutation(self, thread);
    if (selected) self.resetComposerInputWidget();
}

/// The daemon refused the start, so the message goes back to the composer,
/// with everything that waited behind it.
fn restoreComposerAfterRejectedAcceptance(self: anytype, project_index: usize, thread: *ChatThread, dispatch: *AcceptanceDispatch) void {
    if (dispatch.typed) if (dispatch.takeRefusedMessage(self.allocator, thread)) {
        if (!returnFollowupsToComposer(self, project_index, thread)) self.setSidebarNotice("The message could not be sent. It waits above the composer.");
        return;
    };
    if (dispatch.restoreSubmittedComposer(thread)) noteComposerRefilled(self, project_index, thread);
    _ = returnFollowupsToComposer(self, project_index, thread);
}

fn acceptanceWorkerMain(dispatch: *AcceptanceDispatch) void {
    const alloc = std.heap.page_allocator;
    const started_ms = monotonicMs();
    const outcome: AcceptanceOutcome = blk: {
        if (dispatch.upload_images.len != 0) {
            dispatch.params.repository.attachments = uploadLocalChatImages(dispatch.arena.allocator(), dispatch.pref_path, dispatch.upload_images) catch |err| {
                // Staging failed before chat.turn.start: safe to restore the draft.
                dispatch.err = err;
                break :blk .rejected;
            };
        }
        const response = switch (dispatch.params) {
            .legacy_local => |params| daemon_client.requestAlloc(alloc, dispatch.pref_path, "chat.turn.start", params, 1),
            .repository => |params| daemon_client.requestAlloc(alloc, dispatch.pref_path, "chat.turn.start", params, 1),
        } catch |err| {
            break :blk classifyLocalAcceptanceFailure(alloc, dispatch, err);
        };
        defer alloc.free(response);
        ensureJsonRpcOk(alloc, response) catch |err| {
            break :blk classifyLocalAcceptanceFailure(alloc, dispatch, err);
        };
        break :blk .accepted;
    };
    dispatch.rpc_elapsed_ms = monotonicMs() - started_ms;
    dispatch.outcome = outcome;
    dispatch.done.store(true, .release);
}

/// Stage repository-local images using the same opaque attachment contract
/// as remote runtimes. Runs on the acceptance worker, never the render thread.
pub fn uploadLocalChatImages(allocator: std.mem.Allocator, pref_path: []const u8, images: []const AcceptanceUploadImage) ![]const []const u8 {
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    const deadline = monotonicMs() + REMOTE_ATTACHMENT_UPLOAD_TIMEOUT_MS;
    for (images) |image| {
        const created = try daemon_client.requestAlloc(temp, pref_path, "chat.attachment.create", .{ .mime = image.mime, .byte_size = image.bytes.len }, 1);
        const parsed = try std.json.parseFromSlice(std.json.Value, temp, created, .{});
        const result = jsonRpcResult(parsed.value) catch return error.RemoteAttachmentUploadFailed;
        if (result != .object) return error.RemoteAttachmentUploadFailed;
        const id = switch (result.object.get("attachment_id") orelse .null) {
            .string => |value| value,
            else => return error.RemoteAttachmentUploadFailed,
        };
        if (!headless.attachment_protocol.isValidAttachmentId(id)) return error.RemoteAttachmentUploadFailed;
        const max_chunk = jsonValueU64(result.object.get("max_chunk_bytes") orelse .null) orelse return error.RemoteAttachmentUploadFailed;
        const chunk_bytes: usize = @intCast(@min(max_chunk, 64 * 1024));
        if (chunk_bytes == 0) return error.RemoteAttachmentUploadFailed;
        var offset: usize = 0;
        while (offset < image.bytes.len) {
            if (monotonicMs() > deadline) return error.RemoteAttachmentUploadFailed;
            const bytes = image.bytes[offset..][0..@min(chunk_bytes, image.bytes.len - offset)];
            const buffer = try temp.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            const encoded = std.base64.standard.Encoder.encode(buffer, bytes);
            const appended = try daemon_client.requestAlloc(temp, pref_path, "chat.attachment.append", .{ .attachment_id = id, .offset = offset, .data = encoded }, 1);
            ensureJsonRpcOk(temp, appended) catch return error.RemoteAttachmentUploadFailed;
            offset += bytes.len;
        }
        const committed = try daemon_client.requestAlloc(temp, pref_path, "chat.attachment.commit", .{ .attachment_id = id }, 1);
        ensureJsonRpcOk(temp, committed) catch return error.RemoteAttachmentUploadFailed;
        try ids.append(temp, id);
    }
    const result = try allocator.alloc([]const u8, ids.items.len);
    var count: usize = 0;
    errdefer {
        for (result[0..count]) |id| allocator.free(id);
        allocator.free(result);
    }
    for (ids.items, result) |id, *owned| {
        owned.* = try allocator.dupe(u8, id);
        count += 1;
    }
    return result;
}

/// M4-P3 classification, unchanged from the synchronous path: a lost reply
/// can follow successful acceptance, so probe the exact idempotency key
/// before exposing a retry that could run twice. A daemon JSON-RPC error is
/// a confirmed rejection; anything else stays ambiguous.
fn classifyLocalAcceptanceFailure(alloc: std.mem.Allocator, dispatch: *AcceptanceDispatch, err: anyerror) AcceptanceOutcome {
    if (daemonChatTurnExistsRaw(alloc, dispatch.pref_path, dispatch.turn_id)) return .accepted;
    dispatch.err = err;
    return if (err == error.DaemonRequestFailed) .rejected else .ambiguous;
}

/// Records the remote error code (and `data.resource`, when tagged) so a
/// rejected remote send is diagnosable from logs, not just the UI message.
fn logRemoteTurnStartFailure(response_json: []const u8, err: anyerror) void {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, response_json, .{}) catch null;
    defer if (parsed) |value| value.deinit();
    const err_object: ?std.json.Value = if (parsed) |value| jsonObjectField(value.value, "error") else null;
    const data: ?std.json.Value = if (err_object) |value| jsonObjectField(value, "data") else null;
    const code = if (err_object) |value| jsonStringField(value, "code") else null;
    const resource = if (data) |value| jsonStringField(value, headless.protocol.ERROR_DATA_RESOURCE_KEY) else null;
    runtime_log.diagnostic("remote chat.turn.start failed err={s} code={s} resource={s}", .{
        @errorName(err),
        code orelse "none",
        resource orelse "none",
    });
}

fn jsonObjectField(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}

fn jsonStringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = jsonObjectField(value, key) orelse return null;
    return if (field == .string) field.string else null;
}

fn classifyRemoteAcceptanceResult(dispatch: *AcceptanceDispatch, result: *RuntimeService.RpcCallResult) AcceptanceOutcome {
    return switch (result.*) {
        .response => |response| blk: {
            ensureJsonRpcOk(std.heap.page_allocator, response.json) catch |err| {
                dispatch.err = if (response.failure_reason) |reason| remoteAcceptanceFailure(reason) else err;
                logRemoteTurnStartFailure(response.json, dispatch.err.?);
                break :blk if (err == error.DaemonRequestFailed) .rejected else .ambiguous;
            };
            break :blk .accepted;
        },
        .failed => {
            dispatch.err = error.RemoteRuntimeUnavailable;
            return .ambiguous;
        },
        .canceled => {
            dispatch.err = error.RemoteRuntimeRpcCanceled;
            return .ambiguous;
        },
    };
}

/// Read and validate every draft image for staged remote upload. Rejects
/// oversize, unreadable, or non-image files before anything is armed. The
/// canonical MIME comes from magic-byte sniffing, never from the local
/// attachment metadata, so desktop and daemon validation cannot disagree.
fn collectRemoteUploadImages(
    arena: std.mem.Allocator,
    thread: *const ChatThread,
    max_attachment_bytes: usize,
) ![]const AcceptanceUploadImage {
    var images: std.ArrayListUnmanaged(AcceptanceUploadImage) = .empty;
    try images.ensureTotalCapacity(arena, thread.draftImageCount());
    if (thread.draft_image) |image| {
        images.appendAssumeCapacity(try readRemoteUploadImage(arena, image.path, max_attachment_bytes));
    }
    for (thread.draft_extra_images.items) |image| {
        images.appendAssumeCapacity(try readRemoteUploadImage(arena, image.path, max_attachment_bytes));
    }
    return images.items;
}

fn readRemoteUploadImage(
    arena: std.mem.Allocator,
    path: []const u8,
    max_attachment_bytes: usize,
) !AcceptanceUploadImage {
    var threaded = std.Io.Threaded.init_single_threaded;
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        path,
        arena,
        .limited(max_attachment_bytes + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong, error.FileTooBig => return error.RemoteAttachmentTooLarge,
        else => return error.RemoteAttachmentUnreadable,
    };
    if (bytes.len > max_attachment_bytes) return error.RemoteAttachmentTooLarge;
    const mime = headless.attachment_protocol.sniffImageMime(bytes) orelse
        return error.RemoteAttachmentInvalid;
    return .{ .bytes = bytes, .mime = mime };
}

const RemoteUploadStep = enum { pending, failed };

/// Advance the staged-attachment chain one RPC at a time: create → append×N
/// → commit per image, then the final chat.turn.start (which flips the
/// transport to `.remote_rpc`). One in-flight user RPC per profile is a
/// manager invariant, so RuntimeRpcBusy simply retries on a later poll
/// bounded by the upload deadline. `service` is `anytype` (duck-typed
/// takeRpcResult/beginRpc) so regressions can drive the machine with a stub.
fn stepRemoteAttachmentUpload(dispatch: *AcceptanceDispatch, service: anytype) RemoteUploadStep {
    const up = &dispatch.upload;
    // Ticket ownership outranks the deadline: failing while Manager still
    // holds this dispatch's rpc_result would leave the profile's single RPC
    // slot pending forever (RuntimeRpcResultPending on every later RPC). The
    // transport bounds one in-flight RPC to seconds, so draining the ticket
    // first cannot extend the wait unboundedly; the upload deadline applies
    // between RPCs, including RuntimeRpcBusy retries.
    if (up.ticket) |ticket| {
        var result = service.takeRpcResult(ticket) catch |err| {
            // takeRpcResult errors invalidate the ticket slot-side.
            up.ticket = null;
            dispatch.err = err;
            return .failed;
        } orelse return .pending;
        defer result.deinit();
        up.ticket = null;
        if (monotonicMs() > up.deadline_ms) {
            dispatch.err = remoteUploadDeadlineError(up);
            return .failed;
        }
        return consumeRemoteUploadResponse(dispatch, &result);
    }
    if (monotonicMs() > up.deadline_ms) {
        dispatch.err = remoteUploadDeadlineError(up);
        return .failed;
    }
    return issueNextRemoteUploadRpc(dispatch, service);
}

fn remoteUploadDeadlineError(up: *const AcceptanceUploadState) anyerror {
    return if (up.busy_retry_only) error.RuntimeRpcBusy else error.RemoteAttachmentUploadFailed;
}

fn consumeRemoteUploadResponse(dispatch: *AcceptanceDispatch, result: *RuntimeService.RpcCallResult) RemoteUploadStep {
    const up = &dispatch.upload;
    const response = switch (result.*) {
        .response => |*response| response,
        .failed, .canceled => {
            dispatch.err = error.RemoteAttachmentUploadFailed;
            return .failed;
        },
    };
    const alloc = std.heap.page_allocator;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, response.json, .{}) catch |err| {
        dispatch.err = err;
        return .failed;
    };
    defer parsed.deinit();
    const rpc_result = jsonRpcResult(parsed.value) catch {
        dispatch.err = remoteAttachmentMethodFailure(response.failure_reason);
        return .failed;
    };
    switch (up.stage) {
        .create => {
            if (rpc_result != .object) {
                dispatch.err = error.RemoteAttachmentUploadFailed;
                return .failed;
            }
            const id = switch (rpc_result.object.get("attachment_id") orelse std.json.Value.null) {
                .string => |text| text,
                else => {
                    dispatch.err = error.RemoteAttachmentUploadFailed;
                    return .failed;
                },
            };
            if (!headless.attachment_protocol.isValidAttachmentId(id)) {
                dispatch.err = error.RemoteAttachmentUploadFailed;
                return .failed;
            }
            @memcpy(up.attachment_id[0..], id);
            up.attachment_id_set = true;
            if (rpc_result.object.get("max_chunk_bytes")) |value| {
                if (jsonValueU64(value)) |remote_chunk| {
                    if (remote_chunk != 0) up.chunk_bytes = @min(up.chunk_bytes, @as(usize, @intCast(remote_chunk)));
                }
            }
            up.sent_bytes = 0;
            up.stage = .append;
        },
        .append => {
            up.sent_bytes += up.pending_chunk_bytes;
            up.pending_chunk_bytes = 0;
            if (up.sent_bytes >= dispatch.upload_images[up.image_index].bytes.len) up.stage = .commit;
        },
        .commit => {
            const arena = dispatch.arena.allocator();
            const owned_id = arena.dupe(u8, up.attachment_id[0..]) catch |err| {
                dispatch.err = err;
                return .failed;
            };
            up.attachment_ids.append(arena, owned_id) catch |err| {
                dispatch.err = err;
                return .failed;
            };
            up.attachment_id_set = false;
            up.image_index += 1;
            up.sent_bytes = 0;
            up.stage = if (up.image_index < dispatch.upload_images.len) .create else .start_turn;
        },
        // chat.turn.start responses are consumed by the `.remote_rpc` path.
        .start_turn => unreachable,
    }
    return .pending;
}

fn issueNextRemoteUploadRpc(dispatch: *AcceptanceDispatch, service: anytype) RemoteUploadStep {
    const up = &dispatch.upload;
    switch (up.stage) {
        .create => {
            const image = dispatch.upload_images[up.image_index];
            up.ticket = service.beginRpc(dispatch.profile_id, "chat.attachment.create", .{
                .mime = image.mime,
                .byte_size = image.bytes.len,
            }) catch |err| return remoteUploadBeginFailure(dispatch, err);
        },
        .append => {
            const image = dispatch.upload_images[up.image_index];
            const remaining = image.bytes.len - up.sent_bytes;
            const chunk_len = @min(remaining, up.chunk_bytes);
            const chunk = image.bytes[up.sent_bytes..][0..chunk_len];
            const alloc = std.heap.page_allocator;
            const encoded_buf = alloc.alloc(u8, std.base64.standard.Encoder.calcSize(chunk_len)) catch |err| {
                dispatch.err = err;
                return .failed;
            };
            defer alloc.free(encoded_buf);
            const data = std.base64.standard.Encoder.encode(encoded_buf, chunk);
            const ticket = service.beginRpc(dispatch.profile_id, "chat.attachment.append", .{
                .attachment_id = up.attachment_id[0..],
                .offset = up.sent_bytes,
                .data = data,
            }) catch |err| return remoteUploadBeginFailure(dispatch, err);
            up.pending_chunk_bytes = chunk_len;
            up.ticket = ticket;
        },
        .commit => {
            up.ticket = service.beginRpc(dispatch.profile_id, "chat.attachment.commit", .{
                .attachment_id = up.attachment_id[0..],
            }) catch |err| return remoteUploadBeginFailure(dispatch, err);
        },
        .start_turn => {
            dispatch.params.repository.attachments = up.attachment_ids.items;
            dispatch.rpc_started_at_ms = monotonicMs();
            const ticket = service.beginRpc(dispatch.profile_id, "chat.turn.start", dispatch.params.repository) catch |err|
                return remoteUploadBeginFailure(dispatch, err);
            dispatch.transport = .{ .remote_rpc = .{ .ticket = ticket } };
        },
    }
    return .pending;
}

fn remoteUploadBeginFailure(dispatch: *AcceptanceDispatch, err: anyerror) RemoteUploadStep {
    // The single-RPC-per-profile slot is busy (heartbeat or token refresh);
    // retry on a later poll within the upload deadline.
    if (err == error.RuntimeRpcBusy) return .pending;
    dispatch.err = err;
    return .failed;
}

/// Errors from the chat.attachment.* methods themselves (staging capacity,
/// expired/unknown ids, mime rejection) classify as `.unknown` in Manager;
/// map those to the explicit upload failure so the composer restore message
/// is accurate, while genuinely specific reasons keep their dedicated arm.
fn remoteAttachmentMethodFailure(failure_reason: ?RuntimeService.FailureReason) anyerror {
    const reason = failure_reason orelse return error.RemoteAttachmentUploadFailed;
    const mapped = remoteAcceptanceFailure(reason);
    return if (mapped == error.DaemonRequestFailed) error.RemoteAttachmentUploadFailed else mapped;
}

fn remoteAcceptanceFailure(reason: RuntimeService.FailureReason) anyerror {
    return switch (reason) {
        .workspace_binding_missing => error.RemoteWorkspaceBindingMissing,
        .provider_unavailable => error.RemoteProviderUnavailable,
        .provider_not_authenticated => error.RemoteProviderNotAuthenticated,
        else => error.DaemonRequestFailed,
    };
}

test "remote acceptance distinguishes accepted rejected and transport ambiguity" {
    const allocator = std.testing.allocator;
    var dispatch: AcceptanceDispatch = undefined;
    dispatch.err = null;

    var accepted: RuntimeService.RpcCallResult = .{ .response = .{
        .allocator = allocator,
        .json = try allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"accepted\":true}}"),
    } };
    defer accepted.deinit();
    try std.testing.expectEqual(AcceptanceOutcome.accepted, classifyRemoteAcceptanceResult(&dispatch, &accepted));

    var rejected: RuntimeService.RpcCallResult = .{ .response = .{
        .allocator = allocator,
        .json = try allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":\"invalid_params\",\"message\":\"rejected\"}}"),
        .failure_reason = .workspace_binding_missing,
    } };
    defer rejected.deinit();
    try std.testing.expectEqual(AcceptanceOutcome.rejected, classifyRemoteAcceptanceResult(&dispatch, &rejected));
    try std.testing.expectEqual(error.RemoteWorkspaceBindingMissing, dispatch.err.?);

    var ambiguous: RuntimeService.RpcCallResult = .{ .failed = .network };
    try std.testing.expectEqual(AcceptanceOutcome.ambiguous, classifyRemoteAcceptanceResult(&dispatch, &ambiguous));
}

test "upload step drains an owned ticket before the deadline can fail the dispatch" {
    const StubService = struct {
        result: ?RuntimeService.RpcCallResult = null,
        outstanding: bool = false,
        takes: usize = 0,
        begins: usize = 0,
        pub fn takeRpcResult(self: *@This(), _: RuntimeService.RpcTicket) !?RuntimeService.RpcCallResult {
            self.takes += 1;
            if (self.outstanding) return null;
            defer self.result = null;
            return self.result;
        }
        pub fn beginRpc(self: *@This(), _: []const u8, _: []const u8, _: anytype) !RuntimeService.RpcTicket {
            self.begins += 1;
            return .{ .id = 99 };
        }
    };

    // Completed result + expired deadline: the ticket is drained first, so
    // Manager's single rpc_result slot never leaks RuntimeRpcResultPending.
    var stub: StubService = .{ .result = .{ .failed = .network } };
    var dispatch: AcceptanceDispatch = undefined;
    dispatch.err = null;
    dispatch.upload = .{ .ticket = .{ .id = 7 }, .deadline_ms = 0 };
    try std.testing.expectEqual(RemoteUploadStep.failed, stepRemoteAttachmentUpload(&dispatch, &stub));
    try std.testing.expectEqual(@as(usize, 1), stub.takes);
    try std.testing.expect(dispatch.upload.ticket == null);
    try std.testing.expectEqual(error.RemoteAttachmentUploadFailed, dispatch.err.?);
    try std.testing.expectEqual(@as(usize, 0), stub.begins);

    // Outstanding ticket: the dispatch stays pending past the deadline and
    // keeps ticket ownership; the bounded transport ends the wait, not this
    // timer, so the deadline never abandons a live ticket.
    stub = .{ .outstanding = true };
    dispatch.err = null;
    dispatch.upload = .{ .ticket = .{ .id = 8 }, .deadline_ms = 0 };
    try std.testing.expectEqual(RemoteUploadStep.pending, stepRemoteAttachmentUpload(&dispatch, &stub));
    try std.testing.expect(dispatch.upload.ticket != null);
    try std.testing.expectEqual(@as(usize, 0), stub.begins);
    try std.testing.expect(dispatch.err == null);

    // No ticket outstanding: an expired deadline fails before issuing RPCs.
    stub = .{};
    dispatch.err = null;
    dispatch.upload = .{ .deadline_ms = 0 };
    try std.testing.expectEqual(RemoteUploadStep.failed, stepRemoteAttachmentUpload(&dispatch, &stub));
    try std.testing.expectEqual(@as(usize, 0), stub.begins);
    try std.testing.expectEqual(error.RemoteAttachmentUploadFailed, dispatch.err.?);

    // Plain-send busy retry: running out of time reports the busy RPC slot,
    // not an attachment upload failure.
    stub = .{};
    dispatch.err = null;
    dispatch.upload = .{ .stage = .start_turn, .busy_retry_only = true, .deadline_ms = 0 };
    try std.testing.expectEqual(RemoteUploadStep.failed, stepRemoteAttachmentUpload(&dispatch, &stub));
    try std.testing.expectEqual(@as(usize, 0), stub.begins);
    try std.testing.expectEqual(error.RuntimeRpcBusy, dispatch.err.?);
}

/// Stages daemon acceptance for a just-appended user row without blocking the
/// event thread. The pending send is armed before worker spawn; after a
/// successful spawn the composer clears immediately and this dispatch owns
/// its attachments until the receipt is classified. Spawn errors mean nothing
/// was sent, so the caller may treat them as confirmed-safe failures.
pub fn dispatchDaemonAcceptance(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    prompt: []const u8,
    execution_route: ChatExecutionRoute,
    snapshot: *InitialSendSnapshot,
    selected_target: bool,
) !void {
    const page_alloc = std.heap.page_allocator;
    const project = &self.project_controller.projects.items[project_index];
    const now_ms = unixTimestampMs();

    const dispatch = try page_alloc.create(AcceptanceDispatch);
    errdefer page_alloc.destroy(dispatch);
    dispatch.* = .{
        .arena = std.heap.ArenaAllocator.init(page_alloc),
        .project_id = "",
        .local_thread_id = "",
        .pref_path = "",
        .profile_id = "",
        .repository_id = "",
        .relative_cwd = null,
        .runtime_id = null,
        .turn_id = "",
        .prompt = "",
        .message_id = "",
        .params = undefined,
        .snapshot = .{ .message_count = 0, .committed = true, .last_activity_at = 0, .title = null },
    };
    errdefer dispatch.arena.deinit();
    const arena = dispatch.arena.allocator();

    // Remote routes with attachments: read + validate every local image now,
    // before anything is armed, so capability gaps, oversize files, and
    // unreadable/invalid images reject with the draft untouched. The bytes
    // live in the dispatch arena and upload through the poll loop.
    if (execution_route == .remote and thread.draftImageCount() != 0) {
        const service = runtimeServiceFromState(self) orelse return error.RuntimeServiceUnavailable;
        const runtime_snapshot = service.snapshot(execution_route.remote.profile_id) orelse
            return error.RuntimeServiceUnavailable;
        if (!runtime_snapshot.chat_attachment_capable) return error.RemoteAttachmentsUnsupported;
        if (runtime_snapshot.max_attachment_bytes == 0 or runtime_snapshot.max_request_bytes == 0)
            return error.RemoteAttachmentsUnsupported;
        // Enforce the shared per-turn cap before reading any file so an
        // over-limit draft rejects visibly instead of staging a set the
        // daemon claim would deterministically refuse.
        if (thread.draftImageCount() > headless.attachment_protocol.MAX_ATTACHMENTS_PER_TURN)
            return error.RemoteAttachmentTooMany;
        dispatch.upload_images = try collectRemoteUploadImages(
            arena,
            thread,
            // The portable cap is the smallest per-image size every audited
            // provider harness ingests; the runtime's advertised limit can
            // only tighten it further.
            @min(runtime_snapshot.max_attachment_bytes, headless.attachment_protocol.MAX_PORTABLE_ATTACHMENT_BYTES),
        );
        dispatch.upload.chunk_bytes =
            headless.attachment_protocol.maxAppendChunkBytes(runtime_snapshot.max_request_bytes);
        // Zero means the advertised request limit cannot carry any append
        // chunk: reject before arming instead of spinning a no-progress loop.
        if (dispatch.upload.chunk_bytes == 0) return error.RemoteAttachmentsUnsupported;
    }

    if (execution_route == .repository_local and thread.draftImageCount() != 0) {
        if (thread.draftImageCount() > headless.attachment_protocol.MAX_ATTACHMENTS_PER_TURN)
            return error.RemoteAttachmentTooMany;
        dispatch.upload_images = try collectRemoteUploadImages(arena, thread, headless.attachment_protocol.MAX_PORTABLE_ATTACHMENT_BYTES);
    }

    const turn_id = try std.fmt.allocPrint(arena, "gui:{s}:{s}:{d}", .{ project.id, thread.local_thread_id, now_ms });
    // Stable client identity for the staged user row at acceptance (M4-P3);
    // the daemon keys the durable message by this id.
    const message_id = try std.fmt.allocPrint(arena, "gui-msg:{s}:{s}:{d}", .{ project.id, thread.local_thread_id, now_ms });
    const cursor_model_params_json: ?[]const u8 = if (thread.provider == .cursor) try self.cursorModelParamsJsonAlloc(arena, thread) else null;

    dispatch.project_id = try arena.dupe(u8, project.id);
    dispatch.local_thread_id = try arena.dupe(u8, thread.local_thread_id);
    dispatch.turn_id = turn_id;
    dispatch.prompt = try arena.dupe(u8, prompt);
    dispatch.message_id = message_id;
    const selected = thread.selectedRuntimeRoute();
    dispatch.profile_id = try arena.dupe(u8, selected.profile_id);
    dispatch.repository_id = try arena.dupe(u8, selected.repository_id);
    dispatch.relative_cwd = if (selected.relative_cwd) |cwd| try arena.dupe(u8, cwd) else null;
    dispatch.runtime_id = switch (execution_route) {
        .remote => |route| try arena.dupe(u8, route.runtime_id.?),
        .legacy_local, .repository_local => null,
    };

    const provider_thread_id = if (thread.provider_thread_id) |thread_id| try arena.dupe(u8, thread_id) else null;
    const thread_title = try arena.dupe(u8, thread.title);
    const model_ref = try arena.dupe(u8, self.shownModelRef(thread));
    const reasoning_effort: ?[]const u8 = if (thread.reasoning_effort) |effort| @tagName(effort) else null;
    const reasoning_variant = if (daemonReasoningVariant(thread.provider, thread.opencode_reasoning_variant)) |variant| try arena.dupe(u8, variant) else null;
    // The daemon appends the machine Companion's persona itself, so every
    // client gets it; the GUI sends no extra orchestration context.
    const orchestration_note: ?[]const u8 = null;

    switch (execution_route) {
        .legacy_local => {
            dispatch.pref_path = try arena.dupe(u8, self.storage.pref_path);
            var image_paths: std.ArrayListUnmanaged([]const u8) = .empty;
            var wire_images: std.ArrayListUnmanaged(AcceptanceWireAttachment) = .empty;
            const draft_image_count = thread.draftImageCount();
            try image_paths.ensureTotalCapacity(arena, draft_image_count);
            try wire_images.ensureTotalCapacity(arena, draft_image_count);
            if (thread.draft_image) |image| {
                const path = try arena.dupe(u8, image.path);
                image_paths.appendAssumeCapacity(path);
                wire_images.appendAssumeCapacity(.{ .path = path, .mime = try arena.dupe(u8, image.mime), .byte_size = image.byte_size });
            }
            for (thread.draft_extra_images.items) |image| {
                const path = try arena.dupe(u8, image.path);
                image_paths.appendAssumeCapacity(path);
                wire_images.appendAssumeCapacity(.{ .path = path, .mime = try arena.dupe(u8, image.mime), .byte_size = image.byte_size });
            }
            dispatch.params = .{ .legacy_local = .{
                .turn_id = turn_id,
                .workspace_id = dispatch.project_id,
                .local_thread_id = dispatch.local_thread_id,
                .provider = @tagName(harnessProviderForDbProvider(thread.provider)),
                .harness = @tagName(thread.harness),
                .project_path = try arena.dupe(u8, project.path),
                .prompt = dispatch.prompt,
                .image_paths = image_paths.items,
                .images = wire_images.items,
                .provider_thread_id = provider_thread_id,
                .thread_title = thread_title,
                .model_ref = model_ref,
                .reasoning_effort = reasoning_effort,
                .opencode_reasoning_variant = reasoning_variant,
                .cursor_model_params_json = cursor_model_params_json,
                .fast_mode = thread.fast_mode == .on,
                .access_mode = @tagName(thread.access_mode),
                .cwd = if (thread.cwd) |cwd| try arena.dupe(u8, cwd) else null,
                .message_id = message_id,
                .orchestration_note = orchestration_note,
            } };
        },
        .repository_local, .remote => {
            dispatch.params = .{ .repository = .{
                .turn_id = turn_id,
                .workspace_id = dispatch.project_id,
                .local_thread_id = dispatch.local_thread_id,
                .repository_id = dispatch.repository_id,
                .relative_cwd = dispatch.relative_cwd,
                .provider = @tagName(harnessProviderForDbProvider(thread.provider)),
                .harness = @tagName(thread.harness),
                .prompt = dispatch.prompt,
                .provider_thread_id = provider_thread_id,
                .thread_title = thread_title,
                .model_ref = model_ref,
                .reasoning_effort = reasoning_effort,
                .opencode_reasoning_variant = reasoning_variant,
                .cursor_model_params_json = cursor_model_params_json,
                .fast_mode = thread.fast_mode == .on,
                .access_mode = @tagName(thread.access_mode),
                .message_id = message_id,
                .orchestration_note = orchestration_note,
                .require_provider_ready = switch (execution_route) {
                    .remote => true,
                    .legacy_local, .repository_local => false,
                },
            } };
            switch (execution_route) {
                .repository_local => dispatch.pref_path = try arena.dupe(u8, self.storage.pref_path),
                .remote => {},
                .legacy_local => unreachable,
            }
        },
    }

    try self.chat_controller.acceptance_dispatches.ensureUnusedCapacity(page_alloc, 1);
    const send_state_turn_id = try page_alloc.dupe(u8, turn_id);

    // Everything below is infallible until the spawn; the send is armed with
    // acceptance_pending so tail polling, steer/stop, and follow-up queueing
    // hold off until the receipt commits.
    armSendStateForDaemonTurn(self, thread, send_state_turn_id, true);
    dispatch.snapshot = snapshot.*;
    snapshot.title = null;
    self.chat_controller.acceptance_dispatches.appendAssumeCapacity(dispatch);
    // From here on a crash can no longer tell whether the message ran.
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) waiting_messages.noteStarting(self, thread, dispatch);

    const launch_error: ?anyerror = switch (execution_route) {
        .legacy_local, .repository_local => blk: {
            dispatch.worker = std.Thread.spawn(.{}, acceptanceWorkerMain, .{dispatch}) catch |err| break :blk err;
            break :blk null;
        },
        .remote => |route| blk: {
            const service = runtimeServiceFromState(self) orelse break :blk error.RuntimeServiceUnavailable;
            if (dispatch.upload_images.len != 0) {
                // Uploads are issued from the poll loop so a busy heartbeat
                // RPC retries instead of failing the send at arm time.
                dispatch.rpc_started_at_ms = monotonicMs();
                dispatch.upload.deadline_ms = monotonicMs() + REMOTE_ATTACHMENT_UPLOAD_TIMEOUT_MS;
                dispatch.transport = .remote_upload;
                break :blk null;
            }
            const params = switch (dispatch.params) {
                .repository => |value| value,
                .legacy_local => unreachable,
            };
            dispatch.rpc_started_at_ms = monotonicMs();
            const ticket = service.beginRpc(route.profile_id, "chat.turn.start", params) catch |err| {
                if (err != error.RuntimeRpcBusy) break :blk err;
                // A heartbeat or token refresh holds the profile's single RPC
                // slot. Nothing was sent, so retry from the poll loop instead
                // of failing the send.
                dispatch.upload.stage = .start_turn;
                dispatch.upload.busy_retry_only = true;
                dispatch.upload.deadline_ms = monotonicMs() + REMOTE_TURN_START_BUSY_TIMEOUT_MS;
                dispatch.transport = .remote_upload;
                break :blk null;
            };
            dispatch.transport = .{ .remote_rpc = .{ .ticket = ticket } };
            break :blk null;
        },
    };
    if (launch_error) |err| {
        // Nothing was sent: un-arm and hand rollback state back to the caller.
        _ = self.chat_controller.acceptance_dispatches.pop();
        disarmSendStateAfterFailedDispatch(self, thread);
        snapshot.* = dispatch.snapshot;
        dispatch.snapshot = .{ .message_count = 0, .committed = true, .last_activity_at = 0, .title = null };
        // The allocation and arena errdefers own cleanup on this error path.
        // The snapshot is back with the caller; composer ownership has not moved.
        // The message is back with the caller, who puts it in its place first.
        if (dispatch.waiting_record != null) waiting_messages.noteBehind(self);
        return err;
    }
    // Once the worker exists, submission is visibly complete. Clear the
    // composer immediately instead of holding its text/images hostage to a
    // potentially slow daemon receipt. The dispatch owns the attachments for
    // rejection rollback, so this remains infallible and non-blocking.
    clearComposerForAcceptance(self, thread, dispatch, selected_target);
}

fn disarmSendStateAfterFailedDispatch(self: anytype, thread: *ChatThread) void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    send_state.status = .idle;
    send_state.daemon_owned = false;
    send_state.acceptance_pending = false;
    if (send_state.daemon_turn_id) |turn_id| {
        std.heap.page_allocator.free(turn_id);
        send_state.daemon_turn_id = null;
    }
    self.chat_controller.finishSend();
}

/// Drains completed acceptance workers and commits their outcomes on the
/// main thread. Runs from pollSend ahead of the has-pending gate's per-thread
/// polling so a rejected acceptance still tears the armed send down.
pub fn pollAcceptanceDispatches(self: anytype) bool {
    var changed = false;
    var index: usize = 0;
    while (index < self.chat_controller.acceptance_dispatches.items.len) {
        const dispatch = self.chat_controller.acceptance_dispatches.items[index];
        switch (dispatch.transport) {
            .local_worker => {
                if (!dispatch.done.load(.acquire)) {
                    index += 1;
                    continue;
                }
                if (dispatch.worker) |worker| {
                    worker.join();
                    dispatch.worker = null;
                }
            },
            .remote_upload => {
                if (runtimeServiceFromState(self)) |service| {
                    switch (stepRemoteAttachmentUpload(dispatch, service)) {
                        .pending => {
                            index += 1;
                            continue;
                        },
                        .failed => {
                            // chat.turn.start was never issued, so this is a
                            // confirmed rejection: rollback + visible failure.
                            dispatch.rpc_elapsed_ms = monotonicMs() - dispatch.rpc_started_at_ms;
                            dispatch.outcome = .rejected;
                        },
                    }
                } else {
                    // The runtime service vanished mid-upload. The chain can
                    // never progress without it, so waiting here would bypass
                    // the upload deadline forever; chat.turn.start was never
                    // issued, so reject visibly and restore draft + images.
                    dispatch.err = error.RuntimeServiceUnavailable;
                    dispatch.rpc_elapsed_ms = monotonicMs() - dispatch.rpc_started_at_ms;
                    dispatch.outcome = .rejected;
                }
            },
            .remote_rpc => |remote| {
                const service = runtimeServiceFromState(self) orelse {
                    index += 1;
                    continue;
                };
                var result = service.takeRpcResult(remote.ticket) catch |err| {
                    dispatch.err = err;
                    dispatch.outcome = .ambiguous;
                    dispatch.rpc_elapsed_ms = monotonicMs() - dispatch.rpc_started_at_ms;
                    _ = self.chat_controller.acceptance_dispatches.swapRemove(index);
                    changed = settleAcceptanceDispatch(self, dispatch) or changed;
                    continue;
                } orelse {
                    index += 1;
                    continue;
                };
                defer result.deinit();
                dispatch.rpc_elapsed_ms = monotonicMs() - dispatch.rpc_started_at_ms;
                dispatch.outcome = classifyRemoteAcceptanceResult(dispatch, &result);
            },
        }
        _ = self.chat_controller.acceptance_dispatches.swapRemove(index);
        changed = settleAcceptanceDispatch(self, dispatch) or changed;
    }
    return changed;
}

fn settleAcceptanceDispatch(self: anytype, dispatch: *AcceptanceDispatch) bool {
    defer dispatch.destroy(self.allocator);
    const changed = commitAcceptanceDispatch(self, dispatch);
    if (dispatch.waiting_record != null) saveWaitingMessages(self);
    return changed;
}

/// Applies one acceptance outcome with the synchronous path's M4-P3 safety:
/// accepted retains the staged message id and the optimistic composer clear;
/// confirmed rejection restores the pre-submit state and submitted composer;
/// ambiguous keeps the stable turn armed and leaves the composer clear. Tail
/// reconciliation probes that exact id after reconnect; no submit path can
/// replay while the unresolved send remains pending.
/// A remote machine without this workspace (`RemoteWorkspaceBindingMissing`)
/// gets the workspace setup card in place of the failure row
/// (docs/multi-machine-workspaces.md). The state declines when the machine
/// cannot attach, which keeps today's row. The restored draft is untouched.
fn openSetupCardForRejectedSend(self: anytype, thread: *ChatThread, dispatch: *const AcceptanceDispatch) bool {
    if (comptime !@hasDecl(std.meta.Child(@TypeOf(self)), "openWorkspaceSetupCardForSend")) return false;
    const err = dispatch.err orelse return false;
    if (err != error.RemoteWorkspaceBindingMissing) return false;
    return self.openWorkspaceSetupCardForSend(dispatch.project_id, thread.local_thread_id, dispatch.profile_id);
}

const DispatchedThread = struct { project_index: usize, thread: *ChatThread, thread_index: ?usize };

/// The chat a start belongs to. Another device may have archived it since;
/// its message is still the person's. `thread_index` is null then.
fn dispatchedThread(self: anytype, dispatch: *const AcceptanceDispatch) ?DispatchedThread {
    const projects = self.project_controller.projects.items;
    if (self.projectThreadIndexByLocalId(dispatch.project_id, dispatch.local_thread_id)) |open| return .{
        .project_index = open.project_index,
        .thread = &projects[open.project_index].threads.items[open.thread_index],
        .thread_index = open.thread_index,
    };
    for (projects, 0..) |*project, project_index| {
        if (!std.mem.eql(u8, project.id, dispatch.project_id)) continue;
        for (project.archived_threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, dispatch.local_thread_id)) return .{
                .project_index = project_index,
                .thread = thread,
                .thread_index = null,
            };
        }
    }
    return null;
}

pub fn commitAcceptanceDispatch(self: anytype, dispatch: *AcceptanceDispatch) bool {
    const resolved = dispatchedThread(self, dispatch) orelse {
        if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) waiting_messages.keepUnansweredStart(self, dispatch);
        return false;
    };
    const project = &self.project_controller.projects.items[resolved.project_index];
    const thread = resolved.thread;
    const send_state = thread.send_state;
    // Issue chips sent with this message link only once the daemon accepted
    // the turn; every other outcome drops them (a failed link never fails
    // the send).
    var issue_turn_accepted = false;
    defer {
        if (comptime @hasField(std.meta.Child(@TypeOf(self)), "issues")) {
            issue_controller.noteIssueTurnSettled(self, dispatch.local_thread_id, issue_turn_accepted);
        }
    }

    send_state.mutex.lock();
    const turn_matches = if (send_state.daemon_turn_id) |turn_id| std.mem.eql(u8, turn_id, dispatch.turn_id) else false;
    const armed = send_state.acceptance_pending and send_state.status == .pending and send_state.daemon_owned and turn_matches;
    if (!armed) {
        // The send was reset/aborted during the window. Drop the outcome; an
        // accepted daemon turn stays discoverable through reattach flows.
        send_state.mutex.unlock();
        return false;
    }
    const selected_route = thread.selectedRuntimeRoute();
    const route_matches = std.mem.eql(u8, selected_route.profile_id, dispatch.profile_id) and
        std.mem.eql(u8, selected_route.repository_id, dispatch.repository_id) and
        optionalRouteTextEql(selected_route.relative_cwd, dispatch.relative_cwd) and
        (if (dispatch.runtime_id) |expected_runtime_id|
            if (thread.pinnedRuntimeRoute()) |pinned|
                pinned.runtime_id == null or std.mem.eql(u8, pinned.runtime_id.?, expected_runtime_id)
            else
                true
        else
            true);
    if (!route_matches) {
        send_state.acceptance_pending = false;
        send_state.status = .idle;
        send_state.daemon_owned = false;
        if (send_state.daemon_turn_id) |turn_id| {
            std.heap.page_allocator.free(turn_id);
            send_state.daemon_turn_id = null;
        }
        send_state.mutex.unlock();
        self.chat_controller.finishSend();
        _ = returnFollowupsToComposer(self, resolved.project_index, thread);
        self.appendInitialSendFailure(thread, ambiguousInitialSendFailureMessage());
        return true;
    }
    if (dispatch.runtime_id) |runtime_id| {
        if (dispatch.outcome == .accepted or dispatch.outcome == .ambiguous) {
            thread.pinRuntimeRoute(self.allocator, runtime_id) catch |err| {
                log.err("failed to pin accepted remote chat route: {s}", .{@errorName(err)});
                dispatch.err = err;
                dispatch.outcome = .ambiguous;
            };
        }
    }
    send_state.acceptance_pending = false;
    const preserve_remote_ambiguity = dispatch.outcome == .ambiguous and dispatch.runtime_id != null;
    if (dispatch.outcome == .rejected or (dispatch.outcome == .ambiguous and !preserve_remote_ambiguity)) {
        send_state.status = .idle;
        send_state.daemon_owned = false;
        if (send_state.daemon_turn_id) |turn_id| {
            std.heap.page_allocator.free(turn_id);
            send_state.daemon_turn_id = null;
        }
    }
    send_state.mutex.unlock();

    const selected = resolved.project_index == self.project_controller.selected_index and
        resolved.thread_index != null and resolved.thread_index.? == project.currentThreadIndex();
    switch (dispatch.outcome) {
        .accepted => {
            issue_turn_accepted = true;
            if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "markSidebarReviewed")) {
                if (resolved.thread_index) |thread_index| {
                    self.markSidebarReviewed(resolved.project_index, thread_index, self.sidebarReviewAt(resolved.project_index, thread_index));
                }
            }
            if (dispatch.runtime_id == null) thread.lockRuntimeRoute();
            // M4-P4: retain the acceptance-staged client id on the user row
            // so the persistence flush carries the identity instead of
            // re-minting a positional `snap-msg-{i}` for it.
            if (thread.messages.items.len > 0) {
                const user_row = &thread.messages.items[thread.messages.items.len - 1];
                if (user_row.role == .user and user_row.message_id == null and std.mem.eql(u8, user_row.body, dispatch.prompt)) {
                    user_row.message_id = self.allocator.dupe(u8, dispatch.message_id) catch null;
                }
            }
            runtime_log.trace("chat submit accepted daemon_start_ms={d} thread_messages={d}", .{
                dispatch.rpc_elapsed_ms,
                thread.messages.items.len,
            });
        },
        .rejected => {
            self.chat_controller.finishSend();
            dispatch.snapshot.restore(self, thread);
            restoreComposerAfterRejectedAcceptance(self, resolved.project_index, thread, dispatch);
            if (!openSetupCardForRejectedSend(self, thread, dispatch)) {
                self.appendInitialSendFailure(thread, initialSendStartFailureMessage(dispatch.err orelse error.DaemonRequestFailed));
            }
            project.invalidateSidebarThreadCache();
            if (selected) self.requestTranscriptScrollToBottom();
            self.flushDirtyBlocking();
        },
        .ambiguous => {
            if (!preserve_remote_ambiguity) {
                // Preserve the established Local behavior: end accounting,
                // keep the staged row, and require an explicit user retry.
                if (dispatch.runtime_id == null) thread.lockRuntimeRoute();
                self.chat_controller.finishSend();
                // This one may have started and stays in the transcript; what
                // waited behind it certainly did not.
                _ = returnFollowupsToComposer(self, resolved.project_index, thread);
                self.appendInitialSendFailure(thread, ambiguousInitialSendFailureMessage());
                project.invalidateSidebarThreadCache();
                if (selected) self.requestTranscriptScrollToBottom();
                self.flushDirtyBlocking();
                return true;
            }
            // The daemon may already have accepted durable work. Locking is
            // the fail-closed side of that uncertainty. Keep the original
            // daemon_turn_id pending so reconnect tails probe the idempotency
            // key; no submit path can replay while this state is armed.
            self.setSidebarNotice("Reconnecting to confirm the submitted message; Verde will not resend it.");
        },
    }
    return true;
}

pub fn beginSendForThread(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    prompt: []const u8,
) !void {
    try self.ensureSessionDaemon();
    return self.beginSendForThreadWithReadyDaemon(project_index, thread, prompt);
}

fn beginSendForThreadWithImages(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    prompt: []const u8,
    images: []const ChatImageAttachment,
) !void {
    try self.ensureSessionDaemon();
    return beginSendForThreadWithReadyDaemonImages(self, project_index, thread, prompt, images);
}

pub fn beginSendForThreadWithReadyDaemon(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    prompt: []const u8,
) !void {
    return beginSendForThreadWithReadyDaemonImages(self, project_index, thread, prompt, null);
}

fn beginSendForThreadWithReadyDaemonImages(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    prompt: []const u8,
    images: ?[]const ChatImageAttachment,
) !void {
    const page_alloc = std.heap.page_allocator;
    const now_ms = unixTimestampMs();
    const project_id = self.project_controller.projects.items[project_index].id;
    const turn_id = try std.fmt.allocPrint(page_alloc, "gui:{s}:{s}:{d}", .{ project_id, thread.local_thread_id, now_ms });
    errdefer page_alloc.free(turn_id);
    // Stable client identity for the staged user row at acceptance (M4-P3).
    // Lives only for the RPC; the daemon keys the durable message by this id.
    const message_id = try std.fmt.allocPrint(self.allocator, "gui-msg:{s}:{s}:{d}", .{ project_id, thread.local_thread_id, now_ms });
    defer self.allocator.free(message_id);
    const cursor_model_params_json = if (thread.provider == .cursor) try self.cursorModelParamsJsonAlloc(page_alloc, thread) else null;
    defer if (cursor_model_params_json) |params| page_alloc.free(params);

    // The daemon response is owned by self.allocator (startDaemonChatTurn ->
    // daemon_client.requestAlloc); freeing it with page_alloc trips
    // PageAllocator's alignment safety check and crashes the send.
    // Ordering: await the chat.turn.start acceptance receipt before the GUI
    // marks the send pending / clears the draft (caller). Staging SQLite runs
    // on the worker after the RPC returns (never under lockDaemon).
    const response: ?[]u8 = self.startDaemonChatTurn(
        project_index,
        thread,
        prompt,
        cursor_model_params_json,
        turn_id,
        message_id,
        images,
    ) catch |err| recovered: {
        // A lost reply can follow successful acceptance. Probe this exact
        // idempotency key before exposing a retry that could run twice.
        if (!self.daemonChatTurnExists(turn_id)) return err;
        break :recovered null;
    };
    defer if (response) |owned| self.allocator.free(owned);
    if (response) |json| {
        ensureJsonRpcOk(self.allocator, json) catch |err| {
            if (!self.daemonChatTurnExists(turn_id)) return err;
        };
    }

    // M4-P4 fix: retain the acceptance-staged client id on the user row the
    // caller just appended. The ledger's user_message_id references exactly
    // this value, so the persistence flush now carries the identity instead
    // of re-minting a positional `snap-msg-{i}` for it.
    if (thread.messages.items.len > 0) {
        const user_row = &thread.messages.items[thread.messages.items.len - 1];
        if (user_row.role == .user and user_row.message_id == null and std.mem.eql(u8, user_row.body, prompt)) {
            user_row.message_id = self.allocator.dupe(u8, message_id) catch null;
        }
    }

    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "markSidebarReviewed")) {
        if (self.projectThreadIndexByLocalId(project_id, thread.local_thread_id)) |target| {
            self.markSidebarReviewed(project_index, target.thread_index, self.sidebarReviewAt(project_index, target.thread_index));
        }
    }
    armSendStateForDaemonTurn(self, thread, turn_id, false);
}

/// Resets a thread's send_state into a freshly-armed pending daemon turn and
/// increments the pending-send count. Takes ownership of the page-allocated
/// `turn_id`. `acceptance_pending` marks an async chat.turn.start receipt
/// still in flight (7.5); the synchronous path passes false.
fn armSendStateForDaemonTurn(self: anytype, thread: *ChatThread, turn_id: []u8, acceptance_pending: bool) void {
    const page_alloc = std.heap.page_allocator;
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    send_state.status = .pending;
    send_state.started_at_ms = unixTimestampMs();
    send_state.result = null;
    send_state.error_message = null;
    send_state.provider = thread.provider;
    if (send_state.provisional_provider_thread_id) |thread_id| {
        page_alloc.free(thread_id);
        send_state.provisional_provider_thread_id = null;
    }
    if (send_state.active_turn_id) |active_turn_id| {
        page_alloc.free(active_turn_id);
        send_state.active_turn_id = null;
    }
    if (send_state.daemon_turn_id) |old_turn_id| {
        page_alloc.free(old_turn_id);
        send_state.daemon_turn_id = null;
    }
    send_state.daemon_turn_id = turn_id;
    send_state.daemon_last_seq = 0;
    send_state.daemon_last_poll_ms = -1;
    send_state.daemon_owned = true;
    send_state.acceptance_pending = acceptance_pending;
    send_state.daemon_tail_fail_count = 0;
    send_state.thinking = false;
    send_state.thinking_cleared_at_ms = 0;
    send_state.partial_text.clearRetainingCapacity();
    resetStreamRevealLocked(send_state);
    freePendingTimelineEventsLocked(page_alloc, &send_state.pending_events);
    freePendingDiffFilesLocked(page_alloc, &send_state.pending_diff_files);
    send_state.pending_diff_has_turn_snapshot = false;
    freePendingApprovalLocked(page_alloc, &send_state.pending_approval);
    send_state.ui_revision = 1;
    send_state.polled_ui_revision = 0;
    // Reset the working-seconds tracker so the first pending poll forces
    // a render and seeds the visible "Working - 0:00" label.
    send_state.polled_working_seconds = -1;
    send_state.approval_decision = null;
    send_state.stop_requested = false;
    send_state.stop_signal_sent = false;
    send_state.worker = null;
    self.chat_controller.beginSend();
}

pub fn beginSendDraft(self: anytype, prompt: []const u8) !void {
    _ = self.providerExecutionTargetForProjectThread(
        self.project_controller.selected_index,
        self.currentThread(),
        self.currentThread().draftImageCount(),
    ) orelse return;
    return self.beginSendForThread(self.project_controller.selected_index, self.currentThreadMutable(), prompt);
}

pub fn ensureSessionDaemon(self: anytype) !void {
    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const exe_path = try std.process.executablePathAlloc(threaded.io(), self.allocator);
    defer self.allocator.free(exe_path);
    // Submit path runs on the SDL event thread: use the budgeted interactive
    // probe (~250ms) so Enter never freezes the UI behind a busy daemon. A
    // busy-but-alive daemon passes; chat.turn.start then carries the full
    // request deadline plus its idempotent lost-reply recovery.
    try daemon_client.ensureDaemonInteractive(self.allocator, self.storage.pref_path, exe_path);
}

pub fn startDaemonChatTurn(
    self: anytype,
    project_index: usize,
    thread: *const ChatThread,
    prompt: []const u8,
    cursor_model_params_json: ?[]const u8,
    turn_id: []const u8,
    message_id: []const u8,
    image_override: ?[]const ChatImageAttachment,
) ![]u8 {
    // Wire shape for the additive `images` param: real metadata the GUI
    // already holds, so the daemon can stage the durable user row without
    // inventing mime/byte_size. `image_paths` stays as the legacy mirror.
    const WireAttachment = struct { path: []const u8, mime: []const u8, byte_size: u64 };
    var image_paths: std.ArrayList([]const u8) = .empty;
    defer image_paths.deinit(self.allocator);
    var wire_images: std.ArrayList(WireAttachment) = .empty;
    defer wire_images.deinit(self.allocator);
    if (image_override) |images| {
        for (images) |image| {
            try image_paths.append(self.allocator, image.path);
            try wire_images.append(self.allocator, .{ .path = image.path, .mime = image.mime, .byte_size = image.byte_size });
        }
    } else {
        if (thread.draft_image) |image| {
            try image_paths.append(self.allocator, image.path);
            try wire_images.append(self.allocator, .{ .path = image.path, .mime = image.mime, .byte_size = image.byte_size });
        }
        for (thread.draft_extra_images.items) |image| {
            try image_paths.append(self.allocator, image.path);
            try wire_images.append(self.allocator, .{ .path = image.path, .mime = image.mime, .byte_size = image.byte_size });
        }
    }

    return daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.start", .{
        .turn_id = turn_id,
        .workspace_id = self.project_controller.projects.items[project_index].id,
        .local_thread_id = thread.local_thread_id,
        .provider = @tagName(harnessProviderForDbProvider(thread.provider)),
        .harness = @tagName(thread.harness),
        .project_path = self.project_controller.projects.items[project_index].path,
        .prompt = prompt,
        .image_paths = image_paths.items,
        .images = wire_images.items,
        .provider_thread_id = if (thread.provider_thread_id) |thread_id| thread_id else null,
        .thread_title = thread.title,
        .model_ref = self.shownModelRef(thread),
        .reasoning_effort = if (thread.reasoning_effort) |effort| @tagName(effort) else null,
        .opencode_reasoning_variant = daemonReasoningVariant(thread.provider, thread.opencode_reasoning_variant),
        .cursor_model_params_json = cursor_model_params_json,
        .fast_mode = thread.fast_mode == .on,
        .access_mode = @tagName(thread.access_mode),
        .cwd = if (thread.cwd) |cwd| @as(?[]const u8, cwd) else null,
        // Additive M4 param: stages this stable id at acceptance (daemon worker).
        .message_id = message_id,
    }, 1);
}

pub fn daemonChatTurnExists(self: anytype, turn_id: []const u8) bool {
    return daemonChatTurnExistsRaw(self.allocator, self.storage.pref_path, turn_id);
}

/// Standalone lost-reply probe (no state), callable from acceptance workers.
fn daemonChatTurnExistsRaw(allocator: std.mem.Allocator, pref_path: []const u8, turn_id: []const u8) bool {
    const response = daemon_client.requestAlloc(allocator, pref_path, "chat.turn.tail", .{
        .turn_id = turn_id,
        .after_seq = 0,
        .max_bytes = DAEMON_CHAT_TAIL_PAGE_BYTES,
    }, 2) catch return false;
    defer allocator.free(response);
    ensureJsonRpcOk(allocator, response) catch return false;
    return true;
}

fn daemonReasoningVariant(provider: Provider, variant: ?[:0]const u8) ?[:0]const u8 {
    return switch (provider) {
        .opencode, .cursor => variant,
        .codex, .claude, .pi, .fx, .antigravity, .grok, .muse, .custom_acp => null,
    };
}

pub fn cancelDaemonChatTurn(self: anytype, turn_id: []const u8, via_agent: bool) !void {
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.cancel", .{ .turn_id = turn_id, .via_agent = via_agent }, 3);
    defer self.allocator.free(response);
    try ensureJsonRpcOk(self.allocator, response);
}

pub fn approveDaemonChatTurn(self: anytype, turn_id: []const u8, call_id: []const u8, decision: provider_types.ApprovalDecision) !void {
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.approve", .{
        .turn_id = turn_id,
        .call_id = call_id,
        .decision = @tagName(decision),
    }, 4);
    defer self.allocator.free(response);
    if (approvalGone(self.allocator, response)) return error.ApprovalGone;
    try ensureJsonRpcOk(self.allocator, response);
}

pub fn allowRestDaemonChatTurn(self: anytype, turn_id: []const u8, call_id: []const u8, offer: []const u8) !void {
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.allow_rest", .{
        .turn_id = turn_id,
        .call_id = call_id,
        .offer = offer,
    }, 4);
    defer self.allocator.free(response);
    if (approvalErrorCode(self.allocator, response, "too_early")) return error.TooEarly;
    if (approvalGone(self.allocator, response)) return error.ApprovalGone;
    try ensureJsonRpcOk(self.allocator, response);
}

pub fn askAgainDaemonChatTurn(self: anytype, turn_id: []const u8) !void {
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.ask_again", .{
        .turn_id = turn_id,
    }, 4);
    defer self.allocator.free(response);
    try ensureJsonRpcOk(self.allocator, response);
}

fn approvalErrorCode(allocator: std.mem.Allocator, response: []const u8, expected: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const err = parsed.value.object.get("error") orelse return false;
    if (err != .object) return false;
    return std.mem.eql(u8, jsonValueString(err.object.get("code") orelse .null) orelse "", expected);
}

/// The daemon refused an answer because that request is no longer the one waiting.
fn approvalGone(allocator: std.mem.Allocator, response: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const err = parsed.value.object.get("error") orelse return false;
    if (err != .object) return false;
    return std.mem.eql(u8, jsonValueString(err.object.get("code") orelse .null) orelse "", headless.protocol.ERR_NOT_FOUND);
}

pub fn consumeDaemonChatTurn(self: anytype, turn_id: ?[]u8) void {
    const owned_turn_id = turn_id orelse return;
    const allocator = std.heap.page_allocator;
    const args = allocator.create(CompletedTurnConsumeArgs) catch {
        allocator.free(owned_turn_id);
        return;
    };
    args.* = .{
        .turn_id = owned_turn_id,
        .pref_path = allocator.dupe(u8, self.storage.pref_path) catch {
            allocator.free(owned_turn_id);
            allocator.destroy(args);
            return;
        },
    };
    const worker = std.Thread.spawn(.{}, consumeCompletedDaemonTurn, .{args}) catch {
        args.deinit();
        return;
    };
    worker.detach();
}

const CompletedTurnConsumeArgs = struct {
    pref_path: []u8,
    turn_id: []u8,

    fn deinit(self: *CompletedTurnConsumeArgs) void {
        const allocator = std.heap.page_allocator;
        allocator.free(self.pref_path);
        allocator.free(self.turn_id);
        allocator.destroy(self);
    }
};

// A retention hint must not hold up the SDL thread. Like snapshot consume
// workers, this owns its arguments and never accesses AppState after dispatch.
fn consumeCompletedDaemonTurn(args: *CompletedTurnConsumeArgs) void {
    defer args.deinit();
    const allocator = std.heap.page_allocator;
    const response = daemon_client.requestAlloc(allocator, args.pref_path, "chat.turn.consume", .{ .turn_id = args.turn_id }, 5) catch |err| {
        log.warn("failed to consume daemon chat turn: {s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(response);
    _ = terminalConsumeDisposition(response) catch |err| {
        log.warn("invalid completed chat turn consume result: {s}", .{@errorName(err)});
        return;
    };
}

fn consumeDaemonChatTurnForThread(self: anytype, thread: *const ChatThread, turn_id: ?[]u8) void {
    if (!threadUsesRemoteRuntime(thread)) return self.consumeDaemonChatTurn(turn_id);
    // Remote consume is only a retention hint and is not part of the first
    // routed-chat slice. Never send the remote turn id to the local socket.
    if (turn_id) |owned_turn_id| std.heap.page_allocator.free(owned_turn_id);
}

/// Reattach still-live daemon turns during launch. Terminal reconciliation
/// stays on the asynchronous composite-snapshot path.
pub fn restoreDaemonChatTurnsOnLaunch(self: anytype) void {
    // Startup must stay bounded when no compatible daemon is reachable. The
    // cursor worker will retry through its ordinary composite-snapshot loop.
    const response = daemon_client.requestAllocWithTimeout(
        self.allocator,
        self.storage.pref_path,
        "chat.turn.list",
        .{},
        6,
        500,
    ) catch return;
    defer self.allocator.free(response);
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, response, .{}) catch return;
    defer parsed.deinit();
    const result = jsonRpcResult(parsed.value) catch return;
    if (result != .object) return;
    const turns = result.object.get("turns") orelse return;
    if (turns != .array) return;
    for (turns.array.items) |turn_value| {
        if (turn_value != .object) continue;
        const workspace_id = jsonValueString(turn_value.object.get("workspace_id") orelse .null) orelse continue;
        const local_thread_id = jsonValueString(turn_value.object.get("local_thread_id") orelse .null) orelse continue;
        const turn_id = jsonValueString(turn_value.object.get("turn_id") orelse .null) orelse continue;
        const status = jsonValueString(turn_value.object.get("status") orelse .null) orelse "running";
        const thread = self.threadByLocalId(workspace_id, local_thread_id) orelse continue;

        if (std.mem.eql(u8, status, "completed") or
            std.mem.eql(u8, status, "failed") or
            std.mem.eql(u8, status, "aborted")) continue;

        // Still-live turns: re-attach and resume tail from seq 0.
        const send_state = thread.send_state;
        send_state.mutex.lock();
        if (send_state.status == .idle and !send_state.daemon_owned) {
            send_state.status = .pending;
            send_state.started_at_ms = unixTimestampMs();
            send_state.provider = thread.provider;
            send_state.daemon_turn_id = std.heap.page_allocator.dupe(u8, turn_id) catch null;
            send_state.daemon_last_seq = 0;
            send_state.daemon_last_poll_ms = -1;
            send_state.daemon_owned = send_state.daemon_turn_id != null;
            send_state.ui_revision +%= 1;
            if (send_state.daemon_owned) self.chat_controller.beginSend();
        }
        send_state.mutex.unlock();
    }
}

/// Bounded main-thread half of cursor reconciliation. Blocking list/get work
/// lives on the cursor worker; this only attaches live turns carried by the
/// owned composite snapshot. Terminal rows are already in its durable half.
pub fn applyDaemonChatTurnsSnapshot(self: anytype, turns: []const headless.store.TurnRecord) !void {
    return applyDaemonChatTurnsSnapshotWithAllocator(self, turns, std.heap.page_allocator);
}

fn applyDaemonChatTurnsSnapshotWithAllocator(
    self: anytype,
    turns: []const headless.store.TurnRecord,
    attachment_allocator: std.mem.Allocator,
) !void {
    const PlannedAttachment = struct {
        send_state: *SendState,
        turn_id: ?[]u8,
        started_at_ms: i64,
        provider: Provider,
    };
    var planned: std.ArrayList(PlannedAttachment) = .empty;
    defer {
        for (planned.items) |attachment| {
            if (attachment.turn_id) |turn_id| attachment_allocator.free(turn_id);
        }
        planned.deinit(attachment_allocator);
    }
    for (turns) |turn| {
        if (std.mem.eql(u8, turn.status, "completed") or
            std.mem.eql(u8, turn.status, "failed") or
            std.mem.eql(u8, turn.status, "aborted")) continue;
        const thread = self.threadByLocalId(turn.workspace_id, turn.local_thread_id) orelse continue;
        const send_state = thread.send_state;
        send_state.mutex.lock();
        const eligible = send_state.status == .idle and !send_state.daemon_owned;
        send_state.mutex.unlock();
        if (!eligible) continue;
        const owned_turn_id = try attachment_allocator.dupe(u8, turn.turn_id);
        planned.append(attachment_allocator, .{
            .send_state = send_state,
            .turn_id = owned_turn_id,
            .started_at_ms = turn.started_at_ms,
            .provider = thread.provider,
        }) catch |err| {
            attachment_allocator.free(owned_turn_id);
            return err;
        };
    }
    for (planned.items) |*attachment| {
        const send_state = attachment.send_state;
        send_state.mutex.lock();
        if (send_state.status == .idle and !send_state.daemon_owned) {
            send_state.status = .pending;
            send_state.started_at_ms = attachment.started_at_ms;
            send_state.provider = attachment.provider;
            send_state.daemon_turn_id = attachment.turn_id;
            attachment.turn_id = null;
            send_state.daemon_last_seq = 0;
            send_state.daemon_last_poll_ms = -1;
            send_state.daemon_owned = true;
            send_state.ui_revision +%= 1;
            self.chat_controller.beginSend();
        }
        send_state.mutex.unlock();
    }
}

const TerminalTurnConsumeArgs = struct {
    pref_path: []u8,
    turn_id: []u8,
    reservation_key: []u8,
};

const TerminalConsumeStatus = enum { in_flight, completed, not_found };
const TerminalConsumeState = struct {
    status: TerminalConsumeStatus = .in_flight,
};
const TerminalConsumeDisposition = enum { accepted, not_found };
var terminal_consume_mutex: std.atomic.Mutex = .unlocked;
var terminal_consume_turns: std.StringHashMapUnmanaged(TerminalConsumeState) = .empty;

fn lockTerminalConsumes() void {
    while (!terminal_consume_mutex.tryLock()) std.atomic.spinLoopHint();
}

fn terminalConsumeKeyAlloc(pref_path: []const u8, instance_nonce: []const u8, turn_id: []const u8) ?[]u8 {
    return std.fmt.allocPrint(
        std.heap.page_allocator,
        "{s}\x1f{s}\x1f{s}",
        .{ pref_path, instance_nonce, turn_id },
    ) catch null;
}

fn reserveTerminalConsume(pref_path: []const u8, instance_nonce: []const u8, turn_id: []const u8) ?[]u8 {
    const key = terminalConsumeKeyAlloc(pref_path, instance_nonce, turn_id) orelse return null;
    lockTerminalConsumes();
    defer terminal_consume_mutex.unlock();
    if (terminal_consume_turns.contains(key)) {
        std.heap.page_allocator.free(key);
        return null;
    }
    terminal_consume_turns.put(std.heap.page_allocator, key, .{}) catch {
        std.heap.page_allocator.free(key);
        return null;
    };
    return std.heap.page_allocator.dupe(u8, key) catch {
        if (terminal_consume_turns.fetchRemove(key)) |entry| std.heap.page_allocator.free(entry.key);
        return null;
    };
}

fn finishTerminalConsume(reservation_key: []const u8, disposition: ?TerminalConsumeDisposition) void {
    lockTerminalConsumes();
    defer terminal_consume_mutex.unlock();
    if (disposition) |value| {
        if (terminal_consume_turns.getPtr(reservation_key)) |state| state.* = switch (value) {
            .accepted => .{ .status = .completed },
            .not_found => .{ .status = .not_found },
        };
    } else if (terminal_consume_turns.fetchRemove(reservation_key)) |entry| {
        std.heap.page_allocator.free(entry.key);
    }
}

fn pruneCompletedTerminalConsumes(
    pref_path: []const u8,
    instance_nonce: []const u8,
    turns: []const headless.store.TurnRecord,
) void {
    const pref_prefix = std.fmt.allocPrint(std.heap.page_allocator, "{s}\x1f", .{pref_path}) catch return;
    defer std.heap.page_allocator.free(pref_prefix);
    const instance_prefix = std.fmt.allocPrint(std.heap.page_allocator, "{s}\x1f{s}\x1f", .{ pref_path, instance_nonce }) catch return;
    defer std.heap.page_allocator.free(instance_prefix);
    lockTerminalConsumes();
    defer terminal_consume_mutex.unlock();
    while (true) {
        var stale_key: ?[]const u8 = null;
        var iterator = terminal_consume_turns.iterator();
        while (iterator.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, pref_prefix)) continue;
            if (!std.mem.startsWith(u8, entry.key_ptr.*, instance_prefix)) {
                stale_key = entry.key_ptr.*;
                break;
            }
            if (entry.value_ptr.status == .in_flight) continue;
            const turn_id = entry.key_ptr.*[instance_prefix.len..];
            var present = false;
            for (turns) |turn| {
                if (std.mem.eql(u8, turn_id, turn.turn_id)) {
                    present = true;
                    break;
                }
            }
            // A not_found response is still a completed consume reservation:
            // retain it while the same daemon instance continues advertising
            // the record. Only disappearance or instance replacement releases
            // the key, preventing a two-refresh consume loop.
            if (!present) {
                stale_key = entry.key_ptr.*;
                break;
            }
        }
        const key = stale_key orelse return;
        const removed = terminal_consume_turns.fetchRemove(key) orelse continue;
        std.heap.page_allocator.free(removed.key);
    }
}

fn terminalConsumeDisposition(response: []const u8) !TerminalConsumeDisposition {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDaemonResponse;
    if (parsed.value.object.get("error")) |error_value| {
        if (error_value != .object) return error.InvalidDaemonResponse;
        const code = jsonValueString(error_value.object.get("code") orelse .null) orelse return error.InvalidDaemonResponse;
        if (std.mem.eql(u8, code, "not_found")) return .not_found;
        return error.DaemonRequestFailed;
    }
    const result = parsed.value.object.get("result") orelse return error.InvalidDaemonResponse;
    if (result != .object) return error.InvalidDaemonResponse;
    const accepted = result.object.get("accepted") orelse return error.InvalidDaemonResponse;
    if (accepted != .bool or !accepted.bool) return error.InvalidDaemonResponse;
    return .accepted;
}

fn consumeReconciledTerminalTurn(args: *TerminalTurnConsumeArgs) void {
    defer {
        std.heap.page_allocator.free(args.pref_path);
        std.heap.page_allocator.free(args.turn_id);
        std.heap.page_allocator.free(args.reservation_key);
        std.heap.page_allocator.destroy(args);
    }
    const response = daemon_client.requestAlloc(
        std.heap.page_allocator,
        args.pref_path,
        "chat.turn.consume",
        .{ .turn_id = args.turn_id },
        6,
    ) catch |err| {
        log.warn("failed to consume reconciled chat turn {s}: {s}", .{ args.turn_id, @errorName(err) });
        finishTerminalConsume(args.reservation_key, null);
        return;
    };
    defer std.heap.page_allocator.free(response);
    const disposition = terminalConsumeDisposition(response) catch |err| {
        log.warn("invalid consume result for reconciled chat turn {s}: {s}", .{ args.turn_id, @errorName(err) });
        finishTerminalConsume(args.reservation_key, null);
        return;
    };
    if (disposition == .not_found) {
        log.debug("reconciled chat turn {s} was already consumed", .{args.turn_id});
    }
    finishTerminalConsume(args.reservation_key, disposition);
}

/// Move a reattached runtime send to the durable terminal state carried by a
/// composite snapshot. Projection replacement preserves live SendState by
/// thread identity, so reconnect must retire that state by turn identity too.
/// Returns true when the turn is still attached to a live send; the caller
/// must then leave retention to that send's tail path.
fn reconcileAttachedTerminalTurn(thread: *ChatThread, turn: headless.store.TurnRecord) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (send_state.status != .pending or !send_state.daemon_owned) return false;
    const attached_turn_id = send_state.daemon_turn_id orelse return false;
    if (!std.mem.eql(u8, attached_turn_id, turn.turn_id)) return false;

    if (std.mem.eql(u8, turn.status, "completed")) {
        // The reply text only travels on the tail page. A composite refresh
        // carrying the committed turn can land before that final tail
        // response (it did whenever the commit refresh raced the tail: the
        // send went idle with no result, the reply never appeared, and the
        // prompt sat at the bottom of the pane). Leave the send pending so
        // the tail delivers the completion with its result.
        runtime_log.trace(
            "terminal snapshot left attached turn={s} thread={s} to its tail",
            .{ turn.turn_id, thread.local_thread_id },
        );
        return true;
    } else if (std.mem.eql(u8, turn.status, "failed") or std.mem.eql(u8, turn.status, "interrupted")) {
        var failure_buf: [96]u8 = undefined;
        const fallback = if (std.mem.eql(u8, turn.status, "interrupted"))
            "The daemon restarted before the provider reply completed."
        else
            providerNotice(&failure_buf, thread.provider, "request failed.", "Provider request failed.");
        if (send_state.error_message) |old| std.heap.page_allocator.free(old);
        send_state.error_message = std.heap.page_allocator.dupe(
            u8,
            turn.error_message orelse fallback,
        ) catch null;
        send_state.status = .failed;
    } else if (std.mem.eql(u8, turn.status, "aborted")) {
        send_state.status = .aborted;
    } else return true;
    send_state.ui_revision +%= 1;
    return true;
}

/// Bounded reconnect presentation for terminal rows already carried by the
/// cursor worker. Failure status/error is shown locally; retention cleanup is
/// dispatched asynchronously so the SDL frame performs no daemon I/O.
pub fn reconcileTerminalDaemonChatTurnsSnapshot(self: anytype, turns: []const headless.store.TurnRecord) void {
    const instance_nonce = self.storage.currentInstanceNonceAlloc(std.heap.page_allocator) catch return;
    defer std.heap.page_allocator.free(instance_nonce);
    pruneCompletedTerminalConsumes(self.storage.pref_path, instance_nonce, turns);
    for (turns) |turn| {
        const terminal = std.mem.eql(u8, turn.status, "completed") or
            std.mem.eql(u8, turn.status, "failed") or
            std.mem.eql(u8, turn.status, "aborted") or
            std.mem.eql(u8, turn.status, "interrupted");
        if (!terminal) continue;
        const thread = retryAdoptionThreadByLocalId(self, turn.workspace_id, turn.local_thread_id) orelse continue;
        // An attached send's tail path reports the terminal state and
        // consumes the turn itself; a consume spawned here would race that
        // final tail poll into not_found.
        if (reconcileAttachedTerminalTurn(thread, turn)) continue;
        if (std.mem.eql(u8, turn.status, "failed")) {
            log.warn(
                "chat turn {s} failed while the GUI was closed: {s}",
                .{ turn.turn_id, turn.error_message orelse "Provider request failed." },
            );
            self.setSidebarNotice("A chat reply failed while Verde was closed.");
        }
        const reservation_key = reserveTerminalConsume(self.storage.pref_path, instance_nonce, turn.turn_id) orelse continue;
        const args = std.heap.page_allocator.create(TerminalTurnConsumeArgs) catch {
            finishTerminalConsume(reservation_key, null);
            std.heap.page_allocator.free(reservation_key);
            continue;
        };
        args.* = .{
            .pref_path = std.heap.page_allocator.dupe(u8, self.storage.pref_path) catch {
                std.heap.page_allocator.destroy(args);
                finishTerminalConsume(reservation_key, null);
                std.heap.page_allocator.free(reservation_key);
                continue;
            },
            .turn_id = undefined,
            .reservation_key = reservation_key,
        };
        args.turn_id = std.heap.page_allocator.dupe(u8, turn.turn_id) catch {
            std.heap.page_allocator.free(args.pref_path);
            std.heap.page_allocator.destroy(args);
            finishTerminalConsume(reservation_key, null);
            std.heap.page_allocator.free(reservation_key);
            continue;
        };
        const worker = std.Thread.spawn(.{}, consumeReconciledTerminalTurn, .{args}) catch {
            finishTerminalConsume(reservation_key, null);
            std.heap.page_allocator.free(args.pref_path);
            std.heap.page_allocator.free(args.turn_id);
            std.heap.page_allocator.free(args.reservation_key);
            std.heap.page_allocator.destroy(args);
            continue;
        };
        worker.detach();
    }
}

/// Production teardown for process-global repair and consume reservations.
/// Detached consume workers own their request arguments; a late completion
/// safely observes that its reservation was already removed.
pub fn deinitProcessGlobalState(pref_path: []const u8) void {
    deinitAdoptionRepairs();
    const prefix = std.fmt.allocPrint(std.heap.page_allocator, "{s}\x1f", .{pref_path}) catch return;
    defer std.heap.page_allocator.free(prefix);
    lockTerminalConsumes();
    defer terminal_consume_mutex.unlock();
    while (true) {
        var iterator = terminal_consume_turns.iterator();
        var found: ?[]const u8 = null;
        while (iterator.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, prefix)) {
                found = entry.key_ptr.*;
                break;
            }
        }
        const key = found orelse break;
        const removed = terminal_consume_turns.fetchRemove(key) orelse continue;
        std.heap.page_allocator.free(removed.key);
    }
    if (terminal_consume_turns.count() == 0) {
        terminal_consume_turns.deinit(std.heap.page_allocator);
        terminal_consume_turns = .empty;
    }
}

test "launch reconciliation reattaches a live daemon turn once" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "restored live turn");
    defer thread.deinit(allocator);
    allocator.free(thread.local_thread_id);
    thread.local_thread_id = try allocator.dupeSentinel(u8, "thread-restored", 0);
    thread.provider = .cursor;
    const AttachState = struct {
        chat_controller: State = .{},
        thread: *ChatThread,

        fn threadByLocalId(self: *@This(), workspace_id: []const u8, local_thread_id: []const u8) ?*ChatThread {
            if (!std.mem.eql(u8, workspace_id, "ws-restored")) return null;
            if (!std.mem.eql(u8, local_thread_id, self.thread.local_thread_id)) return null;
            return self.thread;
        }
    };
    var state: AttachState = .{ .thread = &thread };
    const turns = [_]headless.store.TurnRecord{.{
        .turn_id = "turn-restored",
        .workspace_id = "ws-restored",
        .local_thread_id = "thread-restored",
        .status = "running",
        .started_at_ms = 42,
        .provider = "cursor",
    }};

    try applyDaemonChatTurnsSnapshotWithAllocator(&state, &turns, std.heap.page_allocator);
    try std.testing.expectEqual(SendStatus.pending, thread.send_state.status);
    try std.testing.expectEqualStrings("turn-restored", thread.send_state.daemon_turn_id.?);
    try std.testing.expect(thread.send_state.daemon_owned);
    try std.testing.expectEqual(@as(usize, 1), state.chat_controller.pending_send_count);

    try applyDaemonChatTurnsSnapshotWithAllocator(&state, &turns, std.heap.page_allocator);
    try std.testing.expectEqual(@as(usize, 1), state.chat_controller.pending_send_count);
}

test "terminal snapshot retires only its matching reattached send" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "restored terminal turn");
    defer thread.deinit(allocator);
    const send_state = thread.send_state;
    send_state.status = .pending;
    send_state.daemon_owned = true;
    send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "turn-restored");

    try std.testing.expect(!reconcileAttachedTerminalTurn(&thread, .{
        .turn_id = "turn-other",
        .workspace_id = "ws-restored",
        .local_thread_id = "thread-restored",
        .status = "aborted",
        .started_at_ms = 1,
        .provider = "codex",
    }));
    try std.testing.expectEqual(SendStatus.pending, send_state.status);

    // A committed turn stays with its tail: the reply text only arrives
    // on the final tail page, so retiring here would drop it.
    try std.testing.expect(reconcileAttachedTerminalTurn(&thread, .{
        .turn_id = "turn-restored",
        .workspace_id = "ws-restored",
        .local_thread_id = "thread-restored",
        .status = "completed",
        .started_at_ms = 1,
        .provider = "codex",
    }));
    try std.testing.expectEqual(SendStatus.pending, send_state.status);
    try std.testing.expectEqual(@as(u64, 0), send_state.ui_revision);

    try std.testing.expect(reconcileAttachedTerminalTurn(&thread, .{
        .turn_id = "turn-restored",
        .workspace_id = "ws-restored",
        .local_thread_id = "thread-restored",
        .status = "aborted",
        .started_at_ms = 1,
        .provider = "codex",
    }));
    try std.testing.expectEqual(SendStatus.aborted, send_state.status);
    try std.testing.expectEqual(@as(u64, 1), send_state.ui_revision);
}

test "M5-P4 reconnect consume deduplicates and validates accepted or not_found" {
    defer {
        lockTerminalConsumes();
        defer terminal_consume_mutex.unlock();
        var iterator = terminal_consume_turns.iterator();
        while (iterator.next()) |entry| std.heap.page_allocator.free(entry.key_ptr.*);
        terminal_consume_turns.deinit(std.heap.page_allocator);
        terminal_consume_turns = .empty;
    }
    const reservation = reserveTerminalConsume("/profile-a", "nonce-a", "turn-consume").?;
    defer std.heap.page_allocator.free(reservation);
    try std.testing.expect(reserveTerminalConsume("/profile-a", "nonce-a", "turn-consume") == null);
    try std.testing.expectEqual(
        TerminalConsumeDisposition.accepted,
        try terminalConsumeDisposition("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"accepted\":true}}"),
    );
    finishTerminalConsume(reservation, .accepted);
    try std.testing.expect(reserveTerminalConsume("/profile-a", "nonce-a", "turn-consume") == null);
    try std.testing.expectEqual(
        TerminalConsumeDisposition.not_found,
        try terminalConsumeDisposition("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"not_found\",\"message\":\"gone\"}}"),
    );
    try std.testing.expectError(
        error.InvalidDaemonResponse,
        terminalConsumeDisposition("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"accepted\":false}}"),
    );
    const turns = [_]headless.store.TurnRecord{.{
        .turn_id = "turn-consume",
        .workspace_id = "ws",
        .local_thread_id = "thread",
        .status = "completed",
        .started_at_ms = 1,
        .provider = "codex",
    }};
    pruneCompletedTerminalConsumes("/profile-a", "nonce-b", &turns);
    const restarted = reserveTerminalConsume("/profile-a", "nonce-b", "turn-consume").?;
    defer std.heap.page_allocator.free(restarted);
    finishTerminalConsume(restarted, .not_found);
    pruneCompletedTerminalConsumes("/profile-a", "nonce-b", &turns);
    try std.testing.expect(reserveTerminalConsume("/profile-a", "nonce-b", "turn-consume") == null);
    pruneCompletedTerminalConsumes("/profile-a", "nonce-b", &turns);
    try std.testing.expect(reserveTerminalConsume("/profile-a", "nonce-b", "turn-consume") == null);
    pruneCompletedTerminalConsumes("/profile-a", "nonce-b", &.{});
    const retried = reserveTerminalConsume("/profile-a", "nonce-b", "turn-consume").?;
    defer std.heap.page_allocator.free(retried);
    finishTerminalConsume(retried, null);
}

pub fn threadByLocalId(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) ?*ChatThread {
    for (self.project_controller.projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return thread;
        }
    }
    return null;
}

pub const ProjectThreadIndex = struct {
    project_index: usize,
    thread_index: usize,
};

fn sendStateNeedsPoll(thread: *const ChatThread) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    return send_state.status != .idle;
}

fn activeSendRefsValid(self: anytype) bool {
    const refs = self.chat_controller.active_send_refs.items;
    if (refs.len != self.chat_controller.pending_send_count) return false;
    for (refs) |ref| {
        if (ref.project_index >= self.project_controller.projects.items.len) return false;
        const project = &self.project_controller.projects.items[ref.project_index];
        if (ref.thread_index >= project.threads.items.len) return false;
        if (project.threads.items[ref.thread_index].send_state != ref.send_state) return false;
    }
    return true;
}

fn rebuildActiveSendRefs(self: anytype) !void {
    const refs = &self.chat_controller.active_send_refs;
    refs.clearRetainingCapacity();
    errdefer refs.clearRetainingCapacity();
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (!sendStateNeedsPoll(thread)) continue;
            try refs.append(self.allocator, .{
                .project_index = project_index,
                .thread_index = thread_index,
                .send_state = thread.send_state,
            });
        }
    }
    self.chat_controller.pending_send_count = refs.items.len;
}

fn titleStateNeedsPoll(thread: *const ChatThread) bool {
    const title_state = thread.title_generation_state;
    title_state.mutex.lock();
    defer title_state.mutex.unlock();
    return title_state.status != .idle;
}

fn activeTitleRefsValid(self: anytype) bool {
    const refs = self.chat_controller.active_title_refs.items;
    if (refs.len != self.chat_controller.pending_title_generation_count) return false;
    for (refs) |ref| {
        const projects = if (ref.archived_project)
            self.project_controller.archived_projects.items
        else
            self.project_controller.projects.items;
        if (ref.project_index >= projects.len) return false;
        const project = &projects[ref.project_index];
        const threads = if (ref.archived_thread) project.archived_threads.items else project.threads.items;
        if (ref.thread_index >= threads.len) return false;
        if (threads[ref.thread_index].title_generation_state != ref.title_state) return false;
    }
    return true;
}

fn appendActiveTitleRefsForProjects(
    self: anytype,
    projects: []Project,
    archived_project: bool,
) !void {
    const refs = &self.chat_controller.active_title_refs;
    for (projects, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (!titleStateNeedsPoll(thread)) continue;
            try refs.append(self.allocator, .{
                .archived_project = archived_project,
                .archived_thread = false,
                .project_index = project_index,
                .thread_index = thread_index,
                .title_state = thread.title_generation_state,
            });
        }
        for (project.archived_threads.items, 0..) |*thread, thread_index| {
            if (!titleStateNeedsPoll(thread)) continue;
            try refs.append(self.allocator, .{
                .archived_project = archived_project,
                .archived_thread = true,
                .project_index = project_index,
                .thread_index = thread_index,
                .title_state = thread.title_generation_state,
            });
        }
    }
}

fn rebuildActiveTitleRefs(self: anytype) !void {
    const refs = &self.chat_controller.active_title_refs;
    refs.clearRetainingCapacity();
    errdefer refs.clearRetainingCapacity();
    try appendActiveTitleRefsForProjects(self, self.project_controller.projects.items, false);
    try appendActiveTitleRefsForProjects(self, self.project_controller.archived_projects.items, true);
    self.chat_controller.pending_title_generation_count = refs.items.len;
}

pub fn projectThreadIndexByLocalId(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) ?ProjectThreadIndex {
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return .{
                .project_index = project_index,
                .thread_index = thread_index,
            };
        }
    }
    return null;
}

pub fn pollSend(self: anytype) bool {
    var changed = self.pollTitleGenerations();
    // M4-P5 fix amendment: retry incomplete daemon identity adoptions on
    // ordinary ticks, ahead of the has-pending gate so an idle thread whose
    // terminal adoption failed still converges. Comptime-gated so slim
    // poll-test states without the storage surface can drive pollSend.
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "storage")) {
        changed = retryPendingAdoptions(self) or changed;
    }
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) waiting_messages.poll(self);
    // The acceptance/tail commit paths need the full thread-resolution and
    // tail-apply surface; gate on those decls so slim poll-test fakes (which
    // never arm dispatches or tail workers) still instantiate pollSend.
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "projectThreadIndexByLocalId") and
        @hasDecl(std.meta.Child(@TypeOf(self)), "applyDaemonChatTurnTail"))
    {
        // Commit async chat.turn.start receipts (7.5) ahead of per-thread
        // polling so a rejected acceptance tears the armed send down before
        // its thread is tail-polled.
        changed = pollAcceptanceDispatches(self) or changed;
        if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "noteThreadDraftMutation")) {
            changed = pollMidTaskRequests(self) or changed;
        }
        // Controls drain before tails and queued controls start before any new
        // tail ticket, so a busy profile cannot starve stop/approval behind a
        // continuous stream of polling requests.
        if (comptime @hasField(std.meta.Child(@TypeOf(self)), "runtime_service")) {
            changed = serviceRemoteControls(self) or changed;
        }
        // Commit a finished chat.turn.tail response before the per-thread
        // dispatch pass below (also drains the slot when no send remains,
        // e.g. after an abort while the worker was in flight).
        if (comptime @hasField(std.meta.Child(@TypeOf(self)), "runtime_service")) {
            changed = serviceRemoteChatTails(self) or changed;
        }
        changed = serviceDaemonChatTailWorker(self) or changed;
    }
    if (!self.chat_controller.hasPending()) {
        self.chat_controller.active_send_refs.clearRetainingCapacity();
        return changed;
    }
    if (!activeSendRefsValid(self)) {
        rebuildActiveSendRefs(self) catch {
            for (self.project_controller.projects.items, 0..) |*project, project_index| {
                for (project.threads.items, 0..) |*thread, thread_index| {
                    changed = self.pollThreadSend(project_index, thread_index, thread) or changed;
                }
            }
            return changed;
        };
    }
    for (self.chat_controller.active_send_refs.items) |ref| {
        const thread = &self.project_controller.projects.items[ref.project_index].threads.items[ref.thread_index];
        changed = self.pollThreadSend(ref.project_index, ref.thread_index, thread) or changed;
        // Open child panes mirror the parent's subagent rows, so refresh them
        // while the parent streams. Gated so slim poll-test states compile.
        if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "syncSubagentViews")) {
            self.syncSubagentViews(ref.project_index, ref.thread_index);
        }
    }
    return changed;
}

pub fn pollTitleGenerations(self: anytype) bool {
    if (self.chat_controller.pending_title_generation_count == 0) {
        self.chat_controller.active_title_refs.clearRetainingCapacity();
        return false;
    }
    if (!activeTitleRefsValid(self)) rebuildActiveTitleRefs(self) catch return false;
    var changed = false;
    for (self.chat_controller.active_title_refs.items) |ref| {
        const projects = if (ref.archived_project)
            self.project_controller.archived_projects.items
        else
            self.project_controller.projects.items;
        const project = &projects[ref.project_index];
        const threads = if (ref.archived_thread) project.archived_threads.items else project.threads.items;
        changed = self.pollThreadTitleGeneration(project, &threads[ref.thread_index]) or changed;
    }
    return changed;
}

pub fn pollThreadTitleGeneration(self: anytype, project: *Project, thread: *ChatThread) bool {
    const state = thread.title_generation_state;
    if (!state.mutex.tryLock()) return false;
    if (workerCleanupPending(
        state.status == .completed or state.status == .failed,
        state.worker != null,
        state.worker_done.load(.acquire),
    )) {
        state.mutex.unlock();
        return false;
    }
    var result: ?[:0]const u8 = null;
    var error_message: ?[]u8 = null;
    var manual = false;
    var discard_result = false;
    const status = state.status;
    switch (status) {
        .completed => {
            result = state.result;
            state.result = null;
        },
        .failed => {
            error_message = state.error_message;
            state.error_message = null;
        },
        else => {},
    }
    if (status == .completed or status == .failed) {
        manual = state.manual;
        discard_result = state.discard_result;
        state.manual = false;
        state.discard_result = false;
        state.status = .idle;
        if (self.chat_controller.pending_title_generation_count > 0) {
            self.chat_controller.pending_title_generation_count -= 1;
        }
    }
    state.mutex.unlock();
    if (status != .completed and status != .failed) return false;

    thread.finishTitleGenerationThread();
    if (result) |generated_title| {
        defer std.heap.page_allocator.free(generated_title);
        if (!discard_result) {
            const owned = self.allocator.dupeSentinel(u8, generated_title, 0) catch |err| {
                log.warn("failed to retain generated chat title: {s}", .{@errorName(err)});
                return true;
            };
            self.allocator.free(thread.title);
            thread.title = owned;
            thread.touch();
            project.invalidateSidebarThreadCache();
            self.markDirty();
            self.flushDirtyNow();
            if (manual) self.setSidebarNotice("Chat title regenerated.");
        }
    }
    if (error_message) |message| {
        defer std.heap.page_allocator.free(message);
        log.warn("chat title generation failed: {s}", .{message});
        if (manual and !discard_result) self.setSidebarNotice("Could not generate a chat title. You can rename it manually.");
    } else if (status == .failed and manual and !discard_result) {
        self.setSidebarNotice("Could not generate a chat title. You can rename it manually.");
    }
    return true;
}

pub fn openingExchange(thread: *const ChatThread) ?OpeningExchange {
    var user: ?*const ChatMessage = null;
    var assistant: ?*const ChatMessage = null;
    var user_message_count: usize = 0;
    for (thread.messages.items) |*message| {
        switch (message.role) {
            .user => {
                user_message_count += 1;
                if (user == null) user = message;
            },
            .assistant => if (assistant == null and user != null) {
                assistant = message;
            },
            else => {},
        }
    }
    return .{
        .user = user orelse return null,
        .assistant = assistant orelse return null,
        .user_message_count = user_message_count,
    };
}

pub fn boundedUtf8Prefix(value: []const u8, max_len: usize) []const u8 {
    var end = @min(value.len, max_len);
    while (end > 0 and !std.unicode.utf8ValidateSlice(value[0..end])) end -= 1;
    return value[0..end];
}

pub fn startTitleGeneration(self: anytype, project_index: usize, thread: *ChatThread, manual: bool) !void {
    if (project_index >= self.project_controller.projects.items.len) return error.ProjectNotFound;
    const exchange = openingExchange(thread) orelse return error.OpeningExchangeUnavailable;
    const user_text = if (std.mem.trim(u8, exchange.user.body, &std.ascii.whitespace).len > 0)
        boundedUtf8Prefix(exchange.user.body, 4096)
    else
        "Image attachment";
    const assistant_text = boundedUtf8Prefix(exchange.assistant.body, 4096);
    const page_alloc = std.heap.page_allocator;
    const pref_path = try page_alloc.dupe(u8, self.storage.pref_path);
    errdefer page_alloc.free(pref_path);
    const project_path = try page_alloc.dupe(u8, self.project_controller.projects.items[project_index].path);
    errdefer page_alloc.free(project_path);
    const owned_user_text = try page_alloc.dupe(u8, user_text);
    errdefer page_alloc.free(owned_user_text);
    const owned_assistant_text = try page_alloc.dupe(u8, assistant_text);
    errdefer page_alloc.free(owned_assistant_text);
    const model_ref = try page_alloc.dupe(u8, self.app_config.chatTitleModel());
    errdefer page_alloc.free(model_ref);
    const chat_model_ref = if (thread.model_ref) |model| try page_alloc.dupe(u8, model) else null;
    errdefer if (chat_model_ref) |model| page_alloc.free(model);
    const workspace_id = try page_alloc.dupe(u8, self.project_controller.projects.items[project_index].id);
    errdefer page_alloc.free(workspace_id);
    const local_thread_id = try page_alloc.dupe(u8, thread.local_thread_id);
    errdefer page_alloc.free(local_thread_id);
    const request = try page_alloc.create(TitleGenerationRequest);
    errdefer page_alloc.destroy(request);
    request.* = .{
        .state = thread.title_generation_state,
        .pref_path = pref_path,
        .project_path = project_path,
        .user_text = owned_user_text,
        .assistant_text = owned_assistant_text,
        .provider = harnessProviderForDbProvider(dbProviderForChatTitleProvider(self.app_config.chat_title_provider)),
        .model_ref = model_ref,
        .chat_provider = harnessProviderForDbProvider(thread.provider),
        .chat_model_ref = chat_model_ref,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
    };

    const state = thread.title_generation_state;
    state.mutex.lock();
    defer state.mutex.unlock();
    if (state.status != .idle) return error.TitleGenerationBusy;
    state.status = .pending;
    state.manual = manual;
    state.discard_result = false;
    state.worker_done.store(false, .release);
    state.worker = std.Thread.spawn(.{}, titleGenerationWorker, .{request}) catch |err| {
        state.status = .idle;
        return err;
    };
    self.chat_controller.pending_title_generation_count += 1;
}

pub fn maybeStartAutomaticTitleGeneration(self: anytype, project_index: usize, thread: *ChatThread) void {
    if (!self.app_config.automatic_chat_titles_enabled) return;
    const exchange = openingExchange(thread) orelse return;
    if (exchange.user_message_count != 1 or thread.isTitleGenerationPendingForUi()) return;
    thread.title_generation_state.mutex.lock();
    const automatic_suppressed = thread.title_generation_state.automatic_suppressed;
    thread.title_generation_state.mutex.unlock();
    if (automatic_suppressed) return;

    const fallback_prompt = if (std.mem.trim(u8, exchange.user.body, &std.ascii.whitespace).len > 0) exchange.user.body else "Image";
    const fallback_title = chat_threads.makeThreadTitle(self.allocator, fallback_prompt) catch return;
    defer self.allocator.free(fallback_title);
    if (!std.mem.eql(u8, thread.title, fallback_title)) return;

    self.startTitleGeneration(project_index, thread, false) catch |err| {
        log.warn("failed to start automatic chat title generation: {s}", .{@errorName(err)});
    };
}

pub fn canRegenerateCurrentThreadTitle(self: anytype) bool {
    if (self.project_controller.selected_index >= self.project_controller.projects.items.len) return false;
    const project = &self.project_controller.projects.items[self.project_controller.selected_index];
    if (project.selected_thread_index >= project.threads.items.len) return false;
    return self.canRegenerateThreadTitle(self.project_controller.selected_index, project.selected_thread_index);
}

pub fn canRegenerateThreadTitle(self: anytype, project_index: usize, thread_index: usize) bool {
    if (project_index >= self.project_controller.projects.items.len) return false;
    const project = &self.project_controller.projects.items[project_index];
    if (thread_index >= project.threads.items.len) return false;
    const thread = &project.threads.items[thread_index];
    return titleRegenerationSourceAvailable(thread) and
        !thread.isSendPendingForUi() and
        !thread.isTitleGenerationPendingForUi();
}

fn titleRegenerationSourceAvailable(thread: *const ChatThread) bool {
    return openingExchange(thread) != null or thread.persisted_message_offset > 0;
}

fn hydrateOpeningExchangeForTitle(self: anytype, project_index: usize, thread_index: usize) !void {
    while (true) {
        if (project_index >= self.project_controller.projects.items.len) return error.ProjectNotFound;
        const project = &self.project_controller.projects.items[project_index];
        if (thread_index >= project.threads.items.len) return error.ThreadNotFound;
        const thread = &project.threads.items[thread_index];
        if (openingExchange(thread) != null or thread.persisted_message_offset == 0) return;
        if (!try self.loadOlderThreadMessagesAt(project_index, thread_index)) return;
    }
}

pub fn regenerateCurrentThreadTitle(self: anytype) void {
    if (self.project_controller.selected_index >= self.project_controller.projects.items.len) return;
    const project = &self.project_controller.projects.items[self.project_controller.selected_index];
    if (project.selected_thread_index >= project.threads.items.len) return;
    self.regenerateThreadTitleAtIndex(self.project_controller.selected_index, project.selected_thread_index);
}

pub fn regenerateThreadTitleAtIndex(self: anytype, project_index: usize, thread_index: usize) void {
    _ = self.pollTitleGenerations();
    if (!self.canRegenerateThreadTitle(project_index, thread_index)) {
        self.setSidebarNotice("A completed opening exchange is required to generate a title.");
        return;
    }
    hydrateOpeningExchangeForTitle(self, project_index, thread_index) catch |err| {
        log.warn("failed to load the opening exchange for chat title regeneration: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not load the opening exchange for title generation.");
        return;
    };
    if (!self.canRegenerateThreadTitle(project_index, thread_index)) {
        self.setSidebarNotice("A completed opening exchange is required to generate a title.");
        return;
    }
    const thread = &self.project_controller.projects.items[project_index].threads.items[thread_index];
    self.startTitleGeneration(project_index, thread, true) catch |err| {
        log.warn("failed to start chat title regeneration: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not start chat title generation.");
        return;
    };
    self.setSidebarNotice("Generating a new chat title...");
}

pub fn pollSlashCommand(self: anytype) bool {
    var result: ?provider_types.RunSlashCommandResult = null;
    var error_message: ?[]u8 = null;
    var display_name: ?[]u8 = null;
    var project_index: usize = 0;
    var thread_index: usize = 0;
    var next_status: SlashCommandStatus = .idle;

    self.slash_command_state.mutex.lock();
    switch (self.slash_command_state.status) {
        .completed => {
            result = self.slash_command_state.result;
            self.slash_command_state.result = null;
            display_name = self.slash_command_state.display_name;
            self.slash_command_state.display_name = null;
            self.slash_command_state.started_at_ms = 0;
            project_index = self.slash_command_state.project_index;
            thread_index = self.slash_command_state.thread_index;
            self.slash_command_state.status = .idle;
            next_status = .completed;
        },
        .failed => {
            error_message = self.slash_command_state.error_message;
            self.slash_command_state.error_message = null;
            display_name = self.slash_command_state.display_name;
            self.slash_command_state.display_name = null;
            self.slash_command_state.started_at_ms = 0;
            project_index = self.slash_command_state.project_index;
            thread_index = self.slash_command_state.thread_index;
            self.slash_command_state.status = .idle;
            next_status = .failed;
        },
        else => {},
    }
    self.slash_command_state.mutex.unlock();

    if (next_status != .idle) {
        self.finishSlashCommandThread();
    }
    defer if (display_name) |name| std.heap.page_allocator.free(name);

    switch (next_status) {
        .completed => {
            const command_result = result orelse return true;
            defer command_result.deinit(std.heap.page_allocator);
            self.applySlashCommandResult(project_index, thread_index, command_result);
        },
        .failed => {
            if (error_message) |message| {
                defer std.heap.page_allocator.free(message);
                // The reason can be longer than a notice shows.
                self.applySlashCommandResult(project_index, thread_index, .{
                    .handled = true,
                    .notice = message,
                    .transcript_title = display_name orelse "Provider command",
                    .transcript_body = message,
                });
            } else {
                self.setSidebarNotice("Slash command failed.");
            }
        },
        else => {},
    }

    return next_status != .idle;
}

pub fn currentThreadPendingSlashCommand(self: anytype) ?PendingSlashCommandDetails {
    if (self.project_controller.projects.items.len == 0) return null;
    const project_index = self.project_controller.selected_index;
    const thread_index = self.currentProject().selected_thread_index;

    self.slash_command_state.mutex.lock();
    defer self.slash_command_state.mutex.unlock();
    if (self.slash_command_state.status != .pending) return null;
    if (self.slash_command_state.project_index != project_index or self.slash_command_state.thread_index != thread_index) return null;

    return .{
        .provider = self.slash_command_state.provider,
        .command = self.slash_command_state.command,
        .display_name = self.slash_command_state.display_name orelse slashCommandFallbackName(self.slash_command_state.command),
        .started_at_ms = self.slash_command_state.started_at_ms,
    };
}

pub fn hasPendingSlashCommand(self: anytype) bool {
    self.slash_command_state.mutex.lock();
    defer self.slash_command_state.mutex.unlock();
    return self.slash_command_state.status == .pending;
}

pub fn currentThreadPendingSlashCommandLabel(self: anytype) ?[]const u8 {
    const details = self.currentThreadPendingSlashCommand() orelse return null;

    return switch (details.provider) {
        .claude => switch (details.command) {
            .usage => "Loading Claude usage...",
            .compact => "Compacting Claude thread context...",
            else => "Running Claude command...",
        },
        .codex => switch (details.command) {
            .usage => "Loading Codex usage...",
            .goal => "Updating Codex goal...",
            .compact => "Compacting Codex thread context...",
            .review => "Starting Codex review...",
            .shell => "Running Codex shell command...",
            .custom => "Running Codex command...",
        },
        .opencode => "Running OpenCode command...",
        .cursor => "Running Cursor command...",
        .pi => "Running Pi command...",
        .fx => "Running FX command...",
        .antigravity => "Running Antigravity command...",
        .grok => "Running Grok command...",
        .muse => "Running Muse command...",
        .custom_acp => "Running agent command...",
    };
}

pub fn applySlashCommandResult(
    self: anytype,
    project_index: usize,
    thread_index: usize,
    result: provider_types.RunSlashCommandResult,
) void {
    if (!result.handled) {
        if (result.notice) |notice| {
            self.setSidebarNotice(notice);
        } else {
            self.setSidebarNotice("Slash command was not handled by this provider.");
        }
        return;
    }

    if (project_index < self.project_controller.projects.items.len and thread_index < self.project_controller.projects.items[project_index].threads.items.len) {
        const thread = &self.project_controller.projects.items[project_index].threads.items[thread_index];
        if (result.thread_id) |provider_thread_id| {
            const changed = thread.provider_thread_id == null or !std.mem.eql(u8, thread.provider_thread_id.?, provider_thread_id);
            if (changed) {
                const owned = self.allocator.dupeSentinel(u8, provider_thread_id, 0) catch |err| blk: {
                    log.warn("failed to persist slash command thread id: {s}", .{@errorName(err)});
                    break :blk null;
                };
                if (owned) |next| {
                    if (thread.provider_thread_id) |old| self.allocator.free(old);
                    thread.provider_thread_id = next;
                }
            }
        }

        if (result.transcript_title != null or result.transcript_body != null) {
            const title = result.transcript_title orelse "Provider command";
            const body = result.transcript_body orelse "Done.";
            self.appendMessageToThread(thread, .system, title, body, null, &.{}) catch |err| {
                log.warn("failed to append slash command result: {s}", .{@errorName(err)});
            };
            if (project_index == self.project_controller.selected_index and thread_index == self.currentProject().selected_thread_index) {
                self.requestTranscriptScrollToBottomIfFollowing();
            }
        }
    }

    if (result.notice) |notice| {
        self.setSidebarNotice(notice);
    } else {
        self.setSidebarNotice("Slash command completed.");
    }
    self.markDirty();
}

pub fn hasRunningBackgroundTasks(self: anytype) bool {
    for (self.project_controller.projects.items) |project| {
        for (project.threads.items) |thread| {
            if (threadHasRunningBackgroundTasks(&thread)) return true;
        }
        for (project.archived_threads.items) |thread| {
            if (threadHasRunningBackgroundTasks(&thread)) return true;
        }
    }
    return false;
}

pub fn threadHasRunningBackgroundTasks(thread: *const ChatThread) bool {
    for (thread.background_tasks.items) |task| {
        if (task.status == .running) return true;
    }
    return false;
}

pub fn pollBackgroundTasks(self: anytype) bool {
    var changed = finishCodexBackgroundPoll(self);
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            changed = self.pollThreadBackgroundTasks(project_index, thread_index, thread) or changed;
        }
        for (project.archived_threads.items) |*thread| {
            changed = self.pollThreadBackgroundTasks(project_index, null, thread) or changed;
        }
    }
    startCodexBackgroundPoll(self);
    return changed;
}

fn startCodexBackgroundPoll(self: anytype) void {
    const poll = &self.chat_controller.codex_background_poll;
    const io = std.Io.Threaded.global_single_threaded.io();
    poll.mutex.lockUncancelable(io);
    const busy = poll.status != .idle or poll.worker != null;
    poll.mutex.unlock(io);
    if (busy) return;

    // User-requested stops share the single worker slot with status polls, so
    // dispatch them first; otherwise a Stop click could wait behind (or be
    // rejected by) the 2s status cadence.
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items) |*thread| {
            if (startQueuedCodexStopForThread(self, poll, project_index, thread)) return;
        }
        for (project.archived_threads.items) |*thread| {
            if (startQueuedCodexStopForThread(self, poll, project_index, thread)) return;
        }
    }

    const now_ms = unixTimestampMs();
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items) |*thread| {
            if (startCodexBackgroundPollForThread(self, poll, project_index, thread, now_ms)) return;
        }
        for (project.archived_threads.items) |*thread| {
            if (startCodexBackgroundPollForThread(self, poll, project_index, thread, now_ms)) return;
        }
    }
}

fn startQueuedCodexStopForThread(
    self: anytype,
    poll: *CodexBackgroundPollState,
    project_index: usize,
    thread: *ChatThread,
) bool {
    for (thread.background_tasks.items) |*task| {
        if (task.status != .running or task.provider != .codex) continue;
        if (!task.stop_requested or task.stop_dispatched) continue;
        if (task.provider_thread_id == null or task.process_id == null) continue;
        const cwd = codexBackgroundTaskCwd(self.project_controller.projects.items[project_index].path, thread, task) orelse {
            runtime_log.diagnostic("bg-stop codex stop: no execution target thread={s} process={s}", .{ thread.local_thread_id, task.process_id.? });
            task.stop_requested = false;
            self.setSidebarNotice("Codex could not stop the background task: no execution target for this chat.");
            continue;
        };
        if (spawnCodexBackgroundPollWorker(self, poll, thread, task, cwd, true)) {
            task.stop_dispatched = true;
            runtime_log.diagnostic("bg-stop codex stop dispatched thread={s} process={s}", .{ thread.local_thread_id, task.process_id.? });
            return true;
        }
        runtime_log.diagnostic("bg-stop codex stop: worker spawn failed thread={s} process={s}", .{ thread.local_thread_id, task.process_id.? });
        task.stop_requested = false;
        self.setSidebarNotice("Codex could not stop the background task.");
        return false;
    }
    return false;
}

fn startCodexBackgroundPollForThread(
    self: anytype,
    poll: *CodexBackgroundPollState,
    project_index: usize,
    thread: *ChatThread,
    now_ms: i64,
) bool {
    for (thread.background_tasks.items) |*task| {
        if (task.status != .running or task.provider != .codex) continue;
        if (task.stop_requested) continue;
        if (task.provider_thread_id == null or task.process_id == null) continue;
        const poll_interval_ms = codexBackgroundTaskPollIntervalMs(task.poll_failure_count);
        if (task.last_poll_ms != 0 and now_ms - task.last_poll_ms < poll_interval_ms) continue;
        const cwd = codexBackgroundTaskCwd(self.project_controller.projects.items[project_index].path, thread, task) orelse return false;
        task.last_poll_ms = now_ms;
        return spawnCodexBackgroundPollWorker(self, poll, thread, task, cwd, false);
    }
    return false;
}

fn spawnCodexBackgroundPollWorker(
    self: anytype,
    poll: *CodexBackgroundPollState,
    thread: *const ChatThread,
    task: *const BackgroundTask,
    cwd: []const u8,
    terminate: bool,
) bool {
    const allocator = std.heap.page_allocator;
    const request = allocator.create(CodexBackgroundPollRequest) catch return false;
    request.* = .{
        .local_thread_id = allocator.dupe(u8, thread.local_thread_id) catch {
            allocator.destroy(request);
            return false;
        },
        .provider_thread_id = undefined,
        .process_id = undefined,
        .pref_path = undefined,
        .cwd = undefined,
        .terminate = terminate,
    };
    request.provider_thread_id = allocator.dupe(u8, task.provider_thread_id.?) catch {
        allocator.free(request.local_thread_id);
        allocator.destroy(request);
        return false;
    };
    request.process_id = allocator.dupe(u8, task.process_id.?) catch {
        allocator.free(request.provider_thread_id);
        allocator.free(request.local_thread_id);
        allocator.destroy(request);
        return false;
    };
    request.pref_path = allocator.dupe(u8, self.storage.pref_path) catch {
        allocator.free(request.process_id);
        allocator.free(request.provider_thread_id);
        allocator.free(request.local_thread_id);
        allocator.destroy(request);
        return false;
    };
    request.cwd = allocator.dupe(u8, cwd) catch {
        allocator.free(request.pref_path);
        allocator.free(request.process_id);
        allocator.free(request.provider_thread_id);
        allocator.free(request.local_thread_id);
        allocator.destroy(request);
        return false;
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    poll.mutex.lockUncancelable(io);
    defer poll.mutex.unlock(io);
    if (poll.status != .idle or poll.worker != null) {
        request.deinit();
        return false;
    }
    poll.request = request;
    poll.running = null;
    poll.status = .pending;
    poll.worker = std.Thread.spawn(.{}, codexBackgroundPollWorker, .{ poll, request }) catch {
        poll.request = null;
        poll.status = .idle;
        request.deinit();
        return false;
    };
    return true;
}

/// Queues a user Stop for one Codex background terminal. The shared poll
/// worker dispatches it immediately when idle, or as soon as the in-flight
/// status poll finishes, so the click is never rejected for being busy.
pub fn queueCodexBackgroundTaskTermination(self: anytype, task: *BackgroundTask) void {
    task.stop_requested = true;
    task.stop_dispatched = false;
    startCodexBackgroundPoll(self);
}

fn finishCodexBackgroundPoll(self: anytype) bool {
    const poll = &self.chat_controller.codex_background_poll;
    const io = std.Io.Threaded.global_single_threaded.io();
    poll.mutex.lockUncancelable(io);
    if (poll.status != .completed) {
        poll.mutex.unlock(io);
        return false;
    }
    const running = poll.running;
    const request = poll.request.?;
    const worker = poll.worker.?;
    poll.worker = null;
    poll.request = null;
    poll.running = null;
    poll.status = .idle;
    poll.mutex.unlock(io);
    worker.join();
    defer request.deinit();
    const task = codexBackgroundTaskForPollRequest(self, request);
    if (running == null) {
        if (task) |entry| {
            entry.poll_failure_count = std.math.add(u8, entry.poll_failure_count, 1) catch std.math.maxInt(u8);
            if (request.terminate) {
                entry.stop_requested = false;
                entry.stop_dispatched = false;
                // A restarted Codex app-server forgets retained terminals, so
                // terminate fails forever; re-check liveness right away so a
                // terminal Codex no longer tracks leaves the pin stack.
                entry.last_poll_ms = 0;
                entry.poll_failure_count = 0;
            }
        }
        if (request.terminate) {
            runtime_log.diagnostic("bg-stop codex stop failed thread={s} process={s}", .{ request.local_thread_id, request.process_id });
            self.setSidebarNotice("Codex could not stop the background task.");
        }
        return false;
    }
    if (task) |entry| entry.poll_failure_count = 0;
    if (request.terminate) runtime_log.diagnostic("bg-stop codex stop succeeded thread={s} process={s}", .{ request.local_thread_id, request.process_id });
    if (running.?) return false;
    return completeCodexBackgroundTask(self, request);
}

fn codexBackgroundTaskPollIntervalMs(failure_count: u8) i64 {
    return switch (@min(failure_count, 5)) {
        0 => CODEX_BACKGROUND_TASK_POLL_MS,
        1 => 4_000,
        2 => 8_000,
        3 => 16_000,
        4 => 32_000,
        else => CODEX_BACKGROUND_TASK_POLL_MAX_MS,
    };
}

fn codexBackgroundTaskForPollRequest(self: anytype, request: *const CodexBackgroundPollRequest) ?*BackgroundTask {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            if (codexBackgroundTaskForPollRequestInThread(thread, request)) |task| return task;
        }
        for (project.archived_threads.items) |*thread| {
            if (codexBackgroundTaskForPollRequestInThread(thread, request)) |task| return task;
        }
    }
    return null;
}

fn codexBackgroundTaskForPollRequestInThread(thread: *ChatThread, request: *const CodexBackgroundPollRequest) ?*BackgroundTask {
    if (!std.mem.eql(u8, thread.local_thread_id, request.local_thread_id)) return null;
    for (thread.background_tasks.items) |*task| {
        if (task.provider_thread_id == null or task.process_id == null) continue;
        if (std.mem.eql(u8, task.provider_thread_id.?, request.provider_thread_id) and
            std.mem.eql(u8, task.process_id.?, request.process_id)) return task;
    }
    return null;
}

fn completeCodexBackgroundTask(self: anytype, request: *const CodexBackgroundPollRequest) bool {
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (!std.mem.eql(u8, thread.local_thread_id, request.local_thread_id)) continue;
            return completeCodexBackgroundTaskInThread(self, project_index, thread_index, thread, request);
        }
        for (project.archived_threads.items) |*thread| {
            if (!std.mem.eql(u8, thread.local_thread_id, request.local_thread_id)) continue;
            return completeCodexBackgroundTaskInThread(self, project_index, null, thread, request);
        }
    }
    return false;
}

fn completeCodexBackgroundTaskInThread(
    self: anytype,
    project_index: usize,
    thread_index: ?usize,
    thread: *ChatThread,
    request: *const CodexBackgroundPollRequest,
) bool {
    for (thread.background_tasks.items) |*task| {
        if (task.status != .running or task.provider_thread_id == null or task.process_id == null) continue;
        if (!std.mem.eql(u8, task.provider_thread_id.?, request.provider_thread_id) or
            !std.mem.eql(u8, task.process_id.?, request.process_id)) continue;
        task.status = if (request.terminate) .stopped else .completed;
        task.updated_at_ms = unixTimestampMs();
        const body = backgroundTaskCompletionBodyAlloc(self.allocator, task) catch return false;
        defer self.allocator.free(body);
        self.appendMessageToThread(thread, .system, if (request.terminate) "Background task stopped" else "Background task completed", body, null, &.{}) catch return false;
        self.project_controller.projects.items[project_index].invalidateSidebarThreadCache();
        if (project_index == self.project_controller.selected_index and thread_index != null and
            thread_index.? == self.currentProject().selected_thread_index)
        {
            self.requestTranscriptScrollToBottomIfFollowing();
        }
        return true;
    }
    return false;
}

pub fn deinitBackgroundTaskPoller(self: anytype) void {
    const poll = &self.chat_controller.codex_background_poll;
    const io = std.Io.Threaded.global_single_threaded.io();
    poll.mutex.lockUncancelable(io);
    const worker = poll.worker;
    poll.mutex.unlock(io);
    if (worker) |thread| thread.join();
    if (poll.request) |request| request.deinit();
    poll.* = .{};
}

pub fn pollThreadBackgroundTasks(self: anytype, project_index: usize, thread_index: ?usize, thread: *ChatThread) bool {
    const now_ms = unixTimestampMs();
    var changed = syncThreadBackgroundTasksFromPendingEvents(self, thread);

    for (thread.background_tasks.items) |*task| {
        if (task.status != .running) continue;
        if (task.pid_path == null) continue;
        if (task.last_poll_ms != 0 and now_ms - task.last_poll_ms < BACKGROUND_TASK_POLL_MS) continue;
        task.last_poll_ms = now_ms;

        const pid = readBackgroundTaskPid(self.allocator, task.pid_path.?) orelse continue;
        task.pid = pid;
        if (backgroundTaskProcessIsAlive(pid)) continue;

        task.status = if (task.stop_requested) .stopped else .completed;
        task.updated_at_ms = now_ms;
        const body = backgroundTaskCompletionBodyAlloc(self.allocator, task) catch |err| {
            log.warn("failed to build background task completion body: {s}", .{@errorName(err)});
            continue;
        };
        defer self.allocator.free(body);
        self.appendMessageToThread(
            thread,
            .system,
            if (task.stop_requested) "Background task stopped" else "Background task completed",
            body,
            null,
            &.{},
        ) catch |err| {
            log.warn("failed to append background task completion: {s}", .{@errorName(err)});
            continue;
        };
        if (project_index < self.project_controller.projects.items.len) {
            self.project_controller.projects.items[project_index].invalidateSidebarThreadCache();
        }
        if (project_index == self.project_controller.selected_index and thread_index != null and thread_index.? == self.currentProject().selected_thread_index) {
            self.requestTranscriptScrollToBottomIfFollowing();
        }
        changed = true;
    }

    return changed;
}

pub fn backgroundTaskCompletionBodyAlloc(allocator: std.mem.Allocator, task: *const BackgroundTask) ![:0]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try writer.writer.writeAll(task.command);
    if (task.task_id) |value| try writer.writer.print("\n\nVerde task ID: {s}", .{value});
    if (task.item_id) |value| try writer.writer.print("\nCodex item ID: {s}", .{value});
    if (task.process_id) |value| try writer.writer.print("\nProcess ID: {s}", .{value});
    if (task.provider_thread_id) |value| try writer.writer.print("\nProvider thread ID: {s}", .{value});
    if (task.log_path) |value| try writer.writer.print("\nOutput log: {s}", .{value});
    if (task.pid_path) |value| try writer.writer.print("\nPID file: {s}", .{value});
    if (task.cwd) |value| try writer.writer.print("\nCWD: {s}", .{value});
    if (task.provider) |value| try writer.writer.print("\nProvider: {s}", .{@tagName(value)});
    const owned = try writer.toOwnedSlice();
    defer allocator.free(owned);
    return try allocator.dupeSentinel(u8, owned, 0);
}

fn syncThreadBackgroundTasksFromPendingEvents(self: anytype, thread: *ChatThread) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (send_state.status != .pending) return false;

    var changed = false;
    for (send_state.pending_events.items) |event| {
        if (event.role != .system) continue;
        const status = ChatThread.backgroundTaskStatusForEvent(event.author) orelse continue;
        if (backgroundTaskForEventBody(thread, event.body)) |task| {
            if (status == .running) continue;
            if (task.status == status) continue;
        } else if (status != .running) {
            continue;
        }
        thread.noteBackgroundTaskEvent(self.allocator, event.author, event.body) catch |err| {
            log.warn("failed to apply pending background task event: {s}", .{@errorName(err)});
            continue;
        };
        changed = true;
    }
    return changed;
}

fn stopUnownedBackgroundTasksAtTurnEnd(self: anytype, thread: *ChatThread) void {
    for (thread.background_tasks.items) |*task| {
        if (task.status != .running or task.pid_path != null or task.process_id != null) continue;
        const body = backgroundTaskCompletionBodyAlloc(self.allocator, task) catch |err| {
            log.warn("failed to build stopped background task body: {s}", .{@errorName(err)});
            continue;
        };
        defer self.allocator.free(body);
        self.appendMessageToThread(thread, .system, "Background task stopped", body, null, &.{}) catch |err| {
            log.warn("failed to append stopped background task: {s}", .{@errorName(err)});
            continue;
        };
        task.status = .stopped;
        task.updated_at_ms = unixTimestampMs();
    }
}

pub fn readBackgroundTaskPid(allocator: std.mem.Allocator, pid_path: []const u8) ?u32 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const raw = std.Io.Dir.cwd().readFileAlloc(threaded.io(), pid_path, allocator, .limited(256)) catch return null;
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, "\n\r\t ");
    if (trimmed.len == 0) return null;
    return std.fmt.parseInt(u32, trimmed, 10) catch null;
}

pub fn backgroundTaskProcessIsAlive(pid: u32) bool {
    return platform_process.processIdIsAlive(pid);
}

/// Consecutive tail transport failures before the GUI surfaces a terminal
/// error (Amendment-2 F5). ~16 × 16 ms poll ≈ 250 ms minimum; with the
/// daemon-poll interval this is several seconds of silence — enough to cover
/// a restart handoff without flapping, short enough to end the eternal spinner.
const DAEMON_CHAT_TAIL_FAIL_THRESHOLD: u8 = 16;

/// One in-flight chat.turn.tail request. `response_buffer` is borrowed from
/// chat_controller.State scratch and only read for its length, so concurrent
/// slots may share it (and the stateless reusable connection).
pub const DaemonTailWorkerArgs = struct {
    pref_path: []u8,
    turn_id: []u8,
    after_seq: u64,
    started_at_ms: i64,
    response_buffer: []u8,
    response: ?[]u8 = null,
    failed: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(self: *DaemonTailWorkerArgs) void {
        const page_alloc = std.heap.page_allocator;
        page_alloc.free(self.pref_path);
        page_alloc.free(self.turn_id);
        if (self.response) |owned| page_alloc.free(owned);
        page_alloc.destroy(self);
    }
};

/// One tailed daemon turn's worker and its request/response record.
pub const DaemonTailSlot = struct {
    worker: ?std.Thread = null,
    args: *DaemonTailWorkerArgs,
};

fn daemonTailWorkerMain(connection: *daemon_client.ReusableRequestConnection, args: *DaemonTailWorkerArgs) void {
    const page_alloc = std.heap.page_allocator;
    // Wake the frame loop either way: the main thread only commits this
    // response from pollSend, and without a wake a parked reply would sit
    // until the next timed tick or an unrelated input event.
    defer loop_wakeup.notify();
    const response = connection.requestAllocUsingBuffer(
        page_alloc,
        args.pref_path,
        "chat.turn.tail",
        .{
            .turn_id = args.turn_id,
            .after_seq = args.after_seq,
            .max_bytes = DAEMON_CHAT_TAIL_PAGE_BYTES,
            .wait_ms = DAEMON_CHAT_TAIL_WAIT_MS,
            .wants_rest = true,
        },
        2,
        args.response_buffer,
    ) catch |err| {
        log.warn("failed to tail daemon chat turn: {s}", .{@errorName(err)});
        args.failed = true;
        args.done.store(true, .release);
        return;
    };
    args.response = response;
    args.done.store(true, .release);
}

fn daemonTailSlotIndex(chat: *const State, turn_id: []const u8) ?usize {
    for (chat.daemon_tail_slots.items, 0..) |slot, index| {
        if (std.mem.eql(u8, slot.args.turn_id, turn_id)) return index;
    }
    return null;
}

fn threadUsesRemoteRuntime(thread: *const ChatThread) bool {
    const pinned = thread.pinnedRuntimeRoute() orelse return false;
    return !std.mem.eql(u8, pinned.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID) and
        pinned.runtime_id != null;
}

fn remoteTargetMatchesThread(target: *const OwnedRemoteTurnTarget, thread: *const ChatThread) bool {
    const route = thread.pinnedRuntimeRoute() orelse return false;
    if (route.runtime_id == null or
        !std.mem.eql(u8, route.profile_id, target.profile_id) or
        !std.mem.eql(u8, route.runtime_id.?, target.runtime_id) or
        !std.mem.eql(u8, route.repository_id, target.repository_id) or
        !optionalRouteTextEql(route.relative_cwd, target.relative_cwd))
    {
        return false;
    }
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    return send_state.status == .pending and send_state.daemon_owned and
        send_state.started_at_ms == target.started_at_ms and
        send_state.daemon_turn_id != null and
        std.mem.eql(u8, send_state.daemon_turn_id.?, target.turn_id);
}

fn remoteServiceCanAddressTarget(service: *const RuntimeService, target: *const OwnedRemoteTurnTarget) bool {
    const snapshot = service.snapshot(target.profile_id) orelse return false;
    return remoteSnapshotCanRoute(snapshot, target.runtime_id);
}

fn remoteTailAlreadyDispatched(chat: *const State, profile_id: []const u8, turn_id: []const u8) bool {
    for (chat.remote_tail_dispatches.items) |dispatch| {
        if (std.mem.eql(u8, dispatch.target.profile_id, profile_id) and
            std.mem.eql(u8, dispatch.target.turn_id, turn_id)) return true;
    }
    return false;
}

fn remoteControlQueuedForProfile(chat: *const State, profile_id: []const u8) bool {
    for (chat.remote_control_dispatches.items) |dispatch| {
        if (std.mem.eql(u8, dispatch.target.profile_id, profile_id)) return true;
    }
    return false;
}

fn pollRemoteDaemonChatTurn(self: anytype, project_index: usize, thread: *ChatThread) bool {
    const service = runtimeServiceFromState(self) orelse return false;
    if (project_index >= self.project_controller.projects.items.len) return false;
    const workspace_id = self.project_controller.projects.items[project_index].id;
    const send_state = thread.send_state;
    const now_ms = monotonicMs();

    send_state.mutex.lock();
    const active = send_state.status == .pending and send_state.daemon_owned and send_state.daemon_turn_id != null;
    const poll_due = active and daemonChatPollDue(send_state.daemon_last_poll_ms, now_ms, send_state.daemon_poll_backoff_ms);
    const turn_id = if (poll_due) self.allocator.dupe(u8, send_state.daemon_turn_id.?) catch null else null;
    const after_seq = send_state.daemon_last_seq;
    const started_at_ms = send_state.started_at_ms;
    send_state.mutex.unlock();

    const owned_turn_id = turn_id orelse return false;
    defer self.allocator.free(owned_turn_id);
    const pinned = thread.pinnedRuntimeRoute() orelse return false;
    const runtime_id = pinned.runtime_id orelse return false;
    if (remoteControlQueuedForProfile(&self.chat_controller, pinned.profile_id)) return false;
    if (remoteTailAlreadyDispatched(&self.chat_controller, pinned.profile_id, owned_turn_id)) return false;

    var target = OwnedRemoteTurnTarget.init(
        self.allocator,
        workspace_id,
        thread,
        owned_turn_id,
        started_at_ms,
    ) catch return false;
    var target_owned = true;
    defer if (target_owned) target.deinit(self.allocator);
    if (!remoteServiceCanAddressTarget(service, &target) or !std.mem.eql(u8, runtime_id, target.runtime_id)) {
        return false;
    }
    self.chat_controller.remote_tail_dispatches.ensureUnusedCapacity(self.allocator, 1) catch return false;

    send_state.mutex.lock();
    if (send_state.status == .pending and send_state.daemon_turn_id != null and
        std.mem.eql(u8, send_state.daemon_turn_id.?, target.turn_id))
    {
        send_state.daemon_last_poll_ms = now_ms;
    }
    send_state.mutex.unlock();

    const ticket = service.beginRpc(target.profile_id, "chat.turn.tail", .{
        .turn_id = target.turn_id,
        .after_seq = after_seq,
        .max_bytes = REMOTE_CHAT_TAIL_PAGE_BYTES,
    }) catch |err| {
        if (err != error.RuntimeRpcBusy and err != error.RuntimeRpcResultPending) {
            log.warn("failed to start remote chat tail: {s}", .{@errorName(err)});
        }
        return false;
    };
    self.chat_controller.remote_tail_dispatches.appendAssumeCapacity(.{
        .target = target,
        .ticket = ticket,
        .after_seq = after_seq,
        .rpc_started_at_ms = now_ms,
    });
    target_owned = false;
    return false;
}

fn serviceRemoteChatTails(self: anytype) bool {
    const service = runtimeServiceFromState(self) orelse return false;
    var changed = false;
    var index: usize = 0;
    while (index < self.chat_controller.remote_tail_dispatches.items.len) {
        const dispatch = &self.chat_controller.remote_tail_dispatches.items[index];
        var result = service.takeRpcResult(dispatch.ticket) catch |err| {
            log.warn("failed to drain remote chat tail ticket: {s}", .{@errorName(err)});
            var removed = self.chat_controller.remote_tail_dispatches.swapRemove(index);
            removed.deinit(self.allocator);
            continue;
        } orelse {
            index += 1;
            continue;
        };

        const resolved = self.projectThreadIndexByLocalId(dispatch.target.workspace_id, dispatch.target.local_thread_id);
        const thread: ?*ChatThread = if (resolved) |location|
            &self.project_controller.projects.items[location.project_index].threads.items[location.thread_index]
        else
            null;
        const target_current = if (thread) |candidate| remoteTargetMatchesThread(&dispatch.target, candidate) else false;
        if (target_current) {
            const target_thread = thread.?;
            const send_state = target_thread.send_state;
            send_state.mutex.lock();
            send_state.daemon_poll_backoff_ms = daemonChatPollBackoffMs(monotonicMs() - dispatch.rpc_started_at_ms);
            send_state.mutex.unlock();
            switch (result) {
                .response => |response| {
                    switch (applyDaemonChatTurnTailResponse(self, target_thread, response.json)) {
                        .not_found => changed = noteDaemonChatTailFailure(target_thread, "remote daemon chat turn was not found after reconnect") or changed,
                        .apply_failed => |err| {
                            log.warn("failed to apply remote chat turn tail: {s}", .{@errorName(err)});
                            changed = noteDaemonChatTailFailure(target_thread, "failed to apply remote daemon chat turn") or changed;
                        },
                        .applied => |applied| {
                            if (applied) {
                                send_state.mutex.lock();
                                send_state.daemon_tail_fail_count = 0;
                                send_state.mutex.unlock();
                            }
                            changed = applied or changed;
                        },
                    }
                },
                .failed => changed = noteDaemonChatTailFailure(target_thread, "remote daemon chat turn is unavailable") or changed,
                .canceled => changed = noteDaemonChatTailFailure(target_thread, "remote daemon chat tail was canceled") or changed,
            }
        }
        result.deinit();
        var removed = self.chat_controller.remote_tail_dispatches.swapRemove(index);
        removed.deinit(self.allocator);
    }
    return changed;
}

/// Dispatch half of the tail poll: when this thread's turn is due and has no
/// long-poll parked already, hand the RPC to a worker so the render thread
/// never blocks in daemon IPC. Pacing is decided at service time from the
/// reply (news, over-cap heartbeat, timeout, or failure).
pub fn pollDaemonChatTurn(self: anytype, project_index: usize, thread: *ChatThread) bool {
    if (threadUsesRemoteRuntime(thread)) return pollRemoteDaemonChatTurn(self, project_index, thread);
    const chat = &self.chat_controller;

    const page_alloc = std.heap.page_allocator;
    const send_state = thread.send_state;
    const now_ms = monotonicMs();
    send_state.mutex.lock();
    const active = send_state.status == .pending and send_state.daemon_owned and send_state.daemon_turn_id != null;
    // One long-poll in flight per turn: skip until pollSend services it.
    const tail_in_flight = active and daemonTailSlotIndex(chat, send_state.daemon_turn_id.?) != null;
    const poll_due = active and !tail_in_flight and
        daemonChatPollDue(send_state.daemon_last_poll_ms, now_ms, send_state.daemon_poll_backoff_ms);
    if (poll_due) send_state.daemon_last_poll_ms = now_ms;
    const turn_id = if (poll_due)
        page_alloc.dupe(u8, send_state.daemon_turn_id.?) catch null
    else
        null;
    const after_seq = send_state.daemon_last_seq;
    send_state.mutex.unlock();

    const owned_turn_id = turn_id orelse return false;

    const response_buffer = chat.daemonTailResponseBuffer(self.allocator) catch |err| {
        log.warn("failed to allocate daemon chat tail buffer: {s}", .{@errorName(err)});
        page_alloc.free(owned_turn_id);
        return false;
    };
    const pref_path = page_alloc.dupe(u8, self.storage.pref_path) catch {
        page_alloc.free(owned_turn_id);
        return false;
    };
    const args = page_alloc.create(DaemonTailWorkerArgs) catch {
        page_alloc.free(owned_turn_id);
        page_alloc.free(pref_path);
        return false;
    };
    args.* = .{
        .pref_path = pref_path,
        .turn_id = owned_turn_id,
        .after_seq = after_seq,
        .started_at_ms = now_ms,
        .response_buffer = response_buffer,
    };
    chat.daemon_tail_slots.append(page_alloc, .{ .args = args }) catch |err| {
        log.warn("failed to track daemon chat tail worker: {s}", .{@errorName(err)});
        args.destroy();
        return false;
    };
    const slot = &chat.daemon_tail_slots.items[chat.daemon_tail_slots.items.len - 1];
    slot.worker = std.Thread.spawn(.{}, daemonTailWorkerMain, .{ &chat.daemon_tail_connection, args }) catch |err| {
        log.warn("failed to spawn daemon chat tail worker: {s}", .{@errorName(err)});
        _ = chat.daemon_tail_slots.pop();
        args.destroy();
        return false;
    };
    return false;
}

/// Service half of the tail poll (main thread, from pollSend): joins every
/// finished worker, applies pacing from its reply, and commits the response
/// to whichever thread still owns the tailed turn.
pub fn serviceDaemonChatTailWorker(self: anytype) bool {
    const chat = &self.chat_controller;
    var changed = false;
    var index: usize = 0;
    while (index < chat.daemon_tail_slots.items.len) {
        const slot = chat.daemon_tail_slots.items[index];
        if (!slot.args.done.load(.acquire)) {
            index += 1;
            continue;
        }
        if (slot.worker) |worker| worker.join();
        _ = chat.daemon_tail_slots.swapRemove(index);
        changed = commitDaemonChatTail(self, slot.args) or changed;
    }
    return changed;
}

fn commitDaemonChatTail(self: anytype, args: *DaemonTailWorkerArgs) bool {
    defer args.destroy();
    const elapsed_ms = monotonicMs() - args.started_at_ms;

    const thread = threadByDaemonTurnId(self, args.turn_id) orelse return false;
    const send_state = thread.send_state;
    send_state.mutex.lock();
    const still_active = send_state.status == .pending and send_state.daemon_owned;
    // Failure pacing (transport error, not-found, apply error): the next poll
    // waits at least FACTOR× the measured round trip so a flapping daemon is
    // tailed at spaced intervals instead of every frame. A successful
    // long-poll reply re-paces below from what it carried.
    send_state.daemon_poll_backoff_ms = daemonChatPollBackoffMs(elapsed_ms);
    send_state.mutex.unlock();
    if (!still_active) return false;

    if (args.failed) {
        return noteDaemonChatTailFailure(thread, "daemon chat turn is unavailable (daemon may have restarted mid-turn)");
    }
    const response = args.response orelse return false;

    // JSON-RPC not_found (turn gone after restart / interrupted sweep with no
    // live memory) — surface immediately rather than spinning.
    const applied = switch (applyDaemonChatTurnTailResponse(self, thread, response)) {
        .not_found => return noteDaemonChatTailFailure(thread, "daemon chat turn not found after reconnect; message is preserved above"),
        .apply_failed => |err| {
            log.warn("failed to apply daemon chat turn tail: {s}", .{@errorName(err)});
            return noteDaemonChatTailFailure(thread, "failed to apply daemon chat turn");
        },
        .applied => |applied| applied,
    };
    send_state.mutex.lock();
    send_state.daemon_poll_backoff_ms = daemonChatTailBackoffMs(applied, elapsed_ms);
    if (applied) send_state.daemon_tail_fail_count = 0;
    send_state.mutex.unlock();
    return applied;
}

/// Resolves the live thread that owns a daemon turn id; the worker's target
/// may have been reset or deleted while the RPC was in flight.
fn threadByDaemonTurnId(self: anytype, turn_id: []const u8) ?*ChatThread {
    // Tail workers can finish many times during one turn. Resolve through the
    // validated active-send set so the common path locks only in-flight
    // threads, not every historical thread in every workspace.
    if (!activeSendRefsValid(self)) rebuildActiveSendRefs(self) catch return threadByDaemonTurnIdSlow(self, turn_id);
    for (self.chat_controller.active_send_refs.items) |ref| {
        const thread = &self.project_controller.projects.items[ref.project_index].threads.items[ref.thread_index];
        const send_state = ref.send_state;
        send_state.mutex.lock();
        defer send_state.mutex.unlock();
        const current = send_state.daemon_turn_id orelse continue;
        if (std.mem.eql(u8, current, turn_id)) return thread;
    }
    return null;
}

fn threadByDaemonTurnIdSlow(self: anytype, turn_id: []const u8) ?*ChatThread {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            const send_state = thread.send_state;
            send_state.mutex.lock();
            defer send_state.mutex.unlock();
            const current = send_state.daemon_turn_id orelse continue;
            if (std.mem.eql(u8, current, turn_id)) return thread;
        }
    }
    return null;
}

/// Outcome of one tail page. The response is parsed exactly once here; the
/// not_found check and the apply step share that parse instead of each
/// re-parsing the page (which used to happen on every poll).
const DaemonTailOutcome = union(enum) {
    not_found,
    apply_failed: anyerror,
    applied: bool,
};

fn applyDaemonChatTurnTailResponse(self: anytype, thread: *ChatThread, response: []const u8) DaemonTailOutcome {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, response, .{}) catch |err| {
        return .{ .apply_failed = err };
    };
    defer parsed.deinit();
    if (daemonTailValueIsNotFound(parsed.value)) return .not_found;
    const applied = applyDaemonChatTurnTailValue(self, thread, parsed.value) catch |err| {
        return .{ .apply_failed = err };
    };
    return .{ .applied = applied };
}

fn daemonTailValueIsNotFound(root: std.json.Value) bool {
    if (root != .object) return false;
    const err_val = root.object.get("error") orelse return false;
    if (err_val != .object) return false;
    const code = jsonValueString(err_val.object.get("code") orelse .null) orelse return false;
    return std.mem.eql(u8, code, "not_found") or std.mem.eql(u8, code, "resource_not_found");
}

/// Amendment-2 F5: after enough consecutive tail failures, resolve the send to
/// a visible failed state so the GUI does not spin forever. Message content
/// stays in the in-memory transcript (and may already be staged in the store).
fn noteDaemonChatTailFailure(thread: *ChatThread, message: []const u8) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (send_state.status != .pending or !send_state.daemon_owned) return false;
    send_state.daemon_tail_fail_count +|= 1;
    if (send_state.daemon_tail_fail_count < DAEMON_CHAT_TAIL_FAIL_THRESHOLD) return false;
    if (send_state.error_message) |old| std.heap.page_allocator.free(old);
    send_state.error_message = std.heap.page_allocator.dupe(u8, message) catch null;
    send_state.status = .failed;
    send_state.ui_revision +%= 1;
    return true;
}

fn daemonChatPollDue(last_poll_ms: i64, now_ms: i64, backoff_ms: i64) bool {
    return last_poll_ms < 0 or now_ms < last_poll_ms or
        now_ms - last_poll_ms >= DAEMON_CHAT_POLL_INTERVAL_MS + backoff_ms;
}

/// Extra wait before the next tail poll so the render thread spends at most
/// ~1/FACTOR of its time blocked in daemon IPC: the next poll starts no
/// sooner than FACTOR× the measured round trip. Fast responses (≤ interval /
/// factor) keep the plain 16ms cadence; the cap keeps a flapping daemon
/// polled about once a second.
fn daemonChatPollBackoffMs(elapsed_ms: i64) i64 {
    const budget_ms = elapsed_ms * DAEMON_CHAT_POLL_BUDGET_FACTOR - DAEMON_CHAT_POLL_INTERVAL_MS;
    return std.math.clamp(budget_ms, 0, DAEMON_CHAT_POLL_BACKOFF_MAX_MS);
}

/// Pacing after a successful long-poll reply. The daemon parks the tail up to
/// DAEMON_CHAT_TAIL_WAIT_MS and answers as soon as there is news, so the
/// measured round trip says nothing about daemon cost any more:
/// - news applied: re-arm at the display cadence;
/// - an empty reply well before the wait elapsed: the daemon refused to park
///   (shared long-poll cap), so space the retries;
/// - an empty reply after the full wait: a plain timeout, re-arm now.
fn daemonChatTailBackoffMs(had_news: bool, elapsed_ms: i64) i64 {
    if (had_news) return 0;
    if (elapsed_ms < @as(i64, DAEMON_CHAT_TAIL_WAIT_MS) / 2) return DAEMON_CHAT_TAIL_HEARTBEAT_RETRY_MS;
    return 0;
}

test "daemon tail hydrates the missing user row for externally started turns" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "external turn");
    defer thread.deinit(allocator);
    thread.send_state.status = .pending;
    thread.send_state.daemon_owned = true;

    const HydrateState = struct {
        allocator: std.mem.Allocator,
        dirty: usize = 0,
        fn markDirty(self: *@This()) void {
            self.dirty += 1;
        }
        // Comptime requirement of the anytype tail applier; the test response
        // carries no events, so this never runs.
        fn applyDaemonChatEventLocked(_: *@This(), _: *SendState, _: []const u8, _: []const u8) !void {}
    };
    var state: HydrateState = .{ .allocator = allocator };
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"status":"running","events":[],"next_seq":1,"user_message_id":"web-turn:u1","user_prompt":"hello from web"}}
    ;
    try std.testing.expect(try applyDaemonChatTurnTail(&state, &thread, response));
    try std.testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    const row = thread.messages.items[0];
    try std.testing.expect(row.role == .user);
    try std.testing.expectEqualStrings("You", row.author);
    try std.testing.expectEqualStrings("hello from web", row.body);
    try std.testing.expectEqualStrings("web-turn:u1", row.message_id.?);

    // Idempotent across polls: the same identity never duplicates the row
    // (this also covers desktop-originated sends, whose staged user row
    // already carries the acceptance id).
    _ = try applyDaemonChatTurnTail(&state, &thread, response);
    try std.testing.expectEqual(@as(usize, 1), thread.messages.items.len);

    // Agent-sent prompts keep the sender the daemon staged.
    const agent_response =
        \\{"jsonrpc":"2.0","id":2,"result":{"status":"running","events":[],"next_seq":1,"user_message_id":"agent-turn:u2","user_prompt":"from parent","user_author":"Agent \u00b7 Planner"}}
    ;
    _ = try applyDaemonChatTurnTail(&state, &thread, agent_response);
    try std.testing.expectEqual(@as(usize, 2), thread.messages.items.len);
    try std.testing.expectEqualStrings("Agent \u{00B7} Planner", thread.messages.items[1].author);
}

test "daemon tail cursor advances only after an event applies" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "retry event");
    defer thread.deinit(allocator);
    thread.send_state.status = .pending;
    thread.send_state.daemon_owned = true;

    const RejectState = struct {
        allocator: std.mem.Allocator,
        fn markDirty(_: *@This()) void {}
        fn applyDaemonChatEventLocked(_: *@This(), _: *SendState, _: []const u8, _: []const u8) !void {
            return error.TestEventRejected;
        }
    };
    var state: RejectState = .{ .allocator = allocator };
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"status":"running","events":[{"seq":1,"kind":"diff","payload_json":"{}"}],"next_seq":2}}
    ;
    try std.testing.expectError(error.TestEventRejected, applyDaemonChatTurnTail(&state, &thread, response));
    try std.testing.expectEqual(@as(u64, 0), thread.send_state.daemon_last_seq);
}

test "remote routed tails reuse terminal and error state transitions" {
    const allocator = std.testing.allocator;
    const TailState = struct {
        allocator: std.mem.Allocator,
        fn markDirty(_: *@This()) void {}
        fn applyDaemonChatEventLocked(_: *@This(), _: *SendState, _: []const u8, _: []const u8) !void {}
    };
    var state: TailState = .{ .allocator = allocator };

    var completed = try ChatThread.init(allocator, "remote complete");
    defer completed.deinit(allocator);
    try std.testing.expectEqual(.updated, try completed.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = "repo-api",
    }));
    try completed.pinRuntimeRoute(allocator, "0123456789abcdef0123456789abcdef");
    completed.send_state.status = .pending;
    completed.send_state.daemon_owned = true;
    try std.testing.expect(try applyDaemonChatTurnTail(&state, &completed,
        \\{"jsonrpc":"2.0","id":7,"result":{"status":"completed","events":[],"provider_thread_id":"provider-thread","result_reply_text":"done"}}
    ));
    try std.testing.expectEqual(SendStatus.completed, completed.send_state.status);

    var failed = try ChatThread.init(allocator, "remote failed");
    defer failed.deinit(allocator);
    try std.testing.expectEqual(.updated, try failed.selectRuntimeRoute(allocator, .{
        .profile_id = "remote-box",
        .repository_id = "repo-api",
    }));
    try failed.pinRuntimeRoute(allocator, "0123456789abcdef0123456789abcdef");
    failed.send_state.status = .pending;
    failed.send_state.daemon_owned = true;
    try std.testing.expect(try applyDaemonChatTurnTail(&state, &failed,
        \\{"jsonrpc":"2.0","id":8,"result":{"status":"failed","events":[],"error_message":"remote provider failed"}}
    ));
    try std.testing.expectEqual(SendStatus.failed, failed.send_state.status);
    try std.testing.expectEqualStrings("remote provider failed", failed.send_state.error_message.?);

    var interrupted = try ChatThread.init(allocator, "remote interrupted");
    defer interrupted.deinit(allocator);
    interrupted.send_state.status = .pending;
    interrupted.send_state.daemon_owned = true;
    try std.testing.expect(try applyDaemonChatTurnTail(&state, &interrupted,
        \\{"jsonrpc":"2.0","id":9,"result":{"status":"interrupted","events":[],"error_message":"The daemon restarted before the provider reply completed."}}
    ));
    try std.testing.expectEqual(SendStatus.failed, interrupted.send_state.status);
    try std.testing.expectEqualStrings(
        "The daemon restarted before the provider reply completed.",
        interrupted.send_state.error_message.?,
    );

    var signed_out = try ChatThread.init(allocator, "remote signed out");
    defer signed_out.deinit(allocator);
    signed_out.send_state.status = .pending;
    signed_out.send_state.daemon_owned = true;
    try std.testing.expect(try applyDaemonChatTurnTail(&state, &signed_out,
        \\{"jsonrpc":"2.0","id":10,"result":{"status":"failed","events":[],"error_message":"opaque","failure_reason":"provider_not_authenticated"}}
    ));
    try std.testing.expectEqual(SendStatus.failed, signed_out.send_state.status);
    try std.testing.expect(std.mem.indexOf(u8, signed_out.send_state.error_message.?, "Sign in") != null);
}

/// True when the thread transcript already carries a row with this durable
/// identity (acceptance-staged user rows and adopted daemon rows both qualify).
fn threadHasMessageId(thread: *const ChatThread, message_id: []const u8) bool {
    for (thread.messages.items) |message| {
        const existing = message.message_id orelse continue;
        if (std.mem.eql(u8, existing, message_id)) return true;
    }
    return false;
}

/// A daemon title may replace the fallback it was generated against, a
/// placeholder, or the in-flight title it refines, but never a manual rename.
fn canApplyDaemonGeneratedTitle(current_title: []const u8, expected_title: []const u8, previous_title: ?[]const u8) bool {
    if (expected_title.len == 0) return false;
    if (previous_title) |previous| {
        if (std.mem.eql(u8, current_title, previous)) return true;
    }
    return std.mem.eql(u8, current_title, expected_title) or
        chat_threads.isPlaceholderThreadTitle(current_title);
}

fn daemonProviderFailureMessage(reason: ?[]const u8, fallback: []const u8) []const u8 {
    const value = reason orelse return fallback;
    if (std.mem.eql(u8, value, "provider_unavailable")) {
        return "The selected provider is unavailable on this runtime. Install or configure it, then try again.";
    }
    if (std.mem.eql(u8, value, "provider_not_authenticated")) {
        return "The selected provider is not authenticated on this runtime. Sign in there, then try again.";
    }
    return fallback;
}

test "daemon generated title replaces a stale opening placeholder" {
    try std.testing.expect(canApplyDaemonGeneratedTitle("Opening prompt", "Opening prompt", null));
    try std.testing.expect(canApplyDaemonGeneratedTitle("New thread", "Opening prompt", null));
    try std.testing.expect(canApplyDaemonGeneratedTitle("New Chat", "Opening prompt", null));
    try std.testing.expect(!canApplyDaemonGeneratedTitle("Manual title", "Opening prompt", null));
    // The completion refinement replaces the in-flight title it supersedes.
    try std.testing.expect(canApplyDaemonGeneratedTitle("Early Title", "Opening prompt", "Early Title"));
    try std.testing.expect(!canApplyDaemonGeneratedTitle("Manual title", "Opening prompt", "Early Title"));
}

pub fn applyDaemonChatTurnTail(self: anytype, thread: *ChatThread, response: []const u8) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, response, .{});
    defer parsed.deinit();
    return applyDaemonChatTurnTailValue(self, thread, parsed.value);
}

pub fn applyDaemonChatTurnTailValue(self: anytype, thread: *ChatThread, root: std.json.Value) !bool {
    const result = try jsonRpcResult(root);
    if (result != .object) return error.InvalidDaemonResponse;
    const status_text = jsonValueString(result.object.get("status") orelse .null) orelse "running";
    const events = result.object.get("events") orelse .null;
    var changed = false;

    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (send_state.status != .pending) return false;

    // A finished turn keeps its fold until its saved rows (which carry their own
    // marks) are adopted, see `pollThreadSend`; a failed one shows everything.
    if (!std.mem.eql(u8, status_text, "completed")) crew_exchanges.noteTail(thread.local_thread_id, result.object);
    if (result.object.get("quiet")) |value| send_state.quiet = value == .bool and value.bool;
    if (jsonValueString(result.object.get("provider_thread_id") orelse .null)) |thread_id| {
        try replacePageOwned(&send_state.provisional_provider_thread_id, thread_id);
    }
    if (jsonValueString(result.object.get("active_turn_id") orelse .null)) |turn_id| {
        try replacePageOwned(&send_state.active_turn_id, turn_id);
    }
    // Attach hydration: turns started from another client (web/CLI/MCP) never
    // staged a local user row, so the desktop transcript was missing the
    // prompt. Mirror it from the tail's acceptance identity; keyed by
    // user_message_id so desktop-originated sends (row already staged with
    // the same id) and repeated polls stay idempotent.
    if (jsonValueString(result.object.get("user_message_id") orelse .null)) |user_message_id| {
        // R6: a companion-sent prompt carries its sender.
        message_senders.noteJson(user_message_id, result.object.get("user_sender"));
        // What Verde wrote when the user left a decision to a companion: a new
        // host says so and sends no prompt, an old one still sends the text.
        delegation_events.noteJson(user_message_id, result.object.get("system_event"));
        // A routine run's prompt is drawn as the routine, not as the user's.
        if (jsonValueString(result.object.get("user_prompt") orelse .null)) |prompt| message_senders.noteRoutineJson(result.object.get("user_sender"), prompt);
        if (jsonValueString(result.object.get("user_prompt") orelse .null)) |user_prompt| {
            if (!threadHasMessageId(thread, user_message_id)) {
                // Agent-sent prompts carry their sender; only human prompts read "You".
                const author = jsonValueString(result.object.get("user_author") orelse .null) orelse "You";
                const owned_author = try self.allocator.dupeSentinel(u8, author, 0);
                errdefer self.allocator.free(owned_author);
                const owned_body = try self.allocator.dupeSentinel(u8, user_prompt, 0);
                errdefer self.allocator.free(owned_body);
                const owned_extra = try self.allocator.alloc(ChatImageAttachment, 0);
                errdefer self.allocator.free(owned_extra);
                const owned_id = try self.allocator.dupe(u8, user_message_id);
                errdefer self.allocator.free(owned_id);
                try thread.messages.append(self.allocator, .{
                    .role = .user,
                    .author = owned_author,
                    .body = owned_body,
                    .extra_images = owned_extra,
                    .message_id = owned_id,
                });
                thread.touch();
                changed = true;
            }
        }
    }
    if (events == .array) {
        for (events.array.items) |event_value| {
            if (event_value != .object) continue;
            const seq = jsonValueU64(event_value.object.get("seq") orelse .null) orelse continue;
            const kind = jsonValueString(event_value.object.get("kind") orelse .null) orelse continue;
            const payload_json = jsonValueString(event_value.object.get("payload_json") orelse .null) orelse "{}";
            try self.applyDaemonChatEventLocked(send_state, kind, payload_json);
            if (seq > send_state.daemon_last_seq) send_state.daemon_last_seq = seq;
            changed = true;
        }
    }
    if (result.object.get("pending_approval")) |approval_value| {
        if (try syncDaemonPendingApprovalLocked(send_state, approval_value)) changed = true;
    }
    const next_not_asking = if (result.object.get("not_asking")) |v| (v == .bool and v.bool) else false;
    if (send_state.not_asking != next_not_asking) {
        send_state.not_asking = next_not_asking;
        changed = true;
    }
    // The daemon titles the opening prompt while the reply streams, then may
    // refine it at completion, so adopt a durable title from any page.
    if (jsonValueString(result.object.get("generated_title") orelse .null)) |generated_title| {
        const expected_title = jsonValueString(result.object.get("generated_title_expected") orelse .null) orelse "";
        const previous_title = jsonValueString(result.object.get("generated_title_previous") orelse .null);
        if (!std.mem.eql(u8, thread.title, generated_title) and
            canApplyDaemonGeneratedTitle(thread.title, expected_title, previous_title))
        {
            const owned_title = try self.allocator.dupeSentinel(u8, generated_title, 0);
            self.allocator.free(thread.title);
            thread.title = owned_title;
            thread.committed = true;
            changed = true;
        }
    }
    if (std.mem.eql(u8, status_text, "completed")) {
        const provider_thread_id = jsonValueString(result.object.get("provider_thread_id") orelse .null) orelse send_state.provisional_provider_thread_id orelse "";
        const reply_text = jsonValueString(result.object.get("result_reply_text") orelse .null) orelse "";
        send_state.result = .{
            .provider_thread_id = try std.heap.page_allocator.dupe(u8, provider_thread_id),
            .reply_text = try std.heap.page_allocator.dupe(u8, reply_text),
        };
        send_state.status = .completed;
        changed = true;
    } else if (std.mem.eql(u8, status_text, "failed")) {
        var failure_buf: [96]u8 = undefined;
        const fallback = jsonValueString(result.object.get("error_message") orelse .null) orelse providerNotice(&failure_buf, thread.provider, "request failed.", "Provider request failed.");
        const reason = jsonValueString(result.object.get("failure_reason") orelse .null);
        const message = daemonProviderFailureMessage(reason, fallback);
        send_state.error_message = try std.heap.page_allocator.dupe(u8, message);
        send_state.status = .failed;
        changed = true;
    } else if (std.mem.eql(u8, status_text, "aborted")) {
        send_state.status = .aborted;
        changed = true;
    } else if (std.mem.eql(u8, status_text, "interrupted")) {
        const message = jsonValueString(result.object.get("error_message") orelse .null) orelse
            "The daemon restarted before the provider reply completed.";
        send_state.error_message = try std.heap.page_allocator.dupe(u8, message);
        send_state.status = .failed;
        changed = true;
    }
    if (changed) send_state.ui_revision +%= 1;
    return changed;
}

fn applyDaemonMessageEventLocked(
    allocator: std.mem.Allocator,
    send_state: *SendState,
    payload_json: []const u8,
) !void {
    flushPendingAssistantTextLocked(send_state, allocator);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDaemonResponse;
    const object = parsed.value.object;
    const title = jsonValueString(object.get("title") orelse .null) orelse "System";
    const body = jsonValueString(object.get("body") orelse .null) orelse "";
    var event_owned = false;
    const owned_author = try allocator.dupe(u8, title);
    errdefer if (!event_owned) allocator.free(owned_author);
    const owned_body = try allocator.dupe(u8, body);
    errdefer if (!event_owned) allocator.free(owned_body);
    // M4-P4 fix: honor a payload identity when the daemon event carries
    // one (transcript_apply keys the committed row by the same value), so
    // the projection row lands id-carrying without waiting for terminal
    // adoption.
    const payload_message_id = if (jsonValueString(object.get("message_id") orelse .null)) |value|
        try allocator.dupe(u8, value)
    else
        null;
    errdefer if (!event_owned) if (payload_message_id) |value| allocator.free(value);
    // R6: a companion's steer or message names its sender.
    if (payload_message_id) |value| message_senders.noteJson(value, object.get("sender"));
    if (payload_message_id) |value| delegation_events.noteJson(value, object.get("system_event"));
    message_senders.noteRoutineJson(object.get("sender"), body);
    const side_role = jsonValueString(object.get("mid_task_role") orelse .null) orelse "";
    var event: PendingTimelineEvent = .{
        .role = if (std.mem.eql(u8, side_role, "user")) .user else if (std.mem.eql(u8, side_role, "assistant")) .assistant else .system,
        .author = owned_author,
        .body = owned_body,
        .updated_at_ms = unixTimestampMs(),
        .message_id = payload_message_id,
    };
    event_owned = true;
    errdefer event.deinit(allocator);
    if (object.get("images")) |images| if (images == .array) {
        try event.images.ensureTotalCapacity(allocator, images.array.items.len);
        for (images.array.items) |image| {
            if (image != .object) return error.InvalidDaemonResponse;
            const path = jsonValueString(image.object.get("path") orelse .null) orelse return error.InvalidDaemonResponse;
            const mime = jsonValueString(image.object.get("mime") orelse .null) orelse "";
            const byte_size = jsonValueU64(image.object.get("byte_size") orelse .null) orelse 0;
            event.images.appendAssumeCapacity(try ChatImageAttachment.init(allocator, path, mime, byte_size));
        }
    };
    try send_state.pending_events.append(allocator, event);
}

pub fn applyDaemonChatEventLocked(self: anytype, send_state: *SendState, kind: []const u8, payload_json: []const u8) !void {
    _ = self;
    if (std.mem.eql(u8, kind, "assistant_delta")) {
        const text = daemonPayloadStringAlloc(payload_json, "text") orelse return;
        defer std.heap.page_allocator.free(text);
        try send_state.partial_text.appendSlice(std.heap.page_allocator, text);
    } else if (std.mem.eql(u8, kind, "message") or std.mem.eql(u8, kind, "steer")) {
        try applyDaemonMessageEventLocked(std.heap.page_allocator, send_state, payload_json);
    } else if (std.mem.eql(u8, kind, "reaction")) {
        // R8: a message's reactions changed (any device, or a companion).
        var parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, payload_json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidDaemonResponse;
        const message_id = jsonValueString(parsed.value.object.get("message_id") orelse .null) orelse return;
        message_reactions.noteJson(message_id, parsed.value.object.get("reactions"), true);
        send_state.ui_revision +%= 1;
    } else if (std.mem.eql(u8, kind, "tool_call")) {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, payload_json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidDaemonResponse;
        const object = parsed.value.object;
        const call_id = jsonValueString(object.get("call_id") orelse .null) orelse "";
        const title = jsonValueString(object.get("title") orelse .null) orelse "";
        const kind_text = jsonValueString(object.get("kind") orelse .null);
        const status_text = jsonValueString(object.get("status") orelse .null);
        const update: provider_types.ToolCallUpdate = .{
            .call_id = call_id,
            .title = title,
            .kind = if (kind_text) |value| parseToolCallKind(value) else null,
            .status = if (status_text) |value| parseToolCallStatus(value) else null,
            .input = jsonValueString(object.get("input") orelse .null),
            .output = jsonValueString(object.get("output") orelse .null),
            .error_text = jsonValueString(object.get("error_text") orelse .null),
            .locations = jsonValueString(object.get("locations") orelse .null),
            .raw = jsonValueString(object.get("raw") orelse .null),
            .transcript = jsonValueString(object.get("transcript") orelse .null),
            .transcript_delta = jsonValueString(object.get("transcript_delta") orelse .null),
        };
        // Content-less reasoning drives the "Thinking" header indicator
        // instead of a timeline row; mirror the GUI-owned stream path.
        if (transientThinkStatus(update)) |thinking| {
            // The durable reducer (transcript_apply) skips only pending or
            // in-progress think; a terminal one ends the assistant segment.
            // Split identically, or the live row concatenates two committed
            // rows (Codex reasons between its reply to the prompt and its
            // reply to a steer) and turn adoption can never match.
            if (!thinking) flushPendingAssistantTextLocked(send_state, std.heap.page_allocator);
            if (send_state.thinking and !thinking) send_state.thinking_cleared_at_ms = monotonicMs();
            send_state.thinking = thinking;
            return;
        }
        // Flush like the GUI-owned stream path does, so tool rows land
        // between assistant text segments instead of stacking above one
        // ever-growing trailing bubble on daemon-owned turns. Updates to an
        // existing row (a parallel subagent streaming into its card) insert
        // nothing, so they must not split the reply; transcript_apply agrees.
        if (!hasPendingToolCallEvent(send_state.pending_events.items, update.call_id)) {
            flushPendingAssistantTextLocked(send_state, std.heap.page_allocator);
        }
        try upsertPendingToolCallEvent(std.heap.page_allocator, &send_state.pending_events, update);
        try adoptPendingSkillUses(send_state.pending_events.items, update.call_id, object.get("skill_uses"));
    } else if (std.mem.eql(u8, kind, "diff")) {
        try applyDaemonDiffEventLocked(send_state, payload_json);
    } else if (std.mem.eql(u8, kind, "thread_id")) {
        if (daemonPayloadStringAlloc(payload_json, "thread_id")) |thread_id| {
            defer std.heap.page_allocator.free(thread_id);
            try replacePageOwned(&send_state.provisional_provider_thread_id, thread_id);
        }
    } else if (std.mem.eql(u8, kind, "turn_id")) {
        if (daemonPayloadStringAlloc(payload_json, "turn_id")) |turn_id| {
            defer std.heap.page_allocator.free(turn_id);
            try replacePageOwned(&send_state.active_turn_id, turn_id);
        }
    }
}

/// Attaches the skills a tool event says it opened to that call's live row.
fn adoptPendingSkillUses(events: []PendingTimelineEvent, call_id: []const u8, value: ?std.json.Value) !void {
    if (value == null or events.len == 0) return;
    // Id-less events are append-only, so theirs is the newest row.
    const target = if (call_id.len == 0) &events[events.len - 1] else for (events) |*event| {
        if (std.mem.eql(u8, event.tool_call_id orelse continue, call_id)) break event;
    } else return;
    _ = try skill_uses.adopt(std.heap.page_allocator, &target.skill_uses, value);
}

pub fn applyDaemonDiffEventLocked(send_state: *SendState, payload_json: []const u8) !void {
    const allocator = std.heap.page_allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDaemonResponse;
    const files_value = parsed.value.object.get("files") orelse return error.InvalidDaemonResponse;
    if (files_value != .array) return error.InvalidDaemonResponse;

    var files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer files.deinit(allocator);
    for (files_value.array.items) |file_value| {
        if (file_value != .object) continue;
        const path = jsonValueString(file_value.object.get("path") orelse .null) orelse continue;
        const additions = jsonValueI64(file_value.object.get("additions") orelse .null) orelse 0;
        const deletions = jsonValueI64(file_value.object.get("deletions") orelse .null) orelse 0;
        try files.append(allocator, .{
            .path = path,
            .additions = additions,
            .deletions = deletions,
            .patch = jsonValueString(file_value.object.get("patch") orelse .null),
        });
    }
    if (files.items.len == 0) return;

    flushPendingAssistantTextLocked(send_state, allocator);
    const scope_text = jsonValueString(parsed.value.object.get("scope") orelse .null) orelse "incremental";
    const scope: provider_types.StreamDiffScope = if (std.mem.eql(u8, scope_text, "turn_snapshot"))
        .turn_snapshot
    else
        .incremental;
    utils.applyPendingDiffUpdateLocked(allocator, send_state, .{
        .files = files.items,
        .scope = scope,
    });
}

pub fn parseToolCallKind(value: []const u8) provider_types.ToolCallKind {
    if (std.mem.eql(u8, value, "read")) return .read;
    if (std.mem.eql(u8, value, "edit")) return .edit;
    if (std.mem.eql(u8, value, "delete")) return .delete;
    if (std.mem.eql(u8, value, "move")) return .move;
    if (std.mem.eql(u8, value, "search")) return .search;
    if (std.mem.eql(u8, value, "execute")) return .execute;
    if (std.mem.eql(u8, value, "think")) return .think;
    if (std.mem.eql(u8, value, "fetch")) return .fetch;
    if (std.mem.eql(u8, value, "mcp")) return .mcp;
    if (std.mem.eql(u8, value, "subagent")) return .subagent;
    return .other;
}

pub fn parseToolCallStatus(value: []const u8) provider_types.ToolCallStatus {
    if (std.mem.eql(u8, value, "pending")) return .pending;
    if (std.mem.eql(u8, value, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, value, "completed")) return .completed;
    if (std.mem.eql(u8, value, "failed")) return .failed;
    if (std.mem.eql(u8, value, "cancelled")) return .cancelled;
    return .unknown;
}

fn resetStreamRevealLocked(send_state: *SendState) void {
    send_state.reveal_len = 0;
    send_state.reveal_last_ms = 0;
    send_state.reveal_hold = 0;
}

/// Refresh the hold-back for the revealed prefix. Linear in the revealed
/// text (a newline scan plus the last few lines); runs only when the reveal
/// moved, so idle frames never pay for it.
fn refreshStreamRevealHoldLocked(send_state: *SendState) void {
    const text = send_state.partial_text.items;
    const revealed = @min(send_state.reveal_len, text.len);
    send_state.reveal_hold = zig_markdown.streamingHoldLength(text[0..revealed]);
}

/// Next reveal length: a fraction of the backlog per elapsed time with a
/// per-millisecond floor, whole text once the backlog passes the cap.
fn streamRevealStep(revealed: usize, total: usize, dt_ms: i64, tau_ms: f32) usize {
    if (revealed >= total) return total;
    const backlog = total - revealed;
    if (backlog > STREAM_REVEAL_MAX_BACKLOG) return total;
    const dt: f32 = @floatFromInt(std.math.clamp(dt_ms, 0, 100));
    const proportional = @as(f32, @floatFromInt(backlog)) * (1.0 - @exp(-dt / tau_ms));
    const floor = STREAM_REVEAL_MIN_CHARS_PER_MS * dt;
    const step: usize = @intFromFloat(@ceil(@max(proportional, floor)));
    return @min(total, revealed + @max(step, 1));
}

/// Move `index` forward past UTF-8 continuation bytes so a reveal never
/// splits a multi-byte character.
fn utf8BoundaryAtOrAfter(text: []const u8, index: usize) usize {
    var i = index;
    while (i < text.len and (text[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

/// Advance the per-frame reveal. Returns true when the shown text changed.
fn advanceStreamRevealLocked(send_state: *SendState, now_ms: i64, tau_ms: f32) bool {
    const text = send_state.partial_text.items;
    if (send_state.local_command) {
        const changed = send_state.reveal_len != text.len;
        send_state.reveal_len = text.len;
        send_state.reveal_hold = 0;
        return changed;
    }
    // Text flushed into a timeline row mid-turn: restart from the new tail.
    if (send_state.reveal_len > text.len) {
        send_state.reveal_len = text.len;
        refreshStreamRevealHoldLocked(send_state);
    }
    const dt_ms: i64 = if (send_state.reveal_last_ms == 0) DAEMON_CHAT_POLL_INTERVAL_MS else now_ms - send_state.reveal_last_ms;
    send_state.reveal_last_ms = now_ms;
    if (send_state.reveal_len == text.len) return false;
    const next = utf8BoundaryAtOrAfter(text, streamRevealStep(send_state.reveal_len, text.len, dt_ms, tau_ms));
    if (next == send_state.reveal_len) return false;
    send_state.reveal_len = next;
    refreshStreamRevealHoldLocked(send_state);
    return true;
}

/// Continuous-frame signal: the current thread still has streamed text to
/// reveal. False whenever nothing is streaming, so idle frames stay zero.
pub fn streamRevealAnimating(self: anytype) bool {
    if (self.project_controller.projects.items.len == 0) return false;
    const send_state = self.currentThread().send_state;
    if (!send_state.mutex.tryLock()) return false;
    defer send_state.mutex.unlock();
    return send_state.status == .pending and send_state.streamRevealPending();
}

test "stream reveal advances per frame and clamps after a flush" {
    var send_state: SendState = .{};
    defer send_state.partial_text.deinit(std.heap.page_allocator);
    try send_state.partial_text.appendSlice(std.heap.page_allocator, "hello streamed world");
    send_state.status = .pending;
    try std.testing.expect(advanceStreamRevealLocked(&send_state, 1_000, STREAM_REVEAL_TAU_MS));
    try std.testing.expect(send_state.reveal_len > 0 and send_state.reveal_len < send_state.partial_text.items.len);
    try std.testing.expectEqualStrings(send_state.partial_text.items[0..send_state.reveal_len], send_state.streamRevealedText());
    send_state.partial_text.clearRetainingCapacity();
    try std.testing.expect(!advanceStreamRevealLocked(&send_state, 1_016, STREAM_REVEAL_TAU_MS));
    try std.testing.expectEqual(@as(usize, 0), send_state.reveal_len);
    send_state.local_command = true;
    try send_state.partial_text.appendSlice(std.heap.page_allocator, "tail text");
    try std.testing.expect(advanceStreamRevealLocked(&send_state, 4_000, STREAM_REVEAL_TAU_MS));
    try std.testing.expectEqual(send_state.partial_text.items.len, send_state.reveal_len);
}

pub fn pollThreadSend(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread) bool {
    thread.send_state.mutex.lock();
    const command_pending = thread.send_state.local_command;
    // While the async chat.turn.start receipt is in flight (7.5) the daemon
    // turn may not exist yet: defer tailing (which would count not-found
    // failures toward the tail-fail threshold) and steer/stop issuance until
    // the acceptance commits. The working-seconds repaint below still runs.
    const acceptance_pending = thread.send_state.acceptance_pending;
    thread.send_state.mutex.unlock();
    const rpc_gated = command_pending or acceptance_pending;
    const daemon_changed = if (rpc_gated) false else self.pollDaemonChatTurn(project_index, thread);
    if (!rpc_gated) {
        self.capturePendingProviderThreadId(thread);
        self.issuePendingProviderSteer(project_index, thread_index, thread);
        self.issuePendingThreadStop(project_index, self.project_controller.projects.items[project_index].path, thread);
    }
    noteChatApprovalEdge(self, project_index, thread_index, thread);

    var completed_result: ?SendResultPayload = null;
    var failed_message: ?[]u8 = null;
    var had_pending_followup = false;
    var next_status: SendStatus = .idle;
    var completed_events: std.ArrayListUnmanaged(PendingTimelineEvent) = .empty;
    var completed_diff_files: std.ArrayListUnmanaged(PendingDiffFile) = .empty;
    var completed_daemon_turn_id: ?[]u8 = null;
    var completed_local_command = false;
    const send_state = thread.send_state;
    var stream_changed = false;

    if (!send_state.mutex.tryLock()) return false;
    if (workerCleanupPending(
        send_state.status != .pending and send_state.status != .idle,
        send_state.worker != null,
        send_state.worker_done.load(.acquire),
    )) {
        send_state.mutex.unlock();
        return daemon_changed;
    }
    switch (send_state.status) {
        .pending => {
            if (send_state.ui_revision != send_state.polled_ui_revision) {
                send_state.polled_ui_revision = send_state.ui_revision;
                stream_changed = true;
            }
            if (advanceStreamRevealLocked(send_state, monotonicMs(), STREAM_REVEAL_TAU_MS)) stream_changed = true;
            // Force a repaint exactly when the visible seconds in the
            // "Working - mm:ss" label would change. Without this, the
            // main loop sleeps in SDL_WaitEventTimeout(IDLE) while a
            // turn is in flight and no tokens are streaming, so the
            // wall-clock label freezes until the user moves the mouse.
            const safe_started_at_ms = @max(send_state.started_at_ms, 0);
            const elapsed_ms = @max(unixTimestampMs() - safe_started_at_ms, 0);
            const elapsed_seconds = @divTrunc(elapsed_ms, std.time.ms_per_s);
            if (elapsed_seconds != send_state.polled_working_seconds) {
                send_state.polled_working_seconds = elapsed_seconds;
                stream_changed = true;
            }
        },
        .completed => {
            completed_local_command = send_state.local_command;
            had_pending_followup = nextFollowupIndex(send_state) != null;
            completed_result = send_state.result;
            send_state.result = null;
            if (send_state.provisional_provider_thread_id) |thread_id| {
                std.heap.page_allocator.free(thread_id);
                send_state.provisional_provider_thread_id = null;
            }
            if (send_state.active_turn_id) |turn_id| {
                std.heap.page_allocator.free(turn_id);
                send_state.active_turn_id = null;
            }
            flushPendingAssistantTextLocked(send_state, std.heap.page_allocator);
            resetStreamRevealLocked(send_state);
            completed_events = send_state.pending_events;
            send_state.pending_events = .empty;
            completed_diff_files = send_state.pending_diff_files;
            send_state.pending_diff_files = .empty;
            send_state.pending_diff_has_turn_snapshot = false;
            freePendingApprovalLocked(std.heap.page_allocator, &send_state.pending_approval);
            send_state.not_asking = false;
            send_state.approval_decision = null;
            send_state.provider = null;
            send_state.started_at_ms = 0;
            send_state.thinking = false;
            completed_daemon_turn_id = send_state.daemon_turn_id;
            send_state.daemon_turn_id = null;
            send_state.daemon_owned = false;
            send_state.daemon_last_seq = 0;
            send_state.daemon_last_poll_ms = -1;
            send_state.status = .idle;
            next_status = .completed;
        },
        .aborted => {
            completed_local_command = send_state.local_command;
            had_pending_followup = nextFollowupIndex(send_state) != null;
            if (send_state.provisional_provider_thread_id) |thread_id| {
                std.heap.page_allocator.free(thread_id);
                send_state.provisional_provider_thread_id = null;
            }
            if (send_state.active_turn_id) |turn_id| {
                std.heap.page_allocator.free(turn_id);
                send_state.active_turn_id = null;
            }
            flushPendingAssistantTextLocked(send_state, std.heap.page_allocator);
            resetStreamRevealLocked(send_state);
            completed_events = send_state.pending_events;
            send_state.pending_events = .empty;
            completed_diff_files = send_state.pending_diff_files;
            send_state.pending_diff_files = .empty;
            send_state.pending_diff_has_turn_snapshot = false;
            freePendingApprovalLocked(std.heap.page_allocator, &send_state.pending_approval);
            send_state.not_asking = false;
            send_state.approval_decision = null;
            send_state.provider = null;
            send_state.started_at_ms = 0;
            send_state.thinking = false;
            completed_daemon_turn_id = send_state.daemon_turn_id;
            send_state.daemon_turn_id = null;
            send_state.daemon_owned = false;
            send_state.daemon_last_seq = 0;
            send_state.daemon_last_poll_ms = -1;
            send_state.status = .idle;
            next_status = .aborted;
        },
        .failed => {
            completed_local_command = send_state.local_command;
            failed_message = send_state.error_message;
            send_state.error_message = null;
            if (send_state.provisional_provider_thread_id) |thread_id| {
                std.heap.page_allocator.free(thread_id);
                send_state.provisional_provider_thread_id = null;
            }
            if (send_state.active_turn_id) |turn_id| {
                std.heap.page_allocator.free(turn_id);
                send_state.active_turn_id = null;
            }
            send_state.partial_text.clearRetainingCapacity();
            completed_events = send_state.pending_events;
            send_state.pending_events = .empty;
            completed_diff_files = send_state.pending_diff_files;
            send_state.pending_diff_files = .empty;
            send_state.pending_diff_has_turn_snapshot = false;
            freePendingApprovalLocked(std.heap.page_allocator, &send_state.pending_approval);
            send_state.not_asking = false;
            send_state.approval_decision = null;
            send_state.provider = null;
            send_state.started_at_ms = 0;
            send_state.thinking = false;
            completed_daemon_turn_id = send_state.daemon_turn_id;
            send_state.daemon_turn_id = null;
            send_state.daemon_owned = false;
            send_state.daemon_last_seq = 0;
            send_state.daemon_last_poll_ms = -1;
            send_state.status = .idle;
            next_status = .failed;
        },
        else => {},
    }
    const quiet = send_state.quiet and next_status == .completed;
    if (next_status != .idle) {
        send_state.quiet = false;
        send_state.last_turn_failed = next_status == .failed;
        clearControlFailureLocked(send_state);
    }
    send_state.mutex.unlock();

    if (next_status != .idle) {
        self.chat_controller.finishSend();
        thread.finishSendThread();
        self.clearPendingTranscriptBody(thread);
        if (project_index < self.project_controller.projects.items.len) {
            self.project_controller.projects.items[project_index].invalidateSidebarThreadCache();
        }
        send_state.mutex.lock();
        if (send_state.local_command_text) |value| std.heap.page_allocator.free(value);
        if (send_state.local_command_cwd) |value| std.heap.page_allocator.free(value);
        if (send_state.local_command_shell) |value| std.heap.page_allocator.free(value);
        send_state.local_command_text = null;
        send_state.local_command_cwd = null;
        send_state.local_command_shell = null;
        send_state.local_command = false;
        send_state.mutex.unlock();
    }

    // The turn is over on every terminal path, so no provider can deliver
    // the terminal lifecycle event for a still-running tool row anymore;
    // downgrade leftovers before they persist into the transcript.
    if (next_status == .completed or next_status == .aborted or next_status == .failed) {
        cancelLingeringToolCallEvents(std.heap.page_allocator, &completed_events);
    }

    const had_assistant_events = pendingTimelineEventsContainAssistant(completed_events.items);
    if (completed_daemon_turn_id) |turn_id| {
        chat_threads.discardHydratedTimelineEvents(std.heap.page_allocator, thread.messages.items, turn_id, &completed_events);
    }

    switch (next_status) {
        .completed => {
            if (completed_result) |result| {
                defer std.heap.page_allocator.free(result.provider_thread_id);
                defer std.heap.page_allocator.free(result.reply_text);
                defer freePendingTimelineEvents(std.heap.page_allocator, &completed_events);
                defer freePendingDiffFiles(std.heap.page_allocator, &completed_diff_files);
                const should_append_reply_text = !had_assistant_events;
                const persist_projection = completed_daemon_turn_id == null;
                self.applyPendingTimelineEvents(thread, &completed_events, persist_projection) catch |err| {
                    log.err("failed to apply timeline events: {s}", .{@errorName(err)});
                };
                if (!completed_local_command) {
                    self.applySendSuccess(thread, result, should_append_reply_text, persist_projection) catch |err| {
                        log.err("failed to apply send result: {s}", .{@errorName(err)});
                        var notice_buf: [96]u8 = undefined;
                        self.setSidebarNotice(providerNoticeFmt(&notice_buf, thread.provider, "Failed to apply {s} reply.", "Failed to apply provider reply."));
                    };
                    // Daemon-owned turns generate and durably commit their
                    // title before publishing completion. Keep the local
                    // worker only for legacy/non-daemon sends.
                    if (completed_daemon_turn_id == null) self.maybeStartAutomaticTitleGeneration(project_index, thread);
                } else {
                    thread.touch();
                    self.markDirty();
                    self.setSidebarNotice("Workspace command finished.");
                }
                if (!completed_local_command) stopUnownedBackgroundTasksAtTurnEnd(self, thread);
                if (project_index == self.project_controller.selected_index and thread_index == self.currentProject().selected_thread_index) {
                    self.requestTranscriptScrollToBottomIfFollowing();
                }
                // M4-P4 fix: adopt the daemon-minted transcript identities into
                // the projection, then flush unconditionally. The flush itself
                // is identity-preserving now (PersistedMessage carries
                // message_id end-to-end; the store's applySnapshot upserts by
                // identity and preserves daemon-committed rows missing from
                // the snapshot), so no flush site needs gating anymore — this
                // one, the frame-loop debounce, title-generation completion,
                // provider_thread_id capture, bang-command start, and the
                // close-time blocking flush are all safe by construction.
                if (!threadUsesRemoteRuntime(thread)) {
                    if (completed_daemon_turn_id) |turn_id| adoptDaemonTranscriptIdentitiesWithRetry(self, project_index, thread, turn_id);
                }
                {
                    const last_role: []const u8 = if (thread.messages.items.len > 0) @tagName(thread.messages.items[thread.messages.items.len - 1].role) else "none";
                    const last_len: usize = if (thread.messages.items.len > 0) thread.messages.items[thread.messages.items.len - 1].body.len else 0;
                    runtime_log.trace("chat completion consumed thread={s} messages={d} last_role={s} last_body_len={d} persisted_offset={d} had_assistant_events={} reply_bytes={d} layout_first={d} layout_count={d}", .{
                        thread.local_thread_id,
                        thread.messages.items.len,
                        last_role,
                        last_len,
                        thread.persisted_message_offset,
                        had_assistant_events,
                        result.reply_text.len,
                        thread.transcript_layout_first_message_index,
                        thread.transcript_layout_message_count,
                    });
                }
                self.flushDirtyNow();
                // Consume is a retention hint only (daemon already committed).
                consumeDaemonChatTurnForThread(self, thread, completed_daemon_turn_id);
            } else {
                runtime_log.trace(
                    "chat completion dropped without a result thread={s} messages={d}",
                    .{ thread.local_thread_id, thread.messages.items.len },
                );
                if (completed_daemon_turn_id) |turn_id| std.heap.page_allocator.free(turn_id);
            }
        },
        .failed => {
            defer freePendingTimelineEvents(std.heap.page_allocator, &completed_events);
            defer freePendingDiffFiles(std.heap.page_allocator, &completed_diff_files);
            if (failed_message) |message| {
                defer std.heap.page_allocator.free(message);
                self.applySendFailure(thread, &completed_events, message, completed_daemon_turn_id == null) catch |err| {
                    log.err("failed to apply send failure: {s}", .{@errorName(err)});
                };
                self.setSidebarNotice(message);
            } else {
                var notice_buf: [96]u8 = undefined;
                self.setSidebarNotice(providerNotice(&notice_buf, thread.provider, "request failed.", "Provider request failed."));
            }
            if (!completed_local_command) stopUnownedBackgroundTasksAtTurnEnd(self, thread);
            // M4-P4 fix: identity-preserving flush — adopt ids (failed turns
            // also commit durably), then flush without gating.
            if (!threadUsesRemoteRuntime(thread)) {
                if (completed_daemon_turn_id) |turn_id| adoptDaemonTranscriptIdentitiesWithRetry(self, project_index, thread, turn_id);
            }
            self.flushDirtyNow();
            consumeDaemonChatTurnForThread(self, thread, completed_daemon_turn_id);
        },
        .aborted => {
            defer freePendingTimelineEvents(std.heap.page_allocator, &completed_events);
            defer freePendingDiffFiles(std.heap.page_allocator, &completed_diff_files);
            self.applyPendingTimelineEvents(thread, &completed_events, completed_daemon_turn_id == null) catch |err| {
                log.err("failed to apply aborted timeline events: {s}", .{@errorName(err)});
            };
            if (completed_local_command) {
                if (completed_events.items.len == 0) {
                    self.appendMessageToThread(thread, .system, "Command cancelled", "The workspace command was cancelled before it completed.", null, &.{}) catch {};
                }
            } else if (!had_pending_followup) {
                self.appendMessageToThread(
                    thread,
                    .system,
                    "Conversation interrupted",
                    "Tell the model what to do differently.",
                    null,
                    &.{},
                ) catch |err| {
                    log.err("failed to append interruption notice: {s}", .{@errorName(err)});
                };
            }
            thread.touch();
            self.markDirty();
            var notice_buf: [96]u8 = undefined;
            self.setSidebarNotice(if (completed_local_command) "Workspace command cancelled." else providerNotice(&notice_buf, thread.provider, "reply stopped.", "Provider reply stopped."));
            if (!completed_local_command) stopUnownedBackgroundTasksAtTurnEnd(self, thread);
            // M4-P4 fix: identity-preserving flush — adopt ids (aborted turns
            // also commit durably), then flush without gating.
            if (!threadUsesRemoteRuntime(thread)) {
                if (completed_daemon_turn_id) |turn_id| adoptDaemonTranscriptIdentitiesWithRetry(self, project_index, thread, turn_id);
            }
            self.flushDirtyNow();
            consumeDaemonChatTurnForThread(self, thread, completed_daemon_turn_id);
        },
        else => {},
    }

    if (next_status != .idle) crew_exchanges.endTurn(thread.local_thread_id);
    const started_followup = settleFollowupsAfterTurn(self, project_index, thread_index, thread, next_status);
    // Record a real chat turn completion. Skip when a follow-up is queued
    // (the turn continues immediately) so DONE only appears once the agent
    // truly rests, mirroring the terminal-agent `.done` notification.
    // M4-P4 / Q3: daemon-owned completions already upserted the ledger row
    // in the commit transaction; GUI only focused-clears (or mirrors pending).
    // A turn that only answered another chat left nothing for the human.
    if (!completed_local_command and next_status == .completed and !started_followup and !quiet) {
        self.noteChatCompletion(project_index, thread_index, thread, completed_daemon_turn_id != null);
    }
    if (!completed_local_command and next_status == .failed) {
        noteChatFailure(self, project_index, thread_index, thread);
    }
    if (next_status != .idle) thread.approval_notified_key = 0;
    return next_status != .idle or stream_changed or daemon_changed;
}

fn projectionHasMessageId(thread: *const ChatThread, message_id: []const u8) bool {
    return threadHasMessageId(thread, message_id);
}

fn projectionMessageById(thread: *ChatThread, message_id: []const u8) ?*ChatMessage {
    for (thread.messages.items) |*message| {
        if (std.mem.eql(u8, message.message_id orelse continue, message_id)) return message;
    }
    return null;
}

/// M4-P5 fix amendment: adoption result. `incomplete` marks any attempt that
/// could leave daemon-minted identities unadopted (RPC/parse failure, durable
/// row not yet visible, or a row mismatch) and therefore must be retried.
/// pub so the headless IT amendment arm can assert the retry contract.
pub const AdoptionOutcome = enum { complete, incomplete };

/// M4-P4 fix: adopt daemon-minted transcript identities into the in-memory
/// projection at terminal via the durable `chat.thread.get` read, so the next
/// persistence flush carries `turn:{id}:msg:{n}` ids instead of re-minting.
///
/// Runs on the poll path AFTER the terminal branch released the send_state
/// mutex — no GUI mutex is held across the RPC, and `thread.messages` is
/// main-thread-owned state. Alignment is conservative: rows the projection
/// already ids are skipped; each remaining id-carrying store row aligns to the
/// next id-less projection row in order only when role+body match exactly.
/// A mismatch logs loudly and leaves the projection row id-less — an id is
/// never guessed (an id-less row persists as a legacy `snap-msg` row, which
/// the store belt then dedupes by identity, never by position).
///
/// M4-P5 fix amendment: no longer one-shot — the outcome is reported so a
/// failed or partial adoption is queued for retry (adoption is idempotent).
pub fn adoptDaemonTranscriptIdentities(self: anytype, project_index: usize, thread: *ChatThread) AdoptionOutcome {
    if (project_index >= self.project_controller.projects.items.len) return .complete;
    const workspace_id = self.project_controller.projects.items[project_index].id;
    return adoptDaemonTranscriptIdentitiesByWorkspaceId(self, workspace_id, thread);
}

/// Workspace-id-keyed adoption entry (M5-P4 Amendment 2): the RPC only needs
/// the workspace id, so retries can reach archived threads and archived
/// workspaces where no live project index exists.
fn adoptDaemonTranscriptIdentitiesByWorkspaceId(self: anytype, workspace_id: []const u8, thread: *ChatThread) AdoptionOutcome {
    if (adoptionTailLimit(thread.persisted_message_offset, thread.messages.items.len)) |limit| {
        if (readAdoptionTranscript(self, workspace_id, thread, limit)) |outcome| return outcome;
    }
    return readAdoptionTranscript(self, workspace_id, thread, null) orelse .incomplete;
}

fn adoptionTailLimit(offset: usize, loaded: usize) ?u32 {
    // chat.thread.get clamps last_n to 500. Leave room for committed rows
    // that didn't reach the live projection before the terminal tick.
    if (offset == 0 or loaded >= 500) return null;
    return @intCast(@min(loaded + 8, 500));
}

fn adoptionTailCoversProjection(thread: *const ChatThread, rows: []const std.json.Value, limit: u32) bool {
    if (rows.len < limit) return true; // The entire transcript fit.
    // Sort indices can have gaps. Cover every row the alignment pass can
    // visit, and keep a shared identity for the separate suffix hydrator.
    if (rows[0] != .object) return false;
    const first = jsonValueU64(rows[0].object.get("sort_index") orelse .null) orelse return false;
    if (first > thread.persisted_message_offset) return false;
    return thread.messages.items.len == 0 or storeIndexAfterNewestLiveIdentity(thread, rows) != null;
}

/// Null requests a fresh full read before any projection mutation. RPC and
/// alignment failures retain the existing deferred retry path.
fn readAdoptionTranscript(self: anytype, workspace_id: []const u8, thread: *ChatThread, last_n: ?u32) ?AdoptionOutcome {
    const response = daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.thread.get", .{
        .workspace_id = workspace_id,
        .local_thread_id = thread.local_thread_id,
        .last_n = last_n,
    }, 6) catch |err| {
        log.warn("failed to fetch durable thread for identity adoption: {s}", .{@errorName(err)});
        return .incomplete;
    };
    defer self.allocator.free(response);
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, response, .{}) catch |err| {
        log.warn("failed to parse durable thread for identity adoption: {s}", .{@errorName(err)});
        return .incomplete;
    };
    defer parsed.deinit();
    // A missing/oddly-shaped durable row may simply not be visible yet
    // (daemon restarting, commit racing the terminal tick): retryable.
    const result = jsonRpcResult(parsed.value) catch return .incomplete;
    if (result != .object) return .incomplete;
    const thread_value = result.object.get("thread") orelse return .incomplete;
    if (thread_value != .object) return .incomplete;
    const messages_value = thread_value.object.get("messages") orelse return .incomplete;
    if (messages_value != .array) return .incomplete;
    if (last_n) |limit| {
        if (!adoptionTailCoversProjection(thread, messages_value.array.items, limit)) return null;
    }
    return adoptTranscriptIdentitiesFromStoreMessages(self, thread, messages_value.array.items);
}

/// Pure alignment half of the adoption (no RPC), split out so the retry
/// contract is unit-testable: mismatches and OOM leave rows id-less and
/// report `incomplete`; a pass where every store id is either already
/// present or adopted reports `complete`.
fn adoptTranscriptIdentitiesFromStoreMessages(
    self: anytype,
    thread: *ChatThread,
    store_messages: []const std.json.Value,
) AdoptionOutcome {
    var projection_index: usize = 0;
    var unresolved = false;
    for (store_messages) |message_value| {
        if (message_value != .object) continue;
        if (jsonValueU64(message_value.object.get("sort_index") orelse .null)) |sort_index| {
            if (sort_index < thread.persisted_message_offset) continue;
        }
        const store_id = jsonValueString(message_value.object.get("message_id") orelse .null) orelse continue;
        if (store_id.len == 0) continue;
        crew_exchanges.noteJson(store_id, message_value.object.get("crew_exchange"));
        delegation_events.noteJson(store_id, message_value.object.get("system_event"));
        if (projectionMessageById(thread, store_id)) |row| {
            // A row adopted before the host recorded the skills it opened.
            skill_uses.fillCommitted(self.allocator, &row.skill_uses, message_value.object.get("skill_uses")) catch {
                unresolved = true;
            };
            continue;
        }
        while (projection_index < thread.messages.items.len and thread.messages.items[projection_index].message_id != null) {
            projection_index += 1;
        }
        if (projection_index >= thread.messages.items.len) {
            // Remaining durable rows are outside the materialized projection;
            // the contiguous suffix hydrator below owns them.
            break;
        }
        const store_role = jsonValueString(message_value.object.get("role") orelse .null) orelse continue;
        const store_body = jsonValueString(message_value.object.get("body") orelse .null) orelse continue;
        // Forward-scan alignment: a single divergent projection row must not
        // pin the cursor and cascade mismatches onto every later store row
        // (one stuck row used to mint hundred-row repair markers that froze
        // projection convergence). Adopt into the first id-less row whose
        // role+body fingerprint matches, in order; skipped projection rows
        // stay id-less and are never revisited, so ordering is preserved.
        const match_index: ?usize = blk: {
            var scan_index = projection_index;
            while (scan_index < thread.messages.items.len) : (scan_index += 1) {
                const candidate = &thread.messages.items[scan_index];
                if (candidate.message_id != null) continue;
                if (std.mem.eql(u8, store_role, @tagName(candidate.role)) and
                    std.mem.eql(u8, store_body, candidate.body)) break :blk scan_index;
            }
            break :blk null;
        };
        if (match_index) |matched| {
            const row = &thread.messages.items[matched];
            row.message_id = self.allocator.dupe(u8, store_id) catch null;
            if (row.message_id == null) unresolved = true;
            skill_uses.fillCommitted(self.allocator, &row.skill_uses, message_value.object.get("skill_uses")) catch {
                unresolved = true;
            };
            projection_index = matched + 1;
        } else {
            unresolved = true;
            log.warn(
                "daemon transcript identity adoption mismatch for {s} (store role={s}): no id-less projection row matches; leaving store identity unadopted",
                .{ store_id, store_role },
            );
        }
    }
    if (unresolved) return .incomplete;
    const suffix = hydrateTranscriptSuffixFromStoreMessages(self.allocator, thread, store_messages);
    return if (unresolved or suffix.incomplete) .incomplete else .complete;
}

const TranscriptSuffixHydration = struct {
    appended: bool = false,
    incomplete: bool = false,
};

/// Terminal reconciliation for bounded projections. `chat.thread.get` is
/// durable-first, so rows after the newest row the projection already shows
/// are a committed suffix that the final live tail may not have projected yet.
///
/// Durable sort indices are NOT dense: the store deletes superseded rows
/// (every turn replaces the previous provider snapshot marker), so
/// `persisted_message_offset + messages.len` can land inside history the
/// projection already shows. Treating that as the suffix start re-appended an
/// older contiguous run (a long companion thread's 09:00 routine brief) under
/// every new reply until the GUI restarted. Anchor on identity instead: the
/// newest live row the store also holds, and never append a shown identity.
fn hydrateTranscriptSuffixFromStoreMessages(
    allocator: std.mem.Allocator,
    thread: *ChatThread,
    store_messages: []const std.json.Value,
) TranscriptSuffixHydration {
    var result: TranscriptSuffixHydration = .{};
    // Without any shared identity (a rowless lazy tail, or legacy id-less
    // rows) fall back to the absolute end; the identity check below still
    // keeps a gap-shifted position from duplicating shown rows.
    const anchor = storeIndexAfterNewestLiveIdentity(thread, store_messages);
    const min_sort_index = thread.persisted_message_offset +| thread.messages.items.len;
    for (store_messages[anchor orelse 0 ..]) |message_value| {
        if (message_value != .object) continue;
        if (anchor == null) {
            const sort_index_u64 = jsonValueU64(message_value.object.get("sort_index") orelse .null) orelse continue;
            const sort_index = std.math.cast(usize, sort_index_u64) orelse {
                result.incomplete = true;
                break;
            };
            if (sort_index < min_sort_index) continue;
        }
        if (jsonValueString(message_value.object.get("message_id") orelse .null)) |store_id| {
            if (store_id.len > 0 and projectionHasMessageId(thread, store_id)) continue;
        }
        appendStoreMessageToThread(allocator, thread, message_value) catch {
            result.incomplete = true;
            break;
        };
        result.appended = true;
    }
    if (result.appended) {
        thread.rebuildBackgroundTasksFromMessages(allocator);
        thread.touch();
    }
    return result;
}

/// Index just past the durable row matching the projection's newest live
/// identity the store still holds. Live rows whose identity the store dropped
/// (a superseded snapshot marker kept in memory) are skipped so the anchor
/// stays on a shared row.
fn storeIndexAfterNewestLiveIdentity(thread: *const ChatThread, store_messages: []const std.json.Value) ?usize {
    var live_index = thread.messages.items.len;
    while (live_index > 0) {
        live_index -= 1;
        const live_id = thread.messages.items[live_index].message_id orelse continue;
        if (live_id.len == 0) continue;
        var store_index = store_messages.len;
        while (store_index > 0) {
            store_index -= 1;
            const message_value = store_messages[store_index];
            if (message_value != .object) continue;
            const store_id = jsonValueString(message_value.object.get("message_id") orelse .null) orelse continue;
            if (std.mem.eql(u8, store_id, live_id)) return store_index + 1;
        }
    }
    return null;
}

/// Apply a committed daemon sync without replacing local identity or drafts.
pub fn replaceThreadTranscriptFromStoreMessages(
    allocator: std.mem.Allocator,
    thread: *ChatThread,
    rows: []const std.json.Value,
) !void {
    var staged = try ChatThread.init(allocator, "synced transcript");
    defer staged.deinit(allocator);
    for (rows) |row| try appendStoreMessageToThread(allocator, &staged, row);
    thread.clearMessages(allocator);
    std.mem.swap(@TypeOf(thread.messages), &thread.messages, &staged.messages);
    thread.persisted_message_offset = 0;
    thread.local_message_truncation_offset = null;
    thread.local_message_truncation_generation = 0;
    thread.rebuildBackgroundTasksFromMessages(allocator);
    thread.touch();
}

fn appendStoreMessageToThread(
    allocator: std.mem.Allocator,
    thread: *ChatThread,
    message_value: std.json.Value,
) !void {
    const object = message_value.object;
    const role_text = jsonValueString(object.get("role") orelse .null) orelse return error.InvalidDaemonResponse;
    const author = jsonValueString(object.get("author") orelse .null) orelse return error.InvalidDaemonResponse;
    const body = jsonValueString(object.get("body") orelse .null) orelse return error.InvalidDaemonResponse;

    const image_count = storeMessageImageCount(object);
    var extra_images = try allocator.alloc(ChatImageAttachment, image_count -| 1);
    var extra_built: usize = 0;
    errdefer {
        for (extra_images[0..extra_built]) |image| image.deinit(allocator);
        allocator.free(extra_images);
    }
    while (extra_built < extra_images.len) : (extra_built += 1) {
        extra_images[extra_built] = try storeMessageImage(allocator, object, extra_built + 1);
    }

    const image = if (image_count > 0) try storeMessageImage(allocator, object, 0) else null;
    errdefer if (image) |owned| owned.deinit(allocator);
    const owned_author = try allocator.dupeSentinel(u8, author, 0);
    errdefer allocator.free(owned_author);
    const owned_body = try allocator.dupeSentinel(u8, body, 0);
    errdefer allocator.free(owned_body);
    const tool_call_id = if (jsonValueString(object.get("tool_call_id") orelse .null)) |value|
        try allocator.dupe(u8, value)
    else
        null;
    errdefer if (tool_call_id) |value| allocator.free(value);
    const message_id = if (jsonValueString(object.get("message_id") orelse .null)) |value|
        if (value.len > 0) try allocator.dupe(u8, value) else null
    else
        null;
    errdefer if (message_id) |value| allocator.free(value);
    const uses = try skill_uses.parse(allocator, object.get("skill_uses"));
    errdefer skill_uses.free(allocator, uses);
    if (message_id) |value| {
        message_senders.noteJson(value, object.get("sender"));
        crew_exchanges.noteJson(value, object.get("crew_exchange"));
        delegation_events.noteJson(value, object.get("system_event"));
        message_reactions.noteJson(value, object.get("reactions"), false);
        message_videos.noteJson(value, object.get("files"));
        message_senders.noteRoutineJson(object.get("sender"), body);
    }

    try thread.messages.append(allocator, .{
        .role = std.meta.stringToEnum(provider_models.ChatRole, role_text) orelse .system,
        .author = owned_author,
        .body = owned_body,
        .image = image,
        .extra_images = extra_images,
        .tool_call_id = tool_call_id,
        .tool_call_kind = if (jsonValueString(object.get("tool_call_kind") orelse .null)) |value|
            parseToolCallKind(value)
        else
            null,
        .tool_call_status = if (jsonValueString(object.get("tool_call_status") orelse .null)) |value|
            parseToolCallStatus(value)
        else
            null,
        .skill_uses = uses,
        .message_id = message_id,
        .updated_at_ms = blk: {
            if (object.get("updated_at_ms")) |value| {
                if (value == .integer) break :blk value.integer;
            }
            if (object.get("created_at_ms")) |value| {
                if (value == .integer) break :blk value.integer;
            }
            break :blk null;
        },
    });
}

fn storeMessageImageCount(object: std.json.ObjectMap) usize {
    if (object.get("images")) |images| {
        if (images == .array and images.array.items.len > 0) return images.array.items.len;
    }
    if (object.get("image")) |image| return if (image == .object) 1 else 0;
    return 0;
}

fn storeMessageImage(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
    index: usize,
) !ChatImageAttachment {
    const value = blk: {
        if (object.get("images")) |images| {
            if (images == .array and index < images.array.items.len) break :blk images.array.items[index];
        }
        if (index == 0) {
            if (object.get("image")) |image| break :blk image;
        }
        return error.InvalidDaemonResponse;
    };
    if (value != .object) return error.InvalidDaemonResponse;
    const path = jsonValueString(value.object.get("path") orelse .null) orelse return error.InvalidDaemonResponse;
    const mime = jsonValueString(value.object.get("mime") orelse .null) orelse "";
    const byte_size = jsonValueU64(value.object.get("byte_size") orelse .null) orelse 0;
    return ChatImageAttachment.init(allocator, path, mime, std.math.cast(usize, byte_size) orelse 0);
}

// ---------------------------------------------------------------------------
// M4-P5 fix amendment (m4p4fix verify MAJOR-1): adoption retry registry.
//
// A failed or partial terminal adoption used to be one-shot: the unconditional
// flush then persisted id-less `snap-msg` copies of daemon content while the
// store belt restored the `turn:%` twins — permanent duplication on reopen.
// Adoption is idempotent, so incomplete attempts are queued here (keyed by
// workspace+thread+turn ids) and retried on later pollSend ticks until complete.
// Main-thread-only, matching the ownership rule for `thread.messages`; keys
// use page_allocator so no per-controller allocator outlives its owner.
// Snapshot persistence is gated while a covered row is still id-less.
// ---------------------------------------------------------------------------

const ADOPTION_RETRY_INTERVAL_MS: i64 = 1_000;
/// M5-P4 Amendment 2: exponential backoff ceiling. The base interval doubles
/// per consecutive failure (1s, 2s, 4s, ... capped here) so a wedged daemon
/// costs one RPC a minute instead of one a second, forever.
const ADOPTION_RETRY_MAX_BACKOFF_MS: i64 = 60_000;
/// M5-P4 Amendment 2: loud give-up bound. Past this many consecutive failed
/// attempts (~1.5h at the capped backoff) the entry enters a terminal failed
/// state until cursor reconciliation supplies durable identities.
const ADOPTION_RETRY_MAX_ATTEMPTS: u32 = 100;
/// Bounded logging: warn once per this many consecutive failed retries.
const ADOPTION_RETRY_LOG_EVERY: u32 = 10;
const ADOPTION_RETRY_KEY_SEPARATOR: u8 = 0x1f;

const AdoptionExpectedRow = struct {
    row_index_hint: ?usize,
    role: provider_models.ChatRole,
    author: []u8,
    body: []u8,

    fn deinit(self: *AdoptionExpectedRow) void {
        std.heap.page_allocator.free(self.author);
        std.heap.page_allocator.free(self.body);
    }
};

const AdoptionRetryState = struct {
    attempts: u32 = 0,
    next_retry_at_ms: i64 = 0,
    terminal_failed: bool = false,
    /// Failed projection-refresh validations; bounds the terminal veto.
    refresh_validation_failures: u32 = 0,
    turn_id: []u8,
    rows: std.ArrayList(AdoptionExpectedRow) = .empty,

    fn init(turn_id: []const u8, thread: *const ChatThread) !AdoptionRetryState {
        var state: AdoptionRetryState = .{ .turn_id = try std.heap.page_allocator.dupe(u8, turn_id) };
        errdefer state.deinit();
        for (thread.messages.items, 0..) |message, row_index| {
            if (message.message_id != null) continue;
            var row: AdoptionExpectedRow = .{
                .row_index_hint = row_index,
                .role = message.role,
                .author = try std.heap.page_allocator.dupe(u8, message.author),
                .body = undefined,
            };
            var row_owned = true;
            errdefer if (row_owned) std.heap.page_allocator.free(row.author);
            row.body = try std.heap.page_allocator.dupe(u8, message.body);
            errdefer if (row_owned) std.heap.page_allocator.free(row.body);
            try state.rows.append(std.heap.page_allocator, row);
            row_owned = false;
        }
        return state;
    }

    fn deinit(self: *AdoptionRetryState) void {
        for (self.rows.items) |*row| row.deinit();
        self.rows.deinit(std.heap.page_allocator);
        std.heap.page_allocator.free(self.turn_id);
    }
};

var adoption_retry_pending: std.StringHashMapUnmanaged(AdoptionRetryState) = .empty;

/// Refresh-veto counts must survive marker churn. `clearAdoptionPending` is
/// called on paths that only CLAIM resolution (pollThreadSend `.complete`,
/// pump satisfaction) — when the durable projection keeps regressing (e.g.
/// rejected flushes), the same turn re-mints a fresh marker whose
/// `refresh_validation_failures` restarted at zero, so one cycling repair
/// could veto every projection refresh forever without crossing the terminal
/// bound. Keys mirror `adoption_retry_pending`; an entry is forgotten only on
/// durably proven resolution (`.unique` refresh validation), never on clear.
var adoption_veto_history: std.StringHashMapUnmanaged(u32) = .empty;
/// Belt on history growth: only keys with at least one failed refresh
/// validation are recorded, so a real session holds a handful. At the cap new
/// keys are simply not recorded (worst case: today's restart-from-zero).
const ADOPTION_VETO_HISTORY_MAX: usize = 256;

fn rememberAdoptionVetoHistory(key: []const u8, failures: u32) void {
    if (adoption_veto_history.getPtr(key)) |existing| {
        existing.* = @max(existing.*, failures);
        return;
    }
    if (adoption_veto_history.count() >= ADOPTION_VETO_HISTORY_MAX) return;
    const owned = std.heap.page_allocator.dupe(u8, key) catch return;
    adoption_veto_history.put(std.heap.page_allocator, owned, failures) catch {
        std.heap.page_allocator.free(owned);
    };
}

fn forgetAdoptionVetoHistory(key: []const u8) void {
    if (adoption_veto_history.fetchRemove(key)) |entry| std.heap.page_allocator.free(entry.key);
}

fn adoptionRetryKeyAlloc(workspace_id: []const u8, local_thread_id: []const u8, turn_id: []const u8) ?[]u8 {
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}\x1f{s}\x1f{s}", .{ workspace_id, local_thread_id, turn_id }) catch null;
}

const AdoptionRetryKeyParts = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    turn_id: []const u8,
};

fn adoptionRetryKeyParts(key: []const u8) ?AdoptionRetryKeyParts {
    const first = std.mem.indexOfScalar(u8, key, ADOPTION_RETRY_KEY_SEPARATOR) orelse return null;
    const tail = key[first + 1 ..];
    const second_relative = std.mem.indexOfScalar(u8, tail, ADOPTION_RETRY_KEY_SEPARATOR) orelse return null;
    const second = first + 1 + second_relative;
    return .{
        .workspace_id = key[0..first],
        .local_thread_id = key[first + 1 .. second],
        .turn_id = key[second + 1 ..],
    };
}

fn markAdoptionPending(workspace_id: []const u8, thread: *const ChatThread, turn_id: []const u8) void {
    const key = adoptionRetryKeyAlloc(workspace_id, thread.local_thread_id, turn_id) orelse return;
    const gop = adoption_retry_pending.getOrPut(std.heap.page_allocator, key) catch {
        std.heap.page_allocator.free(key);
        return;
    };
    if (gop.found_existing) {
        std.heap.page_allocator.free(key);
    } else {
        gop.value_ptr.* = AdoptionRetryState.init(turn_id, thread) catch {
            _ = adoption_retry_pending.remove(key);
            std.heap.page_allocator.free(key);
            return;
        };
        // A re-minted marker resumes its refresh-veto count. Restarting from
        // zero let a clear/re-mint cycle outrun the terminal bound forever,
        // freezing projection convergence app-wide (blank panes until the
        // render-path rehydration kicked in).
        gop.value_ptr.refresh_validation_failures = adoption_veto_history.get(key) orelse 0;
    }
    gop.value_ptr.attempts +|= 1;
    const attempts = gop.value_ptr.attempts;
    if (attempts >= ADOPTION_RETRY_MAX_ATTEMPTS) {
        // Loud give-up (never silent): retain a terminal repair marker until
        // a cursor snapshot supplies durable identities. The test runner
        // fails the whole binary on err-level logs, so the give-up unit test
        // (which drives this arm for real) demotes the level — production
        // keeps err.
        if (builtin.is_test) {
            log.warn(
                "transcript identity adoption for {s} entered terminal repair after {d} attempts",
                .{ thread.local_thread_id, attempts },
            );
        } else {
            log.err(
                "transcript identity adoption for {s} entered terminal repair after {d} attempts",
                .{ thread.local_thread_id, attempts },
            );
        }
        gop.value_ptr.terminal_failed = true;
        gop.value_ptr.next_retry_at_ms = std.math.maxInt(i64);
        return;
    }
    const backoff_shift: u6 = @intCast(@min(attempts -| 1, 6));
    const backoff_ms = @min(ADOPTION_RETRY_INTERVAL_MS << backoff_shift, ADOPTION_RETRY_MAX_BACKOFF_MS);
    gop.value_ptr.next_retry_at_ms = daemon_client.nowMs() + backoff_ms;
    if (attempts > 1 and attempts % ADOPTION_RETRY_LOG_EVERY == 0) {
        log.warn(
            "daemon transcript identity adoption still incomplete for {s} after {d} attempts; retrying",
            .{ thread.local_thread_id, attempts },
        );
    }
}

fn clearAdoptionPending(workspace_id: []const u8, local_thread_id: []const u8, turn_id: []const u8) void {
    const key = adoptionRetryKeyAlloc(workspace_id, local_thread_id, turn_id) orelse return;
    defer std.heap.page_allocator.free(key);
    if (adoption_retry_pending.fetchRemove(key)) |entry| {
        var state = entry.value;
        state.deinit();
        std.heap.page_allocator.free(entry.key);
    }
}

/// Test seam for the real dirty-gate/adoption-refresh path. Production creates
/// this state only through the bounded retry pump above.
pub fn markAdoptionTerminalRepairForTest(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, turn_id: []const u8) void {
    std.debug.assert(builtin.is_test);
    const thread = retryAdoptionThreadByLocalId(self, workspace_id, local_thread_id) orelse return;
    markAdoptionPending(workspace_id, thread, turn_id);
    const key = adoptionRetryKeyAlloc(workspace_id, local_thread_id, turn_id) orelse return;
    defer std.heap.page_allocator.free(key);
    const entry = adoption_retry_pending.getPtr(key) orelse return;
    entry.attempts = ADOPTION_RETRY_MAX_ATTEMPTS;
    entry.terminal_failed = true;
    entry.next_retry_at_ms = std.math.maxInt(i64);
}

pub fn clearAdoptionRepairForTest(workspace_id: []const u8, local_thread_id: []const u8, turn_id: []const u8) void {
    std.debug.assert(builtin.is_test);
    clearAdoptionPending(workspace_id, local_thread_id, turn_id);
    // Veto history deliberately survives production clears; tests share the
    // module-global registry, so their cleanup must also forget it or one
    // test's veto counts would seed a later test's re-mint of the same key.
    if (adoptionRetryKeyAlloc(workspace_id, local_thread_id, turn_id)) |key| {
        defer std.heap.page_allocator.free(key);
        forgetAdoptionVetoHistory(key);
    }
}

/// True while any turn-bound adoption marker owns unresolved correspondence.
/// Lifecycle persistence calls this before capture so it can never mint a
/// `snap-msg-*` twin for daemon-owned content.
pub fn hasUnresolvedAdoptionRows(self: anytype) bool {
    _ = self;
    var iterator = adoption_retry_pending.iterator();
    return iterator.next() != null;
}

/// A repair whose fingerprints keep failing refresh validation against fresh
/// durable snapshots is unresolvable in practice (e.g. durable rows disagree
/// on role/body with what the projection rendered). Past this many failed
/// validations its veto is abandoned so one poisoned marker can never freeze
/// projection convergence and dirty-state capture for the retry pump's
/// multi-hour give-up horizon — or, via the shutdown spool, forever. The
/// worker's 250ms–5s refresh backoff makes this bound ≈30s of protection,
/// far beyond commit-visibility races.
const ADOPTION_REPAIR_MAX_REFRESH_VETOES: u32 = 10;

/// Prove every covered local row has the matching durable turn identity before
/// projection ownership can swap. A different all-identified transcript is
/// not satisfaction and must leave both the live rows and marker untouched —
/// while resolution is still plausible. A repair that keeps failing this
/// validation against fresh durable snapshots has no remaining path to
/// satisfaction; after a bounded number of vetoes the daemon-owned durable
/// projection wins: the marker is dropped loudly, accepting bounded, visible
/// divergence in one thread instead of an app-wide convergence freeze.
pub fn validateAdoptionRepairsForRefresh(self: anytype, persisted: db_types.PersistedState) !void {
    var dropped_keys: std.ArrayList([]const u8) = .empty;
    defer dropped_keys.deinit(std.heap.page_allocator);
    var veto: ?anyerror = null;
    var iterator = adoption_retry_pending.iterator();
    while (iterator.next()) |entry| {
        // A malformed key can never resolve; drop it instead of aborting the
        // whole pass — an early return here skipped the counter increment for
        // every marker, letting one bad entry veto refreshes forever.
        const parts = adoptionRetryKeyParts(entry.key_ptr.*) orelse {
            log.warn("dropping adoption repair with malformed key: durable projection wins", .{});
            try dropped_keys.append(std.heap.page_allocator, entry.key_ptr.*);
            continue;
        };
        const failure: anyerror = blk: {
            const project = project: {
                for (persisted.projects) |candidate| {
                    const id = candidate.id orelse continue;
                    if (std.mem.eql(u8, id, parts.workspace_id)) break :project candidate;
                }
                break :blk error.AdoptionRepairMismatch;
            };
            const thread = thread: {
                for (project.threads orelse &.{}) |candidate| {
                    const id = candidate.local_thread_id orelse continue;
                    if (std.mem.eql(u8, id, parts.local_thread_id)) break :thread candidate;
                }
                break :blk error.AdoptionRepairMismatch;
            };
            // A match error (page load, allocation) counts like any failed
            // validation: propagating it out of the loop skipped this
            // marker's increment and every marker after it, so a single
            // erroring repair could veto refreshes without ever crossing
            // the terminal bound.
            switch (adoptionRefreshTurnMatch(
                self,
                parts.workspace_id,
                parts.local_thread_id,
                parts.turn_id,
                thread,
                entry.value_ptr.rows.items,
            ) catch |err| break :blk err) {
                .unique => {
                    // Durably proven resolved: this key's veto history must
                    // not poison a later, legitimate repair for the same turn.
                    forgetAdoptionVetoHistory(entry.key_ptr.*);
                    continue;
                },
                .missing => break :blk error.AdoptionRepairMismatch,
                .divergent => {
                    log.warn(
                        "dropping adoption repair for thread {s} turn {s}: committed durable turn diverges from live rows; durable projection wins",
                        .{ parts.local_thread_id, parts.turn_id },
                    );
                    try dropped_keys.append(std.heap.page_allocator, entry.key_ptr.*);
                    continue;
                },
                // Multiple ordered fingerprint correspondences are not enough
                // to prove identity.
                .ambiguous => break :blk error.AdoptionRepairAmbiguous,
            }
        };
        entry.value_ptr.refresh_validation_failures +|= 1;
        rememberAdoptionVetoHistory(entry.key_ptr.*, entry.value_ptr.refresh_validation_failures);
        if (entry.value_ptr.refresh_validation_failures > ADOPTION_REPAIR_MAX_REFRESH_VETOES) {
            log.warn(
                "dropping unresolvable adoption repair for thread {s} turn {s} after {d} refresh vetoes ({s}): durable projection wins",
                .{ parts.local_thread_id, parts.turn_id, entry.value_ptr.refresh_validation_failures, @errorName(failure) },
            );
            try dropped_keys.append(std.heap.page_allocator, entry.key_ptr.*);
            continue;
        }
        if (veto == null) veto = failure;
    }
    for (dropped_keys.items) |key| {
        const removed = adoption_retry_pending.fetchRemove(key) orelse continue;
        var state = removed.value;
        state.deinit();
        std.heap.page_allocator.free(removed.key);
    }
    if (veto) |err| return err;
}

const AdoptionTurnMatch = enum { missing, unique, ambiguous, divergent };

/// Count ordered fingerprint correspondences within one durable turn. Counts
/// saturate at two because the repair only distinguishes unique from ambiguous.
fn adoptionTurnMatch(
    messages: anytype,
    expected_rows: anytype,
    turn_id: []const u8,
) !AdoptionTurnMatch {
    if (expected_rows.len == 0) return .unique;
    const counts = try std.heap.page_allocator.alloc(u8, expected_rows.len + 1);
    defer std.heap.page_allocator.free(counts);
    @memset(counts, 0);
    counts[0] = 1;
    var saw_committed_row = false;
    var saw_preceding_row = false;
    for (messages) |durable| {
        const message_id = durable.message_id orelse {
            if (!saw_committed_row) saw_preceding_row = true;
            continue;
        };
        if (!messageIdBelongsToTurn(message_id, turn_id)) {
            if (!saw_committed_row) saw_preceding_row = true;
            continue;
        }
        if (std.mem.startsWith(u8, message_id["turn:".len + turn_id.len ..], ":msg:")) saw_committed_row = true;
        var reverse_index = expected_rows.len;
        while (reverse_index > 0) {
            reverse_index -= 1;
            const expected = expected_rows[reverse_index];
            if (durable.role != expected.role or
                !std.mem.eql(u8, durable.author, expected.author) or
                !std.mem.eql(u8, durable.body, expected.body)) continue;
            counts[reverse_index + 1] = @min(
                @as(u8, 2),
                counts[reverse_index + 1] +| counts[reverse_index],
            );
        }
    }
    return switch (counts[expected_rows.len]) {
        // `turn:{id}:msg:*` rows land in one commit transaction and are never
        // rewritten. With the whole turn in view (a row precedes it), zero
        // correspondences cannot improve on a later refresh.
        0 => if (saw_committed_row and saw_preceding_row) .divergent else .missing,
        1 => .unique,
        else => .ambiguous,
    };
}

/// Tail pages a bounded-thread probe may materialize before giving up. Four
/// pages (1024 rows) is far beyond any single turn's footprint relative to
/// the transcript tail; running out reproduces the pre-existing bounded
/// `.missing` veto rather than introducing a new failure state.
const ADOPTION_VALIDATION_MAX_TAIL_PAGES: usize = 4;

/// Judge one repair's turn correspondence against a refresh snapshot.
/// Bounded durable snapshots (`loadBounded`) carry `messages = &.{}` with
/// `message_offset` holding the full durable row count, so judging `.missing`
/// against that emptiness vetoed every refresh while any marker was pending —
/// a guaranteed veto storm, not evidence of divergence. When rows exist but
/// were not materialized, page the durable tail in from the projection store
/// and judge against real rows instead.
fn adoptionRefreshTurnMatch(
    self: anytype,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    turn_id: []const u8,
    thread: db_types.PersistedThread,
    expected_rows: anytype,
) !AdoptionTurnMatch {
    if (thread.messages.len != 0 or thread.message_offset == 0)
        return adoptionTurnMatch(thread.messages, expected_rows, turn_id);
    if (expected_rows.len == 0) return .unique;
    const allocator = std.heap.page_allocator;
    var pages: [ADOPTION_VALIDATION_MAX_TAIL_PAGES]db_types.LoadedMessagePage = undefined;
    var page_count: usize = 0;
    defer for (pages[0..page_count]) |*page| page.deinit();
    var combined: std.ArrayList(db_types.PersistedMessage) = .empty;
    defer combined.deinit(allocator);
    var before_offset: usize = thread.message_offset;
    while (page_count < pages.len and before_offset > 0) {
        // A store race (thread deleted, DB briefly unavailable) degrades to
        // the same bounded veto path a genuine mismatch takes.
        const page = self.storage.loadMessagePage(
            allocator,
            workspace_id,
            local_thread_id,
            before_offset,
            session_protocol.TRANSCRIPT_MESSAGE_PAGE_SIZE,
        ) catch return .missing;
        pages[page_count] = page;
        page_count += 1;
        if (page.messages.len == 0 or page.offset >= before_offset) break;
        // Older pages prepend so the accumulated rows keep transcript order
        // for the ordered-correspondence matcher.
        try combined.insertSlice(allocator, 0, page.messages);
        before_offset = page.offset;
        const match = try adoptionTurnMatch(combined.items, expected_rows, turn_id);
        if (match != .missing) return match;
    }
    return .missing;
}

test "a live tool row keeps its skills through later events and an adopted row gains them" {
    var send: SendState = .{ .provider = .claude, .status = .pending };
    defer freePendingTimelineEventsLocked(std.heap.page_allocator, &send.pending_events);
    try applyDaemonChatEventLocked({}, &send, "tool_call",
        \\{"call_id":"c1","title":"Read","kind":"read","status":"in_progress","input":"SKILL.md"}
    );
    try applyDaemonChatEventLocked({}, &send, "tool_call",
        \\{"call_id":"c2","title":"Read","kind":"read","status":"in_progress","input":"other"}
    );
    try applyDaemonChatEventLocked({}, &send, "tool_call",
        \\{"call_id":"c1","status":"completed","skill_uses":[{"name":"tiny","path":"/s/tiny/SKILL.md","companion_id":"","open":"file"}]}
    );
    // An event that leaves the field out, or sends it empty, clears nothing.
    try applyDaemonChatEventLocked({}, &send, "tool_call", "{\"call_id\":\"c1\",\"output\":\"done\"}");
    try applyDaemonChatEventLocked({}, &send, "tool_call", "{\"call_id\":\"c1\",\"status\":\"completed\",\"skill_uses\":[]}");
    const rows = send.pending_events.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(usize, 1), rows[0].skill_uses.len);
    try std.testing.expectEqualStrings("tiny", rows[0].skill_uses[0].name);
    try std.testing.expectEqual(@as(usize, 0), rows[1].skill_uses.len);

    // Saved rows: one still without identity, one adopted earlier.
    const allocator = std.testing.allocator;
    const Adopter = struct { allocator: std.mem.Allocator };
    var adopter: Adopter = .{ .allocator = allocator };
    var thread = try ChatThread.init(allocator, "Skills");
    defer thread.deinit(allocator);
    for ([_]?[]const u8{ "turn:t:msg:0", null }) |id| try thread.messages.append(allocator, .{
        .role = .system,
        .author = try allocator.dupeSentinel(u8, "Read", 0),
        .body = try allocator.dupeSentinel(u8, "SKILL.md", 0),
        .message_id = if (id) |value| try allocator.dupe(u8, value) else null,
    });
    var store = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[{"message_id":"turn:t:msg:0","sort_index":0,"role":"system","author":"Read","body":"SKILL.md","skill_uses":[{"name":"one","open":"file"}]},
        \\ {"message_id":"turn:t:msg:1","sort_index":1,"role":"system","author":"Read","body":"SKILL.md","skill_uses":[{"name":"two","open":"none"},{"name":"three","open":"file"}]},
        \\ {"message_id":"turn:t:msg:2","sort_index":2,"role":"system","author":"Read","body":"x","tool_call_id":"c9","skill_uses":[{"name":"four","companion_id":"cmp","open":"companion"}]}]
    , .{});
    defer store.deinit();
    for (0..2) |_| {
        try std.testing.expectEqual(AdoptionOutcome.complete, adoptTranscriptIdentitiesFromStoreMessages(&adopter, &thread, store.value.array.items));
        try std.testing.expectEqual(@as(usize, 3), thread.messages.items.len);
        try std.testing.expectEqualStrings("one", thread.messages.items[0].skill_uses[0].name);
        try std.testing.expectEqual(@as(usize, 2), thread.messages.items[1].skill_uses.len);
        try std.testing.expectEqualStrings("cmp", thread.messages.items[2].skill_uses[0].companion_id);
    }
}

test "mid-task messages render inline without consuming the main turn reply" {
    var send: SendState = .{ .provider = .claude, .status = .pending };
    defer freePendingTimelineEventsLocked(std.heap.page_allocator, &send.pending_events);
    try applyDaemonChatEventLocked({}, &send, "message",
        \\{"mid_task_role":"user","message_id":"turn:mid-task:q","title":"You","body":"Progress?"}
    );
    try applyDaemonChatEventLocked({}, &send, "message",
        \\{"mid_task_role":"assistant","message_id":"turn:mid-task:a","title":"Claude","body":"Running tests."}
    );
    const rows = send.pending_events.items;
    try std.testing.expect(send.status == .pending);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(rows[0].role == .user and rows[1].role == .assistant);
    try std.testing.expect(!pendingTimelineEventsContainAssistant(rows));
}

test "applyDaemonMessageEventLocked does not double-free on malformed images entry" {
    const allocator = std.testing.allocator;
    var send: SendState = .{ .provider = .claude, .status = .pending };
    defer freePendingTimelineEventsLocked(allocator, &send.pending_events);

    try std.testing.expectError(
        error.InvalidDaemonResponse,
        applyDaemonMessageEventLocked(allocator, &send,
            \\{"title":"You","body":"Attached screenshot","message_id":"turn:img:1","images":[{"path":"/tmp/a.png","mime":"image/png","byte_size":4},{}]}
        ),
    );
    try std.testing.expectError(
        error.InvalidDaemonResponse,
        applyDaemonMessageEventLocked(allocator, &send,
            \\{"title":"You","body":"Bad entry","message_id":"turn:img:2","images":[123]}
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), send.pending_events.items.len);
}

test "daemon tail splits assistant text at terminal think like the durable reducer" {
    var send_state: SendState = .{ .provider = .codex };
    defer {
        send_state.partial_text.deinit(std.heap.page_allocator);
        freePendingTimelineEventsLocked(std.heap.page_allocator, &send_state.pending_events);
    }
    try applyDaemonChatEventLocked({}, &send_state, "assistant_delta", "{\"text\":\"Reply to prompt.\"}");
    try applyDaemonChatEventLocked({}, &send_state, "tool_call", "{\"call_id\":\"r1\",\"kind\":\"think\",\"status\":\"in_progress\"}");
    try std.testing.expect(send_state.thinking);
    try applyDaemonChatEventLocked({}, &send_state, "tool_call", "{\"call_id\":\"r1\",\"kind\":\"think\",\"status\":\"completed\"}");
    try applyDaemonChatEventLocked({}, &send_state, "assistant_delta", "{\"text\":\"Reply to steer.\"}");
    flushPendingAssistantTextLocked(&send_state, std.heap.page_allocator);
    try std.testing.expectEqual(@as(usize, 2), send_state.pending_events.items.len);
    try std.testing.expectEqualStrings("Reply to prompt.", send_state.pending_events.items[0].body);
    try std.testing.expectEqualStrings("Reply to steer.", send_state.pending_events.items[1].body);
    try std.testing.expect(!send_state.thinking);
}

test "daemon tail keeps reply text whole while a parallel subagent streams" {
    var send_state: SendState = .{ .provider = .codex };
    defer {
        send_state.partial_text.deinit(std.heap.page_allocator);
        freePendingTimelineEventsLocked(std.heap.page_allocator, &send_state.pending_events);
    }
    try applyDaemonChatEventLocked({}, &send_state, "tool_call", "{\"call_id\":\"a1\",\"title\":\"keeper\",\"kind\":\"subagent\",\"status\":\"in_progress\"}");
    try applyDaemonChatEventLocked({}, &send_state, "assistant_delta", "{\"text\":\"The pilot \"}");
    try applyDaemonChatEventLocked({}, &send_state, "tool_call", "{\"call_id\":\"a1\",\"title\":\"\",\"kind\":\"subagent\",\"transcript_delta\":\"Gen\"}");
    try applyDaemonChatEventLocked({}, &send_state, "assistant_delta", "{\"text\":\"is live.\"}");
    try applyDaemonChatEventLocked({}, &send_state, "tool_call", "{\"call_id\":\"c2\",\"kind\":\"execute\",\"status\":\"in_progress\",\"input\":\"ls\"}");
    try applyDaemonChatEventLocked({}, &send_state, "assistant_delta", "{\"text\":\"after\"}");
    flushPendingAssistantTextLocked(&send_state, std.heap.page_allocator);
    try std.testing.expectEqual(@as(usize, 4), send_state.pending_events.items.len);
    try std.testing.expectEqualStrings("a1", send_state.pending_events.items[0].tool_call_id.?);
    try std.testing.expectEqualStrings("The pilot is live.", send_state.pending_events.items[1].body);
    try std.testing.expectEqualStrings("c2", send_state.pending_events.items[2].tool_call_id.?);
    try std.testing.expectEqualStrings("after", send_state.pending_events.items[3].body);
}

test "adoption matcher reports committed divergence only with the whole turn in view" {
    const allocator = std.testing.allocator;
    const expected = AdoptionExpectedRow{
        .row_index_hint = 1,
        .role = .assistant,
        .author = try allocator.dupe(u8, "Codex"),
        .body = try allocator.dupe(u8, "A.B."),
    };
    defer {
        allocator.free(expected.author);
        allocator.free(expected.body);
    }
    const rows = [_]AdoptionExpectedRow{expected};
    const full = [_]db_types.PersistedMessage{
        .{ .message_id = "turn:earlier:msg:1", .role = .assistant, .author = "Codex", .body = "before" },
        .{ .message_id = "turn:t:msg:1", .role = .assistant, .author = "Codex", .body = "A." },
        .{ .message_id = "turn:t:msg:2", .role = .assistant, .author = "Codex", .body = "B." },
    };
    try std.testing.expectEqual(AdoptionTurnMatch.divergent, try adoptionTurnMatch(&full, &rows, "t"));
    // A window starting inside the turn is not provably complete.
    try std.testing.expectEqual(AdoptionTurnMatch.missing, try adoptionTurnMatch(full[1..], &rows, "t"));
    // The commit is not visible yet: still the retryable race.
    try std.testing.expectEqual(AdoptionTurnMatch.missing, try adoptionTurnMatch(full[0..1], &rows, "t"));
}

fn messageIdBelongsToTurn(message_id: []const u8, turn_id: []const u8) bool {
    const prefix = "turn:";
    if (!std.mem.startsWith(u8, message_id, prefix)) return false;
    const tail = message_id[prefix.len..];
    return tail.len > turn_id.len and
        std.mem.eql(u8, tail[0..turn_id.len], turn_id) and
        tail[turn_id.len] == ':';
}

fn adoptionRepairSatisfiedByLiveThread(
    workspace_id: []const u8,
    thread: *const ChatThread,
    turn_id: []const u8,
) bool {
    const key = adoptionRetryKeyAlloc(workspace_id, thread.local_thread_id, turn_id) orelse return false;
    defer std.heap.page_allocator.free(key);
    const repair = adoption_retry_pending.get(key) orelse return false;
    const match = adoptionTurnMatch(thread.messages.items, repair.rows.items, turn_id) catch return false;
    return match == .unique;
}

/// Called only after validation, all fallible staging, and the ownership swap.
pub fn clearValidatedAdoptionRepairs(_: anytype) void {
    while (true) {
        var iterator = adoption_retry_pending.iterator();
        const entry = iterator.next() orelse return;
        const removed = adoption_retry_pending.fetchRemove(entry.key_ptr.*) orelse continue;
        var state = removed.value;
        state.deinit();
        std.heap.page_allocator.free(removed.key);
    }
}

pub fn pendingAdoptionRepairsSnapshot(
    _: anytype,
    allocator: std.mem.Allocator,
) ![]const storage_mod.PendingAdoptionRepair {
    const repairs = try allocator.alloc(storage_mod.PendingAdoptionRepair, adoption_retry_pending.count());
    var repair_index: usize = 0;
    var iterator = adoption_retry_pending.iterator();
    while (iterator.next()) |entry| : (repair_index += 1) {
        const parts = adoptionRetryKeyParts(entry.key_ptr.*) orelse return error.InvalidAdoptionRepairKey;
        const rows = try allocator.alloc(storage_mod.PendingAdoptionRow, entry.value_ptr.rows.items.len);
        for (entry.value_ptr.rows.items, rows) |expected, *row| {
            row.* = .{
                .row_index = expected.row_index_hint,
                .role = expected.role,
                .author = try allocator.dupe(u8, expected.author),
                .body = try allocator.dupe(u8, expected.body),
            };
        }
        repairs[repair_index] = .{
            .workspace_id = try allocator.dupe(u8, parts.workspace_id),
            .local_thread_id = try allocator.dupe(u8, parts.local_thread_id),
            .turn_id = try allocator.dupe(u8, parts.turn_id),
            .rows = rows,
        };
    }
    return repairs;
}

pub fn restorePendingAdoptionRepairs(repairs: []const storage_mod.PendingAdoptionRepair) !void {
    for (repairs) |repair| {
        const key = adoptionRetryKeyAlloc(repair.workspace_id, repair.local_thread_id, repair.turn_id) orelse
            return error.OutOfMemory;
        if (adoption_retry_pending.contains(key)) {
            std.heap.page_allocator.free(key);
            continue;
        }
        var key_owned = true;
        errdefer if (key_owned) std.heap.page_allocator.free(key);
        var state: AdoptionRetryState = .{
            .attempts = ADOPTION_RETRY_MAX_ATTEMPTS,
            .next_retry_at_ms = std.math.maxInt(i64),
            .terminal_failed = true,
            .turn_id = try std.heap.page_allocator.dupe(u8, repair.turn_id),
        };
        var state_owned = true;
        errdefer if (state_owned) state.deinit();
        for (repair.rows) |source| {
            var row: AdoptionExpectedRow = .{
                .row_index_hint = source.row_index,
                .role = source.role,
                .author = try std.heap.page_allocator.dupe(u8, source.author),
                .body = undefined,
            };
            var row_owned = true;
            errdefer if (row_owned) std.heap.page_allocator.free(row.author);
            row.body = try std.heap.page_allocator.dupe(u8, source.body);
            errdefer if (row_owned) std.heap.page_allocator.free(row.body);
            try state.rows.append(std.heap.page_allocator, row);
            row_owned = false;
        }
        adoption_retry_pending.put(std.heap.page_allocator, key, state) catch |err| {
            return err;
        };
        key_owned = false;
        state_owned = false;
    }
}

fn deinitAdoptionRepairs() void {
    while (true) {
        var iterator = adoption_retry_pending.iterator();
        const entry = iterator.next() orelse break;
        const removed = adoption_retry_pending.fetchRemove(entry.key_ptr.*) orelse continue;
        var state = removed.value;
        state.deinit();
        std.heap.page_allocator.free(removed.key);
    }
    adoption_retry_pending.deinit(std.heap.page_allocator);
    adoption_retry_pending = .empty;
}

/// Terminal-tick entry: run adoption and queue a retry when incomplete.
/// Never blocks or gates the caller's flush.
fn adoptDaemonTranscriptIdentitiesWithRetry(self: anytype, project_index: usize, thread: *ChatThread, turn_id: []const u8) void {
    if (project_index >= self.project_controller.projects.items.len) return;
    const workspace_id = self.project_controller.projects.items[project_index].id;
    switch (adoptDaemonTranscriptIdentities(self, project_index, thread)) {
        .complete => if (adoptionRepairSatisfiedByLiveThread(workspace_id, thread, turn_id))
            clearAdoptionPending(workspace_id, thread.local_thread_id, turn_id),
        // Capture only the rows left id-less by this turn's partial adoption;
        // already-adopted history is outside this marker's correspondence set.
        .incomplete => markAdoptionPending(workspace_id, thread, turn_id),
    }
}

/// M5-P4 Amendment 2: pending-retry thread lookup spanning live threads,
/// archived threads, and archived workspaces (adoption only needs the
/// workspace id and the thread rows, both preserved by archiving).
fn retryAdoptionThreadByLocalId(self: anytype, workspace_id: []const u8, local_thread_id: []const u8) ?*ChatThread {
    for (self.project_controller.projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return thread;
        }
        for (project.archived_threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return thread;
        }
    }
    for (self.project_controller.archived_projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, workspace_id)) continue;
        for (project.threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return thread;
        }
        for (project.archived_threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) return thread;
        }
    }
    return null;
}

/// Retry pump: at most one due adoption per tick (each retry is one local
/// RPC; the interval bounds pressure). Threads that no longer exist drop
/// their entry. Returns whether an adoption completed this tick.
fn retryPendingAdoptions(self: anytype) bool {
    if (adoption_retry_pending.count() == 0) return false;
    const now_ms = daemon_client.nowMs();
    var due_key: ?[]const u8 = null;
    var iterator = adoption_retry_pending.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.terminal_failed) continue;
        if (entry.value_ptr.next_retry_at_ms <= now_ms) {
            due_key = entry.key_ptr.*;
            break;
        }
    }
    const key = due_key orelse return false;
    const parts = adoptionRetryKeyParts(key) orelse {
        if (adoption_retry_pending.fetchRemove(key)) |entry| {
            var state = entry.value;
            state.deinit();
            std.heap.page_allocator.free(entry.key);
        }
        return false;
    };
    // M5-P4 Amendment 2: the lookup must also reach archived threads and
    // archived workspaces — archiving preserves the rows, so dropping the
    // entry here used to leave them id-less forever (permanent duplication
    // once the store belt restored the identity twins on unarchive).
    const thread = retryAdoptionThreadByLocalId(self, parts.workspace_id, parts.local_thread_id) orelse {
        // Thread deleted everywhere (live, archived, archived workspace):
        // nothing left to adopt.
        clearAdoptionPending(parts.workspace_id, parts.local_thread_id, parts.turn_id);
        return false;
    };
    switch (adoptDaemonTranscriptIdentitiesByWorkspaceId(self, parts.workspace_id, thread)) {
        .complete => {
            if (adoptionRepairSatisfiedByLiveThread(parts.workspace_id, thread, parts.turn_id)) {
                clearAdoptionPending(parts.workspace_id, parts.local_thread_id, parts.turn_id);
                return true;
            }
            markAdoptionPending(parts.workspace_id, thread, parts.turn_id);
            return false;
        },
        .incomplete => {
            markAdoptionPending(parts.workspace_id, thread, parts.turn_id);
            return false;
        },
    }
}

test "M4-P5 amendment: incomplete adoption retries to a single identity set" {
    const allocator = std.testing.allocator;
    const AdoptState = struct {
        allocator: std.mem.Allocator,
        dirty: bool = false,
        pub fn markDirty(self: *@This()) void {
            self.dirty = true;
        }
    };
    var state: AdoptState = .{ .allocator = allocator };

    var thread = try ChatThread.init(allocator, "Adoption thread");
    defer thread.deinit(allocator);
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "hello m4p5", 0),
    });
    try thread.messages.append(allocator, .{
        .role = .assistant,
        .author = try allocator.dupeSentinel(u8, "Assistant", 0),
        .body = try allocator.dupeSentinel(u8, "still streaming", 0),
    });

    var store_parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        \\[{"message_id":"turn:t1:user","role":"user","body":"hello m4p5"},
        \\ {"message_id":"turn:t1:msg:1","role":"assistant","body":"stub-ok"}]
    ,
        .{},
    );
    defer store_parsed.deinit();
    const store_rows = store_parsed.value.array.items;

    // Failed-first adoption: the assistant row mismatches the durable body,
    // so the pass is incomplete — user id adopted, assistant left id-less,
    // and (the old one-shot bug) nothing would ever retry.
    try std.testing.expectEqual(
        AdoptionOutcome.incomplete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_rows),
    );
    // Daemon-owned adoption is projection-only; it never schedules a flush.
    try std.testing.expect(!state.dirty);
    try std.testing.expectEqualStrings("turn:t1:user", thread.messages.items[0].message_id.?);
    try std.testing.expect(thread.messages.items[1].message_id == null);

    // The projection converges on the durable body; the retry completes and
    // adopts the remaining identity.
    allocator.free(thread.messages.items[1].body);
    thread.messages.items[1].body = try allocator.dupeSentinel(u8, "stub-ok", 0);
    try std.testing.expectEqual(
        AdoptionOutcome.complete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_rows),
    );
    try std.testing.expectEqualStrings("turn:t1:msg:1", thread.messages.items[1].message_id.?);

    // Idempotent: another pass adopts nothing new, never grows the
    // projection, and keeps exactly one identity per row — the single
    // identity set the flush then persists (no snap-msg duplicates).
    try std.testing.expectEqual(
        AdoptionOutcome.complete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_rows),
    );
    try std.testing.expectEqual(@as(usize, 2), thread.messages.items.len);
    try std.testing.expectEqualStrings("turn:t1:user", thread.messages.items[0].message_id.?);
    try std.testing.expectEqualStrings("turn:t1:msg:1", thread.messages.items[1].message_id.?);

    // Registry mechanics: repeated incomplete outcomes accumulate one entry
    // with a bounded attempt counter; completion clears it.
    markAdoptionPending("ws-adopt-test", &thread, "turn-adopt-test");
    markAdoptionPending("ws-adopt-test", &thread, "turn-adopt-test");
    const key = adoptionRetryKeyAlloc("ws-adopt-test", thread.local_thread_id, "turn-adopt-test").?;
    defer std.heap.page_allocator.free(key);
    try std.testing.expectEqual(@as(u32, 2), adoption_retry_pending.get(key).?.attempts);
    clearAdoptionPending("ws-adopt-test", thread.local_thread_id, "turn-adopt-test");
    try std.testing.expect(adoption_retry_pending.get(key) == null);
}

test "terminal adoption sizes the tail only for partial projections within the daemon cap" {
    try std.testing.expect(adoptionTailLimit(0, 48) == null);
    try std.testing.expectEqual(@as(?u32, 56), adoptionTailLimit(1052, 48));
    try std.testing.expectEqual(@as(?u32, 500), adoptionTailLimit(600, 499));
    try std.testing.expect(adoptionTailLimit(600, 500) == null);
    try std.testing.expect(adoptionTailLimit(600, 501) == null);
}

test "terminal adoption falls back when the tail misses history or a shared identity" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "Tail coverage");
    defer thread.deinit(allocator);
    thread.persisted_message_offset = 20;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        \\[{"sort_index":19,"message_id":"prior"},
        \\ {"sort_index":20,"message_id":"first"},
        \\ {"sort_index":23,"message_id":"shared"},
        \\ {"sort_index":24,"message_id":"new"}]
    ,
        .{},
    );
    defer parsed.deinit();
    const rows = parsed.value.array.items;
    // A rowless projection has no earlier identity to search for.
    try std.testing.expect(adoptionTailCoversProjection(&thread, rows, 4));
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "ask", 0),
        .message_id = try allocator.dupe(u8, "shared"),
    });
    try std.testing.expect(adoptionTailCoversProjection(&thread, rows[1..], 3));
    // A long suffix from a second client displaced the first loaded row.
    try std.testing.expect(!adoptionTailCoversProjection(&thread, rows[2..], 2));
    // Even with the offset covered, a missing anchor needs the full read.
    try std.testing.expect(!adoptionTailCoversProjection(&thread, rows[0..2], 2));
    try std.testing.expect(adoptionTailCoversProjection(&thread, rows[0..2], 3));
}

test "terminal adoption hydrates the committed suffix of a bounded transcript" {
    const allocator = std.testing.allocator;
    const AdoptState = struct {
        allocator: std.mem.Allocator,
        dirty: bool = false,
        pub fn markDirty(self: *@This()) void {
            self.dirty = true;
        }
    };
    var state: AdoptState = .{ .allocator = allocator };

    var thread = try ChatThread.init(allocator, "Bounded adoption thread");
    defer thread.deinit(allocator);
    thread.persisted_message_offset = 10;
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "profile it", 0),
    });
    try thread.messages.append(allocator, .{
        .role = .assistant,
        .author = try allocator.dupeSentinel(u8, "Codex", 0),
        .body = try allocator.dupeSentinel(u8, "Still checking.", 0),
    });

    var store_parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        \\[{"sort_index":9,"message_id":"turn:old:msg:1","role":"assistant","author":"Codex","body":"Old history","images":[]},
        \\ {"sort_index":10,"message_id":"turn:t1:user","role":"user","author":"You","body":"profile it","images":[]},
        \\ {"sort_index":11,"message_id":"turn:t1:msg:1","role":"assistant","author":"Codex","body":"Still checking.","images":[]},
        \\ {"sort_index":12,"message_id":"turn:t1:msg:2","role":"system","author":"Ran command","body":"Output:\\nready","images":[],"tool_call_id":"call-1","tool_call_kind":"execute","tool_call_status":"completed"},
        \\ {"sort_index":13,"message_id":"turn:t1:msg:3","role":"assistant","author":"Codex","body":"Finished profile.","images":[]}]
    ,
        .{},
    );
    defer store_parsed.deinit();

    try std.testing.expectEqual(
        AdoptionOutcome.complete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_parsed.value.array.items),
    );
    // Daemon-owned adoption is projection-only; it never schedules a flush.
    try std.testing.expect(!state.dirty);
    try std.testing.expectEqual(@as(usize, 4), thread.messages.items.len);
    try std.testing.expectEqualStrings("turn:t1:user", thread.messages.items[0].message_id.?);
    try std.testing.expectEqualStrings("turn:t1:msg:1", thread.messages.items[1].message_id.?);
    try std.testing.expectEqualStrings("Ran command", thread.messages.items[2].author);
    try std.testing.expectEqualStrings("call-1", thread.messages.items[2].tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.execute, thread.messages.items[2].tool_call_kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, thread.messages.items[2].tool_call_status.?);
    try std.testing.expectEqualStrings("Finished profile.", thread.messages.items[3].body);

    // The same durable read is idempotent and never appends the suffix twice.
    try std.testing.expectEqual(
        AdoptionOutcome.complete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_parsed.value.array.items),
    );
    try std.testing.expectEqual(@as(usize, 4), thread.messages.items.len);
}

test "terminal adoption never re-appends shown history across durable sort-index gaps" {
    // Live regression (long companion thread): the store deletes each turn's
    // superseded provider snapshot marker, so durable sort indices have gaps
    // and `offset + count` points inside shown history. Terminal adoption
    // re-appended the older contiguous run (the 09:00 routine brief) under
    // every new reply, and the retry pump kept doing it until a GUI restart.
    const allocator = std.testing.allocator;
    const AdoptState = struct {
        allocator: std.mem.Allocator,
        dirty: bool = false,
        pub fn markDirty(self: *@This()) void {
            self.dirty = true;
        }
    };
    var state: AdoptState = .{ .allocator = allocator };

    const Row = struct { role: provider_models.ChatRole, author: []const u8, body: []const u8, id: []const u8 };
    const live_rows = [_]Row{
        .{ .role = .user, .author = "You", .body = "earlier ask", .id = "gui-msg:t0" },
        .{ .role = .assistant, .author = "Codex", .body = "earlier answer", .id = "turn:t0:msg:1" },
        // Gap 22: t0's snapshot marker, deleted when the brief ran.
        .{ .role = .system, .author = "Verde morning brief", .body = "brief prompt", .id = "turn:brief:user" },
        .{ .role = .assistant, .author = "Codex", .body = "checking", .id = "turn:brief:msg:1" },
        .{ .role = .assistant, .author = "Codex", .body = "brief answer", .id = "turn:brief:msg:2" },
        // Gap 26: brief's snapshot marker, deleted by the next turn.
        .{ .role = .user, .author = "You", .body = "desktop ask", .id = "gui-msg:t1" },
        .{ .role = .assistant, .author = "Codex", .body = "desktop reply", .id = "turn:t1:msg:1" },
        // Still in memory; the store already replaced it (gap 29).
        .{ .role = .system, .author = "__verde_codex_background_snapshot", .body = "Provider thread ID: p", .id = "turn:t1:msg:2" },
    };
    var thread = try ChatThread.init(allocator, "Juniper");
    defer thread.deinit(allocator);
    thread.persisted_message_offset = 20;
    for (live_rows) |row| try thread.messages.append(allocator, .{
        .role = row.role,
        .author = try allocator.dupeSentinel(u8, row.author, 0),
        .body = try allocator.dupeSentinel(u8, row.body, 0),
        .message_id = try allocator.dupe(u8, row.id),
    });

    // Dense math puts the suffix at 20 + 8 = 28: it re-appended the shown
    // desktop reply, then stopped at gap 29 and never reached the turn a
    // mobile client committed. (With fewer live rows the same math lands on
    // the contiguous brief run 23..25 and duplicates it under the reply.)
    var store_parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        \\[{"sort_index":20,"message_id":"gui-msg:t0","role":"user","author":"You","body":"earlier ask","images":[]},
        \\ {"sort_index":21,"message_id":"turn:t0:msg:1","role":"assistant","author":"Codex","body":"earlier answer","images":[]},
        \\ {"sort_index":23,"message_id":"turn:brief:user","role":"system","author":"Verde morning brief","body":"brief prompt","images":[]},
        \\ {"sort_index":24,"message_id":"turn:brief:msg:1","role":"assistant","author":"Codex","body":"checking","images":[]},
        \\ {"sort_index":25,"message_id":"turn:brief:msg:2","role":"assistant","author":"Codex","body":"brief answer","images":[]},
        \\ {"sort_index":27,"message_id":"gui-msg:t1","role":"user","author":"You","body":"desktop ask","images":[]},
        \\ {"sort_index":28,"message_id":"turn:t1:msg:1","role":"assistant","author":"Codex","body":"desktop reply","images":[]},
        \\ {"sort_index":30,"message_id":"mobile-msg:t2","role":"user","author":"You","body":"mobile ask","images":[]},
        \\ {"sort_index":31,"message_id":"turn:t2:msg:1","role":"assistant","author":"Codex","body":"mobile reply","images":[]},
        \\ {"sort_index":32,"message_id":"turn:t2:msg:2","role":"system","author":"__verde_codex_background_snapshot","body":"Provider thread ID: p","images":[]}]
    ,
        .{},
    );
    defer store_parsed.deinit();
    const store_rows = store_parsed.value.array.items;

    // The mobile-originated turn is the only new durable suffix: it lands
    // once, in order, after the newest shown row, and nothing shown repeats.
    try std.testing.expect(adoptionTailCoversProjection(&thread, store_rows, @intCast(store_rows.len)));
    try std.testing.expectEqual(
        AdoptionOutcome.complete,
        adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_rows),
    );
    try std.testing.expect(!state.dirty);
    const expected_tail = [_][]const u8{ "gui-msg:t1", "turn:t1:msg:1", "turn:t1:msg:2", "mobile-msg:t2", "turn:t2:msg:1", "turn:t2:msg:2" };
    try std.testing.expectEqual(@as(usize, 11), thread.messages.items.len);
    for (expected_tail, thread.messages.items[5..]) |id, message| {
        try std.testing.expectEqualStrings(id, message.message_id.?);
    }
    try std.testing.expectEqualStrings("Provider thread ID: p", thread.messages.items[10].body);

    // The retry pump and later turns' terminal passes re-run adoption over
    // the same durable read: they must never grow the projection, and the
    // newest durable reply stays the newest shown row.
    for (0..3) |_| {
        try std.testing.expectEqual(
            AdoptionOutcome.complete,
            adoptTranscriptIdentitiesFromStoreMessages(&state, &thread, store_rows),
        );
    }
    try std.testing.expectEqual(@as(usize, 11), thread.messages.items.len);
    var brief_rows: usize = 0;
    for (thread.messages.items) |message| {
        if (std.mem.eql(u8, message.message_id.?, "turn:brief:msg:2")) brief_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), brief_rows);
    try std.testing.expectEqualStrings("mobile reply", thread.messages.items[9].body);
}

test "quiet assistant markers are dropped on turn completion without dropping trailing-marker replies" {
    const allocator = std.testing.allocator;
    const StubState = struct {
        allocator: std.mem.Allocator,
        dirty: bool = false,
        pub fn dupeZ(self: *@This(), value: []const u8) ![:0]u8 {
            return self.allocator.dupeSentinel(u8, value, 0);
        }
        pub fn markDirty(self: *@This()) void {
            self.dirty = true;
        }
        pub fn setSidebarNotice(_: *@This(), _: []const u8) void {}
        pub fn reconcileCodexBackgroundSnapshot(_: *@This(), _: *ChatThread, _: []const u8) !void {}
        pub fn appendProjectedMessageToThread(
            self: *@This(),
            thread: *ChatThread,
            role: provider_models.ChatRole,
            author: []const u8,
            body: []const u8,
            _: ?*const ChatImageAttachment,
            _: []const ChatImageAttachment,
        ) !void {
            try thread.messages.append(self.allocator, .{
                .role = role,
                .author = try self.allocator.dupeSentinel(u8, author, 0),
                .body = try self.allocator.dupeSentinel(u8, body, 0),
                .image = null,
            });
        }
    };
    var state: StubState = .{ .allocator = allocator };
    var thread = try ChatThread.init(allocator, "Juniper quiet turn");
    defer thread.deinit(allocator);

    // 1. Standalone <no_reply/> via applySendSuccess (Juniper live-to-committed bug) is dropped.
    try applySendSuccess(&state, &thread, .{
        .provider_thread_id = "pt-1",
        .reply_text = "<no_reply/>",
    }, true, false);
    try std.testing.expectEqual(@as(usize, 0), thread.messages.items.len);

    // 2. Standalone <no_reply/> via applyPendingTimelineEvents is dropped, while real reply + trailing <no_reply/> is preserved for display-time stripping.
    var events: std.ArrayListUnmanaged(PendingTimelineEvent) = .empty;
    defer events.deinit(allocator);
    try events.append(allocator, .{
        .role = .assistant,
        .author = try allocator.dupe(u8, "Codex"),
        .body = try allocator.dupe(u8, "  <no_reply /> \n"),
    });
    defer allocator.free(events.items[0].author);
    defer allocator.free(events.items[0].body);
    try events.append(allocator, .{
        .role = .assistant,
        .author = try allocator.dupe(u8, "Antigravity"),
        .body = try allocator.dupe(u8, "Got it.\n\n<no_reply/>"),
    });
    defer allocator.free(events.items[1].author);
    defer allocator.free(events.items[1].body);
    try applyPendingTimelineEvents(&state, &thread, &events, false);
    try std.testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    try std.testing.expectEqualStrings("Got it.\n\n<no_reply/>", thread.messages.items[0].body);
}

test "adoption refresh veto count survives clear/re-mint and stays terminal" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "Veto thread");
    defer thread.deinit(allocator);
    try thread.messages.append(allocator, .{
        .role = .user,
        .author = try allocator.dupeSentinel(u8, "You", 0),
        .body = try allocator.dupeSentinel(u8, "veto body", 0),
    });

    // The marker's workspace is absent from every refresh snapshot, so each
    // validation fails — the shape of a projection that never converges.
    const persisted: db_types.PersistedState = .{};
    const TestStorage = struct {
        pub fn loadMessagePage(
            _: *const @This(),
            _: std.mem.Allocator,
            _: []const u8,
            _: []const u8,
            _: usize,
            _: usize,
        ) !db_types.LoadedMessagePage {
            return error.UnexpectedMessagePageLoad;
        }
    };
    var dummy: struct { storage: TestStorage = .{} } = .{};

    markAdoptionPending("ws-veto-test", &thread, "turn-veto-test");
    const key = adoptionRetryKeyAlloc("ws-veto-test", thread.local_thread_id, "turn-veto-test").?;
    defer std.heap.page_allocator.free(key);
    defer clearAdoptionRepairForTest("ws-veto-test", thread.local_thread_id, "turn-veto-test");

    var pass: u32 = 0;
    while (pass < 5) : (pass += 1) {
        try std.testing.expectError(
            error.AdoptionRepairMismatch,
            validateAdoptionRepairsForRefresh(&dummy, persisted),
        );
    }
    try std.testing.expectEqual(@as(u32, 5), adoption_retry_pending.get(key).?.refresh_validation_failures);

    // A clear (a premature completion claim) followed by a re-mint must
    // RESUME the veto count: restarting from zero let one cycling repair
    // freeze projection convergence app-wide forever.
    clearAdoptionPending("ws-veto-test", thread.local_thread_id, "turn-veto-test");
    markAdoptionPending("ws-veto-test", &thread, "turn-veto-test");
    try std.testing.expectEqual(@as(u32, 5), adoption_retry_pending.get(key).?.refresh_validation_failures);

    // The remaining vetoes still fire...
    pass = 0;
    while (pass < ADOPTION_REPAIR_MAX_REFRESH_VETOES - 5) : (pass += 1) {
        try std.testing.expectError(
            error.AdoptionRepairMismatch,
            validateAdoptionRepairsForRefresh(&dummy, persisted),
        );
    }
    // ...and the pass that crosses the bound drops the marker without
    // vetoing: the durable projection wins and the refresh applies.
    try validateAdoptionRepairsForRefresh(&dummy, persisted);
    try std.testing.expect(adoption_retry_pending.get(key) == null);

    // A poisoned re-mint seeds past the bound and can never veto again.
    markAdoptionPending("ws-veto-test", &thread, "turn-veto-test");
    try validateAdoptionRepairsForRefresh(&dummy, persisted);
    try std.testing.expect(adoption_retry_pending.get(key) == null);
}

// Records a finished in-app chat turn unless that exact pane currently has
// focus. The independent ledger survives ordinary state saves and process
// restarts until any pane-focus route acknowledges it.
//
// `daemon_owned_completion` (M4-P4 / Q3): when true the daemon already upserted
// `chat_completions` in the turn commit; the GUI never re-writes that row —
// focused clients clear it, unfocused clients only set the in-memory flag so
// the next focus/poll path can clear via the existing storage clear.
pub fn noteChatCompletion(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread, daemon_owned_completion: bool) void {
    // ACP agents advertise their slash commands during session setup; the
    // daemon now knows this provider's latest list, so refetch it next time.
    switch (thread.provider) {
        .cursor, .fx, .antigravity, .grok, .custom_acp => self.invalidateProviderSlashCatalog(),
        .codex, .opencode, .claude, .pi, .muse => {},
    }
    if (project_index >= self.project_controller.projects.items.len) return;
    const project = &self.project_controller.projects.items[project_index];
    if (!@TypeOf(self.*).isCompanionsWorkspace(project) and !thread.isHumanInitiated(project.id)) return;
    // Reading and reviewing are separate. Focus can acknowledge the daemon
    // notification immediately, even while the user is still drafting a reply.
    const completed_at_ms = unixTimestampMs();
    self.noteSidebarReview(project_index, thread_index, completed_at_ms);
    if (self.isChatThreadFocused(project_index, thread_index)) {
        // Focused-clear: storage clear drops the daemon-written row (or a
        // legacy GUI row) within one poll cycle. The daemon-owned path never
        // set the local pending flag, so arm it to pass clearChatCompletion's
        // pending gate (which keeps ordinary focus routes storage-free).
        if (daemon_owned_completion) {
            armFocusedDaemonCompletion(thread, completed_at_ms);
        }
        _ = self.clearChatCompletion(project_index, thread_index);
        return;
    }
    thread.completion_pending = true;
    thread.completed_at_ms = completed_at_ms;
    if (!daemon_owned_completion) {
        // Non-daemon / local paths still own the ledger write.
        self.storage.upsertChatCompletion(.{
            .workspace_id = project.id,
            .local_thread_id = thread.local_thread_id,
            .completed_at_ms = completed_at_ms,
        }) catch |err| {
            log.err("failed to persist chat completion via daemon: {s}", .{@errorName(err)});
        };
    }
    self.markDirty();

    fireChatNotification(self, project, thread, .done);
}

// Chimes WAITING once per approval request (keyed by call id) so a chat that
// stops for permission is audible like a terminal agent that needs input.
// Before this, chats only ever played the DONE chime.
fn noteChatApprovalEdge(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread) void {
    const send_state = thread.send_state;
    if (!send_state.mutex.tryLock()) return;
    const key: u64 = if (send_state.status != .pending)
        0
    else if (send_state.pending_approval) |approval|
        std.hash.Wyhash.hash(0, approval.call_id) | 1
    else
        0;
    send_state.mutex.unlock();

    if (key == thread.approval_notified_key) return;
    thread.approval_notified_key = key;
    if (key == 0) return;
    if (self.isChatThreadFocused(project_index, thread_index)) return;
    if (project_index >= self.project_controller.projects.items.len) return;
    fireChatNotification(self, &self.project_controller.projects.items[project_index], thread, .waiting);
}

// Chimes ERROR for a failed chat turn unless its pane already has focus.
fn noteChatFailure(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread) void {
    if (self.isChatThreadFocused(project_index, thread_index)) return;
    if (project_index >= self.project_controller.projects.items.len) return;
    fireChatNotification(self, &self.project_controller.projects.items[project_index], thread, .@"error");
}

/// A watched pull request's checks settled (git_changes_controller): the
/// chat gets the attention of a finished turn (sidebar mark, persisted
/// completion, OS notification with `body`) unless that chat pane has focus.
pub fn notePullRequestChecks(self: anytype, local_thread_id: []const u8, failed: bool, body: []const u8) void {
    for (self.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.threads.items, 0..) |*thread, thread_index| {
            if (!std.mem.eql(u8, thread.local_thread_id, local_thread_id)) continue;
            if (self.isChatThreadFocused(project_index, thread_index)) return;
            const completed_at_ms = unixTimestampMs();
            thread.completion_pending = true;
            thread.completed_at_ms = completed_at_ms;
            self.storage.upsertChatCompletion(.{
                .workspace_id = project.id,
                .local_thread_id = thread.local_thread_id,
                .completed_at_ms = completed_at_ms,
            }) catch |err| {
                log.err("failed to persist pull request checks attention: {s}", .{@errorName(err)});
            };
            self.markDirty();
            fireChatNotificationBody(self, project, thread, if (failed) .@"error" else .done, body);
            return;
        }
    }
}

fn fireChatNotification(self: anytype, project: anytype, thread: *ChatThread, chime: notifier.Chime) void {
    fireChatNotificationBody(self, project, thread, chime, null);
}

/// `body_override` replaces the chime's standard text (pull request checks).
fn fireChatNotificationBody(self: anytype, project: anytype, thread: *ChatThread, chime: notifier.Chime, body_override: ?[]const u8) void {
    if (!self.app_config.notifications_enabled) return;

    // The pane-less Companion thread cannot be revealed by focusing a chat
    // pane, so its completion copy must name the next action explicitly.
    const companion_name: ?[]const u8 = if (comptime @hasDecl(@TypeOf(self.*), "companionNameForThread"))
        self.companionNameForThread(project, thread)
    else if (project.isCompanionThread(thread)) "Companion" else null;
    const title = if (companion_name) |name|
        name
    else if (thread.title.len > 0)
        thread.title
    else
        utils.providerLabel(thread.provider);

    const dir = if (project.path.len > 0) std.fs.path.basename(project.path) else "";
    var body_buf: [256]u8 = undefined;
    const body = if (body_override) |text| text else switch (chime) {
        .done => completionNoticeBody(companion_name, dir, &body_buf),
        .waiting => if (dir.len > 0)
            std.fmt.bufPrint(&body_buf, "Needs your approval in {s}", .{dir}) catch "Needs your approval"
        else
            "Needs your approval",
        .@"error" => if (dir.len > 0)
            std.fmt.bufPrint(&body_buf, "Request failed in {s}", .{dir}) catch "Request failed"
        else
            "Request failed",
    };

    const icon: ?notifier.Icon = switch (thread.provider) {
        .codex => .{ .key = "codex", .png_bytes = CODEX_LOGO_BYTES },
        .opencode => .{ .key = "opencode", .png_bytes = OPENCODE_LOGO_BYTES },
        .claude => .{ .key = "claude", .png_bytes = CLAUDE_LOGO_BYTES },
        .cursor => .{ .key = "cursor", .png_bytes = CURSOR_LOGO_BYTES },
        .pi => .{ .key = "pi", .png_bytes = PI_LOGO_BYTES },
        .fx => .{ .key = "fx", .png_bytes = FX_LOGO_BYTES },
        .antigravity => .{ .key = "antigravity", .png_bytes = ANTIGRAVITY_LOGO_BYTES },
        .grok => .{ .key = "grok", .png_bytes = GROK_LOGO_BYTES },
        .muse, .custom_acp => null,
    };
    notifier.notifyAgent(self.allocator, title, body, icon, chime);
}

// A focused completion can be observed before the daemon snapshot carrying
// its exact finish time. The observation time is an upper bound that lets the
// acknowledgement suppress that snapshot without covering a later turn.
fn armFocusedDaemonCompletion(thread: anytype, now_ms: i64) void {
    thread.completion_pending = true;
    if (thread.completed_at_ms == 0) thread.completed_at_ms = now_ms;
}

/// Completion toast copy. Companion completions name the companion and point
/// at its panel because no chat pane exists to focus; ordinary threads keep
/// the established "Reply ready" wording.
pub fn completionNoticeBody(companion_name: ?[]const u8, dir: []const u8, buf: []u8) []const u8 {
    if (companion_name) |name| {
        if (dir.len > 0) {
            return std.fmt.bufPrint(buf, "{s} has an update from {s}. Open the companion to review.", .{ name, dir }) catch
                "Your companion has an update. Open the companion to review.";
        }
        return std.fmt.bufPrint(buf, "{s} has an update. Open the companion to review.", .{name}) catch
            "Your companion has an update. Open the companion to review.";
    }
    if (dir.len > 0) return std.fmt.bufPrint(buf, "Reply ready in {s}", .{dir}) catch "Reply ready";
    return "Reply ready";
}

// True only when the exact chat pane owns focus in the focused window.
// Merely being visible beside a terminal/browser pane must still queue DONE.
pub fn isChatThreadFocused(self: anytype, project_index: usize, thread_index: usize) bool {
    if (!self.window_input_focus) return false;
    if (project_index != self.project_controller.selected_index) return false;
    if (project_index >= self.project_controller.projects.items.len) return false;
    const layout = &self.project_controller.projects.items[project_index].workspace_layout;
    const focused_pane_id = layout.focused_pane_id orelse return false;
    if (layout.maximized_pane_id) |max_id| {
        if (max_id != focused_pane_id) return false;
    }
    const pane = layout.paneById(focused_pane_id) orelse return false;
    return switch (pane.ref) {
        .chat => |ref| ref.thread_index == thread_index,
        else => false,
    };
}

pub fn capturePendingProviderThreadId(self: anytype, thread: *ChatThread) void {
    if (thread.provider_thread_id != null) return;

    const send_state = thread.send_state;
    if (!send_state.mutex.tryLock()) return;
    const daemon_owned = send_state.daemon_owned;
    const thread_id = if (send_state.status == .pending and send_state.provisional_provider_thread_id != null)
        self.allocator.dupeSentinel(u8, send_state.provisional_provider_thread_id.?, 0) catch null
    else
        null;
    send_state.mutex.unlock();

    thread.provider_thread_id = thread_id orelse return;
    if (daemon_owned) return;
    self.markDirty();
    self.flushDirtyNow();
}

fn remoteCancelQueued(chat: *const State, profile_id: []const u8, turn_id: []const u8) bool {
    for (chat.remote_control_dispatches.items) |dispatch| {
        if (dispatch.action != .cancel) continue;
        if (std.mem.eql(u8, dispatch.target.profile_id, profile_id) and
            std.mem.eql(u8, dispatch.target.turn_id, turn_id)) return true;
    }
    return false;
}

fn remoteApprovalQueued(chat: *const State, profile_id: []const u8, turn_id: []const u8, call_id: []const u8) bool {
    for (chat.remote_control_dispatches.items) |dispatch| switch (dispatch.action) {
        .cancel, .copy => {},
        .approve => |approval| if (std.mem.eql(u8, dispatch.target.profile_id, profile_id) and
            std.mem.eql(u8, dispatch.target.turn_id, turn_id) and
            std.mem.eql(u8, approval.call_id, call_id)) return true,
    };
    return false;
}

fn enqueueRemoteCancel(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    turn_id: []const u8,
    started_at_ms: i64,
    via_agent: bool,
) !void {
    if (self.chat_controller.remote_control_dispatches.items.len >= MAX_REMOTE_CONTROL_DISPATCHES) {
        return error.TooManyRemoteControls;
    }
    if (project_index >= self.project_controller.projects.items.len) return error.WorkspaceNotFound;
    const pinned = thread.pinnedRuntimeRoute() orelse return error.RemoteRuntimeRouteNotPinned;
    if (remoteCancelQueued(&self.chat_controller, pinned.profile_id, turn_id)) return;
    var target = try OwnedRemoteTurnTarget.init(
        self.allocator,
        self.project_controller.projects.items[project_index].id,
        thread,
        turn_id,
        started_at_ms,
    );
    errdefer target.deinit(self.allocator);
    try self.chat_controller.remote_control_dispatches.append(self.allocator, .{
        .target = target,
        .action = .{ .cancel = .{ .via_agent = via_agent } },
    });
}

fn enqueueRemoteCancelForState(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    turn_id: []const u8,
    started_at_ms: i64,
    via_agent: bool,
) !void {
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "runtime_service") and
        @hasField(std.meta.Child(@TypeOf(self)), "chat_controller") and
        @hasField(std.meta.Child(@TypeOf(self)), "project_controller"))
    {
        return enqueueRemoteCancel(self, project_index, thread, turn_id, started_at_ms, via_agent);
    } else {
        return error.RemoteRuntimeControlsUnavailable;
    }
}

fn enqueueRemoteApproval(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    turn_id: []const u8,
    call_id: []const u8,
    decision: provider_types.ApprovalDecision,
    started_at_ms: i64,
) !void {
    if (self.chat_controller.remote_control_dispatches.items.len >= MAX_REMOTE_CONTROL_DISPATCHES) {
        return error.TooManyRemoteControls;
    }
    if (project_index >= self.project_controller.projects.items.len) return error.WorkspaceNotFound;
    const pinned = thread.pinnedRuntimeRoute() orelse return error.RemoteRuntimeRouteNotPinned;
    if (remoteApprovalQueued(&self.chat_controller, pinned.profile_id, turn_id, call_id)) return;
    var target = try OwnedRemoteTurnTarget.init(
        self.allocator,
        self.project_controller.projects.items[project_index].id,
        thread,
        turn_id,
        started_at_ms,
    );
    errdefer target.deinit(self.allocator);
    const owned_call_id = try self.allocator.dupe(u8, call_id);
    errdefer self.allocator.free(owned_call_id);
    try self.chat_controller.remote_control_dispatches.append(self.allocator, .{
        .target = target,
        .action = .{ .approve = .{ .call_id = owned_call_id, .decision = decision } },
    });
}

fn enqueueRemoteApprovalForState(
    self: anytype,
    project_index: usize,
    thread: *ChatThread,
    turn_id: []const u8,
    call_id: []const u8,
    decision: provider_types.ApprovalDecision,
    started_at_ms: i64,
) !void {
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "runtime_service") and
        @hasField(std.meta.Child(@TypeOf(self)), "chat_controller") and
        @hasField(std.meta.Child(@TypeOf(self)), "project_controller"))
    {
        return enqueueRemoteApproval(
            self,
            project_index,
            thread,
            turn_id,
            call_id,
            decision,
            started_at_ms,
        );
    } else {
        return error.RemoteRuntimeControlsUnavailable;
    }
}

/// `gone`: the other machine, or this one before it was sent, found that the
/// request no longer waits.
const RemoteControlOutcome = enum { accepted, gone, failed };

fn applyRemoteControlCompletion(self: anytype, dispatch: *const RemoteControlDispatch, outcome: RemoteControlOutcome) bool {
    const accepted = outcome == .accepted;
    // The chat may show another request by now, or be closed.
    if (dispatch.action == .approve and outcome == .gone) {
        self.setSidebarNotice(provider_types.APPROVAL_GONE);
        return true;
    }
    const resolved = self.projectThreadIndexByLocalId(dispatch.target.workspace_id, dispatch.target.local_thread_id) orelse return false;
    const thread = &self.project_controller.projects.items[resolved.project_index].threads.items[resolved.thread_index];
    if (!remoteTargetMatchesThread(&dispatch.target, thread)) return false;
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    switch (dispatch.action) {
        .cancel => {
            if (!daemonStopIdentityMatches(send_state, dispatch.target.started_at_ms, dispatch.target.turn_id)) return false;
            if (!accepted) {
                // Refused to an agent, but the person has pressed Stop since:
                // `issuePendingThreadStop` sends it again, as theirs.
                if (dispatch.action.cancel.via_agent and !send_state.stop_via_agent) return false;
                rollbackStopLocked(send_state, "Failed to stop the remote provider reply. Try again.");
                return true;
            }
            clearControlFailureLocked(send_state);
            send_state.stop_signal_sent = true;
            return true;
        },
        .approve => |approval| {
            const current = send_state.pending_approval orelse return false;
            if (!std.mem.eql(u8, current.call_id, approval.call_id)) return false;
            if (!accepted) {
                setControlFailureLocked(send_state, "Failed to send the remote approval decision. Try again.");
                return true;
            }
            clearControlFailureLocked(send_state);
            return resolveApprovalLocked(send_state, approval.decision);
        },
        .copy => {
            if (!accepted) self.setSidebarNotice(COPY_TEXT_FAILED);
            return false;
        },
    }
}

/// `ApprovalParts.view().exact` is false: what the card shows is marked or cut.
/// Gets the real text of the request `key` names and copies it.
pub fn copyApprovalText(self: anytype, thread: *ChatThread, key: u64) void {
    copyApprovalTextInner(self, thread, key) catch |err| {
        log.warn("failed to get the text of a request: {s}", .{@errorName(err)});
        self.setSidebarNotice(COPY_TEXT_FAILED);
    };
}

const COPY_TEXT_FAILED = "Could not copy the text of this request. Try again.";

fn copyApprovalTextInner(self: anytype, thread: *ChatThread, key: u64) !void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    const turn_id, const call_id, const started_at_ms = blk: {
        defer send_state.mutex.unlock();
        if (approvalKeyLocked(thread) != key) return error.ApprovalChanged;
        const turn = try self.allocator.dupe(u8, send_state.daemon_turn_id orelse return error.NotADaemonTurn);
        errdefer self.allocator.free(turn);
        break :blk .{ turn, try self.allocator.dupe(u8, send_state.pending_approval.?.call_id), send_state.started_at_ms };
    };
    defer self.allocator.free(turn_id);
    defer self.allocator.free(call_id);

    if (threadUsesRemoteRuntime(thread)) {
        const project_index = liveProjectIndexForThread(self, thread) orelse return error.WorkspaceNotFound;
        if (self.chat_controller.remote_control_dispatches.items.len >= MAX_REMOTE_CONTROL_DISPATCHES) return error.TooManyRemoteControls;
        var target = try OwnedRemoteTurnTarget.init(self.allocator, self.project_controller.projects.items[project_index].id, thread, turn_id, started_at_ms);
        errdefer target.deinit(self.allocator);
        const owned_call_id = try self.allocator.dupe(u8, call_id);
        errdefer self.allocator.free(owned_call_id);
        return self.chat_controller.remote_control_dispatches.append(self.allocator, .{ .target = target, .action = .{ .copy = .{ .call_id = owned_call_id } } });
    }
    const response = try daemon_client.requestAlloc(self.allocator, self.storage.pref_path, "chat.turn.tail", .{ .turn_id = turn_id, .approval_text = call_id }, 4);
    defer self.allocator.free(response);
    try copyApprovalResponse(self, response);
}

fn copyApprovalResponse(self: anytype, response: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response, .{});
    defer parsed.deinit();
    const result = try jsonRpcResult(parsed.value);
    if (result != .object) return error.InvalidDaemonResponse;
    const text = jsonValueString(result.object.get("approval_text") orelse .null) orelse return error.InvalidDaemonResponse;
    if (!self.setClipboardText(text)) return error.ClipboardUnavailable;
    self.setSidebarNotice("Copied the text of this request.");
}

fn serviceRemoteControls(self: anytype) bool {
    const service = runtimeServiceFromState(self) orelse return false;
    var changed = false;
    var index: usize = 0;
    while (index < self.chat_controller.remote_control_dispatches.items.len) {
        const dispatch = &self.chat_controller.remote_control_dispatches.items[index];
        const ticket = dispatch.ticket orelse {
            index += 1;
            continue;
        };
        var result = service.takeRpcResult(ticket) catch |err| {
            log.warn("failed to drain remote chat control ticket: {s}", .{@errorName(err)});
            changed = applyRemoteControlCompletion(self, dispatch, .failed) or changed;
            var removed = self.chat_controller.remote_control_dispatches.swapRemove(index);
            removed.deinit(self.allocator);
            continue;
        } orelse {
            index += 1;
            continue;
        };
        const outcome: RemoteControlOutcome = switch (result) {
            .response => |response| blk: {
                if (dispatch.action == .copy) {
                    copyApprovalResponse(self, response.json) catch break :blk .failed;
                    break :blk .accepted;
                }
                if (dispatch.action == .approve and approvalGone(self.allocator, response.json)) break :blk .gone;
                ensureJsonRpcOk(self.allocator, response.json) catch break :blk .failed;
                break :blk .accepted;
            },
            .failed, .canceled => .failed,
        };
        changed = applyRemoteControlCompletion(self, dispatch, outcome) or changed;
        result.deinit();
        var removed = self.chat_controller.remote_control_dispatches.swapRemove(index);
        removed.deinit(self.allocator);
    }

    index = 0;
    while (index < self.chat_controller.remote_control_dispatches.items.len) {
        const dispatch = &self.chat_controller.remote_control_dispatches.items[index];
        if (dispatch.ticket != null) {
            index += 1;
            continue;
        }
        const resolved = self.projectThreadIndexByLocalId(dispatch.target.workspace_id, dispatch.target.local_thread_id);
        const target_current = if (resolved) |location|
            remoteTargetMatchesThread(
                &dispatch.target,
                &self.project_controller.projects.items[location.project_index].threads.items[location.thread_index],
            )
        else
            false;
        if (!target_current or !remoteServiceCanAddressTarget(service, &dispatch.target)) {
            changed = applyRemoteControlCompletion(self, dispatch, if (target_current) .failed else .gone) or changed;
            var removed = self.chat_controller.remote_control_dispatches.swapRemove(index);
            removed.deinit(self.allocator);
            continue;
        }

        const ticket = switch (dispatch.action) {
            .cancel => |cancel| service.beginRpc(dispatch.target.profile_id, "chat.turn.cancel", .{
                .turn_id = dispatch.target.turn_id,
                .via_agent = cancel.via_agent,
            }),
            .approve => |approval| service.beginRpc(dispatch.target.profile_id, "chat.turn.approve", .{
                .turn_id = dispatch.target.turn_id,
                .call_id = approval.call_id,
                .decision = @tagName(approval.decision),
                // Agents answer through the daemon, never here (ipc/server.zig).
                .answered_by = "person",
            }),
            .copy => |copy| service.beginRpc(dispatch.target.profile_id, "chat.turn.tail", .{
                .turn_id = dispatch.target.turn_id,
                .approval_text = copy.call_id,
            }),
        } catch |err| {
            if (err == error.RuntimeRpcBusy or err == error.RuntimeRpcResultPending) {
                index += 1;
                continue;
            }
            log.warn("failed to start remote chat control: {s}", .{@errorName(err)});
            changed = applyRemoteControlCompletion(self, dispatch, .failed) or changed;
            var removed = self.chat_controller.remote_control_dispatches.swapRemove(index);
            removed.deinit(self.allocator);
            continue;
        };
        dispatch.ticket = ticket;
        index += 1;
    }
    return changed;
}

pub fn issuePendingThreadStop(self: anytype, project_index: ?usize, project_path: []const u8, thread: *ChatThread) void {
    var provider: Provider = undefined;
    var thread_id: ?[]u8 = null;
    var turn_id: ?[]u8 = null;
    var addressed_started_at_ms: i64 = 0;

    const send_state = thread.send_state;
    if (!send_state.mutex.tryLock()) return;
    if (send_state.status != .pending or !send_state.stop_requested or send_state.stop_signal_sent) {
        send_state.mutex.unlock();
        return;
    }
    if (send_state.daemon_owned) {
        addressed_started_at_ms = send_state.started_at_ms;
        const remote_runtime = threadUsesRemoteRuntime(thread);
        const daemon_turn_id = if (send_state.daemon_turn_id) |id| self.allocator.dupe(u8, id) catch null else null;
        const via_agent = send_state.stop_via_agent;
        send_state.mutex.unlock();
        const owned_daemon_turn_id = daemon_turn_id orelse {
            send_state.mutex.lock();
            rollbackStopLocked(send_state, "Could not address the running provider turn. Try again.");
            send_state.mutex.unlock();
            return;
        };
        defer self.allocator.free(owned_daemon_turn_id);
        if (remote_runtime) {
            const resolved_project_index = project_index orelse {
                send_state.mutex.lock();
                rollbackStopLocked(send_state, "Could not address the remote provider turn during shutdown.");
                send_state.mutex.unlock();
                return;
            };
            enqueueRemoteCancelForState(
                self,
                resolved_project_index,
                thread,
                owned_daemon_turn_id,
                addressed_started_at_ms,
                via_agent,
            ) catch |err| {
                log.warn("failed to queue remote chat cancellation: {s}", .{@errorName(err)});
                send_state.mutex.lock();
                if (daemonStopIdentityMatches(send_state, addressed_started_at_ms, owned_daemon_turn_id)) {
                    rollbackStopLocked(send_state, "Failed to queue the remote stop request. Try again.");
                }
                send_state.mutex.unlock();
            };
            return;
        }
        self.cancelDaemonChatTurn(owned_daemon_turn_id, via_agent) catch |err| {
            log.warn("failed to cancel daemon chat turn: {s}", .{@errorName(err)});
            send_state.mutex.lock();
            if (daemonStopIdentityMatches(send_state, addressed_started_at_ms, owned_daemon_turn_id)) {
                rollbackStopLocked(send_state, "Failed to stop provider reply. Try again.");
            } else {
                setControlFailureLocked(send_state, "The running provider turn changed before stop completed. Try again.");
            }
            send_state.mutex.unlock();
            return;
        };
        send_state.mutex.lock();
        if (!daemonStopIdentityMatches(send_state, addressed_started_at_ms, owned_daemon_turn_id)) {
            setControlFailureLocked(send_state, "The running provider turn changed before stop completed. Try again.");
            send_state.mutex.unlock();
            return;
        }
        clearControlFailureLocked(send_state);
        send_state.stop_signal_sent = true;
        send_state.mutex.unlock();
        return;
    }
    addressed_started_at_ms = send_state.started_at_ms;
    provider = thread.provider;
    const pending_thread_id: ?[]const u8 = if (thread.provider_thread_id) |existing|
        existing
    else if (send_state.provisional_provider_thread_id) |provisional|
        provisional
    else
        null;
    if (pending_thread_id) |resolved_thread_id| {
        if (provider == .opencode or provider == .codex or provider == .claude or send_state.active_turn_id != null) {
            thread_id = self.allocator.dupe(u8, resolved_thread_id) catch null;
            turn_id = if (send_state.active_turn_id) |active_turn_id|
                self.allocator.dupe(u8, active_turn_id) catch null
            else
                null;
        }
    } else if (provider == .claude) {
        // Claude's current interrupt path targets the active bridge
        // process group, so it can still stop a fresh turn before the
        // SDK has emitted a session id.
        thread_id = self.allocator.dupe(u8, "") catch null;
    }
    send_state.mutex.unlock();

    const owned_thread_id = thread_id orelse {
        send_state.mutex.lock();
        rollbackStopLocked(send_state, "Could not address the running provider turn. Try again.");
        send_state.mutex.unlock();
        return;
    };
    defer self.allocator.free(owned_thread_id);
    defer if (turn_id) |owned_turn_id| self.allocator.free(owned_turn_id);

    const execution_target = if (project_index) |index|
        self.providerExecutionTargetForProjectThread(index, thread, 0) orelse {
            send_state.mutex.lock();
            rollbackStopLocked(send_state, "Could not resolve the provider execution target. Try again.");
            send_state.mutex.unlock();
            return;
        }
    else
        ProviderExecutionTarget{ .local = project_path };

    self.interruptThreadViaHarness(execution_target, provider, owned_thread_id, turn_id) catch |err| {
        log.warn("failed to interrupt provider turn: {s}", .{@errorName(err)});
        send_state.mutex.lock();
        if (nonDaemonStopIdentityMatches(thread, send_state, addressed_started_at_ms, owned_thread_id, turn_id)) {
            rollbackStopLocked(send_state, "Failed to stop provider reply. Try again.");
        } else {
            setControlFailureLocked(send_state, "The running provider turn changed before stop completed. Try again.");
        }
        send_state.mutex.unlock();
        self.setSidebarNotice("Failed to stop provider reply.");
        return;
    };
    send_state.mutex.lock();
    if (!nonDaemonStopIdentityMatches(thread, send_state, addressed_started_at_ms, owned_thread_id, turn_id)) {
        setControlFailureLocked(send_state, "The running provider turn changed before stop completed. Try again.");
        send_state.mutex.unlock();
        return;
    }
    clearControlFailureLocked(send_state);
    send_state.stop_signal_sent = true;
    send_state.mutex.unlock();
}

fn setControlFailureLocked(send_state: *SendState, message: []const u8) void {
    const page_alloc = std.heap.page_allocator;
    if (send_state.control_error_message) |old| page_alloc.free(old);
    send_state.control_error_message = page_alloc.dupe(u8, message) catch null;
    send_state.ui_revision +%= 1;
}

fn clearControlFailureLocked(send_state: *SendState) void {
    if (send_state.control_error_message) |old| std.heap.page_allocator.free(old);
    send_state.control_error_message = null;
    send_state.ui_revision +%= 1;
}

fn rollbackStopLocked(send_state: *SendState, message: []const u8) void {
    send_state.stop_requested = false;
    send_state.stop_signal_sent = false;
    setControlFailureLocked(send_state, message);
}

fn daemonStopIdentityMatches(send_state: *const SendState, started_at_ms: i64, turn_id: []const u8) bool {
    return send_state.status == .pending and send_state.daemon_owned and send_state.stop_requested and
        !send_state.stop_signal_sent and send_state.started_at_ms == started_at_ms and
        send_state.daemon_turn_id != null and std.mem.eql(u8, send_state.daemon_turn_id.?, turn_id);
}

fn nonDaemonStopIdentityMatches(
    thread: *const ChatThread,
    send_state: *const SendState,
    started_at_ms: i64,
    thread_id: []const u8,
    turn_id: ?[]const u8,
) bool {
    const current_thread_id: ?[]const u8 = if (thread.provider_thread_id) |existing|
        existing
    else if (send_state.provisional_provider_thread_id) |provisional|
        provisional
    else
        null;
    const same_turn = if (turn_id) |addressed_turn|
        send_state.active_turn_id != null and std.mem.eql(u8, send_state.active_turn_id.?, addressed_turn)
    else
        send_state.active_turn_id == null;
    return send_state.status == .pending and !send_state.daemon_owned and send_state.stop_requested and
        !send_state.stop_signal_sent and send_state.started_at_ms == started_at_ms and current_thread_id != null and
        std.mem.eql(u8, current_thread_id.?, thread_id) and same_turn;
}

fn steerQueuedNextTurnNotice(buf: []u8, provider: Provider) []const u8 {
    return providerNotice(
        buf,
        provider,
        "was already finishing this turn, so your message will send next.",
        "The provider was already finishing this turn, so your message will send next.",
    );
}

fn steerRestoredNotice(buf: []u8, provider: Provider, err: anyerror, image_count: usize) []const u8 {
    if (provider == .fx and image_count > 0) {
        return "FX steering accepts text only. The message was restored to the composer.";
    }
    if (provider == .codex and err != error.CodexActiveTurnNotSteerable) {
        return "Failed to send Codex steer. The message was restored to the composer.";
    }
    return providerNotice(
        buf,
        provider,
        "could not steer this turn. The message was restored to the composer.",
        "The provider could not steer this turn. The message was restored to the composer.",
    );
}

fn steerFollowupSentNotice(buf: []u8, provider: Provider) []const u8 {
    return providerNotice(buf, provider, "follow-up sent as a new turn.", "Follow-up sent as a new turn.");
}

pub fn issuePendingProviderSteer(
    self: anytype,
    project_index: usize,
    thread_index: usize,
    thread: *ChatThread,
) void {
    const provider = thread.provider;
    if (!providerSupportsSteer(provider)) return;
    if (threadUsesRemoteRuntime(thread)) {
        const remote_send_state = thread.send_state;
        remote_send_state.mutex.lock();
        if (nextProviderSteer(remote_send_state) != null) {
            deferSteersLocked(remote_send_state);
            remote_send_state.mutex.unlock();
            self.setSidebarNotice("Remote steer is not available yet. This will send as the next turn.");
            return;
        }
        remote_send_state.mutex.unlock();
        return;
    }

    var thread_id: ?[]u8 = null;
    var turn_id: ?[]u8 = null;
    var daemon_turn_id: ?[]u8 = null;
    var prompt: ?[]u8 = null;
    var followup_id: u64 = 0;
    var images: std.ArrayList(ChatImageAttachment) = .empty;
    defer {
        for (images.items) |*image| image.deinit(self.allocator);
        images.deinit(self.allocator);
    }

    const send_state = thread.send_state;
    if (!send_state.mutex.tryLock()) return;
    if (nextProviderSteer(send_state)) |followup| {
        followup_id = followup.id;
        const pending_thread_id: ?[]const u8 = if (thread.provider_thread_id) |existing|
            existing
        else if (send_state.provisional_provider_thread_id) |provisional|
            provisional
        else
            null;
        if (pending_thread_id) |resolved_thread_id| {
            const resolved_turn_id: ?[]const u8 = switch (provider) {
                .codex => send_state.active_turn_id,
                .claude, .pi, .fx, .antigravity => if (send_state.active_turn_id) |active| active else "",
                .opencode, .cursor, .grok, .muse, .custom_acp => null,
            };
            if (resolved_turn_id) |active_turn_id| {
                thread_id = self.allocator.dupe(u8, resolved_thread_id) catch null;
                turn_id = self.allocator.dupe(u8, active_turn_id) catch null;
                if (providerSupportsSteer(provider) and send_state.daemon_owned) {
                    if (send_state.daemon_turn_id) |daemon_id| {
                        daemon_turn_id = self.allocator.dupe(u8, daemon_id) catch null;
                    }
                }
                prompt = self.allocator.dupe(u8, followup.prompt) catch null;
                copyFollowupImages(
                    self.allocator,
                    &images,
                    followup.images.items,
                ) catch {};
                const daemon_identity_ready = !providerSupportsSteer(provider) or !send_state.daemon_owned or daemon_turn_id != null;
                const complete = thread_id != null and turn_id != null and prompt != null and daemon_identity_ready and
                    images.items.len == followup.images.items.len;
                if (!complete) {
                    if (thread_id) |owned_thread_id| {
                        self.allocator.free(owned_thread_id);
                        thread_id = null;
                    }
                    if (turn_id) |owned_turn_id| {
                        self.allocator.free(owned_turn_id);
                        turn_id = null;
                    }
                    if (prompt) |owned_prompt| {
                        self.allocator.free(owned_prompt);
                        prompt = null;
                    }
                    if (daemon_turn_id) |owned_daemon_turn_id| {
                        self.allocator.free(owned_daemon_turn_id);
                        daemon_turn_id = null;
                    }
                }
            }
        }
    }
    send_state.mutex.unlock();

    const owned_thread_id = thread_id orelse return;
    const owned_turn_id = turn_id orelse {
        self.allocator.free(owned_thread_id);
        return;
    };
    const owned_prompt = prompt orelse {
        self.allocator.free(owned_thread_id);
        self.allocator.free(owned_turn_id);
        return;
    };
    defer self.allocator.free(owned_thread_id);
    defer self.allocator.free(owned_turn_id);
    defer self.allocator.free(owned_prompt);
    defer if (daemon_turn_id) |owned_daemon_turn_id| self.allocator.free(owned_daemon_turn_id);

    // Daemon-owned turns steer through their owner. This keeps the GUI from
    // opening a second provider client for the same turn.
    const daemon_steer = providerSupportsSteer(provider) and daemon_turn_id != null;
    const steer_id = if (daemon_steer)
        std.fmt.allocPrint(self.allocator, "gui-steer:{s}:{d}", .{ daemon_turn_id.?, unixTimestampMs() }) catch null
    else
        null;
    defer if (steer_id) |value| self.allocator.free(value);
    var steer_failure: ?anyerror = null;
    const message_id = if (steer_id) |id| std.fmt.allocPrint(self.allocator, "turn:{s}:steer:{s}", .{ daemon_turn_id.?, id }) catch null else null;
    defer if (message_id) |value| self.allocator.free(value);
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) if (message_id) |value| waiting_messages.beginJoin(self, followup_id, daemon_turn_id.?, value);
    if (daemon_steer and steer_id != null) {
        self.steerDaemonChatTurn(daemon_turn_id.?, steer_id.?, owned_prompt, images.items, @tagName(thread.access_mode)) catch |err| {
            steer_failure = err;
        };
    } else if (daemon_steer) {
        steer_failure = error.OutOfMemory;
    } else if (self.providerExecutionTargetForProjectThread(project_index, thread, images.items.len)) |execution_target| {
        self.steerThreadViaHarness(execution_target, provider, owned_thread_id, owned_turn_id, owned_prompt, images.items) catch |err| {
            steer_failure = err;
        };
    } else {
        steer_failure = error.UnsupportedExecutionTarget;
    }
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "saveWaitingMessages")) self.chat_controller.waiting_messages.joining = null;
    if (steer_failure) |err| {
        log.warn("{s} steer failed: {s}", .{ @tagName(provider), @errorName(err) });
        const outcome = resolvePendingSteerFailure(self, project_index, thread, followup_id, err);
        saveWaitingMessages(self);
        switch (outcome) {
            .queued_next_turn => {
                self.markDirty();
                var notice_buf: [128]u8 = undefined;
                self.setSidebarNotice(steerQueuedNextTurnNotice(&notice_buf, provider));
                return;
            },
            .restored => self.markDirty(),
            .none => {
                self.markDirty();
                self.setSidebarNotice("The agent did not confirm this message. It waits above the composer; double-click it to send it again.");
                return;
            },
        }
        var notice_buf: [128]u8 = undefined;
        self.setSidebarNotice(steerRestoredNotice(&notice_buf, provider, err, images.items.len));
        return;
    }

    // The turn has it now, and the transcript shows it.
    if (takeFollowup(thread, followup_id)) |taken| {
        var accepted = taken;
        accepted.deinit(self.allocator);
        saveWaitingMessages(self);
    }
    send_state.mutex.lock();
    // Daemon-owned steering publishes the identified row through tail, which
    // also makes it durable. Harness-owned steering retains the existing local
    // projection path.
    if (!daemon_steer) {
        flushPendingAssistantTextLocked(send_state, std.heap.page_allocator);
        const owned_author = std.heap.page_allocator.dupe(u8, "Steering current turn") catch null;
        const owned_body = std.heap.page_allocator.dupe(u8, owned_prompt) catch null;
        if (owned_author) |author| {
            if (owned_body) |body| {
                var event: PendingTimelineEvent = .{
                    .role = .system,
                    .author = author,
                    .body = body,
                };
                copyFollowupImages(std.heap.page_allocator, &event.images, images.items) catch {
                    event.deinit(std.heap.page_allocator);
                    send_state.mutex.unlock();
                    self.setSidebarNotice(if (provider == .claude)
                        "Claude steer sent, but Verde could not display its attachments."
                    else
                        "Codex steer sent, but Verde could not display its attachments.");
                    return;
                };
                send_state.pending_events.append(std.heap.page_allocator, event) catch {
                    event.deinit(std.heap.page_allocator);
                };
            } else {
                std.heap.page_allocator.free(author);
            }
        }
    }
    send_state.mutex.unlock();
    if (project_index == self.project_controller.selected_index and thread_index == self.currentProject().selected_thread_index) {
        self.requestTranscriptScrollToBottom();
    }
    self.setSidebarNotice(if (provider == .claude)
        "Claude steer sent. Waiting for the current turn to update."
    else if (provider == .antigravity)
        "Antigravity steer sent. Waiting for the current turn to update."
    else
        "Codex steer sent. Waiting for the current turn to update.");
}

/// The oldest steer that has not been offered to the turn, if it takes one now.
/// Caller holds the send state's lock.
fn nextProviderSteer(send_state: *const SendState) ?*const PendingFollowup {
    if (send_state.status != .pending or send_state.stop_requested or send_state.pending_approval != null) return null;
    for (send_state.pending_followups.items) |*followup| {
        if (followup.kind == .steer and followup.state == .pending) return followup;
    }
    return null;
}

/// The message that starts when the turn ends. Caller holds the lock.
fn nextFollowupIndex(send_state: *const SendState) ?usize {
    for (send_state.pending_followups.items, 0..) |followup, index| {
        if (followup.state != .unconfirmed) return index;
    }
    return null;
}

test "daemon steer refusals that prove non-delivery are distinguished from uncertain failures" {
    const allocator = std.testing.allocator;
    try classifyDaemonSteerResponse(allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"status":"accepted"}}
    );
    // Claude idle while the turn closes: the bridge refuses the steer.
    try std.testing.expectError(error.SteerNotDelivered, classifyDaemonSteerResponse(allocator,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"invalid_state","message":"turn cannot accept steering now"}}
    ));
    try std.testing.expectError(error.SteerNotDelivered, classifyDaemonSteerResponse(allocator,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"not_found","message":"turn not found"}}
    ));
    // A lost acknowledgement may have reached Claude; never resend it.
    try std.testing.expectError(error.DaemonRequestFailed, classifyDaemonSteerResponse(allocator,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"invalid_state","message":"provider could not accept steering for this turn"}}
    ));
    try std.testing.expectError(error.DaemonRequestFailed, classifyDaemonSteerResponse(allocator,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"invalid_state","message":"steer delivery is unconfirmed"}}
    ));
}

test "providerSupportsSteer matches steer-capable harnesses" {
    try std.testing.expect(providerSupportsSteer(.codex));
    try std.testing.expect(providerSupportsSteer(.claude));
    try std.testing.expect(providerSupportsSteer(.pi));
    try std.testing.expect(providerSupportsSteer(.fx));
    try std.testing.expect(providerSupportsSteer(.antigravity));
    try std.testing.expect(!providerSupportsSteer(.opencode));
    try std.testing.expect(!providerSupportsSteer(.cursor));
    try std.testing.expect(!providerSupportsSteer(.grok));
    try std.testing.expect(!providerSupportsSteer(.muse));
    try std.testing.expect(!providerSupportsSteer(.custom_acp));
}

/// Stands in for the desktop around the waiting-message code: one chat whose
/// turn runs, and a `sendThreadPrompt` that records what reached the agent.
const WaitingMessageHarness = struct {
    allocator: std.mem.Allocator,
    chat_controller: State = .{},
    project_controller: struct {
        projects: std.ArrayList(Project) = .empty,
        archived_projects: std.ArrayList(Project) = .empty,
        selected_index: usize = 0,
    } = .{},
    storage: struct {
        pref_path: []const u8 = "",
        pub fn daemonProjectionEverSynced(_: @This()) bool {
            return true;
        }
    } = .{},
    lifecycle: struct { dirty: bool = false, dirty_spooled: bool = false, dirty_generation: u64 = 0 } = .{},
    /// What the file held after each save, for a crash at that moment.
    versions: std.ArrayList([]u8) = .empty,
    notices: std.ArrayList([]u8) = .empty,
    steered: anyerror!void = {},
    sent: std.ArrayList(Sent) = .empty,
    /// `real` prepares the request for a daemon that is not there.
    answer: enum { accept, refuse, fail, real } = .accept,

    const Sent = struct { prompt: []u8, image: ?[]u8, images: usize };

    fn init(allocator: std.mem.Allocator, provider: Provider) !WaitingMessageHarness {
        var self: WaitingMessageHarness = .{ .allocator = allocator };
        var project = try Project.init(allocator, "waiting", "Waiting", "/tmp/waiting", 0);
        self.project_controller.projects.append(allocator, project) catch |err| {
            project.deinit(allocator);
            return err;
        };
        const chat = self.thread();
        chat.provider = provider;
        chat.send_state.status = .pending;
        return self;
    }

    fn deinit(self: *WaitingMessageHarness) void {
        for (self.sent.items) |sent| {
            self.allocator.free(sent.prompt);
            if (sent.image) |path| self.allocator.free(path);
        }
        self.sent.deinit(self.allocator);
        for ([_]*std.ArrayList([]u8){ &self.versions, &self.notices }) |list| {
            for (list.items) |bytes| self.allocator.free(bytes);
            list.deinit(self.allocator);
        }
        self.chat_controller.deinit(self.allocator);
        for (self.project_controller.projects.items) |*project| project.deinit(self.allocator);
        self.project_controller.projects.deinit(self.allocator);
    }

    /// The app is gone without a word and starts again, with `saved_draft` as
    /// the last saved composer.
    fn crash(self: *WaitingMessageHarness, saved_draft: []const u8) !void {
        var next = try init(self.allocator, self.thread().provider);
        errdefer next.deinit();
        next.thread().send_state.status = .idle;
        const id = try self.allocator.dupeSentinel(u8, self.thread().local_thread_id, 0);
        self.allocator.free(next.thread().local_thread_id);
        next.thread().local_thread_id = id;
        next.thread().setDraft(saved_draft);
        next.storage = self.storage;
        try waiting_messages.read(&next);
        self.deinit();
        self.* = next;
    }

    /// The composer after the next start is `text`, whichever state of the file
    /// from `since` on the crash left behind.
    fn expectAfterAnyCrash(self: *WaitingMessageHarness, since: usize, saved_draft: []const u8, comptime answers: type, text: []const u8) !void {
        try std.testing.expect(since < self.versions.items.len);
        for (self.versions.items[since..]) |version| {
            var next = try init(self.allocator, self.thread().provider);
            defer next.deinit();
            next.storage = self.storage;
            try writeFileForTest(self.storage.pref_path, "waiting-messages.json", version);
            const id = try self.allocator.dupeSentinel(u8, self.thread().local_thread_id, 0);
            self.allocator.free(next.thread().local_thread_id);
            next.thread().local_thread_id = id;
            next.thread().send_state.status = .idle;
            next.thread().setDraft(saved_draft);
            try waiting_messages.read(&next);
            waiting_messages.place(&next, answers);
            try std.testing.expectEqualStrings(text, next.thread().currentDraft());
            try std.testing.expectEqual(@as(usize, 0), next.waiting().len);
        }
        // Placing wrote the file; put the newest state back.
        try writeFileForTest(self.storage.pref_path, "waiting-messages.json", self.versions.items[self.versions.items.len - 1]);
    }

    fn thread(self: *WaitingMessageHarness) *ChatThread {
        return &self.project_controller.projects.items[0].threads.items[0];
    }

    fn waiting(self: *WaitingMessageHarness) []PendingFollowup {
        return self.thread().send_state.pending_followups.items;
    }

    fn type_(self: *WaitingMessageHarness, text: []const u8, image: ?[]const u8) !void {
        self.thread().setDraft(text);
        if (image) |path| try self.thread().addDraftImage(self.allocator, path, "image/png", 4);
    }

    /// Types `text`, attaches `image` and presses Enter.
    fn enter(self: *WaitingMessageHarness, text: []const u8, image: ?[]const u8) !void {
        try self.type_(text, image);
        queueOrSteerDraftDuringSend(self);
        try std.testing.expectEqualStrings("", self.thread().currentDraft());
        try std.testing.expectEqual(@as(usize, 0), self.thread().draftImageCount());
    }

    fn endTurn(self: *WaitingMessageHarness, status: SendStatus) void {
        self.thread().send_state.status = .idle;
        self.thread().send_state.local_command = false;
        _ = settleFollowupsAfterTurn(self, 0, 0, self.thread(), status);
    }

    /// `prompt` is on its way to the daemon, as after Enter or a waiting
    /// message's start; `answerStart` delivers the daemon's word.
    fn beginStart(self: *WaitingMessageHarness, prompt: []const u8) !*AcceptanceDispatch {
        const page_alloc = std.heap.page_allocator;
        const chat = self.thread();
        const dispatch = try page_alloc.create(AcceptanceDispatch);
        dispatch.* = .{
            .arena = .init(page_alloc),
            .project_id = "waiting",
            .local_thread_id = "",
            .pref_path = "",
            .profile_id = chat_types.LOCAL_RUNTIME_PROFILE_ID,
            .repository_id = chat_types.PRIMARY_REPOSITORY_ID,
            .relative_cwd = null,
            .runtime_id = null,
            .turn_id = "gui:waiting:turn",
            .prompt = "",
            .message_id = "gui-msg:waiting:turn",
            .params = undefined,
            .snapshot = .{ .message_count = chat.messages.items.len, .committed = chat.committed, .last_activity_at = chat.last_activity_at, .title = null },
        };
        dispatch.prompt = try dispatch.arena.allocator().dupe(u8, prompt);
        dispatch.local_thread_id = try dispatch.arena.allocator().dupe(u8, chat.local_thread_id);
        chat.setDraft(prompt);
        try self.chat_controller.acceptance_dispatches.append(page_alloc, dispatch);
        waiting_messages.noteStarting(self, chat, dispatch);
        clearComposerForAcceptance(self, chat, dispatch, true);
        try self.appendRow(.user, prompt);
        chat.send_state.status = .pending;
        chat.send_state.daemon_owned = true;
        chat.send_state.acceptance_pending = true;
        chat.send_state.daemon_turn_id = try page_alloc.dupe(u8, "gui:waiting:turn");
        self.chat_controller.beginSend();
        return dispatch;
    }

    fn answerStart(self: *WaitingMessageHarness, dispatch: *AcceptanceDispatch, outcome: AcceptanceOutcome) !void {
        dispatch.outcome = outcome;
        dispatch.err = if (outcome == .rejected) error.DaemonRequestFailed else null;
        _ = self.chat_controller.acceptance_dispatches.pop();
        try std.testing.expect(settleAcceptanceDispatch(self, dispatch));
    }

    /// In how many places the person finds `text`.
    fn places(self: *WaitingMessageHarness, text: []const u8) usize {
        var count: usize = 0;
        for (self.sent.items) |sent| count += @intFromBool(std.mem.eql(u8, sent.prompt, text));
        for (self.waiting()) |followup| count += @intFromBool(std.mem.eql(u8, followup.prompt, text));
        for (self.thread().messages.items) |message| count += @intFromBool(message.role == .user and std.mem.eql(u8, message.body, text));
        return count + std.mem.count(u8, self.thread().currentDraft(), text);
    }

    fn expectSent(self: *WaitingMessageHarness, prompts: []const []const u8) !void {
        try std.testing.expectEqual(prompts.len, self.sent.items.len);
        for (prompts, self.sent.items) |prompt, sent| try std.testing.expectEqualStrings(prompt, sent.prompt);
    }

    fn expectDraft(self: *WaitingMessageHarness, text: []const u8, images: []const []const u8) !void {
        const chat = self.thread();
        try std.testing.expectEqualStrings(text, chat.currentDraft());
        try std.testing.expectEqual(images.len, chat.draftImageCount());
        for (images, 0..) |path, index| {
            const image = if (index == 0) chat.draft_image.? else chat.draft_extra_images.items[index - 1];
            try std.testing.expectEqualStrings(path, image.path);
        }
    }

    fn appendRow(self: *WaitingMessageHarness, role: provider_models.ChatRole, body: []const u8) !void {
        try self.thread().messages.append(self.allocator, .{
            .role = role,
            .author = try self.allocator.dupeSentinel(u8, "You", 0),
            .body = try self.allocator.dupeSentinel(u8, body, 0),
            .extra_images = try self.allocator.alloc(ChatImageAttachment, 0),
        });
    }

    pub fn currentThreadMutable(self: *WaitingMessageHarness) *ChatThread {
        return self.thread();
    }
    pub fn currentProject(self: *WaitingMessageHarness) *Project {
        return &self.project_controller.projects.items[0];
    }
    pub fn projectThreadIndexByLocalId(self: *WaitingMessageHarness, workspace_id: []const u8, local_thread_id: []const u8) ?ProjectThreadIndex {
        return projectThreadIndexByLocalIdForTest(self, workspace_id, local_thread_id);
    }
    pub fn storeDraftDuringSend(self: *WaitingMessageHarness, kind: FollowupKind) void {
        storeDraftDuringSendForTest(self, kind);
    }
    pub fn clearDraft(self: *WaitingMessageHarness) void {
        self.thread().clearDraft();
    }
    pub fn sendThreadPrompt(self: *WaitingMessageHarness, workspace_id: []const u8, local_thread_id: []const u8, prompt: []const u8, images: []const ChatImageAttachment) !bool {
        switch (self.answer) {
            .accept => {},
            .refuse => return false,
            .fail => return error.DaemonUnavailable,
            .real => return sendThreadPromptForTest(self, workspace_id, local_thread_id, prompt, images),
        }
        const copy = try self.allocator.dupe(u8, prompt);
        errdefer self.allocator.free(copy);
        const image = if (images.len > 0) try self.allocator.dupe(u8, images[0].path) else null;
        errdefer if (image) |path| self.allocator.free(path);
        try self.sent.append(self.allocator, .{ .prompt = copy, .image = image, .images = images.len });
        self.thread().send_state.status = .pending;
        return true;
    }
    pub fn preflightThreadPrompt(self: *WaitingMessageHarness, project_index: usize, chat: *const ChatThread, prompt: []const u8, images: []const ChatImageAttachment) !bool {
        return preflightThreadPromptForTest(self, project_index, chat, prompt, images);
    }
    pub fn dispatchDaemonAcceptance(
        self: *WaitingMessageHarness,
        project_index: usize,
        chat: *ChatThread,
        prompt: []const u8,
        execution_route: ChatExecutionRoute,
        snapshot: *InitialSendSnapshot,
        selected_target: bool,
    ) !void {
        return dispatchDaemonAcceptanceForTest(self, project_index, chat, prompt, execution_route, snapshot, selected_target);
    }
    pub fn ensureSessionDaemon(_: *WaitingMessageHarness) !void {}
    pub fn shownModelRef(_: *const WaitingMessageHarness, _: *const ChatThread) []const u8 {
        return "test-model";
    }
    pub fn cursorModelParamsJsonAlloc(_: *WaitingMessageHarness, _: std.mem.Allocator, _: *const ChatThread) !?[]u8 {
        return null;
    }
    pub fn appendMessageToThread(
        self: *WaitingMessageHarness,
        _: *ChatThread,
        role: provider_models.ChatRole,
        _: []const u8,
        body: []const u8,
        _: ?*const ChatImageAttachment,
        _: []const ChatImageAttachment,
    ) !void {
        try self.appendRow(role, body);
    }
    pub fn releaseMessage(self: *WaitingMessageHarness, message: ChatMessage) void {
        self.allocator.free(message.author);
        self.allocator.free(message.body);
        self.allocator.free(message.extra_images);
    }
    pub fn appendInitialSendFailure(_: *WaitingMessageHarness, _: *ChatThread, _: []const u8) void {}
    pub fn flushDirtyBlocking(_: *WaitingMessageHarness) void {}
    pub fn resetComposerInputWidget(_: *WaitingMessageHarness) void {}
    pub fn requestTranscriptScrollToBottom(_: *WaitingMessageHarness) void {}
    pub fn setSidebarNotice(self: *WaitingMessageHarness, text: []const u8) void {
        const copy = self.allocator.dupe(u8, text) catch return;
        self.notices.append(self.allocator, copy) catch self.allocator.free(copy);
    }
    pub fn markDirty(self: *WaitingMessageHarness) void {
        self.lifecycle.dirty = true;
    }
    pub fn saveWaitingMessages(self: *WaitingMessageHarness) void {
        if (self.storage.pref_path.len == 0) return;
        waiting_messages.save(self);
        const bytes = readFileForTest(self.storage.pref_path, "waiting-messages.json") catch return;
        self.versions.append(self.allocator, bytes) catch self.allocator.free(bytes);
    }
    pub fn applyDaemonChatEventLocked(self: *WaitingMessageHarness, send_state: *SendState, kind: []const u8, payload_json: []const u8) !void {
        return applyDaemonChatEventLockedForTest(self, send_state, kind, payload_json);
    }
    pub fn steerDaemonChatTurn(self: *WaitingMessageHarness, _: []const u8, _: []const u8, _: []const u8, _: []const ChatImageAttachment, _: []const u8) !void {
        return self.steered;
    }
    pub fn steerThreadViaHarness(_: *WaitingMessageHarness, _: ProviderExecutionTarget, _: Provider, _: []const u8, _: []const u8, _: []const u8, _: []const ChatImageAttachment) !void {
        unreachable;
    }
    pub fn providerExecutionTargetForProjectThread(_: *WaitingMessageHarness, _: usize, _: *const ChatThread, _: usize) ?ProviderExecutionTarget {
        return null;
    }
};

fn writeFileForTest(dir_path: []const u8, name: []const u8, bytes: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, dir_path, .{});
    defer dir.close(std.testing.io);
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
}

fn readFileForTest(dir_path: []const u8, name: []const u8) ![]u8 {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, dir_path, .{});
    defer dir.close(std.testing.io);
    return dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .unlimited);
}

const storeDraftDuringSendForTest = storeDraftDuringSend;
const projectThreadIndexByLocalIdForTest = projectThreadIndexByLocalId;
const sendThreadPromptForTest = sendThreadPrompt;
const applyDaemonChatEventLockedForTest = applyDaemonChatEventLocked;
const preflightThreadPromptForTest = preflightThreadPrompt;
const dispatchDaemonAcceptanceForTest = dispatchDaemonAcceptance;

/// Empties the list as the end of the process does, telling nobody.
pub fn forgetFollowupsForTest(allocator: std.mem.Allocator, thread: *ChatThread) void {
    const followups = &thread.send_state.pending_followups;
    for (followups.items) |*followup| followup.deinit(allocator);
    followups.clearRetainingCapacity();
}

fn expectBothWaitingMessagesRun(harness: *WaitingMessageHarness) !void {
    for (0..3) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{ "message A", "message B" });
    for ([_][]const u8{ "/tmp/a.png", "/tmp/b.png" }, harness.sent.items) |image, sent| {
        try std.testing.expectEqualStrings(image, sent.image orelse "");
        try std.testing.expectEqual(@as(usize, 1), sent.images);
    }
}

test "waiting messages: both run in order with their own picture" {
    for ([_]Provider{ .opencode, .cursor, .grok, .muse, .custom_acp }) |provider| {
        var harness = try WaitingMessageHarness.init(std.testing.allocator, provider);
        defer harness.deinit();
        try harness.enter("message A", "/tmp/a.png");
        try harness.enter("message B", "/tmp/b.png");
        try expectBothWaitingMessagesRun(&harness);
    }
}

test "waiting messages: Tab keeps both for an agent that can be steered" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .codex);
    defer harness.deinit();
    for ([_][]const u8{ "message A", "message B" }, [_][]const u8{ "/tmp/a.png", "/tmp/b.png" }) |text, image| {
        try harness.type_(text, image);
        queueDraftDuringSend(&harness);
    }
    try expectBothWaitingMessagesRun(&harness);
}

test "waiting messages: a second steer keeps the first that is not accepted yet" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .claude);
    defer harness.deinit();
    try harness.enter("message A", null);
    try harness.enter("message B", null);
    for (0..2) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{ "message A", "message B" });
}

test "waiting messages: one from the companion box keeps the one before it" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    try harness.enter("message A", "/tmp/a.png");
    try std.testing.expect(storeThreadFollowupPrompt(&harness, 0, 0, "from the companion box"));
    for (0..2) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{ "message A", "from the companion box" });
}

test "waiting messages: Stop starts only the next one" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .codex);
    defer harness.deinit();
    try harness.enter("message A", null);
    try harness.enter("message B", null);
    try std.testing.expect(abortThreadSend(&harness, harness.thread(), false));
    try std.testing.expect(harness.thread().send_state.stop_requested);
    harness.endTurn(.aborted);
    try harness.expectSent(&.{"message A"});
    try std.testing.expect(!harness.thread().send_state.stop_requested);
    try std.testing.expectEqual(@as(usize, 1), harness.places("message B"));
    try std.testing.expectEqual(@as(usize, 1), harness.waiting().len);
}

test "waiting messages: one sent during a workspace command starts when it ends" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .codex);
    defer harness.deinit();
    harness.thread().send_state.local_command = true;
    try harness.enter("message A", "/tmp/a.png");
    // A command takes no input, so nothing may offer the message to it.
    try std.testing.expect(nextProviderSteer(harness.thread().send_state) == null);
    harness.endTurn(.completed);
    try harness.expectSent(&.{"message A"});
}

test "waiting messages: one runs with the level the chat has when it starts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    harness.answer = .real;
    harness.thread().access_mode = .full_access;
    try harness.enter("message A", null);
    harness.thread().access_mode = .supervised;
    harness.endTurn(.completed);
    const starts = harness.chat_controller.acceptance_dispatches.items;
    try std.testing.expectEqual(@as(usize, 1), starts.len);
    try std.testing.expectEqualStrings("message A", starts[0].params.legacy_local.prompt);
    try std.testing.expectEqualStrings("supervised", starts[0].params.legacy_local.access_mode);
}

test "waiting messages: a failed turn puts them in the composer before the typed text" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    try harness.enter("message A", "/tmp/a.png");
    try harness.enter("message B", "/tmp/b.png");
    try harness.type_("half of C", "/tmp/c.png");
    harness.endTurn(.failed);
    try harness.expectSent(&.{});
    try harness.expectDraft("message A\n\nmessage B\n\nhalf of C", &.{ "/tmp/a.png", "/tmp/b.png", "/tmp/c.png" });
    try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
}

test "waiting messages: what the composer cannot hold stays waiting" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    const long: [chat_types.DRAFT_CAPACITY / 2]u8 = @splat('x');
    try harness.enter(&long, null);
    try harness.enter("y" ++ long[1..].*, "/tmp/b.png");
    try harness.enter("message C", null);
    harness.endTurn(.failed);
    try harness.expectDraft(&long, &.{});
    try std.testing.expectEqual(@as(usize, 2), harness.waiting().len);
    try std.testing.expectEqual(@as(u8, 'y'), harness.waiting()[0].prompt[0]);
    try std.testing.expectEqualStrings("/tmp/b.png", harness.waiting()[0].images.items[0].path);
    try std.testing.expectEqualStrings("message C", harness.waiting()[1].prompt);
}

test "waiting messages: a start that is refused or fails puts them in the composer" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    inline for (.{ .refuse, .fail }) |answer| {
        harness.thread().send_state.status = .pending;
        harness.thread().clearDraft();
        harness.thread().clearDraftImage(std.testing.allocator);
        try harness.enter("message A", "/tmp/a.png");
        try harness.enter("message B", null);
        harness.answer = answer;
        harness.endTurn(.completed);
        try harness.expectSent(&.{});
        try harness.expectDraft("message A\n\nmessage B", &.{"/tmp/a.png"});
        try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
    }
}

test "waiting messages: a start the daemon rejects keeps what was typed meanwhile" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    try harness.enter("message B", "/tmp/b.png");
    const start = try harness.beginStart("message A");
    try harness.type_("half of C", null);
    try harness.answerStart(start, .rejected);
    try harness.expectDraft("message A\n\nmessage B\n\nhalf of C", &.{"/tmp/b.png"});
    for ([_][]const u8{ "message A", "message B" }) |text| try std.testing.expectEqual(@as(usize, 1), harness.places(text));
}

test "waiting messages: a refused start comes back although the chat was archived meanwhile" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    try harness.enter("message B", null);
    const start = try harness.beginStart("message A");
    // Archived on another device; a refresh brought it here.
    const project = harness.currentProject();
    try project.archived_threads.append(std.testing.allocator, project.threads.orderedRemove(0));
    _ = try project.addThread(std.testing.allocator);
    try harness.answerStart(start, .rejected);
    const archived = &project.archived_threads.items[0];
    try std.testing.expectEqualStrings("message A\n\nmessage B", archived.currentDraft());
    try std.testing.expect(!archived.isSendPending() and !archived.hasWaitingMessages());
    try harness.expectDraft("", &.{});
}

test "waiting messages: a prompt from the socket never joins what the person typed" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    const start = try harness.beginStart("from a script");
    start.typed = false;
    try harness.type_("half of A", null);
    try harness.answerStart(start, .rejected);
    try harness.expectDraft("half of A", &.{});
}

test "waiting messages: one whose start is answered late is in one place only" {
    for ([_]AcceptanceOutcome{ .accepted, .ambiguous }) |outcome| {
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        try harness.enter("message B", null);
        const start = try harness.beginStart("message A");
        // Nothing else starts, and nothing comes back, before the answer.
        try std.testing.expectEqual(@as(usize, 1), harness.places("message A"));
        try harness.type_("half of C", null);
        try harness.answerStart(start, outcome);
        // It is in the transcript and nowhere else, even when nobody can say
        // whether it runs.
        for ([_][]const u8{ "message A", "message B", "half of C" }) |text| try std.testing.expectEqual(@as(usize, 1), harness.places(text));
        try std.testing.expect(std.mem.find(u8, harness.thread().currentDraft(), "message A") == null);
        try std.testing.expectEqual(@as(usize, if (outcome == .accepted) 1 else 0), harness.waiting().len);
    }
}

test "waiting messages: a steer that did not arrive becomes the next turn" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .claude);
    defer harness.deinit();
    try harness.enter("message A", "/tmp/a.png");
    try harness.enter("message B", null);
    const id = harness.waiting()[0].id;
    try std.testing.expectEqual(PendingSteerFailureOutcome.queued_next_turn, resolvePendingSteerFailure(&harness, 0, harness.thread(), id, error.SteerNotDelivered));
    // B must not reach the turn A could not join.
    try std.testing.expect(nextProviderSteer(harness.thread().send_state) == null);
    try harness.expectDraft("", &.{});
    for (0..2) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{ "message A", "message B" });
}

test "waiting messages: a steer nobody confirmed comes back before the typed text" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .claude);
    defer harness.deinit();
    try harness.enter("message A", "/tmp/a.png");
    try harness.enter("message B", null);
    // A waited behind an approval, so the person had time to type on.
    try harness.type_("half of C", null);
    const id = harness.waiting()[0].id;
    try std.testing.expectEqual(PendingSteerFailureOutcome.restored, resolvePendingSteerFailure(&harness, 0, harness.thread(), id, error.DaemonRequestFailed));
    try harness.expectDraft("message A\n\nhalf of C", &.{"/tmp/a.png"});
    harness.endTurn(.completed);
    try harness.expectSent(&.{"message B"});
}

test "waiting messages: an unconfirmed steer the composer cannot hold never starts by itself" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .claude);
    defer harness.deinit();
    try harness.enter("message A", null);
    try harness.enter("message B", null);
    const full: [chat_types.DRAFT_CAPACITY - 4]u8 = @splat('x');
    try harness.type_(&full, null);
    _ = resolvePendingSteerFailure(&harness, 0, harness.thread(), harness.waiting()[0].id, error.DaemonRequestFailed);
    for (0..2) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{"message B"});
    try std.testing.expectEqual(FollowupState.unconfirmed, harness.waiting()[0].state);
    try std.testing.expectEqualStrings("message A", harness.waiting()[0].prompt);
}

test "waiting messages: one can be taken out alone" {
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    for ([_][]const u8{ "message A", "message B", "message C" }) |text| try harness.enter(text, null);
    var taken = takeFollowup(harness.thread(), harness.waiting()[1].id).?;
    defer taken.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("message B", taken.prompt);
    for (0..3) |_| harness.endTurn(.completed);
    try harness.expectSent(&.{ "message A", "message C" });
}

test "waiting messages: a crash gives them back, and saved drafts are not doubled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path;
    try harness.enter("message A", "/tmp/a.png");
    try harness.enter("message B", null);
    const restored = "message A\n\nmessage B\n\nhalf of C";
    // Twice, because the refilled composer is not saved the first time either.
    for (0..2) |_| {
        try harness.crash("half of C");
        waiting_messages.place(&harness, NotAsked);
        try harness.expectSent(&.{});
        try harness.expectDraft(restored, &.{"/tmp/a.png"});
        try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
    }
    // Once the draft is saved the file has nothing to add.
    harness.lifecycle.dirty = false;
    waiting_messages.poll(&harness);
    try harness.crash("");
    waiting_messages.place(&harness, NotAsked);
    try harness.expectDraft("", &.{});
}

test "waiting messages: after a crash one that had started does not come back" {
    for ([_]waiting_messages.TurnFate{ .started, .not_started }) |fate| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        try harness.enter("message A", null);
        try harness.enter("message B", null);
        var first = takeFollowup(harness.thread(), harness.waiting()[0].id).?;
        first.deinit(std.testing.allocator);
        _ = try harness.beginStart("message A");
        try harness.crash("");
        // Until the daemon can say, it stays on disk.
        waiting_messages.place(&harness, Answers(.no_answer, .exists));
        try harness.expectDraft("message B", &.{});
        try harness.crash("message B");
        switch (fate) {
            .started => waiting_messages.place(&harness, Answers(.started, .exists)),
            else => waiting_messages.place(&harness, Answers(.not_started, .exists)),
        }
        try harness.expectDraft(if (fate == .started) "message B" else "message A\n\nmessage B", &.{});
        harness.lifecycle.dirty = false;
        waiting_messages.poll(&harness);
        try harness.crash("");
        waiting_messages.place(&harness, Answers(.not_started, .exists));
        try harness.expectDraft("", &.{});
    }
}

test "waiting messages: a transcript that has the message settles it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    try harness.enter("message A", null);
    var first = takeFollowup(harness.thread(), harness.waiting()[0].id).?;
    first.deinit(std.testing.allocator);
    _ = try harness.beginStart("message A");
    try harness.crash("");
    // A power cut took the running turn from the daemon's memory as well.
    try harness.appendRow(.user, "message A");
    harness.thread().messages.items[0].message_id = try std.testing.allocator.dupe(u8, "gui-msg:waiting:turn");
    waiting_messages.place(&harness, Answers(.not_started, .exists));
    try harness.expectDraft("", &.{});
}

test "waiting messages: an answered start leaves the file" {
    for ([_]AcceptanceOutcome{ .accepted, .rejected }) |outcome| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        try harness.enter("message A", null);
        var first = takeFollowup(harness.thread(), harness.waiting()[0].id).?;
        first.deinit(std.testing.allocator);
        try harness.answerStart(try harness.beginStart("message A"), outcome);
        try harness.crash("");
        waiting_messages.place(&harness, Answers(.not_started, .exists));
        try harness.expectDraft(if (outcome == .accepted) "" else "message A", &.{});
    }
}

test "waiting messages: a crash at a start leaves each text in one place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // The one that starts by itself takes the composer from what is typed there.
    {
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path;
        harness.answer = .real;
        try harness.enter("message A", null);
        try harness.enter("message B", null);
        try harness.type_("half of C", null);
        const since = harness.versions.items.len;
        harness.endTurn(.completed);
        try std.testing.expectEqual(@as(usize, 1), harness.chat_controller.acceptance_dispatches.items.len);
        try harness.expectDraft("half of C", &.{});
        try harness.expectAfterAnyCrash(since, "", Answers(.started, .exists), "message B\n\nhalf of C");
        try harness.expectAfterAnyCrash(since, "", Answers(.not_started, .exists), "message A\n\nmessage B\n\nhalf of C");
        try harness.expectAfterAnyCrash(since, "half of", Answers(.not_started, .exists), "message A\n\nmessage B\n\nhalf of C");
    }
    // One that came back is sent again with Enter before its draft was saved.
    {
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path;
        try harness.enter("message A", null);
        harness.endTurn(.failed);
        try harness.expectDraft("message A", &.{});
        const since = harness.versions.items.len;
        try std.testing.expect(try sendThreadDraft(&harness, 0, 0));
        try harness.expectAfterAnyCrash(since, "", Answers(.started, .exists), "");
        try harness.expectAfterAnyCrash(since, "", Answers(.not_started, .exists), "message A");
    }
}

test "waiting messages: a crash as one is queued leaves its text in one place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    try harness.enter("message A", null);
    harness.endTurn(.failed);
    harness.thread().send_state.status = .pending;
    const since = harness.versions.items.len;
    queueOrSteerDraftDuringSend(&harness);
    try std.testing.expectEqualStrings("message A", harness.waiting()[0].prompt);
    for (harness.versions.items[since..]) |version| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, version, "message A"));
    try harness.expectAfterAnyCrash(since, "", NotAsked, "message A");
}

test "waiting messages: after a crash one that may have joined the turn waits for its end" {
    for ([_]bool{ true, false }) |joined| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .claude);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        const saved = &harness.chat_controller.waiting_messages;
        const chat = harness.thread();
        chat.provider_thread_id = try std.testing.allocator.dupeSentinel(u8, "session", 0);
        chat.send_state.daemon_owned = true;
        chat.send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "gui:waiting:turn");
        try harness.enter("message A", null);
        const offered = harness.versions.items.len;
        issuePendingProviderSteer(&harness, 0, 0, chat);
        try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
        // The file as it was while the daemon had not answered yet.
        const parsed = try std.json.parseFromSlice([]waiting_messages.Record, std.testing.allocator, harness.versions.items[offered], .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.value.len);
        const message_id = parsed.value[0].message_id.?;
        try std.testing.expect(std.mem.startsWith(u8, message_id, "turn:gui:waiting:turn:steer:gui-steer:"));
        try writeFileForTest(harness.storage.pref_path, "waiting-messages.json", harness.versions.items[offered]);
        try harness.crash("");
        // The turn runs, but this window does not follow it yet.
        waiting_messages.place(&harness, Answers(.running, .exists));
        try std.testing.expectEqual(@as(usize, 1), saved.unplaced.items.len);
        try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
        if (joined) {
            harness.thread().send_state.status = .pending;
            const payload = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .message_id = message_id, .title = "Steering current turn", .body = "message A" }, .{});
            defer std.testing.allocator.free(payload);
            const tail = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .result = .{
                .status = "running",
                .events = [_]struct { seq: u64, kind: []const u8, payload_json: []const u8 }{.{ .seq = 1, .kind = "steer", .payload_json = payload }},
            } }, .{});
            defer std.testing.allocator.free(tail);
            try std.testing.expect(try applyDaemonChatTurnTail(&harness, harness.thread(), tail));
            harness.thread().send_state.status = .idle;
            waiting_messages.place(&harness, NotAsked);
            try std.testing.expectEqual(@as(usize, 0), saved.unplaced.items.len);
            try std.testing.expectEqual(@as(usize, 0), harness.waiting().len);
            try harness.expectDraft("", &.{});
            continue;
        }
        // It ended before the window could see the message, so nobody knows.
        waiting_messages.place(&harness, Answers(.started, .exists));
        for ([_]bool{ true, false }) |crashed| {
            try harness.expectDraft("", &.{});
            try std.testing.expectEqual(@as(usize, 1), harness.waiting().len);
            try std.testing.expectEqualStrings("message A", harness.waiting()[0].prompt);
            try std.testing.expectEqual(FollowupState.unconfirmed, harness.waiting()[0].state);
            // The next start still knows it, after a crash and after closing.
            if (!crashed) returnAllFollowupsForClose(&harness);
            try harness.crash("");
            waiting_messages.place(&harness, NotAsked);
        }
        try std.testing.expectEqual(FollowupState.unconfirmed, harness.waiting()[0].state);
        harness.thread().send_state.status = .pending;
        try harness.enter("message B", null);
        for (0..2) |_| harness.endTurn(.completed);
        try harness.expectSent(&.{"message B"});
        try std.testing.expectEqualStrings("message A", harness.waiting()[0].prompt);
    }
}

test "waiting messages: an unanswered start whose chat went away is kept" {
    inline for (.{ AcceptanceOutcome.rejected, AcceptanceOutcome.ambiguous }) |outcome| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        try harness.type_("", "/tmp/a.png");
        const start = try harness.beginStart("message A");
        const id = harness.thread().local_thread_id;
        harness.thread().local_thread_id = "another-chat";
        start.outcome = outcome;
        _ = harness.chat_controller.acceptance_dispatches.pop();
        _ = settleAcceptanceDispatch(&harness, start);
        waiting_messages.poll(&harness);
        const bytes = try readFileForTest(harness.storage.pref_path, "waiting-messages.json");
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "message A") != null);
        // The chat is there again.
        harness.thread().local_thread_id = id;
        waiting_messages.place(&harness, if (outcome == .rejected) NotAsked else Answers(.not_started, .exists));
        try harness.expectDraft("message A", &.{"/tmp/a.png"});
    }
}

test "waiting messages: a draft saved after the file is not doubled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    try harness.enter("message A", null);
    try harness.type_("half", null);
    harness.endTurn(.failed);
    // Typed on, saved, and gone before the file followed.
    const later = "message A\n\nhalf of C";
    const since = harness.versions.items.len - 1;
    try harness.expectAfterAnyCrash(since, later, NotAsked, later);
    // A draft that is neither earlier nor later keeps everything.
    try harness.expectAfterAnyCrash(since, "other", NotAsked, "message A\n\nhalf\n\nother");
}

test "waiting messages: a damaged file is moved aside and the person is told once" {
    for ([_][]const u8{ "[{\"kind\":\"waiting\",\"text\":\"half a mess", "{}", "" }) |damaged| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        try writeFileForTest(harness.storage.pref_path, "waiting-messages.json", damaged);
        try waiting_messages.read(&harness);
        for (0..2) |_| waiting_messages.poll(&harness);
        try std.testing.expectEqual(@as(usize, 1), harness.notices.items.len);
        try harness.enter("message A", null);
        const notice = harness.notices.items[0];
        const kept = notice[std.mem.findScalar(u8, notice, '/').?..];
        const bytes = try readFileForTest(harness.storage.pref_path, std.fs.path.basename(kept));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(damaged, bytes);
        try std.testing.expectEqualStrings(harness.storage.pref_path, std.fs.path.dirname(kept).?);
        // From here on the file is as good as new.
        try harness.crash("");
        waiting_messages.place(&harness, NotAsked);
        try harness.expectDraft("message A", &.{});
    }
}

test "waiting messages: of two windows only one uses the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var first = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer first.deinit();
    first.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var second = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer second.deinit();
    second.storage = first.storage;
    const id = try std.testing.allocator.dupeSentinel(u8, first.thread().local_thread_id, 0);
    std.testing.allocator.free(second.thread().local_thread_id);
    second.thread().local_thread_id = id;

    waiting_messages.load(&first);
    try first.enter("message A", null);
    const file = try readFileForTest(first.storage.pref_path, "waiting-messages.json");
    defer std.testing.allocator.free(file);
    // The second works as ever, but neither gets nor changes what is there.
    waiting_messages.load(&second);
    try second.enter("message B", null);
    waiting_messages.poll(&second);
    try second.expectDraft("", &.{});
    try std.testing.expectEqual(@as(usize, 1), second.waiting().len);
    try std.testing.expectEqual(first.notices.items.len, second.notices.items.len);
    // Nor does it after another error than the lock being held.
    try tmp.dir.deleteFile(std.testing.io, "waiting-messages.lock");
    try tmp.dir.createDir(std.testing.io, "waiting-messages.lock", .default_dir);
    second.chat_controller.waiting_messages.next_lock_ms = 0;
    waiting_messages.poll(&second);
    try second.expectDraft("", &.{});
    try tmp.dir.deleteDir(std.testing.io, "waiting-messages.lock");
    const untouched = try readFileForTest(first.storage.pref_path, "waiting-messages.json");
    defer std.testing.allocator.free(untouched);
    try std.testing.expectEqualStrings(file, untouched);

    // With the first gone, the second has the file and what was left in it.
    first.chat_controller.waiting_messages.deinit(std.testing.allocator);
    second.chat_controller.waiting_messages.next_lock_ms = 0;
    waiting_messages.poll(&second);
    try second.expectDraft("message A", &.{});
    const both = try readFileForTest(first.storage.pref_path, "waiting-messages.json");
    defer std.testing.allocator.free(both);
    for ([_][]const u8{ "message A", "message B" }) |text| try std.testing.expect(std.mem.find(u8, both, text) != null);
}

test "waiting messages: a window without the file gives back what it kept" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var first = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer first.deinit();
    first.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var second = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer second.deinit();
    second.storage = first.storage;
    waiting_messages.load(&first);
    waiting_messages.load(&second);
    try second.enter("message A", null);
    // Another device closes the chat; the refresh takes it out of the window.
    const Nothing = struct {
        const Projects = @TypeOf(second.project_controller.projects);
        projects: Projects = .empty,
        archived_projects: Projects = .empty,
    };
    try waiting_messages.keepFromReplacedChats(&second, &Nothing{});
    const id = second.thread().local_thread_id;
    second.thread().local_thread_id = "another-chat";
    for (0..2) |_| waiting_messages.poll(&second);
    try std.testing.expect(second.chat_controller.waiting_messages.elsewhere);
    try std.testing.expectEqual(@as(usize, 1), second.chat_controller.waiting_messages.unplaced.items.len);
    // Open again: due a little later, while the lock is still taken.
    second.thread().local_thread_id = id;
    second.chat_controller.waiting_messages.next_try_ms = 0;
    second.chat_controller.waiting_messages.next_lock_ms = 0;
    waiting_messages.poll(&second);
    try std.testing.expect(second.chat_controller.waiting_messages.elsewhere);
    try second.expectDraft("message A", &.{});
}

test "waiting messages: the last words before a chat is closed elsewhere are kept" {
    inline for (.{ .gone_from_window, .put_away, .saved_before }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        harness.thread().send_state.status = .idle;
        harness.thread().setDraft("saved. last words");
        harness.thread().draft_mutation_generation = 7;
        if (step == .saved_before) harness.thread().draft_mutation_ack_revision = 3;
        const controller = &harness.project_controller;
        const Next = struct { projects: @TypeOf(controller.projects) = .empty, archived_projects: @TypeOf(controller.projects) = .empty };
        const next: Next = .{ .archived_projects = if (step == .put_away) controller.projects else .empty };
        try waiting_messages.keepFromReplacedChats(&harness, &next);
        const unplaced = &harness.chat_controller.waiting_messages.unplaced;
        if (step == .saved_before) {
            try std.testing.expectEqual(@as(usize, 0), unplaced.items.len);
            continue;
        }

        // The daemon has only the saved part, whatever this window still shows.
        const project = harness.currentProject();
        std.mem.swap(@TypeOf(project.threads), &project.threads, &project.archived_threads);
        harness.lifecycle.dirty = false;
        for (0..2) |_| {
            harness.chat_controller.waiting_messages.next_try_ms = std.math.maxInt(i64);
            waiting_messages.poll(&harness);
            // A chat that is closed already is not kept again.
            try waiting_messages.keepFromReplacedChats(&harness, &Next{});
        }
        try std.testing.expectEqual(@as(usize, 1), unplaced.items.len);
        std.mem.swap(@TypeOf(project.threads), &project.threads, &project.archived_threads);
        harness.thread().setDraft("");
        try harness.crash("saved. ");
        waiting_messages.place(&harness, NotAsked);
        try harness.expectDraft("saved. last words", &.{});
    }
}

test "waiting messages: a folder that cannot lock has them saved anyway" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // Nobody holds this lock, and nobody can take it.
    try tmp.dir.createDir(std.testing.io, "waiting-messages.lock", .default_dir);
    waiting_messages.load(&harness);
    try harness.enter("message A", null);
    const bytes = try readFileForTest(harness.storage.pref_path, "waiting-messages.json");
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "message A") != null);
}

test "waiting messages: an archived chat's composer is kept only until its draft is saved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    try harness.enter("message A", null);
    harness.endTurn(.failed);
    try harness.expectDraft("message A", &.{});
    const project = harness.currentProject();
    waiting_messages.keepFromArchivedChat(&harness, project, harness.thread());
    // Archived, this is the only copy of the chat here.
    std.mem.swap(@TypeOf(project.threads), &project.threads, &project.archived_threads);
    for ([_]bool{ true, false }) |dirty| {
        harness.lifecycle.dirty = dirty;
        waiting_messages.poll(&harness);
        try std.testing.expectEqual(@as(usize, @intFromBool(dirty)), harness.chat_controller.waiting_messages.unplaced.items.len);
    }
    std.mem.swap(@TypeOf(project.threads), &project.threads, &project.archived_threads);
    // Another device has sent it since.
    harness.thread().setDraft("");
    waiting_messages.poll(&harness);
    try harness.expectDraft("", &.{});
    try std.testing.expectError(error.FileNotFound, readFileForTest(harness.storage.pref_path, "waiting-messages.json"));
}

test "waiting messages: an entry of a later version stays as it is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const later = "{\"kind\":\"later\",\"text\":\"message B\",\"n\":12345678901234567890123,\"none\":null}";
    const file = try std.fmt.allocPrint(std.testing.allocator, "[{s},{{\"kind\":\"waiting\",\"workspace_id\":\"waiting\",\"local_thread_id\":\"{s}\",\"text\":\"message A\"}}]", .{ later, harness.thread().local_thread_id });
    defer std.testing.allocator.free(file);
    try writeFileForTest(harness.storage.pref_path, "waiting-messages.json", file);
    for (0..2) |_| {
        try harness.crash("");
        waiting_messages.place(&harness, NotAsked);
        try harness.expectDraft("message A", &.{});
    }
    harness.lifecycle.dirty = false;
    waiting_messages.poll(&harness);
    const bytes = try readFileForTest(harness.storage.pref_path, "waiting-messages.json");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("[" ++ later ++ "]", bytes);
}

test "waiting messages: a long list is read whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(std.testing.allocator);
    try file.appendSlice(std.testing.allocator, "[{\"kind\":\"later\",\"text\":\"");
    try file.appendNTimes(std.testing.allocator, 'x', 65 * 1024 * 1024);
    try file.print(std.testing.allocator, "\"}},{{\"kind\":\"waiting\",\"workspace_id\":\"waiting\",\"local_thread_id\":\"{s}\",\"text\":\"message A\"}}]", .{harness.thread().local_thread_id});
    try writeFileForTest(harness.storage.pref_path, "waiting-messages.json", file.items);
    try waiting_messages.read(&harness);
    waiting_messages.place(&harness, NotAsked);
    try harness.expectDraft("message A", &.{});
    try std.testing.expectEqual(@as(?[]u8, null), harness.chat_controller.waiting_messages.damaged_path);
}

test "waiting messages: an entry goes only when its chat is surely gone" {
    inline for (.{ .exists, .gone, .unknown, .no_answer }) |fate| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
        defer harness.deinit();
        harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        for ([_][]const u8{ "message A", "message B" }) |text| try harness.enter(text, null);
        try harness.crash("");
        const id = harness.thread().local_thread_id;
        harness.thread().local_thread_id = "another-chat";
        waiting_messages.place(&harness, Answers(.not_started, fate));
        // It is there again, for example reopened.
        harness.thread().local_thread_id = id;
        try harness.expectDraft("", &.{});
        try std.testing.expectEqual(@as(usize, if (fate == .gone) 0 else 2), harness.chat_controller.waiting_messages.unplaced.items.len);
        if (fate == .gone) {
            try std.testing.expectError(error.FileNotFound, readFileForTest(harness.storage.pref_path, "waiting-messages.json"));
        } else {
            waiting_messages.place(&harness, NotAsked);
            try harness.expectDraft("message A\n\nmessage B", &.{});
        }
    }
}

test "waiting messages: a chat that moved to another workspace gets them there" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    try harness.enter("message A", null);
    try harness.crash("");
    const project = harness.currentProject();
    std.testing.allocator.free(project.id);
    project.id = try std.testing.allocator.dupeSentinel(u8, "another", 0);
    waiting_messages.place(&harness, NotAsked);
    try harness.expectDraft("message A", &.{});
}

test "waiting messages: a daemon that does not answer is asked once at a time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var harness = try WaitingMessageHarness.init(std.testing.allocator, .opencode);
    defer harness.deinit();
    harness.storage.pref_path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const Silent = struct {
        var asked: usize = 0;
        pub fn turnFate(_: anytype, _: []const u8) waiting_messages.TurnFate {
            asked += 1;
            return .no_answer;
        }
        pub fn chatFate(_: anytype, _: []const u8, _: []const u8) waiting_messages.ChatFate {
            asked += 1;
            return .no_answer;
        }
    };
    const record = "{{\"kind\":\"starting\",\"workspace_id\":\"waiting\",\"local_thread_id\":\"{s}\",\"text\":\"message\",\"turn_id\":\"turn\"}}";
    const file = try std.fmt.allocPrint(std.testing.allocator, "[" ++ record ++ "," ++ record ++ "," ++ record ++ "]", .{ harness.thread().local_thread_id, harness.thread().local_thread_id, "elsewhere" });
    defer std.testing.allocator.free(file);
    try writeFileForTest(harness.storage.pref_path, "waiting-messages.json", file);
    try waiting_messages.read(&harness);
    waiting_messages.place(&harness, Silent);
    try std.testing.expectEqual(@as(usize, 1), Silent.asked);
    try std.testing.expectEqual(@as(usize, 3), harness.chat_controller.waiting_messages.unplaced.items.len);
}

/// Stands in for the daemon after a restart.
fn Answers(comptime turn: waiting_messages.TurnFate, comptime chat: waiting_messages.ChatFate) type {
    return struct {
        pub fn turnFate(_: anytype, _: []const u8) waiting_messages.TurnFate {
            return turn;
        }
        pub fn chatFate(_: anytype, _: []const u8, _: []const u8) waiting_messages.ChatFate {
            return chat;
        }
    };
}

const NotAsked = struct {
    pub fn turnFate(_: anytype, _: []const u8) waiting_messages.TurnFate {
        unreachable;
    }
    pub fn chatFate(_: anytype, _: []const u8, _: []const u8) waiting_messages.ChatFate {
        unreachable;
    }
};

/// What waits once a turn or a workspace command is over: the next message
/// starts, or after a failure all go back to the person. True when one started.
fn settleFollowupsAfterTurn(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread, status: SendStatus) bool {
    switch (status) {
        .completed, .aborted => return dispatchPendingFollowup(self, project_index, thread_index, thread),
        .failed => returnFollowupsAfterFailure(self, project_index, thread),
        else => {},
    }
    return false;
}

/// Starts the oldest waiting message as a turn of its own; the others wait
/// for that turn. True when it started.
fn dispatchPendingFollowup(self: anytype, project_index: usize, thread_index: usize, thread: *ChatThread) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    send_state.stop_requested = false;
    send_state.stop_signal_sent = false;
    const index = nextFollowupIndex(send_state) orelse {
        send_state.mutex.unlock();
        return false;
    };
    deferSteersLocked(send_state);
    var followup = send_state.pending_followups.orderedRemove(index);
    send_state.mutex.unlock();

    const sent = self.sendThreadPrompt(
        self.project_controller.projects.items[project_index].id,
        thread.local_thread_id,
        followup.prompt,
        followup.images.items,
    ) catch |err| refused: {
        log.warn("failed to start a waiting message: {s}", .{@errorName(err)});
        break :refused false;
    };
    if (!sent) {
        send_state.mutex.lock();
        // Taking it out left room for it.
        send_state.pending_followups.insertAssumeCapacity(index, followup);
        noteFollowupsChangedLocked(send_state);
        send_state.mutex.unlock();
        if (returnFollowupsToComposer(self, project_index, thread))
            self.setSidebarNotice("The waiting message could not be sent. It is back in the composer.");
        saveWaitingMessages(self);
        return false;
    }
    defer followup.deinit(self.allocator);
    if (project_index == self.project_controller.selected_index and thread_index == self.currentProject().selected_thread_index) {
        self.requestTranscriptScrollToBottom();
    }
    var notice_buf: [128]u8 = undefined;
    self.setSidebarNotice(switch (followup.kind) {
        .queue => "Queued message sent.",
        .steer => steerFollowupSentNotice(&notice_buf, thread.provider),
    });
    return true;
}

test "steer and follow-up notices name each steerable provider" {
    var buf: [128]u8 = undefined;
    const cases = [_]struct { provider: Provider, label: []const u8 }{
        .{ .provider = .codex, .label = "Codex" },
        .{ .provider = .claude, .label = "Claude" },
        .{ .provider = .pi, .label = "Pi" },
        .{ .provider = .fx, .label = "FX" },
        .{ .provider = .antigravity, .label = "Antigravity" },
    };
    for (cases) |case| {
        try std.testing.expect(providerSupportsSteer(case.provider));
        const queued = steerQueuedNextTurnNotice(&buf, case.provider);
        try std.testing.expect(std.mem.startsWith(u8, queued, case.label));
        const sent = steerFollowupSentNotice(&buf, case.provider);
        try std.testing.expect(std.mem.startsWith(u8, sent, case.label));
        const restored = steerRestoredNotice(&buf, case.provider, error.CodexActiveTurnNotSteerable, 0);
        try std.testing.expect(std.mem.startsWith(u8, restored, case.label));
    }
    try std.testing.expectEqualStrings(
        "FX steering accepts text only. The message was restored to the composer.",
        steerRestoredNotice(&buf, .fx, error.UnsupportedExecutionTarget, 1),
    );
    try std.testing.expectEqualStrings(
        "Pi could not steer this turn. The message was restored to the composer.",
        steerRestoredNotice(&buf, .pi, error.UnsupportedExecutionTarget, 0),
    );
    try std.testing.expectEqualStrings(
        "Failed to send Codex steer. The message was restored to the composer.",
        steerRestoredNotice(&buf, .codex, error.UnsupportedExecutionTarget, 0),
    );
}

/// The turn failed, so nothing starts by itself; the person has the text back.
fn returnFollowupsAfterFailure(self: anytype, project_index: usize, thread: *ChatThread) void {
    {
        const send_state = thread.send_state;
        send_state.mutex.lock();
        defer send_state.mutex.unlock();
        send_state.stop_requested = false;
        send_state.stop_signal_sent = false;
        deferSteersLocked(send_state);
    }
    _ = returnFollowupsToComposer(self, project_index, thread);
}

pub fn finishPickerThread(self: anytype) void {
    self.picker_state.mutex.lock();
    const maybe_worker = self.picker_state.worker;
    self.picker_state.worker = null;
    self.picker_state.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
}

pub fn finishSlashCommandThread(self: anytype) void {
    self.slash_command_state.mutex.lock();
    const maybe_worker = self.slash_command_state.worker;
    self.slash_command_state.worker = null;
    self.slash_command_state.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }

    self.slash_command_state.mutex.lock();
    const maybe_result = self.slash_command_state.result;
    const maybe_error = self.slash_command_state.error_message;
    const maybe_display_name = self.slash_command_state.display_name;
    self.slash_command_state.result = null;
    self.slash_command_state.error_message = null;
    self.slash_command_state.display_name = null;
    self.slash_command_state.started_at_ms = 0;
    self.slash_command_state.status = .idle;
    self.slash_command_state.mutex.unlock();

    if (maybe_result) |result| {
        result.deinit(std.heap.page_allocator);
    }
    if (maybe_error) |message| {
        std.heap.page_allocator.free(message);
    }
    if (maybe_display_name) |name| {
        std.heap.page_allocator.free(name);
    }
}

pub fn finishOpencodeModelCacheThread(self: anytype) void {
    self.provider_controller.opencode_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.opencode_model_cache.worker;
    self.provider_controller.opencode_model_cache.worker = null;
    const maybe_models = self.provider_controller.opencode_model_cache.models;
    self.provider_controller.opencode_model_cache.models = null;
    self.provider_controller.opencode_model_cache.status = .idle;
    self.provider_controller.opencode_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishClaudeModelCacheThread(self: anytype) void {
    self.provider_controller.claude_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.claude_model_cache.worker;
    self.provider_controller.claude_model_cache.worker = null;
    const maybe_models = self.provider_controller.claude_model_cache.models;
    self.provider_controller.claude_model_cache.models = null;
    self.provider_controller.claude_model_cache.status = .idle;
    self.provider_controller.claude_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishPiModelCacheThread(self: anytype) void {
    self.provider_controller.pi_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.pi_model_cache.worker;
    self.provider_controller.pi_model_cache.worker = null;
    const maybe_models = self.provider_controller.pi_model_cache.models;
    self.provider_controller.pi_model_cache.models = null;
    self.provider_controller.pi_model_cache.status = .idle;
    self.provider_controller.pi_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishFxModelCacheThread(self: anytype) void {
    self.provider_controller.fx_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.fx_model_cache.worker;
    self.provider_controller.fx_model_cache.worker = null;
    const maybe_models = self.provider_controller.fx_model_cache.models;
    self.provider_controller.fx_model_cache.models = null;
    self.provider_controller.fx_model_cache.status = .idle;
    self.provider_controller.fx_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishAntigravityModelCacheThread(self: anytype) void {
    self.provider_controller.antigravity_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.antigravity_model_cache.worker;
    self.provider_controller.antigravity_model_cache.worker = null;
    const maybe_models = self.provider_controller.antigravity_model_cache.models;
    self.provider_controller.antigravity_model_cache.models = null;
    self.provider_controller.antigravity_model_cache.status = .idle;
    self.provider_controller.antigravity_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishGrokModelCacheThread(self: anytype) void {
    self.provider_controller.grok_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.grok_model_cache.worker;
    self.provider_controller.grok_model_cache.worker = null;
    const maybe_models = self.provider_controller.grok_model_cache.models;
    self.provider_controller.grok_model_cache.models = null;
    self.provider_controller.grok_model_cache.status = .idle;
    self.provider_controller.grok_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishMuseModelCacheThread(self: anytype) void {
    self.provider_controller.muse_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.muse_model_cache.worker;
    self.provider_controller.muse_model_cache.worker = null;
    const maybe_models = self.provider_controller.muse_model_cache.models;
    self.provider_controller.muse_model_cache.models = null;
    self.provider_controller.muse_model_cache.status = .idle;
    self.provider_controller.muse_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishCodexModelCacheThread(self: anytype) void {
    self.provider_controller.codex_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.codex_model_cache.worker;
    self.provider_controller.codex_model_cache.worker = null;
    const maybe_models = self.provider_controller.codex_model_cache.models;
    self.provider_controller.codex_model_cache.models = null;
    self.provider_controller.codex_model_cache.status = .idle;
    self.provider_controller.codex_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishCursorModelCacheThread(self: anytype) void {
    self.provider_controller.cursor_model_cache.mutex.lock();
    const maybe_worker = self.provider_controller.cursor_model_cache.worker;
    self.provider_controller.cursor_model_cache.worker = null;
    const maybe_models = self.provider_controller.cursor_model_cache.models;
    self.provider_controller.cursor_model_cache.models = null;
    self.provider_controller.cursor_model_cache.status = .idle;
    self.provider_controller.cursor_model_cache.mutex.unlock();

    if (maybe_worker) |worker| {
        worker.join();
    }
    if (maybe_models) |models| {
        provider_types.freeModelInfos(std.heap.page_allocator, models);
    }
}

pub fn finishProviderReadinessThread(self: anytype) void {
    self.provider_controller.readiness.shutdown_requested.store(true, .release);
    self.provider_controller.readiness.mutex.lock();
    const maybe_worker = self.provider_controller.readiness.worker;
    self.provider_controller.readiness.worker = null;
    self.provider_controller.readiness.mutex.unlock();

    if (maybe_worker) |worker| worker.join();
}

pub fn finishAllSendThreads(self: anytype) void {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            thread.finishSendThread();
        }
        for (project.archived_threads.items) |*thread| {
            thread.finishSendThread();
        }
    }
    for (self.project_controller.archived_projects.items) |*project| {
        for (project.threads.items) |*thread| {
            thread.finishSendThread();
        }
        for (project.archived_threads.items) |*thread| {
            thread.finishSendThread();
        }
    }
}

pub fn finishAllTitleGenerationThreads(self: anytype) void {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| thread.finishTitleGenerationThread();
        for (project.archived_threads.items) |*thread| thread.finishTitleGenerationThread();
    }
    for (self.project_controller.archived_projects.items) |*project| {
        for (project.threads.items) |*thread| thread.finishTitleGenerationThread();
        for (project.archived_threads.items) |*thread| thread.finishTitleGenerationThread();
    }
}

pub fn prepareThreadSendForShutdown(self: anytype, project_path: []const u8, thread: *ChatThread) void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    if (send_state.status != .pending) {
        send_state.mutex.unlock();
        return;
    }
    if (send_state.daemon_owned) {
        const stop_requested = send_state.stop_requested;
        if (stop_requested) {
            runtime_log.diagnostic("shutdown forwarding daemon-owned send stop provider={s} thread_title_len={d}", .{ @tagName(thread.provider), thread.title.len });
        } else {
            runtime_log.diagnostic("shutdown leaving daemon-owned send running provider={s} thread_title_len={d}", .{ @tagName(thread.provider), thread.title.len });
        }
        send_state.mutex.unlock();
        if (stop_requested) self.issuePendingThreadStop(null, project_path, thread);
        return;
    }
    send_state.stop_requested = true;
    send_state.stop_signal_sent = false;
    send_state.approval_decision = .deny;
    send_state.condition.broadcast();
    runtime_log.diagnostic("shutdown requested send stop provider={s} thread_title_len={d}", .{ @tagName(thread.provider), thread.title.len });
    send_state.mutex.unlock();

    self.issuePendingThreadStop(null, project_path, thread);
}

pub fn hasPendingStream(self: anytype) bool {
    if (self.project_controller.projects.items.len == 0) return false;
    return self.currentThread().isSendPendingForUi();
}

pub fn hasAnyPendingSends(self: anytype) bool {
    if (self.chat_controller.hasPending()) return true;
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            if (thread.isSendPendingForUi()) return true;
        }
        for (project.archived_threads.items) |*thread| {
            if (thread.isSendPendingForUi()) return true;
        }
    }
    for (self.project_controller.archived_projects.items) |*project| {
        for (project.threads.items) |*thread| {
            if (thread.isSendPendingForUi()) return true;
        }
        for (project.archived_threads.items) |*thread| {
            if (thread.isSendPendingForUi()) return true;
        }
    }
    return false;
}

pub fn pendingSendCount(self: anytype) usize {
    return self.chat_controller.pending_send_count;
}

pub fn isPickerPending(self: anytype) bool {
    self.picker_state.mutex.lock();
    defer self.picker_state.mutex.unlock();
    return self.picker_state.status == .pending;
}

pub fn pendingApprovalSnapshot(self: anytype) !?PendingApproval {
    if (self.project_controller.projects.items.len == 0) return null;
    const send_state = self.currentThread().send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();

    if (send_state.status != .pending) return null;
    const approval = send_state.pending_approval orelse return null;
    return try approval.clone(self.allocator);
}

/// Render-thread view of the pending approval, cached like
/// `pendingFollowupCards`. Approval content changes always bump the
/// send-state ui_revision (daemon tail apply, local worker), so identity +
/// revision + presence fully key the copy.
pub fn pendingApprovalSnapshotCached(self: anytype) ?*const PendingApproval {
    if (self.project_controller.projects.items.len == 0) return null;
    const send_state = self.currentThread().send_state;
    const cache = &self.pending_ui_snapshot_cache;
    const identity: usize = @intFromPtr(send_state);
    send_state.mutex.lock();
    defer send_state.mutex.unlock();

    const revision = send_state.ui_revision;
    const present = send_state.status == .pending and send_state.pending_approval != null;
    const fresh = cache.approval_valid and
        cache.approval_send_state == identity and
        cache.approval_revision == revision and
        (cache.approval != null) == present;
    if (!fresh) {
        if (cache.approval) |existing| existing.deinit(self.allocator);
        cache.approval = null;
        cache.approval_valid = false;
        if (present) cache.approval = send_state.pending_approval.?.clone(self.allocator) catch return null;
        cache.approval_key = approvalKeyLocked(self.currentThread());
        cache.approval_send_state = identity;
        cache.approval_revision = revision;
        cache.approval_valid = true;
    }
    return if (cache.approval) |*value| value else null;
}

/// Answers the request with these ids, and only while it waits in that chat.
pub fn answerApprovalById(self: anytype, workspace_id: []const u8, local_thread_id: []const u8, turn_id: []const u8, call_id: []const u8, decision: provider_types.ApprovalDecision) chat_types.ApprovalAnswer {
    const thread = self.threadByLocalId(workspace_id, local_thread_id) orelse return .gone;
    const send_state = thread.send_state;
    send_state.mutex.lock();
    const waiting = if (send_state.pending_approval) |approval|
        std.mem.eql(u8, approval.call_id, call_id) and std.mem.eql(u8, send_state.daemon_turn_id orelse "", turn_id)
    else
        false;
    const key = if (waiting) approvalKeyLocked(thread) else null;
    send_state.mutex.unlock();
    return answerApproval(self, thread, decision, key orelse return .gone);
}

fn liveProjectIndexForThread(self: anytype, target: *const ChatThread) ?usize {
    if (comptime @hasField(std.meta.Child(@TypeOf(self)), "project_controller")) {
        for (self.project_controller.projects.items, 0..) |*project, project_index| {
            for (project.threads.items) |*thread| {
                if (thread == target) return project_index;
            }
        }
        return null;
    } else {
        return null;
    }
}

/// Binds a button to the exact request the user reviewed. An approval can be
/// replaced while the pointer or keyboard is still down.
pub fn approvalKeyLocked(thread: *const ChatThread) ?u64 {
    const send = thread.send_state;
    const approval = send.pending_approval orelse return null;
    if (send.status != .pending or send.approval_decision != null) return null;
    var hash = std.hash.Wyhash.init(@bitCast(send.started_at_ms));
    hash.update(thread.local_thread_id);
    hash.update(send.daemon_turn_id orelse "");
    hash.update(approval.call_id);
    hash.update(approval.title);
    hash.update(approval.body);
    return hash.final();
}

/// Allows covered Claude actions for the rest of this turn, bound to `expected`.
pub fn allowRestApproval(self: anytype, thread: *ChatThread, expected: u64) chat_types.ApprovalAnswer {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    if (approvalKeyLocked(thread) != expected) {
        send_state.mutex.unlock();
        return .gone;
    }
    if (!send_state.daemon_owned or threadUsesRemoteRuntime(thread)) {
        send_state.mutex.unlock();
        return .gone;
    }
    const rest_offer = if (send_state.pending_approval) |approval|
        if (approval.request) |req| req.restOffer() else null
    else
        null;
    const offer_str = if (rest_offer) |r| r.offer else {
        send_state.mutex.unlock();
        return .gone;
    };
    const turn_id = if (send_state.daemon_turn_id) |tid| self.allocator.dupe(u8, tid) catch null else null;
    const call_id = if (send_state.pending_approval) |approval| self.allocator.dupe(u8, approval.call_id) catch null else null;
    const offer = self.allocator.dupe(u8, offer_str) catch null;
    send_state.mutex.unlock();
    defer if (turn_id) |v| self.allocator.free(v);
    defer if (call_id) |v| self.allocator.free(v);
    defer if (offer) |v| self.allocator.free(v);
    if (turn_id == null or call_id == null or offer == null) return .failed;

    allowRestDaemonChatTurn(self, turn_id.?, call_id.?, offer.?) catch |err| {
        if (err == error.TooEarly) return .too_early;
        log.warn("failed to allow rest of daemon chat turn: {s}", .{@errorName(err)});
        const answer: chat_types.ApprovalAnswer = if (err == error.ApprovalGone) .gone else .failed;
        send_state.mutex.lock();
        setControlFailureLocked(send_state, answer.failure().?);
        send_state.mutex.unlock();
        return answer;
    };
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    clearControlFailureLocked(send_state);
    send_state.not_asking = true;
    if (send_state.pending_approval) |current| {
        if (std.mem.eql(u8, current.call_id, call_id.?)) _ = resolveApprovalLocked(send_state, .approve);
    }
    send_state.ui_revision +%= 1;
    return .sent;
}

/// Turns asking back on immediately for the thread's active local turn.
/// Chats pinned to a remote computer do not show the bar and are left unchanged.
pub fn askAgainForThread(self: anytype, thread: *ChatThread) void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    if (threadUsesRemoteRuntime(thread)) {
        send_state.mutex.unlock();
        return;
    }
    const active_turn_id = if (send_state.status == .pending and send_state.not_asking and send_state.daemon_owned)
        if (send_state.daemon_turn_id) |tid| self.allocator.dupe(u8, tid) catch null else null
    else
        null;
    if (active_turn_id == null) {
        // Local-only fallback only when no daemon owns this turn.
        if (!send_state.daemon_owned and send_state.not_asking) {
            send_state.not_asking = false;
            send_state.ui_revision +%= 1;
        }
        send_state.mutex.unlock();
        return;
    }
    send_state.mutex.unlock();
    defer self.allocator.free(active_turn_id.?);

    askAgainDaemonChatTurn(self, active_turn_id.?) catch |err| {
        log.warn("failed to ask again for daemon chat turn: {s}", .{@errorName(err)});
        return;
    };
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    send_state.not_asking = false;
    send_state.ui_revision +%= 1;
}

/// Answers the request `expected` names, and only while it is the one waiting.
pub fn answerApproval(self: anytype, thread: *ChatThread, decision: provider_types.ApprovalDecision, expected: u64) chat_types.ApprovalAnswer {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    if (approvalKeyLocked(thread) != expected) {
        send_state.mutex.unlock();
        return .gone;
    }
    const remote_runtime = send_state.daemon_owned and threadUsesRemoteRuntime(thread);
    const addressed_started_at_ms = send_state.started_at_ms;
    const daemon_turn_id = if (send_state.daemon_owned and send_state.daemon_turn_id != null)
        self.allocator.dupe(u8, send_state.daemon_turn_id.?) catch null
    else
        null;
    const call_id = if (send_state.pending_approval) |approval|
        self.allocator.dupe(u8, approval.call_id) catch null
    else
        null;
    if (send_state.daemon_owned and (daemon_turn_id == null or call_id == null)) {
        setControlFailureLocked(send_state, "Could not address the pending approval. Try again.");
        send_state.mutex.unlock();
        if (daemon_turn_id) |id| self.allocator.free(id);
        if (call_id) |id| self.allocator.free(id);
        return .failed;
    }
    if (daemon_turn_id) |turn_id| {
        send_state.mutex.unlock();
        defer self.allocator.free(turn_id);
        const approval_call_id = call_id orelse return .failed;
        defer self.allocator.free(approval_call_id);
        if (remote_runtime) {
            const project_index = liveProjectIndexForThread(self, thread) orelse {
                send_state.mutex.lock();
                setControlFailureLocked(send_state, "Could not address the remote approval. Try again.");
                send_state.mutex.unlock();
                return .failed;
            };
            enqueueRemoteApprovalForState(
                self,
                project_index,
                thread,
                turn_id,
                approval_call_id,
                decision,
                addressed_started_at_ms,
            ) catch |err| {
                log.warn("failed to queue remote approval: {s}", .{@errorName(err)});
                send_state.mutex.lock();
                setControlFailureLocked(send_state, "Failed to queue the remote approval decision. Try again.");
                send_state.mutex.unlock();
                return .failed;
            };
            return .queued;
        }
        self.approveDaemonChatTurn(turn_id, approval_call_id, decision) catch |err| {
            log.warn("failed to approve daemon chat turn: {s}", .{@errorName(err)});
            const answer: chat_types.ApprovalAnswer = if (err == error.ApprovalGone) .gone else .failed;
            send_state.mutex.lock();
            setControlFailureLocked(send_state, answer.failure().?);
            send_state.mutex.unlock();
            return answer;
        };
        send_state.mutex.lock();
        defer send_state.mutex.unlock();
        clearControlFailureLocked(send_state);
        // The answer counted. When the next request is already here, it waits
        // for its own.
        if (send_state.pending_approval) |current| {
            if (std.mem.eql(u8, current.call_id, approval_call_id)) _ = resolveApprovalLocked(send_state, decision);
        }
        return .sent;
    } else if (call_id) |id| {
        clearControlFailureLocked(send_state);
        _ = resolveApprovalLocked(send_state, decision);
        send_state.mutex.unlock();
        self.allocator.free(id);
        return .sent;
    } else {
        clearControlFailureLocked(send_state);
        _ = resolveApprovalLocked(send_state, decision);
        send_state.mutex.unlock();
        return .sent;
    }
}

pub fn applySendSuccess(
    self: anytype,
    thread: *ChatThread,
    result: SendResultPayload,
    append_reply_text: bool,
    persist_projection: bool,
) !void {
    if (thread.provider_thread_id) |thread_id| {
        self.allocator.free(thread_id);
    }
    thread.provider_thread_id = try self.allocator.dupeSentinel(u8, result.provider_thread_id, 0);
    if (!append_reply_text) {
        thread.touch();
        if (persist_projection) self.markDirty();
        var notice_buf: [96]u8 = undefined;
        self.setSidebarNotice(providerNotice(&notice_buf, thread.provider, "session updated.", "Provider session updated."));
        return;
    }
    const reply_trimmed = std.mem.trim(u8, result.reply_text, &std.ascii.whitespace);
    if (reply_trimmed.len > 0 and !quiet_markers.isSuppressedQuietAssistant(result.reply_text, false) and thread.messages.items.len > 0) {
        const last_message = thread.messages.items[thread.messages.items.len - 1];
        if (last_message.role != .assistant or utils.isMidTaskMessage(last_message.message_id) or !std.mem.eql(u8, last_message.body, result.reply_text)) {
            try thread.messages.append(self.allocator, .{
                .role = .assistant,
                .author = try self.dupeZ(chat_threads.providerLabel(thread.provider)),
                .body = try self.dupeZ(result.reply_text),
                .image = null,
            });
        }
    } else if (reply_trimmed.len > 0 and !quiet_markers.isSuppressedQuietAssistant(result.reply_text, false)) {
        try thread.messages.append(self.allocator, .{
            .role = .assistant,
            .author = try self.dupeZ(chat_threads.providerLabel(thread.provider)),
            .body = try self.dupeZ(result.reply_text),
            .image = null,
        });
    }
    thread.touch();
    if (persist_projection) self.markDirty();
    var notice_buf: [96]u8 = undefined;
    self.setSidebarNotice(providerNotice(&notice_buf, thread.provider, "session updated.", "Provider session updated."));
}

pub fn applyPendingTimelineEvents(
    self: anytype,
    thread: *ChatThread,
    events: *std.ArrayListUnmanaged(PendingTimelineEvent),
    persist_projection: bool,
) !void {
    if (events.items.len == 0) return;
    // A failed batch can already have appended rows. Preserve those local
    // edits too, while daemon-owned batches remain projection-only.
    defer if (persist_projection) self.markDirty();
    for (events.items) |event| {
        // M5-P4 Amendment 1 (reducer alignment): the daemon reducer commits a
        // system row for EVERY message event — including the codex background
        // snapshot marker and known background-command events — so the local
        // reducer must append the same rows for adoption's role+body row
        // compare to hold across restarts. The GUI-only side effects still
        // run (below); hiding these rows is display-time only, via
        // shouldHideBackgroundTranscriptRow in the transcript renderer.
        if (event.role == .assistant and quiet_markers.isSuppressedQuietAssistant(event.body, false)) {
            continue;
        }
        if (ChatThread.isCodexBackgroundSnapshotEvent(event.author)) {
            try self.reconcileCodexBackgroundSnapshot(thread, event.body);
        }
        try appendPendingTimelineEvent(self, thread, event);
        if (event.role == .system) {
            thread.noteBackgroundTaskEvent(self.allocator, event.author, event.body) catch |err| {
                log.warn("failed to record background task event: {s}", .{@errorName(err)});
            };
            if (ChatThread.isBackgroundCommandEvent(event.author)) {
                if (backgroundTaskForEventBody(thread, event.body)) |task| task.pid_verified = task.task_id != null;
            }
        }
    }
    thread.touch();
}

fn appendPendingTimelineEvent(self: anytype, thread: *ChatThread, event: PendingTimelineEvent) !void {
    const owned_tool_call_id = if (event.tool_call_id) |call_id| try self.allocator.dupe(u8, call_id) else null;
    errdefer if (owned_tool_call_id) |call_id| self.allocator.free(call_id);
    const owned_message_id = if (event.message_id) |id| self.allocator.dupe(u8, id) catch null else null;
    errdefer if (owned_message_id) |id| self.allocator.free(id);
    const owned_skill_uses = try skill_uses.dupe(self.allocator, event.skill_uses);
    errdefer skill_uses.free(self.allocator, owned_skill_uses);
    const first_image: ?*const ChatImageAttachment = if (event.images.items.len > 0) &event.images.items[0] else null;
    const extra_images: []const ChatImageAttachment = if (event.images.items.len > 1) event.images.items[1..] else &.{};
    // The batch owns the persistence decision. Calling the durable append
    // here defeats persist_projection=false for daemon-owned completions.
    try self.appendProjectedMessageToThread(thread, event.role, event.author, event.body, first_image, extra_images);
    const message = &thread.messages.items[thread.messages.items.len - 1];
    message.transcript_card_started_ms = event.transcript_card_started_ms;
    message.tool_call_id = owned_tool_call_id;
    message.tool_call_kind = event.tool_call_kind;
    message.tool_call_status = event.tool_call_status;
    message.skill_uses = owned_skill_uses;
    message.updated_at_ms = event.updated_at_ms;
    message.message_id = owned_message_id;
}

pub fn reconcileCodexBackgroundSnapshot(self: anytype, thread: *ChatThread, body: []const u8) !void {
    const now_ms = unixTimestampMs();
    for (thread.background_tasks.items) |*task| {
        if (!ChatThread.codexBackgroundTaskAbsentFromSnapshot(task, body)) continue;
        task.status = .completed;
        task.updated_at_ms = now_ms;
        const completion_body = try backgroundTaskCompletionBodyAlloc(self.allocator, task);
        defer self.allocator.free(completion_body);
        // This row is synthesized locally, so it still needs persistence even
        // when the provider snapshot itself is already owned by the daemon.
        try self.appendMessageToThread(thread, .system, "Background task completed", completion_body, null, &.{});
    }
}

pub fn applySendFailure(
    self: anytype,
    thread: *ChatThread,
    events: *std.ArrayListUnmanaged(PendingTimelineEvent),
    failure_message: []const u8,
    persist_projection: bool,
) !void {
    for (events.items) |event| {
        // M5-P4 Amendment 1 (reducer alignment): keep the failure path
        // committing the same rows the daemon reducer journals — the codex
        // background snapshot marker included (hidden at display time).
        const now_ms = unixTimestampMs();
        try thread.messages.append(self.allocator, .{
            .role = event.role,
            .author = try self.dupeZ(event.author),
            .body = try self.dupeZ(event.body),
            .image = null,
            .tool_call_id = if (event.tool_call_id) |call_id| try self.allocator.dupe(u8, call_id) else null,
            .tool_call_kind = event.tool_call_kind,
            .tool_call_status = event.tool_call_status,
            .skill_uses = try skill_uses.dupe(self.allocator, event.skill_uses),
            .updated_at_ms = event.updated_at_ms orelse now_ms,
            .message_id = if (event.message_id) |id| self.allocator.dupe(u8, id) catch null else null,
        });
        if (event.role == .system) {
            thread.noteBackgroundTaskEvent(self.allocator, event.author, event.body) catch |err| {
                log.warn("failed to record background task event: {s}", .{@errorName(err)});
            };
            if (ChatThread.isBackgroundCommandEvent(event.author)) {
                if (backgroundTaskForEventBody(thread, event.body)) |task| task.pid_verified = task.task_id != null;
            }
        }
    }
    try thread.messages.append(self.allocator, .{
        .role = .system,
        .author = try self.dupeZ("System"),
        .body = try self.dupeZ(failure_message),
        .image = null,
        .updated_at_ms = unixTimestampMs(),
    });
    thread.touch();
    if (persist_projection) self.markDirty();
}

test "allow_rest: remote-host chat hides not-asking bar and ignores local ask-again" {
    const allocator = std.testing.allocator;
    const Fake = struct {
        allocator: std.mem.Allocator,
        storage: struct { pref_path: []const u8 = "/nonexistent-allow-rest-remote" } = .{},
    };
    var fake: Fake = .{ .allocator = allocator };
    var thread = try ChatThread.init(allocator, "Remote");
    defer thread.deinit(allocator);
    _ = try thread.selectRuntimeRoute(allocator, .{ .profile_id = "other-computer", .repository_id = "repo-1" });
    try thread.pinRuntimeRoute(allocator, "0123456789abcdef0123456789abcdef");
    try std.testing.expect(threadUsesRemoteRuntime(&thread));

    thread.send_state.status = .pending;
    thread.send_state.daemon_owned = true;
    thread.send_state.daemon_turn_id = try std.heap.page_allocator.dupe(u8, "turn-1");
    thread.send_state.not_asking = true;

    try std.testing.expect(!thread.isNotAskingForUi());
    askAgainForThread(&fake, &thread);
    try std.testing.expect(thread.send_state.not_asking);
}
