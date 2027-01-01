//! Claude provider harness backed by the official Claude Agent SDK.

const std = @import("std");
const builtin = @import("builtin");
const headless_provider_types = @import("headless").provider_types;
const agent_origin = @import("../platform/agent_origin.zig");
const provider_diagnostics = @import("diagnostics.zig");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const process_env = @import("../platform/env.zig");
const provider_mcp = @import("mcp.zig");
const provider_types = @import("types.zig");
const tool_request = @import("tool_request.zig");
const runtime_log = @import("../runtime/log.zig");

const MAX_BRIDGE_LINE_BYTES = 8 * 1024 * 1024;
const BRIDGE_STOP_POLL_MS = 20;
/// Claude Code normally ends a stopped turn's commands within milliseconds,
/// and one that ignores SIGTERM after 1.5 s. After this the bridge is ended
/// without waiting for it.
const BRIDGE_INTERRUPT_WAIT_MS: u64 = 5_000;
const BRIDGE_STEER_RESPONSE_WAIT_MS = 500;
/// `claude auth status` reads local credentials; a wedged CLI must not hold a
/// readiness check open past the UI's patience.
const AUTH_STATUS_DEADLINE_MS: i64 = 5_000;
const AUTH_STATUS_OUTPUT_LIMIT: usize = 64 * 1024;
/// The bridge's own usage read gives up after 12 s; this only catches a
/// bridge that cannot even get that far.
const USAGE_DEADLINE_MS: i64 = 20_000;
const USAGE_OUTPUT_LIMIT: usize = 1024 * 1024;

const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *Mutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

const ActiveBridge = struct {
    child: ?*platform_process.OwnedChild = null,
    stop_monitor: ?*BridgeStopMonitor = null,
    thread_id: ?[]u8 = null,
    pending_steer_request_id: ?u64 = null,
    steer_response_request_id: ?u64 = null,
    steer_response_accepted: bool = false,
};

const ActiveProcessState = struct {
    mutex: Mutex = .{},
    bridges: std.ArrayListUnmanaged(ActiveBridge) = .empty,
    next_steer_request_id: u64 = 1,
};

var active_process_state: ActiveProcessState = .{};

const BridgeStopMonitor = struct {
    request: ?provider_types.SendPromptRequest,
    target: *anyopaque,
    terminate: *const fn (*anyopaque) void,
    /// Asks for a graceful stop; false when the request could not be sent.
    interrupt: *const fn (*anyopaque) bool,
    interrupt_wait_ms: u64 = BRIDGE_INTERRUPT_WAIT_MS,
    /// Set by `interruptThread`, which only a user's Stop reaches.
    user_stop: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *BridgeStopMonitor) !void {
        const request = self.request orelse return;
        if (request.on_should_stop == null) return;
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    fn finish(self: *BridgeStopMonitor) void {
        self.finished.store(true, .release);
        if (self.thread) |thread| {
            self.thread = null;
            thread.join();
        }
    }

    fn watch(self: *BridgeStopMonitor) void {
        const request = self.request orelse return;
        const should_stop = request.on_should_stop orelse return;
        while (!self.finished.load(.acquire)) {
            // Read after `should_stop`: both come from the same Stop.
            const stopping = should_stop(request.stream_context);
            const user_stop = self.user_stop.load(.acquire) or
                if (request.on_user_stop) |callback| callback(request.stream_context) else false;
            if (stopping or user_stop) {
                self.cancelled.store(true, .release);
                // Only a user's Stop ends the turn's commands. A turn that is
                // suspended for a daemon restart carries on afterwards.
                if (user_stop and self.interrupt(self.target) and self.waitForInterrupt()) return;
                self.terminate(self.target);
                return;
            }
            platform_runtime.sleepMillis(BRIDGE_STOP_POLL_MS);
        }
    }

    /// True once the bridge has ended.
    fn waitForInterrupt(self: *BridgeStopMonitor) bool {
        const deadline = platform_runtime.monotonicTimestampNs() + self.interrupt_wait_ms * std.time.ns_per_ms;
        while (!self.finished.load(.acquire)) {
            if (platform_runtime.monotonicTimestampNs() >= deadline) return false;
            platform_runtime.sleepMillis(BRIDGE_STOP_POLL_MS);
        }
        return true;
    }
};

fn interruptBridgeChild(context: *anyopaque) bool {
    const child: *platform_process.OwnedChild = @ptrCast(@alignCast(context));
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    // An unregistered child is already being reaped.
    if (activeBridgeIndexForChildLocked(child) == null) return true;
    const stdin = child.child.stdin orelse return false;
    writeJsonLine(std.heap.page_allocator, stdin, .{ .type = "interrupt" }) catch return false;
    return true;
}

fn terminateBridgeChild(context: *anyopaque) void {
    const child: *platform_process.OwnedChild = @ptrCast(@alignCast(context));
    child.terminateTree();
}

const CLAUDE_SLASH_COMMANDS = [_]provider_types.ProviderSlashCommand{
    .{
        .id = .usage,
        .name = "/usage",
        .summary = "Show Claude session cost, token, context, and plan usage estimates.",
        .usage = "/usage",
        .requires_thread = false,
    },
    .{
        .id = .compact,
        .name = "/compact",
        .summary = "Compact the current Claude Code session context when the SDK exposes the command.",
        .usage = "/compact [instructions]",
        .requires_thread = true,
    },
    .{
        .id = .custom,
        .name = "/code-review",
        .summary = "Run Claude's code-review skill for the current workspace or instructions.",
        .usage = "/code-review [instructions]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/debug",
        .summary = "Run Claude's debugging skill with optional symptoms or context.",
        .usage = "/debug [symptoms]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/loop",
        .summary = "Run Claude's iterative implementation/test loop skill.",
        .usage = "/loop [goal]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/batch",
        .summary = "Run Claude's batch skill for multi-step or parallelizable work.",
        .usage = "/batch [goal]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/skills",
        .summary = "List or use Claude skills exposed by the SDK for this project.",
        .usage = "/skills [query]",
        .requires_thread = false,
    },
};

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return CLAUDE_SLASH_COMMANDS[0..];
}

pub const Config = struct {
    executable: []const u8 = "node",
    claude_executable: []const u8 = "claude",
    cwd: ?[]const u8 = null,
    /// Null finds the one that belongs to this Verde. Tests bring their own.
    bridge_path: ?[]const u8 = null,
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
        return switch (request.command) {
            .usage, .compact, .custom => self.runBridgeSlashCommand(allocator, request),
            else => error.UnsupportedOperation,
        };
    }

    fn runBridgeSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        const command_name = slashCommandName(request) orelse return error.UnsupportedOperation;
        var response = try self.runBridge(.{
            .provider = "claude",
            .command = "run_slash_command",
            .thread_id = request.thread_id,
            .slash_command = command_name,
            .raw_text = request.raw_text,
            .args = request.args,
            .cwd = if (request.cwd) |cwd| cwd else self.config.cwd,
            .approval_policy = @tagName(if (request.supervised) provider_types.ApprovalPolicy.on_request else .never),
            .sandbox_mode = @tagName(if (request.supervised) provider_types.SandboxMode.workspace_write else .danger_full_access),
            .claude_executable = self.config.claude_executable,
        }, null);
        defer response.deinit(self.allocator);

        const result = response.result orelse return error.ClaudeRequestFailed;
        return slashCommandResultAlloc(allocator, result);
    }

    /// Asks the CLI's own `auth status` first: it reads local credentials
    /// without starting a session or calling the API. CLIs too old to have it
    /// fall back to the bridge's (session-free) SDK account read.
    pub fn authState(self: *Client) !provider_types.AuthState {
        if (self.cliAuthState()) |state| return state;
        var response = try self.runBridge(.{ .provider = "claude", .command = "auth", .cwd = self.config.cwd, .claude_executable = self.config.claude_executable }, null);
        defer response.deinit(self.allocator);

        const result = response.result orelse return .unknown;
        const state = getOptionalObjectString(result, "state") orelse return .unknown;
        if (std.mem.eql(u8, state, "signed_in")) return .signed_in;
        if (std.mem.eql(u8, state, "signed_out")) return .signed_out;
        return .unknown;
    }

    /// Result of `claude auth status --json`, or null when this CLI cannot
    /// answer it (missing subcommand, unparsable output).
    fn cliAuthState(self: *Client) ?provider_types.AuthState {
        var env_map = process_env.buildAugmentedEnvMap(self.allocator) catch return null;
        defer env_map.deinit();
        const executable = process_env.resolveExecutableInEnvMapAlloc(
            self.allocator,
            &env_map,
            claudeExecutableName(self.config.claude_executable, &env_map),
        ) catch return null;
        defer self.allocator.free(executable);

        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const result = std.process.run(self.allocator, threaded.io(), .{
            .argv = &.{ executable, "auth", "status", "--json" },
            // Project settings (apiKeyHelper, env) can change the answer.
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .stdout_limit = .limited(AUTH_STATUS_OUTPUT_LIMIT),
            .stderr_limit = .limited(AUTH_STATUS_OUTPUT_LIMIT),
            .timeout = .{ .duration = .{
                .raw = .fromMilliseconds(AUTH_STATUS_DEADLINE_MS),
                .clock = .awake,
            } },
        }) catch |err| return if (err == error.Timeout) .unknown else null;
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        // Signed out exits 1 with the same JSON shape; the body decides.
        return authStateFromStatusJson(self.allocator, result.stdout);
    }

    /// Plan usage from the bridge's turn-free `usage` read: its last `result`
    /// or `error` line, for `usage.normalizedUsage`. The request travels in
    /// the environment so no stdin is needed, and the bridge is killed at the
    /// deadline if the SDK or CLI wedges (the bridge gives up sooner itself).
    pub fn readUsageAlloc(self: *Client, allocator: std.mem.Allocator) ![]u8 {
        var env_map = try process_env.buildAugmentedEnvMap(self.allocator);
        defer env_map.deinit();
        const executable = try process_env.resolveExecutableInEnvMapAlloc(self.allocator, &env_map, self.config.executable);
        defer self.allocator.free(executable);
        const bridge_path = try providerBridgePathAlloc(self.allocator);
        defer self.allocator.free(bridge_path);
        const request = try std.json.Stringify.valueAlloc(self.allocator, .{
            .provider = "claude",
            .command = "usage",
            .claude_executable = self.config.claude_executable,
        }, .{});
        defer self.allocator.free(request);
        try env_map.put("VERDE_PROVIDER_REQUEST", request);

        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const result = try std.process.run(self.allocator, threaded.io(), .{
            .argv = &.{ executable, bridge_path },
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .stdout_limit = .limited(USAGE_OUTPUT_LIMIT),
            .stderr_limit = .limited(USAGE_OUTPUT_LIMIT),
            .timeout = .{ .duration = .{
                .raw = .fromMilliseconds(USAGE_DEADLINE_MS),
                .clock = .awake,
            } },
        });
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        const line = lastBridgeAnswerLine(self.allocator, result.stdout) orelse return error.ClaudeRequestFailed;
        return allocator.dupe(u8, line);
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        var response = try self.runBridge(.{ .provider = "claude", .command = "list_threads", .cwd = self.config.cwd, .claude_executable = self.config.claude_executable }, null);
        defer response.deinit(self.allocator);

        const result = response.result orelse return allocator.alloc(provider_types.ChatThreadSummary, 0);
        const threads_value = getObjectField(result, "threads") orelse return allocator.alloc(provider_types.ChatThreadSummary, 0);
        if (threads_value != .array) return allocator.alloc(provider_types.ChatThreadSummary, 0);

        var threads: std.ArrayList(provider_types.ChatThreadSummary) = .empty;
        defer threads.deinit(allocator);
        for (threads_value.array.items) |thread| {
            if (thread != .object) continue;
            const id = getOptionalObjectString(thread, "id") orelse continue;
            const title = getOptionalObjectString(thread, "title") orelse id;
            try threads.append(allocator, .{
                .id = try allocator.dupe(u8, id),
                .title = try allocator.dupe(u8, title),
            });
        }
        return threads.toOwnedSlice(allocator);
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var response = try self.runBridge(.{ .provider = "claude", .command = "list_models", .cwd = self.config.cwd, .claude_executable = self.config.claude_executable }, null);
        defer response.deinit(self.allocator);

        const result = response.result orelse return allocator.alloc(provider_types.ModelInfo, 0);
        const models_value = getObjectField(result, "models") orelse return allocator.alloc(provider_types.ModelInfo, 0);
        if (models_value != .array) return allocator.alloc(provider_types.ModelInfo, 0);

        var models: std.ArrayList(provider_types.ModelInfo) = .empty;
        defer models.deinit(allocator);
        for (models_value.array.items) |model| {
            if (model != .object) continue;
            const id = getOptionalObjectString(model, "id") orelse continue;
            const name = getOptionalObjectString(model, "name") orelse id;
            const reasoning_supported = getOptionalObjectBool(model, "reasoning_supported") orelse true;
            const effort_values = try parseStringArrayField(allocator, model, "supported_effort_levels");
            errdefer if (effort_values) |values| {
                for (values) |value| allocator.free(value);
                allocator.free(values);
            };
            try models.append(allocator, .{
                .provider_id = try allocator.dupe(u8, "claude"),
                .provider_name = try allocator.dupe(u8, "Claude"),
                .model_id = try allocator.dupe(u8, id),
                .model_name = try allocator.dupe(u8, name),
                .reasoning_supported = reasoning_supported,
                .claude_effort_values = effort_values,
            });
        }
        return models.toOwnedSlice(allocator);
    }

    pub fn readThread(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        var response = try self.runBridge(.{
            .provider = "claude",
            .command = "read_thread",
            .cwd = self.config.cwd,
            .thread_id = thread_id,
            .claude_executable = self.config.claude_executable,
        }, null);
        defer response.deinit(self.allocator);

        const result = response.result orelse return error.MissingSessionId;
        const id = getOptionalObjectString(result, "thread_id") orelse thread_id;
        const title = getOptionalObjectString(result, "title") orelse id;
        const model_id = getOptionalObjectString(result, "model_id");
        const messages_value = getObjectField(result, "messages");

        var messages: std.ArrayList(provider_types.ChatMessage) = .empty;
        defer {
            for (messages.items) |message| {
                allocator.free(message.author);
                allocator.free(message.body);
            }
            messages.deinit(allocator);
        }

        if (messages_value != null and messages_value.? == .array) {
            for (messages_value.?.array.items) |message| {
                if (message != .object) continue;
                const body = getOptionalObjectString(message, "text") orelse continue;
                const role_text = getOptionalObjectString(message, "role") orelse "assistant";
                const role = parseRole(role_text);
                try messages.append(allocator, .{
                    .role = role,
                    .author = try allocator.dupe(u8, role_text),
                    .body = try allocator.dupe(u8, body),
                });
            }
        }

        const owned_messages = try messages.toOwnedSlice(allocator);
        messages = .empty;
        return .{
            .thread_id = try allocator.dupe(u8, id),
            .title = try allocator.dupe(u8, title),
            .model_id = if (model_id) |model| try allocator.dupe(u8, model) else null,
            .messages = owned_messages,
        };
    }

    /// Fork `thread_id` so it ends just before the prompt Verde sent with
    /// `target_uuid` (rewind). The original session is left intact; no model
    /// turn runs and no file is touched.
    pub fn forkBefore(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
        target_uuid: []const u8,
    ) !ForkBeforeResult {
        var response = try self.runBridge(.{
            .provider = "claude",
            .command = "fork_before",
            .cwd = self.config.cwd,
            .thread_id = thread_id,
            .target_uuid = target_uuid,
            .claude_executable = self.config.claude_executable,
        }, null);
        defer response.deinit(self.allocator);
        const result = response.result orelse return error.ClaudeRequestFailed;
        return parseForkBeforeResult(allocator, result);
    }

    pub fn sendPrompt(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        const image_attachments = try collectImageAttachments(allocator, request);
        defer allocator.free(image_attachments);

        var mcp_connection = if (provider_mcp.turnChatKey() != null and !request.mid_task_reply)
            provider_mcp.loadHttpConnection(allocator) catch null
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        if (mcp_connection == null) provider_mcp.noteKeyWithheld();

        const bridge_request = BridgeSendPromptRequest{
            .provider = "claude",
            .command = "send_prompt",
            .thread_id = request.thread_id,
            .prompt = request.prompt,
            .user_message_uuid = request.user_message_uuid,
            .mid_task_reply = request.mid_task_reply,
            .images = image_attachments,
            .cwd = request.cwd orelse self.config.cwd,
            .workspace_roots = request.workspace_roots,
            .model = request.model,
            .reasoning_effort = if (request.reasoning_effort) |effort| @tagName(effort) else null,
            .approval_policy = if (request.approval_policy) |policy| @tagName(policy) else null,
            .sandbox_mode = if (request.sandbox_mode) |mode| @tagName(mode) else null,
            .claude_executable = self.config.claude_executable,
            .verde_mcp = if (mcp_connection) |connection| .{ .url = connection.url, .chat_key = provider_mcp.turnChatKey().? } else null,
        };
        var response = try self.runBridge(bridge_request, request);
        defer response.deinit(self.allocator);

        const result = response.result orelse return error.ClaudeRequestFailed;
        const thread_id = getOptionalObjectString(result, "thread_id") orelse request.thread_id orelse return error.MissingSessionId;
        const reply_text = getOptionalObjectString(result, "reply_text") orelse "";

        return .{
            .thread_id = try allocator.dupe(u8, thread_id),
            .reply_text = try allocator.dupe(u8, reply_text),
        };
    }

    pub fn interruptThread(self: *Client, request: provider_types.InterruptThreadRequest) !void {
        _ = self;
        active_process_state.mutex.lock();
        defer active_process_state.mutex.unlock();
        const index = activeBridgeIndexForThreadLocked(request.thread_id) orelse return;
        const bridge = active_process_state.bridges.items[index];
        const child = bridge.child orelse return;
        // The turn's own monitor stops it, so its commands end with it.
        if (bridge.stop_monitor) |monitor| {
            monitor.user_stop.store(true, .release);
            return;
        }
        child.terminateTree();
    }

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        active_process_state.mutex.lock();
        const bridge_index = activeBridgeIndexForThreadLocked(request.thread_id) orelse {
            active_process_state.mutex.unlock();
            return error.SteerNotDelivered;
        };
        const bridge = &active_process_state.bridges.items[bridge_index];
        const child = bridge.child orelse {
            active_process_state.mutex.unlock();
            return error.SteerNotDelivered;
        };
        if (bridge.pending_steer_request_id != null) {
            active_process_state.mutex.unlock();
            return error.SteerNotDelivered;
        }
        const stdin = child.child.stdin orelse {
            active_process_state.mutex.unlock();
            return error.SteerNotDelivered;
        };
        const request_id = active_process_state.next_steer_request_id;
        active_process_state.next_steer_request_id +%= 1;
        if (active_process_state.next_steer_request_id == 0) active_process_state.next_steer_request_id = 1;
        bridge.pending_steer_request_id = request_id;
        bridge.steer_response_request_id = null;
        writeJsonLine(self.allocator, stdin, .{
            .type = "steer_prompt",
            .next_step = request.next_step,
            .request_id = request_id,
            .prompt = request.prompt,
            .images = request.images,
        }) catch |err| {
            bridge.pending_steer_request_id = null;
            active_process_state.mutex.unlock();
            return err;
        };
        active_process_state.mutex.unlock();

        var waited_ms: usize = 0;
        while (waited_ms < BRIDGE_STEER_RESPONSE_WAIT_MS) : (waited_ms += 1) {
            active_process_state.mutex.lock();
            const current_index = activeBridgeIndexForChildLocked(child) orelse {
                active_process_state.mutex.unlock();
                return error.ClaudeActiveTurnNotSteerable;
            };
            const current = &active_process_state.bridges.items[current_index];
            if (current.steer_response_request_id == request_id) {
                const accepted = current.steer_response_accepted;
                current.pending_steer_request_id = null;
                current.steer_response_request_id = null;
                active_process_state.mutex.unlock();
                // An explicit bridge refusal is a definite non-delivery.
                if (!accepted) return error.SteerNotDelivered;
                return;
            }
            active_process_state.mutex.unlock();
            platform_runtime.sleepMillis(1);
        }

        active_process_state.mutex.lock();
        if (activeBridgeIndexForChildLocked(child)) |current_index| {
            const current = &active_process_state.bridges.items[current_index];
            if (current.pending_steer_request_id == request_id) current.pending_steer_request_id = null;
        }
        active_process_state.mutex.unlock();
        return error.ClaudeSteerResponseTimeout;
    }

    fn runBridge(self: *Client, payload: anytype, stream_request: ?provider_types.SendPromptRequest) !BridgeResponse {
        var env_map = try process_env.buildAugmentedEnvMap(self.allocator);
        defer env_map.deinit();

        const executable = try process_env.resolveExecutableInEnvMapAlloc(self.allocator, &env_map, self.config.executable);
        defer self.allocator.free(executable);

        const bridge_path = if (self.config.bridge_path) |path| try self.allocator.dupe(u8, path) else try providerBridgePathAlloc(self.allocator);
        defer self.allocator.free(bridge_path);
        // The others only read, and run no agent.
        const runs_agent = stream_request != null or std.mem.eql(u8, payload.command, "run_slash_command");

        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        runtime_log.trace("claude.runBridge spawning cwd={s} bridge={s}", .{ self.config.cwd orelse "(inherit)", bridge_path });
        var child = try platform_process.spawn(self.allocator, threaded.io(), .{
            .argv = &.{ executable, bridge_path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .scope = if (runs_agent) .agent else null,
        });
        errdefer child.kill(threaded.io());
        var stop_monitor: BridgeStopMonitor = .{
            .request = stream_request,
            .target = &child,
            .terminate = terminateBridgeChild,
            .interrupt = interruptBridgeChild,
        };
        const watched = if (stream_request) |request| request.on_should_stop != null else false;
        try registerActiveChild(&child, if (watched) &stop_monitor else null, if (stream_request) |request| request.thread_id else null);
        defer unregisterActiveChild(&child);
        try stop_monitor.start();
        defer stop_monitor.finish();

        try writeJsonLine(self.allocator, child.child.stdin.?, payload);
        const keep_stdin_open = stream_request != null;
        if (!keep_stdin_open) {
            child.child.stdin.?.close(threaded.io());
            child.child.stdin = null;
        }

        var response: BridgeResponse = .{};
        errdefer response.deinit(self.allocator);

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = child.child.stdout.?.reader(threaded.io(), &read_buffer);
        while (true) {
            const maybe_line = takeBridgeLineAlloc(self.allocator, &reader.interface) catch |err| {
                if (stop_monitor.cancelled.load(.acquire)) return error.ClaudeTurnInterrupted;
                return err;
            };
            if (maybe_line == null) break;
            defer self.allocator.free(maybe_line.?);
            const line = std.mem.trimEnd(u8, maybe_line.?, "\r");
            if (line.len == 0) continue;
            try self.handleBridgeLine(line, stream_request, child.child.stdin, &child, &response);
        }

        // Stop exposing the pointer before wait closes its platform handles.
        unregisterActiveChild(&child);
        const term = child.wait(threaded.io()) catch |err| {
            stop_monitor.finish();
            if (stop_monitor.cancelled.load(.acquire)) return error.ClaudeTurnInterrupted;
            return err;
        };
        stop_monitor.finish();
        if (child.child.stdin) |stdin| {
            stdin.close(threaded.io());
            child.child.stdin = null;
        }
        child.child.stdout = null;
        if (stop_monitor.cancelled.load(.acquire)) return error.ClaudeTurnInterrupted;
        if (response.error_message) |message| {
            provider_diagnostics.logError(.claude_bridge, null, message);
            if (stream_request) |request| {
                if (request.on_failure) |on_failure| {
                    on_failure(request.stream_context, message);
                }
            }
            return error.ClaudeRequestFailed;
        }
        switch (term) {
            .exited => |code| if (code != 0) return error.ClaudeRequestFailed,
            else => return error.ClaudeRequestFailed,
        }
        runtime_log.trace("claude.runBridge completed", .{});
        return response;
    }

    fn handleBridgeLine(
        self: *Client,
        line: []const u8,
        stream_request: ?provider_types.SendPromptRequest,
        stdin: ?std.Io.File,
        child: *platform_process.OwnedChild,
        response: *BridgeResponse,
    ) !void {
        if (line.len > MAX_BRIDGE_LINE_BYTES) return error.ClaudeMessageTooLarge;
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();

        const kind = getOptionalObjectString(parsed.value, "type") orelse {
            parsed.deinit();
            return;
        };
        if (std.mem.eql(u8, kind, "error")) {
            response.replaceError(self.allocator, getOptionalObjectString(parsed.value, "message") orelse "Claude provider request failed.") catch {};
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "chat_key_withheld")) {
            provider_mcp.noteKeyWithheld();
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "thread_id")) {
            if (getOptionalObjectString(parsed.value, "thread_id")) |thread_id| {
                setActiveThreadId(child, thread_id);
                if (stream_request) |request| {
                    if (request.on_thread_id) |on_thread_id| {
                        on_thread_id(request.stream_context, thread_id);
                    }
                }
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "interrupted")) {
            // Stop SIGKILLs Claude before it saves its cumulative session totals;
            // tell the usage ledger so the prior saved baseline isn't overwritten.
            if (stream_request) |request| {
                if (request.on_usage) |on_usage| {
                    on_usage(request.stream_context, .{
                        .mode = .session_total,
                        .key = "claude:unsaved;unsaved=1",
                        .model = "",
                        .cost_basis = .unavailable,
                    });
                }
            }
            // The turn's commands have ended. SIGKILL, because Claude Code
            // ends its background commands too when it exits by itself.
            child.forceTerminateTree();
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "steer_response")) {
            const request_id = getOptionalObjectInt(parsed.value, "request_id") orelse {
                parsed.deinit();
                return;
            };
            if (request_id >= 0) {
                recordSteerResponse(child, @intCast(request_id), getOptionalObjectBool(parsed.value, "accepted") orelse false);
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "delta")) {
            if (stream_request) |request| {
                if (request.on_stream_delta) |on_stream_delta| {
                    if (getOptionalObjectString(parsed.value, "text")) |text| {
                        on_stream_delta(request.stream_context, text);
                    }
                }
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "stream_event")) {
            if (stream_request) |request| {
                if (request.on_stream_event) |on_stream_event| {
                    const title = getOptionalObjectString(parsed.value, "title") orelse "Claude";
                    const body = getOptionalObjectString(parsed.value, "body") orelse "";
                    on_stream_event(request.stream_context, .{ .message = .{ .title = title, .body = body } });
                }
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "supervised_notice")) {
            if (stream_request) |request| {
                if (request.on_stream_event) |on_stream_event| {
                    if (getOptionalObjectString(parsed.value, "body")) |body| on_stream_event(request.stream_context, .{ .supervised_notice = .{
                        .body = body,
                        .only_after = getOptionalObjectString(parsed.value, "only_after"),
                    } });
                }
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "tool_call_event")) {
            if (stream_request) |request| {
                _ = emitBridgeToolCallEvent(parsed.value, request);
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "diff_event")) {
            if (stream_request) |request| {
                _ = try emitBridgeDiffEvent(parsed.value, request);
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "usage")) {
            if (stream_request) |request| {
                emitBridgeUsageEvent(parsed.value, request);
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "approval_request")) {
            if (stream_request) |request| {
                if (request.on_approval_request) |on_approval_request| {
                    const request_id = getOptionalObjectInt(parsed.value, "request_id") orelse {
                        parsed.deinit();
                        return;
                    };
                    const call_id = getOptionalObjectString(parsed.value, "call_id") orelse "claude-tool";
                    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
                    defer arena_state.deinit();
                    const decision = on_approval_request(request.stream_context, .{
                        .call_id = call_id,
                        .details = try approvalDetails(arena_state.allocator(), parsed.value),
                        .tool = if (getObjectField(parsed.value, "tool")) |tool| bridgeToolCall(tool) else null,
                        .claude_meta = .{
                            .tool_name = getOptionalObjectString(parsed.value, "tool_name") orelse "",
                            .input = getObjectField(parsed.value, "input") orelse .null,
                            .cwd = getOptionalObjectString(parsed.value, "cwd"),
                            .blocked_path = getOptionalObjectString(parsed.value, "blocked_path"),
                            .decision_reason_type = getOptionalObjectString(parsed.value, "decision_reason_type"),
                            .suppress_always_allow_rule = getOptionalObjectBool(parsed.value, "suppress_always_allow_rule") orelse false,
                            .matched_ask_rule = getOptionalObjectBool(parsed.value, "matched_ask_rule") orelse false,
                            .requires_user_interaction = getOptionalObjectBool(parsed.value, "requires_user_interaction") orelse false,
                            .default_to_no = getOptionalObjectBool(parsed.value, "default_to_no") orelse false,
                            .auto_mode_unchecked = getOptionalObjectBool(parsed.value, "auto_mode_unchecked") orelse false,
                            .server_policy_ask_only = getOptionalObjectBool(parsed.value, "server_policy_ask_only") orelse false,
                            .plan_floor_ask_only = getOptionalObjectBool(parsed.value, "plan_floor_ask_only") orelse false,
                            .checked_call_ask_only = getOptionalObjectBool(parsed.value, "checked_call_ask_only") orelse false,
                            .agent_id = getOptionalObjectString(parsed.value, "agent_id"),
                        },
                    });
                    if (stdin) |input| {
                        try writeJsonLine(self.allocator, input, .{
                            .type = "approval_response",
                            .request_id = request_id,
                            .decision = if (decision == .approve) "approve" else "deny",
                        });
                    }
                }
            }
            parsed.deinit();
            return;
        }
        if (std.mem.eql(u8, kind, "result")) {
            if (response.result_tree) |*old| old.deinit();
            response.result_tree = parsed;
            response.result = parsed.value;
            return;
        }
        parsed.deinit();
    }
};

/// What the bridge says about a tool Claude wants to use.
fn approvalDetails(arena: std.mem.Allocator, event: std.json.Value) !provider_types.ApprovalDetails {
    const name = getOptionalObjectString(event, "tool_name") orelse "";
    var details = try tool_request.read(arena, .{
        .agent = "Claude",
        .name = name,
        .own = !std.mem.startsWith(u8, name, "mcp__"),
        .input = getObjectField(event, "input") orelse .null,
    });
    if (getOptionalObjectString(event, "agent_id")) |agent_id| if (agent_id.len > 0) {
        details.from = .sub_agent;
    };
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.appendSlice(arena, details.notes);
    if (getOptionalObjectBool(event, "background") orelse false) for (details.notes) |note| {
        if (std.mem.eql(u8, note, tool_request.BACKGROUND)) break;
    } else try notes.append(arena, tool_request.BACKGROUND);
    // For a command they repeat that it needs an answer.
    if (details.kind != .command) {
        if (getOptionalObjectString(event, "blocked_path")) |path| try notes.append(arena, try std.fmt.allocPrint(arena, "Claude Code stopped at {s}", .{path}));
        if (getOptionalObjectString(event, "decision_reason")) |reason| try notes.append(arena, try std.fmt.allocPrint(arena, "Claude Code says: {s}", .{reason}));
    }
    details.notes = notes.items;
    return details;
}

pub fn shutdownOwnedServer() void {
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    for (active_process_state.bridges.items) |bridge| {
        if (bridge.child) |child| child.terminateTree();
    }
}

fn takeBridgeLineAlloc(allocator: std.mem.Allocator, reader: *std.Io.Reader) !?[]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();

    _ = reader.streamDelimiterLimit(&writer.writer, '\n', .limited(MAX_BRIDGE_LINE_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => return error.ClaudeMessageTooLarge,
        else => return err,
    };
    const has_bytes = writer.written().len > 0;
    _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => {
            if (!has_bytes) {
                writer.deinit();
                return null;
            }
        },
        else => return err,
    };
    return try writer.toOwnedSlice();
}

fn registerActiveChild(child: *platform_process.OwnedChild, stop_monitor: ?*BridgeStopMonitor, thread_id: ?[]const u8) !void {
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    const owned_thread_id = if (thread_id) |value| try std.heap.page_allocator.dupe(u8, value) else null;
    errdefer if (owned_thread_id) |value| std.heap.page_allocator.free(value);
    try active_process_state.bridges.append(std.heap.page_allocator, .{
        .child = child,
        .stop_monitor = stop_monitor,
        .thread_id = owned_thread_id,
    });
}

fn unregisterActiveChild(child: *platform_process.OwnedChild) void {
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    const index = activeBridgeIndexForChildLocked(child) orelse return;
    const bridge = active_process_state.bridges.swapRemove(index);
    if (bridge.thread_id) |thread_id| std.heap.page_allocator.free(thread_id);
}

fn activeBridgeIndexForChildLocked(child: *platform_process.OwnedChild) ?usize {
    for (active_process_state.bridges.items, 0..) |bridge, index| {
        if (bridge.child == child) return index;
    }
    return null;
}

fn activeBridgeIndexForThreadLocked(thread_id: []const u8) ?usize {
    for (active_process_state.bridges.items, 0..) |bridge, index| {
        if (bridge.thread_id) |active_thread_id| {
            if (std.mem.eql(u8, active_thread_id, thread_id)) return index;
        }
    }
    return null;
}

fn setActiveThreadId(child: *platform_process.OwnedChild, thread_id: []const u8) void {
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    const owned = std.heap.page_allocator.dupe(u8, thread_id) catch return;
    const index = activeBridgeIndexForChildLocked(child) orelse {
        std.heap.page_allocator.free(owned);
        return;
    };
    const bridge = &active_process_state.bridges.items[index];
    if (bridge.thread_id) |old| std.heap.page_allocator.free(old);
    bridge.thread_id = owned;
}

fn recordSteerResponse(child: *platform_process.OwnedChild, request_id: u64, accepted: bool) void {
    active_process_state.mutex.lock();
    defer active_process_state.mutex.unlock();
    const index = activeBridgeIndexForChildLocked(child) orelse return;
    const bridge = &active_process_state.bridges.items[index];
    if (bridge.pending_steer_request_id != request_id) return;
    bridge.steer_response_request_id = request_id;
    bridge.steer_response_accepted = accepted;
}

const BridgeResponse = struct {
    result_tree: ?std.json.Parsed(std.json.Value) = null,
    result: ?std.json.Value = null,
    error_message: ?[]u8 = null,

    fn deinit(self: *BridgeResponse, allocator: std.mem.Allocator) void {
        if (self.result_tree) |*tree| tree.deinit();
        if (self.error_message) |message| allocator.free(message);
        self.* = .{};
    }

    fn replaceError(self: *BridgeResponse, allocator: std.mem.Allocator, message: []const u8) !void {
        if (self.error_message) |old| allocator.free(old);
        self.error_message = try allocator.dupe(u8, message);
    }
};

/// Outcome of a `fork_before` bridge call. Strings are allocator-owned.
pub const ForkBeforeResult = union(enum) {
    /// New session that ends just before the target prompt.
    forked: []u8,
    /// The target was the session's first prompt: start a fresh session.
    fresh,
    /// The session cannot be forked there (reason for logs).
    unsupported: []u8,

    pub fn deinit(self: ForkBeforeResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .forked, .unsupported => |value| allocator.free(value),
            .fresh => {},
        }
    }
};

pub fn parseForkBeforeResult(allocator: std.mem.Allocator, result: std.json.Value) !ForkBeforeResult {
    const status = getOptionalObjectString(result, "status") orelse return error.ClaudeRequestFailed;
    if (std.mem.eql(u8, status, "forked")) {
        const id = getOptionalObjectString(result, "thread_id") orelse return error.ClaudeRequestFailed;
        if (id.len == 0) return error.ClaudeRequestFailed;
        return .{ .forked = try allocator.dupe(u8, id) };
    }
    if (std.mem.eql(u8, status, "fresh")) return .fresh;
    return .{ .unsupported = try allocator.dupe(u8, getOptionalObjectString(result, "reason") orelse status) };
}

test "claude fork_before results parse into forked, fresh, and unsupported" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ "{\"type\":\"result\",\"status\":\"forked\",\"thread_id\":\"s2\"}", "forked" },
        .{ "{\"type\":\"result\",\"status\":\"fresh\",\"thread_id\":null}", "fresh" },
        .{ "{\"type\":\"result\",\"status\":\"unsupported\",\"reason\":\"message not found\"}", "unsupported" },
    };
    inline for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, case[0], .{});
        defer parsed.deinit();
        const result = try parseForkBeforeResult(allocator, parsed.value);
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings(case[1], @tagName(result));
        if (result == .forked) try std.testing.expectEqualStrings("s2", result.forked);
    }
    const bad = try std.json.parseFromSlice(std.json.Value, allocator, "{\"status\":\"forked\"}", .{});
    defer bad.deinit();
    try std.testing.expectError(error.ClaudeRequestFailed, parseForkBeforeResult(allocator, bad.value));
}

const BridgeSendPromptRequest = struct {
    mid_task_reply: bool = false,
    provider: []const u8,
    command: []const u8,
    thread_id: ?[]const u8 = null,
    prompt: []const u8,
    user_message_uuid: ?[]const u8 = null,
    images: []const provider_types.ImageAttachment = &.{},
    cwd: ?[]const u8 = null,
    workspace_roots: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    approval_policy: ?[]const u8 = null,
    sandbox_mode: ?[]const u8 = null,
    claude_executable: []const u8,
    /// Private: goes to the bridge over stdin and no further than the
    /// headers of the chat's own `verde` server.
    verde_mcp: ?struct { url: []const u8, chat_key: []const u8 } = null,
};

fn collectImageAttachments(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
) ![]const provider_types.ImageAttachment {
    const legacy_count: usize = if (request.image) |legacy|
        if (containsImagePath(request.images, legacy.path)) 0 else 1
    else
        0;
    const images = try allocator.alloc(provider_types.ImageAttachment, request.images.len + legacy_count);
    @memcpy(images[0..request.images.len], request.images);
    if (request.image) |legacy| {
        if (legacy_count == 1) images[request.images.len] = legacy;
    }
    return images;
}

fn containsImagePath(images: []const provider_types.ImageAttachment, path: []const u8) bool {
    for (images) |image| {
        if (std.mem.eql(u8, image.path, path)) return true;
    }
    return false;
}

/// Mirrors the bridge's `pathToClaudeCodeExecutable`: an explicit config
/// wins, then Verde's and the SDK's executable overrides.
fn claudeExecutableName(configured: []const u8, env_map: *const std.process.Environ.Map) []const u8 {
    if (!std.mem.eql(u8, configured, "claude")) return configured;
    for ([_][]const u8{ "VERDE_CLAUDE_CODE_EXECUTABLE", "CLAUDE_CODE_EXECUTABLE" }) |name| {
        if (env_map.get(name)) |value| {
            if (value.len > 0) return value;
        }
    }
    return configured;
}

/// Last `result` or `error` line the bridge printed, if any.
fn lastBridgeAnswerLine(allocator: std.mem.Allocator, stdout: []const u8) ?[]const u8 {
    var answer: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] != '{') continue;
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch continue;
        defer parsed.deinit();
        const kind = getOptionalObjectString(parsed.value, "type") orelse continue;
        if (std.mem.eql(u8, kind, "result") or std.mem.eql(u8, kind, "error")) answer = line;
    }
    return answer;
}

/// `loggedIn` covers OAuth, API keys, and cloud providers (Bedrock, Vertex).
fn authStateFromStatusJson(allocator: std.mem.Allocator, stdout: []const u8) ?provider_types.AuthState {
    const body = std.mem.trim(u8, stdout, &std.ascii.whitespace);
    if (body.len == 0) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    const logged_in = getOptionalObjectBool(parsed.value, "loggedIn") orelse return null;
    return if (logged_in) .signed_in else .signed_out;
}

fn providerBridgePathAlloc(allocator: std.mem.Allocator) ![]u8 {
    const exe_path = try platform_runtime.executablePathAlloc(allocator);
    defer allocator.free(exe_path);
    const exe_dir = std.fs.path.dirname(exe_path) orelse return error.FileNotFound;

    var installed = try providerBridgeInstalledPathsAlloc(allocator, builtin.os.tag, exe_dir);
    defer deinitOwnedPaths(allocator, &installed);
    for (installed.items) |candidate| {
        if (pathExists(allocator, candidate)) return try allocator.dupe(u8, candidate);
    }

    const dev = try std.fs.path.resolve(allocator, &.{ "zig-out", "share", "verde", "provider_bridge.mjs" });
    if (pathExists(allocator, dev)) return dev;
    allocator.free(dev);

    const desktop_dev = try std.fs.path.resolve(allocator, &.{ "packages", "desktop", "zig-out", "share", "verde", "provider_bridge.mjs" });
    if (pathExists(allocator, desktop_dev)) return desktop_dev;
    allocator.free(desktop_dev);

    return error.ProviderBridgeNotFound;
}

fn providerBridgeInstalledPathsAlloc(
    allocator: std.mem.Allocator,
    comptime os_tag: std.Target.Os.Tag,
    exe_dir: []const u8,
) !std.ArrayList([]u8) {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    if (os_tag == .macos) {
        try appendProviderBridgePath(allocator, &paths, &.{ exe_dir, "..", "Resources", "provider_bridge.mjs" });
        return paths;
    }

    // Packaged CLI binaries live in bin/, while the Windows GUI executable and
    // flat Linux installs (e.g. AUR's /usr/lib/verde) keep everything beside
    // the executable. Probe both layouts, then the system-wide share locations
    // distro packages may use, before falling back to dev trees.
    try appendProviderBridgePath(allocator, &paths, &.{ exe_dir, "..", "share", "verde", "provider_bridge.mjs" });
    try appendProviderBridgePath(allocator, &paths, &.{ exe_dir, "share", "verde", "provider_bridge.mjs" });
    if (os_tag != .windows) {
        try appendProviderBridgePath(allocator, &paths, &.{"/usr/local/share/verde/provider_bridge.mjs"});
        try appendProviderBridgePath(allocator, &paths, &.{"/usr/share/verde/provider_bridge.mjs"});
    }
    return paths;
}

fn appendProviderBridgePath(allocator: std.mem.Allocator, paths: *std.ArrayList([]u8), components: []const []const u8) !void {
    const path = try std.fs.path.resolve(allocator, components);
    errdefer allocator.free(path);
    try paths.append(allocator, path);
}

fn deinitOwnedPaths(allocator: std.mem.Allocator, paths: *std.ArrayList([]u8)) void {
    for (paths.items) |path| allocator.free(path);
    paths.deinit(allocator);
}

fn pathExists(allocator: std.mem.Allocator, path: []const u8) bool {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

fn writeJsonLine(allocator: std.mem.Allocator, file: std.Io.File, payload: anytype) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(encoded);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var write_buffer: [16 * 1024]u8 = undefined;
    var writer = file.writer(threaded.io(), &write_buffer);
    try writer.interface.writeAll(encoded);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

fn getObjectField(value: std.json.Value, field: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(field),
        else => null,
    };
}

fn getOptionalObjectString(value: std.json.Value, field: []const u8) ?[]const u8 {
    const field_value = getObjectField(value, field) orelse return null;
    return switch (field_value) {
        .string => |text| text,
        else => null,
    };
}

fn getOptionalObjectBool(value: std.json.Value, field: []const u8) ?bool {
    const field_value = getObjectField(value, field) orelse return null;
    return switch (field_value) {
        .bool => |flag| flag,
        else => null,
    };
}

fn getOptionalObjectInt(value: std.json.Value, field: []const u8) ?i64 {
    const field_value = getObjectField(value, field) orelse return null;
    return switch (field_value) {
        .integer => |int| int,
        else => null,
    };
}

fn getOptionalNonNegInt(value: std.json.Value, field: []const u8) ?i64 {
    const field_value = getObjectField(value, field) orelse return null;
    const raw: i64 = switch (field_value) {
        .integer => |int| int,
        .float => |float| if (std.math.isFinite(float) and float >= 0 and float < 9.0e15) @intFromFloat(@round(float)) else return null,
        else => return null,
    };
    return if (raw >= 0) raw else null;
}

fn getOptionalUsdMicros(value: std.json.Value, field: []const u8) ?i64 {
    const field_value = getObjectField(value, field) orelse return null;
    const usd: f64 = switch (field_value) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        else => return null,
    };
    if (!std.math.isFinite(usd) or usd < 0.0) return null;
    const scaled = usd * 1_000_000.0;
    if (!std.math.isFinite(scaled) or scaled > 9.0e15) return null;
    return @intFromFloat(@round(scaled));
}

fn parseCostBasis(raw: ?[]const u8) headless_provider_types.TurnCostBasis {
    const text = raw orelse return .unavailable;
    if (std.mem.eql(u8, text, "reported")) return .reported;
    if (std.mem.eql(u8, text, "estimated")) return .estimated;
    return .unavailable;
}

fn emitBridgeUsageEvent(root: std.json.Value, request: provider_types.SendPromptRequest) void {
    const on_usage = request.on_usage orelse return;
    const seq = getOptionalObjectInt(root, "seq") orelse 1;
    const session_last_modified_ms = getOptionalObjectInt(root, "session_last_modified_ms");

    var key_buf: [96]u8 = undefined;
    const key: []const u8 = if (session_last_modified_ms) |lm| blk: {
        if (lm > 0) break :blk std.fmt.bufPrint(&key_buf, "claude:{d};lm={d}", .{ seq, lm }) catch "claude";
        break :blk std.fmt.bufPrint(&key_buf, "claude:{d}", .{seq}) catch "claude";
    } else std.fmt.bufPrint(&key_buf, "claude:{d}", .{seq}) catch "claude";

    const cost_basis = parseCostBasis(getOptionalObjectString(root, "cost_basis"));
    const total_cost_micros = getOptionalUsdMicros(root, "total_cost_usd");
    const has_model_usage = getOptionalObjectBool(root, "has_model_usage") orelse false;

    var single_model_name: ?[]const u8 = null;
    var emitted_model_count: usize = 0;

    if (getObjectField(root, "models")) |models_val| if (models_val == .array) {
        const count = models_val.array.items.len;
        for (models_val.array.items) |entry| {
            if (entry != .object) continue;
            const model_name = getOptionalObjectString(entry, "model") orelse "";
            if (count == 1 and model_name.len > 0) single_model_name = model_name;
            const model_basis = if (getOptionalObjectString(entry, "cost_basis")) |raw_b|
                parseCostBasis(raw_b)
            else
                cost_basis;
            const raw_entry_cost = getOptionalUsdMicros(entry, "cost_usd");
            // Never fall back to total_cost_usd when the model's costBasis is unknown/unavailable.
            const model_cost = raw_entry_cost orelse
                (if (count == 1 and model_basis != .unavailable) total_cost_micros else null);
            const eff_basis: headless_provider_types.TurnCostBasis = if (model_basis == .unavailable or model_cost == null or model_cost.? <= 0)
                .unavailable
            else
                model_basis;
            // Preserve raw `model_cost` for cumulative baseline tracking even when
            // `eff_basis` is `.unavailable` (the ledger writes null cost to turn_usage).
            on_usage(request.stream_context, .{
                .mode = .session_total,
                .key = key,
                .model = model_name,
                .input = getOptionalNonNegInt(entry, "input_tokens"),
                .output = getOptionalNonNegInt(entry, "output_tokens"),
                .cache_read = getOptionalNonNegInt(entry, "cache_read_tokens"),
                .cache_write = getOptionalNonNegInt(entry, "cache_write_tokens"),
                .cost_micros = model_cost,
                .currency = "USD",
                .cost_basis = eff_basis,
                .coverage = .all_models,
            });
            emitted_model_count += 1;
        }
    };

    // An empty `modelUsage: {}` (e.g. crash result) still emits an all-zero
    // `.session_total` marker so the accumulator preserves any prior baseline.
    if (emitted_model_count == 0 and has_model_usage) {
        on_usage(request.stream_context, .{
            .mode = .session_total,
            .key = key,
            .model = request.model orelse "",
            .input = 0,
            .output = 0,
            .cache_read = 0,
            .cache_write = 0,
            .cost_micros = 0,
            .currency = "USD",
            .cost_basis = .unavailable,
            .coverage = .all_models,
        });
    }

    if (getObjectField(root, "turn_usage")) |tu| if (tu == .object) {
        const input = getOptionalNonNegInt(tu, "input_tokens");
        const output = getOptionalNonNegInt(tu, "output_tokens");
        const cache_read = getOptionalNonNegInt(tu, "cache_read_tokens");
        const cache_write = getOptionalNonNegInt(tu, "cache_write_tokens");
        if (input != null or output != null or cache_read != null or cache_write != null) {
            on_usage(request.stream_context, .{
                .mode = .turn_total,
                .key = key,
                .model = single_model_name orelse (request.model orelse ""),
                .input = input,
                .output = output,
                .cache_read = cache_read,
                .cache_write = cache_write,
                .cost_micros = null,
                .currency = "USD",
                .cost_basis = .unavailable,
                .coverage = .main_only,
            });
        }
    };
}

fn bridgeToolCallKind(value: []const u8) provider_types.ToolCallKind {
    if (std.mem.eql(u8, value, "mcp")) return .mcp;
    if (std.mem.eql(u8, value, "subagent")) return .subagent;
    if (std.mem.eql(u8, value, "read")) return .read;
    if (std.mem.eql(u8, value, "execute")) return .execute;
    if (std.mem.eql(u8, value, "edit")) return .edit;
    return .other;
}

fn bridgeToolCallStatus(value: []const u8) provider_types.ToolCallStatus {
    if (std.mem.eql(u8, value, "pending")) return .pending;
    if (std.mem.eql(u8, value, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, value, "completed")) return .completed;
    if (std.mem.eql(u8, value, "failed")) return .failed;
    if (std.mem.eql(u8, value, "cancelled")) return .cancelled;
    return .unknown;
}

fn emitBridgeToolCallEvent(root: std.json.Value, request: provider_types.SendPromptRequest) bool {
    const on_stream_event = request.on_stream_event orelse return false;
    on_stream_event(request.stream_context, .{ .tool_call = bridgeToolCall(root) orelse return false });
    return true;
}

fn bridgeToolCall(root: std.json.Value) ?provider_types.ToolCallUpdate {
    const call_id = getOptionalObjectString(root, "call_id") orelse return null;
    const kind = getOptionalObjectString(root, "kind");
    const status = getOptionalObjectString(root, "status");
    return .{
        .call_id = call_id,
        .title = getOptionalObjectString(root, "title") orelse "",
        .kind = if (kind) |value| bridgeToolCallKind(value) else null,
        .status = if (status) |value| bridgeToolCallStatus(value) else null,
        .input = getOptionalObjectString(root, "input"),
        .output = getOptionalObjectString(root, "output"),
        .error_text = getOptionalObjectString(root, "error_text"),
        .locations = getOptionalObjectString(root, "locations"),
        .transcript = getOptionalObjectString(root, "transcript"),
        .transcript_delta = getOptionalObjectString(root, "transcript_delta"),
    };
}

const ClaudeTestToolCapture = struct {
    call_id: ?[]const u8 = null,
    title: ?[]const u8 = null,
    kind: ?provider_types.ToolCallKind = null,
    status: ?provider_types.ToolCallStatus = null,
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    locations: ?[]const u8 = null,
    transcript: ?[]const u8 = null,
    transcript_delta: ?[]const u8 = null,
    count: usize = 0,

    fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
        const self: *ClaudeTestToolCapture = @ptrCast(@alignCast(context orelse return));
        switch (event) {
            .tool_call => |tool_call| {
                self.call_id = tool_call.call_id;
                self.title = tool_call.title;
                self.kind = tool_call.kind;
                self.status = tool_call.status;
                self.input = tool_call.input;
                self.output = tool_call.output;
                self.locations = tool_call.locations;
                self.transcript = tool_call.transcript;
                self.transcript_delta = tool_call.transcript_delta;
                self.count += 1;
            },
            else => {},
        }
    }
};

fn emitBridgeDiffEvent(root: std.json.Value, request: provider_types.SendPromptRequest) !bool {
    const on_stream_event = request.on_stream_event orelse return false;
    const files_value = getObjectField(root, "files") orelse return false;
    if (files_value != .array) return false;

    var files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer files.deinit(std.heap.page_allocator);
    for (files_value.array.items) |file| {
        const path = getOptionalObjectString(file, "path") orelse continue;
        try files.append(std.heap.page_allocator, .{
            .path = path,
            .additions = getOptionalObjectInt(file, "additions") orelse 0,
            .deletions = getOptionalObjectInt(file, "deletions") orelse 0,
            .patch = getOptionalObjectString(file, "patch"),
        });
    }
    if (files.items.len == 0) return false;
    on_stream_event(request.stream_context, .{ .diff = .{ .files = files.items } });
    return true;
}

fn dupeOptionalObjectString(allocator: std.mem.Allocator, value: std.json.Value, field: []const u8) !?[]u8 {
    const text = getOptionalObjectString(value, field) orelse return null;
    return try allocator.dupe(u8, text);
}

fn slashCommandName(request: provider_types.RunSlashCommandRequest) ?[]const u8 {
    return switch (request.command) {
        .usage => "/usage",
        .compact => "/compact",
        .custom => slashCommandRoot(request.raw_text),
        else => null,
    };
}

fn slashCommandRoot(raw_text: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw_text, " \t\r\n");
    if (!std.mem.startsWith(u8, text, "/")) return null;
    const root_end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
    if (root_end <= 1) return null;
    return text[0..root_end];
}

fn slashCommandResultAlloc(allocator: std.mem.Allocator, value: std.json.Value) !provider_types.RunSlashCommandResult {
    var result: provider_types.RunSlashCommandResult = .{
        .handled = getOptionalObjectBool(value, "handled") orelse true,
    };
    errdefer result.deinit(allocator);

    result.thread_id = try dupeOptionalObjectString(allocator, value, "thread_id");
    result.notice = try dupeOptionalObjectString(allocator, value, "notice");
    result.transcript_title = try dupeOptionalObjectString(allocator, value, "transcript_title");
    result.transcript_body = try dupeOptionalObjectString(allocator, value, "transcript_body");
    return result;
}

fn parseStringArrayField(allocator: std.mem.Allocator, value: std.json.Value, field: []const u8) !?[][:0]const u8 {
    const field_value = getObjectField(value, field) orelse return null;
    if (field_value != .array) return null;
    var items: std.ArrayList([:0]const u8) = .empty;
    errdefer {
        for (items.items) |item| allocator.free(item);
        items.deinit(allocator);
    }
    for (field_value.array.items) |item| {
        if (item != .string) continue;
        try items.append(allocator, try allocator.dupeSentinel(u8, item.string, 0));
    }
    return try items.toOwnedSlice(allocator);
}

fn parseRole(text: []const u8) provider_types.MessageRole {
    if (std.mem.eql(u8, text, "system")) return .system;
    if (std.mem.eql(u8, text, "user")) return .user;
    return .assistant;
}

test "Claude auth status JSON decides sign-in, including API key and cloud auth" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(provider_types.AuthState.signed_out, authStateFromStatusJson(allocator,
        \\{"loggedIn": false, "authMethod": "none", "apiProvider": "firstParty"}
    ).?);
    try std.testing.expectEqual(provider_types.AuthState.signed_in, authStateFromStatusJson(allocator,
        \\{"loggedIn": true, "authMethod": "api_key", "apiKeySource": "ANTHROPIC_API_KEY"}
    ).?);
    try std.testing.expectEqual(provider_types.AuthState.signed_in, authStateFromStatusJson(allocator,
        \\{"loggedIn": true, "authMethod": "third_party", "apiProvider": "bedrock"}
    ).?);
    try std.testing.expect(authStateFromStatusJson(allocator, "error: unknown command 'auth'") == null);
    try std.testing.expect(authStateFromStatusJson(allocator, "") == null);
}

test "Claude bridge reader accepts lines larger than its scratch buffer" {
    const line_len = 20 * 1024;
    const input = try std.testing.allocator.alloc(u8, line_len + 4);
    defer std.testing.allocator.free(input);
    @memset(input[0..line_len], 'x');
    @memcpy(input[line_len..], "\nok\n");

    var reader = std.Io.Reader.fixed(input);
    const first = (try takeBridgeLineAlloc(std.testing.allocator, &reader)).?;
    defer std.testing.allocator.free(first);
    try std.testing.expectEqual(line_len, first.len);
    try std.testing.expectEqual(@as(u8, 'x'), first[0]);
    try std.testing.expectEqual(@as(u8, 'x'), first[first.len - 1]);

    const second = (try takeBridgeLineAlloc(std.testing.allocator, &reader)).?;
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings("ok", second);
    try std.testing.expectEqual(@as(?[]u8, null), try takeBridgeLineAlloc(std.testing.allocator, &reader));
}

test "Claude bridge MCP events preserve input and output" {
    const payload =
        \\{"type":"tool_call_event","call_id":"tool-1","title":"verde.list_processes","kind":"mcp","status":"completed","input":"{\"workspace\":\"current\"}","output":"{\"ok\":true}"}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();
    var capture: ClaudeTestToolCapture = .{};

    try std.testing.expect(emitBridgeToolCallEvent(parsed.value, .{
        .prompt = "",
        .stream_context = &capture,
        .on_stream_event = ClaudeTestToolCapture.handle,
    }));
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqualStrings("tool-1", capture.call_id.?);
    try std.testing.expectEqualStrings("verde.list_processes", capture.title.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.mcp, capture.kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.status.?);
    try std.testing.expectEqualStrings("{\"workspace\":\"current\"}", capture.input.?);
    try std.testing.expectEqualStrings("{\"ok\":true}", capture.output.?);
}

test "Claude bridge skill calls keep their kind and the skill's path" {
    const Case = struct { line: []const u8, kind: provider_types.ToolCallKind, locations: ?[]const u8 };
    for ([_]Case{
        .{
            .line =
            \\{"type":"tool_call_event","call_id":"s1","title":"Skill tiny","kind":"read","status":"completed","output":"Launching skill: tiny","locations":"[{\"path\":\"/s/tiny/SKILL.md\"}]"}
            ,
            .kind = .read,
            .locations = "[{\"path\":\"/s/tiny/SKILL.md\"}]",
        },
        .{
            .line =
            \\{"type":"tool_call_event","call_id":"b1","title":"","kind":"execute","status":"in_progress","input":"cat a/SKILL.md"}
            ,
            .kind = .execute,
            .locations = null,
        },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.line, .{});
        defer parsed.deinit();
        var capture: ClaudeTestToolCapture = .{};
        try std.testing.expect(emitBridgeToolCallEvent(parsed.value, .{ .prompt = "", .stream_context = &capture, .on_stream_event = ClaudeTestToolCapture.handle }));
        try std.testing.expectEqual(case.kind, capture.kind.?);
        if (case.locations) |locations| try std.testing.expectEqualStrings(locations, capture.locations.?) else try std.testing.expect(capture.locations == null);
    }
}

test "Claude bridge subagent transcript chunks and deltas reach the stream without a status" {
    const allocator = std.testing.allocator;
    const chunk_line =
        \\{"type":"tool_call_event","call_id":"agent-1","title":"","kind":"subagent","transcript":"{\"type\":\"text\",\"text\":\"hi\"}\n"}
    ;
    var chunk = try std.json.parseFromSlice(std.json.Value, allocator, chunk_line, .{});
    defer chunk.deinit();
    var capture: ClaudeTestToolCapture = .{};
    try std.testing.expect(emitBridgeToolCallEvent(chunk.value, .{
        .prompt = "",
        .stream_context = @ptrCast(&capture),
        .on_stream_event = ClaudeTestToolCapture.handle,
    }));
    try std.testing.expectEqualStrings("agent-1", capture.call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.subagent, capture.kind.?);
    try std.testing.expect(capture.status == null);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"text\":\"hi\"}\n", capture.transcript.?);

    const delta_line =
        \\{"type":"tool_call_event","call_id":"agent-1","title":"","kind":"subagent","transcript_delta":"par"}
    ;
    var delta = try std.json.parseFromSlice(std.json.Value, allocator, delta_line, .{});
    defer delta.deinit();
    var delta_capture: ClaudeTestToolCapture = .{};
    try std.testing.expect(emitBridgeToolCallEvent(delta.value, .{
        .prompt = "",
        .stream_context = @ptrCast(&delta_capture),
        .on_stream_event = ClaudeTestToolCapture.handle,
    }));
    try std.testing.expectEqualStrings("agent-1", delta_capture.call_id.?);
    try std.testing.expect(delta_capture.transcript == null);
    try std.testing.expectEqualStrings("par", delta_capture.transcript_delta.?);
}

test "usage read keeps the bridge's last answer line and ignores noise" {
    const stdout =
        \\warning: something on stdout
        \\{"type":"delta","text":"x"}
        \\{"type":"result","usage":{"status":"ok","windows":[]}}
        \\{not json
        \\
    ;
    try std.testing.expectEqualStrings(
        \\{"type":"result","usage":{"status":"ok","windows":[]}}
    , lastBridgeAnswerLine(std.testing.allocator, stdout).?);
    try std.testing.expectEqualStrings(
        \\{"type":"error","message":"boom"}
    , lastBridgeAnswerLine(std.testing.allocator, "{\"type\":\"error\",\"message\":\"boom\"}\r\n").?);
    try std.testing.expect(lastBridgeAnswerLine(std.testing.allocator, "") == null);
}

test "Claude's slash commands run as an agent that knows its level" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bridge.sh", .data =
        \\read -r request
        \\printf '{"type":"result","notice":"%s %s"}\n' "$VERDE_AGENT_PROCESS" "$VERDE_AGENT_ACCESS"
        \\
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPathFile(std.testing.io, "bridge.sh", &path_buffer)];
    var client = try Client.init(allocator, .{ .executable = "/bin/sh", .bridge_path = path });
    defer client.deinit();

    const before = agent_origin.turn_is_supervised;
    defer agent_origin.turn_is_supervised = before;
    for ([_]bool{ true, false }) |supervised| {
        agent_origin.turn_is_supervised = supervised;
        const result = try client.runSlashCommand(allocator, .{ .thread_id = null, .command = .compact, .raw_text = "/compact", .args = "", .supervised = supervised });
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings(if (supervised) "1 supervised" else "1 ", result.notice.?);
        // What only reads is no agent.
        var read = try client.runBridge(.{ .command = "auth" }, null);
        defer read.deinit(allocator);
        try std.testing.expectEqualStrings(" ", getOptionalObjectString(read.result.?, "notice").?);
    }
}

test "only a user's Stop interrupts Claude, and an unanswered interrupt still ends it" {
    const Stop = struct {
        user: bool,
        answers: bool,
        interrupts: std.atomic.Value(usize) = .init(0),
        terminations: std.atomic.Value(usize) = .init(0),
        monitor: ?*BridgeStopMonitor = null,

        fn shouldStop(_: ?*anyopaque) bool {
            return true;
        }
        fn userStop(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.user;
        }
        fn interrupt(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.interrupts.fetchAdd(1, .monotonic);
            // The bridge ends as soon as it has answered.
            if (self.answers) self.monitor.?.finished.store(true, .release);
            return true;
        }
        fn terminate(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.terminations.fetchAdd(1, .monotonic);
        }
    };
    for ([_]struct { user: bool, answers: bool, interrupts: usize, terminations: usize }{
        .{ .user = true, .answers = true, .interrupts = 1, .terminations = 0 },
        .{ .user = true, .answers = false, .interrupts = 1, .terminations = 1 },
        // A daemon restart suspends the turn; its commands are left alone.
        .{ .user = false, .answers = true, .interrupts = 0, .terminations = 1 },
    }) |case| {
        var stop: Stop = .{ .user = case.user, .answers = case.answers };
        var monitor: BridgeStopMonitor = .{
            .request = .{ .prompt = "", .stream_context = &stop, .on_should_stop = Stop.shouldStop, .on_user_stop = Stop.userStop },
            .target = &stop,
            .terminate = Stop.terminate,
            .interrupt = Stop.interrupt,
            .interrupt_wait_ms = 50,
        };
        stop.monitor = &monitor;
        // On this thread: `watch` returns once the turn has been stopped.
        monitor.watch();
        try std.testing.expect(monitor.cancelled.load(.acquire));
        try std.testing.expectEqual(case.interrupts, stop.interrupts.load(.monotonic));
        try std.testing.expectEqual(case.terminations, stop.terminations.load(.monotonic));
    }
}

test "handleBridgeLine frees parsed JSON when type is missing" {
    var client = try Client.init(std.testing.allocator, .{});
    defer client.deinit();
    var child: platform_process.OwnedChild = undefined;
    var response: BridgeResponse = .{};
    defer response.deinit(std.testing.allocator);
    try client.handleBridgeLine("{\"payload\":\"ignored\"}", null, null, &child, &response);
    try std.testing.expect(response.result == null);
    try std.testing.expect(response.error_message == null);
}

test "approvalDetails marks sub-agent origin from agent_id" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"npm test\"},\"agent_id\":\"sub-1\"}",
        .{},
    );
    const details = try approvalDetails(arena, parsed);
    try std.testing.expectEqual(provider_types.ApprovalOrigin.sub_agent, details.from);
    try std.testing.expectEqualStrings("npm test", details.command.?);
}

test "Claude bridge usage event forwards per-model session_total, lastModified key, and main_only fallback" {
    const Capture = struct {
        items: [4]headless_provider_types.TurnUsage = undefined,
        keys: [4][96]u8 = undefined,
        key_lens: [4]usize = @splat(0),
        count: usize = 0,

        fn onUsage(context: ?*anyopaque, usage: headless_provider_types.TurnUsage) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            if (self.count >= self.items.len) return;
            const idx = self.count;
            self.items[idx] = usage;
            const klen = @min(self.keys[idx].len, usage.key.len);
            @memcpy(self.keys[idx][0..klen], usage.key[0..klen]);
            self.key_lens[idx] = klen;
            self.count += 1;
        }
    };

    const payload =
        \\{"type":"usage","seq":2,"has_model_usage":true,"total_cost_usd":0.055,"cost_basis":"estimated","session_last_modified_ms":1700000005000,
        \\"models":[{"model":"claude-opus-5-6","input_tokens":1000,"output_tokens":200,"cache_read_tokens":500,"cache_write_tokens":100,"cost_usd":0.05},
        \\{"model":"claude-haiku-4-5","input_tokens":300,"output_tokens":50,"cost_usd":0.005}],
        \\"turn_usage":{"input_tokens":400,"output_tokens":80,"cache_read_tokens":100,"cache_write_tokens":0}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();

    var capture: Capture = .{};
    emitBridgeUsageEvent(parsed.value, .{
        .prompt = "",
        .stream_context = &capture,
        .on_usage = Capture.onUsage,
    });

    try std.testing.expectEqual(@as(usize, 3), capture.count);
    try std.testing.expectEqual(headless_provider_types.TurnUsage.Mode.session_total, capture.items[0].mode);
    try std.testing.expectEqualStrings("claude:2;lm=1700000005000", capture.keys[0][0..capture.key_lens[0]]);
    try std.testing.expectEqualStrings("claude-opus-5-6", capture.items[0].model);
    try std.testing.expectEqual(@as(?i64, 1000), capture.items[0].input);
    try std.testing.expectEqual(@as(?i64, 50_000), capture.items[0].cost_micros);
    try std.testing.expectEqual(headless_provider_types.TurnCostBasis.estimated, capture.items[0].cost_basis);

    try std.testing.expectEqual(headless_provider_types.TurnUsage.Mode.session_total, capture.items[1].mode);
    try std.testing.expectEqualStrings("claude-haiku-4-5", capture.items[1].model);
    try std.testing.expectEqual(@as(?i64, 5_000), capture.items[1].cost_micros);

    try std.testing.expectEqual(headless_provider_types.TurnUsage.Mode.turn_total, capture.items[2].mode);
    try std.testing.expectEqual(headless_provider_types.TurnUsage.Coverage.main_only, capture.items[2].coverage);
    try std.testing.expectEqual(@as(?i64, 400), capture.items[2].input);
    try std.testing.expectEqual(headless_provider_types.TurnCostBasis.unavailable, capture.items[2].cost_basis);
}
