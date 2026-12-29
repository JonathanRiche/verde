//! FX provider harness backed by the fx CLI ACP server (`fx acp`).
//! Generic ACP transport/protocol machinery lives in `acp.zig`; this module
//! owns fx binary discovery, argv construction, fast status/usage/fork CLI
//! probes, handshake-based model discovery, and fx's ACP extensions (0.0.18+):
//! - `configOptions` carry per-model `effort` (reasoning), `fast`, and
//!   `ultrafast` selects, set per session with `session/set_config_option`.
//!   Model discovery reads them from ACP rather than `fx models --json`,
//!   which prints the whole gateway catalog with exit 0 when signed out and
//!   omits Codex/Grok tiers.
//! - `_meta.fx.steering` in initialize: a `session/prompt` with
//!   `_meta.fx.steer` joins the running turn at its next safe boundary.
//! - `clientCapabilities._meta.fx.configOptionUpdates: true` on prompt turns
//!   so `session/new` / `session/resume` answer without blocking on catalog
//!   refreshes.
//! - `--permission-mode <ask|full-access>` and `--add-dir <path>` override
//!   permission policy and extra workspace roots per process without mutating
//!   fx's global `~/.fx/settings.json`.

const std = @import("std");
const builtin = @import("builtin");
const acp = @import("acp.zig");
const action_gate = @import("../daemon/action_gate.zig");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const provider_mcp = @import("mcp.zig");
const process_env = @import("../platform/env.zig");
const provider_types = @import("types.zig");
const runtime_log = @import("../runtime/log.zig");
const supervised_notice = @import("supervised_notice.zig");

const log = std.log.scoped(.fx);

const DEFAULT_EXECUTABLE = "fx";
// The fx installer (`curl -fsSL https://fx.sh/setup.sh | bash`) places the
// binary here, which desktop launch environments often lack on PATH.
const INSTALL_FALLBACK_RELATIVE = ".local/bin/fx";

/// Short-lived CLI/ACP probes must finish before the next readiness or usage
/// poll instead of piling up.
const AUTH_PROBE_DEADLINE_MS: u64 = 10_000;
const CLI_PROBE_DEADLINE_MS: u64 = 10_000;
const MAX_CLI_JSON_BYTES: usize = 2 * 1024 * 1024;

/// Request ids outside the shared 1/2/3 sequence (initialize, session setup,
/// prompt), so fx-only replies never reach the shared turn handler.
const SET_EFFORT_REQUEST_ID: i64 = 10;
const SET_FAST_REQUEST_ID: i64 = 11;
const SET_ULTRAFAST_REQUEST_ID: i64 = 12;
const SESSION_CLOSE_REQUEST_ID: i64 = 15;
/// Model discovery switches its throwaway session through each catalog model.
const MODEL_PROBE_REQUEST_ID_BASE: i64 = 100;
const MAX_PROBED_MODELS: usize = 512;
/// Steering prompts count up from here; fx answers each when its turn ends.
const STEER_REQUEST_ID_BASE: i64 = 1_000_000;

const ACP_HARNESS: acp.Harness = .{
    .diagnostics_category = .fx_acp,
    .assistant_author = "FX",
    .permission_default_title = "FX permission request",
    // fx < 0.0.17 prefixes its first chunk with skill-loader diagnostics;
    // fx 0.0.18+ uses ACP v1 `notice` updates instead.
    .diagnostic_chunk_prefix = "skill discovery warning:",
    .diagnostic_event_title = "FX warning",
    .stream_thought_text = true,
};

/// Guards `active_sessions`. Its own single child slot is unused so concurrent
/// FX chats each retain independent Stop and steering targets.
var active_process_state: acp.ActiveProcessState = .{};

const MAX_ACTIVE_SESSIONS: usize = 32;
const MAX_SESSION_ID_BYTES: usize = 128;

/// How long a stopped turn may take to finish after `session/cancel` before
/// its process tree is terminated politely and then force-killed.
const CANCEL_ACK_GRACE_MS: u64 = 8_000;
const CANCEL_FORCE_GRACE_MS: u64 = 3_000;
var cancel_ack_grace_ms: u64 = CANCEL_ACK_GRACE_MS;
var cancel_force_grace_ms: u64 = CANCEL_FORCE_GRACE_MS;
var next_session_generation: u64 = 1;

/// Steering bookkeeping for one running `fx acp` turn.
const SteerState = struct {
    supported: bool = false,
    next_id: i64 = STEER_REQUEST_ID_BASE,
    /// Steering prompts written but not yet answered. fx answers each when
    /// the turn that absorbed it ends, or runs it as the next turn when it
    /// arrived after the turn stopped taking input, so the reader stays
    /// attached until all of them settle.
    pending: u32 = 0,
};

const ActiveSession = struct {
    child: *platform_process.OwnedChild,
    stdin: ?std.Io.File = null,
    session_id_buffer: [MAX_SESSION_ID_BYTES]u8 = undefined,
    session_id_len: usize = 0,
    steer: SteerState = .{},
    generation: u64 = 0,
    cancel_watchdog_armed: bool = false,

    fn sessionId(self: *const ActiveSession) []const u8 {
        return self.session_id_buffer[0..self.session_id_len];
    }
};

var active_sessions: [MAX_ACTIVE_SESSIONS]?ActiveSession = @splat(null);

fn sessionForIdLocked(session_id: []const u8) ?*ActiveSession {
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (std.mem.eql(u8, session.sessionId(), session_id)) return session;
        }
    }
    return null;
}

fn sessionForChildLocked(child: *platform_process.OwnedChild) ?*ActiveSession {
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (session.child == child) return session;
        }
    }
    return null;
}

fn sessionForGenerationLocked(generation: u64) ?*ActiveSession {
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (session.generation == generation) return session;
        }
    }
    return null;
}

fn registerSession(
    child: *platform_process.OwnedChild,
    stdin: ?std.Io.File,
    session_id: []const u8,
    steering_supported: bool,
) bool {
    if (session_id.len == 0 or session_id.len > MAX_SESSION_ID_BYTES) return false;
    active_process_state.lock();
    defer active_process_state.unlock();
    clearRegistrationLocked(child);
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (std.mem.eql(u8, session.sessionId(), session_id)) slot.* = null;
        }
    }
    for (&active_sessions) |*slot| {
        if (slot.* != null) continue;
        var entry: ActiveSession = .{
            .child = child,
            .stdin = stdin,
            .steer = .{ .supported = steering_supported },
        };
        @memcpy(entry.session_id_buffer[0..session_id.len], session_id);
        entry.session_id_len = session_id.len;
        entry.generation = next_session_generation;
        next_session_generation += 1;
        slot.* = entry;
        return true;
    }
    return false;
}

fn clearRegistration(child: *platform_process.OwnedChild) void {
    active_process_state.lock();
    defer active_process_state.unlock();
    clearRegistrationLocked(child);
}

fn clearRegistrationLocked(child: *platform_process.OwnedChild) void {
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (session.child == child) slot.* = null;
        }
    }
}

fn interruptSession(session_id: []const u8) !void {
    active_process_state.lock();
    defer active_process_state.unlock();

    const session = sessionForIdLocked(session_id) orelse return;
    const child = session.child;
    const stdin = session.stdin orelse {
        child.terminateTree();
        return;
    };
    const line = try acp.makeCancelNotificationAlloc(std.heap.page_allocator, session.sessionId());
    defer std.heap.page_allocator.free(line);
    acp.writeJsonLineToFile(std.heap.page_allocator, stdin, line) catch {
        child.terminateTree();
        return;
    };
    if (session.cancel_watchdog_armed) return;
    session.cancel_watchdog_armed = true;
    const thread = std.Thread.spawn(.{}, cancelAckWatchdog, .{session.generation}) catch {
        child.terminateTree();
        return;
    };
    thread.detach();
}

fn cancelAckWatchdog(generation: u64) void {
    platform_runtime.sleepMillis(cancel_ack_grace_ms);
    {
        active_process_state.lock();
        defer active_process_state.unlock();
        const session = sessionForGenerationLocked(generation) orelse return;
        log.warn("fx turn did not stop within {d} ms of cancel; terminating its process tree", .{cancel_ack_grace_ms});
        session.child.terminateTree();
    }
    platform_runtime.sleepMillis(cancel_force_grace_ms);
    active_process_state.lock();
    defer active_process_state.unlock();
    const session = sessionForGenerationLocked(generation) orelse return;
    log.warn("fx turn ignored terminate; force-killing its process tree", .{});
    session.child.forceTerminateTree();
}

/// fx natively handles `/compact` over ACP (`available_commands_update`);
/// seeding it here ensures the picker shows it even before the first turn.
const FX_SLASH_COMMANDS = [_]provider_types.ProviderSlashCommand{
    .{
        .id = .compact,
        .name = "/compact",
        .summary = "Summarize FX conversation context into a fresh window.",
        .usage = "/compact",
        .requires_thread = true,
    },
};

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return FX_SLASH_COMMANDS[0..];
}

pub const UsagePayloads = struct {
    usage_json: ?[]u8 = null,
    credits_json: ?[]u8 = null,
};

const SpawnOptions = struct {
    model: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    additional_directories: []const []const u8 = &.{},
};

pub const Config = struct {
    executable: []const u8 = DEFAULT_EXECUTABLE,
    cwd: ?[]const u8 = null,
    // fx persists its own model selection per session; null defers to it.
    model: ?[]const u8 = null,
    /// Replaces the user's home folder, and fx's own with it.
    home: ?[]const u8 = null,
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

    /// Runs an FX ACP slash command (currently `/compact` plus any live
    /// command fx advertises). fx triggers manual ACP compaction only on a
    /// bare `"/compact"` text prompt.
    pub fn runSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        const command_name = acp.slashCommandRoot(request.raw_text) orelse return error.UnsupportedOperation;
        const is_compact = request.command == .compact or std.mem.eql(u8, command_name, "/compact");
        if (is_compact and request.thread_id == null) return error.UnsupportedOperation;
        const prompt = if (is_compact) "/compact" else std.mem.trim(u8, request.raw_text, " \t\r\n");
        return acp.runSlashPrompt(self, allocator, request, "FX", prompt, if (is_compact) "Context compacted." else "Done.");
    }

    /// Prefers the fast turn-free `fx status --json` probe and falls back to
    /// an ACP `initialize` handshake for older fx binaries.
    pub fn authState(self: *Client) !provider_types.AuthState {
        const status_state = self.probeStatusAuthState() catch |err| switch (err) {
            error.FileNotFound => return .unknown,
            else => null,
        };
        if (status_state) |state| return state;
        return self.authStateAcp();
    }

    /// Reads `fx usage --json` and `fx credits --json` without running a model
    /// turn. Returned slices live in `arena`.
    pub fn readUsagePayloadsAlloc(self: *Client, arena: std.mem.Allocator) !UsagePayloads {
        const usage_json = self.runCliJsonAlloc(arena, &.{ "usage", "--json" }) catch |err| switch (err) {
            error.FileNotFound => return err,
            else => null,
        };
        const credits_json = self.runCliJsonAlloc(arena, &.{ "credits", "--json" }) catch |err| switch (err) {
            error.FileNotFound => return err,
            else => null,
        };
        return .{
            .usage_json = usage_json,
            .credits_json = credits_json,
        };
    }

    /// Forks a saved or live FX session into a new session ID (`fx session fork --id <id> --json`).
    pub fn forkSessionAlloc(self: *Client, allocator: std.mem.Allocator, thread_id: []const u8) ![]u8 {
        const json = try self.runCliJsonAlloc(allocator, &.{ "session", "fork", "--id", thread_id, "--json" });
        defer allocator.free(json);
        return parseSessionForkIdAlloc(allocator, json) orelse error.FxAcpFailed;
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        return self.listThreadsAcp(allocator) catch |err| return mapAcpError(err);
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        return self.listModelsAcp(allocator) catch |err| return mapAcpError(err);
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
        try interruptSession(request.thread_id);
    }

    /// Writes a `_meta.fx.steer` prompt into the running turn. fx defers its
    /// reply until that turn ends, so delivery is confirmed by the write
    /// alone. `SteerNotDelivered` (no steerable turn, images) lets callers
    /// queue the message as the next turn instead.
    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        // fx steering takes text blocks only; images wait for the next turn.
        if (request.images.len > 0) return error.SteerNotDelivered;
        if (std.mem.trim(u8, request.prompt, &std.ascii.whitespace).len == 0) return error.SteerNotDelivered;

        active_process_state.lock();
        defer active_process_state.unlock();
        const session = sessionForIdLocked(request.thread_id) orelse return error.SteerNotDelivered;
        const stdin = session.stdin orelse return error.SteerNotDelivered;
        if (!session.steer.supported) return error.SteerNotDelivered;

        const line = try makeSteerPromptRequestAlloc(std.heap.page_allocator, session.steer.next_id, session.sessionId(), request.prompt);
        defer std.heap.page_allocator.free(line);
        try acp.writeJsonLineToFile(std.heap.page_allocator, stdin, line);
        session.steer.next_id += 1;
        session.steer.pending += 1;
    }

    fn probeStatusAuthState(self: *Client) !?provider_types.AuthState {
        const json = try self.runCliJsonAlloc(self.allocator, &.{ "status", "--json" });
        defer self.allocator.free(json);
        return parseStatusAuthState(self.allocator, json);
    }

    fn authStateAcp(self: *Client) !provider_types.AuthState {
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

    fn runCliJsonAlloc(self: *Client, allocator: std.mem.Allocator, sub_args: []const []const u8) ![]u8 {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        defer env_map.deinit();
        const executable = try resolveFxExecutableAlloc(allocator, &env_map, self.config.executable);
        defer allocator.free(executable);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, executable);
        try argv.appendSlice(allocator, sub_args);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .cwd = if (self.config.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = &env_map,
        });
        defer child.kill(threaded.io());

        var deadline: acp.ProcessDeadline = .{ .child = &child, .deadline_ms = CLI_PROBE_DEADLINE_MS };
        try deadline.start();
        defer deadline.finish();

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var read_buffer: [8 * 1024]u8 = undefined;
        var reader = child.child.stdout.?.reader(threaded.io(), &read_buffer);
        while (true) {
            const raw_line = try acp.takeLineAlloc(allocator, &reader) orelse break;
            defer allocator.free(raw_line);
            if (out.written().len + raw_line.len + 1 > MAX_CLI_JSON_BYTES) break;
            try out.writer.writeAll(raw_line);
            try out.writer.writeByte('\n');
        }
        deadline.finish();
        if (deadline.expired.load(.acquire)) return error.Timeout;
        const trimmed = std.mem.trim(u8, out.written(), " \t\r\n");
        if (trimmed.len == 0) {
            out.deinit();
            return error.AcpFailed;
        }
        const copy = try allocator.dupe(u8, trimmed);
        out.deinit();
        return copy;
    }

    fn listThreadsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        var proc = try self.spawnAcp(allocator, .{});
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

    // fx publishes its model catalog only in the `configOptions` of a
    // session response, and each model's reasoning tiers and Fast/Ultrafast
    // lanes only once that model is selected. A fresh session is free to
    // probe: fx does not save a session until its first prompt, so switching
    // the throwaway session through every model touches no saved session or
    // setting. Omit `configOptionUpdates` here so `session/new` waits for the
    // full catalog.
    fn listModelsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var capabilities: acp.Capabilities = .{};
        var models: []provider_types.ModelInfo = &.{};
        errdefer provider_types.freeModelInfos(allocator, models);
        var probed_session_id: ?[]u8 = null;
        defer if (probed_session_id) |sid| allocator.free(sid);
        var probe_count: usize = 0;
        var probed: usize = 0;

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            const id = acp.responseId(parsed.value) orelse continue;
            if (id == 1) {
                try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
                capabilities = acp.parseCapabilities(parsed.value);
                try proc.writeLine(try acp.makeSessionNewRequestAlloc(allocator, 2, cwd, null));
                continue;
            }
            if (id == 2) {
                try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
                models = try parseModelConfigOptionsAlloc(allocator, parsed.value);
                const session_id = acp.parseSessionId(parsed.value) orelse break;
                probed_session_id = try allocator.dupe(u8, session_id);
                probe_count = @min(models.len, MAX_PROBED_MODELS);
                for (models[0..probe_count], 0..) |model, index| {
                    const probe_id = MODEL_PROBE_REQUEST_ID_BASE + @as(i64, @intCast(index));
                    try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, probe_id, session_id, "model", model.model_id));
                }
                if (probe_count == 0) break;
                continue;
            }
            if (id < MODEL_PROBE_REQUEST_ID_BASE) continue;
            const index: usize = @intCast(id - MODEL_PROBE_REQUEST_ID_BASE);
            if (index >= probe_count) continue;
            // A model fx refuses to select (missing provider login) keeps the
            // defaults: no reasoning tiers, no Fast toggle.
            if (acp.getObjectField(parsed.value, "error") == null) {
                try applySessionOptions(allocator, &models[index], parseSessionOptions(parsed.value));
            }
            probed += 1;
            if (probed == probe_count) break;
        }
        if (capabilities.close_session) {
            if (probed_session_id) |session_id| closeSessionBestEffort(allocator, &proc, session_id);
        }
        proc.closeStdin() catch {};
        proc.stop();
        if (models.len == 0) return error.AcpFailed;
        return models;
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
        var mcp_connection = if (provider_mcp.isInstalled(allocator, .fx))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "fx",
        } else null;

        var state: acp.ReadThreadState = .{};
        errdefer state.deinit(allocator);
        var close_supported = false;

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var sent_load = false;
        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (!close_supported and std.mem.indexOf(u8, line, "\"close\"") != null) {
                var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch null;
                if (parsed) |*owned| {
                    defer owned.deinit();
                    if (acp.responseId(owned.value) == @as(?i64, 1)) {
                        close_supported = acp.parseCapabilities(owned.value).close_session;
                    }
                }
            }
            if (try acp.handleReadThreadLine(allocator, ACP_HARNESS, line, thread_id, &state)) break;
            if (!sent_load and state.saw_initialize) {
                sent_load = true;
                try proc.writeLine(try acp.makeSessionLoadRequestWithHttpMcpAlloc(allocator, 2, thread_id, cwd, mcp_http));
            }
        }

        if (close_supported) closeSessionBestEffort(allocator, &proc, thread_id);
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
        // `fx acp --model <id>` overrides the session's stored model for this
        // process; effort and Fast/Ultrafast are session config options
        // applied once the session is ready. "default" is Verde's sentinel for
        // deferring to fx's own persisted model selection.
        const requested_model = request.model orelse self.config.model;
        const model_arg = if (requested_model) |model|
            (if (std.mem.eql(u8, model, "default")) null else model)
        else
            null;

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);

        var proc = try self.spawnAcp(allocator, .{
            .model = model_arg,
            .permission_mode = permissionModeArg(request.approval_policy),
            .cwd = cwd,
            .additional_directories = request.workspace_roots,
        });
        defer proc.deinit();
        defer clearRegistration(&proc.process);

        var mcp_connection = if (provider_mcp.isInstalled(allocator, .fx))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "fx",
            .chat_key = provider_mcp.turnChatKey(),
        } else null;

        var state: acp.SendPromptState = .{};
        errdefer state.deinit(allocator);
        var session_options: SessionOptions = .{};
        var awaiting_steers = false;

        try proc.writeLine(try acp.makeInitializeRequestWithMetaAlloc(allocator, 1, writeClientCapsMeta));

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            switch (try interceptFxResponse(allocator, line, request, &session_options, &proc.process, awaiting_steers)) {
                .forward => {},
                .consumed => continue,
                .turn_finished => break,
            }
            const action = try acp.handleSendPromptLine(allocator, ACP_HARNESS, line, request, &state, proc.process.child.stdin);
            switch (action) {
                .continue_reading => {},
                .initialized => try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 2, state.capabilities, .{
                    .cwd = cwd,
                    .additional_directories = request.workspace_roots,
                    .system_prompt = request.system_prompt_append,
                    .session_id = request.thread_id,
                    .mcp_http = mcp_http,
                    .meta = writeSessionMeta,
                })),
                .session_ready => {
                    if (state.session_id) |session_id| {
                        if (!registerSession(&proc.process, proc.process.child.stdin, session_id, session_options.steering)) {
                            log.warn("fx turn is not interruptible: session registry full or id too long", .{});
                        }
                        if (request.on_thread_id) |on_thread_id| on_thread_id(request.stream_context, session_id);
                        if (request.on_turn_id) |on_turn_id| on_turn_id(request.stream_context, session_id);
                        // fx handles requests in order, so these settle
                        // before the prompt starts.
                        try writeTurnSettings(allocator, &proc, session_id, request, session_options);
                        supervised_notice.lookAndSend(allocator, proc.threaded.io(), request, supervisedNotice, .{ &proc.env_map, cwd });
                        try proc.writeLine(try acp.makePromptRequestWithCapabilitiesAlloc(allocator, 3, session_id, request, state.capabilities));
                        state.prompt_submitted = true;
                    }
                },
                .prompt_done => {
                    if (finishTurnUnlessSteering(&proc.process)) break;
                    // fx answers absorbed steers just after the prompt reply,
                    // and runs one that missed this turn's input as the next
                    // turn; keep streaming into this reply until all settle.
                    awaiting_steers = true;
                },
            }
            if (request.on_should_stop) |should_stop| {
                if (should_stop(request.stream_context)) {
                    if (state.session_id) |session_id| {
                        try proc.writeLine(try acp.makeCancelNotificationAlloc(allocator, session_id));
                    }
                    return error.CodexTurnInterrupted;
                }
            }
        } else return acp.agentExitError(&state);

        clearRegistration(&proc.process);
        if (state.capabilities.close_session) {
            if (state.session_id) |session_id| closeSessionBestEffort(allocator, &proc, session_id);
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
        if (self.config.home) |home| {
            try env_map.put("HOME", home);
            _ = env_map.swapRemove("FX_HOME");
        }
        const executable = try resolveFxExecutableAlloc(allocator, &env_map, self.config.executable);
        errdefer allocator.free(executable);

        var argv = try buildAcpArgvAlloc(allocator, executable, options);
        defer argv.deinit(allocator);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .cwd = if (options.cwd orelse self.config.cwd) |path| .{ .path = path } else .inherit,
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
            .active_state = null,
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

fn buildAcpArgvAlloc(
    allocator: std.mem.Allocator,
    executable: []const u8,
    options: SpawnOptions,
) !std.ArrayList([]const u8) {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    try argv.append(allocator, executable);
    // Launch-wide flags (`--add-dir`) precede the `acp` subcommand in fx.
    for (options.additional_directories, 0..) |dir, index| {
        if (dir.len == 0) continue;
        if (options.cwd) |cwd| if (std.mem.eql(u8, dir, cwd)) continue;
        var duplicate = false;
        for (options.additional_directories[0..index]) |prev| {
            if (std.mem.eql(u8, prev, dir)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        try argv.append(allocator, "--add-dir");
        try argv.append(allocator, dir);
    }
    try argv.append(allocator, "acp");
    if (options.model) |model| {
        try argv.append(allocator, "--model");
        try argv.append(allocator, model);
    }
    if (options.permission_mode) |mode| {
        try argv.append(allocator, "--permission-mode");
        try argv.append(allocator, mode);
    }
    return argv;
}

/// Maps Verde's approval policy onto fx's process-scoped `--permission-mode`
/// flag (never persists into `~/.fx/settings.json`).
fn permissionModeArg(policy: ?provider_types.ApprovalPolicy) ?[]const u8 {
    return switch (policy orelse return null) {
        .never => "full-access",
        .on_request => "ask",
    };
}

/// The person's rules in fx's settings count whatever `--permission-mode` says,
/// and nothing fx takes at its start changes that. So the chat names those that
/// allow every command, every file change or Verde's tools. fx takes no rules
/// from a project's files. Tried with 0.0.20.
fn supervisedNotice(look: *supervised_notice.Look, env: *const std.process.Environ.Map, cwd: []const u8) error{OutOfMemory}!?[]const u8 {
    const home = supervised_notice.homeFolder(env) orelse return null;
    const own_folder = env.get("FX_HOME") orelse "";
    const folder = if (own_folder.len > 0) own_folder else try look.path(&.{ home, ".fx" });
    const file = try look.path(&.{ folder, "settings.json" });
    // fx doesn't start with settings it can't read.
    const settings = switch (try look.readJson(file)) {
        .found => |settings| settings,
        .absent, .unreadable => return null,
    };
    var rules: supervised_notice.WideRules = .{ .look = look, .agent = "fx", .home = home };
    const general = supervised_notice.field(settings, "permission");
    const every_kind: Kind = .{ .commands = true, .files = true, .tools = .full };
    const workspaces = supervised_notice.field(settings, "workspaces") orelse .null;
    const real_cwd = try look.realPath(cwd);
    const workspace = supervised_notice.field(workspaces, real_cwd) orelse .null;
    if (supervised_notice.field(workspace, "permission")) |permission| {
        // It replaces the general rules, which count again without it.
        const place = try look.arena.print("\"workspaces\": {{{f}: {{", .{std.json.fmt(real_cwd, .{})});
        const allowed = try addWideRules(&rules, permission, place, "}}", file, every_kind);
        if (general) |permission_| _ = try addWideRules(&rules, permission_, "", "", file, allowed);
    } else if (general) |permission| {
        _ = try addWideRules(&rules, permission, "", "", file, every_kind);
    }
    try addHooks(look, settings, workspace, folder, real_cwd);
    return supervised_notice.joinAlloc(look.arena, &.{ try rules.text(), try look.text() });
}

/// A hook can answer in the person's place too. fx runs hooks only if the person
/// switched them on, and only those of files the person trusted as they are.
fn addHooks(look: *supervised_notice.Look, settings: std.json.Value, workspace: std.json.Value, folder: []const u8, cwd: []const u8) error{OutOfMemory}!void {
    const on = for ([_]std.json.Value{ workspace, settings }) |place| {
        const experimental = supervised_notice.field(place, "experimental") orelse continue;
        break supervised_notice.field(experimental, "hooks") orelse continue;
    } else return;
    if (on != .bool or !on.bool) return;
    const in_project = ".fx/hooks.json";
    const own_file = try look.path(&.{ folder, "hooks.json" });
    const project_file = try look.path(&.{ cwd, in_project });
    if (try hooksAnswer(look, folder, own_file)) try look.add(&look.own, "Your own fx hooks can approve commands, and Verde can't turn that off.");
    if (!std.mem.eql(u8, try look.realPath(own_file), try look.realPath(project_file)) and try hooksAnswer(look, folder, project_file)) try look.add(&look.project, in_project);
}

fn hooksAnswer(look: *supervised_notice.Look, folder: []const u8, file: []const u8) error{OutOfMemory}!bool {
    const hooks = switch (try look.readJson(file)) {
        .found => |content| supervised_notice.field(content, "hooks") orelse return false,
        .absent, .unreadable => return false,
    };
    for ([_][]const u8{ "PreToolUse", "PermissionRequest" }) |event| {
        if (supervised_notice.anyCommandHook(supervised_notice.field(hooks, event) orelse continue)) break;
    } else return false;
    const trust = switch (try look.readJson(try look.path(&.{ folder, "hooks-trust.json" }))) {
        .found => |trust| trust,
        .absent => return false,
        .unreadable => return true,
    };
    const approved = supervised_notice.field(trust, "approved") orelse return false;
    if (approved != .array) return false;
    const real = try look.realPath(file);
    for (approved.array.items) |entry| {
        const path = supervised_notice.stringField(entry, "path") orelse continue;
        if (std.mem.eql(u8, path, file) or std.mem.eql(u8, path, real)) return true;
    }
    return false;
}

const Kind = supervised_notice.WideRules.Kind;

/// Made-up uses of fx's tools. Only a rule without a limit fits the first four.
const RULE_PROBES = probes: {
    const Probe = struct { kind: Kind, names: []const []const u8, target: []const u8 };
    var probes: []const Probe = &.{
        .{ .kind = .{ .commands = true }, .names = &.{"bash"}, .target = "qzj" },
        .{ .kind = .{ .commands = true }, .names = &.{"bash"}, .target = "qzj kvw" },
        .{ .kind = .{ .files = true }, .names = &.{ "edit", "write_file" }, .target = "qzj" },
        .{ .kind = .{ .files = true }, .names = &.{ "edit", "edit_file" }, .target = "qzj" },
    };
    for (action_gate.ASKED_TOOLS, 0..) |tool, index| {
        var tools: supervised_notice.WideRules.ToolSet = .empty;
        tools.set(index);
        const name = "mcp_verde_" ++ tool;
        probes = probes ++ .{Probe{ .kind = .{ .tools = tools }, .names = &.{name}, .target = name }};
    }
    break :probes probes;
};

/// Adds the rules in `permission` that decide about a kind of `wanted`, and
/// returns the kinds they allow. The last rule that fits decides, so an allowing
/// one before a rule that asks or forbids has no effect.
fn addWideRules(rules: *supervised_notice.WideRules, permission: std.json.Value, before: []const u8, after: []const u8, file: []const u8, wanted: Kind) error{OutOfMemory}!Kind {
    const arena = rules.look.arena;
    const Rule = struct { tool: []const u8, target: []const u8, allows: bool, text: []const u8, kind: Kind = .{} };
    var all: std.ArrayList(Rule) = .empty;
    switch (permission) {
        .string => |action| try all.append(arena, .{ .tool = "*", .target = "*", .allows = isAllow(action), .text = try arena.print("\"permission\": {f}", .{std.json.fmt(action, .{})}) }),
        .object => |tools| for (tools.keys(), tools.values()) |tool, value| switch (value) {
            .string => |action| try all.append(arena, .{ .tool = tool, .target = "*", .allows = isAllow(action), .text = try arena.print("{f}: {f}", .{ std.json.fmt(tool, .{}), std.json.fmt(action, .{}) }) }),
            .object => |targets| for (targets.keys(), targets.values()) |target, action| if (action == .string) try all.append(arena, .{
                .tool = tool,
                .target = target,
                .allows = isAllow(action.string),
                .text = try arena.print("{f}: {{{f}: {f}}}", .{ std.json.fmt(tool, .{}), std.json.fmt(target, .{}), std.json.fmt(action.string, .{}) }),
            }),
            else => {},
        },
        else => {},
    }
    for (RULE_PROBES) |probe| {
        var index = all.items.len;
        while (index > 0) {
            index -= 1;
            const rule = &all.items[index];
            if (!supervised_notice.matches(rule.target, probe.target, .same_case)) continue;
            const tool = std.mem.trim(u8, rule.tool, &std.ascii.whitespace);
            for (probe.names) |name| {
                if (supervised_notice.matches(tool, name, .same_case)) break;
            } else continue;
            if (!rule.allows) break;
            rule.kind = rule.kind.with(probe.kind);
        }
    }
    var allowed: Kind = .{};
    for (all.items) |rule| {
        const kind = rule.kind.both(wanted);
        if (kind.isNone()) continue;
        allowed = allowed.with(kind);
        const text = if (before.len > 0 and permission == .object)
            try arena.print("{s}\"permission\": {{{s}}}{s}", .{ before, rule.text, after })
        else
            try std.mem.concat(arena, u8, &.{ before, rule.text, after });
        try rules.allow(kind, text, "fx", file);
    }
    return allowed;
}

fn isAllow(action: []const u8) bool {
    return std.ascii.eqlIgnoreCase(action, "allow");
}

/// Releases an open fx session cleanly so rapid follow-up turns do not race
/// with fx's session lock (`Session is busy`).
fn closeSessionBestEffort(allocator: std.mem.Allocator, proc: *acp.Process, session_id: []const u8) void {
    const line = acp.makeSessionCloseRequestAlloc(allocator, SESSION_CLOSE_REQUEST_ID, session_id) catch return;
    proc.writeLine(line) catch {};
}

// fx v0.0.18+: advertising `configOptionUpdates` lets `session/new` and
// `session/resume` answer without blocking on a network catalog refresh.
fn writeClientCapsMeta(stringify: *std.json.Stringify) std.json.Stringify.Error!void {
    try stringify.write(.{ .fx = .{ .configOptionUpdates = true } });
}

// fx v0.0.13+ ignores the user's own `~/.fx/mcp.json` servers over ACP unless
// the client opts in; Verde passes its own server separately, so opt in to
// keep the user's servers available in GUI threads too.
fn writeSessionMeta(stringify: *std.json.Stringify) std.json.Stringify.Error!void {
    try stringify.write(.{ .fx = .{ .profileMcpServers = true } });
}

/// The fx `configOptions` that shape a turn, read from a session response
/// or a `session/set_config_option` reply (both carry the full list).
const SessionOptions = struct {
    /// `_meta.fx.steering` from initialize, not a config option.
    steering: bool = false,
    /// Verde-named tiers the active model offers; fx's `auto` (model default)
    /// and `ultra` have no Verde equivalent and are skipped.
    efforts: std.EnumSet(provider_types.ReasoningEffort) = .empty,
    /// True when fx's effort selector offers `"auto"` so Verde's Default
    /// setting can reset a previously chosen effort back to model default.
    has_auto_effort: bool = false,
    current_effort: ?provider_types.ReasoningEffort = null,
    fast_available: bool = false,
    fast_on: bool = false,
    ultrafast_available: bool = false,
    ultrafast_on: bool = false,
};

fn parseFxEffort(tier: []const u8) ?provider_types.ReasoningEffort {
    const effort = std.meta.stringToEnum(provider_types.ReasoningEffort, tier) orelse return null;
    return switch (effort) {
        .low, .medium, .high, .xhigh, .max => effort,
        .minimal, .ultra, .persistent => null,
    };
}

fn parseSessionOptions(value: std.json.Value) SessionOptions {
    var options: SessionOptions = .{};
    const result = acp.getObjectField(value, "result") orelse return options;
    const config_options = acp.getObjectField(result, "configOptions") orelse return options;
    if (config_options != .array) return options;
    for (config_options.array.items) |option| {
        if (option != .object) continue;
        const option_id = acp.getOptionalObjectString(option, "id") orelse continue;
        const current = acp.getOptionalObjectString(option, "currentValue");
        if (std.mem.eql(u8, option_id, "effort")) {
            const entries = acp.getObjectField(option, "options") orelse continue;
            if (entries != .array) continue;
            for (entries.array.items) |entry| {
                const tier = acp.getOptionalObjectString(entry, "value") orelse continue;
                if (std.mem.eql(u8, tier, "auto")) {
                    options.has_auto_effort = true;
                } else if (parseFxEffort(tier)) |effort| {
                    options.efforts.insert(effort);
                }
            }
            if (current) |tier| options.current_effort = parseFxEffort(tier);
        } else if (std.mem.eql(u8, option_id, "fast")) {
            options.fast_available = true;
            options.fast_on = if (current) |flag| std.mem.eql(u8, flag, "true") else false;
        } else if (std.mem.eql(u8, option_id, "ultrafast")) {
            options.ultrafast_available = true;
            options.ultrafast_on = if (current) |flag| std.mem.eql(u8, flag, "true") else false;
        }
    }
    return options;
}

/// Records a probed model's tiers in the shared per-model effort field and
/// its Fast/Ultrafast lane in the shared fast flag.
fn applySessionOptions(allocator: std.mem.Allocator, model: *provider_types.ModelInfo, options: SessionOptions) !void {
    model.cursor_fast_supported = options.fast_available or options.ultrafast_available;
    model.reasoning_supported = options.efforts.count() > 0;
    if (!model.reasoning_supported) return;
    var values: std.ArrayList([:0]const u8) = .empty;
    errdefer {
        for (values.items) |value| allocator.free(value);
        values.deinit(allocator);
    }
    var iterator = options.efforts.iterator();
    while (iterator.next()) |effort| try values.append(allocator, try allocator.dupeSentinel(u8, @tagName(effort), 0));
    model.grok_effort_values = try values.toOwnedSlice(allocator);
}

/// Applies Verde's effort and Fast choices to the session before the prompt.
/// fx keeps both per session, so Fast is written whenever it differs (Verde's
/// toggle is authoritative) and switching effort back to Default resets fx to
/// `auto` when the session previously persisted a named tier. Tiers the model
/// does not offer are skipped rather than failing the turn.
fn writeTurnSettings(
    allocator: std.mem.Allocator,
    proc: *acp.Process,
    session_id: []const u8,
    request: provider_types.SendPromptRequest,
    options: SessionOptions,
) !void {
    if (request.reasoning_effort) |effort| {
        const already_set = if (options.current_effort) |current| current == effort else false;
        if (options.efforts.contains(effort) and !already_set) {
            try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_EFFORT_REQUEST_ID, session_id, "effort", @tagName(effort)));
        }
    } else if (options.has_auto_effort and options.current_effort != null) {
        try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_EFFORT_REQUEST_ID, session_id, "effort", "auto"));
    }

    const want_fast = if (request.service_tier) |tier| tier == .fast else false;
    if (options.fast_available) {
        if (want_fast != options.fast_on) {
            try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_FAST_REQUEST_ID, session_id, "fast", if (want_fast) "true" else "false"));
        }
    } else if (options.ultrafast_available) {
        if (want_fast != options.ultrafast_on) {
            try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_ULTRAFAST_REQUEST_ID, session_id, "ultrafast", if (want_fast) "true" else "false"));
        }
    }
}

const Intercept = enum { forward, consumed, turn_finished };

/// Reads fx-specific response details before the shared handler sees the
/// line, and keeps replies to fx-only requests (settings, steering, close)
/// away from it: the shared handler fails the turn on any JSON-RPC error.
fn interceptFxResponse(
    allocator: std.mem.Allocator,
    line: []const u8,
    request: provider_types.SendPromptRequest,
    options: *SessionOptions,
    child: *platform_process.OwnedChild,
    awaiting_steers: bool,
) !Intercept {
    // Requests and notifications carry an unescaped "method" key; responses
    // never do, so streaming updates skip the extra parse.
    if (std.mem.indexOf(u8, line, "\"method\"") != null) return .forward;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return .forward;
    defer parsed.deinit();
    const id = acp.responseId(parsed.value) orelse return .forward;
    const failed = acp.getObjectField(parsed.value, "error") != null;
    switch (id) {
        1 => {
            if (!failed) options.steering = initializeAdvertisesSteering(parsed.value);
            return .forward;
        },
        2 => {
            if (!failed) {
                const steering = options.steering;
                options.* = parseSessionOptions(parsed.value);
                options.steering = steering;
            }
            return .forward;
        },
        SET_EFFORT_REQUEST_ID, SET_FAST_REQUEST_ID, SET_ULTRAFAST_REQUEST_ID => {
            if (failed) {
                const title = switch (id) {
                    SET_EFFORT_REQUEST_ID => "FX reasoning effort not applied",
                    SET_ULTRAFAST_REQUEST_ID => "FX Ultrafast mode not applied",
                    else => "FX Fast mode not applied",
                };
                emitRejection(request, title, parsed.value);
            }
            return .consumed;
        },
        SESSION_CLOSE_REQUEST_ID => return .consumed,
        else => {},
    }
    if (id < STEER_REQUEST_ID_BASE) return .forward;
    if (failed) emitRejection(request, "FX steering failed", parsed.value);
    active_process_state.lock();
    defer active_process_state.unlock();
    const session = sessionForChildLocked(child) orelse return if (awaiting_steers) .turn_finished else .consumed;
    session.steer.pending -|= 1;
    if (!awaiting_steers or session.steer.pending > 0) return .consumed;
    clearRegistrationLocked(child);
    return .turn_finished;
}

/// True (and the turn is no longer steerable) when no steering reply is
/// outstanding. Deciding and unregistering under one lock keeps a steer from
/// landing between the last reply and the process shutting down.
fn finishTurnUnlessSteering(child: *platform_process.OwnedChild) bool {
    active_process_state.lock();
    defer active_process_state.unlock();
    if (sessionForChildLocked(child)) |session| {
        if (session.steer.pending > 0) return false;
    }
    clearRegistrationLocked(child);
    return true;
}

fn initializeAdvertisesSteering(value: std.json.Value) bool {
    const result = acp.getObjectField(value, "result") orelse return false;
    const agent = acp.getObjectField(result, "agentCapabilities") orelse return false;
    const meta = acp.getObjectField(agent, "_meta") orelse return false;
    if (acp.getObjectField(meta, "fx")) |fx_meta| {
        if (acp.getOptionalObjectBool(fx_meta, "steering")) |supported| return supported;
    }
    if (acp.getObjectField(meta, "sh.fx/promptDelivery")) |delivery| {
        return acp.getObjectField(delivery, "steer") != null;
    }
    return false;
}

fn emitRejection(request: provider_types.SendPromptRequest, title: []const u8, value: std.json.Value) void {
    const on_stream_event = request.on_stream_event orelse return;
    const error_value = acp.getObjectField(value, "error") orelse return;
    const message = acp.getOptionalObjectString(error_value, "message") orelse "fx rejected the request.";
    on_stream_event(request.stream_context, .{ .message = .{ .title = title, .body = message } });
}

/// fx's steering extension: a `session/prompt` flagged `_meta.fx.steer`
/// joins the running turn instead of failing with "Prompt already in progress".
fn makeSteerPromptRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8, text: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/prompt",
        .params = .{
            .sessionId = session_id,
            .prompt = .{.{ .type = "text", .text = text }},
            ._meta = .{ .fx = .{ .steer = true } },
        },
    });
    return writer.toOwnedSlice();
}

pub fn shutdownOwnedServer() void {
    active_process_state.lock();
    defer active_process_state.unlock();
    for (&active_sessions) |*slot| {
        if (slot.*) |session| session.child.terminateTree();
        slot.* = null;
    }
}

/// Maps provider-neutral ACP errors to FX error names so user-facing error
/// messaging can address fx specifically (e.g. suggest `fx login`).
fn mapAcpError(err: anyerror) anyerror {
    return switch (err) {
        error.AcpFailed => error.FxAcpFailed,
        error.AcpRefused => error.FxAcpRefused,
        error.AcpSignedOut => error.FxSignedOut,
        error.AcpMessageTooLarge => error.FxAcpMessageTooLarge,
        error.AcpAttachmentsUnsupported => error.FxAttachmentsUnsupported,
        else => err,
    };
}

/// Parses `fx status --json` into an AuthState without spawning `fx acp`.
/// Returns null if the output does not match fx's status schema so callers
/// fall back to ACP `initialize`.
fn parseStatusAuthState(allocator: std.mem.Allocator, payload: []const u8) ?provider_types.AuthState {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    const kind = acp.getOptionalObjectString(parsed.value, "kind") orelse return null;
    if (!std.mem.eql(u8, kind, "status")) return null;
    const auth = acp.getOptionalObjectString(parsed.value, "auth") orelse return null;
    const trimmed = std.mem.trim(u8, auth, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "missing") or std.ascii.eqlIgnoreCase(trimmed, "none")) {
        return .signed_out;
    }
    const expired = acp.getOptionalObjectBool(parsed.value, "auth_expired") orelse false;
    const refreshable = acp.getOptionalObjectBool(parsed.value, "auth_refreshable") orelse false;
    if (expired and !refreshable) return .signed_out;
    return .signed_in;
}

/// Parses `fork_id` from `fx session fork --id <id> --json`.
fn parseSessionForkIdAlloc(allocator: std.mem.Allocator, payload: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    const kind = acp.getOptionalObjectString(parsed.value, "kind") orelse return null;
    if (!std.mem.eql(u8, kind, "session_fork")) return null;
    const fork_id = acp.getOptionalObjectString(parsed.value, "fork_id") orelse return null;
    const trimmed = std.mem.trim(u8, fork_id, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

// Parses the `configOptions` model select from a session/new or session/load
// response: {"id":"model","type":"select","currentValue":..,"options":[{value,name}]}.
fn parseModelConfigOptionsAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]provider_types.ModelInfo {
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }

    const result = acp.getObjectField(value, "result") orelse return error.AcpFailed;
    const config_options = acp.getObjectField(result, "configOptions") orelse return error.AcpFailed;
    if (config_options != .array) return error.AcpFailed;
    for (config_options.array.items) |option| {
        if (option != .object) continue;
        const option_id = acp.getOptionalObjectString(option, "id") orelse continue;
        if (!std.mem.eql(u8, option_id, "model")) continue;
        const entries = acp.getObjectField(option, "options") orelse continue;
        if (entries != .array) continue;
        for (entries.array.items) |entry| {
            if (entry != .object) continue;
            const id = acp.getOptionalObjectString(entry, "value") orelse continue;
            const name = acp.getOptionalObjectString(entry, "name") orelse id;
            try models.append(allocator, .{
                .provider_id = try allocator.dupe(u8, "fx"),
                .provider_name = try allocator.dupe(u8, "FX"),
                .model_id = try allocator.dupe(u8, id),
                .model_name = try allocator.dupe(u8, name),
            });
        }
    }
    if (models.items.len == 0) return error.AcpFailed;
    return models.toOwnedSlice(allocator);
}

fn resolveFxExecutableAlloc(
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

    runtime_log.diagnostic("fx CLI not found; install it with `curl -fsSL https://fx.sh/setup.sh | bash`, ensure `fx` is on PATH, then run `fx login`.", .{});
    return error.FileNotFound;
}

test "parseModelConfigOptionsAlloc reads fx configOptions model select" {
    const payload =
        \\{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s-1","configOptions":[
        \\{"id":"provider","name":"Provider","category":"provider","type":"select","currentValue":"gateway","options":[{"value":"gateway","name":"gateway"}]},
        \\{"id":"model","name":"Model","category":"model","type":"select","currentValue":"anthropic/claude-sonnet-4.5","options":[
        \\{"value":"anthropic/claude-sonnet-4.5","name":"anthropic/claude-sonnet-4.5"},
        \\{"value":"openai/gpt-5.2","name":"openai/gpt-5.2"}]},
        \\{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"code","options":[{"value":"ask","name":"Ask"},{"value":"code","name":"Code"}]}
        \\],"modes":{"currentModeId":"code","availableModes":[]}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();
    const models = try parseModelConfigOptionsAlloc(std.testing.allocator, parsed.value);
    defer provider_types.freeModelInfos(std.testing.allocator, models);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("fx", models[0].provider_id);
    try std.testing.expectEqualStrings("FX", models[0].provider_name);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", models[0].model_id);
    try std.testing.expectEqualStrings("openai/gpt-5.2", models[1].model_id);

    var missing = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":3,"result":{"sessionId":"s-1","configOptions":[]}}
    , .{});
    defer missing.deinit();
    try std.testing.expectError(error.AcpFailed, parseModelConfigOptionsAlloc(std.testing.allocator, missing.value));
}

test "parseSessionOptions maps fx effort tiers, auto reset, fast, and ultrafast selects" {
    const payload =
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-1","configOptions":[
        \\{"id":"model","type":"select","currentValue":"gpt-6.1-sol","options":[{"value":"gpt-6.1-sol","name":"gpt-6.1-sol"}]},
        \\{"id":"effort","category":"thought_level","type":"select","currentValue":"high","options":[
        \\{"value":"auto","name":"default"},{"value":"low","name":"low"},{"value":"high","name":"high"},
        \\{"value":"max","name":"max"},{"value":"ultra","name":"ultra"}]},
        \\{"id":"fast","category":"model","type":"select","currentValue":"true","options":[{"value":"false","name":"off"},{"value":"true","name":"on"}]},
        \\{"id":"ultrafast","category":"model","type":"select","currentValue":"false","options":[{"value":"false","name":"off"},{"value":"true","name":"on"}]}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();
    const options = parseSessionOptions(parsed.value);
    try std.testing.expect(options.efforts.contains(.low));
    try std.testing.expect(options.efforts.contains(.high));
    try std.testing.expect(options.efforts.contains(.max));
    try std.testing.expect(!options.efforts.contains(.medium));
    try std.testing.expectEqual(@as(usize, 3), options.efforts.count());
    try std.testing.expect(options.has_auto_effort);
    try std.testing.expectEqual(@as(?provider_types.ReasoningEffort, .high), options.current_effort);
    try std.testing.expect(options.fast_available);
    try std.testing.expect(options.fast_on);
    try std.testing.expect(options.ultrafast_available);
    try std.testing.expect(!options.ultrafast_on);

    var model: provider_types.ModelInfo = .{
        .provider_id = try std.testing.allocator.dupe(u8, "fx"),
        .provider_name = try std.testing.allocator.dupe(u8, "FX"),
        .model_id = try std.testing.allocator.dupe(u8, "gpt-6.1-sol"),
        .model_name = try std.testing.allocator.dupe(u8, "gpt-6.1-sol"),
    };
    defer model.deinit(std.testing.allocator);
    try applySessionOptions(std.testing.allocator, &model, options);
    try std.testing.expect(model.reasoning_supported);
    try std.testing.expect(model.cursor_fast_supported);
    const tiers = model.grok_effort_values.?;
    try std.testing.expectEqual(@as(usize, 3), tiers.len);
    try std.testing.expectEqualStrings("low", tiers[0]);
    try std.testing.expectEqualStrings("high", tiers[1]);
    try std.testing.expectEqualStrings("max", tiers[2]);

    // A model with only ultrafast still exposes the speed toggle.
    var uf_only = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":101,"result":{"configOptions":[{"id":"ultrafast","type":"select","currentValue":"true","options":[{"value":"false","name":"off"},{"value":"true","name":"on"}]}]}}
    , .{});
    defer uf_only.deinit();
    const uf_options = parseSessionOptions(uf_only.value);
    try std.testing.expect(!uf_options.fast_available);
    try std.testing.expect(uf_options.ultrafast_available);
    try std.testing.expect(uf_options.ultrafast_on);
}

test "steering prompts carry the fx steer flag and text only" {
    const line = try makeSteerPromptRequestAlloc(std.testing.allocator, STEER_REQUEST_ID_BASE, "s-1", "use tabs");
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1000000,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"use tabs\"}],\"_meta\":{\"fx\":{\"steer\":true}}}}",
        line,
    );

    var init = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true,"_meta":{"fx":{"steering":true}}}}}
    , .{});
    defer init.deinit();
    try std.testing.expect(initializeAdvertisesSteering(init.value));
    var sh_fx = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true,"_meta":{"sh.fx/promptDelivery":{"steer":{},"queue":{}}}}}}
    , .{});
    defer sh_fx.deinit();
    try std.testing.expect(initializeAdvertisesSteering(sh_fx.value));
    var old = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true}}}
    , .{});
    defer old.deinit();
    try std.testing.expect(!initializeAdvertisesSteering(old.value));
}

test "fx-only replies stay away from the shared handler and concurrent sessions track steering independently" {
    var child_a: platform_process.OwnedChild = undefined;
    var child_b: platform_process.OwnedChild = undefined;
    const request: provider_types.SendPromptRequest = .{ .prompt = "hi" };
    var options: SessionOptions = .{};
    defer {
        clearRegistration(&child_a);
        clearRegistration(&child_b);
    }

    // initialize records steering support and still reaches the shared handler.
    try std.testing.expectEqual(Intercept.forward, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"_meta":{"fx":{"steering":true}}}}}
    , request, &options, &child_a, false));
    try std.testing.expect(options.steering);
    // Rejected settings and close replies are consumed so they cannot fail the turn.
    try std.testing.expectEqual(Intercept.consumed, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":10,"error":{"code":-32602,"message":"Reasoning effort is not available for the active model"}}
    , request, &options, &child_a, false));
    try std.testing.expectEqual(Intercept.consumed, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":12,"error":{"code":-32602,"message":"Ultrafast mode is not available"}}
    , request, &options, &child_a, false));
    try std.testing.expectEqual(Intercept.consumed, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":15,"result":{}}
    , request, &options, &child_a, false));
    // Notifications skip the pre-parse.
    try std.testing.expectEqual(Intercept.forward, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk"}}}
    , request, &options, &child_a, false));

    // Register two concurrent FX sessions; finishing session B leaves session A intact.
    try std.testing.expect(registerSession(&child_a, null, "sess-a", true));
    try std.testing.expect(registerSession(&child_b, null, "sess-b", true));
    active_process_state.lock();
    sessionForChildLocked(&child_a).?.steer.pending = 2;
    sessionForChildLocked(&child_b).?.steer.pending = 1;
    active_process_state.unlock();

    try std.testing.expect(!finishTurnUnlessSteering(&child_a));
    try std.testing.expect(!finishTurnUnlessSteering(&child_b));
    try std.testing.expectEqual(Intercept.turn_finished, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1000000,"result":{"stopReason":"end_turn"}}
    , request, &options, &child_b, true));
    // Session A still has 2 pending steers and remains registered.
    try std.testing.expect(!finishTurnUnlessSteering(&child_a));
    try std.testing.expectEqual(Intercept.consumed, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1000000,"result":{"stopReason":"end_turn"}}
    , request, &options, &child_a, false));
    try std.testing.expectEqual(Intercept.turn_finished, try interceptFxResponse(std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1000001,"result":{"stopReason":"end_turn"}}
    , request, &options, &child_a, true));
    try std.testing.expect(finishTurnUnlessSteering(&child_a));
}

test "buildAcpArgvAlloc places --add-dir before acp and maps permission modes" {
    const allocator = std.testing.allocator;
    const roots = [_][]const u8{ "/work/main", "/work/extra", "/work/extra", "", "/work/docs" };
    var argv = try buildAcpArgvAlloc(allocator, "/usr/local/bin/fx", .{
        .model = "anthropic/claude-sonnet-5",
        .permission_mode = permissionModeArg(.never),
        .cwd = "/work/main",
        .additional_directories = &roots,
    });
    defer argv.deinit(allocator);
    try std.testing.expectEqualSlices([]const u8, &.{
        "/usr/local/bin/fx",
        "--add-dir",
        "/work/extra",
        "--add-dir",
        "/work/docs",
        "acp",
        "--model",
        "anthropic/claude-sonnet-5",
        "--permission-mode",
        "full-access",
    }, argv.items);
    try std.testing.expectEqualStrings("ask", permissionModeArg(.on_request).?);
    try std.testing.expect(permissionModeArg(null) == null);
}

test "parseStatusAuthState and parseSessionForkIdAlloc decode fx CLI JSON" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(
        @as(?provider_types.AuthState, .signed_in),
        parseStatusAuthState(allocator, "{\"kind\":\"status\",\"auth\":\"fx login\",\"auth_refreshable\":true}"),
    );
    try std.testing.expectEqual(
        @as(?provider_types.AuthState, .signed_out),
        parseStatusAuthState(allocator, "{\"kind\":\"status\",\"auth\":\"missing\",\"auth_refreshable\":false}"),
    );
    try std.testing.expectEqual(
        @as(?provider_types.AuthState, .signed_out),
        parseStatusAuthState(allocator, "{\"kind\":\"status\",\"auth\":\"fx login\",\"auth_expired\":true,\"auth_refreshable\":false}"),
    );
    try std.testing.expectEqual(
        @as(?provider_types.AuthState, .signed_in),
        parseStatusAuthState(allocator, "{\"kind\":\"status\",\"auth\":\"fx login\",\"auth_expired\":true,\"auth_refreshable\":true}"),
    );
    try std.testing.expect(parseStatusAuthState(allocator, "not json") == null);

    const forked = parseSessionForkIdAlloc(allocator, "{\"kind\":\"session_fork\",\"source_id\":\"s-1\",\"fork_id\":\"s-2\",\"workspace_root\":\"/w\",\"history_turns\":4,\"copied_agents\":1,\"files_complete\":true}").?;
    defer allocator.free(forked);
    try std.testing.expectEqualStrings("s-2", forked);
    try std.testing.expect(parseSessionForkIdAlloc(allocator, "{\"kind\":\"other\"}") == null);
}

test "fx supervised chats name the person's own rules that allow everything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const arena = folders.arena.allocator();
    const file = "home/.fx/settings.json";
    const ALL = "Your fx settings allow every command, every file change and Verde's tools (`\"permission\": \"allow\"` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands, changes files or uses those tools here. Remove that entry to be asked again.";
    const STAR = "Your fx settings allow every command, every file change and Verde's tools (`{s}` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands, changes files or uses those tools here. Remove that entry to be asked again.";
    const COMMANDS = "Your fx settings allow every command (`{s}` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands here. Remove that entry to be asked again.";
    const FILES = "Your fx settings allow every file change (`{s}` in `~/.fx/settings.json`), so fx doesn't ask before it changes files here. It can use that to run commands without asking, too. Remove that entry to be asked again.";
    const TOOLS = "Your fx settings allow Verde's tools (`{s}` in `~/.fx/settings.json`), so fx doesn't ask before it uses those tools here. Remove that entry to be asked again.";
    // Each one was tried with 0.0.20: `permission`, the sentence, the entry in it.
    inline for (.{
        .{ "\"allow\"", ALL, "" },
        .{ "{\"*\":\"allow\"}", STAR, "\"*\": \"allow\"" },
        .{ "{\"*\":{\"*\":\"Allow\"}}", STAR, "\"*\": {\"*\": \"Allow\"}" },
        .{ "{\"bash\":\"ask\",\"**\":\"allow\"}", STAR, "\"**\": \"allow\"" },
        .{ "{\"bash\":\"allow\"}", COMMANDS, "\"bash\": \"allow\"" },
        .{ "{\"bash\":{\"git status\":\"allow\",\"* *\":\"allow\"}}", COMMANDS, "\"bash\": {\"* *\": \"allow\"}" },
        .{ "{\"bash\":{\"touch *\":\"ask\",\"?*\":\"allow\"}}", COMMANDS, "\"bash\": {\"?*\": \"allow\"}" },
        .{ "{\"b?sh\":\"allow\"}", COMMANDS, "\"b?sh\": \"allow\"" },
        .{ "{\"*\":\"allow\",\"edit\":\"ask\",\"mcp_*\":\"deny\"}", COMMANDS, "\"*\": \"allow\"" },
        .{ "{\"edit\":{\"**\":\"allow\"}}", FILES, "\"edit\": {\"**\": \"allow\"}" },
        .{ "{\"write_file\":\"allow\"}", FILES, "\"write_file\": \"allow\"" },
        .{ "{\"mcp_verde_*\":\"allow\"}", TOOLS, "\"mcp_verde_*\": \"allow\"" },
        .{ "{\"*\":{\"mcp_*\":\"allow\"}}", TOOLS, "\"*\": {\"mcp_*\": \"allow\"}" },
    }) |case| {
        try folders.put(file, "{\"permission\":" ++ case[0] ++ "}");
        try folders.expectNotice(if (case[2].len == 0) case[1] else try arena.print(case[1], .{case[2]}), "project", supervisedNotice, .{});
    }
    // Limited ones, spellings fx does nothing with, and rules after which it asks.
    for ([_][]const u8{
        "\"ask\"",
        "{}",
        "{\"bash\":{\"git status\":\"allow\",\"git *\":\"allow\",\"touch*\":\"allow\"}}",
        "{\"edit\":{\"src/**\":\"allow\",\"/**\":\"allow\",\"**/*\":\"allow\",\"* *\":\"allow\"}}",
        "{\"Bash\":\"allow\",\"shell\":\"allow\",\"[b]ash\":\"allow\",\"write\":\"allow\",\"Edit\":\"allow\",\"web_fetch\":\"allow\"}",
        "{\"bash\":{\"\":\"allow\",\"*:*\":\"allow\"},\"*\":{\"bash\":\"allow\"}}",
        "{\"mcp_other_*\":\"allow\",\"MCP_*\":\"allow\",\"mcp_verde_*\":{\"send*\":\"allow\"}}",
        "{\"*\":\"allow\",\"**\":\"ask\"}",
        "{\"bash\":{\"*\":\"allow\",\"**\":\"ask\"}}",
    }) |permission| {
        try folders.put(file, try arena.print("{{\"permission\":{s}}}", .{permission}));
        try folders.expectNotice(null, "project", supervisedNotice, .{});
    }
    // An earlier rule that also allows it would count once the later one is gone.
    try folders.put(file, "{\"permission\":{\"*\":\"allow\",\"bash\":\"allow\",\"edit\":\"ask\",\"mcp_*\":\"ask\"}}");
    try folders.expectNotice("Your fx settings allow every command (`\"*\": \"allow\"` in `~/.fx/settings.json`, `\"bash\": \"allow\"` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands here. Remove those entries to be asked again.", "project", supervisedNotice, .{});
    // What fx can't read keeps it from starting, and a project has no say.
    try folders.put(file, "{\"permission\":\"allow\",}");
    try folders.put("project/.fx.json", "{\"permission\":\"allow\"}");
    try folders.put("project/.fx/settings.json", "{\"permission\":\"allow\"}");
    try folders.expectNotice(null, "project", supervisedNotice, .{});
}

test "fx supervised chats go by the settings of their own folder first" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const arena = folders.arena.allocator();
    const project = try folders.path("project");
    const BOTH = "Your fx settings allow every command (`\"workspaces\": {{\"{s}\": {{\"permission\": {{\"bash\": \"allow\"}}}}}}` in `~/.fx/settings.json`{s}), so fx doesn't ask before it runs most commands here. Remove {s} to be asked again.";
    const GENERAL = ", `\"permission\": \"allow\"` in `~/.fx/settings.json`";
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "\"ask\"", "{\"permission\":{\"bash\":\"allow\"}}", try arena.print(BOTH, .{ project, "", "that entry" }) },
        .{ "\"allow\"", "{\"permission\":{\"bash\":\"allow\"}}", try arena.print(BOTH, .{ project, GENERAL, "those entries" }) },
        .{ "\"allow\"", "{\"permission\":\"ask\"}", null },
        .{ "\"allow\"", "{\"permission\":{}}", null },
        .{ "\"ask\"", "{}", null },
        .{ "{\"bash\":\"allow\"}", "{}", "Your fx settings allow every command (`\"bash\": \"allow\"` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands here. Remove that entry to be asked again." },
        .{ "\"ask\"", "{\"permission\":\"allow\"}", try arena.print("Your fx settings allow every command, every file change and Verde's tools (`\"workspaces\": {{\"{s}\": {{\"permission\": \"allow\"}}}}` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands, changes files or uses those tools here. Remove that entry to be asked again.", .{project}) },
    }) |case| {
        try folders.put("home/.fx/settings.json", try arena.print("{{\"permission\":{s},\"workspaces\":{{\"{s}\":{s}}}}}", .{ case[0], project, case[1] }));
        try folders.expectNotice(case[2], "project", supervisedNotice, .{});
        // A link to the folder is the same folder; one inside it isn't.
        folders.tmp.dir.symLink(std.testing.io, "project", "link", .{}) catch {};
        try folders.expectNotice(case[2], "link", supervisedNotice, .{});
    }
    try folders.put("project/sub/x", "");
    try folders.expectNotice(null, "project/sub", supervisedNotice, .{});

    // Another settings folder.
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", try folders.path("home"));
    var look: supervised_notice.Look = .{ .arena = arena, .io = std.testing.io };
    try env.put("FX_HOME", "");
    try std.testing.expect(try supervisedNotice(&look, &env, project) != null);
    try env.put("FX_HOME", try folders.path("other"));
    try std.testing.expect(try supervisedNotice(&look, &env, project) == null);
    try folders.put("other/settings.json", "{\"permission\":{\"edit\":\"allow\"}}");
    try std.testing.expect(std.mem.indexOf(u8, (try supervisedNotice(&look, &env, project)).?, "/other/settings.json`") != null);
}

test "fx supervised chats name trusted hooks that can approve commands" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const arena = folders.arena.allocator();
    const OWN = "Your own fx hooks can approve commands, and Verde can't turn that off. Commands may run here without asking you.";
    const PROJECT = "This project's `.fx/hooks.json` can approve commands, and Verde can't turn that off. Commands may run here without asking you.";
    const ON = "{\"experimental\":{\"hooks\":true}}";
    for ([_]struct { []const u8, []const u8, []const u8, []const u8, ?[]const u8 }{
        .{ ON, "project", "PreToolUse", "project", PROJECT },
        .{ ON, "project", "PermissionRequest", "project", PROJECT },
        .{ ON, "home", "PreToolUse", "home", OWN },
        // Not trusted, not switched on, or hooks that answer nothing.
        .{ ON, "project", "PreToolUse", "home", null },
        .{ "{}", "project", "PreToolUse", "project", null },
        .{ ON, "project", "PostToolUse", "project", null },
        .{ try arena.print("{{\"workspaces\":{{\"{s}\":{{\"experimental\":{{\"hooks\":true}}}}}}}}", .{try folders.path("project")}), "project", "PreToolUse", "project", PROJECT },
        .{ try arena.print("{{\"experimental\":{{\"hooks\":true}},\"workspaces\":{{\"{s}\":{{\"experimental\":{{\"hooks\":false}}}}}}}}", .{try folders.path("project")}), "project", "PreToolUse", "project", null },
        .{ "{\"experimental\":{\"hooks\":true},\"permission\":{\"bash\":\"allow\"}}", "project", "PreToolUse", "project", "Your fx settings allow every command (`\"bash\": \"allow\"` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands here. Remove that entry to be asked again. " ++ PROJECT },
    }) |case| {
        try folders.remove("home/.fx");
        try folders.remove("project/.fx");
        try folders.put("home/.fx/settings.json", case[0]);
        try folders.put(try arena.print("{s}/.fx/hooks.json", .{case[1]}), try arena.print("{{\"hooks\":{{\"{s}\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"true\"}}]}}]}}}}", .{case[2]}));
        const trusted = try folders.path(try arena.print("{s}/.fx/hooks.json", .{case[3]}));
        try folders.put("home/.fx/hooks-trust.json", try arena.print("{{\"version\":1,\"approved\":[{{\"path\":\"{s}\"}}]}}", .{trusted}));
        try folders.expectNotice(case[4], "project", supervisedNotice, .{});
    }
}

test "only a supervised fx turn says what the person's rules allow" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Chat = struct {
        var notices: usize = 0;
        fn event(_: ?*anyopaque, update: provider_types.StreamEvent) void {
            if (update != .supervised_notice) return;
            notices += 1;
            std.testing.expectEqualStrings("Your fx settings allow every command (`\"bash\": \"allow\"` in `~/.fx/settings.json`), so fx doesn't ask before it runs most commands here. Remove that entry to be asked again.", update.supervised_notice.body) catch {
                notices += 100;
            };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir,
        \\#!/bin/sh
        \\echo "$*" >> "$(dirname "$0")/log"
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"initialize"'*) result='{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}' ;;
        \\  *'"session/prompt"'*) result='{"stopReason":"end_turn"}' ;;
        \\  *) result='{"sessionId":"s-1"}' ;;
        \\  esac
        \\  [ -z "$id" ] || printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$result"
        \\done
        \\
    );
    defer allocator.free(executable);
    const dir = std.fs.path.dirname(executable).?;
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/settings.json", .data = "{\"permission\":{\"bash\":\"allow\"}}" });
    var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .home = dir });
    defer client.deinit();
    for ([_]struct { ?[]const u8, provider_types.ApprovalPolicy, usize }{ .{ null, .on_request, 1 }, .{ "s-1", .on_request, 2 }, .{ "s-1", .never, 2 } }) |turn| {
        const reply = try client.sendPrompt(allocator, .{ .prompt = "hi", .thread_id = turn[0], .approval_policy = turn[1], .on_stream_event = Chat.event });
        allocator.free(reply.thread_id);
        allocator.free(reply.reply_text);
        try std.testing.expectEqual(turn[2], Chat.notices);
    }
    const log_text = try tmp.dir.readFileAlloc(std.testing.io, "log", allocator, .limited(4096));
    defer allocator.free(log_text);
    try std.testing.expectEqualStrings("acp --permission-mode ask\nacp --permission-mode ask\nacp --permission-mode full-access\n", log_text);
}

test "fx turn fails when its agent is killed mid-reply" {
    try acp.expectAgentExitFailsTurn(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, .{ .prompt = "hi" });
        }
    });
}

test "fx permissions only use explicit one-time choices" {
    try acp.expectPermissionChoicesOnceOnly(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8, request: provider_types.SendPromptRequest) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, request);
        }
    }, "FX");
}
