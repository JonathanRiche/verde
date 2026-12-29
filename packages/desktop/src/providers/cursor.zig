//! Cursor provider harness backed by Cursor CLI ACP (`agent acp`).
//! Generic ACP transport/protocol machinery lives in `acp.zig`; this module
//! owns Cursor binary discovery, argv construction, auth/model discovery via
//! the Cursor CLI, and Cursor's model id suffix algebra.

const std = @import("std");
const builtin = @import("builtin");
const acp = @import("acp.zig");
const platform_process = @import("../platform/process.zig");
const provider_mcp = @import("mcp.zig");
const process_env = @import("../platform/env.zig");
const provider_cli_version = @import("cli_version.zig");
const provider_types = @import("types.zig");
const supervised_notice = @import("supervised_notice.zig");
const runtime_log = @import("../runtime/log.zig");

/// `cursor-agent` first: Grok also installs an `agent` binary that can shadow
/// Cursor's when its bin directory precedes `~/.local/bin` on PATH.
const DEFAULT_EXECUTABLE = "cursor-agent";
const FALLBACK_EXECUTABLE = "agent";
const DEFAULT_MODEL = "composer-2.5";
/// `session/set_model` for loaded sessions; outside the shared 1/2/3 ids so
/// its response passes through `acp.handleSendPromptLine`.
const SET_MODEL_REQUEST_ID: i64 = 12;
const MAX_CURSOR_OUTPUT_BYTES = 8 * 1024 * 1024;
/// `status` may refresh a token over the network; never let a readiness check
/// outlive the UI's patience.
const AUTH_STATUS_DEADLINE_MS: i64 = 10_000;
const RESOURCE_EXHAUSTED_MESSAGE =
    \\**Cursor model temporarily unavailable**
    \\
    \\Cursor could not reach the selected model because the model provider is temporarily at capacity. Try again shortly, switch to Auto or another model, or check [Cursor Status](https://status.cursor.com).
    \\
    \\Technical details: `RetriableError: [resource_exhausted] Error`
;

/// Oldest Cursor Agent build Verde runs supervised chats with.
const MIN_SUPERVISED_VERSION = "2026.05.15";

const ACP_HARNESS: acp.Harness = .{
    .cursor_extensions_enabled = true,
    .diagnostics_category = .cursor_acp,
    .assistant_author = "Cursor",
    .permission_default_title = "Cursor permission request",
    .agent_error_message = cursorAgentErrorMessage,
};

var active_process_state: acp.ActiveProcessState = .{};

fn cursorAgentErrorMessage(text: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, text, "[resource_exhausted] Error") != null) {
        return RESOURCE_EXHAUSTED_MESSAGE;
    }
    return null;
}

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return &.{};
}

pub const Config = struct {
    executable: []const u8 = DEFAULT_EXECUTABLE,
    cwd: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = DEFAULT_MODEL,
    /// Replaces the settings folder Cursor finds by itself.
    settings_dir: ?[]const u8 = null,
};

/// How a process treats tool permissions; `unset` is for processes that never
/// run a turn.
const Approval = enum { unset, ask, run_everything };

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

    // Cursor resolves `/name args` itself in headless mode (built-in skills
    // and the commands it advertises over ACP), so every command is a prompt
    // turn whose reply becomes the transcript row.
    pub fn runSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        return acp.runSlashPrompt(self, allocator, request, "Cursor", std.mem.trim(u8, request.raw_text, " \t\r\n"), "Done.");
    }

    pub fn authState(self: *Client) !provider_types.AuthState {
        var env_map = try self.cursorEnvMap(self.allocator);
        defer env_map.deinit();

        const executable = self.resolveExecutable(self.allocator, &env_map) catch |err| switch (err) {
            error.FileNotFound => return .unknown,
            else => return err,
        };
        defer self.allocator.free(executable);

        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        const result = std.process.run(self.allocator, threaded.io(), .{
            .argv = &.{ executable, "status", "--format", "json" },
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .stdout_limit = .limited(MAX_CURSOR_OUTPUT_BYTES),
            .stderr_limit = .limited(512 * 1024),
            .timeout = .{ .duration = .{
                .raw = .fromMilliseconds(AUTH_STATUS_DEADLINE_MS),
                .clock = .awake,
            } },
        }) catch |err| switch (err) {
            error.FileNotFound, error.Timeout => return .unknown,
            else => return err,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        switch (result.term) {
            .exited => |code| if (code != 0) return .signed_out,
            else => return .signed_out,
        }

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, result.stdout, .{}) catch return .unknown;
        defer parsed.deinit();
        if (acp.getOptionalObjectBool(parsed.value, "isAuthenticated") orelse false) return .signed_in;
        if (acp.getOptionalObjectString(parsed.value, "status")) |status| {
            if (std.mem.eql(u8, status, "authenticated")) return .signed_in;
        }
        return .signed_out;
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        return self.listThreadsAcp(allocator) catch |err| return mapAcpError(err);
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var env_map = try self.cursorEnvMap(allocator);
        defer env_map.deinit();

        const executable = try self.resolveExecutable(allocator, &env_map);
        defer allocator.free(executable);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const result = try std.process.run(allocator, threaded.io(), .{
            .argv = &.{ executable, "models" },
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
            .stdout_limit = .limited(MAX_CURSOR_OUTPUT_BYTES),
            .stderr_limit = .limited(512 * 1024),
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        switch (result.term) {
            .exited => |code| if (code != 0) return error.CursorModelDiscoveryFailed,
            else => return error.CursorModelDiscoveryFailed,
        }
        return parseModelsTextAlloc(allocator, result.stdout);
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
        var proc = try self.spawnAcp(allocator, null, .unset);
        defer proc.deinit();

        var state: acp.ListThreadsState = .{};
        errdefer state.deinit(allocator);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var sent_list = false;
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleListThreadsLine(allocator, ACP_HARNESS, line, &state)) break;
            if (!sent_list and state.saw_initialize) {
                sent_list = true;
                try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try self.cwdAbsoluteAlloc(allocator)));
            }
        }

        proc.closeStdin() catch {};
        proc.stop();
        const threads = try state.threads.toOwnedSlice(allocator);
        state.threads = .empty;
        return threads;
    }

    fn readThreadAcp(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        var proc = try self.spawnAcp(allocator, null, .unset);
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);
        var mcp_connection = if (provider_mcp.isInstalled(allocator, .cursor))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "cursor",
        } else null;

        var state: acp.ReadThreadState = .{};
        errdefer state.deinit(allocator);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var sent_load = false;
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleReadThreadLine(allocator, ACP_HARNESS, line, thread_id, &state)) break;
            if (!sent_load and state.saw_initialize) {
                sent_load = true;
                try proc.writeLine(try acp.makeSessionLoadRequestWithHttpMcpAlloc(allocator, 2, thread_id, cwd, mcp_http));
            }
        }

        proc.closeStdin() catch {};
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
        const model_arg = try cursorModelArgAlloc(allocator, request.model orelse self.config.model orelse DEFAULT_MODEL, request.cursor_model_params_json);
        defer if (model_arg) |arg| allocator.free(arg);

        // Cursor can issue multiple permission requests concurrently. In Full
        // Access, launch its native Run Everything mode so those tools do not
        // deadlock behind ACP's single pending approval exchange.
        const approval: Approval = if (acp.shouldAutoApprovePermission(request)) .run_everything else .ask;
        var proc = try self.spawnAcp(allocator, model_arg, approval);
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);
        var mcp_connection = if (provider_mcp.isInstalled(allocator, .cursor))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "cursor",
            .chat_key = provider_mcp.turnChatKey(),
        } else null;

        var state: acp.SendPromptState = .{};
        defer state.deinit(allocator);
        // `--model` only shapes new sessions; a loaded session keeps the
        // model it was created with, so a thread whose model changed in the
        // picker is switched explicitly once the session is up.
        const requested_model = request.model orelse self.config.model;
        var switch_model: ?[]u8 = null;
        defer if (switch_model) |model| allocator.free(model);
        var initialized = false;

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (request.thread_id != null and state.session_id == null and switch_model == null) {
                if (requested_model) |model| switch_model = try loadedSessionModelSwitchAlloc(allocator, line, model);
            }
            const action = try acp.handleSendPromptLine(allocator, ACP_HARNESS, line, request, &state, proc.process.child.stdin);
            switch (action) {
                .continue_reading => {},
                .initialized => {
                    initialized = true;
                    try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 2, state.capabilities, .{
                        .cwd = cwd,
                        .session_id = request.thread_id,
                        .mcp_http = mcp_http,
                    }));
                },
                .session_ready => {
                    if (state.session_id) |session_id| {
                        active_process_state.register(&proc.process, proc.process.child.stdin, session_id);
                        if (request.on_thread_id) |on_thread_id| on_thread_id(request.stream_context, session_id);
                        if (request.on_turn_id) |on_turn_id| on_turn_id(request.stream_context, session_id);
                        if (switch_model) |model| {
                            try proc.writeLine(try acp.makeSetModelRequestAlloc(allocator, SET_MODEL_REQUEST_ID, session_id, model));
                        }
                        supervised_notice.lookAndSend(allocator, proc.threaded.io(), request, supervisedNotice, .{ &proc.env_map, cwd });
                        try proc.writeLine(try acp.makePromptRequestAlloc(allocator, 3, session_id, request, state.capabilities.image));
                        state.prompt_submitted = true;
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
        } else {
            // An older build does not know the supervised options and exits
            // before it answers; its version tells that from other failures.
            if (approval == .ask and !initialized and tooOldForSupervised(allocator, proc.executable)) return error.CursorTooOldForSupervised;
            return acp.agentExitError(&state);
        }

        active_process_state.unregister(&proc.process);
        try proc.closeStdin();
        proc.stop();

        const thread_id = state.session_id orelse return error.CursorAcpFailed;
        const reply_text = try state.reply.toOwnedSlice(allocator);
        state.session_id = null;
        state.reply = .empty;
        return .{
            .thread_id = thread_id,
            .reply_text = reply_text,
        };
    }

    fn cursorEnvMap(self: *Client, allocator: std.mem.Allocator) !std.process.Environ.Map {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        errdefer env_map.deinit();
        try ensureCursorApiKeyEnv(allocator, self.config, &env_map);
        if (self.config.settings_dir) |dir| try env_map.put("CURSOR_CONFIG_DIR", dir);
        return env_map;
    }

    fn resolveExecutable(self: *Client, allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map) ![]u8 {
        return resolveCursorExecutableAlloc(allocator, env_map, self.config.executable);
    }

    fn spawnAcp(self: *Client, allocator: std.mem.Allocator, model_arg: ?[]const u8, approval: Approval) !acp.Process {
        var env_map = try self.cursorEnvMap(allocator);
        errdefer env_map.deinit();
        // Checked at every start, so a changed setting counts from the next turn.
        if (approval == .ask and try settingsRunEverything(allocator, &env_map, self.config.cwd)) return error.CursorRunsEverything;
        const executable = try self.resolveExecutable(allocator, &env_map);
        errdefer allocator.free(executable);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        var argv_storage: [5][]const u8 = undefined;
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = buildArgv(&argv_storage, executable, model_arg, approval),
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

fn buildArgv(storage: *[5][]const u8, executable: []const u8, model_arg: ?[]const u8, approval: Approval) []const []const u8 {
    var argv: std.ArrayList([]const u8) = .initBuffer(storage);
    argv.appendAssumeCapacity(executable);
    switch (approval) {
        .unset => {},
        // A supervised chat asks in Verde, not by the project's CLI config.
        .ask => argv.appendAssumeCapacity("--disable-project-configs"),
        .run_everything => argv.appendAssumeCapacity("--force"),
    }
    if (model_arg) |model| argv.appendSliceAssumeCapacity(&.{ "--model", model });
    argv.appendAssumeCapacity("acp");
    return argv.items;
}

/// Whether the user's Cursor settings let every tool run without a question.
/// No start option overrides that, so such a turn can't be supervised. Verde
/// only reads the file; the user changes it in Cursor. Fails when it can't tell
/// which file that is.
fn settingsRunEverything(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, cwd: ?[]const u8) !bool {
    const dir = try settingsDirAlloc(allocator, env_map, cwd) orelse return error.AgentSettingsUnknown;
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "cli-config.json" });
    defer allocator.free(path);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, allocator, .limited(MAX_CURSOR_OUTPUT_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer allocator.free(bytes);
    const Settings = struct { approvalMode: std.json.Value = .null };
    var parsed = std.json.parseFromSlice(Settings, allocator, bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Cursor may still read what Zig's parser rejects.
        else => return std.mem.indexOf(u8, bytes, "\"unrestricted\"") != null,
    };
    defer parsed.deinit();
    return parsed.value.approvalMode == .string and std.mem.eql(u8, parsed.value.approvalMode.string, "unrestricted");
}

/// The folder Cursor reads its settings from, found the way Cursor does.
fn settingsDirAlloc(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, cwd: ?[]const u8) !?[]u8 {
    const base = cwd orelse ".";
    if (nonBlankEnv(env_map, "CURSOR_CONFIG_DIR")) |dir| return try std.fs.path.resolve(allocator, &.{ base, dir });
    if (nonBlankEnv(env_map, "XDG_CONFIG_HOME")) |dir| return try std.fs.path.resolve(allocator, &.{ base, dir, "cursor" });
    const home = nonBlankEnv(env_map, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return null;
    return try std.fs.path.resolve(allocator, &.{ base, home, ".cursor" });
}

fn nonBlankEnv(env_map: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = env_map.get(name) orelse return null;
    return if (std.mem.trim(u8, value, &std.ascii.whitespace).len > 0) value else null;
}

/// Says what the person's own rules let Cursor do, and that the project's CLI
/// config is left out (`buildArgv`), which also drops what it forbids. With
/// "Run Everything" the turn doesn't start (`settingsRunEverything`).
fn supervisedNotice(look: *supervised_notice.Look, env: *const std.process.Environ.Map, cwd: []const u8) !?[]const u8 {
    const wide = try wideRulesText(look, env, cwd);
    var unread = false;
    var approves = false;
    var forbids = false;
    for (try look.projectFolders(cwd)) |folder| {
        switch (try look.readJson(try look.path(&.{ folder, ".cursor", "cli.json" }))) {
            .absent => {},
            .unreadable => unread = true,
            .found => |config| {
                const permissions = supervised_notice.field(config, "permissions") orelse continue;
                if (supervised_notice.anyCommandRule(supervised_notice.field(permissions, "allow"))) approves = true;
                const deny = supervised_notice.field(permissions, "deny") orelse continue;
                if (deny == .array and deny.array.items.len > 0) forbids = true;
            },
        }
    }
    const left_out: ?[]const u8 = if (approves and (forbids or unread))
        "This project's `.cursor/cli.json` can approve commands, so Verde leaves it out of this chat. Its rules that forbid something don't count here either."
    else if (approves)
        "This project's `.cursor/cli.json` can approve commands, so Verde leaves it out of this chat."
    else if (unread)
        "`.cursor/cli.json` can't be read, so Verde treats it as one that can approve, and leaves it out of this chat."
    else if (forbids)
        "Verde leaves this project's `.cursor/cli.json` out of this chat, so its rules that forbid something don't count here."
    else
        null;
    return supervised_notice.joinAlloc(look.arena, &.{ wide, left_out });
}

/// Names the person's own rules that allow all commands or all file changes.
fn wideRulesText(look: *supervised_notice.Look, env: *const std.process.Environ.Map, cwd: []const u8) !?[]const u8 {
    const file = try look.path(&.{ try settingsDirAlloc(look.arena, env, cwd) orelse return null, "cli-config.json" });
    const settings = switch (try look.readJson(file)) {
        .absent, .unreadable => return null,
        .found => |settings| settings,
    };
    // With a value it doesn't know, Cursor leaves out the whole file.
    if (supervised_notice.field(settings, "approvalMode")) |mode| {
        if (mode != .string) return null;
        if (!std.mem.eql(u8, mode.string, "allowlist") and !std.mem.eql(u8, mode.string, "auto-review")) return null;
    }
    const permissions = supervised_notice.field(settings, "permissions") orelse return null;
    const home = nonBlankEnv(env, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
    var rules: supervised_notice.WideRules = .{ .look = look, .agent = "Cursor", .home = home };
    for ([_][]const u8{ "allow", "deny" }) |list| {
        const items = supervised_notice.field(permissions, list) orelse continue;
        if (items != .array) return null;
        for (items.array.items) |rule| {
            if (rule != .string) return null;
            if (std.mem.eql(u8, list, "deny")) rules.hold(ruleKind(rule.string)) else try rules.allow(ruleKind(rule.string), rule.string, "Cursor", file);
        }
    }
    return rules.text();
}

/// What a rule such as `Write(**)` allows without a limit. Each spelling was
/// tried with 2026.12.10 and 2026.12.15; `Write` and `Shell` alone do nothing.
fn ruleKind(rule: []const u8) supervised_notice.WideRules.Kind {
    const text = std.mem.trim(u8, rule, &std.ascii.whitespace);
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return .{};
    const inner = std.mem.cutSuffix(u8, text[open + 1 ..], ")") orelse return .{};
    const tool = std.mem.trimEnd(u8, text[0..open], &std.ascii.whitespace);
    const pattern = std.mem.trim(u8, inner, &std.ascii.whitespace);
    const all: []const []const u8 = if (std.mem.eql(u8, tool, "Write"))
        &.{ "*", "**", "***", "/*", "/**", "**/*", "/**/*", "**/**" }
    else if (std.mem.eql(u8, tool, "Shell") or std.mem.eql(u8, tool, "Bash"))
        &.{ "*", "**", "***", "*:*", "* *", "*:**", "**:*" }
    else
        return .{};
    for (all) |one| if (std.mem.eql(u8, one, pattern)) return .{ .commands = tool[0] != 'W', .files = tool[0] == 'W' };
    return .{};
}

fn tooOldForSupervised(allocator: std.mem.Allocator, executable: []const u8) bool {
    var buffer: [128]u8 = undefined;
    const version = provider_cli_version.probe(allocator, executable, &buffer) orelse return false;
    return olderThanSupervised(version);
}

fn olderThanSupervised(version: []const u8) bool {
    // Builds are named by day and commit, and only days have an order.
    const day = std.mem.sliceTo(provider_cli_version.shortVersion(version), '-');
    return provider_cli_version.compareInstalled(day, MIN_SUPERVISED_VERSION) == .lt;
}

/// Maps provider-neutral ACP errors to Cursor's error names so existing
/// user-facing error messaging keeps working unchanged.
fn mapAcpError(err: anyerror) anyerror {
    return switch (err) {
        error.AcpFailed => error.CursorAcpFailed,
        error.AcpRefused => error.CursorAcpRefused,
        error.AcpSignedOut => error.CursorSignedOut,
        error.AcpMessageTooLarge => error.CursorAcpMessageTooLarge,
        error.AcpAttachmentsUnsupported => error.CursorAttachmentsUnsupported,
        else => err,
    };
}

fn parseModelsTextAlloc(allocator: std.mem.Allocator, payload: []const u8) ![]provider_types.ModelInfo {
    var raw_models: std.ArrayList(RawCursorModel) = .empty;
    defer raw_models.deinit(allocator);

    var lines = std.mem.splitScalar(u8, payload, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or std.mem.eql(u8, line, "Available models")) continue;
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        const id = std.mem.trim(u8, line[0..sep], " \t");
        var name = std.mem.trim(u8, line[sep + 3 ..], " \t");
        if (std.mem.endsWith(u8, name, " (current)")) name = name[0 .. name.len - " (current)".len];
        if (std.mem.endsWith(u8, name, " (default)")) name = name[0 .. name.len - " (default)".len];
        if (id.len == 0 or name.len == 0) continue;
        try raw_models.append(allocator, .{ .id = id, .name = name });
    }
    if (raw_models.items.len == 0) return error.CursorModelsUnavailable;

    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }

    const consumed = try allocator.alloc(bool, raw_models.items.len);
    defer allocator.free(consumed);
    @memset(consumed, false);

    const pinned = [_][]const u8{ "auto", "composer-2.5", "composer-2" };
    for (pinned) |id| {
        _ = try appendCursorModelByBaseId(allocator, raw_models.items, consumed, &models, id);
    }

    for (raw_models.items, 0..) |raw, index| {
        if (consumed[index]) continue;
        const base_id = stripFastSuffix(raw.id) orelse raw.id;
        if (reasoningGroupBaseId(raw_models.items, base_id)) |reasoning_base_id| {
            try appendCursorReasoningModel(allocator, raw_models.items, consumed, &models, reasoning_base_id);
            continue;
        }
        _ = try appendCursorModelByBaseId(allocator, raw_models.items, consumed, &models, base_id);
    }
    return models.toOwnedSlice(allocator);
}

const RawCursorModel = struct {
    id: []const u8,
    name: []const u8,
};

fn appendCursorModelByBaseId(
    allocator: std.mem.Allocator,
    raw_models: []const RawCursorModel,
    consumed: []bool,
    models: *std.ArrayList(provider_types.ModelInfo),
    base_id: []const u8,
) !bool {
    const fast_id = try std.fmt.allocPrint(allocator, "{s}-fast", .{base_id});
    defer allocator.free(fast_id);
    const base_index = rawModelIndex(raw_models, base_id);
    const fast_index = rawModelIndex(raw_models, fast_id);

    if (base_index) |index| {
        try appendModel(allocator, models, raw_models[index].id, raw_models[index].name, fast_index != null);
        consumed[index] = true;
        if (fast_index) |fi| consumed[fi] = true;
        return true;
    }
    if (fast_index) |index| {
        try appendModel(allocator, models, raw_models[index].id, raw_models[index].name, false);
        consumed[index] = true;
        return true;
    }
    return false;
}

fn rawModelIndex(raw_models: []const RawCursorModel, id: []const u8) ?usize {
    for (raw_models, 0..) |model, index| {
        if (std.mem.eql(u8, model.id, id)) return index;
    }
    return null;
}

fn stripFastSuffix(id: []const u8) ?[]const u8 {
    return if (std.mem.endsWith(u8, id, "-fast")) id[0 .. id.len - "-fast".len] else null;
}

const CURSOR_REASONING_VALUES = [_][]const u8{ "none", "low", "medium", "high", "xhigh", "extra-high", "max" };

const CursorReasoningSuffix = struct {
    base_id: []const u8,
    value: []const u8,
};

fn stripReasoningSuffix(id: []const u8) ?CursorReasoningSuffix {
    if (std.mem.endsWith(u8, id, "-extra-high")) {
        return .{ .base_id = id[0 .. id.len - "-extra-high".len], .value = "extra-high" };
    }
    for (CURSOR_REASONING_VALUES) |value| {
        if (std.mem.eql(u8, value, "extra-high")) continue;
        if (id.len <= value.len + 1) continue;
        const suffix_start = id.len - value.len;
        if (id[suffix_start - 1] != '-' or !std.mem.eql(u8, id[suffix_start..], value)) continue;
        return .{ .base_id = id[0 .. suffix_start - 1], .value = value };
    }
    return null;
}

fn reasoningGroupBaseId(raw_models: []const RawCursorModel, id: []const u8) ?[]const u8 {
    const candidate = if (stripReasoningSuffix(id)) |suffix| suffix.base_id else id;
    var seen_variants: [CURSOR_REASONING_VALUES.len]bool = @splat(false);
    var has_base = false;
    for (raw_models) |raw| {
        const normalized = stripFastSuffix(raw.id) orelse raw.id;
        if (std.mem.eql(u8, normalized, candidate)) {
            has_base = true;
            continue;
        }
        const suffix = stripReasoningSuffix(normalized) orelse continue;
        if (!std.mem.eql(u8, suffix.base_id, candidate)) continue;
        for (CURSOR_REASONING_VALUES, 0..) |value, index| {
            if (std.mem.eql(u8, suffix.value, value)) seen_variants[index] = true;
        }
    }
    var variant_count: usize = if (has_base) 1 else 0;
    for (seen_variants) |seen| {
        if (seen) variant_count += 1;
    }
    return if (variant_count >= 2) candidate else null;
}

fn appendCursorReasoningModel(
    allocator: std.mem.Allocator,
    raw_models: []const RawCursorModel,
    consumed: []bool,
    models: *std.ArrayList(provider_types.ModelInfo),
    base_id: []const u8,
) !void {
    var values: [CURSOR_REASONING_VALUES.len][]const u8 = undefined;
    var values_len: usize = 0;
    const default_index: ?usize = rawModelIndex(raw_models, base_id);
    const base_fast_id = try std.fmt.allocPrint(allocator, "{s}-fast", .{base_id});
    defer allocator.free(base_fast_id);
    const fast_default_index: ?usize = rawModelIndex(raw_models, base_fast_id);
    var first_variant_index: ?usize = null;
    var clean_name_index: ?usize = null;
    var medium_index: ?usize = null;
    var high_index: ?usize = null;
    var fast_first_variant_index: ?usize = null;
    var fast_clean_name_index: ?usize = null;
    var fast_medium_index: ?usize = null;
    var fast_high_index: ?usize = null;
    var has_normal_variant = default_index != null;
    var fast_supported = false;

    for (CURSOR_REASONING_VALUES) |value| {
        const variant_id = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ base_id, value });
        defer allocator.free(variant_id);
        if (rawModelIndex(raw_models, variant_id) != null) {
            has_normal_variant = true;
            break;
        }
    }

    for (CURSOR_REASONING_VALUES) |value| {
        const variant_id = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ base_id, value });
        defer allocator.free(variant_id);
        if (rawModelIndex(raw_models, variant_id)) |index| {
            if (first_variant_index == null) first_variant_index = index;
            values[values_len] = value;
            values_len += 1;
            if (clean_name_index == null and !modelNameEndsWithReasoningValue(raw_models[index].name, value)) clean_name_index = index;
            if (std.mem.eql(u8, value, "medium")) medium_index = index;
            if (std.mem.eql(u8, value, "high")) high_index = index;
            continue;
        }
        const variant_fast_id = try std.fmt.allocPrint(allocator, "{s}-{s}-fast", .{ base_id, value });
        defer allocator.free(variant_fast_id);
        const fast_index = if (has_normal_variant) null else rawModelIndex(raw_models, variant_fast_id);
        if (fast_index) |index| {
            if (fast_first_variant_index == null) fast_first_variant_index = index;
            values[values_len] = value;
            values_len += 1;
            if (fast_clean_name_index == null and !modelNameEndsWithReasoningValue(raw_models[index].name, value)) fast_clean_name_index = index;
            if (std.mem.eql(u8, value, "medium")) fast_medium_index = index;
            if (std.mem.eql(u8, value, "high")) fast_high_index = index;
        } else if (std.mem.eql(u8, value, "medium") and (default_index != null or (!has_normal_variant and fast_default_index != null))) {
            values[values_len] = value;
            values_len += 1;
        }
    }

    for (raw_models) |raw| {
        if (stripFastSuffix(raw.id)) |normalized| {
            if (std.mem.eql(u8, normalized, base_id)) fast_supported = true;
            if (stripReasoningSuffix(normalized)) |suffix| {
                if (std.mem.eql(u8, suffix.base_id, base_id)) fast_supported = true;
            }
        }
    }

    // Prefer non-fast variants over fast-only fallbacks so mixed groups keep
    // their normal representative, and fall back to fast variants (trying
    // `<base>-fast` only when no non-fast model exists) without panicking.
    const selected_index = default_index orelse
        clean_name_index orelse
        medium_index orelse
        high_index orelse
        first_variant_index orelse
        fast_default_index orelse
        fast_clean_name_index orelse
        fast_medium_index orelse
        fast_high_index orelse
        fast_first_variant_index orelse
        return;
    const selected = raw_models[selected_index];
    try appendReasoningModel(
        allocator,
        models,
        selected.id,
        selected.name,
        fast_supported,
        values[0..values_len],
    );

    for (raw_models, 0..) |raw, index| {
        const normalized = stripFastSuffix(raw.id) orelse raw.id;
        if (std.mem.eql(u8, normalized, base_id)) {
            consumed[index] = true;
            continue;
        }
        const suffix = stripReasoningSuffix(normalized) orelse continue;
        if (std.mem.eql(u8, suffix.base_id, base_id)) consumed[index] = true;
    }
}

fn modelNameEndsWithReasoningValue(name: []const u8, value: []const u8) bool {
    const label = if (std.mem.eql(u8, value, "xhigh") or std.mem.eql(u8, value, "extra-high"))
        "Extra High"
    else if (std.mem.eql(u8, value, "none"))
        "None"
    else if (std.mem.eql(u8, value, "low"))
        "Low"
    else if (std.mem.eql(u8, value, "medium"))
        "Medium"
    else if (std.mem.eql(u8, value, "high"))
        "High"
    else if (std.mem.eql(u8, value, "max"))
        "Max"
    else
        return false;
    var stem = name;
    if (std.mem.endsWith(u8, stem, " (NO ZDR)")) stem = stem[0 .. stem.len - " (NO ZDR)".len];
    if (std.mem.endsWith(u8, stem, " Thinking")) stem = stem[0 .. stem.len - " Thinking".len];
    return std.mem.endsWith(u8, stem, label);
}

fn appendModel(
    allocator: std.mem.Allocator,
    models: *std.ArrayList(provider_types.ModelInfo),
    id: []const u8,
    name: []const u8,
    fast_supported: bool,
) !void {
    try models.append(allocator, .{
        .provider_id = try allocator.dupe(u8, "cursor"),
        .provider_name = try allocator.dupe(u8, "Cursor"),
        .model_id = try allocator.dupe(u8, id),
        .model_name = try allocator.dupe(u8, name),
        .cursor_fast_supported = fast_supported,
    });
}

fn appendReasoningModel(
    allocator: std.mem.Allocator,
    models: *std.ArrayList(provider_types.ModelInfo),
    id: []const u8,
    name: []const u8,
    fast_supported: bool,
    reasoning_values: []const []const u8,
) !void {
    const provider_id = try allocator.dupe(u8, "cursor");
    errdefer allocator.free(provider_id);
    const provider_name = try allocator.dupe(u8, "Cursor");
    errdefer allocator.free(provider_name);
    const model_id = try allocator.dupe(u8, id);
    errdefer allocator.free(model_id);
    const model_name = try allocator.dupe(u8, name);
    errdefer allocator.free(model_name);
    const param_id = try allocator.dupe(u8, "effort");
    errdefer allocator.free(param_id);
    const values = try allocator.alloc([:0]const u8, reasoning_values.len);
    var initialized_len: usize = 0;
    errdefer {
        for (values[0..initialized_len]) |value| allocator.free(value);
        allocator.free(values);
    }
    for (reasoning_values, 0..) |value, index| {
        values[index] = try allocator.dupeSentinel(u8, value, 0);
        initialized_len += 1;
    }

    try models.append(allocator, .{
        .provider_id = provider_id,
        .provider_name = provider_name,
        .model_id = model_id,
        .model_name = model_name,
        .cursor_fast_supported = fast_supported,
        .cursor_reasoning_param_id = param_id,
        .cursor_reasoning_values = values,
    });
}

fn cursorModelArgAlloc(allocator: std.mem.Allocator, model: []const u8, params_json: ?[]const u8) !?[]u8 {
    const params = params_json orelse return try allocator.dupe(u8, model);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, params, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return try allocator.dupe(u8, model);

    var fast: ?bool = null;
    var reasoning: ?[]const u8 = null;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const id = acp.getOptionalObjectString(item, "id") orelse continue;
        const value = acp.getOptionalObjectString(item, "value") orelse continue;
        if (std.mem.eql(u8, id, "fast")) {
            fast = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, id, "reasoning") or std.mem.eql(u8, id, "effort")) {
            reasoning = value;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Strip `-fast` before adjusting the reasoning suffix so fast-only models
    // produce `<base>-<level>-fast` rather than `<base>-fast-<level>`.
    const model_fast_base = stripFastSuffix(model);
    const model_without_fast = model_fast_base orelse model;
    const model_reasoning = stripReasoningSuffix(model_without_fast);
    // A listed model ends in `-fast` only when it has no slower variant.
    const keep_fast = fast == true or model_fast_base != null;
    try out.appendSlice(allocator, if (reasoning != null and model_reasoning != null) model_reasoning.?.base_id else model_without_fast);
    if (reasoning) |value| {
        const keep_unsuffixed_medium = model_reasoning == null and std.mem.eql(u8, value, "medium");
        if (!keep_unsuffixed_medium) {
            try out.append(allocator, '-');
            try out.appendSlice(allocator, value);
        }
    }
    if (keep_fast and !std.mem.endsWith(u8, out.items, "-fast")) {
        try out.appendSlice(allocator, "-fast");
    }
    return try out.toOwnedSlice(allocator);
}

/// Verde's cursor refs carry effort/fast/thinking suffixes
/// (`claude-opus-4-8-thinking-high-fast`); the ACP catalog keys models by
/// base id with bracketed parameters (`claude-opus-4-8[thinking=true,...]`).
fn cursorBaseModelId(id: []const u8) []const u8 {
    var base = stripFastSuffix(id) orelse id;
    if (stripReasoningSuffix(base)) |suffix| base = suffix.base_id;
    if (std.mem.endsWith(u8, base, "-thinking")) base = base[0 .. base.len - "-thinking".len];
    return base;
}

fn catalogBaseId(model_id: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, model_id, '[') orelse return model_id;
    return model_id[0..open];
}

/// For the id-2 session/load response: the catalog model id to switch a
/// loaded session to so it runs `requested`, or null when the session is
/// already on that base model, the line is not the session response, or the
/// catalog has no such model (the session then keeps its persisted model).
/// Cursor's set_model accepts only exact catalog ids, so the request's
/// effort/fast parameters cannot be carried over; the catalog defaults apply.
fn loadedSessionModelSwitchAlloc(allocator: std.mem.Allocator, line: []const u8, requested: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    if ((acp.responseId(parsed.value) orelse return null) != 2) return null;
    const result = acp.getObjectField(parsed.value, "result") orelse return null;
    const models = acp.getObjectField(result, "models") orelse return null;
    const base = cursorBaseModelId(requested);
    const wanted_name: []const u8 = if (std.mem.eql(u8, base, "auto") or std.mem.eql(u8, base, "default")) "Auto" else base;
    if (acp.getOptionalObjectString(models, "currentModelId")) |current| {
        if (std.mem.eql(u8, catalogBaseId(current), base)) return null;
    }
    const entries = acp.getObjectField(models, "availableModels") orelse return null;
    if (entries != .array) return null;
    for (entries.array.items) |entry| {
        const id = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        const name = acp.getOptionalObjectString(entry, "name") orelse "";
        if (std.mem.eql(u8, catalogBaseId(id), base) or std.mem.eql(u8, name, wanted_name)) {
            if (acp.getOptionalObjectString(models, "currentModelId")) |current| {
                if (std.mem.eql(u8, current, id)) return null;
            }
            return try allocator.dupe(u8, id);
        }
    }
    return null;
}

fn resolveCursorExecutableAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    configured: []const u8,
) ![]u8 {
    const candidates = [_][]const u8{ configured, DEFAULT_EXECUTABLE, FALLBACK_EXECUTABLE };
    var tried: [3][]const u8 = .{ "", "", "" };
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
        const resolved = process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, candidate) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => continue,
            else => return err,
        };
        const is_default_name = std.mem.eql(u8, candidate, DEFAULT_EXECUTABLE) or std.mem.eql(u8, candidate, FALLBACK_EXECUTABLE);
        if (is_default_name and provider_cli_version.isGrokBinaryPath(allocator, resolved)) {
            allocator.free(resolved);
            continue;
        }
        return resolved;
    }
    runtime_log.diagnostic("cursor CLI not found; install Cursor Agent for this platform, ensure `cursor-agent` or `agent` is on PATH, then run `cursor-agent login`.", .{});
    return error.FileNotFound;
}

fn ensureCursorApiKeyEnv(
    allocator: std.mem.Allocator,
    config: Config,
    env_map: *std.process.Environ.Map,
) !void {
    if (config.api_key) |api_key| {
        if (api_key.len > 0) try env_map.put("CURSOR_API_KEY", api_key);
        return;
    }
    if (env_map.get("CURSOR_API_KEY")) |api_key| {
        if (api_key.len > 0) return;
    }

    const api_key = loadCursorApiKeyFromUserEnvFilesAlloc(allocator) catch return;
    defer allocator.free(api_key);
    if (api_key.len > 0) try env_map.put("CURSOR_API_KEY", api_key);
}

fn loadCursorApiKeyFromUserEnvFilesAlloc(allocator: std.mem.Allocator) ![]u8 {
    const home_z = std.c.getenv("HOME") orelse return error.FileNotFound;
    const home = std.mem.sliceTo(home_z, 0);
    const candidates = [_][]const u8{
        ".config/verde/env",
        ".zshenv",
        ".zprofile",
        ".bash_profile",
        ".bashrc",
        ".profile",
    };

    for (candidates) |candidate| {
        const path = try std.fs.path.join(allocator, &.{ home, candidate });
        defer allocator.free(path);
        const api_key = loadCursorApiKeyFromFileAlloc(allocator, path) catch continue;
        if (api_key.len > 0) return api_key;
        allocator.free(api_key);
    }

    return error.FileNotFound;
}

fn loadCursorApiKeyFromFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, allocator, .limited(256 * 1024));
    defer allocator.free(bytes);

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (parseCursorApiKeyLine(line)) |value| {
            return allocator.dupe(u8, value);
        }
    }
    return error.FileNotFound;
}

fn parseCursorApiKeyLine(line: []const u8) ?[]const u8 {
    const export_prefix = "export ";
    var rest = line;
    if (std.mem.startsWith(u8, rest, export_prefix)) rest = std.mem.trim(u8, rest[export_prefix.len..], " \t");
    if (!std.mem.startsWith(u8, rest, "CURSOR_API_KEY")) return null;
    rest = rest["CURSOR_API_KEY".len..];
    rest = std.mem.trim(u8, rest, " \t");
    if (rest.len == 0 or rest[0] != '=') return null;
    rest = std.mem.trim(u8, rest[1..], " \t");
    if (rest.len == 0) return null;

    if ((rest[0] == '"' or rest[0] == '\'') and rest.len >= 2) {
        const quote = rest[0];
        const end = std.mem.indexOfScalarPos(u8, rest, 1, quote) orelse return null;
        return rest[1..end];
    }

    const end = std.mem.indexOfAny(u8, rest, " \t#") orelse rest.len;
    return rest[0..end];
}

test "cursorModelArgAlloc folds params into the CLI model id" {
    const cases = [_]struct { model: []const u8, params: []const u8, expected: []const u8 }{
        // Legacy SDK params fold into suffixes.
        .{ .model = "gpt-5.5", .params =
        \\[{"id":"reasoning","value":"high"},{"id":"fast","value":"true"}]
        , .expected = "gpt-5.5-high-fast" },
        // A flattened Cursor effort suffix is replaced, not stacked.
        .{ .model = "cursor-grok-4.5-high", .params =
        \\[{"id":"effort","value":"low"},{"id":"fast","value":"true"}]
        , .expected = "cursor-grok-4.5-low-fast" },
        // An agent-set effort (send_runner.cursorParamsAlloc) picks the CLI model.
        .{ .model = "grok-4.7-medium", .params =
        \\[{"id":"effort","value":"high"}]
        , .expected = "grok-4.7-high" },
        // Kimi's max suffix is replaced by the selected effort.
        .{ .model = "kimi-k3-max", .params =
        \\[{"id":"effort","value":"high"}]
        , .expected = "kimi-k3-high" },
    };
    for (cases) |case| {
        const arg = try cursorModelArgAlloc(std.testing.allocator, case.model, case.params);
        defer std.testing.allocator.free(arg.?);
        try std.testing.expectEqualStrings(case.expected, arg.?);
    }
}

test "parseModelsTextAlloc reads Cursor CLI model output" {
    const output =
        \\Available models
        \\
        \\composer-2-fast - Composer 2 Fast
        \\composer-2 - Composer 2 (current)
        \\gpt-5.3-codex-low - Codex 5.3 Low
        \\gpt-5.3-codex - Codex 5.3
        \\gpt-5.3-codex-fast - Codex 5.3 Fast
        \\gpt-5.3-codex-high - Codex 5.3 High
        \\composer-2.5 - Composer 2.5
        \\composer-2.5-fast - Composer 2.5 Fast (default)
        \\
    ;
    const models = try parseModelsTextAlloc(std.testing.allocator, output);
    defer provider_types.freeModelInfos(std.testing.allocator, models);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("composer-2.5", models[0].model_id);
    try std.testing.expect(models[0].cursor_fast_supported);
    try std.testing.expectEqualStrings("composer-2", models[1].model_id);
    try std.testing.expect(models[1].cursor_fast_supported);
    try std.testing.expectEqualStrings("gpt-5.3-codex", models[2].model_id);
    try std.testing.expect(models[2].cursor_fast_supported);
    try std.testing.expectEqualStrings("effort", models[2].cursor_reasoning_param_id.?);
    try std.testing.expectEqual(@as(usize, 3), models[2].cursor_reasoning_values.?.len);
    try std.testing.expectEqualStrings("low", models[2].cursor_reasoning_values.?[0]);
    try std.testing.expectEqualStrings("medium", models[2].cursor_reasoning_values.?[1]);
    try std.testing.expectEqualStrings("high", models[2].cursor_reasoning_values.?[2]);
}

test "loaded sessions switch to the catalog model behind a Verde model ref" {
    const allocator = std.testing.allocator;
    const load_line =
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-1","modes":{"currentModeId":"agent","availableModes":[]},
        \\"models":{"currentModelId":"composer-2.5[fast=true]","availableModels":[
        \\{"modelId":"default[]","name":"Auto"},
        \\{"modelId":"grok-4.7[context=256k,reasoning_effort=high,fast=true]","name":"grok-4.7"},
        \\{"modelId":"composer-2.5[fast=true]","name":"composer-2.5"},
        \\{"modelId":"claude-opus-4-8[thinking=true,context=300k,effort=high,fast=false]","name":"claude-opus-4-8"},
        \\{"modelId":"gpt-5.4[context=272k,reasoning=medium,fast=false]","name":"gpt-5.4"}]}}}
    ;
    const to_gpt = (try loadedSessionModelSwitchAlloc(allocator, load_line, "gpt-5.4-low")).?;
    defer allocator.free(to_gpt);
    try std.testing.expectEqualStrings("gpt-5.4[context=272k,reasoning=medium,fast=false]", to_gpt);

    const to_opus = (try loadedSessionModelSwitchAlloc(allocator, load_line, "claude-opus-4-8-thinking-high-fast")).?;
    defer allocator.free(to_opus);
    try std.testing.expectEqualStrings("claude-opus-4-8[thinking=true,context=300k,effort=high,fast=false]", to_opus);

    const to_grok = (try loadedSessionModelSwitchAlloc(allocator, load_line, "grok-4.7-medium")).?;
    defer allocator.free(to_grok);
    try std.testing.expectEqualStrings("grok-4.7[context=256k,reasoning_effort=high,fast=true]", to_grok);

    const to_auto = (try loadedSessionModelSwitchAlloc(allocator, load_line, "auto")).?;
    defer allocator.free(to_auto);
    try std.testing.expectEqualStrings("default[]", to_auto);

    // Already on that base model (parameters cannot be switched): no request.
    try std.testing.expectEqual(@as(?[]u8, null), try loadedSessionModelSwitchAlloc(allocator, load_line, "composer-2.5-fast"));
    // Unknown to the catalog: keep the persisted model.
    try std.testing.expectEqual(@as(?[]u8, null), try loadedSessionModelSwitchAlloc(allocator, load_line, "cursor-grok-4.5-high"));
    // Only the id-2 session response carries the catalog.
    const update_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}
    ;
    try std.testing.expectEqual(@as(?[]u8, null), try loadedSessionModelSwitchAlloc(allocator, update_line, "gpt-5.4-low"));
    const init_line =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    ;
    try std.testing.expectEqual(@as(?[]u8, null), try loadedSessionModelSwitchAlloc(allocator, init_line, "gpt-5.4-low"));
}

test "Grok's agent link is not mistaken for Cursor Agent" {
    try std.testing.expect(provider_cli_version.isGrokAgentPath("/home/u/.grok/bin/agent"));
    try std.testing.expect(provider_cli_version.isGrokAgentPath("C:\\Users\\u\\.grok\\bin\\agent.exe"));
    try std.testing.expect(!provider_cli_version.isGrokAgentPath("/home/u/.local/bin/agent"));
    try std.testing.expect(!provider_cli_version.isGrokAgentPath("/home/u/.grokker/bin/agent"));
}

test "cursor turn fails when its agent is killed mid-reply" {
    try acp.expectAgentExitFailsTurn(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd, .settings_dir = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, .{ .prompt = "hi" });
        }
    });
}

test "cursor permissions only use explicit one-time choices" {
    try acp.expectPermissionChoicesOnceOnly(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8, request: provider_types.SendPromptRequest) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd, .settings_dir = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, request);
        }
    }, "Cursor");
}

test "cursor supervised turns leave the project's CLI config out, full access does not" {
    var storage: [5][]const u8 = undefined;
    const cases = [_]struct { ?[]const u8, Approval, []const u8 }{
        .{ null, .unset, "c acp" },
        .{ null, .ask, "c --disable-project-configs acp" },
        .{ "auto", .ask, "c --disable-project-configs --model auto acp" },
        .{ null, .run_everything, "c --force acp" },
        .{ "auto", .run_everything, "c --force --model auto acp" },
    };
    for (cases) |case| {
        const line = try std.mem.join(std.testing.allocator, " ", buildArgv(&storage, "c", case[0], case[1]));
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings(case[2], line);
    }
}

test "cursor supervised turns need a recent enough build" {
    try std.testing.expect(olderThanSupervised("2026.05.09-0afadcc"));
    try std.testing.expect(!olderThanSupervised("2026.05.15-3f71873"));
    try std.testing.expect(!olderThanSupervised("2026.12.15-0000000"));
    try std.testing.expect(!olderThanSupervised("not a version"));
}

test "cursor supervised turns on an old build ask for an update, full access runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const agent =
        \\#!/bin/sh
        \\case "$*" in
        \\  --version) echo VERSION; exit 0 ;;
        \\  *--disable-project-configs*) read -r line; exit 1 ;;
        \\esac
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"session/new"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s-1"}}\n' "$id" ;;
        \\  *'"session/prompt"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    ;
    // A build that is new enough and still will not start keeps its own error.
    for ([_][]const u8{ "2026.05.09-0afadcc", "2026.12.15-0000000" }, [_]anyerror{ error.CursorTooOldForSupervised, error.CursorAcpFailed }) |version, expected| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const script = try std.mem.replaceOwned(u8, allocator, agent, "VERSION", version);
        defer allocator.free(script);
        const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir, script);
        defer allocator.free(executable);
        const dir = std.fs.path.dirname(executable).?;
        var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .settings_dir = dir });
        defer client.deinit();
        for ([_]?[]const u8{ null, "s-1" }) |thread_id| {
            try std.testing.expectError(expected, client.sendPrompt(allocator, .{ .prompt = "hi", .thread_id = thread_id, .approval_policy = .on_request }));
        }
        const reply = try client.sendPrompt(allocator, .{ .prompt = "hi", .approval_policy = .never });
        allocator.free(reply.thread_id);
        allocator.free(reply.reply_text);
    }
}

test "cursor finds its settings folder in Cursor's order" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try std.testing.expectError(error.AgentSettingsUnknown, settingsRunEverything(allocator, &env_map, null));
    try env_map.put("HOME", "");
    try std.testing.expectError(error.AgentSettingsUnknown, settingsRunEverything(allocator, &env_map, null));
    const steps = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "HOME", "/home/u", "/home/u/.cursor" },
        .{ "XDG_CONFIG_HOME", " ", "/home/u/.cursor" },
        .{ "XDG_CONFIG_HOME", "/home/u/.config", "/home/u/.config/cursor" },
        .{ "CURSOR_CONFIG_DIR", "", "/home/u/.config/cursor" },
        .{ "CURSOR_CONFIG_DIR", "/cfg", "/cfg" },
        .{ "CURSOR_CONFIG_DIR", "cfg", "/project/cfg" },
    };
    for (steps) |step| {
        try env_map.put(step[0], step[1]);
        const dir = (try settingsDirAlloc(allocator, &env_map, "/project")).?;
        defer allocator.free(dir);
        try std.testing.expectEqualStrings(step[2], dir);
    }
}

test "cursor supervised turns need settings that let Cursor ask, full access runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const agent =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\echo "$*" >> args
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"session/new"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s-1"}}\n' "$id" ;;
        \\  *'"session/prompt"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    ;
    const cases = [_]struct { ?[]const u8, bool }{
        .{ null, true },
        .{ "{\"permissions\":{\"allow\":[\"Shell(ls)\"],\"deny\":[]}}", true },
        .{ "{\"approvalMode\":\"allowlist\",\"note\":\"unrestricted\"}", true },
        .{ "{\"approvalMode\":\"auto-review\"}", true },
        .{ "{\"approvalMode\":null}", true },
        .{ "{\"approvalMode\":\"unrestricted\",\"approvalMode\":\"allowlist\"}", true },
        .{ "not json", true },
        .{ "{\"approvalMode\":\"unrestricted\",\"sandbox\":{\"mode\":\"disabled\"}}", false },
        .{ "{\"approvalMode\":\"allowlist\",\"approvalMode\":\"unrestricted\"}", false },
        // JavaScript reads half a surrogate pair, Zig's parser does not.
        .{ "{\"model\":\"\\ud800\",\"approvalMode\":\"unrestricted\"}", false },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir, agent);
        defer allocator.free(executable);
        if (case[0]) |settings| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cli-config.json", .data = settings });
        const dir = std.fs.path.dirname(executable).?;
        var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .settings_dir = dir, .model = null });
        defer client.deinit();
        for ([_]provider_types.SendPromptRequest{
            .{ .prompt = "hi", .approval_policy = .on_request },
            .{ .prompt = "hi", .thread_id = "s-1", .approval_policy = .on_request },
            .{ .prompt = "hi", .approval_policy = .never },
        }) |request| {
            const reply = client.sendPrompt(allocator, request) catch |err| {
                try std.testing.expectEqual(error.CursorRunsEverything, err);
                try std.testing.expect(!case[1] and request.approval_policy == .on_request);
                continue;
            };
            defer allocator.free(reply.thread_id);
            defer allocator.free(reply.reply_text);
            try std.testing.expect(case[1] or request.approval_policy == .never);
        }
        const args = try tmp.dir.readFileAlloc(std.testing.io, "args", allocator, .limited(4096));
        defer allocator.free(args);
        try std.testing.expectEqualStrings(if (case[1])
            \\--disable-project-configs --model composer-2.5 acp
            \\--disable-project-configs --model composer-2.5 acp
            \\--force --model composer-2.5 acp
            \\
        else
            \\--force --model composer-2.5 acp
            \\
        , args);
        if (case[0]) |settings| {
            const after = try tmp.dir.readFileAlloc(std.testing.io, "cli-config.json", allocator, .limited(4096));
            defer allocator.free(after);
            try std.testing.expectEqualStrings(settings, after);
        }
    }
}

test "cursor supervised chats say what is left out" {
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const LEFT_OUT = "This project's `.cursor/cli.json` can approve commands, so Verde leaves it out of this chat.";
    try folders.expectNotice(null, "project", supervisedNotice, .{});
    try folders.put("project/.cursor/cli.json", "{\"permissions\":{\"allow\":[\"Shell(ls)\"],\"deny\":[]}}");
    try folders.expectNotice(LEFT_OUT, "project", supervisedNotice, .{});
    // Another file on the way up to the top of the checkout.
    try folders.put("project/app/.cursor/cli.json", "{\"permissions\":{\"deny\":[\"Shell(rm)\"]}}");
    try folders.expectNotice(LEFT_OUT ++ " Its rules that forbid something don't count here either.", "project/app", supervisedNotice, .{});
    try folders.put("project/.cursor/cli.json", "{\"permissions\":{\"allow\":[\"Read(**)\"]}}");
    try folders.expectNotice(null, "project", supervisedNotice, .{});
    try folders.expectNotice("Verde leaves this project's `.cursor/cli.json` out of this chat, so its rules that forbid something don't count here.", "project/app", supervisedNotice, .{});
    try folders.put("project/.cursor/cli.json", "{");
    try folders.expectNotice("`.cursor/cli.json` can't be read, so Verde treats it as one that can approve, and leaves it out of this chat.", "project", supervisedNotice, .{});
}

test "cursor supervised chats name the person's own rules that allow everything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const file = "home/.cursor/cli-config.json";
    const FILES = "Your Cursor settings allow every file change (`Write(**)` in `~/.cursor/cli-config.json`), so Cursor doesn't ask before it changes files here. It can use that to run commands without asking, too. Remove that entry to be asked again.";
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "{\"approvalMode\":\"allowlist\",\"permissions\":{\"allow\":[\"Shell(ls)\",\"Write(**)\"],\"deny\":[\"Write(~/.ssh/**)\"]}}", FILES },
        .{ "{\"permissions\":{\"allow\":[\"Shell(*)\"]}}", "Your Cursor settings allow every command (`Shell(*)` in `~/.cursor/cli-config.json`), so Cursor doesn't ask before it runs most commands here. Remove that entry to be asked again." },
        .{ "{\"permissions\":{\"allow\":[\"Shell(ls)\",\"Shell(*)\",\"Write( ** )\"]}}", "Your Cursor settings allow every command and every file change (`Shell(*)` in `~/.cursor/cli-config.json`, `Write( ** )` in `~/.cursor/cli-config.json`), so Cursor doesn't ask before it runs most commands or changes files here. Remove those entries to be asked again." },
        // Spellings that do nothing in Cursor, and limited ones.
        .{ "{\"permissions\":{\"allow\":[\"*\",\"Write\",\"Write()\",\"Write(//**)\",\"Edit(**)\",\"write(**)\",\"Shell\",\"Shell(:*)\",\"shell(*)\",\"Write(src/**)\",\"Shell(git *)\"]}}", null },
        .{ "{\"permissions\":{\"allow\":[\"Write(**)\"],\"deny\":[\"Write(*)\"]}}", null },
        .{ "{\"permissions\":{\"allow\":[\"Write(**)\",5]}}", null },
        .{ "{\"approvalMode\":\"odd\",\"permissions\":{\"allow\":[\"Write(**)\"]}}", null },
    };
    for (cases) |case| {
        try folders.put(file, case[0]);
        try folders.expectNotice(case[1], "project", supervisedNotice, .{});
    }
}

test "parseModelsTextAlloc keeps non-fast representative for mixed groups and valid ids for fast-only groups" {
    const allocator = std.testing.allocator;

    // Mixed group: non-fast high variant stays selected over `<base>-fast`.
    const mixed = try parseModelsTextAlloc(allocator,
        \\foo-fast - Foo Fast
        \\foo-low - Foo Low
        \\foo-high - Foo High
        \\
    );
    defer provider_types.freeModelInfos(allocator, mixed);
    try std.testing.expectEqual(@as(usize, 1), mixed.len);
    try std.testing.expect(mixed[0].cursor_fast_supported);
    try std.testing.expectEqualStrings("foo-high", mixed[0].model_id);
    try std.testing.expectEqual(@as(usize, 2), mixed[0].cursor_reasoning_values.?.len);
    try std.testing.expectEqualStrings("low", mixed[0].cursor_reasoning_values.?[0]);
    try std.testing.expectEqualStrings("high", mixed[0].cursor_reasoning_values.?[1]);

    // Fast-only group with `<base>-fast` + `<base>-high-fast` does not panic and builds valid CLI ids.
    const fast_only = try parseModelsTextAlloc(allocator,
        \\bar-fast - Bar Fast
        \\bar-high-fast - Bar High
        \\
    );
    defer provider_types.freeModelInfos(allocator, fast_only);
    try std.testing.expectEqual(@as(usize, 1), fast_only.len);
    try std.testing.expect(fast_only[0].cursor_fast_supported);
    try std.testing.expectEqualStrings("bar-fast", fast_only[0].model_id);
    try std.testing.expectEqual(@as(usize, 2), fast_only[0].cursor_reasoning_values.?.len);
    try std.testing.expectEqualStrings("medium", fast_only[0].cursor_reasoning_values.?[0]);
    try std.testing.expectEqualStrings("high", fast_only[0].cursor_reasoning_values.?[1]);

    const high_arg = try cursorModelArgAlloc(allocator, fast_only[0].model_id, "[{\"id\":\"effort\",\"value\":\"high\"}]");
    defer allocator.free(high_arg.?);
    try std.testing.expectEqualStrings("bar-high-fast", high_arg.?);

    const med_arg = try cursorModelArgAlloc(allocator, fast_only[0].model_id, "[{\"id\":\"effort\",\"value\":\"medium\"}]");
    defer allocator.free(med_arg.?);
    try std.testing.expectEqualStrings("bar-fast", med_arg.?);

    // The composer sends "fast": false whenever Fast is off.
    const slow_arg = try cursorModelArgAlloc(allocator, fast_only[0].model_id, "[{\"id\":\"fast\",\"value\":\"false\"}]");
    defer allocator.free(slow_arg.?);
    try std.testing.expectEqualStrings("bar-fast", slow_arg.?);

    // A level that only exists as a fast variant is not offered next to a normal one.
    const partly_fast = try parseModelsTextAlloc(allocator,
        \\qux-high - Qux High
        \\qux-medium - Qux Medium
        \\qux-low-fast - Qux Low Fast
        \\
    );
    defer provider_types.freeModelInfos(allocator, partly_fast);
    for (partly_fast[0].cursor_reasoning_values.?) |value| try std.testing.expect(!std.mem.eql(u8, value, "low"));

    // Fast-only reasoning variants without `<base>-fast` also build valid ids when switching levels.
    const fast_variants = try parseModelsTextAlloc(allocator,
        \\baz-low-fast - Baz Low
        \\baz-high-fast - Baz High
        \\
    );
    defer provider_types.freeModelInfos(allocator, fast_variants);
    try std.testing.expectEqual(@as(usize, 1), fast_variants.len);
    try std.testing.expectEqualStrings("baz-high-fast", fast_variants[0].model_id);
    const low_arg = try cursorModelArgAlloc(allocator, fast_variants[0].model_id, "[{\"id\":\"effort\",\"value\":\"low\"}]");
    defer allocator.free(low_arg.?);
    try std.testing.expectEqualStrings("baz-low-fast", low_arg.?);
}
