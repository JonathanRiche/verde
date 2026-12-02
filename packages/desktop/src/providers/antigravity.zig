//! Google Antigravity provider harness backed by the Antigravity CLI ACP
//! server (`agy acp`). Generic ACP transport/protocol machinery lives in
//! `acp.zig`; this module owns agy binary discovery, argv construction, and
//! agy's model catalog, which it publishes as ACP `models.availableModels`
//! in session responses and switches through `session/set_model` (agy acp
//! has no `--model` flag). ACP session ids are agy conversation ids, so a GUI
//! thread reopens in the TUI with `agy --conversation <id>`.

const std = @import("std");
const acp = @import("acp.zig");
const platform_process = @import("../platform/process.zig");
const provider_mcp = @import("mcp.zig");
const process_env = @import("../platform/env.zig");
const provider_types = @import("types.zig");
const runtime_log = @import("../runtime/log.zig");

const DEFAULT_EXECUTABLE = "agy";
// The official installer (`curl -fsSL https://antigravity.google/cli/install.sh | bash`)
// places the binary here, which desktop launch environments often lack on PATH.
const INSTALL_FALLBACK_RELATIVE = ".local/bin/agy";
/// Verde's sentinel for deferring to agy's own persisted model selection.
const DEFAULT_MODEL = "default";
/// `session/set_model` and `session/set_config_option` request ids, outside
/// the shared handlers' 1/2/3 sequence so their replies can be intercepted.
const SET_MODEL_REQUEST_ID: i64 = 12;
const SET_CONFIG_MODEL_REQUEST_ID: i64 = 13;
const SET_CONFIG_EFFORT_REQUEST_ID: i64 = 14;
const SESSION_CLOSE_REQUEST_ID: i64 = 15;

const SpawnOptions = struct {
    auto_approve: bool = false,
    sandbox: bool = false,
};

/// Auth probes spawn the full ACP agent; a wedged handshake must end before
/// the next readiness poll instead of piling up.
const AUTH_PROBE_DEADLINE_MS: u64 = 10_000;

/// agy reports account eligibility/license failures (#3501) as an ordinary
/// assistant chunk followed by `end_turn`, so the raw notice would otherwise
/// be committed as the model's reply.
const ACCOUNT_INELIGIBLE_MESSAGE =
    \\**Antigravity account not eligible**
    \\
    \\Antigravity refused this turn because the signed-in Google account has no valid Antigravity license. Sign in with an eligible account (run `agy acp --login`, or start `agy` and use `/login`), then try again.
    \\
    \\Technical details: `PERMISSION_DENIED (#3501)`
;

const ACP_HARNESS: acp.Harness = .{
    .diagnostics_category = .antigravity_acp,
    .assistant_author = "Antigravity",
    .permission_default_title = "Antigravity permission request",
    .agent_error_message = antigravityAgentErrorMessage,
};

var active_process_state: acp.ActiveProcessState = .{};

fn antigravityAgentErrorMessage(text: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, text, "valid license of this product") != null or
        std.mem.indexOf(u8, text, "(#3501)") != null or
        std.mem.indexOf(u8, text, "not eligible for Antigravity") != null)
    {
        return ACCOUNT_INELIGIBLE_MESSAGE;
    }
    return null;
}

/// agy's command list arrives live through `available_commands_update` and is
/// merged by the harness; no static catalog is needed.
pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return &.{};
}

pub const Config = struct {
    executable: []const u8 = DEFAULT_EXECUTABLE,
    cwd: ?[]const u8 = null,
    // agy persists its own model selection per conversation; null or
    // "default" defers to it.
    model: ?[]const u8 = null,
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

    // agy resolves `/name args` itself (built-in commands, skills, and the
    // commands it advertises over ACP), so every command is a prompt turn
    // whose reply becomes the transcript row.
    pub fn runSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        const command_name = acp.slashCommandRoot(request.raw_text) orelse return error.UnsupportedOperation;
        const prompt = std.mem.trim(u8, request.raw_text, " \t\r\n");

        const reply = try self.sendPrompt(allocator, .{
            .thread_id = request.thread_id,
            .prompt = prompt,
            .cwd = request.cwd,
        });
        errdefer allocator.free(reply.thread_id);
        defer allocator.free(reply.reply_text);

        const body = std.mem.trim(u8, reply.reply_text, " \t\r\n");
        const transcript_body = try allocator.dupe(u8, if (body.len == 0) "Done." else body);
        errdefer allocator.free(transcript_body);
        const transcript_title = try allocator.dupe(u8, command_name);
        errdefer allocator.free(transcript_title);
        const notice = try std.fmt.allocPrint(allocator, "Antigravity ran {s}.", .{command_name});

        return .{
            .handled = true,
            .thread_id = reply.thread_id,
            .notice = notice,
            .transcript_title = transcript_title,
            .transcript_body = transcript_body,
        };
    }

    // agy has no status subcommand; ACP initialize is the auth probe. It
    // reuses cached credentials and fails initialize with a sign-in error
    // when none exist, which the shared layer maps to AcpSignedOut.
    pub fn authState(self: *Client) !provider_types.AuthState {
        var proc = self.spawnAcp(self.allocator, .{}) catch |err| switch (err) {
            error.FileNotFound => return .unknown,
            else => return err,
        };
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        deadline.start() catch return .unknown;
        defer deadline.finish();

        proc.writeLine(acp.makeInitializeRequestAlloc(self.allocator, 1) catch return .unknown) catch return .unknown;
        proc.closeStdin() catch return .unknown;

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (true) {
            const raw_line = (acp.takeLineAlloc(self.allocator, &reader) catch return .unknown) orelse return .unknown;
            defer self.allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return .unknown;
            defer parsed.deinit();
            acp.failIfJsonRpcError(ACP_HARNESS, parsed.value) catch |err| switch (err) {
                error.AcpSignedOut => return .signed_out,
                else => return .unknown,
            };
            if (acp.responseId(parsed.value)) |id| {
                if (id == 1) {
                    deadline.finish();
                    proc.stop();
                    return .signed_in;
                }
            }
        }
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        return self.listThreadsAcp(allocator) catch |err| return mapAcpError(err);
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        return self.listModelsAcp(allocator) catch |err| return mapAcpError(err);
    }

    /// Turn-free read of the account plan/tier name from `_meta.antigravity.tier`
    /// on the newest existing session (never mints a new session).
    pub fn readTierAlloc(self: *Client, allocator: std.mem.Allocator) !?[]u8 {
        return self.readTierAcp(allocator) catch |err| return mapAcpError(err);
    }

    /// Signs out of Antigravity via standard ACP `auth/logout`.
    pub fn logout(self: *Client) !void {
        return self.logoutAcp() catch |err| return mapAcpError(err);
    }

    pub fn readThread(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        return self.readThreadAcp(allocator, thread_id) catch |err| return mapAcpError(err);
    }

    pub fn sendPrompt(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        return self.sendPromptAcp(allocator, request) catch |err| return mapAcpError(err);
    }

    pub fn interruptThread(self: *Client, request: provider_types.InterruptThreadRequest) !void {
        _ = self;
        active_process_state.lock();
        defer active_process_state.unlock();

        const child = active_process_state.child orelse return;
        const session_id = active_process_state.session_id orelse return;
        if (!std.mem.eql(u8, session_id, request.thread_id)) return;
        if (active_process_state.stdin) |stdin| {
            const line = try acp.makeCancelNotificationAlloc(std.heap.page_allocator, session_id);
            defer std.heap.page_allocator.free(line);
            acp.writeJsonLineToFile(std.heap.page_allocator, stdin, line) catch {
                child.terminateTree();
            };
        } else {
            child.terminateTree();
        }
    }

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        _ = request;
        return error.UnsupportedOperation;
    }

    fn listThreadsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        var state: acp.ListThreadsState = .{};
        errdefer state.deinit(allocator);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));
        try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try self.cwdAbsoluteAlloc(allocator)));
        try proc.closeStdin();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleListThreadsLine(allocator, ACP_HARNESS, line, &state)) break;
        }

        proc.stop();
        const threads = try state.threads.toOwnedSlice(allocator);
        state.threads = .empty;
        return threads;
    }

    // agy publishes its model catalog only in session responses. Resuming the
    // newest existing conversation (no history replay) avoids minting an
    // empty conversation on every refresh; session/new is the first-run
    // fallback.
    fn listModelsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));
        try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try allocator.dupe(u8, cwd)));

        var capabilities: acp.Capabilities = .{};
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
            const id = acp.responseId(parsed.value) orelse continue;
            if (id == 1) {
                capabilities = acp.parseCapabilities(parsed.value);
                continue;
            }
            if (id == 2) {
                const newest = try newestSessionIdAlloc(allocator, parsed.value);
                defer if (newest) |session_id| allocator.free(session_id);
                try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 3, capabilities, .{
                    .cwd = cwd,
                    .session_id = newest,
                }));
                continue;
            }
            if (id == 3) {
                const models = try parseAvailableModelsAlloc(allocator, parsed.value);
                if (capabilities.close_session) {
                    if (acp.parseSessionId(parsed.value)) |session_id| {
                        closeSessionBestEffort(allocator, &proc, session_id);
                    }
                }
                proc.closeStdin() catch {};
                proc.stop();
                return models;
            }
        }
        return error.AcpFailed;
    }

    fn readTierAcp(self: *Client, allocator: std.mem.Allocator) !?[]u8 {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        try deadline.start();
        defer deadline.finish();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));
        try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try allocator.dupe(u8, cwd)));

        var capabilities: acp.Capabilities = .{};
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
            const id = acp.responseId(parsed.value) orelse continue;
            if (id == 1) {
                capabilities = acp.parseCapabilities(parsed.value);
                continue;
            }
            if (id == 2) {
                const newest = try newestSessionIdAlloc(allocator, parsed.value);
                defer if (newest) |session_id| allocator.free(session_id);
                // Do not mint an empty conversation solely to read the account tier.
                const session_id = newest orelse {
                    deadline.finish();
                    proc.closeStdin() catch {};
                    proc.stop();
                    return null;
                };
                try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 3, capabilities, .{
                    .cwd = cwd,
                    .session_id = session_id,
                }));
                continue;
            }
            if (id == 3) {
                const tier = try parseTierNameAlloc(allocator, parsed.value);
                if (capabilities.close_session) {
                    if (acp.parseSessionId(parsed.value)) |session_id| {
                        closeSessionBestEffort(allocator, &proc, session_id);
                    }
                }
                deadline.finish();
                proc.closeStdin() catch {};
                proc.stop();
                return tier;
            }
        }
        return null;
    }

    fn logoutAcp(self: *Client) !void {
        var proc = try self.spawnAcp(self.allocator, .{});
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        try deadline.start();
        defer deadline.finish();

        try proc.writeLine(try acp.makeInitializeRequestAlloc(self.allocator, 1));

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(self.allocator, &reader)) |raw_line| {
            defer self.allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
            defer parsed.deinit();
            try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
            const id = acp.responseId(parsed.value) orelse continue;
            if (id == 1) {
                const caps = acp.parseCapabilities(parsed.value);
                if (!caps.logout) return error.UnsupportedOperation;
                try proc.writeLine(try acp.makeLogoutRequestAlloc(self.allocator, 2));
                try proc.closeStdin();
                continue;
            }
            if (id == 2) {
                deadline.finish();
                proc.stop();
                return;
            }
        }
        return error.AcpFailed;
    }

    fn readThreadAcp(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);

        var state: acp.ReadThreadState = .{};
        errdefer state.deinit(allocator);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));
        try proc.writeLine(try acp.makeSessionLoadRequestWithHttpMcpAlloc(allocator, 2, thread_id, cwd, null));
        try proc.closeStdin();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleReadThreadLine(allocator, ACP_HARNESS, line, thread_id, &state)) break;
        }

        proc.stop();
        const messages = try state.messages.toOwnedSlice(allocator);
        state.messages = .empty;
        const title = if (state.title) |title| title else try allocator.dupe(u8, thread_id);
        state.title = null;
        return .{
            .thread_id = try allocator.dupe(u8, thread_id),
            .title = title,
            .messages = messages,
        };
    }

    fn sendPromptAcp(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        // Full Access runs agy's own auto-approve mode so concurrent tool
        // permission requests never queue behind ACP's approval exchange.
        // Supervised mode enables agy's `--sandbox` when requested.
        const auto_approve = acp.shouldAutoApprovePermission(request);
        const sandbox = !auto_approve and (request.sandbox_mode orelse .danger_full_access) == .workspace_write;
        var proc = try self.spawnAcp(allocator, .{ .auto_approve = auto_approve, .sandbox = sandbox });
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);
        // agy reads Verde's MCP entry from ~/.gemini/config/mcp_config.json;
        // the per-session server is offered too but the shared layer drops it
        // unless agy advertises `mcpCapabilities.http`.
        var mcp_connection = if (provider_mcp.isInstalled(allocator, .antigravity))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "antigravity",
        } else null;

        var state: acp.SendPromptState = .{};
        defer state.deinit(allocator);
        const requested_model = requestedModel(request.model orelse self.config.model);
        var config_plan: ConfigSwitchPlan = .{};
        defer config_plan.deinit(allocator);
        var switch_model: ?[]u8 = null;
        defer if (switch_model) |model| allocator.free(model);
        var pending_switch: PendingSwitch = .none;

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (state.session_id == null and !config_plan.has_config_options and switch_model == null) {
                config_plan = try configSwitchPlanFromLineAlloc(allocator, line, 2, requested_model, request.reasoning_effort);
                if (!config_plan.has_config_options) {
                    switch_model = try sessionModelSwitchAlloc(allocator, line, requested_model, request.reasoning_effort);
                }
            }
            switch (pending_switch) {
                .none => {},
                .legacy_model => {
                    if (try switchResponseStatus(allocator, line, SET_MODEL_REQUEST_ID)) |switched| {
                        // A rejected switch goes through the shared error handler
                        // below; never submit a turn on an unintended model.
                        if (switched) {
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request);
                            continue;
                        }
                    }
                },
                .config_model => {
                    if (try switchResponseStatus(allocator, line, SET_CONFIG_MODEL_REQUEST_ID)) |switched| {
                        if (switched) {
                            // Re-read thought_level from the model-switch reply so
                            // effort is checked against the new model's catalog.
                            var refreshed = try configSwitchPlanFromLineAlloc(allocator, line, SET_CONFIG_MODEL_REQUEST_ID, null, desiredEffort(requested_model, request.reasoning_effort));
                            defer refreshed.deinit(allocator);
                            if (refreshed.effort) |effort| {
                                if (state.session_id) |session_id| {
                                    try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_EFFORT_REQUEST_ID, session_id, "thought_level", effort));
                                    pending_switch = .config_effort;
                                    continue;
                                }
                            }
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request);
                            continue;
                        }
                    }
                },
                .config_effort => {
                    if (try switchResponseStatus(allocator, line, SET_CONFIG_EFFORT_REQUEST_ID)) |switched| {
                        if (switched) {
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request);
                            continue;
                        }
                    }
                },
            }
            const action = try acp.handleSendPromptLine(allocator, ACP_HARNESS, line, request, &state, proc.process.child.stdin);
            switch (action) {
                .continue_reading => {},
                .initialized => {
                    const sys_append = nonEmptyTrimmed(request.system_prompt_append);
                    const use_sys_meta = state.capabilities.system_prompt_append and sys_append != null;
                    try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 2, state.capabilities, .{
                        .cwd = cwd,
                        .additional_directories = request.workspace_roots,
                        .session_id = request.thread_id,
                        .mcp_http = mcp_http,
                        .meta_context = if (use_sys_meta) @ptrCast(&sys_append.?) else null,
                        .meta_with_context = if (use_sys_meta) writeSystemPromptMeta else null,
                    }));
                },
                .session_ready => {
                    if (state.session_id) |session_id| {
                        active_process_state.register(&proc.process, proc.process.child.stdin, session_id);
                        if (request.on_thread_id) |on_thread_id| on_thread_id(request.stream_context, session_id);
                        if (request.on_turn_id) |on_turn_id| on_turn_id(request.stream_context, session_id);
                        // Wait for model/effort switches so the turn never starts
                        // on the previous configuration.
                        if (config_plan.has_config_options) {
                            if (config_plan.model) |model| {
                                try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_MODEL_REQUEST_ID, session_id, "model", model));
                                pending_switch = .config_model;
                            } else if (config_plan.effort) |effort| {
                                try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_EFFORT_REQUEST_ID, session_id, "thought_level", effort));
                                pending_switch = .config_effort;
                            } else {
                                try submitPrompt(allocator, &proc, &state, request);
                            }
                        } else if (switch_model) |model| {
                            try proc.writeLine(try acp.makeSetModelRequestAlloc(allocator, SET_MODEL_REQUEST_ID, session_id, model));
                            pending_switch = .legacy_model;
                        } else {
                            try submitPrompt(allocator, &proc, &state, request);
                        }
                    }
                },
                .prompt_done => break,
            }
            if (request.on_should_stop) |should_stop| {
                if (should_stop(request.stream_context)) {
                    if (state.session_id) |session_id| {
                        try proc.writeLine(try acp.makeCancelNotificationAlloc(allocator, session_id));
                    }
                    return error.CodexTurnInterrupted;
                }
            }
        }

        active_process_state.unregister(&proc.process);
        if (state.capabilities.close_session) {
            if (state.session_id) |session_id| {
                closeSessionBestEffort(allocator, &proc, session_id);
            }
        }
        try proc.closeStdin();
        proc.stop();

        const thread_id = state.session_id orelse return error.AcpFailed;
        state.session_id = null;
        const reply_text = try state.reply.toOwnedSlice(allocator);
        state.reply = .empty;
        return .{
            .thread_id = thread_id,
            .reply_text = reply_text,
        };
    }

    fn spawnAcp(self: *Client, allocator: std.mem.Allocator, options: SpawnOptions) !acp.Process {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        errdefer env_map.deinit();
        const executable = try resolveAgyExecutableAlloc(allocator, &env_map, self.config.executable);
        errdefer allocator.free(executable);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        var argv_buf: [4][]const u8 = undefined;
        var argv_len: usize = 0;
        argv_buf[argv_len] = executable;
        argv_len += 1;
        argv_buf[argv_len] = "acp";
        argv_len += 1;
        if (options.auto_approve) {
            argv_buf[argv_len] = "--dangerously-skip-permissions";
            argv_len += 1;
        } else if (options.sandbox) {
            argv_buf[argv_len] = "--sandbox";
            argv_len += 1;
        }
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv_buf[0..argv_len],
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
        });
        errdefer child.kill(threaded.io());

        return .{
            .allocator = allocator,
            .threaded = threaded,
            .process = child,
            .env_map = env_map,
            .executable = executable,
            .active_state = &active_process_state,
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

pub fn shutdownOwnedServer() void {
    active_process_state.lock();
    defer active_process_state.unlock();
    if (active_process_state.child) |child| child.terminateTree();
}

/// Maps provider-neutral ACP errors to Antigravity error names so user-facing
/// messaging can address agy specifically (e.g. suggest `agy acp --login`).
fn mapAcpError(err: anyerror) anyerror {
    return switch (err) {
        error.AcpFailed => error.AntigravityAcpFailed,
        error.AcpRefused => error.AntigravityAcpRefused,
        error.AcpSignedOut => error.AntigravitySignedOut,
        error.AcpMessageTooLarge => error.AntigravityAcpMessageTooLarge,
        error.AcpAttachmentsUnsupported => error.AntigravityAttachmentsUnsupported,
        else => err,
    };
}

fn submitPrompt(
    allocator: std.mem.Allocator,
    proc: *acp.Process,
    state: *acp.SendPromptState,
    request: provider_types.SendPromptRequest,
) !void {
    const session_id = state.session_id orelse return error.AcpFailed;
    // Older agy versions without `_meta.antigravity.systemPrompt.append` fall
    // back to appending workspace context to the prompt so nothing is lost.
    var fallback_prompt: ?[]u8 = null;
    defer if (fallback_prompt) |text| allocator.free(text);
    var effective_request = request;
    if (!state.capabilities.system_prompt_append) {
        if (nonEmptyTrimmed(request.system_prompt_append)) |appendix| {
            fallback_prompt = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ request.prompt, appendix });
            effective_request.prompt = fallback_prompt.?;
        }
    }
    try proc.writeLine(try acp.makePromptRequestAlloc(allocator, 3, session_id, effective_request, state.capabilities.image));
    state.prompt_submitted = true;
}

fn nonEmptyTrimmed(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn writeSystemPromptMeta(context: ?*const anyopaque, stringify: *std.json.Stringify) std.json.Stringify.Error!void {
    const text_ptr: *const []const u8 = @ptrCast(@alignCast(context.?));
    try stringify.write(.{
        .antigravity = .{
            .systemPrompt = .{
                .append = text_ptr.*,
            },
        },
    });
}

const PendingSwitch = enum {
    none,
    legacy_model,
    config_model,
    config_effort,
};

const ConfigSwitchPlan = struct {
    has_config_options: bool = false,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,

    fn deinit(self: *ConfigSwitchPlan, allocator: std.mem.Allocator) void {
        if (self.model) |m| allocator.free(m);
        if (self.effort) |e| allocator.free(e);
        self.* = .{};
    }
};

fn closeSessionBestEffort(allocator: std.mem.Allocator, proc: *acp.Process, session_id: []const u8) void {
    const req = acp.makeSessionCloseRequestAlloc(allocator, SESSION_CLOSE_REQUEST_ID, session_id) catch return;
    proc.writeLine(req) catch {};
}

fn desiredEffort(requested_model: ?[]const u8, requested_effort: ?provider_types.ReasoningEffort) ?provider_types.ReasoningEffort {
    if (requested_effort) |effort| return effort;
    if (requested_model) |model| {
        if (splitModelId(model).effort) |tier| {
            inline for (std.meta.fields(provider_types.ReasoningEffort)) |field| {
                if (std.mem.eql(u8, field.name, tier)) return @enumFromInt(field.value);
            }
        }
    }
    return null;
}

/// Inspects `result.configOptions` (`model` + `thought_level`) on `expected_id`
/// and returns the `session/set_config_option` values needed to match the
/// requested model/effort. Returns `has_config_options = false` when the
/// agent did not publish `configOptions` (legacy `session/set_model` fallback).
fn configSwitchPlanFromLineAlloc(
    allocator: std.mem.Allocator,
    line: []const u8,
    expected_id: i64,
    requested_model: ?[]const u8,
    requested_effort: ?provider_types.ReasoningEffort,
) !ConfigSwitchPlan {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return .{};
    defer parsed.deinit();
    if (acp.serverRequestId(parsed.value) != null) return .{};
    if ((acp.responseId(parsed.value) orelse return .{}) != expected_id) return .{};
    const result = acp.getObjectField(parsed.value, "result") orelse return .{};
    const config_options = acp.getObjectField(result, "configOptions") orelse return .{};
    if (config_options != .array) return .{};

    var plan: ConfigSwitchPlan = .{ .has_config_options = true };
    errdefer plan.deinit(allocator);

    const desired_base: ?[]const u8 = if (requested_model) |model| splitModelId(model).base else null;
    const desired_tier: ?[]const u8 = if (desiredEffort(requested_model, requested_effort)) |effort| @tagName(effort) else null;

    for (config_options.array.items) |entry| {
        if (entry != .object) continue;
        const id = acp.getOptionalObjectString(entry, "id") orelse continue;
        const current = acp.getOptionalObjectString(entry, "currentValue");
        const options = acp.getObjectField(entry, "options") orelse continue;
        if (options != .array) continue;

        if (std.mem.eql(u8, id, "model")) {
            if (desired_base) |base| {
                if (configOptionHasValue(options.array.items, base)) {
                    if (current == null or !std.mem.eql(u8, current.?, base)) {
                        plan.model = try allocator.dupe(u8, base);
                    }
                }
            }
        } else if (std.mem.eql(u8, id, "thought_level")) {
            if (desired_tier) |tier| {
                if (configOptionHasValue(options.array.items, tier)) {
                    if (current == null or !std.mem.eql(u8, current.?, tier)) {
                        plan.effort = try allocator.dupe(u8, tier);
                    }
                }
            }
        }
    }
    return plan;
}

fn configOptionHasValue(options: []const std.json.Value, value: []const u8) bool {
    for (options) |option| {
        if (option != .object) continue;
        const listed = acp.getOptionalObjectString(option, "value") orelse continue;
        if (std.mem.eql(u8, listed, value)) return true;
    }
    return false;
}

/// Outcome of a `session/set_model` or `session/set_config_option` exchange
/// carried by `line`: true when accepted, false when answered with an error,
/// and null when the line is anything else.
fn switchResponseStatus(allocator: std.mem.Allocator, line: []const u8, expected_id: i64) !?bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return null;
    defer parsed.deinit();
    if (acp.serverRequestId(parsed.value) != null) return null;
    if ((acp.responseId(parsed.value) orelse return null) != expected_id) return null;
    return acp.getObjectField(parsed.value, "error") == null;
}

fn modelSwitchResponse(allocator: std.mem.Allocator, line: []const u8) !?bool {
    return switchResponseStatus(allocator, line, SET_MODEL_REQUEST_ID);
}

/// Extracts `_meta.antigravity.tier.name` from a session response.
fn parseTierNameAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const result = acp.getObjectField(value, "result") orelse return null;
    const meta = acp.getObjectField(result, "_meta") orelse return null;
    const agy = acp.getObjectField(meta, "antigravity") orelse return null;
    const tier = acp.getObjectField(agy, "tier") orelse return null;
    const raw_name = acp.getOptionalObjectString(tier, "name") orelse return null;
    const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

fn requestedModel(model: ?[]const u8) ?[]const u8 {
    const value = model orelse return null;
    if (value.len == 0 or std.mem.eql(u8, value, DEFAULT_MODEL)) return null;
    return value;
}

/// Effort tiers agy folds into model ids, as `<base>-<tier>`.
const EFFORT_TIERS = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };

const SplitModelId = struct { base: []const u8, effort: ?[]const u8 };

/// Splits an agy model id into its base model and thinking tier:
/// `gemini-3.8-flash-high` is base `gemini-3.8-flash`, tier `high`. Ids
/// without a tier suffix (`claude-sonnet-4-6`) are their own base.
fn splitModelId(id: []const u8) SplitModelId {
    for (EFFORT_TIERS) |tier| {
        if (id.len > tier.len + 1 and std.mem.endsWith(u8, id, tier) and id[id.len - tier.len - 1] == '-') {
            return .{ .base = id[0 .. id.len - tier.len - 1], .effort = id[id.len - tier.len ..] };
        }
    }
    return .{ .base = id, .effort = null };
}

fn catalogHasModel(entries: []const std.json.Value, id: []const u8) bool {
    for (entries) |entry| {
        const listed = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        if (std.mem.eql(u8, listed, id)) return true;
    }
    return false;
}

/// The agy model id to pass to `session/set_model` once the session is up,
/// or null when the session already runs it or agy lists no match. Verde
/// threads store agy's base model (`gemini-3.8-flash`) and a separate
/// reasoning effort; agy serves the pair as one id (`gemini-3.8-flash-low`).
/// A null or "default" model keeps the session's current base, and a null
/// effort keeps the session's current tier when the base offers it. Exact
/// catalog ids (older thread refs such as `gemini-3.8-flash-low`) still
/// resolve. agy rejects ids outside its catalog, so a stale model or tier
/// keeps the session's current model rather than failing the turn.
fn sessionModelSwitchAlloc(
    allocator: std.mem.Allocator,
    line: []const u8,
    requested_model: ?[]const u8,
    requested_effort: ?provider_types.ReasoningEffort,
) !?[]u8 {
    if (requested_model == null and requested_effort == null) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return null;
    defer parsed.deinit();
    if ((acp.responseId(parsed.value) orelse return null) != 2) return null;
    const result = acp.getObjectField(parsed.value, "result") orelse return null;
    const models = acp.getObjectField(result, "models") orelse return null;
    const entries_value = acp.getObjectField(models, "availableModels") orelse return null;
    if (entries_value != .array) return null;
    const entries = entries_value.array.items;
    const current = acp.getOptionalObjectString(models, "currentModelId");
    const current_split: ?SplitModelId = if (current) |id| splitModelId(id) else null;

    var target_buffer: [256]u8 = undefined;
    const target: []const u8 = blk: {
        if (requested_model) |model| {
            // An exact catalog id names its own tier unless an effort overrides it.
            if (requested_effort == null and catalogHasModel(entries, model)) break :blk model;
        }
        const base = if (requested_model) |model| splitModelId(model).base else (if (current_split) |split| split.base else return null);
        const effort: ?[]const u8 = if (requested_effort) |effort|
            @tagName(effort)
        else if (requested_model) |model|
            (splitModelId(model).effort orelse if (current_split) |split| split.effort else null)
        else
            null;
        if (effort) |tier| {
            const id = std.fmt.bufPrint(&target_buffer, "{s}-{s}", .{ base, tier }) catch return null;
            if (catalogHasModel(entries, id)) break :blk id;
        }
        if (catalogHasModel(entries, base)) break :blk base;
        // The base exists only with tiers: keep the session's tier when it
        // is on the same base, else agy's top tier for that base.
        if (current_split) |split| {
            if (std.mem.eql(u8, split.base, base)) return null;
        }
        for ([_][]const u8{ "high", "medium", "low" }) |tier| {
            const id = std.fmt.bufPrint(&target_buffer, "{s}-{s}", .{ base, tier }) catch return null;
            if (catalogHasModel(entries, id)) break :blk id;
        }
        return null;
    };
    if (current) |id| {
        if (std.mem.eql(u8, id, target)) return null;
    }
    return try allocator.dupe(u8, target);
}

// agy session/list entries carry sessionId/cwd/title/updatedAt (ISO-8601, so
// lexicographic comparison orders chronologically).
fn newestSessionIdAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const result = acp.getObjectField(value, "result") orelse return null;
    const sessions = acp.getObjectField(result, "sessions") orelse return null;
    if (sessions != .array) return null;

    var newest_id: ?[]const u8 = null;
    var newest_stamp: []const u8 = "";
    for (sessions.array.items) |session| {
        if (session != .object) continue;
        const id = acp.getOptionalObjectString(session, "sessionId") orelse continue;
        const stamp = acp.getOptionalObjectString(session, "updatedAt") orelse "";
        if (newest_id == null or std.mem.order(u8, stamp, newest_stamp) != .lt) {
            newest_id = id;
            newest_stamp = stamp;
        }
    }
    const id = newest_id orelse return null;
    return try allocator.dupe(u8, id);
}

// Parses `result.models.availableModels` ({modelId, name}) from a session
// response into one row per base model. agy folds its thinking level into the
// id (`gemini-3.8-flash-high` / name `Gemini 3.8 Flash (High)`); Verde shows
// the base model and offers those tiers in its separate reasoning menu, so
// each row carries its tiers in `grok_effort_values` (the shared per-model
// effort catalog field).
fn parseAvailableModelsAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]provider_types.ModelInfo {
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }
    var tiers: std.ArrayList(std.ArrayList([:0]const u8)) = .empty;
    defer {
        for (tiers.items) |*list| {
            for (list.items) |tier| allocator.free(tier);
            list.deinit(allocator);
        }
        tiers.deinit(allocator);
    }

    const result = acp.getObjectField(value, "result") orelse return error.AcpFailed;
    const model_state = acp.getObjectField(result, "models");
    const entries = if (model_state) |ms| acp.getObjectField(ms, "availableModels") else null;
    if (entries == null or entries.? != .array) {
        return parseConfigOptionModelsAlloc(allocator, result);
    }
    for (entries.?.array.items) |entry| {
        if (entry != .object) continue;
        const id = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        const split = splitModelId(id);
        const index = for (models.items, 0..) |model, i| {
            if (std.mem.eql(u8, model.model_id, split.base)) break i;
        } else blk: {
            const name = baseModelName(acp.getOptionalObjectString(entry, "name") orelse split.base);
            const description = acp.getOptionalObjectString(entry, "description");
            const owned_description: ?[]const u8 = if (description) |text| try allocator.dupe(u8, text) else null;
            errdefer if (owned_description) |text| allocator.free(text);
            try models.append(allocator, .{
                .provider_id = try allocator.dupe(u8, "antigravity"),
                .provider_name = try allocator.dupe(u8, "Antigravity"),
                .model_id = try allocator.dupe(u8, split.base),
                .model_name = try allocator.dupe(u8, name),
                .description = owned_description,
                .reasoning_supported = false,
            });
            try tiers.append(allocator, .empty);
            break :blk models.items.len - 1;
        };
        if (split.effort) |tier| {
            const owned = try allocator.dupeZ(u8, tier);
            errdefer allocator.free(owned);
            try tiers.items[index].append(allocator, owned);
        }
    }
    if (models.items.len == 0) return error.AcpFailed;
    for (models.items, tiers.items) |*model, *list| {
        if (list.items.len == 0) continue;
        model.reasoning_supported = true;
        model.grok_effort_values = try list.toOwnedSlice(allocator);
    }
    return models.toOwnedSlice(allocator);
}

/// Fallback when a session response publishes models via ACP `configOptions`
/// (`id == "model"` and optional `id == "thought_level"`) without `models.availableModels`.
fn parseConfigOptionModelsAlloc(allocator: std.mem.Allocator, result: std.json.Value) ![]provider_types.ModelInfo {
    const config_options = acp.getObjectField(result, "configOptions") orelse return error.AcpFailed;
    if (config_options != .array) return error.AcpFailed;

    var model_entries: ?[]const std.json.Value = null;
    var effort_entries: ?[]const std.json.Value = null;
    for (config_options.array.items) |entry| {
        if (entry != .object) continue;
        const id = acp.getOptionalObjectString(entry, "id") orelse continue;
        const options = acp.getObjectField(entry, "options") orelse continue;
        if (options != .array) continue;
        if (std.mem.eql(u8, id, "model")) {
            model_entries = options.array.items;
        } else if (std.mem.eql(u8, id, "thought_level")) {
            effort_entries = options.array.items;
        }
    }
    const raw_models = model_entries orelse return error.AcpFailed;
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }
    for (raw_models) |entry| {
        if (entry != .object) continue;
        const id = acp.getOptionalObjectString(entry, "value") orelse continue;
        const name = acp.getOptionalObjectString(entry, "name") orelse id;
        const description = acp.getOptionalObjectString(entry, "description");
        const owned_description: ?[]const u8 = if (description) |text| try allocator.dupe(u8, text) else null;
        errdefer if (owned_description) |text| allocator.free(text);

        var effort_values: ?[][:0]const u8 = null;
        if (effort_entries) |efforts| {
            var list: std.ArrayList([:0]const u8) = .empty;
            errdefer {
                for (list.items) |item| allocator.free(item);
                list.deinit(allocator);
            }
            for (efforts) |opt| {
                if (opt != .object) continue;
                const val = acp.getOptionalObjectString(opt, "value") orelse continue;
                try list.append(allocator, try allocator.dupeZ(u8, val));
            }
            if (list.items.len > 0) {
                effort_values = try list.toOwnedSlice(allocator);
            } else {
                list.deinit(allocator);
            }
        }
        errdefer if (effort_values) |values| {
            for (values) |item| allocator.free(item);
            allocator.free(values);
        };

        try models.append(allocator, .{
            .provider_id = try allocator.dupe(u8, "antigravity"),
            .provider_name = try allocator.dupe(u8, "Antigravity"),
            .model_id = try allocator.dupe(u8, id),
            .model_name = try allocator.dupe(u8, name),
            .description = owned_description,
            .reasoning_supported = effort_values != null,
            .grok_effort_values = effort_values,
        });
    }
    if (models.items.len == 0) return error.AcpFailed;
    return models.toOwnedSlice(allocator);
}

/// "Gemini 3.8 Flash (High)" -> "Gemini 3.8 Flash"; other names unchanged.
fn baseModelName(name: []const u8) []const u8 {
    const open = std.mem.lastIndexOf(u8, name, " (") orelse return name;
    if (!std.mem.endsWith(u8, name, ")")) return name;
    const inner = name[open + 2 .. name.len - 1];
    for ([_][]const u8{ "Low", "Medium", "High", "XHigh", "Extra High", "Max" }) |tier| {
        if (std.ascii.eqlIgnoreCase(inner, tier)) return name[0..open];
    }
    return name;
}

fn resolveAgyExecutableAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    configured: []const u8,
) ![]u8 {
    const candidates = [_][]const u8{ configured, DEFAULT_EXECUTABLE };
    var tried: [2][]const u8 = .{ "", "" };
    var tried_len: usize = 0;
    for (candidates) |candidate| {
        if (candidate.len == 0) continue;
        var duplicate = false;
        for (tried[0..tried_len]) |old| {
            if (std.mem.eql(u8, old, candidate)) duplicate = true;
        }
        if (duplicate) continue;
        tried[tried_len] = candidate;
        tried_len += 1;
        return process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, candidate) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => continue,
            else => return err,
        };
    }

    if (env_map.get("HOME")) |home| {
        if (home.len > 0) {
            const fallback = try std.fs.path.join(allocator, &.{ home, INSTALL_FALLBACK_RELATIVE });
            defer allocator.free(fallback);
            if (process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, fallback)) |resolved| {
                return resolved;
            } else |err| switch (err) {
                error.FileNotFound, error.AccessDenied => {},
                else => return err,
            }
        }
    }

    runtime_log.diagnostic("agy CLI not found; install it with `curl -fsSL https://antigravity.google/cli/install.sh | bash`, ensure `agy` is on PATH, then run `agy acp --login`.", .{});
    return error.FileNotFound;
}

test "parseAvailableModelsAlloc groups agy tiers under base models" {
    const payload =
        \\{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s-1","models":{"availableModels":[
        \\{"modelId":"gemini-3.8-flash-high","name":"Gemini 3.8 Flash (High)"},
        \\{"modelId":"gemini-3.8-flash-medium","name":"Gemini 3.8 Flash (Medium)"},
        \\{"modelId":"gemini-3.8-flash-low","name":"Gemini 3.8 Flash (Low)"},
        \\{"modelId":"claude-sonnet-4-6","name":"Claude Sonnet 4.6 (Thinking)"}],
        \\"currentModelId":"gemini-3.8-flash-high"},"modes":{"currentModeId":"default","availableModes":[]}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();
    const models = try parseAvailableModelsAlloc(std.testing.allocator, parsed.value);
    defer provider_types.freeModelInfos(std.testing.allocator, models);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("antigravity", models[0].provider_id);
    try std.testing.expectEqualStrings("gemini-3.8-flash", models[0].model_id);
    try std.testing.expectEqualStrings("Gemini 3.8 Flash", models[0].model_name);
    try std.testing.expect(models[0].reasoning_supported);
    const tiers = models[0].grok_effort_values.?;
    try std.testing.expectEqual(@as(usize, 3), tiers.len);
    try std.testing.expectEqualStrings("high", tiers[0]);
    try std.testing.expectEqualStrings("low", tiers[2]);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", models[1].model_id);
    try std.testing.expectEqualStrings("Claude Sonnet 4.6 (Thinking)", models[1].model_name);
    try std.testing.expect(!models[1].reasoning_supported);
    try std.testing.expectEqual(@as(?[][:0]const u8, null), models[1].grok_effort_values);

    var missing = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s-1"}}
    , .{});
    defer missing.deinit();
    try std.testing.expectError(error.AcpFailed, parseAvailableModelsAlloc(std.testing.allocator, missing.value));
}

test "sessionModelSwitchAlloc resolves base model plus effort to a listed agy id" {
    const allocator = std.testing.allocator;
    const line =
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-1","models":{"availableModels":[
        \\{"modelId":"gemini-3.8-flash-high","name":"High"},{"modelId":"gemini-3.8-flash-low","name":"Low"},
        \\{"modelId":"claude-sonnet-4-6","name":"Claude"}],
        \\"currentModelId":"gemini-3.8-flash-high"}}}
    ;
    const Case = struct { model: ?[]const u8, effort: ?provider_types.ReasoningEffort, expected: ?[]const u8 };
    const cases = [_]Case{
        // Base model + effort -> the folded id.
        .{ .model = "gemini-3.8-flash", .effort = .low, .expected = "gemini-3.8-flash-low" },
        // Already running it.
        .{ .model = "gemini-3.8-flash", .effort = .high, .expected = null },
        // Base model without effort keeps the session's tier.
        .{ .model = "gemini-3.8-flash", .effort = null, .expected = null },
        // Effort only (default model) changes the current model's tier.
        .{ .model = null, .effort = .low, .expected = "gemini-3.8-flash-low" },
        // An unlisted tier keeps the session's current model.
        .{ .model = "gemini-3.8-flash", .effort = .medium, .expected = null },
        // Older exact refs still resolve.
        .{ .model = "gemini-3.8-flash-low", .effort = null, .expected = "gemini-3.8-flash-low" },
        // A model without tiers ignores the effort.
        .{ .model = "claude-sonnet-4-6", .effort = .high, .expected = "claude-sonnet-4-6" },
        .{ .model = "retired-model", .effort = null, .expected = null },
        .{ .model = null, .effort = null, .expected = null },
    };
    for (cases) |case| {
        const switched = try sessionModelSwitchAlloc(allocator, line, case.model, case.effort);
        defer if (switched) |id| allocator.free(id);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, switched.?);
        } else {
            try std.testing.expectEqual(@as(?[]u8, null), switched);
        }
    }
    try std.testing.expectEqual(@as(?[]u8, null), try sessionModelSwitchAlloc(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", "gemini-3.8-flash", .low));
    try std.testing.expectEqual(@as(?[]const u8, null), requestedModel("default"));
    try std.testing.expectEqualStrings("gemini-3.8-flash", requestedModel("gemini-3.8-flash").?);
}

test "account eligibility notices become a readable error" {
    const raw = "\n⚠ You do not have a valid license of this product. Please contact your administrator to request a license. (#3501)\n";
    try std.testing.expectEqualStrings(ACCOUNT_INELIGIBLE_MESSAGE, antigravityAgentErrorMessage(raw).?);
    try std.testing.expectEqual(@as(?[]const u8, null), antigravityAgentErrorMessage("Here is the license file you asked about."));
}

test "modelSwitchResponse recognizes only the set_model reply" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?bool, true), try modelSwitchResponse(allocator, "{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":12}"));
    try std.testing.expectEqual(@as(?bool, false), try modelSwitchResponse(allocator, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32602,\"message\":\"unknown model\"},\"id\":12}"));
    try std.testing.expectEqual(@as(?bool, null), try modelSwitchResponse(allocator, "{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":3}"));
    try std.testing.expectEqual(@as(?bool, null), try modelSwitchResponse(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"session/request_permission\",\"id\":12,\"params\":{}}"));
    try std.testing.expectEqual(@as(?bool, null), try modelSwitchResponse(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{}}"));
}

test "configSwitchPlanFromLineAlloc plans model and thought_level switches via configOptions" {
    const allocator = std.testing.allocator;
    const line =
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-1","configOptions":[
        \\{"id":"model","type":"select","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"},{"value":"gemini-4-carbon","name":"Gemini 4 Carbon"}]},
        \\{"id":"thought_level","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"},{"value":"xhigh","name":"Extra"}]}
        \\]}}
    ;
    var both = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-carbon", .low);
    defer both.deinit(allocator);
    try std.testing.expect(both.has_config_options);
    try std.testing.expectEqualStrings("gemini-4-carbon", both.model.?);
    try std.testing.expectEqualStrings("low", both.effort.?);

    // Already on requested model and effort -> no switches needed.
    var same = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-neon", .high);
    defer same.deinit(allocator);
    try std.testing.expect(same.has_config_options);
    try std.testing.expectEqual(@as(?[]u8, null), same.model);
    try std.testing.expectEqual(@as(?[]u8, null), same.effort);

    // Legacy folded model ref splits into base model + effort.
    var folded = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-neon-xhigh", null);
    defer folded.deinit(allocator);
    try std.testing.expect(folded.has_config_options);
    try std.testing.expectEqual(@as(?[]u8, null), folded.model);
    try std.testing.expectEqualStrings("xhigh", folded.effort.?);

    // Legacy response without configOptions falls back to session/set_model.
    var legacy = try configSwitchPlanFromLineAlloc(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-1\"}}", 2, "gemini-4-carbon", .low);
    defer legacy.deinit(allocator);
    try std.testing.expect(!legacy.has_config_options);
}

test "parseAvailableModelsAlloc falls back to configOptions and parseTierNameAlloc reads tier" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s-1","configOptions":[
        \\{"id":"model","type":"select","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini 4 Neon"},{"value":"gemini-4-carbon","name":"Gemini 4 Carbon"}]},
        \\{"id":"thought_level","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}
        \\],"_meta":{"antigravity":{"tier":{"name":"Google AI Pro","id":"g1-pro-tier"}}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    const models = try parseAvailableModelsAlloc(allocator, parsed.value);
    defer provider_types.freeModelInfos(allocator, models);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("gemini-4-neon", models[0].model_id);
    try std.testing.expectEqualStrings("Gemini 4 Neon", models[0].model_name);
    try std.testing.expect(models[0].reasoning_supported);
    try std.testing.expectEqual(@as(usize, 2), models[0].grok_effort_values.?.len);

    const tier = (try parseTierNameAlloc(allocator, parsed.value)).?;
    defer allocator.free(tier);
    try std.testing.expectEqualStrings("Google AI Pro", tier);
}

test "systemPrompt.append capability and _meta serialization" {
    const allocator = std.testing.allocator;
    const init_json =
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"sessionCapabilities":{"resume":{}},"_meta":{"antigravity":{"tier":true,"systemPrompt":{"append":true}}}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, init_json, .{});
    defer parsed.deinit();
    const caps = acp.parseCapabilities(parsed.value);
    try std.testing.expect(caps.system_prompt_append);

    const appendix: []const u8 = "<verde_workspace>root</verde_workspace>";
    const req = try acp.makeTurnSessionRequestAlloc(allocator, 2, caps, .{
        .cwd = "/w",
        .session_id = "s-1",
        .meta_context = @ptrCast(&appendix),
        .meta_with_context = writeSystemPromptMeta,
    });
    defer allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"<verde_workspace>root</verde_workspace>\"}}}") != null);
}
