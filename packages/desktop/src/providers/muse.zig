//! Muse Code provider harness backed by the stable Muse Session Protocol
//! exposed by `muse serve` over newline-delimited JSON-RPC.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp.zig");
const acp = @import("acp.zig");
const chat_temp = @import("chat_temp.zig");
const platform_process = @import("../platform/process.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const process_env = @import("../platform/env.zig");
const provider_types = @import("types.zig");
const tool_request = @import("tool_request.zig");
const image_type = @import("../chat/image_type.zig");
const supervised_notice = @import("supervised_notice.zig");
const platform_runtime = @import("platform_runtime");

const DEFAULT_EXECUTABLE = "muse";
const INSTALL_FALLBACK_RELATIVE = ".local/bin/muse";
const MAX_IMAGE_BYTES = 20 * 1024 * 1024;

var active_processes: ActiveProcesses = .{};

// Entries live on each send's stack and are removed before its pipes or
// process are destroyed. The mutex protects only tracking and interruption,
// never a provider turn or a blocking read from its stdout.
const ActiveProcesses = struct {
    const Entry = struct {
        child: *platform_process.OwnedChild,
        stdin: ?std.Io.File,
        session_id: []const u8,
        /// The answer was published; the process is only waiting on Muse's
        /// reminder/EOT housekeeping, which can hold the session for minutes.
        draining: bool = false,
        next: ?*Entry = null,
    };

    mutex: std.Io.Mutex = .init,
    head: ?*Entry = null,

    fn lock(self: *ActiveProcesses) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.mutex.lockUncancelable(threaded.io());
    }

    fn unlock(self: *ActiveProcesses) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.mutex.unlock(threaded.io());
    }

    fn register(self: *ActiveProcesses, entry: *Entry) void {
        self.lock();
        defer self.unlock();
        entry.next = self.head;
        self.head = entry;
    }

    fn unregister(self: *ActiveProcesses, entry: *Entry) void {
        self.lock();
        defer self.unlock();
        var link = &self.head;
        while (link.*) |current| {
            if (current == entry) {
                link.* = current.next;
                entry.next = null;
                return;
            }
            link = &current.next;
        }
    }

    fn markDraining(self: *ActiveProcesses, entry: *Entry) void {
        self.lock();
        defer self.unlock();
        entry.draining = true;
    }

    /// Stops processes that still hold `session_id` only for post-answer
    /// housekeeping, so a follow-up send can resume the session. Muse allows
    /// one host per session and rejects the resume with `sessionInUse`.
    fn preemptDraining(self: *ActiveProcesses, session_id: []const u8) void {
        self.lock();
        defer self.unlock();
        var current = self.head;
        while (current) |entry| : (current = entry.next) {
            if (!entry.draining or !std.mem.eql(u8, entry.session_id, session_id)) continue;
            entry.child.terminateTree();
        }
    }

    // Caller holds the registry lock while using the borrowed entry.
    fn findLocked(self: *ActiveProcesses, session_id: []const u8) ?*Entry {
        var current = self.head;
        while (current) |entry| : (current = entry.next) {
            if (std.mem.eql(u8, entry.session_id, session_id)) return entry;
        }
        return null;
    }
};

const SESSION_IN_USE_NOTICE =
    "Muse is still finishing the previous turn in this session. Send the message again in a moment.";
/// A preempted host flushes its session log before releasing the lock.
const session_in_use_retry_delay: std.Io.Duration = if (@import("builtin").is_test) .fromMilliseconds(20) else .fromMilliseconds(250);
const session_in_use_max_attempts: usize = 40;

const OPAQUE_HISTORY_NOTICE =
    "Muse could not replay this thread's private reasoning history. Starting a fresh Muse session.";

/// Muse's built-in "Ask me" profile and the approval mode that goes with it.
/// Every supervised turn sets both and starts only once Muse reports them back;
/// see `setupReport` for the one difference.
const SUPERVISED_PROFILE = ":ask-me";
const SUPERVISED_APPROVAL_MODE = "onRequest";
/// Muse asks before every command, also inside its sandbox. For supervised
/// chats that cannot have a `/tmp` of their own.
const ASK_ALWAYS_APPROVAL_MODE = "promptUnmatched";
const PRIVATE_TMP_PROBE_TIMEOUT_MS: i64 = 5_000;
/// 1.4.9 is the first release known to confirm every supervised chat. Verde goes
/// by what Muse reports, not by its version.
const SUPERVISION_UNCONFIRMED_NOTICE =
    "Your message was not sent. This chat is supervised, and Muse did not confirm its \"Ask me\" permissions. " ++
    "Supervised chats need Muse 1.4.9 or newer: update Muse, then send the message again. If Muse is already up to date, your organization's Muse settings may not allow \"Ask me\" approvals.";

const NO_TEMP_FOLDER_NOTICE =
    "Your message was not sent. Verde could not set up a private folder for this chat's temporary files.";
const PRIVATE_TMP_NOTICE =
    "This chat has a temp folder of its own and doesn't see the computer's `/tmp`. " ++
    "`sudo`, rootless Podman, AppImages, X11 programs and an SSH agent in `/tmp` don't work here.";
/// In front of the session's id where a temp folder notes its chat.
const TEMP_FOLDER_MARK = "muse:";

/// Probe ticks to wait, after the last background workload settles, for the
/// turn Muse starts to deliver its result. Muse starts it within milliseconds;
/// the grace only bounds a settle that never wakes the session.
const background_wake_grace_ticks: usize = 2;

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return &.{};
}

pub const Config = struct {
    executable: []const u8 = DEFAULT_EXECUTABLE,
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    bwrap: []const u8 = "bwrap",
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    config: Config,

    pub fn init(allocator: std.mem.Allocator, config: Config) !Client {
        return .{ .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Client) void {
        _ = self;
    }

    pub fn slashCommands(self: *Client) []const provider_types.ProviderSlashCommand {
        _ = self;
        return providerSlashCommands();
    }

    pub fn runSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        _ = self;
        _ = allocator;
        _ = request;
        return error.UnsupportedOperation;
    }

    pub fn authState(self: *Client) !provider_types.AuthState {
        var env_map = try process_env.buildAugmentedEnvMap(self.allocator);
        defer env_map.deinit();
        const executable = resolveMuseExecutableAlloc(self.allocator, &env_map, self.config.executable) catch |err| switch (err) {
            error.FileNotFound => return .unknown,
            else => return err,
        };
        defer self.allocator.free(executable);
        if (env_map.get("META_API_KEY")) |key| {
            if (std.mem.trim(u8, key, &std.ascii.whitespace).len > 0) return .signed_in;
        }

        const config_root = if (env_map.get("XDG_CONFIG_HOME")) |root|
            try self.allocator.dupe(u8, root)
        else if (env_map.get("HOME")) |home|
            try std.fs.path.join(self.allocator, &.{ home, ".config" })
        else
            return .unknown;
        defer self.allocator.free(config_root);
        const auth_path = try std.fs.path.join(self.allocator, &.{ config_root, "muse", "auth.json" });
        defer self.allocator.free(auth_path);

        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), auth_path, self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .signed_out,
            else => return .unknown,
        };
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{}) catch return .unknown;
        defer parsed.deinit();
        const providers = acp.getObjectField(parsed.value, "providers") orelse return .signed_out;
        return if (acp.getObjectField(providers, "meta") != null) .signed_in else .signed_out;
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        var proc = try self.spawnServer(allocator, false);
        defer proc.deinit();
        try writeInitialize(&proc);
        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);
        try proc.writeLine(try makeSessionListRequestAlloc(allocator, 2, cwd));
        try proc.closeStdin();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            try failIfRpcError(parsed.value);
            if (acp.responseId(parsed.value) != 2) continue;
            const threads = try parseSessionListAlloc(allocator, parsed.value);
            proc.stop();
            return threads;
        }
        return error.MuseProtocolFailed;
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var proc = try self.spawnServer(allocator, false);
        defer proc.deinit();
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        _ = try handshake(&proc, allocator, &reader);
        try proc.writeLine(try makeEmptyRequestAlloc(allocator, 2, "model/list"));
        try proc.closeStdin();
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            try failIfRpcError(parsed.value);
            if (acp.responseId(parsed.value) != 2) continue;
            const models = try parseModelListAlloc(allocator, parsed.value);
            proc.stop();
            return models;
        }
        return error.MuseProtocolFailed;
    }

    pub fn readThread(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        var proc = try self.spawnServer(allocator, false);
        defer proc.deinit();
        try writeInitialize(&proc);
        try proc.writeLine(try makeSessionReadRequestAlloc(allocator, 2, thread_id));
        try proc.closeStdin();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            try failIfRpcError(parsed.value);
            if (acp.responseId(parsed.value) != 2) continue;
            const thread = try parseReadThreadAlloc(allocator, thread_id, parsed.value);
            proc.stop();
            return thread;
        }
        return error.MuseProtocolFailed;
    }

    pub fn sendPrompt(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        return sendPromptResuming(self, allocator, request) catch |err| {
            if (err == error.MuseSessionMcpCapabilityRequired) {
                if (request.on_failure) |callback| callback(request.stream_context, "Muse rejected session setup because the sessionMcp capability was not negotiated.");
            }
            if (err != error.MuseOpaqueHistory or request.thread_id == null) return err;
            if (request.on_failure) |callback| callback(request.stream_context, OPAQUE_HISTORY_NOTICE);
            var retry = request;
            retry.thread_id = null;
            return sendPromptOnce(self, allocator, retry);
        };
    }

    /// Verde publishes a Muse answer before the host finishes reminder
    /// children, so the previous send's `muse serve` may still own the session
    /// when the next prompt arrives. Stop that housekeeping-only host and retry
    /// the resume until Muse releases the session lock.
    fn sendPromptResuming(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        const thread_id = request.thread_id orelse return sendPromptOnce(self, allocator, request);
        active_processes.preemptDraining(thread_id);
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            return sendPromptOnce(self, allocator, request) catch |err| {
                if (err != error.MuseSessionInUse) return err;
                if (attempt >= session_in_use_max_attempts) {
                    if (request.on_failure) |callback| callback(request.stream_context, SESSION_IN_USE_NOTICE);
                    return err;
                }
                // The previous send may have published its answer after the
                // first preemption check.
                active_processes.preemptDraining(thread_id);
                try threaded.io().sleep(session_in_use_retry_delay, .awake);
                continue;
            };
        }
    }

    fn sendPromptOnce(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        const supervised = isSupervised(request);
        const disable_sandbox = (request.sandbox_mode orelse .workspace_write) == .danger_full_access;
        var approval_mode: []const u8 = "allowAll";
        const temp_dir = if (supervised) tempFolderAlloc(allocator, request.thread_id) catch |err| {
            if (request.on_failure) |callback| callback(request.stream_context, NO_TEMP_FOLDER_NOTICE);
            return err;
        } else null;
        // Whether the session goes on after this turn, and its folder with it.
        var keep_temp_dir = request.thread_id != null;
        defer if (temp_dir) |path| {
            if (!keep_temp_dir) chat_temp.discard(path);
            allocator.free(path);
        };
        var proc = if (temp_dir) |path| try self.spawnSupervised(allocator, request, path, &approval_mode) else try self.spawnServer(allocator, disable_sandbox);
        defer proc.deinit();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        const call_policy = try handshake(&proc, allocator, &reader);

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);
        var connection: ?mcp.HttpConnection = if (mcp.isInstalled(allocator, .muse)) (try mcp.loadHttpConnection(allocator)) orelse return error.VerdeMcpUnavailable else null;
        defer if (connection) |*value| value.deinit(allocator);
        const setup_command_id = try uuidV7Alloc(allocator, proc.threaded.io());
        defer allocator.free(setup_command_id);
        if (request.thread_id) |thread_id| {
            try proc.writeLine(try makeSessionResumeRequestAlloc(allocator, 2, setup_command_id, thread_id, supervised, connection, call_policy));
        } else {
            // Muse 1.0.3 selects approval on the wire. 1.0.2 sealed it at
            // host start and rejected explicit modes; a full access chat retries
            // without the field.
            try proc.writeLine(try makeSessionStartRequestAlloc(
                allocator,
                2,
                setup_command_id,
                cwd,
                request.model orelse self.config.model,
                approval_mode,
                connection,
                call_policy,
            ));
        }

        const session_id = waitForSessionSetupAlloc(allocator, &reader, request.thread_id, setupReport(request)) catch |err| blk: {
            if (supervised) return refuseUnconfirmed(request, err);
            if (request.thread_id != null or err != error.MuseApprovalModeRejected) return err;
            const retry_command_id = try uuidV7Alloc(allocator, proc.threaded.io());
            defer allocator.free(retry_command_id);
            try proc.writeLine(try makeSessionStartRequestAlloc(
                allocator,
                2,
                retry_command_id,
                cwd,
                request.model orelse self.config.model,
                null,
                connection,
                call_policy,
            ));
            break :blk try waitForSessionSetupAlloc(allocator, &reader, request.thread_id, .not_needed);
        };
        errdefer allocator.free(session_id);
        if (supervised) {
            // Set on every turn, so the chat's current access always applies.
            const mode_command_id = try uuidV7Alloc(allocator, proc.threaded.io());
            defer allocator.free(mode_command_id);
            try proc.writeLine(try makeSessionSetApprovalModeRequestAlloc(allocator, 3, mode_command_id, session_id, approval_mode));
            waitForSupervisedMode(allocator, &reader, approval_mode) catch |err| return refuseUnconfirmed(request, err);
            supervised_notice.lookAndSend(allocator, proc.threaded.io(), request, supervisedNotice, .{ &proc.env_map, cwd });
        }
        if (request.on_thread_id) |callback| callback(request.stream_context, session_id);
        // Nobody learns the session of a quick reply or a short question.
        if (temp_dir != null and !keep_temp_dir and !request.mid_task_reply and request.on_thread_id != null) {
            try bindTempFolder(allocator, temp_dir.?, session_id);
            keep_temp_dir = true;
            if (std.mem.eql(u8, approval_mode, SUPERVISED_APPROVAL_MODE)) {
                if (request.on_stream_event) |callback| callback(request.stream_context, .{ .message = .{ .title = "Supervised chat", .body = PRIVATE_TMP_NOTICE } });
            }
        }

        var active: ActiveProcesses.Entry = .{
            .child = &proc.process,
            .stdin = proc.process.child.stdin,
            .session_id = session_id,
        };
        active_processes.register(&active);
        defer active_processes.unregister(&active);
        if (request.thread_id != null) {
            if (request.model orelse self.config.model) |model| {
                if (!std.mem.eql(u8, model, "default")) {
                    const model_command_id = try uuidV7Alloc(allocator, proc.threaded.io());
                    defer allocator.free(model_command_id);
                    try proc.writeLine(try makeSessionSetModelRequestAlloc(allocator, 4, model_command_id, session_id, model));
                }
            }
        }
        const turn_command_id = try uuidV7Alloc(allocator, proc.threaded.io());
        defer allocator.free(turn_command_id);
        try proc.writeLine(try makeTurnStartRequestAlloc(allocator, 5, turn_command_id, session_id, request, self.config.model));

        var reply: std.ArrayList(u8) = .empty;
        errdefer reply.deinit(allocator);
        var agent_items: std.StringHashMapUnmanaged(void) = .empty;
        defer deinitStringSet(allocator, &agent_items);
        var streamed_items: std.StringHashMapUnmanaged(void) = .empty;
        defer deinitStringSet(allocator, &streamed_items);
        var turn_id_storage: ?[]u8 = null;
        defer if (turn_id_storage) |turn_id| allocator.free(turn_id);
        var foreground_work: std.StringHashMapUnmanaged(void) = .empty;
        defer deinitStringSet(allocator, &foreground_work);
        // Workflows and backgrounded tasks outlive the turn that launched
        // them; Muse delivers their results in a turn it starts itself. The
        // host must stay up (stopping it kills the workload) and the Verde
        // turn open so that delivery reaches this chat.
        var background_work: std.StringHashMapUnmanaged(void) = .empty;
        defer deinitStringSet(allocator, &background_work);
        var background_settled = false;
        var approval_answer_id: i64 = 100;
        // Muse names a workflow child only while it is scheduled.
        var workflow_labels: std.StringHashMapUnmanaged([]u8) = .empty;
        defer deinitStringMap(allocator, &workflow_labels);
        var awaiting_wake = false;
        var wake_grace_ticks: usize = 0;
        // Muse never reports the live view recovering; without it neither a
        // settle nor the wake turn can arrive, so the hold must time out.
        var view_unavailable = false;
        var separate_next_text = false;
        var cancel_sent = false;
        var interrupted_for_approval = false;
        var agent_message_completed = false;
        var model_step_done = false;
        var turn_succeeded = false;
        var published_answer = false;
        var turn_started = false;

        const ReadEvent = union(enum) { line: anyerror!?[]u8, tick: std.Io.Cancelable!void };
        var select_buffer: [2]ReadEvent = undefined;
        var pending = std.Io.Select(ReadEvent).init(proc.threaded.io(), &select_buffer);
        defer while (pending.cancel()) |event| {
            switch (event) {
                .line => |result| if (result catch null) |line| allocator.free(line),
                .tick => {},
            }
        };
        try pending.concurrent(.tick, waitForTerminalProbe, .{proc.threaded.io()});
        var read_pending = false;
        var probe_pending = false;
        while (true) {
            if (!read_pending) {
                try pending.concurrent(.line, readMuseLine, .{ allocator, &reader });
                read_pending = true;
            }
            const raw_line = switch (try pending.await()) {
                .tick => |result| blk: {
                    try result;
                    if (awaiting_wake) {
                        // No turn is running to interrupt; stopping the host
                        // ends the background workload with it.
                        if (request.on_should_stop) |should_stop| {
                            if (should_stop(request.stream_context)) {
                                turn_succeeded = true;
                                break;
                            }
                        }
                        if (background_work.count() == 0 or view_unavailable) {
                            wake_grace_ticks += 1;
                            if (wake_grace_ticks >= background_wake_grace_ticks) {
                                turn_succeeded = true;
                                break;
                            }
                        } else {
                            // The grace runs from the last settle, not the first.
                            wake_grace_ticks = 0;
                        }
                    }
                    try pending.concurrent(.tick, waitForTerminalProbe, .{proc.threaded.io()});
                    // One bounded read-only request at a time. Keep the pending
                    // stdout read intact: canceling it could lose a partial line.
                    if (!probe_pending and turn_id_storage != null) {
                        try proc.writeLine(try makeTerminalProbeAlloc(allocator, session_id));
                        probe_pending = true;
                    }
                    break :blk null;
                },
                .line => |result| blk: {
                    read_pending = false;
                    break :blk (try result) orelse break;
                },
            } orelse continue;
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            var frame = parsed.value;
            if (acp.responseId(frame) == 90) {
                probe_pending = false;
                frame = recoveredTerminal(frame, session_id, turn_id_storage) orelse continue;
            }

            if (acp.responseId(frame)) |id| {
                // Best-effort session/setModel (id 4) must not fail the turn.
                if (id == 4) continue;
                try failIfRpcError(frame);
                if (id == 5) {
                    const result = acp.getObjectField(frame, "result") orelse return error.MuseProtocolFailed;
                    const turn_id = acp.getOptionalObjectString(result, "turnId") orelse return error.MuseProtocolFailed;
                    turn_id_storage = try allocator.dupe(u8, turn_id);
                    turn_started = true;
                    if (request.on_turn_id) |callback| callback(request.stream_context, turn_id);
                }
                continue;
            }
            failIfRpcError(frame) catch |err| {
                if (err == error.MuseOpaqueHistory and turn_started) {
                    if (published_answer) {
                        turn_succeeded = true;
                        break;
                    }
                    if (request.on_failure) |callback| callback(request.stream_context, OPAQUE_HISTORY_NOTICE);
                    return error.MuseTurnFailed;
                }
                return err;
            };

            const method = acp.getOptionalObjectString(frame, "method") orelse continue;
            const params = acp.getObjectField(frame, "params") orelse continue;
            if (isToolCallPreview(params)) continue;
            if (std.mem.eql(u8, method, "session/viewHealthChanged")) {
                if (std.mem.eql(u8, acp.getOptionalObjectString(params, "sessionId") orelse "", session_id) and
                    std.mem.eql(u8, acp.getOptionalObjectString(params, "health") orelse "", "unavailable"))
                {
                    view_unavailable = true;
                    if (request.on_stream_event) |callback| callback(request.stream_context, .{ .message = .{
                        .title = "Muse updates delayed",
                        .body = "Muse's live updates are unavailable. Checking its saved turn status for completion.",
                    } });
                }
            } else if (std.mem.eql(u8, method, "turn/started")) {
                const started_turn_id = acp.getOptionalObjectString(params, "turnId") orelse "";
                if (!eventBelongsToTurn(turn_id_storage, started_turn_id)) {
                    if (!awaiting_wake or started_turn_id.len == 0) continue;
                    // Muse woke the session to deliver background results.
                    // Follow that turn as the continuation of this send.
                    const wake_turn_id = try allocator.dupe(u8, started_turn_id);
                    if (turn_id_storage) |old| allocator.free(old);
                    turn_id_storage = wake_turn_id;
                    if (request.on_turn_id) |callback| callback(request.stream_context, wake_turn_id);
                    awaiting_wake = false;
                    background_settled = false;
                    wake_grace_ticks = 0;
                    agent_message_completed = false;
                    model_step_done = false;
                    separate_next_text = reply.items.len > 0;
                }
                turn_started = true;
                emitWorkingEvent(request);
            } else if (std.mem.eql(u8, method, "item/started")) {
                if (acp.getObjectField(params, "item")) |item| {
                    const item_id = acp.getOptionalObjectString(item, "itemId") orelse "";
                    const kind = acp.getOptionalObjectString(item, "kind") orelse "";
                    if (item_id.len > 0 and std.mem.eql(u8, kind, "agentMessage")) {
                        try agent_items.put(allocator, try allocator.dupe(u8, item_id), {});
                    }
                    try noteForegroundWork(allocator, &foreground_work, item, false);
                    if (try noteBackgroundWork(allocator, &background_work, item, false)) background_settled = true;
                    try rememberWorkflowLabels(allocator, &workflow_labels, item);
                    emitItemEvent(request, item, &workflow_labels);
                }
            } else if (std.mem.eql(u8, method, "item/delta")) {
                const item_id = acp.getOptionalObjectString(params, "itemId") orelse "";
                const field = acp.getOptionalObjectString(params, "field") orelse "text";
                const delta = acp.getOptionalObjectString(params, "delta") orelse "";
                if (delta.len > 0 and agent_items.contains(item_id) and isTextField(field)) {
                    try appendReplyText(allocator, request, &reply, &separate_next_text, delta);
                    if (!streamed_items.contains(item_id)) try streamed_items.put(allocator, try allocator.dupe(u8, item_id), {});
                }
            } else if (std.mem.eql(u8, method, "item/updated") or std.mem.eql(u8, method, "item/completed")) {
                if (acp.getObjectField(params, "item")) |item| {
                    const item_id = acp.getOptionalObjectString(item, "itemId") orelse "";
                    const kind = acp.getOptionalObjectString(item, "kind") orelse "";
                    if (std.mem.eql(u8, method, "item/completed") and
                        std.mem.eql(u8, kind, "agentMessage") and
                        !streamed_items.contains(item_id))
                    {
                        const text = acp.getOptionalObjectString(item, "text") orelse "";
                        if (text.len > 0) try appendReplyText(allocator, request, &reply, &separate_next_text, text);
                    }
                    if (std.mem.eql(u8, method, "item/completed") and std.mem.eql(u8, kind, "agentMessage")) {
                        agent_message_completed = true;
                    }
                    try noteForegroundWork(allocator, &foreground_work, item, std.mem.eql(u8, method, "item/completed"));
                    if (try noteBackgroundWork(allocator, &background_work, item, std.mem.eql(u8, method, "item/completed"))) background_settled = true;
                    try rememberWorkflowLabels(allocator, &workflow_labels, item);
                    emitItemEvent(request, item, &workflow_labels);
                }
            } else if (std.mem.eql(u8, method, "approval/requested")) {
                if (!interrupted_for_approval or acp.isFromAnotherSession(params, session_id)) emitApprovalProgress(request, params);
                try decideApproval(allocator, &proc, request, session_id, turn_id_storage, params, &approval_answer_id, &cancel_sent, &interrupted_for_approval);
            } else if (std.mem.eql(u8, method, "approval/updated")) {
                if (approvalStillOpen(params)) try decideApproval(allocator, &proc, request, session_id, turn_id_storage, params, &approval_answer_id, &cancel_sent, &interrupted_for_approval);
            } else if (std.mem.eql(u8, method, "session/todoListChanged")) {
                emitTodoEvent(request, params);
            } else if (std.mem.eql(u8, method, "session/tokenUsage")) {
                // Model call finished (after the assistant message). Reminder
                // children may still run until turn/completed. A step that
                // ended in tool calls is mid-turn: text before a tool call
                // (e.g. "launching a workflow") is not the answer.
                if (!awaiting_wake) model_step_done = !isToolCallsFinish(params);
            } else if (std.mem.eql(u8, method, "turn/foregroundCompleted")) {
                const foreground_turn_id = acp.getOptionalObjectString(params, "turnId") orelse "";
                if (!awaiting_wake and eventBelongsToTurn(turn_id_storage, foreground_turn_id)) model_step_done = true;
            } else if (std.mem.eql(u8, method, "userInput/requested")) {
                try cancelUserInput(allocator, &proc, params);
                if (request.on_failure) |callback| callback(request.stream_context, "Muse requested structured user input; continue in a new message.");
            } else if (std.mem.eql(u8, method, "turn/retryScheduled")) {
                const retry_turn_id = acp.getOptionalObjectString(params, "turnId") orelse "";
                if (!eventBelongsToTurn(turn_id_storage, retry_turn_id)) continue;
                const reason = acp.getOptionalObjectString(params, "reason") orelse "request failed";
                if (isNonRecoverableRetryReason(reason)) {
                    const message = "Muse rejected the model request. Check the Muse account/subscription and selected model.";
                    if (request.on_failure) |callback| callback(request.stream_context, message);
                    return error.MuseRequestRejected;
                }
                emitRetryEvent(request, params, reason);
            } else if (std.mem.eql(u8, method, "turn/completed")) {
                const completed_turn_id = acp.getOptionalObjectString(params, "turnId") orelse "";
                // `ifBusy: replace` completes the leftover reminder turn
                // before `turn/start` acks. That cancel is not this send.
                if (!eventBelongsToTurn(turn_id_storage, completed_turn_id)) continue;
                const terminal = acp.getOptionalObjectString(params, "terminal") orelse "failed";
                if (std.mem.eql(u8, terminal, "failed")) {
                    const error_value = acp.getObjectField(params, "error");
                    const message = if (error_value) |value| acp.getOptionalObjectString(value, "message") orelse "Muse turn failed" else "Muse turn failed";
                    if (isOpaqueReasoningHistory(message) and !turn_started) return error.MuseOpaqueHistory;
                    if (published_answer) {
                        turn_succeeded = true;
                        break;
                    }
                    reportMuseFailure(allocator, request, message);
                    return error.MuseTurnFailed;
                }
                if (std.mem.eql(u8, terminal, "cancelled")) {
                    if (published_answer or interrupted_for_approval) {
                        turn_succeeded = true;
                        break;
                    }
                    if (request.on_failure) |callback| {
                        callback(request.stream_context, "Muse cancelled this turn. Send the message again.");
                    }
                    return error.MuseTurnCancelled;
                }
                if (!published_answer and (background_work.count() > 0 or background_settled)) {
                    awaiting_wake = true;
                    wake_grace_ticks = 0;
                    model_step_done = false;
                    continue;
                }
                turn_succeeded = true;
                break;
            }

            publishAnswerIfReady(
                request,
                reply.items,
                model_step_done and (agent_message_completed or reply.items.len > 0),
                foreground_work.count(),
                pendingBackgroundWork(awaiting_wake, background_work.count(), background_settled),
                &published_answer,
            );
            if (published_answer and !active.draining) active_processes.markDraining(&active);

            if (!cancel_sent) {
                if (request.on_should_stop) |should_stop| {
                    if (should_stop(request.stream_context)) {
                        if (awaiting_wake) {
                            turn_succeeded = true;
                            break;
                        }
                        const command_id = try uuidV7Alloc(allocator, proc.threaded.io());
                        defer allocator.free(command_id);
                        try proc.writeLine(try makeTurnInterruptRequestAlloc(
                            allocator,
                            91,
                            command_id,
                            session_id,
                            turn_id_storage,
                        ));
                        cancel_sent = true;
                    }
                }
            }
        }
        if (!turn_succeeded and !published_answer and !interrupted_for_approval) return error.MuseProtocolFailed;
        publishAnswerIfReady(request, reply.items, true, 0, 0, &published_answer);
        active_processes.unregister(&active);
        proc.stop();
        return .{
            .thread_id = session_id,
            .reply_text = try reply.toOwnedSlice(allocator),
        };
    }

    pub fn interruptThread(self: *Client, request: provider_types.InterruptThreadRequest) !void {
        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const command_id = uuidV7Alloc(self.allocator, threaded.io()) catch null;
        defer if (command_id) |id| self.allocator.free(id);
        const line = if (command_id) |id|
            makeTurnInterruptRequestAlloc(self.allocator, 91, id, request.thread_id, request.turn_id) catch null
        else
            null;
        defer if (line) |payload| self.allocator.free(payload);

        active_processes.lock();
        defer active_processes.unlock();
        const active = active_processes.findLocked(request.thread_id) orelse return;
        const child = active.child;
        // Priority-lane interrupt first so Muse can leave an approval wait.
        // terminateTree is the fail-safe when stdin is already closed or the
        // host ignores the command while blocked.
        if (line) |payload| {
            if (active.stdin) |stdin| {
                acp.writeJsonLineToFile(self.allocator, stdin, payload) catch {};
            }
        }
        child.terminateTree();
    }

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        _ = request;
        return error.UnsupportedOperation;
    }

    fn spawnServer(self: *Client, allocator: std.mem.Allocator, disable_sandbox: bool) !acp.Process {
        return self.startServer(allocator, try process_env.buildAugmentedEnvMap(allocator), &.{}, disable_sandbox);
    }

    /// Starts Muse with the chat's own temporary folder, on Linux as its `/tmp`,
    /// and sets the approval mode that goes with it.
    fn spawnSupervised(self: *Client, allocator: std.mem.Allocator, request: provider_types.SendPromptRequest, temp_dir: []const u8, approval_mode: *[]const u8) !acp.Process {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cwd = try self.cwdAbsoluteAllocForRequest(arena, request);
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        const wrapper = privateTmpArgvAlloc(arena, &env_map, self.config.bwrap, temp_dir, cwd) catch null;
        approval_mode.* = if (wrapper == null) ASK_ALWAYS_APPROVAL_MODE else SUPERVISED_APPROVAL_MODE;
        {
            errdefer env_map.deinit();
            for ([_][]const u8{ "TMPDIR", "TMP", "TEMP" }) |name| try env_map.put(name, if (wrapper == null) temp_dir else "/tmp");
        }
        return self.startServer(allocator, env_map, wrapper orelse &.{}, false);
    }

    /// Takes over `environ`. `wrapper` is a command that starts the one behind it.
    fn startServer(self: *Client, allocator: std.mem.Allocator, environ: std.process.Environ.Map, wrapper: []const []const u8, disable_sandbox: bool) !acp.Process {
        var env_map = environ;
        errdefer env_map.deinit();
        const executable = try resolveMuseExecutableAlloc(allocator, &env_map, self.config.executable);
        errdefer allocator.free(executable);
        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        const command = [_][]const u8{ executable, "serve", "--trust-workspace", "--disable-sandbox" };
        const argv = try std.mem.concat(allocator, []const u8, &.{ wrapper, command[0..if (disable_sandbox) 4 else 3] });
        defer allocator.free(argv);
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .scope = .agent,
        });
        errdefer child.kill(threaded.io());
        return .{
            .allocator = allocator,
            .threaded = threaded,
            .process = child,
            .env_map = env_map,
            .executable = executable,
        };
    }

    fn cwdAbsoluteAlloc(self: *Client, allocator: std.mem.Allocator) ![]u8 {
        if (self.config.cwd) |cwd| return std.fs.path.resolve(allocator, &.{cwd});
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        return std.process.currentPathAlloc(threaded.io(), allocator);
    }

    fn cwdAbsoluteAllocForRequest(self: *Client, allocator: std.mem.Allocator, request: provider_types.SendPromptRequest) ![]u8 {
        if (request.cwd) |cwd| return std.fs.path.resolve(allocator, &.{cwd});
        return self.cwdAbsoluteAlloc(allocator);
    }
};

/// The session's folder for temporary files, or one for a new session.
fn tempFolderAlloc(allocator: std.mem.Allocator, thread_id: ?[]const u8) ![]u8 {
    chat_temp.removeUnusedOf(allocator, TEMP_FOLDER_MARK);
    if (thread_id) |id| {
        const chat = try std.mem.concat(allocator, u8, &.{ TEMP_FOLDER_MARK, id });
        defer allocator.free(chat);
        return chat_temp.ensureAlloc(allocator, chat) orelse error.NoTempFolder;
    }
    const path = chat_temp.createAlloc(allocator) orelse return error.NoTempFolder;
    chat_temp.bind(path, TEMP_FOLDER_MARK);
    return path;
}

fn bindTempFolder(allocator: std.mem.Allocator, path: []const u8, session_id: []const u8) !void {
    const chat = try std.mem.concat(allocator, u8, &.{ TEMP_FOLDER_MARK, session_id });
    defer allocator.free(chat);
    chat_temp.bind(path, chat);
}

fn isInTmp(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/tmp") and (path.len == 4 or path[4] == '/');
}

/// More than one level below `/tmp`. The folders in between would be the chat's,
/// and its commands could put something else in their place.
fn isDeepInTmp(path: []const u8) bool {
    return isInTmp(path) and std.mem.findScalarPos(u8, path, "/tmp/".len, '/') != null;
}

/// Under bwrap root's files seem to belong to somebody else, and `ssh` refuses
/// such a settings file if another one includes it. So the person's own copies,
/// made in `folder`, take the place of `start` and what it includes. What can't
/// be copied is left out.
fn bindSshSettings(arena: std.mem.Allocator, io: std.Io, argv: *std.ArrayList([]const u8), folder: []const u8, start: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, start);
    var index: usize = 0;
    while (index < files.items.len and index < 64) : (index += 1) {
        const real = cwd.realPathFileAlloc(io, files.items[index], arena) catch continue;
        const text = cwd.readFileAlloc(io, real, arena, .limited(64 * 1024)) catch continue;
        const copy = try arena.print("{s}/ssh{d}", .{ folder, index });
        cwd.writeFile(io, .{ .sub_path = copy, .data = text, .flags = .{ .permissions = .fromMode(0o600) } }) catch continue;
        try argv.appendSlice(arena, &.{ "--ro-bind", copy, real });
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t=\"");
            if (!std.ascii.eqlIgnoreCase(words.next() orelse "", "include")) continue;
            while (words.next()) |word| {
                const path = try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(start).?, word });
                try files.append(arena, path);
                if (std.mem.findScalar(u8, path, '*') == null) continue;
                // All that is in the folder: more than the pattern names does no harm.
                const parent = std.fs.path.dirname(path).?;
                var dir = cwd.openDir(io, parent, .{ .iterate = true }) catch continue;
                defer dir.close(io);
                var entries = dir.iterate();
                while (entries.next(io) catch null) |entry| try files.append(arena, try std.fs.path.join(arena, &.{ parent, entry.name }));
            }
        }
    }
}

/// The command that gives what it starts `temp_dir` as `/tmp`, or null where
/// that does not work. A project directly in `/tmp` stays there.
fn privateTmpArgvAlloc(arena: std.mem.Allocator, env_map: *const std.process.Environ.Map, bwrap: []const u8, temp_dir: []const u8, cwd: []const u8) !?[]const []const u8 {
    if (builtin.os.tag != .linux) return null;
    var threaded: std.Io.Threaded = .init(arena, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const executable = try process_env.resolveExecutableInEnvMapAlloc(arena, env_map, bwrap);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ executable, "--dev-bind", "/", "/", "--bind", temp_dir, "/tmp" });
    const project = try std.Io.Dir.cwd().realPathFileAlloc(io, cwd, arena);
    if (isDeepInTmp(project) or isDeepInTmp(cwd)) return null;
    try bindSshSettings(arena, io, &argv, std.fs.path.dirname(temp_dir).?, "/etc/ssh/ssh_config");
    if (isInTmp(project)) try argv.appendSlice(arena, &.{ "--bind", project, project });
    if (isInTmp(cwd) and !std.mem.eql(u8, cwd, project)) try argv.appendSlice(arena, &.{ "--bind", project, cwd });
    try argv.append(arena, "--");
    // An installed bwrap is no proof: the system may not allow what it does.
    // Muse's own sandbox must also start inside, so a second one is tried there.
    // It must find a file that only `temp_dir` has.
    var temp = try std.Io.Dir.openDirAbsolute(io, temp_dir, .{});
    defer temp.close(io);
    const mark = try std.mem.concat(arena, u8, &.{ ".verde-", try uuidV7Alloc(arena, io) });
    try temp.writeFile(io, .{ .sub_path = mark, .data = "" });
    defer temp.deleteFile(io, mark) catch {};
    const probe = try std.mem.concat(arena, []const u8, &.{
        &.{ executable, "--die-with-parent" },
        argv.items[1..],
        &.{ executable, "--die-with-parent", "--unshare-user", "--unshare-net", "--ro-bind", "/", "/", "--" },
        &.{ "/bin/sh", "-c", "test -e \"/tmp/$0\" && test \"$1\" -ef .", mark, cwd },
    });
    const result = try std.process.run(arena, io, .{
        .argv = probe,
        .cwd = .{ .path = cwd },
        .environ_map = env_map,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(PRIVATE_TMP_PROBE_TIMEOUT_MS), .clock = .awake } },
    });
    return if (result.term == .exited and result.term.exited == 0) argv.items else null;
}

fn readMuseLine(allocator: std.mem.Allocator, reader: *std.Io.File.Reader) anyerror!?[]u8 {
    return acp.takeLineAlloc(allocator, reader);
}

/// Fixture hosts answer the probe immediately, so tests skip the live grace period.
const terminal_probe_delay: std.Io.Duration = if (@import("builtin").is_test) .fromMilliseconds(50) else .fromSeconds(10);

fn waitForTerminalProbe(io: std.Io) std.Io.Cancelable!void {
    try io.sleep(terminal_probe_delay, .awake);
}

fn makeTerminalProbeAlloc(allocator: std.mem.Allocator, session_id: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = 90,
        .method = "view/page",
        .params = .{ .sessionId = session_id, .direction = "backward", .limit = 100 },
    }, .{});
}

// View delivery can stop while Muse continues appending durable records.
// Only reconcile the exact active turn; old turns and reminder children are
// not evidence that this request finished. No transcript events are replayed.
fn recoveredTerminal(value: std.json.Value, session_id: []const u8, turn_id: ?[]const u8) ?std.json.Value {
    const result = acp.getObjectField(value, "result") orelse return null;
    const events = acp.getObjectField(result, "events") orelse return null;
    if (events != .array) return null;
    for (events.array.items) |event| {
        if (!std.mem.eql(u8, acp.getOptionalObjectString(event, "method") orelse "", "turn/completed")) continue;
        const params = acp.getObjectField(event, "params") orelse continue;
        if (!std.mem.eql(u8, acp.getOptionalObjectString(params, "sessionId") orelse "", session_id)) continue;
        const id = acp.getOptionalObjectString(params, "turnId") orelse continue;
        if (turn_id == null or !std.mem.eql(u8, turn_id.?, id)) continue;
        // A successful turn requires its full answer, not just a terminal
        // receipt. This probe recovers failures, never invents empty success.
        const terminal = acp.getOptionalObjectString(params, "terminal") orelse continue;
        if (!std.mem.eql(u8, terminal, "failed") and !std.mem.eql(u8, terminal, "cancelled")) continue;
        return event;
    }
    return null;
}

fn reportMuseFailure(allocator: std.mem.Allocator, request: provider_types.SendPromptRequest, message: []const u8) void {
    const callback = request.on_failure orelse return;
    const friendly = friendlyQuotaMessageAlloc(allocator, message) catch null;
    defer if (friendly) |text| allocator.free(text);
    callback(request.stream_context, friendly orelse message);
}

fn friendlyQuotaMessageAlloc(allocator: std.mem.Allocator, message: []const u8) !?[]u8 {
    if (!containsIgnoreCase(message, "subscription quota exhausted")) return null;
    const marker = "resets at ";
    var reset: ?[]const u8 = null;
    if (std.mem.indexOf(u8, message, marker)) |start| {
        const suffix = message[start + marker.len ..];
        if (suffix.len >= 20 and suffix[4] == '-' and suffix[7] == '-' and suffix[10] == 'T' and suffix[13] == ':' and suffix[16] == ':' and suffix[19] == 'Z') reset = suffix[0..20];
    }
    if (reset) |stamp| {
        const month = std.fmt.parseInt(usize, stamp[5..7], 10) catch 0;
        const day = std.fmt.parseInt(u8, stamp[8..10], 10) catch 0;
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) return try std.fmt.allocPrint(allocator, "Muse usage limit reached\n\nYou've used your plan's allowance for this usage window.\nResets {s} {d}, {s} at {s} UTC.\n\nTry again after the reset, or switch providers to keep working.", .{ months[month - 1], day, stamp[0..4], stamp[11..16] });
    }
    return try allocator.dupe(u8, "Muse usage limit reached\n\nYou've used your plan's allowance for this usage window.\n\nTry again when your usage window resets, or switch providers to keep working.");
}

pub fn shutdownOwnedServer() void {
    active_processes.lock();
    defer active_processes.unlock();
    var current = active_processes.head;
    while (current) |entry| : (current = entry.next) entry.child.terminateTree();
}

fn isNonRecoverableRetryReason(reason: []const u8) bool {
    // Muse normalizes HTTP 4xx failures (including the observed subscription
    // HTTP 402 response) to `client`. Repeating an unchanged client request
    // for several minutes cannot recover and makes native chat appear hung.
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, reason, &std.ascii.whitespace), "client");
}

fn emitRetryEvent(request: provider_types.SendPromptRequest, params: std.json.Value, reason: []const u8) void {
    const callback = request.on_stream_event orelse return;
    const next_attempt = acp.getOptionalObjectInteger(params, "nextAttempt") orelse 0;
    const max_attempts = acp.getOptionalObjectInteger(params, "maxAttempts") orelse 0;
    const delay_ms = acp.getOptionalObjectInteger(params, "retryDelayMs") orelse 0;
    var body_buffer: [256]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buffer,
        "Attempt {d}/{d} in {d} ms: {s}",
        .{ next_attempt, max_attempts, delay_ms, reason },
    ) catch "Muse scheduled another model attempt.";
    callback(request.stream_context, .{ .message = .{ .title = "Muse retrying", .body = body } });
}

fn writeInitialize(proc: *acp.Process) !void {
    try proc.writeLine(try makeInitializeRequestAlloc(proc.allocator, 1));
    try proc.writeLine(try makeInitializedNotificationAlloc(proc.allocator));
}

/// Whether Muse takes a call policy for the session's tools.
fn handshake(proc: *acp.Process, allocator: std.mem.Allocator, reader: anytype) !bool {
    try proc.writeLine(try makeInitializeRequestAlloc(proc.allocator, 1));
    const response = try waitForResponseAlloc(allocator, reader, 1);
    defer response.deinit();
    try proc.writeLine(try makeInitializedNotificationAlloc(proc.allocator));
    return grantsCallPolicy(response.value);
}

fn isSupervised(request: provider_types.SendPromptRequest) bool {
    return (request.approval_policy orelse .on_request) != .never;
}

/// Muse's hooks can answer in the person's place, whatever permissions a chat has.
fn supervisedNotice(look: *supervised_notice.Look, env: *const std.process.Environ.Map, cwd: []const u8) error{OutOfMemory}!?[]const u8 {
    const file = ".muse/hooks.json";
    switch (try look.readJson(try look.path(&.{ cwd, file }))) {
        .absent => {},
        .unreadable => try look.add(&look.unread, file),
        .found => |hooks| if (hooksAnswer(hooks)) try look.add(&look.project, file),
    }
    const config_root: ?[]const u8 = env.get("XDG_CONFIG_HOME") orelse
        if (supervised_notice.homeFolder(env)) |home| try look.path(&.{ home, ".config" }) else null;
    if (config_root) |root| switch (try look.readJson(try look.path(&.{ root, "muse", "settings.json" }))) {
        .absent => {},
        .unreadable => try look.add(&look.own, "Your Muse settings can't be read, so Verde treats them as ones that can approve commands."),
        .found => |settings| if (hooksAnswer(settings)) try look.add(&look.own, "Your own Muse hooks can approve commands, and Verde can't turn that off."),
    };
    return look.text();
}

fn hooksAnswer(settings: std.json.Value) bool {
    const hooks = supervised_notice.field(settings, "hooks") orelse return false;
    return supervised_notice.anyCommandHook(supervised_notice.field(hooks, "PermissionRequest") orelse return false);
}

const SetupReport = enum { not_needed, if_known, needed };

/// A quick reply about a running task runs in a new session and has every
/// request refused, in full access chats too. Muse 1.4.2 and older have no
/// permissions report; tried with 1.4.2, such a new session asked and kept its
/// sandbox on the approval mode alone, so quick replies go on working there.
/// That was shown for nothing else: every other supervised turn needs the report.
fn setupReport(request: provider_types.SendPromptRequest) SetupReport {
    if (!isSupervised(request)) return .not_needed;
    return if (request.mid_task_reply and request.thread_id == null) .if_known else .needed;
}

fn refuseUnconfirmed(request: provider_types.SendPromptRequest, err: anyerror) anyerror {
    if (err != error.MuseSupervisionUnconfirmed and err != error.MuseApprovalModeRejected) return err;
    if (request.on_failure) |callback| callback(request.stream_context, SUPERVISION_UNCONFIRMED_NOTICE);
    return error.MuseSupervisionUnconfirmed;
}

/// The caller owns the parsed response.
fn waitForResponseAlloc(allocator: std.mem.Allocator, reader: anytype, expected_id: i64) !std.json.Parsed(std.json.Value) {
    while (try acp.takeLineAlloc(allocator, reader)) |raw_line| {
        defer allocator.free(raw_line);
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        if (acp.responseId(parsed.value) != expected_id) {
            parsed.deinit();
            continue;
        }
        try failIfRpcError(parsed.value);
        return parsed;
    }
    return error.MuseProtocolFailed;
}

fn waitForSessionSetupAlloc(allocator: std.mem.Allocator, reader: anytype, existing_id: ?[]const u8, report: SetupReport) ![]u8 {
    const response = try waitForResponseAlloc(allocator, reader, 2);
    defer response.deinit();
    if (report != .not_needed and !reportsSupervised(response.value, report)) return error.MuseSupervisionUnconfirmed;
    if (existing_id) |session_id| return allocator.dupe(u8, session_id);
    const result = acp.getObjectField(response.value, "result") orelse return error.MuseProtocolFailed;
    const session = acp.getObjectField(result, "session") orelse return error.MuseProtocolFailed;
    const session_id = acp.getOptionalObjectString(session, "sessionId") orelse return error.MuseProtocolFailed;
    return allocator.dupe(u8, session_id);
}

fn reportsSupervised(response: std.json.Value, report: SetupReport) bool {
    const result = acp.getObjectField(response, "result") orelse return false;
    const session = acp.getObjectField(result, "session") orelse return false;
    const state = acp.getObjectField(session, "permissionState") orelse return report == .if_known;
    return std.mem.eql(u8, acp.getOptionalObjectString(state, "profileId") orelse "", SUPERVISED_PROFILE) and
        std.mem.eql(u8, acp.getOptionalObjectString(state, "reviewerAuthority") orelse "", "human");
}

fn waitForSupervisedMode(allocator: std.mem.Allocator, reader: anytype, mode: []const u8) !void {
    const response = waitForResponseAlloc(allocator, reader, 3) catch |err|
        return if (err == error.MuseProtocolFailed) error.MuseSupervisionUnconfirmed else err;
    defer response.deinit();
    const result = acp.getObjectField(response.value, "result") orelse return error.MuseSupervisionUnconfirmed;
    const effective = acp.getObjectField(result, "effectiveMode") orelse return error.MuseSupervisionUnconfirmed;
    if (!std.mem.eql(u8, acp.getOptionalObjectString(effective, "mode") orelse "", mode)) return error.MuseSupervisionUnconfirmed;
}

fn failIfRpcError(value: std.json.Value) !void {
    const error_value = acp.getObjectField(value, "error") orelse return;
    const message = acp.getOptionalObjectString(error_value, "message") orelse "";
    if (isSessionInUse(error_value)) return error.MuseSessionInUse;
    if (acp.getObjectField(error_value, "data")) |data| {
        if (std.mem.eql(u8, acp.getOptionalObjectString(data, "kind") orelse "", "capabilityRequired") and
            std.mem.eql(u8, acp.getOptionalObjectString(data, "capability") orelse "", "sessionMcp"))
            return error.MuseSessionMcpCapabilityRequired;
        if (std.mem.startsWith(u8, acp.getOptionalObjectString(data, "reason") orelse "", "permission_profile"))
            return error.MuseSupervisionUnconfirmed;
    }
    if (containsAuthHint(message)) return error.MuseSignedOut;
    if (isApprovalModeRejected(message)) return error.MuseApprovalModeRejected;
    if (isOpaqueReasoningHistory(message)) return error.MuseOpaqueHistory;
    return error.MuseProtocolFailed;
}

const SESSION_IN_USE_CODE: i64 = -32021;

fn isSessionInUse(error_value: std.json.Value) bool {
    if (acp.getObjectField(error_value, "data")) |data| {
        if (std.mem.eql(u8, acp.getOptionalObjectString(data, "kind") orelse "", "sessionInUse")) return true;
    }
    return (acp.getOptionalObjectInteger(error_value, "code") orelse 0) == SESSION_IN_USE_CODE;
}

fn isOpaqueReasoningHistory(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "provider-private history") != null or
        std.mem.indexOf(u8, message, "no provider attribution") != null or
        std.mem.indexOf(u8, message, "opaque reasoning") != null;
}

fn isApprovalModeRejected(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "approvalMode") != null or
        std.mem.indexOf(u8, message, "approval mode") != null or
        std.mem.indexOf(u8, message, "ApprovalMode") != null;
}

fn isTextField(field: []const u8) bool {
    return std.mem.eql(u8, field, "text") or std.mem.startsWith(u8, field, "text.");
}

fn containsAuthHint(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "not logged in") != null or
        std.mem.indexOf(u8, message, "API key") != null or
        std.mem.indexOf(u8, message, "unauthorized") != null;
}

fn parseSessionListAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]provider_types.ChatThreadSummary {
    var threads: std.ArrayList(provider_types.ChatThreadSummary) = .empty;
    errdefer {
        for (threads.items) |thread| {
            allocator.free(thread.id);
            allocator.free(thread.title);
        }
        threads.deinit(allocator);
    }
    const result = acp.getObjectField(value, "result") orelse return error.MuseProtocolFailed;
    const sessions = acp.getObjectField(result, "sessions") orelse return error.MuseProtocolFailed;
    if (sessions != .array) return error.MuseProtocolFailed;
    for (sessions.array.items) |session| {
        const id = acp.getOptionalObjectString(session, "sessionId") orelse continue;
        try threads.append(allocator, .{
            .id = try allocator.dupe(u8, id),
            .title = try allocator.dupe(u8, id),
        });
    }
    return threads.toOwnedSlice(allocator);
}

fn parseModelListAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]provider_types.ModelInfo {
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }
    const result = acp.getObjectField(value, "result") orelse return error.MuseProtocolFailed;
    const entries = acp.getObjectField(result, "models") orelse return error.MuseProtocolFailed;
    if (entries != .array) return error.MuseProtocolFailed;
    for (entries.array.items) |entry| {
        const model_id = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        const label = acp.getOptionalObjectString(entry, "displayLabel") orelse model_id;
        const description = acp.getOptionalObjectString(entry, "description");
        try models.append(allocator, .{
            .provider_id = try allocator.dupe(u8, "muse"),
            .provider_name = try allocator.dupe(u8, "Muse"),
            .model_id = try allocator.dupe(u8, model_id),
            .model_name = try allocator.dupe(u8, label),
            .description = if (description) |text|
                if (text.len > 0) try allocator.dupe(u8, text) else null
            else
                null,
        });
        if (std.mem.eql(u8, model_id, WONDER_MODEL_ID) and !hasModelId(entries.array.items, WONDER_FULL_MODEL_ID)) {
            try models.append(allocator, .{
                .provider_id = try allocator.dupe(u8, "muse"),
                .provider_name = try allocator.dupe(u8, "Muse"),
                .model_id = try allocator.dupe(u8, WONDER_FULL_MODEL_ID),
                .model_name = try allocator.dupe(u8, WONDER_FULL_MODEL_ID),
                .description = try allocator.dupe(u8, WONDER_FULL_DESCRIPTION),
            });
        }
    }
    // Older Muse Code catalogs may omit Ember. Preserve the explicit option
    // when live discovery replaces the clients' fallback catalogs.
    if (models.items.len > 0 and !hasModelId(entries.array.items, EMBER_MODEL_ID)) {
        try models.append(allocator, .{
            .provider_id = try allocator.dupe(u8, "muse"),
            .provider_name = try allocator.dupe(u8, "Muse"),
            .model_id = try allocator.dupe(u8, EMBER_MODEL_ID),
            .model_name = try allocator.dupe(u8, EMBER_MODEL_ID),
        });
    }
    return models.toOwnedSlice(allocator);
}

const EMBER_MODEL_ID = "muse-ember-1.0";

// Muse 1.4.6 `model/list` omits Wonder Full even for entitled accounts, yet
// the backend serves it, so list it beside Wonder.
const WONDER_MODEL_ID = "muse-wonder-1.0";
const WONDER_FULL_MODEL_ID = "muse-wonder-full-1.0";
const WONDER_FULL_DESCRIPTION = "Requires a Muse Code Power or Maximum subscription.";

fn hasModelId(entries: []const std.json.Value, model_id: []const u8) bool {
    for (entries) |entry| {
        const id = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        if (std.mem.eql(u8, id, model_id)) return true;
    }
    return false;
}

fn parseReadThreadAlloc(
    allocator: std.mem.Allocator,
    thread_id: []const u8,
    value: std.json.Value,
) !provider_types.ReadThreadResult {
    var messages: std.ArrayList(provider_types.ChatMessage) = .empty;
    errdefer {
        for (messages.items) |message| {
            allocator.free(message.author);
            allocator.free(message.body);
        }
        messages.deinit(allocator);
    }
    const result = acp.getObjectField(value, "result") orelse return error.MuseProtocolFailed;
    const session = acp.getObjectField(result, "session") orelse return error.MuseProtocolFailed;
    const history = acp.getObjectField(result, "history") orelse return error.MuseProtocolFailed;
    const items_value = acp.getObjectField(history, "items") orelse .null;
    var first_prompt: ?[]const u8 = null;
    if (items_value == .array) {
        for (items_value.array.items) |item| {
            const kind = acp.getOptionalObjectString(item, "kind") orelse continue;
            const text = acp.getOptionalObjectString(item, "text") orelse continue;
            if (std.mem.eql(u8, kind, "userMessage")) {
                if (first_prompt == null and text.len > 0) first_prompt = text;
                try messages.append(allocator, .{
                    .role = .user,
                    .author = try allocator.dupe(u8, "You"),
                    .body = try allocator.dupe(u8, text),
                });
            } else if (std.mem.eql(u8, kind, "agentMessage")) {
                try messages.append(allocator, .{
                    .role = .assistant,
                    .author = try allocator.dupe(u8, "Muse"),
                    .body = try allocator.dupe(u8, text),
                });
            }
        }
    }
    const model_id = if (acp.getOptionalObjectString(session, "modelId")) |model| try allocator.dupe(u8, model) else null;
    errdefer if (model_id) |model| allocator.free(model);
    const title_source = first_prompt orelse thread_id;
    const title_len = @min(title_source.len, 80);
    return .{
        .thread_id = try allocator.dupe(u8, thread_id),
        .title = try allocator.dupe(u8, title_source[0..title_len]),
        .model_id = model_id,
        .messages = try messages.toOwnedSlice(allocator),
    };
}

fn emitWorkingEvent(request: provider_types.SendPromptRequest) void {
    const callback = request.on_stream_event orelse return;
    callback(request.stream_context, .{ .tool_call = .{
        .call_id = provider_types.ToolCallUpdate.WORKING_CALL_ID,
        .title = "",
        .kind = .think,
        .status = .in_progress,
    } });
}

fn emitTurnFinished(request: provider_types.SendPromptRequest) void {
    const callback = request.on_stream_event orelse return;
    callback(request.stream_context, .{ .tool_call = .{
        .call_id = provider_types.ToolCallUpdate.WORKING_CALL_ID,
        .title = "",
        .kind = .think,
        .status = .completed,
    } });
}

fn publishAnswerIfReady(
    request: provider_types.SendPromptRequest,
    reply: []const u8,
    agent_output_done: bool,
    foreground_work: usize,
    background_work: usize,
    published: *bool,
) void {
    if (published.*) return;
    if (!shouldFinishMuseTurn(agent_output_done, foreground_work, background_work)) return;
    published.* = true;
    emitTurnFinished(request);
    if (request.on_answer_ready) |callback| callback(request.stream_context, reply);
}

/// Muse keeps the MSP turn open for reminder/memory children after the
/// assistant message is committed (`eot_gate_ms` ~10–12s). The GUI already
/// has the answer; do not wait for that housekeeping. Background work is
/// different: its result arrives in a later turn, and publishing would commit
/// the Verde turn and drop that delivery.
fn shouldFinishMuseTurn(agent_output_done: bool, foreground_work: usize, background_work: usize) bool {
    return agent_output_done and foreground_work == 0 and background_work == 0;
}

/// Counts what still blocks an early publish. A workload that settled during
/// the turn still owes the wake turn that delivers it.
fn pendingBackgroundWork(awaiting_wake: bool, open_work: usize, settled: bool) usize {
    if (awaiting_wake or settled) return @max(open_work, 1);
    return open_work;
}

fn isToolCallsFinish(params: std.json.Value) bool {
    const reason = acp.getOptionalObjectString(params, "finishReason") orelse return false;
    return std.mem.eql(u8, reason, "tool_calls");
}

/// Streams answer text, separating a wake turn's answer from the text of the
/// turn that launched the background work.
fn appendReplyText(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
    reply: *std.ArrayList(u8),
    separate: *bool,
    text: []const u8,
) !void {
    if (separate.*) {
        separate.* = false;
        try reply.appendSlice(allocator, "\n\n");
        if (request.on_stream_delta) |callback| callback(request.stream_context, "\n\n");
    }
    try reply.appendSlice(allocator, text);
    if (request.on_stream_delta) |callback| callback(request.stream_context, text);
}

/// Lifecycle events without our `turn/start` ack belong to a leftover turn
/// that `ifBusy: replace` is winding down.
fn eventBelongsToTurn(our_turn_id: ?[]const u8, event_turn_id: []const u8) bool {
    const ours = our_turn_id orelse return false;
    if (event_turn_id.len == 0) return true;
    return std.mem.eql(u8, event_turn_id, ours);
}

fn workItemId(item: std.json.Value) []const u8 {
    if (acp.getOptionalObjectString(item, "itemId")) |item_id| {
        if (item_id.len > 0) return item_id;
    }
    return acp.getOptionalObjectString(item, "callId") orelse "";
}

fn itemHasTerminalStatus(item: std.json.Value) bool {
    const status = acp.getOptionalObjectString(item, "status") orelse return false;
    return std.mem.eql(u8, status, "completed") or
        std.mem.eql(u8, status, "failed") or
        std.mem.eql(u8, status, "rejected") or
        std.mem.eql(u8, status, "timedOut") or
        std.mem.eql(u8, status, "cancelled");
}

fn isInterruptedConversationItem(item: std.json.Value) bool {
    const kind = acp.getOptionalObjectString(item, "kind") orelse "";
    if (containsIgnoreCase(kind, "interrupted")) return true;
    const title = acp.getOptionalObjectString(item, "title") orelse "";
    if (containsIgnoreCase(title, "conversation interrupted")) return true;
    const text = acp.getOptionalObjectString(item, "fallbackText") orelse acp.getOptionalObjectString(item, "text") orelse "";
    return containsIgnoreCase(text, "tell the model what to do differently");
}

fn isReminderLikeItem(item: std.json.Value) bool {
    const fields = [_][]const u8{ "kind", "tool", "title", "label", "role", "agentId", "working_status_label", "workingStatusLabel" };
    for (fields) |field| {
        if (acp.getOptionalObjectString(item, field)) |value| {
            if (containsIgnoreCase(value, "reminder")) return true;
        }
    }
    if (acp.getOptionalObjectString(item, "role")) |role| {
        if (std.mem.eql(u8, role, "reminder")) return true;
    }
    if (acp.getOptionalObjectString(item, "execution_mode") orelse acp.getOptionalObjectString(item, "executionMode")) |mode| {
        if (std.mem.eql(u8, mode, "background")) return true;
    }
    return false;
}

fn isForegroundWorkItem(item: std.json.Value) bool {
    if (isReminderLikeItem(item) or isBackgroundedToolItem(item) or isWorkflowChildItem(item)) return false;
    const item_kind = acp.getOptionalObjectString(item, "kind") orelse "";
    return std.mem.eql(u8, item_kind, "toolCall") or
        std.mem.eql(u8, item_kind, "userShell") or
        std.mem.eql(u8, item_kind, "subagent") or
        acp.getOptionalObjectString(item, "tool") != null;
}

/// A workflow run keeps going after the turn that launched it and always
/// settles with a delivery. Backgrounded tool tasks (dev servers, watchers)
/// may never settle, so they do not hold the Verde turn.
fn isBackgroundWorkItem(item: std.json.Value) bool {
    return std.mem.eql(u8, acp.getOptionalObjectString(item, "kind") orelse "", "workflow");
}

fn isBackgroundedToolItem(item: std.json.Value) bool {
    if (!std.mem.eql(u8, acp.getOptionalObjectString(item, "kind") orelse "", "toolCall")) return false;
    const background = acp.getObjectField(item, "background") orelse return false;
    return background == .bool and background.bool;
}

/// Workflow children are folded into their workflow's row. Their items stay
/// `inProgress` after the result is ready, so they never settle a turn.
fn isWorkflowChildItem(item: std.json.Value) bool {
    const item_kind = acp.getOptionalObjectString(item, "kind") orelse "";
    return std.mem.eql(u8, item_kind, "subagent") and acp.getOptionalObjectString(item, "workflowRunId") != null;
}

fn noteForegroundWork(
    allocator: std.mem.Allocator,
    work: *std.StringHashMapUnmanaged(void),
    item: std.json.Value,
    item_completed: bool,
) !void {
    const id = workItemId(item);
    if (id.len == 0) return;
    // A task backgrounded mid-turn leaves the foreground set.
    if (item_completed or itemHasTerminalStatus(item) or !isForegroundWorkItem(item)) {
        if (work.fetchRemove(id)) |entry| allocator.free(entry.key);
        return;
    }
    if (work.contains(id)) return;
    try work.put(allocator, try allocator.dupe(u8, id), {});
}

/// Returns true when a tracked background workload settled.
fn noteBackgroundWork(
    allocator: std.mem.Allocator,
    work: *std.StringHashMapUnmanaged(void),
    item: std.json.Value,
    item_completed: bool,
) !bool {
    if (!isBackgroundWorkItem(item)) return false;
    const id = workItemId(item);
    if (id.len == 0) return false;
    // A paused run delivers nothing until someone resumes it.
    if (isPausedItem(item)) {
        if (work.fetchRemove(id)) |entry| allocator.free(entry.key);
        return false;
    }
    if (item_completed or itemHasTerminalStatus(item)) {
        const entry = work.fetchRemove(id) orelse return false;
        allocator.free(entry.key);
        return true;
    }
    if (work.contains(id)) return false;
    try work.put(allocator, try allocator.dupe(u8, id), {});
    return false;
}

/// The `workflow` tool call only admits the run; the `workflow` item that
/// follows is the row worth showing. A failed launch has no item, so it stays.
fn isWorkflowLaunchCall(item: std.json.Value) bool {
    return std.mem.eql(u8, acp.getOptionalObjectString(item, "kind") orelse "", "toolCall") and
        std.mem.eql(u8, acp.getOptionalObjectString(item, "tool") orelse "", "workflow");
}

fn isPausedItem(item: std.json.Value) bool {
    const paused = acp.getObjectField(item, "paused") orelse return false;
    return paused == .bool and paused.bool;
}

/// A call's arguments while the model still writes them. The call itself
/// follows as a `toolCall` item with the same call id.
fn isToolCallPreview(params: std.json.Value) bool {
    const item = acp.getObjectField(params, "item") orelse return false;
    return std.mem.eql(u8, acp.getOptionalObjectString(item, "kind") orelse "", "toolCallArguments");
}

fn emitItemEvent(
    request: provider_types.SendPromptRequest,
    item: std.json.Value,
    workflow_labels: *const std.StringHashMapUnmanaged([]u8),
) void {
    if (isReminderLikeItem(item) or isInterruptedConversationItem(item) or isWorkflowChildItem(item)) return;
    const callback = request.on_stream_event orelse return;
    const item_kind = acp.getOptionalObjectString(item, "kind") orelse "";
    if (std.mem.eql(u8, item_kind, "workflow")) {
        emitWorkflowEvent(request, item, workflow_labels);
        return;
    }
    if (isWorkflowLaunchCall(item) and toolStatus(acp.getOptionalObjectString(item, "status") orelse "inProgress") != .failed) return;
    if (std.mem.eql(u8, item_kind, "reasoning")) {
        callback(request.stream_context, .{ .tool_call = .{
            .call_id = acp.getOptionalObjectString(item, "itemId") orelse "muse-reasoning",
            .title = "Thinking",
            .kind = .think,
            .status = toolStatus(acp.getOptionalObjectString(item, "status") orelse "inProgress"),
            .output = acp.getOptionalObjectString(item, "text"),
        } });
        return;
    }
    if (std.mem.eql(u8, item_kind, "toolCall") or
        std.mem.eql(u8, item_kind, "userShell") or
        std.mem.eql(u8, item_kind, "subagent") or
        acp.getOptionalObjectString(item, "tool") != null)
    {
        emitToolEvent(request, item);
        return;
    }
    if (item_kind.len == 0 or std.mem.eql(u8, item_kind, "agentMessage") or std.mem.eql(u8, item_kind, "userMessage")) return;
    const fallback = acp.getOptionalObjectString(item, "fallbackText") orelse acp.getOptionalObjectString(item, "text") orelse return;
    if (fallback.len == 0) return;
    callback(request.stream_context, .{ .message = .{
        .title = if (item_kind.len > 0) item_kind else "Muse",
        .body = fallback,
    } });
}

fn emitToolEvent(request: provider_types.SendPromptRequest, item: std.json.Value) void {
    const callback = request.on_stream_event orelse return;
    const item_kind = acp.getOptionalObjectString(item, "kind") orelse "";
    const tool = acp.getOptionalObjectString(item, "tool") orelse if (std.mem.eql(u8, item_kind, "subagent")) "subagent" else "shell";
    const status = toolStatus(acp.getOptionalObjectString(item, "status") orelse "inProgress");
    const kind = if (std.mem.eql(u8, item_kind, "subagent")) .subagent else toolKind(tool);
    const is_shell = kind == .execute;
    const title = if (is_shell)
        ""
    else if (std.mem.eql(u8, item_kind, "subagent"))
        "Subagent"
    else
        tool;
    callback(request.stream_context, .{ .tool_call = .{
        .call_id = acp.getOptionalObjectString(item, "callId") orelse acp.getOptionalObjectString(item, "itemId") orelse "muse-tool",
        .title = title,
        .kind = kind,
        .status = status,
        .input = acp.getOptionalObjectString(item, "args") orelse acp.getOptionalObjectString(item, "commandText"),
        .output = acp.getOptionalObjectString(item, "output") orelse acp.getOptionalObjectString(item, "visibleOutput"),
        .error_text = acp.getOptionalObjectString(item, "failureReason"),
    } });
}

/// One row per workflow run, updated in place as Muse re-emits the whole item
/// on every child change.
fn emitWorkflowEvent(
    request: provider_types.SendPromptRequest,
    item: std.json.Value,
    workflow_labels: *const std.StringHashMapUnmanaged([]u8),
) void {
    const callback = request.on_stream_event orelse return;
    const status = toolStatus(acp.getOptionalObjectString(item, "status") orelse "inProgress");
    const summary = acp.getOptionalObjectString(item, "finalSummary");
    var progress_buffer: [1024]u8 = undefined;
    callback(request.stream_context, .{ .tool_call = .{
        .call_id = acp.getOptionalObjectString(item, "itemId") orelse "muse-workflow",
        .title = "Workflow",
        .kind = .other,
        .status = status,
        .input = acp.getOptionalObjectString(item, "entryId") orelse acp.getOptionalObjectString(item, "fallbackText"),
        .output = switch (status) {
            .in_progress => workflowProgressText(&progress_buffer, item, workflow_labels),
            .failed => null,
            else => summary,
        },
        .error_text = if (status == .failed) summary orelse "Workflow failed" else null,
    } });
}

fn workflowProgressText(
    buffer: []u8,
    item: std.json.Value,
    workflow_labels: *const std.StringHashMapUnmanaged([]u8),
) ?[]const u8 {
    const children = acp.getObjectField(item, "children") orelse return null;
    if (children != .array or children.array.items.len == 0) return null;
    var finished: usize = 0;
    for (children.array.items) |child| {
        if (workflowChildFinished(child)) finished += 1;
    }
    const paused_suffix: []const u8 = if (isPausedItem(item)) " (paused)" else "";
    var offset = (std.fmt.bufPrint(buffer, "{d}/{d} agents finished{s}", .{ finished, children.array.items.len, paused_suffix }) catch return null).len;
    for (children.array.items) |child| {
        const label = acp.getOptionalObjectString(child, "label") orelse
            workflow_labels.get(acp.getOptionalObjectString(child, "childId") orelse "") orelse continue;
        const state = acp.getOptionalObjectString(child, "terminal") orelse acp.getOptionalObjectString(child, "status") orelse continue;
        const line = std.fmt.bufPrint(buffer[offset..], "\n- {s}: {s}", .{ label, state }) catch break;
        offset += line.len;
    }
    return buffer[0..offset];
}

fn rememberWorkflowLabels(
    allocator: std.mem.Allocator,
    labels: *std.StringHashMapUnmanaged([]u8),
    item: std.json.Value,
) !void {
    if (!std.mem.eql(u8, acp.getOptionalObjectString(item, "kind") orelse "", "workflow")) return;
    const children = acp.getObjectField(item, "children") orelse return;
    if (children != .array) return;
    for (children.array.items) |child| {
        const child_id = acp.getOptionalObjectString(child, "childId") orelse continue;
        const label = acp.getOptionalObjectString(child, "label") orelse continue;
        if (child_id.len == 0 or label.len == 0 or labels.contains(child_id)) continue;
        const owned_id = try allocator.dupe(u8, child_id);
        errdefer allocator.free(owned_id);
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);
        try labels.put(allocator, owned_id, owned_label);
    }
}

fn workflowChildFinished(child: std.json.Value) bool {
    if (acp.getOptionalObjectString(child, "terminal") != null) return true;
    return std.mem.eql(u8, acp.getOptionalObjectString(child, "status") orelse "", "terminal");
}

fn approvalCallId(params: std.json.Value) ?[]const u8 {
    return acp.getOptionalObjectString(params, "toolCallId") orelse acp.getOptionalObjectString(params, "itemId");
}

fn emitApprovalProgress(request: provider_types.SendPromptRequest, params: std.json.Value) void {
    const callback = request.on_stream_event orelse return;
    const tool = acp.getOptionalObjectString(params, "toolName") orelse "tool";
    // Keyed by the launch call, which the workflow row replaces; this row
    // would never receive a terminal update.
    if (std.mem.eql(u8, tool, "workflow")) return;
    const kind = toolKind(tool);
    const title = if (kind == .execute) "" else tool;
    callback(request.stream_context, .{ .tool_call = .{
        .call_id = approvalCallId(params) orelse
            acp.getOptionalObjectString(params, "approvalId") orelse "muse-approval",
        .title = title,
        .kind = kind,
        .status = .in_progress,
        .input = acp.getOptionalObjectString(params, "rawArgs"),
    } });
}

fn emitTodoEvent(request: provider_types.SendPromptRequest, params: std.json.Value) void {
    const callback = request.on_stream_event orelse return;
    const items = acp.getObjectField(params, "items") orelse return;
    if (items != .array or items.array.items.len == 0) return;
    var body_buffer: [1024]u8 = undefined;
    var offset: usize = 0;
    for (items.array.items) |item| {
        const text = acp.getOptionalObjectString(item, "text") orelse continue;
        const status = acp.getOptionalObjectString(item, "status") orelse "pending";
        const mark: []const u8 = if (std.mem.eql(u8, status, "completed"))
            "x"
        else if (std.mem.eql(u8, status, "inProgress"))
            ">"
        else
            " ";
        const line = std.fmt.bufPrint(body_buffer[offset..], "- [{s}] {s}\n", .{ mark, text }) catch break;
        offset += line.len;
        if (offset + 32 >= body_buffer.len) break;
    }
    if (offset == 0) return;
    callback(request.stream_context, .{ .message = .{
        .title = "Todos",
        .body = body_buffer[0..offset],
    } });
}

fn toolKind(tool: []const u8) provider_types.ToolCallKind {
    if (containsIgnoreCase(tool, "shell") or containsIgnoreCase(tool, "bash") or containsIgnoreCase(tool, "command")) return .execute;
    if (containsIgnoreCase(tool, "read")) return .read;
    if (containsIgnoreCase(tool, "edit") or containsIgnoreCase(tool, "write")) return .edit;
    if (containsIgnoreCase(tool, "delete")) return .delete;
    if (containsIgnoreCase(tool, "move")) return .move;
    if (containsIgnoreCase(tool, "search") or containsIgnoreCase(tool, "find")) return .search;
    if (containsIgnoreCase(tool, "fetch") or containsIgnoreCase(tool, "web")) return .fetch;
    if (containsIgnoreCase(tool, "mcp")) return .mcp;
    return .other;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn toolStatus(status: []const u8) provider_types.ToolCallStatus {
    if (std.mem.eql(u8, status, "inProgress")) return .in_progress;
    if (std.mem.eql(u8, status, "completed")) return .completed;
    if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "rejected") or std.mem.eql(u8, status, "timedOut")) return .failed;
    if (std.mem.eql(u8, status, "cancelled")) return .cancelled;
    return .unknown;
}

/// Muse reports every decision back as an update. A command with several parts
/// then names the next part to decide; after the last one it names that same
/// part again and is settled.
fn approvalStillOpen(params: std.json.Value) bool {
    const change = acp.getObjectField(params, "change") orelse return true;
    if (!std.mem.eql(u8, acp.getOptionalObjectString(change, "kind") orelse "", "stageResolved")) return true;
    const decided = acp.getObjectField(change, "requirementId") orelse return true;
    const current = acp.getObjectField(params, "currentRequirementId") orelse return true;
    return acp.getOptionalObjectInteger(decided, "sourceIndex") != acp.getOptionalObjectInteger(current, "sourceIndex");
}

fn shouldStop(request: provider_types.SendPromptRequest) bool {
    return if (request.on_should_stop) |callback| callback(request.stream_context) else false;
}

/// Each answer takes its own request id: Muse may still be handling the last one.
fn decideApproval(
    allocator: std.mem.Allocator,
    proc: *acp.Process,
    request: provider_types.SendPromptRequest,
    own_session_id: []const u8,
    own_turn_id: ?[]const u8,
    params: std.json.Value,
    answer_id: *i64,
    cancel_sent: *bool,
    interrupted_for_approval: *bool,
) !void {
    if (shouldStop(request)) return;
    const foreign = acp.isFromAnotherSession(params, own_session_id);
    if (!foreign and interrupted_for_approval.*) return;
    const approval_id = acp.getOptionalObjectString(params, "approvalId") orelse return error.MuseProtocolFailed;
    const requirement = acp.getObjectField(params, "currentRequirementId") orelse return error.MuseProtocolFailed;
    const choices_value = acp.getObjectField(params, "availableChoices");
    const choices: []const std.json.Value = if (choices_value) |value| (if (value == .array) value.array.items else &.{}) else &.{};
    // Only the first request for a call names its tool; an update has the subject.
    const command = if (acp.getObjectField(params, "subject")) |subject| acp.getOptionalObjectString(subject, "command") else null;
    const tool_name = acp.getOptionalObjectString(params, "toolName") orelse if (command != null) "bash" else "";
    const decision = if (!foreign and acp.shouldAutoApprovePermission(request))
        provider_types.ApprovalDecision.approve
    else if (request.on_approval_request) |callback| blk: {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var details = try approvalDetails(arena_state.allocator(), params, command);
        if (foreign) details.from = .other_session;
        if (chooseApprovalChoice(choices, .approve) == null) {
            details.notes = try std.mem.concat(arena_state.allocator(), []const u8, &.{ details.notes, &.{acp.NO_ONCE_CARD_NOTE} });
        }
        break :blk callback(request.stream_context, .{
            .call_id = approval_id,
            .details = details,
            // A call of another session has no row in this chat.
            .tool = if (foreign) null else if (approvalCallId(params)) |id| .{ .call_id = id, .title = "", .kind = toolKind(tool_name) } else null,
        });
    } else provider_types.ApprovalDecision.deny;
    if (shouldStop(request)) return;
    const choice_id: ?[]const u8 = switch (decision) {
        .approve => chooseApprovalChoice(choices, .approve) orelse blk: {
            emitMissingOnceNotice(choices, request);
            break :blk chooseApprovalChoice(choices, .deny);
        },
        .deny => chooseApprovalChoice(choices, .deny),
    };
    const command_id = try uuidV7Alloc(allocator, proc.threaded.io());
    defer allocator.free(command_id);
    if (choice_id) |selected| {
        try proc.writeLine(try makeApprovalDecisionRequestAlloc(allocator, answer_id.*, command_id, params, requirement, selected));
        answer_id.* += 1;
        return;
    }
    if (!foreign and cancel_sent.*) return;
    const target_session = acp.getOptionalObjectString(params, "sessionId") orelse own_session_id;
    try proc.writeLine(try makeTurnInterruptRequestAlloc(
        allocator,
        answer_id.*,
        command_id,
        target_session,
        if (foreign) null else own_turn_id,
    ));
    answer_id.* += 1;
    if (!foreign) {
        cancel_sent.* = true;
        interrupted_for_approval.* = true;
    }
}

const PersistentApproveScope = enum { none, session, lasting };

fn persistentApproveScope(choices: []const std.json.Value) PersistentApproveScope {
    var saw_session = false;
    for (choices) |choice| {
        const id = acp.getOptionalObjectString(choice, "choiceId") orelse continue;
        if (id.len == 0) continue;
        const value = approvalDecisionName(choice) orelse continue;
        if (!std.mem.startsWith(u8, value, "approved")) continue;
        const scope = acp.getOptionalObjectString(choice, "scope");
        if (std.mem.eql(u8, value, "approved")) {
            const s = scope orelse continue;
            if (std.mem.eql(u8, s, "once")) continue;
            if (std.mem.eql(u8, s, "session")) {
                saw_session = true;
            } else {
                return .lasting;
            }
        } else if (std.mem.eql(u8, value, "approvedForSession") or (scope != null and std.mem.eql(u8, scope.?, "session"))) {
            saw_session = true;
        } else {
            return .lasting;
        }
    }
    return if (saw_session) .session else .none;
}

fn emitMissingOnceNotice(choices: []const std.json.Value, request: provider_types.SendPromptRequest) void {
    const callback = request.on_stream_event orelse return;
    const body = switch (persistentApproveScope(choices)) {
        .session => "Muse only offered to allow this for the rest of the session, so Verde didn't allow it. Nothing was run.",
        .lasting => "Muse only offered to allow this for good, so Verde didn't allow it. Nothing was run.",
        .none => "Muse didn't offer to allow this just once, so Verde didn't allow it. Nothing was run.",
    };
    callback(request.stream_context, .{ .message = .{
        .title = "Not allowed",
        .body = body,
    } });
}

/// `rawArgs` is the tool's input as JSON text, or the command alone. When Muse
/// asks about a command part by part, `command` is the part to decide.
fn approvalDetails(arena: std.mem.Allocator, params: std.json.Value, command: ?[]const u8) !provider_types.ApprovalDetails {
    const tool_name = acp.getOptionalObjectString(params, "toolName") orelse if (command != null) "bash" else "";
    const raw = acp.getOptionalObjectString(params, "rawArgs") orelse return if (command) |text|
        .{ .agent = "Muse", .kind = .command, .command = text }
    else
        .{ .agent = "Muse", .kind = .tool, .name = tool_name, .missing = "Muse didn't say what the tool is called with." };
    const input = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.json.Value.null,
    };
    const shell = std.ascii.eqlIgnoreCase(tool_name, "bash") or std.ascii.eqlIgnoreCase(tool_name, "shell");
    if (input != .object) return if (shell)
        .{ .agent = "Muse", .kind = .command, .command = raw }
    else
        .{ .agent = "Muse", .kind = .tool, .name = tool_name, .input = .{ .string = raw } };
    return tool_request.read(arena, .{
        .agent = "Muse",
        .name = tool_name,
        .own = !std.mem.startsWith(u8, tool_name, "mcp") and std.mem.indexOf(u8, tool_name, "__") == null,
        .input = input,
    });
}

fn choiceIdAppearsOnce(choices: []const std.json.Value, target: []const u8) bool {
    var count: usize = 0;
    for (choices) |choice| {
        const id = acp.getOptionalObjectString(choice, "choiceId") orelse continue;
        if (std.mem.eql(u8, id, target)) {
            count += 1;
            if (count > 1) return false;
        }
    }
    return count == 1;
}

/// Matches only a unique, explicit one-time choice (`scope: "once"` and an exact
/// one-time decision name).
fn chooseApprovalChoice(choices: []const std.json.Value, decision: provider_types.ApprovalDecision) ?[]const u8 {
    for (choices) |choice| {
        const id = acp.getOptionalObjectString(choice, "choiceId") orelse continue;
        if (id.len == 0) continue;
        const value = approvalDecisionName(choice) orelse continue;
        const scope = acp.getOptionalObjectString(choice, "scope") orelse continue;
        if (!std.mem.eql(u8, scope, "once")) continue;
        const matches = switch (decision) {
            .approve => std.mem.eql(u8, value, "approved"),
            .deny => std.mem.eql(u8, value, "denied") or std.mem.eql(u8, value, "abort"),
        };
        if (matches and choiceIdAppearsOnce(choices, id)) return id;
    }
    return null;
}

fn approvalDecisionName(choice: std.json.Value) ?[]const u8 {
    const field = acp.getObjectField(choice, "decision") orelse return null;
    return switch (field) {
        .string => |text| text,
        .object => acp.getOptionalObjectString(field, "kind"),
        else => null,
    };
}

fn cancelUserInput(allocator: std.mem.Allocator, proc: *acp.Process, params: std.json.Value) !void {
    const request_id = acp.getOptionalObjectString(params, "userInputId") orelse return;
    const session_id = acp.getOptionalObjectString(params, "sessionId") orelse return;
    const command_id = try uuidV7Alloc(allocator, proc.threaded.io());
    defer allocator.free(command_id);
    try proc.writeLine(try makeUserInputCancelRequestAlloc(allocator, 81, command_id, session_id, request_id));
}

fn reasoningEffortName(model: ?[]const u8, effort: provider_types.ReasoningEffort) []const u8 {
    if (model) |id| if (std.mem.eql(u8, id, EMBER_MODEL_ID)) {
        return switch (effort) {
            .ultra, .persistent => "max",
            else => @tagName(effort),
        };
    };
    return switch (effort) {
        .minimal => "low",
        .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max, .ultra, .persistent => "ultra",
    };
}

/// Lets a client say how long Muse waits for a tool. Without it a call ends
/// after five minutes, and Muse refuses the member that would change that.
const CALL_POLICY = "sessionMcpCallPolicy";

fn grantsCallPolicy(response: std.json.Value) bool {
    const result = acp.getObjectField(response, "result") orelse return false;
    const granted = acp.getObjectField(result, "grantedCapabilities") orelse return false;
    if (granted != .array) return false;
    for (granted.array.items) |name| if (name == .string and std.mem.eql(u8, name.string, CALL_POLICY)) return true;
    return false;
}

fn makeInitializeRequestAlloc(allocator: std.mem.Allocator, id: i64) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "initialize");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("clientInfo");
    try json.beginObject();
    try json.objectField("name");
    try json.write("verde");
    try json.objectField("version");
    try json.write("0.1");
    try json.endObject();
    // Inline MCP configuration on session/start and session/resume requires
    // this negotiated MSP capability before Muse accepts either request.
    try json.objectField("capabilities");
    const capabilities = [_][]const u8{ "sessionMcp", CALL_POLICY };
    // Muse reports a session's permissions, and grants the call policy, only
    // on its experimental surface. One that doesn't know the policy ignores
    // the request.
    try json.write(.{ .requestedCapabilities = &capabilities, .experimentalApi = true });
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeInitializedNotificationAlloc(allocator: std.mem.Allocator) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("method");
    try json.write("initialized");
    try json.objectField("params");
    try json.beginObject();
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeEmptyRequestAlloc(allocator: std.mem.Allocator, id: i64, method: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, method);
    try json.objectField("params");
    try json.beginObject();
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeSessionListRequestAlloc(allocator: std.mem.Allocator, id: i64, cwd: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "session/list");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("workspaceRoot");
    try json.write(cwd);
    try json.objectField("limit");
    try json.write(200);
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeSessionReadRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "session/read");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("sessionId");
    try json.write(session_id);
    try json.objectField("excludeItems");
    try json.write(false);
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn writeMcpConfig(json: *std.json.Stringify, connection: ?mcp.HttpConnection, call_policy: bool) !void {
    if (connection == null or mcp.turnChatKey() == null) mcp.noteKeyWithheld();
    const endpoint = connection orelse return;
    try json.objectField("config");
    try json.beginObject();
    try json.objectField("mcpServers");
    try json.beginObject();
    try json.objectField("verde");
    try json.beginObject();
    try json.objectField("transport");
    try json.write("streamableHttp");
    try json.objectField("url");
    try json.write(endpoint.url);
    try json.objectField("headers");
    try json.beginObject();
    try json.objectField("Authorization");
    try json.write(endpoint.authorization);
    try json.objectField("X-Verde-MCP-Client");
    try json.write("muse");
    try json.objectField("X-Verde-MCP-Managed");
    try json.write("1");
    // A companion turn proves who calls the Verde tools (contract R6).
    if (mcp.turnCallerToken()) |token| {
        try json.objectField(mcp.CALLER_HEADER);
        try json.write(token);
    }
    // Every turn proves which chat calls (daemon/chat_keys.zig).
    if (mcp.turnChatKey()) |key| {
        try json.objectField(mcp.CHAT_KEY_HEADER);
        try json.write(key);
    }
    if (agent_runs.current) |*number| {
        try json.objectField(agent_runs.HEADER);
        try json.write(number);
    }
    if (call_policy) {
        try json.objectField(mcp.TOOL_TIMEOUT_HEADER);
        try json.write(std.fmt.comptimePrint("{d}", .{mcp.PERSON_WAIT_SECONDS}));
    }
    try json.endObject();
    try json.objectField("mode");
    try json.write("required");
    // Only for the tool that waits for the person.
    if (call_policy) {
        try json.objectField("tools");
        try json.write(.{ .ask_user = .{ .toolTimeoutSec = mcp.PERSON_WAIT_SECONDS } });
    }
    try json.endObject();
    try json.endObject();
    try json.endObject();
}

fn makeSessionStartRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    command_id: []const u8,
    cwd: []const u8,
    model: ?[]const u8,
    approval_mode: ?[]const u8,
    connection: ?mcp.HttpConnection,
    call_policy: bool,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "session/start");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("workspaceRoot");
    try json.write(cwd);
    try writeMcpConfig(&json, connection, call_policy);
    if (model) |model_id| {
        if (!std.mem.eql(u8, model_id, "default")) {
            try json.objectField("modelId");
            try json.write(model_id);
        }
    }
    if (approval_mode) |mode| {
        try json.objectField("approvalMode");
        try json.write(mode);
        if (!std.mem.eql(u8, mode, "allowAll")) try writeSupervisedProfile(&json);
    }
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn writeSupervisedProfile(json: *std.json.Stringify) !void {
    try json.objectField("permissionProfile");
    try json.write(SUPERVISED_PROFILE);
}

fn makeSessionResumeRequestAlloc(allocator: std.mem.Allocator, id: i64, command_id: []const u8, session_id: []const u8, supervised: bool, connection: ?mcp.HttpConnection, call_policy: bool) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "session/resume");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(session_id);
    try writeMcpConfig(&json, connection, call_policy);
    if (supervised) try writeSupervisedProfile(&json);
    try json.objectField("excludeItems");
    try json.write(true);
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeSessionSetApprovalModeRequestAlloc(allocator: std.mem.Allocator, id: i64, command_id: []const u8, session_id: []const u8, mode: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/setApprovalMode",
        .params = .{ .commandId = command_id, .sessionId = session_id, .mode = mode },
    }, .{});
}

fn makeSessionSetModelRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    command_id: []const u8,
    session_id: []const u8,
    model_id: []const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "session/setModel");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(session_id);
    try json.objectField("model");
    try json.beginObject();
    try json.objectField("modelId");
    try json.write(model_id);
    try json.endObject();
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeTurnStartRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    command_id: []const u8,
    session_id: []const u8,
    request: provider_types.SendPromptRequest,
    configured_model: ?[]const u8,
) ![]u8 {
    const images = try collectImagesAlloc(allocator, request);
    defer allocator.free(images);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "turn/start");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(session_id);
    try json.objectField("input");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.write(request.prompt);
    try json.endObject();
    for (images) |image| try writeImagePart(allocator, &json, image);
    try json.endArray();
    // Default Muse `ifBusy` is `queue`. Reminder children keep the previous
    // turn "running" after resume, so a follow-up would wait or cancel.
    // Replace that leftover turn with the user's new prompt.
    try json.objectField("ifBusy");
    try json.write("replace");
    if (request.reasoning_effort) |effort| {
        try json.objectField("reasoningEffort");
        try json.write(reasoningEffortName(request.model orelse configured_model, effort));
    }
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeTurnInterruptRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    command_id: []const u8,
    session_id: []const u8,
    turn_id: ?[]const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "turn/interrupt");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(session_id);
    if (turn_id) |value| {
        try json.objectField("turnId");
        try json.write(value);
    }
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeApprovalDecisionRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    command_id: []const u8,
    params: std.json.Value,
    requirement: std.json.Value,
    choice_id: []const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "approval/decide");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(acp.getOptionalObjectString(params, "sessionId") orelse return error.MuseProtocolFailed);
    try json.objectField("approvalId");
    try json.write(acp.getOptionalObjectString(params, "approvalId") orelse return error.MuseProtocolFailed);
    try json.objectField("choiceId");
    try json.write(choice_id);
    try json.objectField("requirementId");
    try json.write(requirement);
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn makeUserInputCancelRequestAlloc(allocator: std.mem.Allocator, id: i64, command_id: []const u8, session_id: []const u8, request_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeRequestHead(&json, id, "userInput/cancel");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("commandId");
    try json.write(command_id);
    try json.objectField("sessionId");
    try json.write(session_id);
    try json.objectField("userInputId");
    try json.write(request_id);
    try json.endObject();
    try json.endObject();
    return writer.toOwnedSlice();
}

fn deinitStringMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit(allocator);
}

fn deinitStringSet(allocator: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var iterator = set.keyIterator();
    while (iterator.next()) |key| allocator.free(key.*);
    set.deinit(allocator);
}

fn writeRequestHead(json: *std.json.Stringify, id: i64, method: []const u8) !void {
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    try json.write(id);
    try json.objectField("method");
    try json.write(method);
}

fn collectImagesAlloc(allocator: std.mem.Allocator, request: provider_types.SendPromptRequest) ![]provider_types.ImageAttachment {
    const add_legacy: usize = if (request.image) |legacy| if (containsImage(request.images, legacy.path)) 0 else 1 else 0;
    const images = try allocator.alloc(provider_types.ImageAttachment, request.images.len + add_legacy);
    @memcpy(images[0..request.images.len], request.images);
    if (request.image) |legacy| if (add_legacy == 1) {
        images[request.images.len] = legacy;
    };
    return images;
}

fn containsImage(images: []const provider_types.ImageAttachment, path: []const u8) bool {
    for (images) |image| if (std.mem.eql(u8, image.path, path)) return true;
    return false;
}

fn writeImagePart(allocator: std.mem.Allocator, json: *std.json.Stringify, image: provider_types.ImageAttachment) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), image.path, allocator, .limited(MAX_IMAGE_BYTES)) catch return error.MuseImageUnreadable;
    defer allocator.free(bytes);
    const media_type = image_type.mimeFor(image.path, bytes) orelse return error.MuseUnsupportedImageType;
    const size = std.base64.standard.Encoder.calcSize(bytes.len);
    const encoded = try allocator.alloc(u8, size);
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    try json.beginObject();
    try json.objectField("type");
    try json.write("image");
    try json.objectField("mediaType");
    try json.write(media_type);
    try json.objectField("base64Data");
    try json.write(encoded);
    try json.endObject();
}

fn uuidV7Alloc(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    const now_ms: u64 = @intCast(@max(platform_runtime.unixTimestampMs(), 0));
    bytes[0] = @truncate(now_ms >> 40);
    bytes[1] = @truncate(now_ms >> 32);
    bytes[2] = @truncate(now_ms >> 24);
    bytes[3] = @truncate(now_ms >> 16);
    bytes[4] = @truncate(now_ms >> 8);
    bytes[5] = @truncate(now_ms);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

fn resolveMuseExecutableAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    configured: []const u8,
) ![]u8 {
    const candidates = [_][]const u8{ configured, DEFAULT_EXECUTABLE };
    for (candidates, 0..) |candidate, index| {
        if (candidate.len == 0) continue;
        if (index == 1 and std.mem.eql(u8, candidate, candidates[0])) continue;
        return process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, candidate) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => continue,
            else => return err,
        };
    }
    if (env_map.get("HOME")) |home| {
        const fallback = try std.fs.path.join(allocator, &.{ home, INSTALL_FALLBACK_RELATIVE });
        defer allocator.free(fallback);
        return process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, fallback) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => return error.FileNotFound,
            else => return err,
        };
    }
    return error.FileNotFound;
}

test "Muse approval choice prefers once and reads object-shaped decisions" {
    for ([_][]const u8{
        \\[{"choiceId":"session","decision":"approvedForSession","label":"Allow session","scope":"session"},{"choiceId":"once","decision":"approved","label":"Allow once","scope":"once"},{"choiceId":"deny","decision":"denied","label":"Deny","scope":"once"}]
        ,
        \\[{"choiceId":"allow_once","decision":{"kind":"approved"},"label":"Allow once","scope":"once"},{"choiceId":"abort","decision":{"kind":"abort"},"label":"Reject","scope":"once"}]
        ,
    }, [_][2][]const u8{ .{ "once", "deny" }, .{ "allow_once", "abort" } }) |payload, expected| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected[0], chooseApprovalChoice(parsed.value.array.items, .approve).?);
        try std.testing.expectEqualStrings(expected[1], chooseApprovalChoice(parsed.value.array.items, .deny).?);
    }
}

test "Muse approval choice accepts only explicit once scope and decision" {
    const Case = struct {
        json: []const u8,
        approve: ?[]const u8,
        deny: ?[]const u8,
    };
    const cases = [_]Case{
        // Once and always/session offered: picks once.
        .{
            .json = "[{\"choiceId\":\"session\",\"decision\":\"approvedForSession\",\"label\":\"Allow session\",\"scope\":\"session\"},{\"choiceId\":\"once\",\"decision\":\"approved\",\"label\":\"Allow once\",\"scope\":\"once\"},{\"choiceId\":\"deny_always\",\"decision\":\"denied\",\"label\":\"Deny always\",\"scope\":\"always\"},{\"choiceId\":\"deny_once\",\"decision\":\"denied\",\"label\":\"Deny once\",\"scope\":\"once\"}]",
            .approve = "once",
            .deny = "deny_once",
        },
        // Only session or persistent policy-amendment approvals offered.
        .{
            .json = "[{\"choiceId\":\"session\",\"decision\":\"approvedForSession\",\"label\":\"Allow session\",\"scope\":\"session\"},{\"choiceId\":\"amend\",\"decision\":\"approvedPolicyAmendment\",\"label\":\"Always allow\",\"scope\":\"localPersistent\"},{\"choiceId\":\"saved\",\"decision\":\"approved\",\"label\":\"Always allow\",\"scope\":\"always\"}]",
            .approve = null,
            .deny = null,
        },
        // Only persistent reject choices offered.
        .{
            .json = "[{\"choiceId\":\"deny_amend\",\"decision\":\"deniedPolicyAmendment\",\"label\":\"Always deny\",\"scope\":\"localPersistent\"},{\"choiceId\":\"deny_always\",\"decision\":\"denied\",\"label\":\"Deny always\",\"scope\":\"always\"},{\"choiceId\":\"deny_session\",\"decision\":\"deniedForSession\",\"label\":\"Deny session\",\"scope\":\"once\"}]",
            .approve = null,
            .deny = null,
        },
        // Empty list.
        .{
            .json = "[]",
            .approve = null,
            .deny = null,
        },
        // Missing or unknown scope or unknown decision kinds do not count as once.
        .{
            .json = "[{\"choiceId\":\"missing_scope\",\"decision\":\"approved\",\"label\":\"Allow once\"},{\"choiceId\":\"missing_scope_deny\",\"decision\":\"denied\",\"label\":\"Deny once\"},{\"choiceId\":\"unknown_scope\",\"decision\":\"approved\",\"scope\":\"workspace\"},{\"choiceId\":\"unknown_kind\",\"decision\":\"maybe\",\"scope\":\"once\"}]",
            .approve = null,
            .deny = null,
        },
        // Choice whose choiceId or label says "once" but whose decision/scope is lasting.
        .{
            .json = "[{\"choiceId\":\"once\",\"decision\":\"approvedForSession\",\"label\":\"Allow once\",\"scope\":\"once\"},{\"choiceId\":\"allow_once\",\"decision\":{\"kind\":\"approvedAlways\"},\"label\":\"Allow once\",\"scope\":\"once\"},{\"choiceId\":\"allow_once_2\",\"decision\":\"approved\",\"label\":\"Allow once\",\"scope\":\"always\"},{\"choiceId\":\"reject_once\",\"decision\":\"deniedAlways\",\"label\":\"Reject once\",\"scope\":\"once\"},{\"choiceId\":\"deny_once\",\"decision\":\"denied\",\"label\":\"Deny once\",\"scope\":\"always\"}]",
            .approve = null,
            .deny = null,
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        if (case.approve) |expected| {
            try std.testing.expectEqualStrings(expected, chooseApprovalChoice(parsed.value.array.items, .approve).?);
        } else {
            try std.testing.expect(chooseApprovalChoice(parsed.value.array.items, .approve) == null);
        }
        if (case.deny) |expected| {
            try std.testing.expectEqualStrings(expected, chooseApprovalChoice(parsed.value.array.items, .deny).?);
        } else {
            try std.testing.expect(chooseApprovalChoice(parsed.value.array.items, .deny) == null);
        }
    }
}

test "Muse ignores leftover turn completion before start ack" {
    try std.testing.expect(!eventBelongsToTurn(null, "old-turn"));
    try std.testing.expect(!eventBelongsToTurn("new-turn", "old-turn"));
    try std.testing.expect(eventBelongsToTurn("new-turn", "new-turn"));
    try std.testing.expect(eventBelongsToTurn("new-turn", ""));
}

test "Muse GUI turn finishes after the agent message without waiting for EOT gate" {
    try std.testing.expect(shouldFinishMuseTurn(true, 0, 0));
    try std.testing.expect(!shouldFinishMuseTurn(true, 1, 0));
    try std.testing.expect(!shouldFinishMuseTurn(false, 0, 0));

    var work: std.StringHashMapUnmanaged(void) = .empty;
    defer deinitStringSet(std.testing.allocator, &work);
    var shell = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"toolCall","itemId":"bash-1","tool":"bash","status":"inProgress"}
    ,
        .{},
    );
    defer shell.deinit();
    try noteForegroundWork(std.testing.allocator, &work, shell.value, false);
    try std.testing.expectEqual(@as(usize, 1), work.count());
    try std.testing.expect(!shouldFinishMuseTurn(true, work.count(), 0));

    var done = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"toolCall","itemId":"bash-1","tool":"bash","status":"completed"}
    ,
        .{},
    );
    defer done.deinit();
    try noteForegroundWork(std.testing.allocator, &work, done.value, true);
    try std.testing.expectEqual(@as(usize, 0), work.count());
    try std.testing.expect(shouldFinishMuseTurn(true, work.count(), 0));
}

test "Muse keeps the turn open while a workflow runs after its launching turn" {
    const allocator = std.testing.allocator;
    var foreground: std.StringHashMapUnmanaged(void) = .empty;
    defer deinitStringSet(allocator, &foreground);
    var background: std.StringHashMapUnmanaged(void) = .empty;
    defer deinitStringSet(allocator, &background);

    // Shapes recorded from `muse serve` 1.4.11 launching a one-agent workflow.
    var launched = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"wf-1","kind":"workflow","status":"inProgress","entryId":"Tiny PONG workflow","fallbackText":"Workflow: Tiny PONG workflow"}
    , .{});
    defer launched.deinit();
    try noteForegroundWork(allocator, &foreground, launched.value, false);
    try std.testing.expect(!try noteBackgroundWork(allocator, &background, launched.value, false));
    try std.testing.expectEqual(@as(usize, 0), foreground.count());
    try std.testing.expectEqual(@as(usize, 1), background.count());
    try std.testing.expect(!shouldFinishMuseTurn(true, foreground.count(), background.count()));

    // Children stay `inProgress` after their result is ready.
    var child = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"child-1","kind":"subagent","status":"inProgress","controlStatus":"resultReady","workflowRunId":"run-1"}
    , .{});
    defer child.deinit();
    try std.testing.expect(isWorkflowChildItem(child.value));
    try noteForegroundWork(allocator, &foreground, child.value, false);
    try std.testing.expectEqual(@as(usize, 0), foreground.count());

    var settled = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"wf-1","kind":"workflow","status":"completed","finalSummary":"PONG"}
    , .{});
    defer settled.deinit();
    try std.testing.expect(try noteBackgroundWork(allocator, &background, settled.value, true));
    try std.testing.expectEqual(@as(usize, 0), background.count());
    // Settled but undelivered: the wake turn still owes the answer.
    try std.testing.expectEqual(@as(usize, 1), pendingBackgroundWork(false, background.count(), true));
    try std.testing.expectEqual(@as(usize, 1), pendingBackgroundWork(true, 0, false));
    try std.testing.expectEqual(@as(usize, 0), pendingBackgroundWork(false, 0, false));
}

test "Muse backgrounded tool tasks never hold the turn and paused workflows release it" {
    const allocator = std.testing.allocator;
    var foreground: std.StringHashMapUnmanaged(void) = .empty;
    defer deinitStringSet(allocator, &foreground);
    var background: std.StringHashMapUnmanaged(void) = .empty;
    defer deinitStringSet(allocator, &background);

    var running = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"task-1","kind":"toolCall","tool":"bash","status":"inProgress"}
    , .{});
    defer running.deinit();
    try noteForegroundWork(allocator, &foreground, running.value, false);
    try std.testing.expect(!try noteBackgroundWork(allocator, &background, running.value, false));
    try std.testing.expectEqual(@as(usize, 1), foreground.count());
    try std.testing.expectEqual(@as(usize, 0), background.count());

    var backgrounded = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"task-1","kind":"toolCall","tool":"bash","status":"inProgress","background":true}
    , .{});
    defer backgrounded.deinit();
    try noteForegroundWork(allocator, &foreground, backgrounded.value, false);
    try std.testing.expect(!try noteBackgroundWork(allocator, &background, backgrounded.value, false));
    try std.testing.expectEqual(@as(usize, 0), foreground.count());
    // A backgrounded server may never settle, so it must not hold the turn.
    try std.testing.expectEqual(@as(usize, 0), background.count());

    var workflow = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"wf-1","kind":"workflow","status":"inProgress"}
    , .{});
    defer workflow.deinit();
    _ = try noteBackgroundWork(allocator, &background, workflow.value, false);
    var paused = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"wf-1","kind":"workflow","status":"inProgress","paused":true}
    , .{});
    defer paused.deinit();
    try std.testing.expect(!try noteBackgroundWork(allocator, &background, paused.value, false));
    try std.testing.expectEqual(@as(usize, 0), background.count());
}

test "Muse workflow launch call yields to the workflow row" {
    const allocator = std.testing.allocator;
    var launch = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"call-1","kind":"toolCall","tool":"workflow","status":"completed"}
    , .{});
    defer launch.deinit();
    try std.testing.expect(isWorkflowLaunchCall(launch.value));
    var shell = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"itemId":"call-2","kind":"toolCall","tool":"bash","status":"completed"}
    , .{});
    defer shell.deinit();
    try std.testing.expect(!isWorkflowLaunchCall(shell.value));
}

test "Muse text before a tool call is not the answer" {
    const allocator = std.testing.allocator;
    var tool_step = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"finishReason":"tool_calls","sessionId":"s"}
    , .{});
    defer tool_step.deinit();
    try std.testing.expect(isToolCallsFinish(tool_step.value));
    var final_step = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"sessionId":"s"}
    , .{});
    defer final_step.deinit();
    try std.testing.expect(!isToolCallsFinish(final_step.value));
}

test "Muse workflow row summarizes child progress" {
    const allocator = std.testing.allocator;
    var running = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"kind":"workflow","status":"inProgress","children":[{"attempt":1,"childId":"a","status":"terminal","terminal":"completed","label":"Audit verde"},{"attempt":1,"childId":"b","status":"running","label":"Audit cloud"},{"attempt":1,"childId":"c","status":"running"}]}
    , .{});
    defer running.deinit();
    var labels: std.StringHashMapUnmanaged([]u8) = .empty;
    defer deinitStringMap(allocator, &labels);
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1/3 agents finished\n- Audit verde: completed\n- Audit cloud: running",
        workflowProgressText(&buffer, running.value, &labels).?,
    );
    // A later revision drops the label; the remembered one still names it.
    var scheduled = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"kind":"workflow","status":"inProgress","children":[{"attempt":1,"childId":"c","status":"scheduled","label":"Audit docs"}]}
    , .{});
    defer scheduled.deinit();
    try rememberWorkflowLabels(allocator, &labels, scheduled.value);
    try std.testing.expectEqualStrings(
        "1/3 agents finished\n- Audit verde: completed\n- Audit cloud: running\n- Audit docs: running",
        workflowProgressText(&buffer, running.value, &labels).?,
    );
    var launching = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"kind":"workflow","status":"inProgress","paused":true,"children":[{"attempt":1,"childId":"a","status":"running"}]}
    , .{});
    defer launching.deinit();
    try std.testing.expectEqualStrings("0/1 agents finished (paused)", workflowProgressText(&buffer, launching.value, &labels).?);
}

test "Muse concurrent sessions retain independent interrupt targets through cleanup" {
    var registry: ActiveProcesses = .{};
    // No child is launched: only identity and lifetime are exercised here.
    var first_child: platform_process.OwnedChild = undefined;
    var second_child: platform_process.OwnedChild = undefined;
    var third_child: platform_process.OwnedChild = undefined;
    var first: ActiveProcesses.Entry = .{ .child = &first_child, .stdin = null, .session_id = "first" };
    var second: ActiveProcesses.Entry = .{ .child = &second_child, .stdin = null, .session_id = "second" };
    var third: ActiveProcesses.Entry = .{ .child = &third_child, .stdin = null, .session_id = "third" };
    registry.register(&first);
    registry.register(&second);
    registry.register(&third);
    {
        registry.lock();
        defer registry.unlock();
        try std.testing.expectEqual(&first_child, registry.findLocked("first").?.child);
        try std.testing.expectEqual(&second_child, registry.findLocked("second").?.child);
        try std.testing.expectEqual(@as(?*ActiveProcesses.Entry, null), registry.findLocked("unknown"));
    }
    registry.unregister(&second);
    registry.unregister(&second); // Explicit stop followed by deferred cleanup.
    {
        registry.lock();
        defer registry.unlock();
        try std.testing.expect(registry.findLocked("second") == null);
        try std.testing.expectEqual(&first_child, registry.findLocked("first").?.child);
        try std.testing.expectEqual(&third_child, registry.findLocked("third").?.child);
    }
    registry.unregister(&first);
    registry.unregister(&third);
    try std.testing.expect(registry.head == null);
}

test "Muse failure reconciliation selects only the exact session and turn" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"result":{"events":[{"method":"turn/completed","params":{"sessionId":"other","turnId":"active","terminal":"failed"}},{"method":"turn/completed","params":{"sessionId":"session","turnId":"old","terminal":"failed"}},{"method":"turn/completed","params":{"sessionId":"session","turnId":"active","terminal":"failed","error":{"message":"Subscription quota exhausted."}}}]}}
    , .{});
    defer parsed.deinit();
    const event = recoveredTerminal(parsed.value, "session", "active").?;
    const params = acp.getObjectField(event, "params").?;
    try std.testing.expectEqualStrings("Subscription quota exhausted.", acp.getOptionalObjectString(acp.getObjectField(params, "error").?, "message").?);
    try std.testing.expect(recoveredTerminal(parsed.value, "session", null) == null);
    try std.testing.expect(recoveredTerminal(parsed.value, "session", "missing") == null);
    var success = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"result":{"events":[{"method":"turn/completed","params":{"sessionId":"session","turnId":"active","terminal":"succeeded"}}]}}
    , .{});
    defer success.deinit();
    try std.testing.expect(recoveredTerminal(success.value, "session", "active") == null);
}

test "Muse session start and resume carry enabled Verde MCP configuration" {
    const a = std.testing.allocator;
    const endpoint: mcp.HttpConnection = .{ .url = @constCast("http://127.0.0.1:4321/mcp"), .authorization = @constCast("Bearer fixture") };
    const start = try makeSessionStartRequestAlloc(a, 1, "cmd", "/tmp/fixture", null, null, endpoint, false);
    defer a.free(start);
    const resumed = try makeSessionResumeRequestAlloc(a, 2, "cmd", "session", false, endpoint, false);
    defer a.free(resumed);
    for ([_][]const u8{ start, resumed }) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        const server = parsed.value.object.get("params").?.object.get("config").?.object.get("mcpServers").?.object.get("verde").?.object;
        try std.testing.expectEqualStrings("streamableHttp", server.get("transport").?.string);
        try std.testing.expectEqualStrings(endpoint.url, server.get("url").?.string);
        try std.testing.expectEqualStrings(endpoint.authorization, server.get("headers").?.object.get("Authorization").?.string);
        try std.testing.expectEqualStrings("required", server.get("mode").?.string);
        try std.testing.expectEqual(@as(usize, 3), server.get("headers").?.object.count());
    }
    // The running turn's key is one more header on the same server.
    const key: @import("../daemon/chat_keys.zig").Key = @splat('k');
    mcp.setTurnChatKey(&key);
    defer mcp.setTurnChatKey(null);
    const keyed_start = try makeSessionStartRequestAlloc(a, 1, "cmd", "/tmp/fixture", null, null, endpoint, false);
    defer a.free(keyed_start);
    const keyed_resume = try makeSessionResumeRequestAlloc(a, 2, "cmd", "session", false, endpoint, false);
    defer a.free(keyed_resume);
    for ([_][]const u8{ keyed_start, keyed_resume }, [_][]const u8{ start, resumed }) |raw, plain| {
        const with = ",\"X-Verde-Chat-Key\":\"" ++ comptime @as([key.len]u8, @splat('k')) ++ "\"";
        const at = std.mem.indexOf(u8, raw, with) orelse return error.TestExpectedKey;
        const without = try std.mem.concat(a, u8, &.{ raw[0..at], raw[at + with.len ..] });
        defer a.free(without);
        try std.testing.expectEqualStrings(plain, without);
    }
    const number: agent_runs.Number = (agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef").*;
    agent_runs.current = number;
    defer agent_runs.current = null;
    const numbered = try makeSessionStartRequestAlloc(a, 1, "cmd", "/tmp/fixture", null, null, endpoint, false);
    defer a.free(numbered);
    try std.testing.expect(std.mem.indexOf(u8, numbered, "\"X-Verde-Agent-Run\":\"" ++ agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef\"") != null);
    const disabled = try makeSessionResumeRequestAlloc(a, 3, "cmd", "session", false, null, true);
    defer a.free(disabled);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, disabled, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("params").?.object.get("config") == null);
}

test "Muse Ember discovery preserves existing models and avoids duplicates" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        \\{"result":{"models":[{"modelId":"muse-wonder-1.0"},{"modelId":"muse-spark-1.3-contributor"}]}}
        ,
        \\{"result":{"models":[{"modelId":"muse-wonder-1.0"},{"modelId":"muse-spark-1.3-contributor"},{"modelId":"muse-ember-1.0","displayLabel":"Ember 1.0"}]}}
        ,
    }) |fixture| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, fixture, .{});
        defer parsed.deinit();
        const models = try parseModelListAlloc(allocator, parsed.value);
        defer provider_types.freeModelInfos(allocator, models);
        try std.testing.expectEqual(@as(usize, 4), models.len);
        try std.testing.expectEqualStrings(WONDER_MODEL_ID, models[0].model_id);
        try std.testing.expectEqualStrings(WONDER_FULL_MODEL_ID, models[1].model_id);
        try std.testing.expectEqualStrings("muse-spark-1.3-contributor", models[2].model_id);
        try std.testing.expectEqualStrings(EMBER_MODEL_ID, models[3].model_id);
    }
    const empty = try std.json.parseFromSlice(std.json.Value, allocator, "{\"result\":{\"models\":[]}}", .{});
    defer empty.deinit();
    const models = try parseModelListAlloc(allocator, empty.value);
    defer provider_types.freeModelInfos(allocator, models);
    try std.testing.expectEqual(@as(usize, 0), models.len);
}

test "Muse Ember sends exact effort tiers while older models keep ultra" {
    const a = std.testing.allocator;
    const efforts = [_]provider_types.ReasoningEffort{ .minimal, .low, .medium, .high, .xhigh, .max };
    for (efforts) |effort| {
        const raw = try makeTurnStartRequestAlloc(a, 1, "cmd", "session", .{ .prompt = "fixture", .model = EMBER_MODEL_ID, .reasoning_effort = effort }, null);
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(effort), parsed.value.object.get("params").?.object.get("reasoningEffort").?.string);
    }
    try std.testing.expectEqualStrings("ultra", reasoningEffortName(WONDER_MODEL_ID, .max));
    try std.testing.expectEqualStrings("ultra", reasoningEffortName("muse-spark-1.3", .max));
    const raw = try makeTurnStartRequestAlloc(a, 1, "cmd", "session", .{ .prompt = "fixture", .model = EMBER_MODEL_ID }, null);
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("params").?.object.get("reasoningEffort") == null);
}

test "Muse Ember configured model controls effort on resumed turns" {
    const a = std.testing.allocator;
    const raw = try makeTurnStartRequestAlloc(a, 1, "cmd", "session", .{ .prompt = "fixture", .thread_id = "session", .reasoning_effort = .max }, EMBER_MODEL_ID);
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("max", parsed.value.object.get("params").?.object.get("reasoningEffort").?.string);
}

test "Muse initialize requests session MCP before configuring sessions" {
    const a = std.testing.allocator;
    const raw = try makeInitializeRequestAlloc(a, 1);
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("params").?.object;
    const requested = params.get("capabilities").?.object.get("requestedCapabilities").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), requested.len);
    try std.testing.expectEqualStrings("sessionMcp", requested[0].string);
    try std.testing.expectEqualStrings(CALL_POLICY, requested[1].string);
    // Muse grants the policy only with this.
    try std.testing.expect(params.get("capabilities").?.object.get("experimentalApi").?.bool);
    try std.testing.expectEqualStrings("verde", params.get("clientInfo").?.object.get("name").?.string);
}

test "Muse waits for the person where it lets Verde say so" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "{\"result\":{\"grantedCapabilities\":[\"sessionMcp\",\"sessionMcpCallPolicy\"]}}",
        "{\"result\":{\"grantedCapabilities\":[\"sessionMcp\"]}}",
        "{\"result\":{}}",
    }, [_]bool{ true, false, false }) |raw, granted| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(granted, grantsCallPolicy(parsed.value));
    }
    const endpoint: mcp.HttpConnection = .{ .url = @constCast("http://127.0.0.1:4321/mcp"), .authorization = @constCast("Bearer fixture") };
    const start = try makeSessionStartRequestAlloc(a, 1, "cmd", "/tmp/fixture", null, null, endpoint, true);
    defer a.free(start);
    const resumed = try makeSessionResumeRequestAlloc(a, 2, "cmd", "session", false, endpoint, true);
    defer a.free(resumed);
    for ([_][]const u8{ start, resumed }) |raw| {
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"mode\":\"required\",\"tools\":{\"ask_user\":{\"toolTimeoutSec\":86400}}") != null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "\"X-Verde-Tool-Timeout\":\"86400\"") != null);
    }
    // One that knows no such setting makes no promise.
    const older = try makeSessionStartRequestAlloc(a, 1, "cmd", "/tmp/fixture", null, null, endpoint, false);
    defer a.free(older);
    for ([_][]const u8{ "toolTimeoutSec", "X-Verde-Tool-Timeout" }) |absent| try std.testing.expect(std.mem.indexOf(u8, older, absent) == null);
}

test "Muse session MCP rejection retains a specific failure reason" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32010,"message":"session MCP configuration requires the sessionMcp capability","data":{"capability":"sessionMcp","kind":"capabilityRequired","retryable":false}}}
    , .{});
    defer parsed.deinit();
    try std.testing.expectError(error.MuseSessionMcpCapabilityRequired, failIfRpcError(parsed.value));
}

/// What one fixture run left behind. Muse is a script that records what it is
/// sent and answers from the given lines.
const FixtureRun = struct {
    args: []u8,
    /// Its variables for temporary files, and what bwrap was given, if it ran.
    env: []u8,
    wrapper: []u8,
    /// The folder that stays for session `s1`, if any.
    temp_dir: []u8,
    sent: []u8,
    notice: []const u8,
    thread_id: bool,
    answered: bool,
    commands: usize,
    /// Folders left for temporary files, and lines shown to the person.
    folders: usize = 0,
    messages: usize = 0,
    last_message_buf: [512]u8 = undefined,
    last_message_len: usize = 0,
    send_succeeded: bool = false,
    asked: usize = 0,
    saw_no_once_note: bool = false,
    /// How many of those cards said they come from another session.
    asked_foreign: usize = 0,
    foreign_rows: usize = 0,
    asked_unnamed: bool = false,
    stop_now: bool = false,
    stop_during_approval: bool = false,
    decision: provider_types.ApprovalDecision = .approve,

    fn lastMessage(self: *const FixtureRun) []const u8 {
        return self.last_message_buf[0..self.last_message_len];
    }

    fn deinit(self: FixtureRun, a: std.mem.Allocator) void {
        for ([_][]u8{ self.args, self.env, self.wrapper, self.temp_dir, self.sent }) |text| a.free(text);
    }

    /// The parameters Verde sent with `method`, or null when it never sent it.
    fn params(self: FixtureRun, arena: std.mem.Allocator, method: []const u8) !?std.json.Value {
        var lines = std.mem.tokenizeScalar(u8, self.sent, '\n');
        while (lines.next()) |line| {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
            if (std.mem.eql(u8, acp.getOptionalObjectString(value, "method") orelse "", method)) return acp.getObjectField(value, "params");
        }
        return null;
    }
};

const FixtureMuse = struct {
    version: []const u8 = "1.5.5",
    setup: []const u8 = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"approvalMode\":{\"mode\":\"onRequest\"},\"permissionState\":{\"profileId\":\":ask-me\",\"reviewerAuthority\":\"human\"}}}}",
    /// Null confirms the mode that belongs to `bwrap`.
    mode: ?[]const u8 = null,
    /// How many decisions the fixture's command needs.
    decisions: []const u8 = "0",
    choices: []const u8 = "[{\"choiceId\":\"allow_once\",\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"abort\",\"decision\":\"abort\",\"scope\":\"once\"}]",
    decide: provider_types.ApprovalDecision = .approve,
    stop_before: bool = false,
    stop_during: bool = false,
    /// Printed right after the first approval request.
    second: []const u8 = "",
    bwrap: enum { works, missing, fails } = .works,
    temp_folder: bool = true,
    /// The session those decisions are for.
    asking: []const u8 = "s1",

    fn approvalMode(self: FixtureMuse) []const u8 {
        return if (builtin.os.tag == .linux and self.bwrap == .works) "onRequest" else "promptUnmatched";
    }
};

fn runFixture(a: std.mem.Allocator, muse: FixtureMuse, base: provider_types.SendPromptRequest) !FixtureRun {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\printf '%s\n' "$*" > "$0.args"
        \\printf '%s\n' "${TMPDIR-}" "${TMP-}" "${TEMP-}" > "$0.env"
        \\decided=0; needed=$(cat "$0.decisions"); asking=$(cat "$0.asking"); choices=$(cat "$0.choices"); used=' '
        \\finish() {
        \\  echo '{"method":"item/started","params":{"item":{"kind":"toolCallArguments","itemId":"p1","turnId":"t1","callId":"c1","tool":"bash","status":"inProgress"}}}'
        \\  echo '{"method":"item/completed","params":{"item":{"kind":"toolCallArguments","itemId":"p1","turnId":"t1","callId":"c1","tool":"bash","status":"completed"}}}'
        \\  echo '{"method":"item/completed","params":{"item":{"kind":"toolCall","itemId":"i1","turnId":"t1","callId":"c1","tool":"bash","status":"completed"}}}'
        \\  echo '{"method":"item/completed","params":{"item":{"kind":"agentMessage","itemId":"m1","turnId":"t1","text":"done"}}}'
        \\  echo '{"method":"turn/completed","params":{"turnId":"t1","terminal":"completed"}}'
        \\}
        \\approval() {
        \\  printf '{"method":"approval/%s","params":{"sessionId":"%s","approvalId":"a1","currentRequirementId":{"approvalId":"a1","sourceIndex":%s},"availableChoices":%s,"subject":{"kind":"shell","command":"one && two"}%s}}\n' "$1" "$asking" "$2" "$choices" "$3"
        \\}
        \\while IFS= read -r line; do
        \\  printf '%s\n' "$line" >> "$0.sent"
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '{"id":1,"result":{"serverInfo":{"name":"muse","version":"%s"}}}\n' "$(cat "$0.version")" ;;
        \\    *'"method":"session/start"'* | *'"method":"session/resume"'*) cat "$0.setup" ;;
        \\    *'"method":"session/setApprovalMode"'*) cat "$0.mode" ;;
        \\    *'"method":"turn/start"'*)
        \\      echo '{"id":5,"result":{"turnId":"t1"}}'
        \\      if [ "$needed" = 0 ]; then finish; else approval requested 0 ',"toolName":"bash","toolCallId":"c1","rawArgs":"one && two"'; cat "$0.second"; fi ;;
        \\    *'"method":"turn/interrupt"'*)
        \\      id=${line#*'"id":'}; id=${id%%,*}
        \\      printf '{"id":%s,"result":{}}\n' "$id"
        \\      echo '{"method":"turn/completed","params":{"turnId":"t1","terminal":"cancelled"}}' ;;
        \\    *'"method":"approval/decide"'*)
        \\      id=${line#*'"id":'}; id=${id%%,*}
        \\      case "$used" in *" $id "*) printf '{"id":%s,"error":{"code":-32600,"message":"request id in use"}}\n' "$id"; continue ;; esac
        \\      used="$used$id "
        \\      decided=$((decided + 1)); next=$decided
        \\      [ "$decided" -ge "$needed" ] && next=$((needed - 1))
        \\      approval updated $next ',"change":{"kind":"stageResolved","decision":"approved","requirementId":{"approvalId":"a1","sourceIndex":'$((decided - 1))'}}'
        \\      printf '{"id":%s,"result":{"status":"accepted"}}\n' "$id"
        \\      [ "$decided" = "$needed" ] && finish ;;
        \\  esac
        \\done
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "muse", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    // Stands in for the real one, which not every computer can run: the trial
    // start has its own answer, any other runs what follows the options.
    try tmp.dir.writeFile(io, .{ .sub_path = "bwrap", .data = if (muse.bwrap == .fails) "#!/bin/sh\nexit 1\n" else
        \\#!/bin/sh
        \\case "$*" in *'/bin/sh -c'*) exit 0 ;; esac
        \\printf '%s\n' "$*" > "$0.args"
        \\while [ "$1" != -- ]; do shift; done
        \\shift
        \\exec "$@"
        \\
    , .flags = .{ .permissions = .fromMode(0o755) } });
    const mode = try a.print("{{\"id\":3,\"result\":{{\"applyOutcome\":\"completed\",\"effectiveMode\":{{\"mode\":\"{s}\"}}}}}}", .{muse.approvalMode()});
    defer a.free(mode);
    const answers = .{ .version = muse.version, .setup = muse.setup, .mode = muse.mode orelse mode, .decisions = muse.decisions, .asking = muse.asking, .choices = muse.choices, .second = muse.second };
    inline for (.{ "version", "setup", "mode", "decisions", "asking", "choices", "second" }) |name| {
        const line = try a.print("{s}\n", .{@field(answers, name)});
        defer a.free(line);
        try tmp.dir.writeFile(io, .{ .sub_path = "muse." ++ name, .data = line });
    }
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    // Muse asks before every command in a checkout there.
    if (builtin.os.tag == .linux and isDeepInTmp(cwd)) return error.SkipZigTest;
    const executable = try std.fs.path.join(a, &.{ cwd, "muse" });
    defer a.free(executable);

    const bwrap = try std.fs.path.join(a, &.{ cwd, if (muse.bwrap == .missing) "no-bwrap" else "bwrap" });
    defer a.free(bwrap);

    var run: FixtureRun = .{
        .args = &.{},
        .env = &.{},
        .wrapper = &.{},
        .temp_dir = &.{},
        .sent = &.{},
        .notice = "",
        .thread_id = false,
        .answered = false,
        .commands = 0,
        .stop_now = muse.stop_before,
        .stop_during_approval = muse.stop_during,
        .decision = muse.decide,
    };
    var request = base;
    request.prompt = "fixture prompt";
    const folders_path = try std.fs.path.join(a, &.{ cwd, "data", "temp" });
    defer a.free(folders_path);
    chat_temp.test_base = if (muse.temp_folder) folders_path else null;
    defer chat_temp.test_base = null;
    request.stream_context = &run;
    request.on_failure = struct {
        fn note(context: ?*anyopaque, text: []const u8) void {
            // Every notice under test is a constant.
            const target: *FixtureRun = @ptrCast(@alignCast(context.?));
            target.notice = for ([_][]const u8{ SUPERVISION_UNCONFIRMED_NOTICE, NO_TEMP_FOLDER_NOTICE }) |notice| {
                if (std.mem.eql(u8, text, notice)) break notice;
            } else "another notice";
        }
    }.note;
    request.on_thread_id = struct {
        fn note(context: ?*anyopaque, _: []const u8) void {
            const target: *FixtureRun = @ptrCast(@alignCast(context.?));
            target.thread_id = true;
        }
    }.note;
    request.on_approval_request = struct {
        fn note(context: ?*anyopaque, approval: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const target: *FixtureRun = @ptrCast(@alignCast(context.?));
            target.asked += 1;
            const details = approval.details orelse provider_types.ApprovalDetails{ .agent = "", .kind = .tool };
            if (details.from == .other_session) target.asked_foreign += 1;
            if (details.from == .other_session and approval.tool != null) target.foreign_rows += 1;
            if (details.kind != .command or !std.mem.eql(u8, details.command orelse "", "one && two")) target.asked_unnamed = true;
            for (details.notes) |item| {
                if (std.mem.eql(u8, item, acp.NO_ONCE_CARD_NOTE)) target.saw_no_once_note = true;
            }
            if (target.stop_during_approval) {
                target.stop_now = true;
                return .deny;
            }
            return target.decision;
        }
    }.note;
    if (muse.stop_before or muse.stop_during) {
        request.on_should_stop = struct {
            fn check(context: ?*anyopaque) bool {
                const target: *FixtureRun = @ptrCast(@alignCast(context.?));
                return target.stop_now;
            }
        }.check;
    }
    request.on_stream_event = struct {
        fn note(context: ?*anyopaque, event: provider_types.StreamEvent) void {
            const target: *FixtureRun = @ptrCast(@alignCast(context.?));
            if (event == .tool_call and event.tool_call.kind == .execute) target.commands += 1;
            if (event == .message) {
                target.messages += 1;
                target.last_message_len = @min(event.message.body.len, target.last_message_buf.len);
                @memcpy(target.last_message_buf[0..target.last_message_len], event.message.body[0..target.last_message_len]);
            }
        }
    }.note;
    var client = try Client.init(a, .{ .executable = executable, .cwd = cwd, .bwrap = bwrap });
    defer client.deinit();
    if (client.sendPrompt(a, request)) |result| {
        run.send_succeeded = true;
        run.answered = std.mem.eql(u8, result.reply_text, "done");
        a.free(result.thread_id);
        a.free(result.reply_text);
    } else |_| {}
    run.temp_dir = chat_temp.existingAlloc(a, TEMP_FOLDER_MARK ++ "s1") orelse try a.dupe(u8, "");
    errdefer a.free(run.temp_dir);
    if (!muse.temp_folder) return run;
    if (tmp.dir.openDir(io, "data/temp", .{ .iterate = true })) |opened| {
        var folders = opened;
        defer folders.close(io);
        var entries = folders.iterate();
        while (try entries.next(io)) |_| run.folders += 1;
    } else |_| {}
    run.args = try tmp.dir.readFileAlloc(io, "muse.args", a, .limited(4096));
    errdefer a.free(run.args);
    run.env = try tmp.dir.readFileAlloc(io, "muse.env", a, .limited(4096));
    errdefer a.free(run.env);
    run.wrapper = tmp.dir.readFileAlloc(io, "bwrap.args", a, .limited(4096)) catch try a.dupe(u8, "");
    errdefer a.free(run.wrapper);
    run.sent = try tmp.dir.readFileAlloc(io, "muse.sent", a, .limited(64 * 1024));
    return run;
}

const SUPERVISED_SETUP_FROM_FULL_ACCESS = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"approvalMode\":{\"mode\":\"allowAll\"},\"permissionState\":{\"profileId\":\":ask-me\",\"reviewerAuthority\":\"human\"}}}}";

test "Muse supervised turns set who approves on every start and resume" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Case = struct { muse: FixtureMuse = .{}, request: provider_types.SendPromptRequest };
    for ([_]Case{
        .{ .request = .{ .prompt = "", .approval_policy = .on_request, .sandbox_mode = .workspace_write } },
        .{ .request = .{ .prompt = "" } },
        .{ .request = .{ .prompt = "", .approval_policy = .on_request, .thread_id = "s1" } },
        // A chat that was switched to supervised.
        .{ .muse = .{ .setup = SUPERVISED_SETUP_FROM_FULL_ACCESS }, .request = .{ .prompt = "", .approval_policy = .on_request, .thread_id = "s1" } },
        // Without a `/tmp` of its own, Muse asks before every command.
        .{ .muse = .{ .bwrap = .missing }, .request = .{ .prompt = "" } },
        .{ .muse = .{ .bwrap = .fails }, .request = .{ .prompt = "" } },
        .{ .muse = .{ .bwrap = .fails, .setup = SUPERVISED_SETUP_FROM_FULL_ACCESS }, .request = .{ .prompt = "", .thread_id = "s1" } },
    }) |case| {
        const run = try runFixture(a, case.muse, case.request);
        defer run.deinit(a);
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        try std.testing.expectEqualStrings("serve --trust-workspace\n", run.args);
        // The person's own temporary folder is in none of the variables.
        const private = std.mem.eql(u8, case.muse.approvalMode(), "onRequest");
        const temp = if (private) "/tmp" else run.temp_dir;
        try std.testing.expectEqualStrings(try arena.allocator().print("{s}\n{s}\n{s}\n", .{ temp, temp, temp }), run.env);
        const start = try arena.allocator().print("--dev-bind / / --bind {s} /tmp ", .{run.temp_dir});
        try std.testing.expectEqual(private, std.mem.startsWith(u8, run.wrapper, start));
        try std.testing.expectEqual(private, run.wrapper.len > 0);
        try std.testing.expect(run.temp_dir.len > 0 and run.folders == 1);
        // One line in a new chat about what does not work there.
        try std.testing.expectEqual(@intFromBool(private and case.request.thread_id == null), run.messages);
        const initialize = (try run.params(arena.allocator(), "initialize")).?;
        try std.testing.expect(acp.getObjectField(acp.getObjectField(initialize, "capabilities").?, "experimentalApi").?.bool);
        const setup = (try run.params(arena.allocator(), if (case.request.thread_id == null) "session/start" else "session/resume")).?;
        try std.testing.expectEqualStrings(":ask-me", acp.getOptionalObjectString(setup, "permissionProfile").?);
        const mode = (try run.params(arena.allocator(), "session/setApprovalMode")).?;
        try std.testing.expectEqualStrings(case.muse.approvalMode(), acp.getOptionalObjectString(mode, "mode").?);
        if (case.request.thread_id == null) try std.testing.expectEqualStrings(case.muse.approvalMode(), acp.getOptionalObjectString(setup, "approvalMode").?);
        try std.testing.expectEqualStrings("s1", acp.getOptionalObjectString(mode, "sessionId").?);
        // Both are settled before the prompt goes out.
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "session/setApprovalMode").? < std.mem.indexOf(u8, run.sent, "turn/start").?);
        try std.testing.expect(run.answered and run.thread_id);
        try std.testing.expectEqualStrings("", run.notice);
        // The argument preview is not a card of its own.
        try std.testing.expectEqual(1, run.commands);
    }
}

test "Muse supervised turns stop before the prompt when Muse does not confirm" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const ok: FixtureMuse = .{};
    for ([_]FixtureMuse{
        // Another profile or reviewer than Verde asked for.
        .{ .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"permissionState\":{\"profileId\":\":auto-review\",\"reviewerAuthority\":\"autoReview\"}}}}" },
        .{ .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"permissionState\":{\"profileId\":\":ask-me\",\"reviewerAuthority\":\"autoReview\"}}}}" },
        .{ .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"permissionState\":{\"profileId\":null,\"reviewerAuthority\":\"human\"}}}}" },
        // No report, whatever the release.
        .{ .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\",\"permissionState\":null}}}" },
        .{ .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\"}}}" },
        .{ .version = "1.4.2", .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\"}}}" },
        .{ .version = "", .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\"}}}" },
        // Muse refuses the profile or the mode.
        .{ .setup = "{\"id\":2,\"error\":{\"code\":-32030,\"message\":\"command rejected: no such profile\",\"data\":{\"kind\":\"commandRejected\",\"reason\":\"permission_profile_unknown\"}}}" },
        .{ .setup = "{\"id\":2,\"error\":{\"code\":-32602,\"message\":\"approvalMode is not supported\"}}" },
        .{ .mode = "{\"id\":3,\"error\":{\"code\":-32601,\"message\":\"method not found\"}}" },
        // The mode did not change.
        .{ .mode = "{\"id\":3,\"result\":{\"effectiveMode\":{\"mode\":\"allowAll\"}}}" },
        .{ .setup = ok.setup, .mode = "{\"id\":3,\"result\":{}}" },
        .{ .bwrap = .fails, .mode = "{\"id\":3,\"result\":{\"effectiveMode\":{\"mode\":\"onRequest\"}}}" },
    }) |muse| for ([_]?[]const u8{ null, "s1" }) |thread_id| {
        errdefer std.debug.print("version={s} setup={s} mode={s}\n", .{ muse.version, muse.setup, muse.mode orelse "confirmed" });
        const run = try runFixture(a, muse, .{ .prompt = "", .approval_policy = .on_request, .thread_id = thread_id });
        defer run.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "turn/start") == null);
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "fixture prompt") == null);
        try std.testing.expectEqual(1, std.mem.count(u8, run.sent, if (thread_id == null) "session/start" else "session/resume"));
        try std.testing.expect(!run.answered and !run.thread_id);
        try std.testing.expectEqual(@intFromBool(thread_id != null), run.folders);
        try std.testing.expectEqualStrings(SUPERVISION_UNCONFIRMED_NOTICE, run.notice);
    };
}

// Only a quick reply in a session of its own may go ahead without a report; see
// `setupReport`.
test "Muse quick replies work without a permissions report, other supervised turns don't" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Case = struct { session: []const u8, mode: ?[]const u8 = null, thread_id: ?[]const u8 = null, quick: bool = true, sent: bool };
    for ([_]Case{
        .{ .session = "", .sent = true },
        .{ .session = ",\"permissionState\":{\"profileId\":\":ask-me\",\"reviewerAuthority\":\"human\"}", .sent = true },
        .{ .session = ",\"permissionState\":null", .sent = false },
        .{ .session = ",\"permissionState\":{\"profileId\":\":auto-review\",\"reviewerAuthority\":\"autoReview\"}", .sent = false },
        .{ .session = "", .mode = "{\"id\":3,\"result\":{\"effectiveMode\":{\"mode\":\"allowAll\"}}}", .sent = false },
        // Neither a continued session nor any other supervised turn.
        .{ .session = "", .thread_id = "s1", .sent = false },
        .{ .session = "", .quick = false, .sent = false },
    }) |case| {
        errdefer std.debug.print("session={s} mode={s}\n", .{ case.session, case.mode orelse "confirmed" });
        const setup = try a.print("{{\"id\":2,\"result\":{{\"session\":{{\"sessionId\":\"s1\"{s}}}}}}}", .{case.session});
        defer a.free(setup);
        const run = try runFixture(a, .{ .setup = setup, .mode = case.mode }, .{ .prompt = "", .approval_policy = .on_request, .mid_task_reply = case.quick, .thread_id = case.thread_id });
        defer run.deinit(a);
        try std.testing.expectEqual(case.sent, std.mem.indexOf(u8, run.sent, "turn/start") != null);
        try std.testing.expectEqual(case.sent, run.answered);
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"permissionProfile\":\":ask-me\"") != null);
        if (case.quick and case.thread_id == null) try std.testing.expectEqual(0, run.folders);
    }
}

test "Muse full access turns keep their requests and need no confirmation" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    for ([_]?[]const u8{ null, "s1" }) |thread_id| {
        const run = try runFixture(a, .{ .version = "1.4.2", .setup = "{\"id\":2,\"result\":{\"session\":{\"sessionId\":\"s1\"}}}" }, .{
            .prompt = "",
            .approval_policy = .never,
            .sandbox_mode = .danger_full_access,
            .thread_id = thread_id,
        });
        defer run.deinit(a);
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        try std.testing.expectEqualStrings("serve --trust-workspace --disable-sandbox\n", run.args);
        try std.testing.expectEqualStrings("", run.wrapper);
        try std.testing.expectEqual(0, run.folders + run.messages);
        try std.testing.expect(std.mem.indexOf(u8, run.env, "data/temp") == null);
        for ([_][]const u8{ "permissionProfile", "session/setApprovalMode", "toolTimeoutSec" }) |absent| {
            try std.testing.expect(std.mem.indexOf(u8, run.sent, absent) == null);
        }
        const setup = (try run.params(arena.allocator(), if (thread_id == null) "session/start" else "session/resume")).?;
        try std.testing.expectEqualStrings(if (thread_id == null) "allowAll" else "", acp.getOptionalObjectString(setup, "approvalMode") orelse "");
        try std.testing.expect(run.answered and run.thread_id);
        try std.testing.expectEqualStrings("", run.notice);
    }
}

// The fixture refuses a request id it has seen before.
test "Muse asks once for each decision and finishes the turn" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    inline for (.{ "1", "2", "3" }, 1..) |decisions, count| {
        const supervised = try runFixture(a, .{ .decisions = decisions }, .{ .prompt = "", .approval_policy = .on_request });
        defer supervised.deinit(a);
        try std.testing.expectEqual(count, supervised.asked);
        try std.testing.expect(!supervised.asked_unnamed);
        try std.testing.expectEqual(0, supervised.asked_foreign);
        try std.testing.expectEqual(count, std.mem.count(u8, supervised.sent, "approval/decide"));
        try std.testing.expect(supervised.answered);

        const full = try runFixture(a, .{ .decisions = decisions }, .{ .prompt = "", .approval_policy = .never, .thread_id = "s1" });
        defer full.deinit(a);
        try std.testing.expectEqual(0, full.asked);
        try std.testing.expectEqual(count, std.mem.count(u8, full.sent, "approval/decide"));
        try std.testing.expect(full.answered);
    }
}

test "supervised Muse is not started without a folder for temporary files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    for ([_]?[]const u8{ null, "s1" }) |thread_id| {
        const run = try runFixture(a, .{ .temp_folder = false }, .{ .prompt = "", .thread_id = thread_id });
        defer run.deinit(a);
        try std.testing.expectEqualStrings("", run.args);
        try std.testing.expect(!run.answered and !run.thread_id);
        try std.testing.expectEqualStrings(NO_TEMP_FOLDER_NOTICE, run.notice);
    }
}

// With the real bwrap, where the computer allows it.
test "supervised Muse gets the chat's folder as /tmp and keeps a project there" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    if (isDeepInTmp(temp_dir)) return error.SkipZigTest;
    const project = try arena.print("/tmp/verde-muse-project-{s}", .{tmp.sub_path});
    try std.Io.Dir.createDirAbsolute(io, project, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, project) catch {};
    var env_map = try process_env.buildAugmentedEnvMap(arena);

    const wrapper = (privateTmpArgvAlloc(arena, &env_map, "bwrap", temp_dir, project) catch null) orelse return error.SkipZigTest;
    const script = "echo x > /tmp/in-temp && echo x > in-project && pwd";
    const result = try std.process.run(arena, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ wrapper, &.{ "/bin/sh", "-c", script } }),
        .cwd = .{ .path = project },
    });
    try std.testing.expectEqualStrings(try arena.print("{s}\n", .{project}), result.stdout);
    try tmp.dir.access(io, "in-temp", .{});
    try std.Io.Dir.cwd().access(io, try arena.print("{s}/in-project", .{project}), .{});
    // The whole of `/tmp` as the project leaves nothing to keep apart.
    try std.testing.expect(try privateTmpArgvAlloc(arena, &env_map, "bwrap", temp_dir, "/tmp") == null);

    // Further down, whether the path itself says so or a link in it.
    const inner = try arena.print("{s}/inner", .{project});
    const outer = try arena.print("{s}/outer", .{temp_dir});
    try std.Io.Dir.createDirAbsolute(io, inner, .default_dir);
    try std.Io.Dir.symLinkAbsolute(io, project, outer, .{});
    try std.Io.Dir.symLinkAbsolute(io, temp_dir, try arena.print("{s}/away", .{project}), .{});
    for ([_][]const u8{ inner, try arena.print("{s}/inner", .{outer}), try arena.print("{s}/away", .{project}) }) |cwd|
        try std.testing.expect(try privateTmpArgvAlloc(arena, &env_map, "bwrap", temp_dir, cwd) == null);
    try std.testing.expect(try privateTmpArgvAlloc(arena, &env_map, "bwrap", temp_dir, outer) != null);
}

test "supervised Muse gets the person's own copies of the computer's ssh settings" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "folder", "etc/more", "usr" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][2][]const u8{
        .{ "etc/main", "Host *\n  include \"more/*.conf\"  gone\n# Include usr/not\n" },
        .{ "etc/more/one.conf", try arena.print("Include={s}/usr/policy\n", .{root}) },
        .{ "usr/linked", "User linked\n" },
        .{ "usr/policy", "User policy\n" },
        .{ "usr/not", "" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    try tmp.dir.symLink(io, "../../usr/linked", "etc/more/two.conf", .{});
    try tmp.dir.symLink(io, "../../usr/gone", "etc/more/broken.conf", .{});

    // The second start makes them anew.
    for (0..2) |_| {
        var argv: std.ArrayList([]const u8) = .empty;
        try bindSshSettings(arena, io, &argv, try arena.print("{s}/folder", .{root}), try arena.print("{s}/etc/main", .{root}));
        try std.testing.expectEqual(@as(usize, 4 * 3), argv.items.len);
        for ([_][]const u8{ "etc/main", "etc/more/one.conf", "usr/linked", "usr/policy" }) |path| {
            const real = try arena.print("{s}/{s}", .{ root, path });
            const at = for (argv.items, 0..) |item, index| {
                if (std.mem.eql(u8, item, real)) break index;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("--ro-bind", argv.items[at - 2]);
            const wanted = try tmp.dir.readFileAlloc(io, path, arena, .limited(4096));
            try std.testing.expectEqualStrings(wanted, try std.Io.Dir.cwd().readFileAlloc(io, argv.items[at - 1], arena, .limited(4096)));
            const mode = @backingInt((try std.Io.Dir.cwd().statFile(io, argv.items[at - 1], .{})).permissions);
            try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(mode & 0o777)));
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "usr/policy", .data = "User new\n" });
    }
}

test "Muse supervised chats say when hooks can answer for the person" {
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const HOOK = "{\"hooks\":{\"PermissionRequest\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}";
    const PROJECT = "This project's `.muse/hooks.json` can approve commands, and Verde can't turn that off.";
    const MAY_RUN = " Commands may run here without asking you.";
    try folders.expectNotice(null, "project", supervisedNotice, .{});
    try folders.put("project/.muse/hooks.json", HOOK);
    try folders.expectNotice(PROJECT ++ MAY_RUN, "project", supervisedNotice, .{});
    // Muse reads it only in the chat's own folder.
    try folders.put("project/app/a.txt", "");
    try folders.expectNotice(null, "project/app", supervisedNotice, .{});
    for ([_][]const u8{
        "{\"hooks\":{\"PermissionRequest\":[]}}",
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}",
        "{\"hooks\":{\"PermissionRequest\":[{\"matcher\":\"Read|Edit\",\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}",
    }) |plain| {
        try folders.put("project/.muse/hooks.json", plain);
        try folders.expectNotice(null, "project", supervisedNotice, .{});
    }
    try folders.put("project/.muse/hooks.json", "{");
    try folders.expectNotice("`.muse/hooks.json` can't be read, so Verde treats it as one that can approve." ++ MAY_RUN, "project", supervisedNotice, .{});

    const OWN = "Your own Muse hooks can approve commands, and Verde can't turn that off.";
    try folders.put("home/.config/muse/settings.json", HOOK);
    try folders.expectNotice(OWN ++ MAY_RUN, "project/app", supervisedNotice, .{});
    try folders.put("project/.muse/hooks.json", HOOK);
    try folders.expectNotice(OWN ++ " " ++ PROJECT ++ MAY_RUN, "project", supervisedNotice, .{});
}

test "Muse asks a person about another session's commands, whatever the chat's access" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    for ([_]provider_types.ApprovalPolicy{ .on_request, .never }) |policy| {
        const run = try runFixture(a, .{ .decisions = "2", .asking = "s2" }, .{ .prompt = "", .approval_policy = policy });
        defer run.deinit(a);
        try std.testing.expectEqual(2, run.asked);
        try std.testing.expectEqual(2, run.asked_foreign);
        try std.testing.expectEqual(0, run.foreign_rows);
        try std.testing.expect(!run.asked_unnamed);
        // The answer goes to the session that asked.
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const answer = (try run.params(arena.allocator(), "approval/decide")).?;
        try std.testing.expectEqualStrings("s2", acp.getOptionalObjectString(answer, "sessionId").?);
        try std.testing.expect(run.answered);
    }
}

test "Muse refuses non-once approvals with a plain notice and cancels without storing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Case = struct {
        name: []const u8,
        choices: []const u8,
        decide: provider_types.ApprovalDecision = .approve,
        policy: provider_types.ApprovalPolicy = .on_request,
        thread_id: ?[]const u8 = "s1",
        stop_before: bool = false,
        stop_during: bool = false,
        expected_choice: ?[]const u8 = null,
        expect_interrupt: bool = false,
        expect_notice: ?[]const u8 = null,
        expect_card_note: bool = false,
        expect_succeeds: bool = true,
        expect_asked: ?usize = null,
    };
    const cases = [_]Case{
        // Only session approval + one-time deny: card notes it, Allow uses one-time deny and explains why, turn continues.
        .{
            .name = "session_with_once_abort",
            .choices = "[{\"choiceId\":\"session\",\"decision\":\"approvedForSession\",\"label\":\"Allow session\",\"scope\":\"session\"},{\"choiceId\":\"abort\",\"decision\":\"abort\",\"label\":\"Reject\",\"scope\":\"once\"}]",
            .expected_choice = "abort",
            .expect_notice = "Muse only offered to allow this for the rest of the session, so Verde didn't allow it. Nothing was run.",
            .expect_card_note = true,
        },
        // Full access with only localPersistent policy amendment + one-time deny: refuses cleanly and explains why.
        .{
            .name = "full_access_only_persistent_with_once_deny",
            .choices = "[{\"choiceId\":\"amend\",\"decision\":\"approvedPolicyAmendment\",\"label\":\"Always allow\",\"scope\":\"localPersistent\"},{\"choiceId\":\"deny\",\"decision\":\"denied\",\"label\":\"Deny\",\"scope\":\"once\"}]",
            .policy = .never,
            .expected_choice = "deny",
            .expect_notice = "Muse only offered to allow this for good, so Verde didn't allow it. Nothing was run.",
            .expect_asked = 0,
        },
        // Only session approval (no one-time deny): card notes it, interrupts without approval/decide, turn ends cleanly.
        .{
            .name = "only_session_no_once_deny",
            .choices = "[{\"choiceId\":\"session\",\"decision\":\"approvedForSession\",\"label\":\"Allow session\",\"scope\":\"session\"}]",
            .expect_interrupt = true,
            .expect_notice = "Muse only offered to allow this for the rest of the session, so Verde didn't allow it. Nothing was run.",
            .expect_card_note = true,
        },
        // Only persistent reject on Decline: interrupts without approval/decide, no refusal notice.
        .{
            .name = "only_reject_persistent",
            .choices = "[{\"choiceId\":\"once\",\"decision\":\"approved\",\"label\":\"Allow once\",\"scope\":\"once\"},{\"choiceId\":\"deny_amend\",\"decision\":\"deniedPolicyAmendment\",\"label\":\"Deny always\",\"scope\":\"localPersistent\"}]",
            .decide = .deny,
            .expect_interrupt = true,
        },
        // Empty choices on Allow: card notes it, interrupts without approval/decide, explains why.
        .{
            .name = "empty_choices_allow",
            .choices = "[]",
            .expect_interrupt = true,
            .expect_notice = "Muse didn't offer to allow this just once, so Verde didn't allow it. Nothing was run.",
            .expect_card_note = true,
        },
        // Missing scope on Allow: card notes it, interrupts without approval/decide, explains why.
        .{
            .name = "missing_scope_allow",
            .choices = "[{\"choiceId\":\"once\",\"decision\":\"approved\",\"label\":\"Allow once\"}]",
            .expect_interrupt = true,
            .expect_notice = "Muse didn't offer to allow this just once, so Verde didn't allow it. Nothing was run.",
            .expect_card_note = true,
        },
        // Choice whose id/label says once while scope is localPersistent.
        .{
            .name = "label_once_but_persistent_scope",
            .choices = "[{\"choiceId\":\"allow_once\",\"decision\":\"approved\",\"label\":\"Allow once\",\"scope\":\"localPersistent\"}]",
            .expect_interrupt = true,
            .expect_notice = "Muse only offered to allow this for good, so Verde didn't allow it. Nothing was run.",
            .expect_card_note = true,
        },
        // Stopped turn before approval in Full access: interrupts without approval/decide.
        .{
            .name = "stopped_before_full_access",
            .choices = "[{\"choiceId\":\"allow_once\",\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"abort\",\"decision\":\"abort\",\"scope\":\"once\"}]",
            .policy = .never,
            .stop_before = true,
            .expect_interrupt = true,
            .expect_succeeds = false,
            .expect_asked = 0,
        },
        // Stopped turn while waiting on approval card: interrupts without approval/decide.
        .{
            .name = "stopped_during_supervised",
            .choices = "[{\"choiceId\":\"allow_once\",\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"abort\",\"decision\":\"abort\",\"scope\":\"once\"}]",
            .policy = .on_request,
            .stop_during = true,
            .expect_interrupt = true,
            .expect_succeeds = false,
            .expect_asked = 1,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("muse case={s}\n", .{case.name});
        const run = try runFixture(a, .{
            .decisions = "1",
            .choices = case.choices,
            .decide = case.decide,
            .stop_before = case.stop_before,
            .stop_during = case.stop_during,
        }, .{
            .prompt = "",
            .approval_policy = case.policy,
            .thread_id = case.thread_id,
        });
        defer run.deinit(a);
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        if (case.expected_choice) |choice_id| {
            const answer = (try run.params(arena.allocator(), "approval/decide")) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(choice_id, acp.getOptionalObjectString(answer, "choiceId") orelse "");
            try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"method\":\"turn/interrupt\"") == null);
            try std.testing.expect(run.answered);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"method\":\"approval/decide\"") == null);
        }
        if (case.expect_interrupt) {
            try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"method\":\"turn/interrupt\"") != null);
        }
        if (case.expect_notice) |expected| {
            try std.testing.expectEqualStrings(expected, run.lastMessage());
        } else {
            try std.testing.expectEqualStrings("", run.lastMessage());
        }
        if (case.expect_succeeds) {
            try std.testing.expect(run.send_succeeded);
            try std.testing.expectEqualStrings("", run.notice);
        }
        if (case.expect_asked) |asked| {
            try std.testing.expectEqual(asked, run.asked);
        }
        try std.testing.expectEqual(case.expect_card_note, run.saw_no_once_note);
    }
}

test "Muse approval choice requires unique choiceId and valid field types" {
    const Case = struct {
        json: []const u8,
        decision: provider_types.ApprovalDecision,
    };
    const cases = [_]Case{
        .{ .json = "[{\"choiceId\":\"x\",\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"x\",\"decision\":\"approvedPolicyAmendment\",\"scope\":\"localPersistent\"}]", .decision = .approve },
        .{ .json = "[{\"choiceId\":\"x\",\"decision\":\"approvedForSession\",\"scope\":\"session\"},{\"choiceId\":\"x\",\"decision\":\"denied\",\"scope\":\"once\"}]", .decision = .deny },
        .{ .json = "[5,null,\"once\",[],{\"choiceId\":7,\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"a\",\"decision\":[\"approved\"],\"scope\":\"once\"},{\"choiceId\":\"b\",\"decision\":\"approved\",\"scope\":[\"once\"]},{\"choiceId\":\"c\",\"decision\":{\"kind\":{}},\"scope\":\"once\"}]", .decision = .approve },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expect(chooseApprovalChoice(parsed.value.array.items, case.decision) == null);
    }
}

test "Muse ignores further approvals for the same chat after interrupting a refusal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const second_request = "{\"method\":\"approval/requested\",\"params\":{\"sessionId\":\"s1\",\"approvalId\":\"a2\",\"currentRequirementId\":{\"approvalId\":\"a2\",\"sourceIndex\":0},\"availableChoices\":[{\"choiceId\":\"allow_once\",\"decision\":\"approved\",\"scope\":\"once\"},{\"choiceId\":\"abort\",\"decision\":\"abort\",\"scope\":\"once\"}],\"subject\":{\"kind\":\"shell\",\"command\":\"one && two\"},\"toolName\":\"bash\",\"toolCallId\":\"c2\",\"rawArgs\":\"one && two\"}}";
    for ([_]struct { policy: provider_types.ApprovalPolicy, expected_asked: usize }{
        .{ .policy = .never, .expected_asked = 0 },
        .{ .policy = .on_request, .expected_asked = 1 },
    }) |case| {
        const run = try runFixture(a, .{
            .decisions = "1",
            .choices = "[{\"choiceId\":\"session\",\"decision\":\"approvedForSession\",\"scope\":\"session\"}]",
            .second = second_request,
        }, .{ .prompt = "", .approval_policy = case.policy, .thread_id = "s1" });
        defer run.deinit(a);
        try std.testing.expectEqual(case.expected_asked, run.asked);
        try std.testing.expect(run.send_succeeded);
        try std.testing.expectEqualStrings("", run.notice);
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"method\":\"turn/interrupt\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, run.sent, "\"method\":\"approval/decide\"") == null);
    }
}
