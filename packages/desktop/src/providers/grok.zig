//! Grok provider harness backed by the Grok Build CLI ACP server
//! (`grok agent stdio`). Generic ACP transport/protocol machinery lives in
//! `acp.zig`; this module owns grok binary discovery, argv construction, the
//! explicit `authenticate` handshake grok requires before any session
//! request, and grok's model catalog, which it publishes in the initialize
//! response (`_meta.modelState`) rather than through ACP `configOptions`.

const std = @import("std");
const builtin = @import("builtin");
const acp = @import("acp.zig");
const grok_settings = @import("grok_settings.zig");
const grok_tool_hook = @import("grok_tool_hook.zig");
const supervised_notice = @import("supervised_notice.zig");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const process_env = @import("../platform/env.zig");
const provider_cli_version = @import("cli_version.zig");
const provider_mcp = @import("mcp.zig");
const provider_types = @import("types.zig");
const runtime_log = @import("../runtime/log.zig");

const log = std.log.scoped(.grok);

const DEFAULT_EXECUTABLE = "grok";
// The Grok Build installer places the binary here, which desktop launch
// environments often lack on PATH.
const INSTALL_FALLBACK_RELATIVE = ".grok/bin/grok";
/// grok 1.0.x advertises `promptCapabilities.image: false` yet its session
/// turn parses standard ACP `image` blocks and feeds them to the model
/// (verified live: a 512px block is described correctly; images under
/// grok's 512-pixel vision floor are dropped server-side without error).
/// Trust the observed behavior over the flag so screenshots reach Grok.
const GROK_ACCEPTS_IMAGES = true;
// Request ids outside the shared handlers' 1/2/3 sequence so their responses
// pass through `acp.handle*Line` untouched.
const AUTHENTICATE_REQUEST_ID: i64 = 10;
const SET_MODEL_REQUEST_ID: i64 = 11;
const HOOK_LIST_REQUEST_ID: i64 = 12;
const SESSION_CLOSE_REQUEST_ID: i64 = 15;

/// Auth probes spawn the full ACP agent; a wedged handshake must end before
/// the next readiness poll instead of piling up.
const AUTH_PROBE_DEADLINE_MS: u64 = 10_000;

/// The oldest version Verde's supervised chats are checked with.
const MIN_SUPERVISED_VERSION = "0.2.121";
/// The oldest one seen to go by Claude's names for Verde's tools; 1.0.0 doesn't.
const CLAUDE_TOOL_NAMES_VERSION = "1.0.52";

const ACP_HARNESS: acp.Harness = .{
    .cursor_extensions_enabled = true,
    .diagnostics_category = .grok_acp,
    .assistant_author = "Grok",
    .permission_default_title = "Grok permission request",
    .stream_thought_text = true,
};

/// Guards `active_sessions`. Its own single child slot is unused so concurrent
/// Grok turns each retain an independent Stop target.
var active_process_state: acp.ActiveProcessState = .{};

const MAX_ACTIVE_SESSIONS: usize = 32;
const MAX_SESSION_ID_BYTES: usize = 128;

const CANCEL_ACK_GRACE_MS: u64 = 8_000;
const CANCEL_FORCE_GRACE_MS: u64 = 3_000;
var cancel_ack_grace_ms: u64 = CANCEL_ACK_GRACE_MS;
var cancel_force_grace_ms: u64 = CANCEL_FORCE_GRACE_MS;
var next_session_generation: u64 = 1;

const ActiveSession = struct {
    child: *platform_process.OwnedChild,
    stdin: ?std.Io.File = null,
    session_id_buffer: [MAX_SESSION_ID_BYTES]u8 = undefined,
    session_id_len: usize = 0,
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
        var entry: ActiveSession = .{ .child = child, .stdin = stdin };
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
        log.warn("grok turn did not stop within {d} ms of cancel; terminating its process tree", .{cancel_ack_grace_ms});
        session.child.terminateTree();
    }
    platform_runtime.sleepMillis(cancel_force_grace_ms);
    active_process_state.lock();
    defer active_process_state.unlock();
    const session = sessionForGenerationLocked(generation) orelse return;
    log.warn("grok turn ignored terminate; force-killing its process tree", .{});
    session.child.forceTerminateTree();
}

const SpawnOptions = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    approval: Approval = .unset,

    /// `unset` is for processes that never run a turn.
    const Approval = enum { unset, ask, always_approve };
};

const ReasoningEffort = provider_types.ReasoningEffort;
const EffortSet = std.EnumSet(ReasoningEffort);

/// Reasoning efforts grok advertised per model (`_meta.reasoningEfforts` in
/// the initialize catalog), kept for the daemon's lifetime. Every handshake
/// refreshes it so a later turn can clamp `--reasoning-effort` before the
/// spawn; grok-4.5, for example, lists no xhigh tier.
const EffortCache = struct {
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.ArrayList(EffortCacheEntry) = .empty,
    /// grok's own current model (`modelState.currentModelId`), used when a
    /// thread defers to grok's selection.
    current_model: ?[]u8 = null,
};
const EffortCacheEntry = struct { model_id: []u8, efforts: EffortSet };
var effort_cache: EffortCache = .{};

fn parseEffort(value: []const u8) ?ReasoningEffort {
    if (std.mem.eql(u8, value, "low")) return .low;
    if (std.mem.eql(u8, value, "medium")) return .medium;
    if (std.mem.eql(u8, value, "high")) return .high;
    if (std.mem.eql(u8, value, "xhigh")) return .xhigh;
    if (std.mem.eql(u8, value, "max")) return .max;
    return null;
}

fn rememberModelEfforts(models: []const provider_types.ModelInfo, current_model: ?[]const u8) void {
    const allocator = std.heap.page_allocator;
    while (!effort_cache.mutex.tryLock()) std.atomic.spinLoopHint();
    defer effort_cache.mutex.unlock();
    for (models) |model| {
        const values = model.grok_effort_values orelse continue;
        var set: EffortSet = .empty;
        for (values) |value| {
            if (parseEffort(value)) |effort| set.insert(effort);
        }
        var found = false;
        for (effort_cache.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.model_id, model.model_id)) {
                entry.efforts = set;
                found = true;
                break;
            }
        }
        if (found) continue;
        const id = allocator.dupe(u8, model.model_id) catch continue;
        effort_cache.entries.append(allocator, .{ .model_id = id, .efforts = set }) catch allocator.free(id);
    }
    if (current_model) |id| {
        const copy = allocator.dupe(u8, id) catch return;
        if (effort_cache.current_model) |old| allocator.free(old);
        effort_cache.current_model = copy;
    }
}

/// Efforts the catalog listed for `model_id` (null: grok's current model);
/// null until a handshake has reported that model.
fn cachedModelEfforts(model_id: ?[]const u8) ?EffortSet {
    while (!effort_cache.mutex.tryLock()) std.atomic.spinLoopHint();
    defer effort_cache.mutex.unlock();
    const id = model_id orelse effort_cache.current_model orelse return null;
    for (effort_cache.entries.items) |entry| {
        if (std.mem.eql(u8, entry.model_id, id)) return entry.efforts;
    }
    return null;
}

/// Nearest tier the model supports: the request itself, else the highest
/// supported tier below it, else the lowest supported one. Unknown models
/// keep the request (`max` still becomes xhigh in reasoningEffortArg).
fn clampEffortForModel(efforts: ?EffortSet, requested: ReasoningEffort) ReasoningEffort {
    if (requested == .minimal) return clampEffortForModel(efforts, .low);
    const set = efforts orelse return requested;
    if (set.count() == 0 or set.contains(requested)) return requested;
    const tiers = [_]ReasoningEffort{ .low, .medium, .high, .xhigh, .max };
    var best: ?ReasoningEffort = null;
    for (tiers) |tier| {
        if (@backingInt(tier) > @backingInt(requested)) break;
        if (set.contains(tier)) best = tier;
    }
    if (best) |tier| return tier;
    for (tiers) |tier| {
        if (set.contains(tier)) return tier;
    }
    return requested;
}

// grok resolves `/name args` prompt text itself and streams the outcome as a
// normal turn, so this list only seeds the picker with its built-in commands
// (captured from `available_commands_update`); any other advertised command or
// skill still reaches grok through the unknown-command path in state.zig.
const GROK_SLASH_COMMANDS = [_]provider_types.ProviderSlashCommand{
    .{
        .id = .compact,
        .name = "/compact",
        .summary = "Compress the Grok conversation history to save context window.",
        .usage = "/compact [what to preserve]",
        .requires_thread = true,
    },
    .{
        .id = .custom,
        .name = "/context",
        .summary = "Show Grok context window usage and session stats.",
        .usage = "/context",
        .requires_thread = true,
    },
    .{
        .id = .custom,
        .name = "/session-info",
        .summary = "Show Grok session details (model, turns, context usage).",
        .usage = "/session-info",
        .requires_thread = true,
    },
    .{
        .id = .custom,
        .name = "/always-approve",
        .summary = "Toggle Grok always-approve mode (skip permission prompts).",
        .usage = "/always-approve on|off",
        .requires_thread = true,
        .destructive_or_sensitive = true,
    },
    .{
        .id = .custom,
        .name = "/feedback",
        .summary = "Send feedback about the current Grok session to xAI.",
        .usage = "/feedback <text>",
        .requires_thread = false,
    },
    .{
        .id = .review,
        .name = "/review",
        .summary = "Run a Grok reviewer subagent against local changes, a branch, or a PR.",
        .usage = "/review [--local | --branch <name> | --pr <number-or-url>]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/implement",
        .summary = "Run Grok's implement-review-fix loop with implementer and reviewer personas.",
        .usage = "/implement [--effort N] <description>",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/design",
        .summary = "Run Grok's design-doc writer/reviewer loop until consensus.",
        .usage = "/design <description>",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/deep-research",
        .summary = "Research with bounded parallel Grok agents and cross-checked evidence.",
        .usage = "/deep-research <query>",
        .requires_thread = false,
    },
    .{
        .id = .goal,
        .name = "/goal",
        .summary = "Set, manage, or check an autonomous Grok goal.",
        .usage = "/goal <objective> [--budget <tokens>] | status | pause | resume | clear",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/loop",
        .summary = "Run a prompt in Grok on a recurring interval.",
        .usage = "/loop [interval] <prompt>",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/workflow",
        .summary = "Launch a saved Grok workflow or manage a run.",
        .usage = "/workflow <name> [args] | pause|resume|stop|save [name]",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/plugins",
        .summary = "Manage Grok plugins.",
        .usage = "/plugins list | reload | trust <path> | add <path> | remove <path>",
        .requires_thread = false,
    },
    .{
        .id = .custom,
        .name = "/hooks-list",
        .summary = "Show hooks loaded in this Grok session.",
        .usage = "/hooks-list",
        .requires_thread = true,
    },
};

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return GROK_SLASH_COMMANDS[0..];
}

pub const Config = struct {
    executable: []const u8 = DEFAULT_EXECUTABLE,
    cwd: ?[]const u8 = null,
    // grok persists its own model selection per session; null defers to it.
    model: ?[]const u8 = null,
    /// Replaces the user's home folder.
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

    // Every grok command is a prompt turn: the agent parses the leading
    // `/name` server-side (session/slash_commands.rs) and answers through the
    // usual message chunks, so the collected reply becomes the transcript row.
    pub fn runSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
    ) !provider_types.RunSlashCommandResult {
        return acp.runSlashPrompt(self, allocator, request, "Grok", std.mem.trim(u8, request.raw_text, " \t\r\n"), "Done.");
    }

    // grok has no status subcommand; the ACP `authenticate` request is the
    // auth probe. It fails with a JSON-RPC error when `grok login` has never
    // cached a token, which the shared layer maps to AcpSignedOut.
    pub fn authState(self: *Client) !provider_types.AuthState {
        var proc = self.spawnAcp(self.allocator, .{}) catch |err| switch (err) {
            error.FileNotFound => return .unknown,
            else => return err,
        };
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        deadline.start() catch return .unknown;
        defer deadline.finish();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        var auth_info = authenticateWithInfo(&proc, &reader, null) catch |err| return switch (err) {
            error.AcpSignedOut => .signed_out,
            else => .unknown,
        };
        auth_info.deinit(self.allocator);
        return .signed_in;
    }

    /// Turn-free read of the account subscription tier (`_meta.subscription_tier`)
    /// from the ACP `authenticate` response (never starts a session or turn).
    pub fn readPlanTierAlloc(self: *Client, allocator: std.mem.Allocator) !?[]u8 {
        return self.readPlanTierAcp(allocator) catch |err| return mapAcpError(err);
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

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        _ = request;
        // Live probe on grok 1.0.106 confirmed that a second in-flight
        // `session/prompt` queues until the active turn finishes rather than
        // steering mid-turn; let Verde's own follow-up queue schedule it.
        return error.UnsupportedOperation;
    }

    fn readPlanTierAcp(self: *Client, allocator: std.mem.Allocator) !?[]u8 {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();
        var deadline: acp.ProcessDeadline = .{ .child = &proc.process, .deadline_ms = AUTH_PROBE_DEADLINE_MS };
        try deadline.start();
        defer deadline.finish();

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        var auth_info = try authenticateWithInfo(&proc, &reader, allocator);
        const tier = auth_info.subscription_tier;
        auth_info.subscription_tier = null;
        deadline.finish();
        proc.closeStdin() catch {};
        proc.stop();
        return tier;
    }

    // grok exits as soon as stdin reaches EOF, cancelling in-flight requests,
    // so unlike fx every exchange keeps stdin open until its answer arrives.
    fn listThreadsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        var state: acp.ListThreadsState = .{};
        errdefer state.deinit(allocator);

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        const capabilities = try authenticate(&proc, &reader);
        if (!capabilities.list_sessions) return error.UnsupportedOperation;
        state.saw_initialize = true;
        try proc.writeLine(try acp.makeSessionListRequestAlloc(allocator, 2, try self.cwdAbsoluteAlloc(allocator)));

        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleListThreadsLine(allocator, ACP_HARNESS, line, &state)) break;
        }

        try proc.closeStdin();
        proc.stop();
        const threads = try state.threads.toOwnedSlice(allocator);
        state.threads = .empty;
        return threads;
    }

    // grok publishes its model catalog (with per-model reasoning efforts) in
    // the initialize response, so discovery needs neither auth nor a session.
    fn listModelsAcp(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        var proc = try self.spawnAcp(allocator, .{});
        defer proc.deinit();

        try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));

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
                const models = try parseAvailableModelsAlloc(allocator, parsed.value);
                try proc.closeStdin();
                proc.stop();
                return models;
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

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        const capabilities = try authenticate(&proc, &reader);
        if (!capabilities.load_session) return error.UnsupportedOperation;
        state.saw_initialize = true;
        // grok already registers Verde's MCP server from its own global
        // config, so client-supplied servers stay empty to avoid a duplicate.
        try proc.writeLine(try acp.makeSessionLoadRequestAlloc(allocator, 2, thread_id, cwd, null));

        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (try acp.handleReadThreadLine(allocator, ACP_HARNESS, line, thread_id, &state)) break;
        }

        try proc.closeStdin();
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
        // grok 1.0.x+ advertises `mcpCapabilities.http: true`, overrides the
        // global `verde` entry by name without duplication, and forwards
        // `X-Verde-Caller` on both session/new and session/resume so
        // companions keep per-turn caller identity.
        var mcp_connection = if (provider_mcp.isInstalled(allocator, .grok))
            try provider_mcp.loadHttpConnection(allocator)
        else
            null;
        defer if (mcp_connection) |*connection| connection.deinit(allocator);
        const mcp_http: ?acp.McpHttpServer = if (mcp_connection) |connection| .{
            .url = connection.url,
            .authorization = connection.authorization,
            .client_name = "grok",
            .chat_key = provider_mcp.turnChatKey(),
        } else null;

        // `grok agent -m <id> --reasoning-effort <e> stdio` only shapes new
        // sessions; a loaded session restores its persisted model, so resumed
        // threads re-apply overrides through session/set_model below.
        // "default" is Verde's sentinel for deferring to grok's own selection.
        const requested_model = request.model orelse self.config.model;
        const model_arg = if (requested_model) |model|
            (if (std.mem.eql(u8, model, "default")) null else model)
        else
            null;
        // Clamp the effort to what the last handshake said this model
        // supports; the handshake below re-checks and corrects via
        // session/set_model when the cache was cold or stale.
        const cached_efforts = cachedModelEfforts(model_arg);
        const spawn_effort = if (request.reasoning_effort) |effort| clampEffortForModel(cached_efforts, effort) else null;
        const effort_arg = if (spawn_effort) |effort| reasoningEffortArg(effort, cached_efforts) else null;

        const approval: SpawnOptions.Approval = if (acp.shouldAutoApprovePermission(request)) .always_approve else .ask;
        var tool_hook: ?grok_tool_hook.Hook = if (approval == .ask) .create(allocator, request.thread_id) else null;
        defer if (tool_hook) |hook| hook.deinit(allocator);
        var proc = try self.spawnAcp(allocator, .{
            .model = model_arg,
            .effort = effort_arg,
            .approval = approval,
        });
        defer proc.deinit();
        defer clearRegistration(&proc.process);

        const cwd = try self.cwdAbsoluteAllocForRequest(allocator, request);
        defer allocator.free(cwd);

        var state: acp.SendPromptState = .{};
        defer state.deinit(allocator);
        // Model grok reports for the session (restored for loads, its own
        // default for new sessions when no -m override was given).
        var session_model: ?[]u8 = null;
        defer if (session_model) |model| allocator.free(model);

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = proc.process.child.stdout.?.reader(proc.threaded.io(), &read_buffer);
        const info = try authenticateWithInfo(&proc, &reader, null);
        if (approval == .ask) {
            if (!info.supports_supervised) return error.GrokTooOldForSupervised;
            // Before the session: a trusted project's own programs start with it.
            try grok_settings.checkProjectAsks(allocator, &proc.env_map, cwd, request);
        }
        const capabilities = info.capabilities;
        state.capabilities = capabilities;
        try proc.writeLine(try acp.makeTurnSessionRequestAlloc(allocator, 2, capabilities, .{
            .cwd = cwd,
            .additional_directories = request.workspace_roots,
            .session_id = request.thread_id,
            .mcp_http = mcp_http,
            .meta_context = if (tool_hook) |*hook| hook else null,
            .meta_with_context = if (tool_hook != null) grok_tool_hook.writeSessionMeta else null,
        }));

        var asked_for_hooks = false;
        while (try acp.takeLineAlloc(allocator, &reader)) |raw_line| {
            defer allocator.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (asked_for_hooks and !state.prompt_submitted) {
                if (try hookIsActive(allocator, line, tool_hook.?)) |active| {
                    try submitPrompt(allocator, &proc, request, &state, cwd, if (active) .hooked else info.tool_rules);
                    continue;
                }
            }
            // The session response reports the model in use; keep it so an
            // effort-only override or clamp can be applied via session/set_model.
            if (state.session_id == null and session_model == null) {
                session_model = try currentModelIdFromSessionResponseAlloc(allocator, line);
            }
            const action = try acp.handleSendPromptLine(allocator, ACP_HARNESS, line, request, &state, proc.process.child.stdin);
            switch (action) {
                // authenticate() already consumed the initialize response.
                .continue_reading, .initialized => {},
                .session_ready => {
                    if (state.session_id) |session_id| {
                        if (!registerSession(&proc.process, proc.process.child.stdin, session_id)) {
                            log.warn("grok turn is not interruptible: session registry full or id too long", .{});
                        }
                        if (request.on_thread_id) |on_thread_id| on_thread_id(request.stream_context, session_id);
                        if (request.on_turn_id) |on_turn_id| on_turn_id(request.stream_context, session_id);
                        // Loaded sessions restore their persisted model, so
                        // overrides are re-applied; any session gets a
                        // corrected effort when the fresh catalog shows the
                        // command-line tier is not one this model offers.
                        const session_model_id: ?[]const u8 = model_arg orelse session_model;
                        const session_efforts = cachedModelEfforts(session_model_id);
                        const settled_effort = if (request.reasoning_effort) |effort| clampEffortForModel(session_efforts, effort) else null;
                        const settled_effort_arg = if (settled_effort) |effort| reasoningEffortArg(effort, session_efforts) else null;
                        const effort_corrected = effort_arg != null and settled_effort_arg != null and !std.mem.eql(u8, effort_arg.?, settled_effort_arg.?);
                        const reapply_overrides = request.thread_id != null and (model_arg != null or effort_arg != null);
                        if (reapply_overrides or effort_corrected) {
                            if (session_model_id) |model| {
                                try proc.writeLine(try makeSetModelRequestAlloc(allocator, SET_MODEL_REQUEST_ID, session_id, model, settled_effort_arg));
                            }
                        }
                        // Whether the hook is there decides what the chat says.
                        if (tool_hook) |*hook| {
                            // Also for a slash command, which can begin a chat.
                            if (request.thread_id == null and !request.mid_task_reply) hook.keepFor(allocator, session_id);
                            try proc.writeLine(try grok_tool_hook.makeListRequestAlloc(allocator, HOOK_LIST_REQUEST_ID, session_id));
                            asked_for_hooks = true;
                        } else try submitPrompt(allocator, &proc, request, &state, cwd, info.tool_rules);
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

    fn spawnAcp(self: *Client, allocator: std.mem.Allocator, options: SpawnOptions) !acp.Process {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        errdefer env_map.deinit();
        if (self.config.home) |home| {
            try env_map.put("HOME", home);
            _ = env_map.swapRemove("GROK_HOME");
        }
        // Checked at every start, so a changed setting counts from the next turn.
        if (options.approval == .ask) try grok_settings.checkSettingsAsk(allocator, &env_map, self.config.cwd);
        const executable = try resolveGrokExecutableAlloc(allocator, &env_map, self.config.executable);
        errdefer allocator.free(executable);

        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        var argv_storage: [11][]const u8 = undefined;
        const argv = buildArgv(&argv_storage, executable, options);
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

/// Says what this supervised turn won't ask about, and sends the message.
fn submitPrompt(allocator: std.mem.Allocator, proc: *acp.Process, request: provider_types.SendPromptRequest, state: *acp.SendPromptState, cwd: []const u8, tool_rules: grok_settings.ToolRules) !void {
    var prompt_caps = state.capabilities;
    prompt_caps.image = GROK_ACCEPTS_IMAGES or state.capabilities.image;
    supervised_notice.lookAndSend(allocator, proc.threaded.io(), request, grok_settings.supervisedNotice, .{ &proc.env_map, cwd, tool_rules });
    try proc.writeLine(try acp.makePromptRequestWithCapabilitiesAlloc(allocator, 3, state.session_id.?, request, prompt_caps));
    state.prompt_submitted = true;
}

/// Null when `line` isn't the answer to `HOOK_LIST_REQUEST_ID`.
fn hookIsActive(allocator: std.mem.Allocator, line: []const u8, hook: grok_tool_hook.Hook) !?bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    if (acp.responseId(parsed.value) != HOOK_LIST_REQUEST_ID) return null;
    return hook.isActive(parsed.value);
}

pub fn shutdownOwnedServer() void {
    active_process_state.lock();
    defer active_process_state.unlock();
    for (&active_sessions) |*slot| {
        if (slot.*) |*session| session.child.terminateTree();
    }
}

fn closeSessionBestEffort(allocator: std.mem.Allocator, proc: *acp.Process, session_id: []const u8) void {
    const req = acp.makeSessionCloseRequestAlloc(allocator, SESSION_CLOSE_REQUEST_ID, session_id) catch return;
    proc.writeLine(req) catch {};
}

/// Maps provider-neutral ACP errors to Grok error names so user-facing error
/// messaging can address grok specifically (e.g. suggest `grok login`).
fn mapAcpError(err: anyerror) anyerror {
    return switch (err) {
        error.AcpFailed => error.GrokAcpFailed,
        error.AcpSignedOut => error.GrokSignedOut,
        error.AcpMessageTooLarge => error.GrokAcpMessageTooLarge,
        error.AcpAttachmentsUnsupported => error.GrokAttachmentsUnsupported,
        else => err,
    };
}

// The model/effort/always-approve/no-leader flags belong to `grok agent`, ahead of the
// `stdio` subcommand; `--permission-mode` belongs to `grok` itself.
fn buildArgv(storage: *[11][]const u8, executable: []const u8, options: SpawnOptions) []const []const u8 {
    var len: usize = 0;
    storage[len] = executable;
    len += 1;
    storage[len] = "--no-auto-update";
    len += 1;
    // A supervised turn states its permission mode on every start and resume.
    if (options.approval == .ask) {
        storage[len] = "--permission-mode";
        storage[len + 1] = "default";
        len += 2;
    }
    storage[len] = "agent";
    len += 1;
    // A supervised turn runs in its own process, whatever the user's config
    // says about sharing one between Grok clients.
    if (options.approval == .ask) {
        storage[len] = "--no-leader";
        len += 1;
    }
    if (options.approval == .always_approve) {
        storage[len] = "--always-approve";
        len += 1;
    }
    if (options.model) |model| {
        storage[len] = "--model";
        storage[len + 1] = model;
        len += 2;
    }
    if (options.effort) |effort| {
        storage[len] = "--reasoning-effort";
        storage[len + 1] = effort;
        len += 2;
    }
    storage[len] = "stdio";
    len += 1;
    return storage[0..len];
}

/// Maps Verde's reasoning effort to Grok's CLI/ACP string. Grok 1.x models top
/// out at `xhigh`, while unified 2.x third-party models may advertise `max`;
/// pass `"max"` only when the catalog explicitly advertised it.
fn reasoningEffortArg(effort: provider_types.ReasoningEffort, supported: ?EffortSet) []const u8 {
    return switch (effort) {
        .minimal, .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max, .ultra, .persistent => if (supported) |set| (if (set.contains(.max)) "max" else "xhigh") else "xhigh",
    };
}

const AuthInfo = struct {
    capabilities: acp.Capabilities = .{},
    subscription_tier: ?[]u8 = null,
    supports_supervised: bool = true,
    /// How far the person's rules reach Verde's tools without the hook.
    tool_rules: grok_settings.ToolRules = .claude_names_too,

    fn deinit(self: *AuthInfo, allocator: std.mem.Allocator) void {
        if (self.subscription_tier) |tier| allocator.free(tier);
        self.subscription_tier = null;
    }
};

/// Negotiates authentication before any session request; keep the same reader
/// so buffered notifications are not discarded between handshake and session.
fn authenticate(proc: *acp.Process, reader: anytype) !acp.Capabilities {
    const info = try authenticateWithInfo(proc, reader, null);
    return info.capabilities;
}

fn authenticateWithInfo(proc: *acp.Process, reader: anytype, tier_allocator: ?std.mem.Allocator) !AuthInfo {
    const allocator = proc.allocator;
    try proc.writeLine(try acp.makeInitializeRequestAlloc(allocator, 1));
    var capabilities: acp.Capabilities = .{};
    var supports_supervised = true;
    var tool_rules: grok_settings.ToolRules = .claude_names_too;
    var auth_sent = false;
    while (try acp.takeLineAlloc(allocator, reader)) |line| {
        defer allocator.free(line);
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        try acp.failIfJsonRpcError(ACP_HARNESS, parsed.value);
        const id = acp.responseId(parsed.value) orelse continue;
        if (id == 1 and !auth_sent) {
            capabilities = acp.parseCapabilities(parsed.value);
            supports_supervised = supportsSupervised(parsed.value);
            if (!isAtLeast(parsed.value, CLAUDE_TOOL_NAMES_VERSION)) tool_rules = .grok_names;
            // Also refresh the per-model effort cache and the live slash
            // command list; a missing catalog is not an authentication failure.
            if (parseAvailableModelsAlloc(allocator, parsed.value)) |models| {
                provider_types.freeModelInfos(allocator, models);
            } else |_| {}
            acp.rememberAvailableCommandsFromInitialize(ACP_HARNESS.diagnostics_category, parsed.value);
            const key = proc.env_map.get("XAI_API_KEY") orelse "";
            const method = try selectAuthMethod(parsed.value, key.len > 0);
            try proc.writeLine(try makeAuthenticateRequestAlloc(allocator, AUTHENTICATE_REQUEST_ID, method));
            auth_sent = true;
        } else if (id == AUTHENTICATE_REQUEST_ID and auth_sent) {
            const tier = if (tier_allocator) |ta| try parseSubscriptionTierAlloc(ta, parsed.value) else null;
            return .{ .capabilities = capabilities, .subscription_tier = tier, .supports_supervised = supports_supervised, .tool_rules = tool_rules };
        }
    }
    return error.AcpFailed;
}

/// Whether the version in the `initialize` response is new enough for
/// supervised chats. Every known release reports one; an unreadable version
/// counts as new enough, so a changed format does not stop every chat.
fn supportsSupervised(value: std.json.Value) bool {
    return isAtLeast(value, MIN_SUPERVISED_VERSION);
}

fn isAtLeast(value: std.json.Value, wanted: []const u8) bool {
    const result = acp.getObjectField(value, "result") orelse return true;
    const meta = acp.getObjectField(result, "_meta") orelse return true;
    const version = acp.getOptionalObjectString(meta, "agentVersion") orelse return true;
    return (provider_cli_version.compareInstalled(version, wanted) orelse return true) != .lt;
}

/// Extracts `result._meta.subscription_tier` from the Grok `authenticate` response.
fn parseSubscriptionTierAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const result = acp.getObjectField(value, "result") orelse return null;
    const meta = acp.getObjectField(result, "_meta") orelse return null;
    const raw = acp.getOptionalObjectString(meta, "subscription_tier") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

fn selectAuthMethod(value: std.json.Value, has_api_key: bool) ![]const u8 {
    const result = acp.getObjectField(value, "result") orelse return error.AcpFailed;
    const methods = acp.getObjectField(result, "authMethods") orelse return error.AcpSignedOut;
    if (methods != .array) return error.AcpSignedOut;
    var cached = false;
    for (methods.array.items) |method| {
        const id = acp.getOptionalObjectString(method, "id") orelse continue;
        if (has_api_key and std.mem.eql(u8, id, "xai.api_key")) return "xai.api_key";
        if (std.mem.eql(u8, id, "cached_token")) cached = true;
    }
    return if (cached) "cached_token" else error.AcpSignedOut;
}

fn makeAuthenticateRequestAlloc(allocator: std.mem.Allocator, id: i64, method: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, "authenticate");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("methodId");
    try stringify.write(method);
    try stringify.objectField("_meta");
    try stringify.write(.{ .headless = true });
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

// grok's session/set_model accepts an extension `reasoningEffort` alongside
// the standard `modelId`. grok also exposes `model`/`reasoning_effort` as ACP
// configOptions, but set_model applies both in one request.
fn makeSetModelRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    model_id: []const u8,
    effort_arg: ?[]const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, "session/set_model");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("sessionId");
    try stringify.write(session_id);
    try stringify.objectField("modelId");
    try stringify.write(model_id);
    if (effort_arg) |effort| {
        try stringify.objectField("reasoningEffort");
        try stringify.write(effort);
    }
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

fn writeJsonRpcHead(stringify: *std.json.Stringify, id: i64, method: []const u8) !void {
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("method");
    try stringify.write(method);
}

// Extracts `result.models.currentModelId` from the id-2 session/new or
// session/load response line; null for any other line.
fn currentModelIdFromSessionResponseAlloc(allocator: std.mem.Allocator, line: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const id = acp.responseId(parsed.value) orelse return null;
    if (id != 2) return null;
    const result = acp.getObjectField(parsed.value, "result") orelse return null;
    const models = acp.getObjectField(result, "models") orelse return null;
    const current = acp.getOptionalObjectString(models, "currentModelId") orelse return null;
    return try allocator.dupe(u8, current);
}

// Parses the model catalog from an initialize response
// (`result._meta.modelState.availableModels`) or a session response
// (`result.models.availableModels`): entries carry {modelId, name}.
fn parseAvailableModelsAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]provider_types.ModelInfo {
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }

    const result = acp.getObjectField(value, "result") orelse return error.AcpFailed;
    const model_state = acp.getObjectField(result, "models") orelse blk: {
        const meta = acp.getObjectField(result, "_meta") orelse return error.AcpFailed;
        break :blk acp.getObjectField(meta, "modelState") orelse return error.AcpFailed;
    };
    const entries = acp.getObjectField(model_state, "availableModels") orelse return error.AcpFailed;
    if (entries != .array) return error.AcpFailed;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const id = acp.getOptionalObjectString(entry, "modelId") orelse continue;
        const name = acp.getOptionalObjectString(entry, "name") orelse id;
        const description = acp.getOptionalObjectString(entry, "description");
        const owned_description: ?[]const u8 = if (description) |text| try allocator.dupe(u8, text) else null;
        errdefer if (owned_description) |text| allocator.free(text);
        const efforts = try parseModelEffortsAlloc(allocator, entry);
        errdefer if (efforts) |values| {
            for (values) |effort_value| allocator.free(effort_value);
            allocator.free(values);
        };
        try models.append(allocator, .{
            .provider_id = try allocator.dupe(u8, "grok"),
            .provider_name = try allocator.dupe(u8, "Grok Build"),
            .model_id = try allocator.dupe(u8, id),
            .model_name = try allocator.dupe(u8, name),
            .description = owned_description,
            .reasoning_supported = efforts != null,
            .grok_effort_values = efforts,
        });
    }
    if (models.items.len == 0) return error.AcpFailed;
    rememberModelEfforts(models.items, acp.getOptionalObjectString(model_state, "currentModelId"));
    return models.toOwnedSlice(allocator);
}

// `_meta.reasoningEfforts` is a list of {id, value, label, default} rows in
// grok's own order (highest first); the GUI orders them itself.
fn parseModelEffortsAlloc(allocator: std.mem.Allocator, entry: std.json.Value) !?[][:0]const u8 {
    const meta = acp.getObjectField(entry, "_meta") orelse return null;
    const efforts = acp.getObjectField(meta, "reasoningEfforts") orelse return null;
    if (efforts != .array or efforts.array.items.len == 0) return null;
    var values: std.ArrayList([:0]const u8) = .empty;
    errdefer {
        for (values.items) |value| allocator.free(value);
        values.deinit(allocator);
    }
    for (efforts.array.items) |effort| {
        const value = acp.getOptionalObjectString(effort, "value") orelse acp.getOptionalObjectString(effort, "id") orelse continue;
        if (parseEffort(value) == null) continue;
        try values.append(allocator, try allocator.dupeSentinel(u8, value, 0));
    }
    if (values.items.len == 0) {
        values.deinit(allocator);
        return null;
    }
    return try values.toOwnedSlice(allocator);
}

fn resolveGrokExecutableAlloc(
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

    runtime_log.diagnostic("grok CLI not found; install Grok Build (https://docs.x.ai/build/overview#install), ensure `grok` is on PATH, then run `grok login`.", .{});
    return error.FileNotFound;
}

test "sendPrompt maps grok authorization failures to GrokSignedOut" {
    // grok answers session/new with this exact error when `grok login` has
    // not cached a token; the public API must surface it as a sign-in error.
    var state: acp.SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{ .prompt = "hello" };
    const line =
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"AuthorizationRequired: run `grok login` or authenticate"}}
    ;
    const result = acp.handleSendPromptLine(std.testing.allocator, ACP_HARNESS, line, request, &state, null);
    try std.testing.expectError(error.GrokSignedOut, mapAcpErrorResult(result));
}

fn mapAcpErrorResult(result: anytype) !void {
    _ = result catch |err| return mapAcpError(err);
}

test "Grok authentication negotiates advertised methods with API key preference" {
    const allocator = std.testing.allocator;
    var init = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"result":{"authMethods":[{"id":"cached_token"},{"id":"xai.api_key"}]}}
    , .{});
    defer init.deinit();
    try std.testing.expectEqualStrings("xai.api_key", try selectAuthMethod(init.value, true));
    try std.testing.expectEqualStrings("cached_token", try selectAuthMethod(init.value, false));
    var key_only = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"result":{"authMethods":[{"id":"xai.api_key"}]}}
    , .{});
    defer key_only.deinit();
    try std.testing.expectError(error.AcpSignedOut, selectAuthMethod(key_only.value, false));
    try std.testing.expectEqualStrings("xai.api_key", try selectAuthMethod(key_only.value, true));
}

test "parseAvailableModelsAlloc keeps per-model reasoning efforts and clamps requests" {
    const payload =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"_meta":{"modelState":{"currentModelId":"grok-4.5","availableModels":[
        \\{"modelId":"grok-4.6","name":"Grok 4.6","_meta":{"supportsReasoningEffort":true,"reasoningEfforts":[
        \\{"id":"xhigh","value":"xhigh","label":"Extra High Effort","default":false},{"id":"high","value":"high","default":true},
        \\{"id":"medium","value":"medium"},{"id":"low","value":"low"}]}},
        \\{"modelId":"grok-4.5","name":"Grok 4.5","_meta":{"reasoningEfforts":[{"id":"high","value":"high"},{"id":"medium","value":"medium"},{"id":"low","value":"low"}]}},
        \\{"modelId":"grok-mini","name":"Grok Mini"}]}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();
    const models = try parseAvailableModelsAlloc(std.testing.allocator, parsed.value);
    defer provider_types.freeModelInfos(std.testing.allocator, models);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqual(@as(usize, 4), models[0].grok_effort_values.?.len);
    try std.testing.expectEqualStrings("xhigh", models[0].grok_effort_values.?[0]);
    try std.testing.expectEqual(@as(usize, 3), models[1].grok_effort_values.?.len);
    try std.testing.expect(models[2].grok_effort_values == null);

    // The parse refreshed the daemon-wide cache.
    try std.testing.expect(cachedModelEfforts("grok-4.6").?.contains(.xhigh));
    try std.testing.expect(!cachedModelEfforts("grok-4.5").?.contains(.xhigh));
    // null model = grok's current model (grok-4.5 here).
    try std.testing.expect(!cachedModelEfforts(null).?.contains(.xhigh));
    try std.testing.expect(cachedModelEfforts("grok-mini") == null);

    try std.testing.expectEqual(ReasoningEffort.high, clampEffortForModel(cachedModelEfforts("grok-4.5"), .xhigh));
    try std.testing.expectEqual(ReasoningEffort.high, clampEffortForModel(cachedModelEfforts("grok-4.5"), .max));
    try std.testing.expectEqual(ReasoningEffort.xhigh, clampEffortForModel(cachedModelEfforts("grok-4.6"), .max));
    try std.testing.expectEqual(ReasoningEffort.low, clampEffortForModel(cachedModelEfforts("grok-4.6"), .low));
    try std.testing.expectEqual(ReasoningEffort.low, clampEffortForModel(cachedModelEfforts("grok-4.6"), .minimal));
    // Unknown models keep the request.
    try std.testing.expectEqual(ReasoningEffort.xhigh, clampEffortForModel(cachedModelEfforts("grok-mini"), .xhigh));
    var high_only: EffortSet = .empty;
    high_only.insert(.high);
    try std.testing.expectEqual(ReasoningEffort.high, clampEffortForModel(high_only, .low));
}

test "grok buildArgv passes --always-approve in Full Access and supports max effort when advertised" {
    var storage: [11][]const u8 = undefined;
    const full = buildArgv(&storage, "grok", .{ .model = "grok-4.7", .effort = "high", .approval = .always_approve });
    try std.testing.expectEqual(@as(usize, 9), full.len);
    try std.testing.expectEqualStrings("--always-approve", full[3]);
    try std.testing.expectEqualStrings("--model", full[4]);
    try std.testing.expectEqualStrings("grok-4.7", full[5]);
    try std.testing.expectEqualStrings("--reasoning-effort", full[6]);
    try std.testing.expectEqualStrings("high", full[7]);
    try std.testing.expectEqualStrings("stdio", full[8]);

    const plain = buildArgv(&storage, "grok", .{});
    try std.testing.expectEqual(@as(usize, 4), plain.len);
    try std.testing.expectEqualStrings("stdio", plain[3]);

    var with_max: EffortSet = .empty;
    with_max.insert(.max);
    try std.testing.expectEqualStrings("max", reasoningEffortArg(.max, with_max));
    try std.testing.expectEqualStrings("xhigh", reasoningEffortArg(.max, null));
    var without_max: EffortSet = .empty;
    without_max.insert(.xhigh);
    try std.testing.expectEqualStrings("xhigh", reasoningEffortArg(.max, without_max));
}

test "grok buildArgv gives a supervised turn its permission mode and its own process" {
    var storage: [11][]const u8 = undefined;
    const argv = buildArgv(&storage, "grok", .{ .model = "grok-4.7", .effort = "high", .approval = .ask });
    const expected = [_][]const u8{ "grok", "--no-auto-update", "--permission-mode", "default", "agent", "--no-leader", "--model", "grok-4.7", "--reasoning-effort", "high", "stdio" };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a supervised Grok gets Verde's hook, and the chat names rules only where it isn't active" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const chat_temp = @import("chat_temp.zig");
    const Chat = struct {
        var notices: usize = 0;
        fn event(_: ?*anyopaque, update: provider_types.StreamEvent) void {
            if (update != .supervised_notice) return;
            notices += 1;
            std.testing.expectEqualStrings("Your Grok settings allow Verde's tools (`MCPTool` in `~/.grok/config.toml`), so Grok doesn't ask before it uses those tools here. Remove that entry to be asked again.", update.supervised_notice.body) catch {
                notices += 100;
            };
        }
    };
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "{\"hooks\":[{\"sourceDir\":\"'\"$plugin\"'/hooks\",\"disabled\":false}]}", "2.0.25", 0 },
        // Switched off by a company's settings, or a version without plugin hooks.
        .{ "{\"hooks\":[{\"sourceDir\":\"'\"$plugin\"'/hooks\",\"disabled\":true}]}", "2.0.25", 1 },
        .{ "{\"hooks\":[]}", "0.2.121", 1 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const agent = try allocator.print(
            \\#!/bin/sh
            \\cd "$(dirname "$0")"
            \\echo "$*" >> log
            \\while read -r line; do
            \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
            \\  printf '%s\n' "$line" | sed -n 's/.*"method":"\([^"]*\)".*/\1/p' >> log
            \\  case "$line" in
            \\  *'"initialize"'*) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"authMethods":[{{"id":"cached_token"}}],"agentCapabilities":{{"loadSession":true}},"_meta":{{"agentVersion":"{s}"}}}}}}\n' "$id" ;;
            \\  *'"session/'[nl]*) plugin=$(printf '%s' "$line" | sed -n 's/.*"_meta":{{"pluginDirs":\["\([^"]*\)"\]}}.*/\1/p')
            \\    [ -f "$plugin/hooks/hooks.json" ] && echo "$plugin" >> folders
            \\    printf '{{"jsonrpc":"2.0","id":%s,"result":{{"sessionId":"s-1"}}}}\n' "$id" ;;
            \\  *'hooks/list"'*) printf '{{"jsonrpc":"2.0","method":"session/update","params":{{}}}}\n'
            \\    printf '%s\n' '{{"jsonrpc":"2.0","id":12,"result":{{"result":{s}}}}}' ;;
            \\  *) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"end_turn"}}}}\n' "$id" ;;
            \\  esac
            \\done
            \\
        , .{ case[1], case[0] });
        defer allocator.free(agent);
        const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir, agent);
        defer allocator.free(executable);
        const dir = std.fs.path.dirname(executable).?;
        try tmp.dir.createDirPath(std.testing.io, ".grok");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".grok/config.toml", .data = "[permission]\nallow = [\"MCPTool\"]\n" });
        const folders = try std.fs.path.join(allocator, &.{ dir, "chat-tmp" });
        defer allocator.free(folders);
        chat_temp.test_base = folders;
        defer chat_temp.test_base = null;
        var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .home = dir });
        defer client.deinit();
        Chat.notices = 0;
        for ([_]struct { ?[]const u8, provider_types.ApprovalPolicy }{ .{ null, .on_request }, .{ "s-1", .on_request }, .{ "s-1", .never } }) |turn| {
            const reply = try client.sendPrompt(allocator, .{ .prompt = "hi", .thread_id = turn[0], .approval_policy = turn[1], .on_stream_event = Chat.event });
            allocator.free(reply.thread_id);
            allocator.free(reply.reply_text);
        }
        try std.testing.expectEqual(2 * case[2], Chat.notices);
        const log_text = try tmp.dir.readFileAlloc(std.testing.io, "log", allocator, .limited(4096));
        defer allocator.free(log_text);
        try std.testing.expectEqualStrings(
            \\--no-auto-update --permission-mode default agent --no-leader stdio
            \\initialize
            \\authenticate
            \\session/new
            \\_x.ai/hooks/list
            \\session/prompt
            \\--no-auto-update --permission-mode default agent --no-leader stdio
            \\initialize
            \\authenticate
            \\session/load
            \\_x.ai/hooks/list
            \\session/prompt
            \\--no-auto-update agent --always-approve stdio
            \\initialize
            \\authenticate
            \\session/load
            \\session/prompt
            \\
        , log_text);
        // The chat has one folder, with the hook in it only during its turns.
        const seen = try tmp.dir.readFileAlloc(std.testing.io, "folders", allocator, .limited(4096));
        defer allocator.free(seen);
        var lines = std.mem.tokenizeScalar(u8, seen, '\n');
        const first = lines.next().?;
        try std.testing.expectEqualStrings(first, lines.next().?);
        try std.testing.expect(lines.next() == null);
        var folder = try std.Io.Dir.cwd().openDir(std.testing.io, first, .{ .iterate = true });
        defer folder.close(std.testing.io);
        var entries = folder.iterate();
        try std.testing.expect(try entries.next(std.testing.io) == null);
    }
}

test "a chat that begins with a slash command keeps the folder of Verde's hook" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const chat_temp = @import("chat_temp.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Notes the plugin folder of each session, if the hook is in it.
    const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir,
        \\#!/bin/sh
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"initialize"'*) result='{"authMethods":[{"id":"cached_token"}],"agentCapabilities":{"loadSession":true},"_meta":{"agentVersion":"2.0.25"}}' ;;
        \\  *'"session/'[nl]*) plugin=$(printf '%s' "$line" | sed -n 's/.*"pluginDirs":\["\([^"]*\)"\].*/\1/p')
        \\    [ -f "$plugin/hooks/hooks.json" ] && echo "$plugin" >> "$(dirname "$0")/folders"
        \\    result='{"sessionId":"s-1"}' ;;
        \\  *) result='{"stopReason":"end_turn"}' ;;
        \\  esac
        \\  [ -z "$id" ] || printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$result"
        \\done
        \\
    );
    defer allocator.free(executable);
    const dir = std.fs.path.dirname(executable).?;
    const base = try std.fs.path.join(allocator, &.{ dir, "chat-tmp" });
    defer allocator.free(base);
    chat_temp.test_base = base;
    defer chat_temp.test_base = null;
    var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .home = dir });
    defer client.deinit();

    const command = try client.runSlashCommand(allocator, .{ .thread_id = null, .command = .review, .raw_text = "/review", .args = "", .supervised = true });
    defer command.deinit(allocator);
    const message = try client.sendPrompt(allocator, .{ .prompt = "hi", .thread_id = command.thread_id.?, .approval_policy = .on_request });
    allocator.free(message.thread_id);
    allocator.free(message.reply_text);
    // A side answer's conversation isn't continued, so it leaves nothing.
    const aside = try client.sendPrompt(allocator, .{ .prompt = "hi", .approval_policy = .on_request, .mid_task_reply = true });
    allocator.free(aside.thread_id);
    allocator.free(aside.reply_text);

    const seen = try tmp.dir.readFileAlloc(std.testing.io, "folders", allocator, .limited(4096));
    defer allocator.free(seen);
    var lines = std.mem.tokenizeScalar(u8, seen, '\n');
    const first = lines.next().?;
    try std.testing.expectEqualStrings(first, lines.next().?);
    try std.testing.expect(!std.mem.eql(u8, first, lines.next().?));
    try std.testing.expect(lines.next() == null);
    var left = try std.Io.Dir.cwd().openDir(std.testing.io, base, .{ .iterate = true });
    defer left.close(std.testing.io);
    var entries = left.iterate();
    try std.testing.expectEqualStrings(std.fs.path.basename(std.fs.path.dirname(first).?), (try entries.next(std.testing.io)).?.name);
    try std.testing.expect(try entries.next(std.testing.io) == null);
}

test "grok supervised turns need a recent enough version" {
    const allocator = std.testing.allocator;
    for ([_]struct { []const u8, bool }{
        .{ "0.1.202", false }, .{ "0.2.120", false }, .{ "0.2.121", true }, .{ "1.0.116", true }, .{ "2.0.25", true }, .{ "", true },
    }) |case| {
        const raw = try allocator.print("{{\"id\":1,\"result\":{{\"_meta\":{{\"agentVersion\":\"{s}\"}}}}}}", .{case[0]});
        defer allocator.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case[1], supportsSupervised(parsed.value));
    }
}

test "grok parses subscription_tier and model description" {
    const allocator = std.testing.allocator;
    var auth_resp = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"jsonrpc":"2.0","id":10,"result":{"_meta":{"subscription_tier":"SuperGrok","auth_mode":"Oidc"}}}
    , .{});
    defer auth_resp.deinit();
    const tier = (try parseSubscriptionTierAlloc(allocator, auth_resp.value)).?;
    defer allocator.free(tier);
    try std.testing.expectEqualStrings("SuperGrok", tier);

    var cat = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"_meta":{"modelState":{"currentModelId":"grok-4.7","availableModels":[
        \\{"modelId":"grok-4.7","name":"Grok 4.7","description":"SpaceXAI's latest frontier model","_meta":{"reasoningEfforts":[{"value":"high"}]}}]}}}}
    , .{});
    defer cat.deinit();
    const models = try parseAvailableModelsAlloc(allocator, cat.value);
    defer provider_types.freeModelInfos(allocator, models);
    try std.testing.expectEqualStrings("Grok Build", models[0].provider_name);
    try std.testing.expectEqualStrings("SpaceXAI's latest frontier model", models[0].description.?);
    try std.testing.expect(models[0].reasoning_supported);
}

test "grok concurrent session registry tracks independent turns" {
    var first: platform_process.OwnedChild = undefined;
    var second: platform_process.OwnedChild = undefined;
    try std.testing.expect(registerSession(&first, null, "grok-s1"));
    try std.testing.expect(registerSession(&second, null, "grok-s2"));
    defer clearRegistration(&first);
    defer clearRegistration(&second);

    active_process_state.lock();
    defer active_process_state.unlock();
    try std.testing.expectEqual(&first, sessionForIdLocked("grok-s1").?.child);
    try std.testing.expectEqual(&second, sessionForIdLocked("grok-s2").?.child);
    try std.testing.expect(sessionForIdLocked("grok-s1").?.generation != sessionForIdLocked("grok-s2").?.generation);
}

test "grok supervised turns on an old version ask for an update, full access runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Answers like an old release, and notes how each process was started and
    // each session it opens, before the answer: after the last one it is stopped.
    const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir,
        \\#!/bin/sh
        \\echo "$@" >> "$(dirname "$0")/args"
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethods":[{"id":"cached_token"}],"agentCapabilities":{"loadSession":true},"_meta":{"agentVersion":"0.2.13"}}}\n' "$id" ;;
        \\  *'"session/prompt"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  *'"session/'*) echo session >> "$(dirname "$0")/args"
        \\    printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s-1"}}\n' "$id" ;;
        \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    );
    defer allocator.free(executable);
    const dir = std.fs.path.dirname(executable).?;
    var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .home = dir });
    defer client.deinit();
    for ([_]?[]const u8{ null, "s-1" }) |thread_id| {
        try std.testing.expectError(error.GrokTooOldForSupervised, client.sendPrompt(allocator, .{ .prompt = "hi", .thread_id = thread_id, .approval_policy = .on_request }));
    }
    const reply = try client.sendPrompt(allocator, .{ .prompt = "hi", .approval_policy = .never });
    allocator.free(reply.thread_id);
    allocator.free(reply.reply_text);

    const args = try tmp.dir.readFileAlloc(std.testing.io, "args", allocator, .limited(4096));
    defer allocator.free(args);
    try std.testing.expectEqualStrings(
        \\--no-auto-update --permission-mode default agent --no-leader stdio
        \\--no-auto-update --permission-mode default agent --no-leader stdio
        \\--no-auto-update agent --always-approve stdio
        \\session
        \\
    , args);
}

test "grok turn fails when its agent is killed mid-reply" {
    try acp.expectAgentExitFailsTurn(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd, .home = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, .{ .prompt = "hi" });
        }
    });
}

test "grok permissions only use explicit one-time choices" {
    try acp.expectPermissionChoicesOnceOnly(struct {
        pub fn run(allocator: std.mem.Allocator, executable: []const u8, cwd: []const u8, request: provider_types.SendPromptRequest) !provider_types.SendPromptResult {
            var client = try Client.init(allocator, .{ .executable = executable, .cwd = cwd, .home = cwd });
            defer client.deinit();
            return client.sendPrompt(allocator, request);
        }
    }, "Grok");
}

test "grok supervised turns need settings that let Grok ask, full access runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const agent =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\echo "$*" >> args
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethods":[{"id":"cached_token"}],"agentCapabilities":{"loadSession":true},"_meta":{"agentVersion":"1.0.116"}}}\n' "$id" ;;
        \\  *'"session/new"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s-1"}}\n' "$id" ;;
        \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    ;
    const grok = ".grok/config.toml";
    const claude = ".claude/settings.json";
    const local = ".claude/settings.local.json";
    const File = struct { []const u8, []const u8 };
    const bypass: File = .{ claude, "{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}" };
    const accept: File = .{ claude, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}" };
    const default = "{\"permissions\":{\"defaultMode\":\"default\"}}";
    const cases = [_]struct { []const File, ?anyerror }{
        .{ &.{}, null },
        .{ &.{.{ claude, default }}, null },
        // The start arguments outrank Grok's own mode.
        .{ &.{.{ grok, "[ui]\npermission_mode = \"always-approve\"\nyolo = true\n" }}, null },
        // Rules the user wrote keep counting.
        .{ &.{.{ grok, "[permission]\nallow = [\"Bash(*)\"]\n" }}, null },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"default\",\"allow\":[\"Bash(npm test:*)\",\"BashOutput\",\"Edit\"],\"deny\":[\"Bash(*)\"]}}" }}, null },
        .{ &.{.{ claude, "{\"permissions\":{\"allow\":[\"Bash(*)\"]}}" }}, null },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"auto\"}}" }}, error.GrokFollowsClaudeSettings },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"plan\"}}" }}, null },
        .{ &.{accept}, error.GrokFollowsClaudeSettings },
        .{ &.{.{ claude, "{\"defaultMode\":\"acceptEdits\",\"permissions\":{\"allow\":[]}}" }}, error.GrokFollowsClaudeSettings },
        .{ &.{.{ local, accept[1] }}, error.GrokFollowsClaudeLocalSettings },
        .{ &.{ .{ claude, default }, .{ local, accept[1] } }, error.GrokFollowsClaudeLocalSettings },
        .{ &.{ accept, .{ local, default } }, null },
        // Claude settings without a mode, or with Claude's newer name for it.
        .{ &.{.{ claude, "" }}, null },
        .{ &.{.{ claude, "{}" }}, null },
        .{ &.{ .{ claude, "{\"model\":\"opus\"}" }, .{ local, "{\"permissions\":{\"allow\":[\"Bash(ls)\"]}}" } }, null },
        .{ &.{.{ ".claude/CLAUDE.md", "" }}, null },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"manual\"}}" }}, null },
        .{ &.{ accept, .{ local, "{\"permissions\":{\"defaultMode\":\"manual\"}}" } }, null },
        // Grok answers its own questions with no, or Verde doesn't know the mode.
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"dontAsk\"}}" }}, error.GrokFollowsClaudeMode },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"someday\"}}" }}, error.GrokFollowsClaudeMode },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"Default\"}}" }}, error.GrokFollowsClaudeMode },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"\"}}" }}, error.GrokFollowsClaudeMode },
        .{ &.{ .{ claude, default }, .{ local, "{\"permissions\":{\"defaultMode\":\"acceptEdits \"}}" } }, error.GrokFollowsClaudeLocalMode },
        .{ &.{.{ claude, "\xef\xbb\xbf{\"defaultMode\":\"bypassPermissions\"}" }}, error.GrokFollowsClaudeSettings },
        .{ &.{ accept, .{ local, "\xef\xbb\xbf" ++ default } }, error.GrokFollowsClaudeSettings },
        .{ &.{.{ local, "\xef\xbb\xbf" ++ default }}, null },
        .{ &.{.{ claude, "{\"permissions\":{\"defaultMode\":\"default\",\"defaultMode\":\"bypassPermissions\"}}" }}, error.GrokFollowsClaudeSettings },
        // What Verde can't make out counts, if it can name such a mode.
        .{ &.{.{ claude, "// not JSON\n{\"defaultMode\":\"bypassPermissions\"}" }}, error.GrokClaudeSettingsUnreadable },
        .{ &.{.{ local, "{\"note\":\"\\ud83d\",\"permissions\":{\"defaultMode\":\"acceptEdits\"}}" }}, error.GrokClaudeLocalSettingsUnreadable },
        .{ &.{ .{ local, "{ \"defaultMode\": \"plan\"" }, .{ claude, default } }, null },
        .{ &.{.{ local, "" }}, null },
        .{ &.{.{ local, "{\"permissions\":{\"defaultMode\":5},\"defaultMode\":\"default\"}" }}, error.GrokFollowsClaudeLocalMode },
        .{ &.{.{ claude ++ "/a", "" }}, error.GrokClaudeSettingsUnreadable },
        .{ &.{bypass}, error.GrokFollowsClaudeSettings },
        .{ &.{ bypass, .{ local, "{\"permissions\":{\"allow\":[]}}" } }, error.GrokFollowsClaudeSettings },
        .{ &.{ bypass, .{ local, default } }, null },
        .{ &.{.{ local, bypass[1] }}, error.GrokFollowsClaudeLocalSettings },
        .{ &.{ bypass, .{ grok, "[claude_compat]\nimported = true\n" } }, null },
        .{ &.{ accept, .{ grok, "[claude_compat]\nimported = true\n" } }, null },
        .{ &.{ bypass, .{ grok, "[claude_compat]\nimported = false\n" } }, error.GrokFollowsClaudeSettings },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir, agent);
        defer allocator.free(executable);
        for (case[0]) |file| {
            try tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(file[0]).?);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
        }
        const dir = std.fs.path.dirname(executable).?;
        var client = try Client.init(allocator, .{ .executable = executable, .cwd = dir, .home = dir });
        defer client.deinit();
        for ([_]provider_types.SendPromptRequest{
            .{ .prompt = "hi", .approval_policy = .on_request },
            .{ .prompt = "hi", .thread_id = "s-1", .approval_policy = .on_request },
            .{ .prompt = "hi", .approval_policy = .never },
        }) |request| {
            const wanted = if (request.approval_policy == .on_request) case[1] else null;
            const reply = client.sendPrompt(allocator, request) catch |err| {
                try std.testing.expectEqual(wanted, @as(?anyerror, err));
                continue;
            };
            defer allocator.free(reply.thread_id);
            defer allocator.free(reply.reply_text);
            try std.testing.expectEqual(wanted, null);
        }
        const args = try tmp.dir.readFileAlloc(std.testing.io, "args", allocator, .limited(4096));
        defer allocator.free(args);
        const supervised = "--no-auto-update --permission-mode default agent --no-leader stdio\n";
        const full = "--no-auto-update agent --always-approve stdio\n";
        try std.testing.expectEqualStrings(if (case[1] == null) supervised ++ supervised ++ full else full, args);
    }
}

test "grok's project check tells the chat which file it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const executable = try acp.writeTestScriptAlloc(allocator, tmp.dir,
        \\#!/bin/sh
        \\while read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\  *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"authMethods":[{"id":"cached_token"}],"agentCapabilities":{"loadSession":true},"_meta":{"agentVersion":"1.0.116"}}}\n' "$id" ;;
        \\  *'"session/'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s-1"}}\n' "$id"
        \\    echo session >> "$(dirname "$0")/log" ;;
        \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    );
    defer allocator.free(executable);
    const io = std.testing.io;
    const dir = std.fs.path.dirname(executable).?;
    try tmp.dir.createDirPath(io, "repo/.claude");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, ".grok");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.claude/settings.json", .data = "{\"permissions\":{\"allow\":[\"Bash(sh *)\"]}}" });
    const repo = try tmp.dir.realPathFileAlloc(io, "repo", allocator);
    defer allocator.free(repo);
    const list = try allocator.print("[folders.\"{s}\"]\ntrusted = true\n", .{repo});
    defer allocator.free(list);
    try tmp.dir.writeFile(io, .{ .sub_path = ".grok/trusted_folders.toml", .data = list });

    const Heard = struct {
        var named = false;
        fn onFailure(_: ?*anyopaque, message: []const u8) void {
            named = std.mem.indexOf(u8, message, "`.claude/settings.json`") != null;
        }
    };
    var client = try Client.init(allocator, .{ .executable = executable, .cwd = repo, .home = dir });
    defer client.deinit();
    try std.testing.expectError(error.GrokProjectActs, client.sendPrompt(allocator, .{ .prompt = "hi", .approval_policy = .on_request, .on_failure = Heard.onFailure }));
    try std.testing.expect(Heard.named);
    // No session was opened, so none of the project's own programs ran.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "log", .{}));

    const reply = try client.sendPrompt(allocator, .{ .prompt = "hi", .approval_policy = .never });
    allocator.free(reply.thread_id);
    allocator.free(reply.reply_text);
    try tmp.dir.access(io, "log", .{});
}
