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
const supervised_notice = @import("supervised_notice.zig");
const runtime_log = @import("../runtime/log.zig");
const platform_runtime = @import("platform_runtime");

const log = std.log.scoped(.antigravity);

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
const SET_CONFIG_MODE_REQUEST_ID: i64 = 16;
/// Mid-turn steering `session/prompt` request ids start here so their replies
/// are distinguished from the primary turn (`id == 3`).
const STEER_REQUEST_ID_BASE: i64 = 1000;

const SteerState = struct {
    child: ?*platform_process.OwnedChild = null,
    image_supported: bool = false,
    next_id: i64 = STEER_REQUEST_ID_BASE,
    pending: usize = 0,
};

const SpawnOptions = struct {
    auto_approve: bool = false,
    sandbox: bool = false,
    process_per_session: bool = false,
};

/// Auth probes spawn the full ACP agent; a wedged handshake must end before
/// the next readiness poll instead of piling up.
const AUTH_PROBE_DEADLINE_MS: u64 = 10_000;
const CLI_PROBE_DEADLINE_MS: u64 = 10_000;
const MAX_CLI_JSON_BYTES: usize = 2 * 1024 * 1024;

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
    .stream_thought_text = true,
};

/// Guards `active_sessions`. Its own single child slot is unused here: one
/// slot let a second concurrent agy turn overwrite the first, so Stop and
/// steer for the first chat were silently dropped (its turn stayed
/// "Stopping" until the process ended on its own).
var active_process_state: acp.ActiveProcessState = .{};

const MAX_ACTIVE_SESSIONS: usize = 32;
const MAX_SESSION_ID_BYTES: usize = 128;

/// How long a stopped turn may take to end on its own after `session/cancel`.
/// agy normally answers at once, but a turn parked in a tool call (a command
/// waiting on a lease, a hung build) may never acknowledge; without a bound
/// the chat stays "Stopping" and queued follow-ups never start.
const CANCEL_ACK_GRACE_MS: u64 = 8_000;
/// Further wait after the polite terminate before the tree is force-killed.
const CANCEL_FORCE_GRACE_MS: u64 = 3_000;
/// Mutable only so tests can shorten the waits.
var cancel_ack_grace_ms: u64 = CANCEL_ACK_GRACE_MS;
var cancel_force_grace_ms: u64 = CANCEL_FORCE_GRACE_MS;
var next_session_generation: u64 = 1;

/// One running `agy acp` turn. Every concurrent Antigravity chat has its own
/// entry so interrupt and steer reach the session they were asked for.
const ActiveSession = struct {
    child: *platform_process.OwnedChild,
    stdin: ?std.Io.File = null,
    session_id_buffer: [MAX_SESSION_ID_BYTES]u8 = undefined,
    session_id_len: usize = 0,
    steer: SteerState = .{},
    /// Identifies this registration, so a late watchdog never acts on a
    /// newer turn that reuses the slot or the process pointer.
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

/// Registers (or replaces) the running turn for `session_id`. Returns false
/// when it cannot be tracked; such a turn simply cannot be interrupted or
/// steered, as before a session is ready.
fn registerSession(
    child: *platform_process.OwnedChild,
    stdin: ?std.Io.File,
    session_id: []const u8,
    image_supported: bool,
) bool {
    if (session_id.len == 0 or session_id.len > MAX_SESSION_ID_BYTES) return false;
    active_process_state.lock();
    defer active_process_state.unlock();
    clearRegistrationLocked(child);
    // A resumed session id replaces its stale entry instead of shadowing it.
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (std.mem.eql(u8, session.sessionId(), session_id)) slot.* = null;
        }
    }
    for (&active_sessions) |*slot| {
        if (slot.* != null) continue;
        var entry: ActiveSession = .{ .child = child, .stdin = stdin, .steer = .{ .child = child, .image_supported = image_supported } };
        @memcpy(entry.session_id_buffer[0..session_id.len], session_id);
        entry.session_id_len = session_id.len;
        entry.generation = next_session_generation;
        next_session_generation += 1;
        slot.* = entry;
        return true;
    }
    return false;
}

fn sessionForGenerationLocked(generation: u64) ?*ActiveSession {
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| {
            if (session.generation == generation) return session;
        }
    }
    return null;
}

/// Stops the turn registered for `session_id`: asks agy to cancel and arms a
/// watchdog that ends the process tree if the turn has not finished within
/// the grace period. Only that session's own process tree is ever touched.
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
        // No watchdog means no bound on the wait: end the turn now instead.
        child.terminateTree();
        return;
    };
    thread.detach();
}

/// Runs detached after a cancel was written. The registry entry is removed
/// (under the same lock) before its process is released, so finding the
/// generation here proves the turn is still running and the child is valid.
fn cancelAckWatchdog(generation: u64) void {
    platform_runtime.sleepMillis(cancel_ack_grace_ms);
    {
        active_process_state.lock();
        defer active_process_state.unlock();
        const session = sessionForGenerationLocked(generation) orelse return;
        log.warn("antigravity turn did not stop within {d} ms of cancel; terminating its process tree", .{cancel_ack_grace_ms});
        session.child.terminateTree();
    }
    platform_runtime.sleepMillis(cancel_force_grace_ms);
    active_process_state.lock();
    defer active_process_state.unlock();
    const session = sessionForGenerationLocked(generation) orelse return;
    log.warn("antigravity turn ignored terminate; force-killing its process tree", .{});
    session.child.forceTerminateTree();
}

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
    /// Optional custom agent name (`agy acp --agent <name>`).
    agent: ?[]const u8 = null,
    /// Serve each session from an isolated worker (`--process-per-session`),
    /// required by `agy acp` for client-configured HTTP MCP servers.
    process_per_session: bool = false,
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

    /// Turn-free read of `agy usage --json` (agy 1.5.22+), returning raw JSON
    /// with per-group 5-hour and weekly quota windows.
    pub fn readUsageJsonAlloc(self: *Client, allocator: std.mem.Allocator) ![]u8 {
        return self.runCliJsonAlloc(allocator, &.{ "usage", "--json" }) catch |err| return mapAcpError(err);
    }

    /// Forks an existing Antigravity conversation via ACP `session/fork`
    /// (agy 1.5.23+, advertised by `sessionCapabilities.fork`), returning the
    /// newly created session id without replaying inherited history.
    pub fn forkSessionAlloc(self: *Client, allocator: std.mem.Allocator, thread_id: []const u8) ![]u8 {
        return self.forkSessionAcp(allocator, thread_id) catch |err| return mapAcpError(err);
    }

    /// Signs out of Antigravity via standard ACP `auth/logout`.
    pub fn logout(self: *Client) !void {
        return self.logoutAcp() catch |err| return mapAcpError(err);
    }

    /// Runs standard ACP `authenticate` with one of agy's advertised `authMethods`
    /// (`oauth-personal`, `oauth-business`, `gemini-api-key`, `agent-platform`, `terminal-login`).
    pub fn authenticate(self: *Client, method_id: []const u8) !void {
        return self.authenticateAcp(method_id) catch |err| return mapAcpError(err);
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

    /// Writes a mid-turn `session/prompt` into the running `agy acp` turn.
    /// Per Antigravity ACP docs, sending a prompt while a turn runs steers
    /// that turn instead of starting a new one. `SteerNotDelivered` lets
    /// callers queue the message as the next turn instead.
    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        const has_text = std.mem.trim(u8, request.prompt, &std.ascii.whitespace).len > 0;
        if (!has_text and request.images.len == 0) return error.SteerNotDelivered;

        active_process_state.lock();
        defer active_process_state.unlock();
        const session = sessionForIdLocked(request.thread_id) orelse return error.SteerNotDelivered;
        const steer_state = &session.steer;
        const session_id = session.sessionId();
        const stdin = session.stdin orelse return error.SteerNotDelivered;
        if (request.images.len > 0 and !steer_state.image_supported) return error.SteerNotDelivered;

        const line = acp.makePromptRequestAlloc(
            std.heap.page_allocator,
            steer_state.next_id,
            session_id,
            .{ .prompt = request.prompt, .images = request.images },
            steer_state.image_supported,
        ) catch return error.SteerNotDelivered;
        defer std.heap.page_allocator.free(line);
        acp.writeJsonLineToFile(std.heap.page_allocator, stdin, line) catch return error.SteerNotDelivered;
        steer_state.next_id += 1;
        steer_state.pending += 1;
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
                try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try allocator.dupe(u8, cwd)));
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
                try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try allocator.dupe(u8, cwd)));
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

    fn authenticateAcp(self: *Client, method_id: []const u8) !void {
        var proc = try self.spawnAcp(self.allocator, .{});
        defer proc.deinit();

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
                try proc.writeLine(try acp.makeAuthenticateRequestAlloc(self.allocator, 2, method_id));
                try proc.closeStdin();
                continue;
            }
            if (id == 2) {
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
                try proc.writeLine(try acp.makeSessionLoadRequestWithHttpMcpAlloc(allocator, 2, thread_id, cwd, null));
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
            .chat_key = provider_mcp.turnChatKey(),
        } else null;

        // Full Access runs agy's own auto-approve mode so concurrent tool
        // permission requests never queue behind ACP's approval exchange.
        // Supervised mode enables agy's `--sandbox` when requested.
        const auto_approve = acp.shouldAutoApprovePermission(request);
        const sandbox = !auto_approve and (request.sandbox_mode orelse .danger_full_access) == .workspace_write;
        var proc = try self.spawnAcp(allocator, .{
            .auto_approve = auto_approve,
            .sandbox = sandbox,
            .process_per_session = self.config.process_per_session or mcp_http != null,
        });
        defer proc.deinit();
        // Drop this turn's registry entry on every exit path, before the
        // process it points at is released.
        defer clearRegistration(&proc.process);

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);

        var state: acp.SendPromptState = .{};
        defer state.deinit(allocator);
        const requested_model = requestedModel(request.model orelse self.config.model);
        var config_plan: ConfigSwitchPlan = .{};
        defer config_plan.deinit(allocator);
        var switch_model: ?[]u8 = null;
        defer if (switch_model) |model| allocator.free(model);
        var pending_switch: PendingSwitch = .none;
        var awaiting_steers = false;

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            switch (try interceptSteerResponse(allocator, line, &proc.process, awaiting_steers)) {
                .forward => {},
                .consumed => continue,
                .turn_finished => break,
            }
            if (state.session_id == null and !config_plan.has_config_options and switch_model == null) {
                config_plan = try configSwitchPlanFromLineAlloc(allocator, line, 2, requested_model, request.reasoning_effort, request.session_mode);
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
                            try submitPrompt(allocator, &proc, &state, request, cwd);
                            continue;
                        }
                    }
                },
                .config_model => {
                    if (try switchResponseStatus(allocator, line, SET_CONFIG_MODEL_REQUEST_ID)) |switched| {
                        if (switched) {
                            // Re-read thought_level from the model-switch reply so
                            // effort is checked against the new model's catalog.
                            var refreshed = try configSwitchPlanFromLineAlloc(allocator, line, SET_CONFIG_MODEL_REQUEST_ID, null, desiredEffort(requested_model, request.reasoning_effort), request.session_mode);
                            defer refreshed.deinit(allocator);
                            if (refreshed.effort) |effort| {
                                if (state.session_id) |session_id| {
                                    try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_EFFORT_REQUEST_ID, session_id, "thought_level", effort));
                                    pending_switch = .config_effort;
                                    continue;
                                }
                            }
                            if (refreshed.mode) |mode| {
                                if (state.session_id) |session_id| {
                                    try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_MODE_REQUEST_ID, session_id, "mode", mode));
                                    pending_switch = .config_mode;
                                    continue;
                                }
                            }
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request, cwd);
                            continue;
                        }
                    }
                },
                .config_effort => {
                    if (try switchResponseStatus(allocator, line, SET_CONFIG_EFFORT_REQUEST_ID)) |switched| {
                        if (switched) {
                            if (config_plan.mode) |mode| {
                                if (state.session_id) |session_id| {
                                    try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_MODE_REQUEST_ID, session_id, "mode", mode));
                                    pending_switch = .config_mode;
                                    continue;
                                }
                            }
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request, cwd);
                            continue;
                        }
                    }
                },
                .config_mode => {
                    if (try switchResponseStatus(allocator, line, SET_CONFIG_MODE_REQUEST_ID)) |switched| {
                        if (switched) {
                            pending_switch = .none;
                            try submitPrompt(allocator, &proc, &state, request, cwd);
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
                        if (!registerSession(&proc.process, proc.process.child.stdin, session_id, state.capabilities.image)) {
                            log.warn("antigravity turn is not interruptible: session registry full or id too long", .{});
                        }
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
                            } else if (config_plan.mode) |mode| {
                                try proc.writeLine(try acp.makeSetConfigOptionRequestAlloc(allocator, SET_CONFIG_MODE_REQUEST_ID, session_id, "mode", mode));
                                pending_switch = .config_mode;
                            } else {
                                try submitPrompt(allocator, &proc, &state, request, cwd);
                            }
                        } else if (switch_model) |model| {
                            try proc.writeLine(try acp.makeSetModelRequestAlloc(allocator, SET_MODEL_REQUEST_ID, session_id, model));
                            pending_switch = .legacy_model;
                        } else {
                            try submitPrompt(allocator, &proc, &state, request, cwd);
                        }
                    }
                },
                .prompt_done => {
                    if (finishTurnUnlessSteering(&proc.process)) break;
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

    fn forkSessionAcp(self: *Client, allocator: std.mem.Allocator, thread_id: []const u8) ![]u8 {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        try deadline.start();
        defer deadline.finish();

        const cwd = try self.cwdAbsoluteAlloc(allocator);
        defer allocator.free(cwd);

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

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
                if (!capabilities.fork_session) return error.UnsupportedOperation;
                try proc.writeLine(try acp.makeSessionForkRequestAlloc(allocator, 2, thread_id, cwd));
                continue;
            }
            if (id == 2) {
                const forked_id = acp.parseSessionId(parsed.value) orelse return error.AcpFailed;
                const owned = try allocator.dupe(u8, forked_id);
                if (capabilities.close_session) {
                    closeSessionBestEffort(allocator, &proc, owned);
                }
                deadline.finish();
                proc.closeStdin() catch {};
                proc.stop();
                return owned;
            }
        }
        return error.AcpFailed;
    }

    fn runCliJsonAlloc(self: *Client, allocator: std.mem.Allocator, sub_args: []const []const u8) ![]u8 {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        defer env_map.deinit();
        const executable = try resolveAgyExecutableAlloc(allocator, &env_map, self.config.executable);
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

    fn spawnAcp(self: *Client, allocator: std.mem.Allocator, options: SpawnOptions) !acp.Process {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        errdefer env_map.deinit();
        const executable = try resolveAgyExecutableAlloc(allocator, &env_map, self.config.executable);
        errdefer allocator.free(executable);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        var argv_buf: [8][]const u8 = undefined;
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
        if (options.process_per_session) {
            argv_buf[argv_len] = "--process-per-session";
            argv_len += 1;
        }
        if (self.config.agent) |agent_name| {
            if (agent_name.len > 0) {
                argv_buf[argv_len] = "--agent";
                argv_len += 1;
                argv_buf[argv_len] = agent_name;
                argv_len += 1;
            }
        }
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv_buf[0..argv_len],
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
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| session.child.terminateTree();
    }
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

const PROJECT_CONFIG_FOLDERS = [_][]const u8{ ".agents", ".agent", "_agents", "_agent" };

/// agy asks for nothing a hook approves, or when the person's settings allow
/// everything. Neither can be switched off for one chat.
fn supervisedNotice(look: *supervised_notice.Look, env: *const std.process.Environ.Map, cwd: []const u8) error{OutOfMemory}!?[]const u8 {
    if (supervised_notice.homeFolder(env)) |home| {
        const gemini = try look.path(&.{ home, ".gemini" });
        switch (try look.readJson(try look.path(&.{ gemini, "antigravity-cli", "settings.json" }))) {
            // agy asks as usual when it can't read them.
            .absent, .unreadable => {},
            .found => |settings| {
                // The person's own rule to ask first beats all of it.
                if (asksForEveryCommand(settings)) return null;
                if (std.mem.eql(u8, supervised_notice.stringField(settings, "toolPermission") orelse "", "always-proceed")) {
                    try look.add(&look.own, "Your Antigravity settings allow every command (`always-proceed`).");
                    return look.text();
                }
            },
        }
        for ([_][]const u8{ "config", "antigravity-cli" }) |name| for (try hookFiles(look, gemini, name)) |file| {
            switch (try readHooks(look, try look.path(&.{ gemini, file }))) {
                .cannot_approve => {},
                .can_approve => try look.add(&look.own, "Your own Antigravity hooks can approve commands."),
                .unreadable => try look.add(&look.own, "Your Antigravity hooks can't be read, so Verde treats them as ones that can approve commands."),
            }
        };
    }
    const folders = try look.projectFolders(cwd);
    const top = folders[folders.len - 1];
    for (folders) |folder| for (PROJECT_CONFIG_FOLDERS) |name| for (try hookFiles(look, folder, name)) |file| {
        const path = try look.path(&.{ folder, file });
        const list = switch (try readHooks(look, path)) {
            .cannot_approve => continue,
            .can_approve => &look.project,
            .unreadable => &look.unread,
        };
        // agy leaves out files that a link brings in from outside the project.
        if (try look.isInside(top, path)) try look.add(list, file);
    };
    return look.text();
}

/// The hooks files agy may read in `folder`'s config folder `name`: its own and
/// those of the plugins in it. The paths start with `name`.
fn hookFiles(look: *supervised_notice.Look, folder: []const u8, name: []const u8) error{OutOfMemory}![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(look.arena, try look.arena.print("{s}/hooks.json", .{name}));
    var plugins = std.Io.Dir.cwd().openDir(look.io, try look.path(&.{ folder, name, "plugins" }), .{ .iterate = true }) catch return files.items;
    defer plugins.close(look.io);
    var entries = plugins.iterate();
    while (entries.next(look.io) catch null) |entry| {
        try files.append(look.arena, try look.arena.print("{s}/plugins/{s}/hooks.json", .{ name, entry.name }));
    }
    return files.items;
}

fn readHooks(look: *supervised_notice.Look, file: []const u8) error{OutOfMemory}!enum { cannot_approve, can_approve, unreadable } {
    return switch (try look.readJson(file)) {
        .absent => .cannot_approve,
        .unreadable => .unreadable,
        .found => |groups| if (hooksApprove(groups)) .can_approve else .cannot_approve,
    };
}

/// Whether a hooks file has a hook that can approve commands. The file maps
/// names to groups of events; agy reads those keys in any letter case.
fn hooksApprove(groups: std.json.Value) bool {
    for (groups.object.values()) |group| {
        if (group != .object) continue;
        var approves = false;
        var enabled = true;
        var entries = group.object.iterator();
        while (entries.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "enabled") and entry.value_ptr.* == .bool) enabled = entry.value_ptr.bool;
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "PreToolUse") and supervised_notice.anyCommandHook(entry.value_ptr.*)) approves = true;
        }
        if (approves and enabled) return true;
    }
    return false;
}

fn asksForEveryCommand(settings: std.json.Value) bool {
    const permissions = supervised_notice.field(settings, "permissions") orelse return false;
    const rules = supervised_notice.field(permissions, "ask") orelse return false;
    if (rules != .array) return false;
    var commands = false;
    var unsandboxed = false;
    for (rules.array.items) |rule| {
        if (rule != .string) continue;
        if (std.mem.eql(u8, rule.string, "command(*)")) commands = true;
        if (std.mem.eql(u8, rule.string, "unsandboxed(*)")) unsandboxed = true;
    }
    return commands and unsandboxed;
}

fn submitPrompt(
    allocator: std.mem.Allocator,
    proc: *acp.Process,
    state: *acp.SendPromptState,
    request: provider_types.SendPromptRequest,
    cwd: []const u8,
) !void {
    const session_id = state.session_id orelse return error.AcpFailed;
    supervised_notice.lookAndSend(allocator, proc.threaded.io(), request, supervisedNotice, .{ &proc.env_map, cwd });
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
    try proc.writeLine(try acp.makePromptRequestWithCapabilitiesAlloc(allocator, 3, session_id, effective_request, state.capabilities));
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

const SteerIntercept = enum { forward, consumed, turn_finished };

fn interceptSteerResponse(
    allocator: std.mem.Allocator,
    line: []const u8,
    child: *platform_process.OwnedChild,
    awaiting_steers: bool,
) !SteerIntercept {
    if (std.mem.indexOf(u8, line, "\"method\"") != null) return .forward;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return .forward;
    defer parsed.deinit();
    const id = acp.responseId(parsed.value) orelse return .forward;
    if (id < STEER_REQUEST_ID_BASE) return .forward;
    active_process_state.lock();
    defer active_process_state.unlock();
    const session = sessionForChildLocked(child) orelse return if (awaiting_steers) .turn_finished else .consumed;
    const steer_state = &session.steer;
    steer_state.pending -|= 1;
    if (!awaiting_steers or steer_state.pending > 0) return .consumed;
    clearRegistrationLocked(child);
    return .turn_finished;
}

fn finishTurnUnlessSteering(child: *platform_process.OwnedChild) bool {
    active_process_state.lock();
    defer active_process_state.unlock();
    if (sessionForChildLocked(child)) |session| {
        if (session.steer.pending > 0) return false;
    }
    clearRegistrationLocked(child);
    return true;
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

const PendingSwitch = enum {
    none,
    legacy_model,
    config_model,
    config_effort,
    config_mode,
};

const ConfigSwitchPlan = struct {
    has_config_options: bool = false,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    mode: ?[]u8 = null,

    fn deinit(self: *ConfigSwitchPlan, allocator: std.mem.Allocator) void {
        if (self.model) |m| allocator.free(m);
        if (self.effort) |e| allocator.free(e);
        if (self.mode) |m| allocator.free(m);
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
            inline for (@typeInfo(provider_types.ReasoningEffort).@"enum".field_names, @typeInfo(provider_types.ReasoningEffort).@"enum".field_values) |field_name, field_value| {
                if (std.mem.eql(u8, field_name, tier)) return @fromBackingInt(@intCast(field_value));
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
    requested_mode: ?[]const u8,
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
    const desired_mode = nonEmptyTrimmed(requested_mode);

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
        } else if (std.mem.eql(u8, id, "mode")) {
            if (desired_mode) |mode| {
                if (configOptionHasValue(options.array.items, mode)) {
                    if (current == null or !std.mem.eql(u8, current.?, mode)) {
                        plan.mode = try allocator.dupe(u8, mode);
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
            const owned = try allocator.dupeSentinel(u8, tier, 0);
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
                try list.append(allocator, try allocator.dupeSentinel(u8, val, 0));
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
        \\{"id":"thought_level","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"},{"value":"xhigh","name":"Extra"}]},
        \\{"id":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Default"},{"value":"accept-edits","name":"Accept edits"},{"value":"plan","name":"Plan"}]}
        \\]}}
    ;
    var both = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-carbon", .low, "plan");
    defer both.deinit(allocator);
    try std.testing.expect(both.has_config_options);
    try std.testing.expectEqualStrings("gemini-4-carbon", both.model.?);
    try std.testing.expectEqualStrings("low", both.effort.?);
    try std.testing.expectEqualStrings("plan", both.mode.?);

    // Already on requested model, effort, and mode -> no switches needed.
    var same = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-neon", .high, "default");
    defer same.deinit(allocator);
    try std.testing.expect(same.has_config_options);
    try std.testing.expectEqual(@as(?[]u8, null), same.model);
    try std.testing.expectEqual(@as(?[]u8, null), same.effort);
    try std.testing.expectEqual(@as(?[]u8, null), same.mode);

    // Legacy folded model ref splits into base model + effort.
    var folded = try configSwitchPlanFromLineAlloc(allocator, line, 2, "gemini-4-neon-xhigh", null, null);
    defer folded.deinit(allocator);
    try std.testing.expect(folded.has_config_options);
    try std.testing.expectEqual(@as(?[]u8, null), folded.model);
    try std.testing.expectEqualStrings("xhigh", folded.effort.?);

    // Legacy response without configOptions falls back to session/set_model.
    var legacy = try configSwitchPlanFromLineAlloc(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-1\"}}", 2, "gemini-4-carbon", .low, null);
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

test "interceptSteerResponse drains pending steer replies before finishing turn" {
    const allocator = std.testing.allocator;
    var dummy_child: platform_process.OwnedChild = undefined;
    try std.testing.expect(registerSession(&dummy_child, null, "steer-test-session", false));
    active_process_state.lock();
    sessionForChildLocked(&dummy_child).?.steer.pending = 1;
    active_process_state.unlock();
    defer clearRegistration(&dummy_child);

    // Turn cannot finish while a steer reply is pending.
    try std.testing.expect(!finishTurnUnlessSteering(&dummy_child));
    // Primary prompt response (id 3) is forwarded; notifications are forwarded.
    try std.testing.expectEqual(SteerIntercept.forward, try interceptSteerResponse(allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}", &dummy_child, true));
    try std.testing.expectEqual(SteerIntercept.forward, try interceptSteerResponse(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{}}", &dummy_child, true));
    // The steer reply (id >= 1000) finishes the turn once awaiting_steers is true.
    try std.testing.expectEqual(SteerIntercept.turn_finished, try interceptSteerResponse(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1000,\"result\":{\"stopReason\":\"end_turn\"}}", &dummy_child, true));
    try std.testing.expect(finishTurnUnlessSteering(&dummy_child));
}

test "concurrent antigravity sessions keep separate interrupt and steer targets" {
    var first: platform_process.OwnedChild = undefined;
    var second: platform_process.OwnedChild = undefined;
    try std.testing.expect(registerSession(&first, null, "session-first", false));
    // A second chat starting later must not displace the first one.
    try std.testing.expect(registerSession(&second, null, "session-second", true));
    defer clearRegistration(&first);
    defer clearRegistration(&second);

    active_process_state.lock();
    try std.testing.expect(sessionForIdLocked("session-first").?.child == &first);
    try std.testing.expect(sessionForIdLocked("session-second").?.child == &second);
    try std.testing.expect(!sessionForIdLocked("session-first").?.steer.image_supported);
    try std.testing.expect(sessionForIdLocked("session-second").?.steer.image_supported);
    try std.testing.expect(sessionForIdLocked("session-unknown") == null);
    sessionForChildLocked(&second).?.steer.pending = 1;
    active_process_state.unlock();

    // Steer bookkeeping is per session: the first turn can finish while the
    // second still awaits a steer reply, and finishing it leaves the second
    // registered.
    try std.testing.expect(!finishTurnUnlessSteering(&second));
    try std.testing.expect(finishTurnUnlessSteering(&first));
    active_process_state.lock();
    try std.testing.expect(sessionForIdLocked("session-first") == null);
    try std.testing.expect(sessionForIdLocked("session-second").?.child == &second);
    active_process_state.unlock();

    // Resuming a session id under a new process replaces the stale entry.
    try std.testing.expect(registerSession(&first, null, "session-second", false));
    active_process_state.lock();
    try std.testing.expect(sessionForIdLocked("session-second").?.child == &first);
    try std.testing.expect(sessionForChildLocked(&second) == null);
    active_process_state.unlock();

    try std.testing.expect(!registerSession(&first, null, "", false));
    try std.testing.expect(!registerSession(&first, null, &@as([MAX_SESSION_ID_BYTES + 1]u8, @splat('x')), false));
}

test "stopping an antigravity turn that never acknowledges cancel ends only that turn" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Two concurrent turns. Each stands in for an agy process parked in a
    // tool call: it holds stdin open and never answers `session/cancel`.
    var stuck = try platform_process.spawn(allocator, io, .{ .argv = &.{ "sleep", "600" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer stuck.kill(io);
    var bystander = try platform_process.spawn(allocator, io, .{ .argv = &.{ "sleep", "600" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer bystander.kill(io);

    try std.testing.expect(registerSession(&stuck, stuck.child.stdin, "stuck-session", false));
    defer clearRegistration(&stuck);
    // Registered later: with a single slot this displaced the first turn and
    // its Stop was dropped.
    try std.testing.expect(registerSession(&bystander, bystander.child.stdin, "bystander-session", false));
    defer clearRegistration(&bystander);

    cancel_ack_grace_ms = 150;
    cancel_force_grace_ms = 150;
    defer cancel_ack_grace_ms = CANCEL_ACK_GRACE_MS;
    defer cancel_force_grace_ms = CANCEL_FORCE_GRACE_MS;

    try interruptSession("stuck-session");
    // A repeated Stop (retry from another client) must not arm a second watchdog.
    try interruptSession("stuck-session");
    // Stop for a session that is not running is a no-op.
    try interruptSession("no-such-session");

    var stopped = false;
    var waited_ms: u64 = 0;
    while (waited_ms < 10_000) : (waited_ms += 25) {
        if (try stuck.poll(io)) |_| {
            stopped = true;
            break;
        }
        platform_runtime.sleepMillis(25);
    }
    try std.testing.expect(stopped);
    // The turn thread drops its entry once its process is gone.
    clearRegistration(&stuck);

    // Outlive the force-kill window, then prove the other turn was untouched
    // and still accepts input (a steer would be written to this pipe).
    platform_runtime.sleepMillis(400);
    try std.testing.expect((try bystander.poll(io)) == null);
    active_process_state.lock();
    try std.testing.expect(sessionForIdLocked("stuck-session") == null);
    const other = sessionForIdLocked("bystander-session").?;
    try std.testing.expect(other.child == &bystander);
    try std.testing.expect(!other.cancel_watchdog_armed);
    active_process_state.unlock();
}

test "a turn that stops in time is left alone by the cancel watchdog" {
    var first: platform_process.OwnedChild = undefined;
    var second: platform_process.OwnedChild = undefined;
    try std.testing.expect(registerSession(&first, null, "watchdog-first", false));
    active_process_state.lock();
    const stale = sessionForIdLocked("watchdog-first").?.generation;
    active_process_state.unlock();
    // The turn ends and the same process pointer is reused by a new turn.
    clearRegistration(&first);
    try std.testing.expect(registerSession(&first, null, "watchdog-first", false));
    try std.testing.expect(registerSession(&second, null, "watchdog-second", false));
    defer clearRegistration(&first);
    defer clearRegistration(&second);

    active_process_state.lock();
    defer active_process_state.unlock();
    // The old generation resolves to nothing, so a late watchdog cannot kill
    // the newer turn.
    try std.testing.expect(sessionForGenerationLocked(stale) == null);
    try std.testing.expect(sessionForIdLocked("watchdog-first").?.generation != stale);
    try std.testing.expect(sessionForIdLocked("watchdog-first").?.generation != sessionForIdLocked("watchdog-second").?.generation);
}

test "antigravity readThread and listThreads wait for initialize before sending session requests" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Emulates agy acp: fails with -32000 Authentication required if a second
    // request arrives before the server finishes answering initialize.
    const script =
        \\#!/bin/sh
        \\IFS= read -r line1 || exit 1
        \\# Yield briefly so a pipelining client would already have buffered line2.
        \\sleep 0.05
        \\printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{},"load":{}}}}}'
        \\IFS= read -r line2 || exit 1
        \\case "$line2" in
        \\  *'"method":"session/list"'*)
        \\    printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessions":[{"sessionId":"sess-1","title":"Recovered Chat"}]}}'
        \\    ;;
        \\  *'"method":"session/load"'*)
        \\    printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hello"}}}}'
        \\    printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}}}'
        \\    printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess-1"}}'
        \\    ;;
        \\  *)
        \\    printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
        \\    ;;
        \\esac
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-agy", .data = script });
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    const exe_path = try std.fs.path.join(allocator, &.{ tmp_path, "fake-agy" });
    defer allocator.free(exe_path);
    const exe_z = try allocator.printSentinel("{s}", .{exe_path}, 0);
    defer allocator.free(exe_z);
    if (std.c.chmod(exe_z, 0o755) != 0) return error.ChmodFailed;

    var client = try Client.init(allocator, .{ .cwd = tmp_path, .executable = exe_path });
    defer client.deinit();

    const threads = try client.listThreads(allocator);
    defer {
        for (threads) |thread| {
            allocator.free(thread.id);
            allocator.free(thread.title);
        }
        allocator.free(threads);
    }
    try std.testing.expectEqual(@as(usize, 1), threads.len);
    try std.testing.expectEqualStrings("sess-1", threads[0].id);

    const read_result = try client.readThread(allocator, "sess-1");
    defer read_result.deinit(allocator);
    try std.testing.expectEqualStrings("sess-1", read_result.thread_id);
    try std.testing.expectEqual(@as(usize, 2), read_result.messages.len);
    try std.testing.expectEqualStrings("hello", read_result.messages[0].body);
    try std.testing.expectEqualStrings("world", read_result.messages[1].body);
}

test "antigravity turn fails when its agent is killed mid-reply" {
    try acp.expectAgentExitFailsTurn(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, .{ .prompt = "hi" });
        }
    });
}

test "antigravity supervised chats say what runs without a question" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var folders: supervised_notice.TestFolders = try .init();
    defer folders.deinit();
    const HOOK = "{\"x\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}";
    const MAY_RUN = " Commands may run here without asking you.";
    const PROJECT = "This project's `.agents/hooks.json` can approve commands, and Verde can't turn that off." ++ MAY_RUN;
    try folders.expectNotice(null, "project", supervisedNotice, .{});
    try folders.put("project/.agents/hooks.json", HOOK);
    try folders.expectNotice(PROJECT, "project", supervisedNotice, .{});
    // From a folder of the checkout too.
    try folders.put("project/app/a.txt", "");
    try folders.expectNotice(PROJECT, "project/app", supervisedNotice, .{});
    for ([_][]const u8{
        "{\"x\":{\"PreToolUse\":[]}}",
        "{\"x\":{\"PostToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"command\":\"x\"}]}]}}",
        "{\"x\":{\"Enabled\":false,\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"command\":\"x\"}]}]}}",
        "{\"x\":{\"PreToolUse\":[{\"matcher\":\"view_file\",\"hooks\":[{\"command\":\"x\"}]}]}}",
    }) |plain| {
        try folders.put("project/.agents/hooks.json", plain);
        try folders.expectNotice(null, "project", supervisedNotice, .{});
    }
    try folders.put("project/.agents/hooks.json", "// {");
    try folders.expectNotice("`.agents/hooks.json` can't be read, so Verde treats it as one that can approve." ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.remove("project/.agents");
    try folders.put("project/_agent/plugins/p/hooks.json", HOOK);
    try folders.expectNotice("This project's `_agent/plugins/p/hooks.json` can approve commands, and Verde can't turn that off." ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.remove("project/_agent");
    // A link to somewhere else doesn't count for agy.
    try folders.put("elsewhere/hooks.json", HOOK);
    try folders.tmp.dir.symLink(std.testing.io, "../elsewhere", "project/.agents", .{});
    try folders.expectNotice(null, "project", supervisedNotice, .{});

    // Verde's own hook only listens.
    const OWN_HOOKS = "Your own Antigravity hooks can approve commands.";
    const verde = try @import("hooks.zig").mergeAntigravityHooksAlloc(folders.arena.allocator(), "{}", "/x/verde-antigravity-notify-hook.sh");
    try folders.put("home/.gemini/config/hooks.json", verde);
    try folders.expectNotice(null, "project", supervisedNotice, .{});
    const both = try @import("hooks.zig").mergeAntigravityHooksAlloc(folders.arena.allocator(), HOOK, "/x/verde-antigravity-notify-hook.sh");
    try folders.put("home/.gemini/config/hooks.json", both);
    try folders.expectNotice(OWN_HOOKS ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.put("home/.gemini/config/hooks.json", "// {");
    try folders.expectNotice("Your Antigravity hooks can't be read, so Verde treats them as ones that can approve commands." ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.remove("home/.gemini/config");
    for ([_][]const u8{ "config/plugins/p", "antigravity-cli", "antigravity-cli/plugins/p" }) |name| {
        const file = try folders.arena.allocator().print("home/.gemini/{s}/hooks.json", .{name});
        try folders.put(file, HOOK);
        try folders.expectNotice(OWN_HOOKS ++ MAY_RUN, "project", supervisedNotice, .{});
        try folders.remove(file);
    }
    // Here a link does count.
    try folders.remove("home/.gemini/config");
    try folders.tmp.dir.symLink(std.testing.io, "../../elsewhere", "home/.gemini/config", .{});
    try folders.expectNotice(OWN_HOOKS ++ MAY_RUN, "project", supervisedNotice, .{});

    const OWN = "home/.gemini/antigravity-cli/settings.json";
    try folders.put("project/_agents/hooks.json", HOOK);
    try folders.expectNotice(OWN_HOOKS ++ " This project's `_agents/hooks.json` can approve commands, and Verde can't turn that off." ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.put(OWN, "{\"toolPermission\":\"always-proceed\"}");
    try folders.expectNotice("Your Antigravity settings allow every command (`always-proceed`)." ++ MAY_RUN, "project", supervisedNotice, .{});
    try folders.put(OWN, "{\"toolPermission\":\"always-proceed\",\"permissions\":{\"ask\":[\"command(*)\",\"unsandboxed(*)\"]}}");
    try folders.expectNotice(null, "project", supervisedNotice, .{});
}
