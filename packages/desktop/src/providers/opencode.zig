//! OpenCode provider harness backed by the user's shared OpenCode background service (v2+).
//!
//! OpenCode (2.x) runs one background service per user account. Verde never owns
//! that process: it discovers the registration the service writes to
//! `$XDG_STATE_HOME/opencode/service.json`, health-checks it with the
//! registered password, and only asks the CLI (`opencode service start`) to
//! bring one up when none is reachable. Every request is scoped to the
//! workspace through the `location[directory]` query parameter.

const std = @import("std");
const headless_provider_types = @import("headless").provider_types;
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const process_env = @import("../platform/env.zig");
const provider_types = @import("types.zig");
const codex_conversations = @import("codex_conversations.zig");
const access_level = @import("../daemon/access_level.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const own_scope = @import("../platform/own_scope.zig");
const peer_process = @import("../platform/peer_process.zig");
const image_type = @import("../chat/image_type.zig");
const tool_json = @import("tool_json.zig");
const opencode_approval = @import("opencode_approval.zig");
const offline_auth = @import("offline_auth.zig");

const log = std.log.scoped(.native_opencode);

const MAX_HTTP_BODY_BYTES = 8 * 1024 * 1024;
const MAX_SERVICE_FILE_BYTES = 64 * 1024;
const MAX_ATTACHMENT_BYTES = 32 * 1024 * 1024;
/// `opencode service start` returns once the service is registered; a few
/// extra probes cover slow filesystems and the first health response.
const MAX_HEALTH_WAIT_ATTEMPTS = 30;
/// Health-probe receive deadline: long enough for a healthy local service under
/// load, short enough that a wedged service cannot hang startup or shutdown.
const HEALTH_PROBE_RECV_TIMEOUT_MS = 2_000;
const DEFAULT_SERVICE_USERNAME = "opencode";
const THREAD_LIST_LIMIT = 200;
const MESSAGE_POLL_LIMIT = 12;
const IMPORT_PAGE_LIMIT = 200;
const MAX_IMPORT_PAGES = 500;
const POLL_INTERVAL_MS: u64 = 150;
const MAX_POLL_ATTEMPTS = 24_000;
/// Callers stop waiting for a folder's models after five seconds.
const MODEL_LIST_ATTEMPTS: usize = 20;
const MODEL_LIST_LIMIT_NS = 3 * std.time.ns_per_s;
const EMPTY_IDLE_GRACE_POLLS: usize = 16;
/// A sub-agent that ends reports to the chat, which then takes one more round.
/// The hand-over takes milliseconds, so rest counts only when seen twice.
const SUBAGENT_REST_POLLS: usize = 2;
const MAX_SUBAGENT_DEPTH: usize = 16;
const SUBAGENT_STOP_INTERVAL_MS: u64 = 50;
const MAX_SUBAGENT_STOP_ATTEMPTS: usize = 40;
/// Working-tree diffs run `git diff` inside the service; sample them every
/// ~1.5s instead of on every poll tick.
const DIFF_POLL_STRIDE: usize = 10;
const RULES_UNCONFIRMED_MESSAGE = "Not sent. This chat is supervised, but OpenCode didn't confirm that it asks you first. Nothing was run. Update OpenCode, restart it with `opencode service restart`, then send again.";
/// A project OpenCode opens for the first time needs a moment to load.
const MAX_AGENT_LOAD_POLLS: usize = 100;
const AGENT_LOAD_INTERVAL_MS: u64 = 100;
const MAX_CHILD_SESSION_PAGES: usize = 50;
/// Keep in sync with OPENCODE_SIGN_IN_REQUIRED_MESSAGE in desktop/src/utils.zig,
/// which renders this exact text as a sign-in card.
const SIGN_IN_REQUIRED_MESSAGE = "OpenCode is not signed in. Sign in, then send your message again.";
const FREE_MODEL_UNAVAILABLE_MESSAGE = "This free model isn't available any more. Choose another model or sign in.";

fn sleepMs(ms: u64) void {
    platform_runtime.sleepMillis(ms);
}

fn requestShouldStop(request: provider_types.SendPromptRequest) bool {
    const should_stop = request.on_should_stop orelse return false;
    return should_stop(request.stream_context);
}

fn reportPromptFailure(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
    comptime format: []const u8,
    args: anytype,
) void {
    const on_failure = request.on_failure orelse return;
    const message = std.fmt.allocPrint(allocator, format, args) catch return;
    defer allocator.free(message);
    on_failure(request.stream_context, message);
}

const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *Mutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

const Condition = struct {
    fn wait(_: *Condition, mutex: *Mutex) void {
        mutex.unlock();
        std.atomic.spinLoopHint();
        mutex.lock();
    }

    fn broadcast(_: *Condition) void {}
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    executable: []const u8 = "opencode",
    /// Explicit server override. When null, Verde discovers the user's shared
    /// background service through its registration file.
    base_url: ?[]const u8 = null,
    working_directory: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    launch_if_missing: bool = false,
};

/// Serializes `service start` so concurrent clients do not race to launch.
var service_launch_mutex: Mutex = .{};

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return &.{};
}

/// Resolved connection details for one service; owned by the client.
const Endpoint = struct {
    base_url: []const u8,
    password: ?[]const u8,

    fn init(allocator: std.mem.Allocator, base_url: []const u8, password: ?[]const u8) !Endpoint {
        const owned_url = try allocator.dupe(u8, std.mem.trimEnd(u8, base_url, "/"));
        errdefer allocator.free(owned_url);
        const owned_password = if (password) |value| try allocator.dupe(u8, value) else null;
        return .{ .base_url = owned_url, .password = owned_password };
    }

    fn deinit(self: *Endpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.base_url);
        if (self.password) |value| allocator.free(value);
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    config: Config,
    endpoint: Endpoint,
    poll_interval_ms: u64 = POLL_INTERVAL_MS,
    /// Optional test override for `<Verde data dir>/opencode-free-accepted`.
    /// `null` reads the default user marker path; `""` disables marker lookup.
    free_marker_path_override: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, config: Config) !Client {
        const endpoint = try resolveEndpoint(allocator, config);
        return .{
            .allocator = allocator,
            .config = config,
            .endpoint = endpoint,
        };
    }

    pub fn deinit(self: *Client) void {
        self.endpoint.deinit(self.allocator);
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

    /// Auth state from real user credentials only (ignoring the built-in
    /// `"public"` free provider and any free-start opt-in marker).
    fn realAuthState(self: *Client) !provider_types.AuthState {
        const path = try self.apiPathAlloc("/provider", .{}, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        const providers = getObjectField(parsed.value, "data") orelse return .unknown;
        return authStateFromProviders(providers);
    }

    fn readFreeModelAlloc(self: *const Client, allocator: std.mem.Allocator) ?[]u8 {
        if (self.free_marker_path_override) |override| {
            return offline_auth.readOpencodeFreeModelAtAlloc(allocator, override);
        }
        return offline_auth.readOpencodeFreeModelAlloc(allocator);
    }

    pub fn authState(self: *Client) !provider_types.AuthState {
        const real = try self.realAuthState();
        if (real == .signed_in) return .signed_in;
        if (real == .signed_out) {
            if (self.readFreeModelAlloc(self.allocator)) |model| {
                self.allocator.free(model);
                return .signed_in;
            }
        }
        return real;
    }

    /// Resolves the recorded free-start model when no real OpenCode credential
    /// is present. A real sign-in always wins over the marker. Also checks when
    /// the chat explicitly passed the recorded free-start model (which every new
    /// chat does) and reports one plain sentence if that model is gone from
    /// OpenCode's catalog, without silently switching to a training model.
    fn resolveEffectiveFreeModelAlloc(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !?[]u8 {
        if ((self.realAuthState() catch .unknown) == .signed_in) return null;

        const recorded = self.readFreeModelAlloc(allocator) orelse return null;
        errdefer allocator.free(recorded);

        // If the user explicitly chose a different model in the picker, respect it.
        if (request.model) |explicit| {
            if (!std.mem.eql(u8, explicit, recorded)) {
                allocator.free(recorded);
                return null;
            }
        }

        if (self.listModelsOnce(allocator)) |models| {
            defer {
                for (models) |model| model.deinit(allocator);
                allocator.free(models);
            }
            if (models.len > 0 and !modelCatalogContains(models, recorded)) {
                log.info("OpenCode free-start model is no longer offered: {s}", .{recorded});
                reportPromptFailure(self.allocator, request, "{s}", .{FREE_MODEL_UNAVAILABLE_MESSAGE});
                return error.OpencodeModelUnavailable;
            }
        } else |_| {}

        return if (request.model == null) recorded else blk: {
            allocator.free(recorded);
            break :blk null;
        };
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        const query = try std.fmt.allocPrint(self.allocator, "limit={d}&order=desc", .{THREAD_LIST_LIMIT});
        defer self.allocator.free(query);
        const path = try self.apiPathAlloc("/session", .{}, query);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        const sessions = getObjectField(parsed.value, "data") orelse return allocator.alloc(provider_types.ChatThreadSummary, 0);
        if (sessions != .array) return allocator.alloc(provider_types.ChatThreadSummary, 0);

        var threads: std.ArrayList(provider_types.ChatThreadSummary) = .empty;
        defer threads.deinit(allocator);

        for (sessions.array.items) |session_value| {
            if (session_value != .object) continue;
            if (!sessionMatchesWorkingDirectory(self.config.working_directory, sessionDirectory(session_value))) continue;

            const id = getOptionalObjectString(session_value, "id") orelse continue;
            const title = getOptionalObjectString(session_value, "title") orelse id;
            try threads.append(allocator, .{
                .id = try allocator.dupe(u8, id),
                .title = try allocator.dupe(u8, title),
            });
        }

        return threads.toOwnedSlice(allocator);
    }

    /// OpenCode loads a folder's catalog on the first request for it and answers
    /// that request with an empty list, so an empty list is asked for again.
    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        const started_ns = platform_runtime.monotonicTimestampNs();
        for (0..MODEL_LIST_ATTEMPTS) |attempt| {
            if (platform_runtime.monotonicTimestampNs() - started_ns > MODEL_LIST_LIMIT_NS) break;
            if (attempt > 0 and self.poll_interval_ms > 0) sleepMs(self.poll_interval_ms);
            const models = try self.listModelsOnce(allocator);
            if (models.len > 0) return models;
            allocator.free(models);
        }
        return error.OpencodeModelsNotReady;
    }

    fn listModelsOnce(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        const provider_path = try self.apiPathAlloc("/provider", .{}, null);
        defer self.allocator.free(provider_path);
        const provider_response = try self.requestJson(.GET, provider_path, null);
        defer self.allocator.free(provider_response.body);

        var parsed_providers: ?std.json.Parsed(std.json.Value) = null;
        defer if (parsed_providers) |*parsed| parsed.deinit();
        if (provider_response.status == .ok) {
            parsed_providers = try std.json.parseFromSlice(std.json.Value, self.allocator, provider_response.body, .{});
        }

        const model_path = try self.apiPathAlloc("/model", .{}, null);
        defer self.allocator.free(model_path);
        const response = try self.requestJson(.GET, model_path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        return parseModelsAlloc(allocator, parsed.value, if (parsed_providers) |p| p.value else null);
    }

    pub fn readThread(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        const session_path = try self.apiPathAlloc("/session/{s}", .{thread_id}, null);
        defer self.allocator.free(session_path);
        const session_response = try self.requestJson(.GET, session_path, null);
        defer self.allocator.free(session_response.body);
        if (session_response.status != .ok) return error.OpencodeRequestFailed;

        var parsed_session = try std.json.parseFromSlice(std.json.Value, self.allocator, session_response.body, .{});
        defer parsed_session.deinit();

        const session_value = getObjectField(parsed_session.value, "data") orelse return error.MissingSessionId;
        const session_id = getOptionalObjectString(session_value, "id") orelse return error.MissingSessionId;
        const session_title = getOptionalObjectString(session_value, "title") orelse session_id;

        const imported_messages = try self.fetchAllMessagesAlloc(allocator, session_id);
        errdefer {
            for (imported_messages) |message| {
                allocator.free(message.author);
                allocator.free(message.body);
            }
            allocator.free(imported_messages);
        }

        return .{
            .thread_id = try allocator.dupe(u8, session_id),
            .title = try allocator.dupe(u8, session_title),
            .updated_at = extractSessionUpdatedAt(session_value),
            .messages = imported_messages,
        };
    }

    pub fn sendPrompt(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        const free_model = try self.resolveEffectiveFreeModelAlloc(self.allocator, request);
        defer if (free_model) |m| self.allocator.free(m);
        var effective_request = request;
        if (free_model) |m| effective_request.model = m;

        var rules_arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer rules_arena.deinit();
        const rules = self.accessRules(rules_arena.allocator(), effective_request) catch |err| return refuseUnconfirmedRules(self.allocator, effective_request, err);

        const session_id = if (effective_request.thread_id) |existing|
            try allocator.dupe(u8, existing)
        else
            try self.createSession(allocator, effective_request, rules);
        errdefer allocator.free(session_id);

        if (effective_request.on_thread_id) |on_thread_id| {
            on_thread_id(effective_request.stream_context, session_id);
        }

        // Every turn: the chat may have been switched since the last one, and
        // the user's own OpenCode settings may have changed.
        self.applyAccessRules(rules_arena.allocator(), session_id, rules) catch |err| {
            if (rules != null) return refuseUnconfirmedRules(self.allocator, effective_request, asUnconfirmed(err));
            // What still asks is answered with yes in a full-access chat.
            log.warn("failed to lift OpenCode permission rules: {s}", .{@errorName(err)});
        };

        if (effective_request.thread_id != null) {
            if (effective_request.thread_title) |thread_title| {
                self.ensureSessionTitle(session_id, thread_title) catch |err| {
                    log.warn("failed to set OpenCode session title: {s}", .{@errorName(err)});
                };
            }
            // The model lives on the session in v2, so re-apply the request's
            // selection before each turn on an existing thread.
            self.applySessionModel(session_id, effective_request) catch |err| {
                log.warn("failed to apply OpenCode session model: {s}", .{@errorName(err)});
            };
        }

        const baseline_diff_payload = try self.fetchWorkingDiffPayloadAlloc();
        defer self.allocator.free(baseline_diff_payload);

        const event_stream = startEventStream(self, allocator, session_id, effective_request) catch |err| blk: {
            log.warn("failed to start OpenCode event stream: {s}", .{@errorName(err)});
            break :blk null;
        };
        defer if (event_stream) |handle| signalEventStreamStop(handle);

        const user_message_id = try self.submitPrompt(session_id, effective_request);
        defer if (user_message_id) |id| self.allocator.free(id);

        const reply_text = try self.waitForPromptResult(
            allocator,
            session_id,
            user_message_id,
            baseline_diff_payload,
            effective_request,
            if (event_stream) |handle| handle.context else null,
        );
        errdefer allocator.free(reply_text);

        return .{
            .thread_id = session_id,
            .reply_text = reply_text,
        };
    }

    /// Stops the chat and every sub-agent it started.
    pub fn interruptThread(self: *Client, request: provider_types.InterruptThreadRequest) !void {
        const chat_result = self.interruptSession(request.thread_id);
        self.interruptSubagents(request.thread_id) catch |err| {
            log.warn("failed to stop OpenCode sub-agents: {s}", .{@errorName(err)});
        };
        return chat_result;
    }

    /// OpenCode stops one session at a time, and a stopped sub-agent still
    /// reports back, which wakes the chat once more. Bounded, so an OpenCode
    /// that does not react cannot hold up the stop.
    fn interruptSubagents(self: *Client, session_id: []const u8) !void {
        var sessions: ChatSessions = .{ .allocator = self.allocator, .session_id = session_id };
        defer sessions.deinit();

        var attempt: usize = 0;
        while (attempt < MAX_SUBAGENT_STOP_ATTEMPTS) : (attempt += 1) {
            try self.refreshChatSessions(&sessions);
            // The second look covers a sub-agent that was just being started.
            if (!sessions.had_subagents and attempt > 0) return;
            if (sessions.had_subagents and sessions.rest_polls >= SUBAGENT_REST_POLLS) return;
            for (sessions.working_subagents.items) |subagent_id| {
                self.interruptSession(subagent_id) catch |err| {
                    log.warn("failed to stop an OpenCode sub-agent: {s}", .{@errorName(err)});
                };
            }
            if (sessions.had_subagents and sessions.chat_active) try self.interruptSession(session_id);
            if (self.poll_interval_ms > 0) sleepMs(SUBAGENT_STOP_INTERVAL_MS);
        }
        log.warn("OpenCode sub-agents still work after stop", .{});
    }

    fn interruptSession(self: *Client, session_id: []const u8) !void {
        const path = try self.apiPathAlloc("/session/{s}/interrupt", .{session_id}, null);
        defer self.allocator.free(path);

        const response = try self.requestJson(.POST, path, "{}");
        defer self.allocator.free(response.body);

        if (response.status != .ok and response.status != .no_content) {
            return error.OpencodeRequestFailed;
        }
    }

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        _ = self;
        _ = request;
        return error.UnsupportedOperation;
    }

    fn createSession(self: *Client, allocator: std.mem.Allocator, request: provider_types.SendPromptRequest, rules: ?[]const PermissionRule) ![]u8 {
        const body = try buildSessionCreateBody(self.allocator, request.thread_title, self.config.working_directory, request, rules);
        defer self.allocator.free(body);

        const path = try self.apiPathAlloc("/session", .{}, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.POST, path, body);
        defer self.allocator.free(response.body);
        if (response.status != .ok and response.status != .created) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        const session = getObjectField(parsed.value, "data") orelse return error.MissingSessionId;
        const id = getOptionalObjectString(session, "id") orelse return error.MissingSessionId;
        return allocator.dupe(u8, id);
    }

    /// The permission rules a supervised turn runs under; null for full access.
    fn accessRules(self: *Client, arena: std.mem.Allocator, request: provider_types.SendPromptRequest) !?[]const PermissionRule {
        if (request.approval_policy == .never) return null;

        const agent_id: ?[]const u8 = if (request.thread_id) |session_id| agent: {
            const session = try self.fetchJson(arena, try self.sessionPath(arena, session_id));
            break :agent getOptionalObjectString(session, "agent");
        } else null;

        // The agents are complete once the plugins are listed; before that,
        // the user's own rules can still be missing from them.
        var attempt: usize = 0;
        while (attempt < MAX_AGENT_LOAD_POLLS) : (attempt += 1) {
            if (requestShouldStop(request)) return error.OpencodeTurnInterrupted;
            const plugins = self.fetchJson(arena, try self.scopedPath(arena, "/plugin", null)) catch |err| return asUnconfirmed(err);
            if (plugins == .array and plugins.array.items.len > 0) break;
            if (self.poll_interval_ms > 0) sleepMs(AGENT_LOAD_INTERVAL_MS);
        } else return error.OpencodeRulesNotConfirmed;

        const agents = self.fetchJson(arena, try self.scopedPath(arena, "/agent", null)) catch |err| return asUnconfirmed(err);
        const agent = findAgent(agents, agent_id) orelse return error.OpencodeRulesNotConfirmed;
        const own_rules = try parsePermissionRules(arena, getObjectField(agent, "permissions") orelse .null) orelse
            return error.OpencodeRulesNotConfirmed;
        return try supervisedRules(arena, own_rules);
    }

    /// Puts the rules on the chat and on every sub-agent it has, and returns
    /// only once OpenCode reports them back. A sub-agent takes over the rules
    /// its chat has when it starts, and keeps them until its own are changed.
    /// Without rules, those of an earlier supervised turn are lifted.
    fn applyAccessRules(self: *Client, arena: std.mem.Allocator, session_id: []const u8, rules: ?[]const PermissionRule) !void {
        // The chat first: a sub-agent it starts meanwhile already has them.
        try self.applySessionRules(arena, session_id, rules);

        var pending: std.ArrayList([]const u8) = .empty;
        try pending.append(arena, session_id);
        var next: usize = 0;
        while (next < pending.items.len) : (next += 1) {
            const known = pending.items.len;
            try self.appendChildSessions(arena, pending.items[next], &pending);
            for (pending.items[known..]) |child_id| try self.applySessionRules(arena, child_id, rules);
        }
    }

    fn applySessionRules(self: *Client, arena: std.mem.Allocator, session_id: []const u8, rules: ?[]const PermissionRule) !void {
        const current = try self.fetchSessionRules(arena, session_id);
        // Rules someone else gave the session are not Verde's to lift.
        if (rules == null and !areSupervisedRules(current)) return;
        const wanted: []const PermissionRule = rules orelse &.{};
        if (samePermissionRules(current, wanted)) return;

        const path = try self.sessionPath(arena, session_id);
        const status = try self.requestStatus(.PATCH, path, try stringifyAlloc(arena, .{ .permissions = wanted }));
        if (status != .ok and status != .no_content) return error.OpencodeRulesNotConfirmed;
        if (!samePermissionRules(try self.fetchSessionRules(arena, session_id), wanted)) return error.OpencodeRulesNotConfirmed;
    }

    fn fetchSessionRules(self: *Client, arena: std.mem.Allocator, session_id: []const u8) ![]const PermissionRule {
        const session = try self.fetchJson(arena, try self.sessionPath(arena, session_id));
        const permissions = getObjectField(session, "permissions") orelse return &.{};
        if (permissions == .null) return &.{};
        return try parsePermissionRules(arena, permissions) orelse return error.OpencodeRulesNotConfirmed;
    }

    fn appendChildSessions(self: *Client, arena: std.mem.Allocator, parent_id: []const u8, out: *std.ArrayList([]const u8)) !void {
        const first_new = out.items.len;
        var cursor: ?[]const u8 = null;
        for (0..MAX_CHILD_SESSION_PAGES) |_| {
            const query = try std.fmt.allocPrint(arena, "limit={d}&{s}={s}", .{
                THREAD_LIST_LIMIT,
                if (cursor == null) "parentID" else "cursor",
                cursor orelse parent_id,
            });
            const body = try self.fetchBody(arena, try self.scopedPath(arena, "/session", query));
            const sessions = getObjectField(body, "data") orelse return error.OpencodeRequestFailed;
            if (sessions != .array) return error.OpencodeRequestFailed;
            if (sessions.array.items.len == 0) return;
            for (sessions.array.items) |session| {
                const parent = getOptionalObjectString(session, "parentID") orelse continue;
                if (!std.mem.eql(u8, parent, parent_id)) continue;
                const id = getOptionalObjectString(session, "id") orelse continue;
                for (out.items[first_new..]) |known| {
                    if (std.mem.eql(u8, known, id)) break;
                } else try out.append(arena, id);
            }
            if (sessions.array.items.len < THREAD_LIST_LIMIT) return;
            cursor = getOptionalObjectString(getObjectField(body, "cursor") orelse .null, "next") orelse return;
        }
        return error.OpencodeRequestFailed;
    }

    fn sessionPath(self: *Client, arena: std.mem.Allocator, session_id: []const u8) ![]const u8 {
        return self.scopedPath(arena, try std.fmt.allocPrint(arena, "/session/{s}", .{session_id}), null);
    }

    fn scopedPath(self: *Client, arena: std.mem.Allocator, route: []const u8, query: ?[]const u8) ![]const u8 {
        const path = try self.apiPathAlloc("{s}", .{route}, query);
        defer self.allocator.free(path);
        return arena.dupe(u8, path);
    }

    fn fetchJson(self: *Client, arena: std.mem.Allocator, path: []const u8) !std.json.Value {
        return getObjectField(try self.fetchBody(arena, path), "data") orelse return error.OpencodeRequestFailed;
    }

    /// The parsed body lives as long as the arena.
    fn fetchBody(self: *Client, arena: std.mem.Allocator, path: []const u8) !std.json.Value {
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);
        if (response.status != .ok) return error.OpencodeRequestFailed;
        return std.json.parseFromSliceLeaky(std.json.Value, arena, response.body, .{ .allocate = .alloc_always });
    }

    fn ensureSessionTitle(self: *Client, session_id: []const u8, title: []const u8) !void {
        const trimmed = std.mem.trim(u8, title, &std.ascii.whitespace);
        if (trimmed.len == 0) return;
        const body = try stringifyAlloc(self.allocator, .{ .title = trimmed });
        defer self.allocator.free(body);

        const path = try self.apiPathAlloc("/session/{s}", .{session_id}, null);
        defer self.allocator.free(path);
        const status = try self.requestStatus(.PATCH, path, body);
        if (status == .ok or status == .no_content) return;
        if (status != .not_found and status != .method_not_allowed) return error.OpencodeRequestFailed;

        // Older OpenCode versions rename through a separate route.
        const old_path = try self.apiPathAlloc("/session/{s}/rename", .{session_id}, null);
        defer self.allocator.free(old_path);
        const old_status = try self.requestStatus(.POST, old_path, body);
        if (old_status != .ok and old_status != .no_content) return error.OpencodeRequestFailed;
    }

    fn requestStatus(self: *Client, method: std.http.Method, path: []const u8, body: []const u8) !std.http.Status {
        const response = try self.requestJson(method, path, body);
        self.allocator.free(response.body);
        return response.status;
    }

    fn applySessionModel(self: *Client, session_id: []const u8, request: provider_types.SendPromptRequest) !void {
        if (request.model == null) return;

        const path = try self.apiPathAlloc("/session/{s}/model", .{session_id}, null);
        defer self.allocator.free(path);

        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
        try stringify.beginObject();
        try stringify.objectField("model");
        try writeModelRef(&stringify, request);
        try stringify.endObject();

        const response = try self.requestJson(.POST, path, writer.written());
        defer self.allocator.free(response.body);

        if (response.status != .ok and response.status != .no_content) {
            return error.OpencodeRequestFailed;
        }
    }

    /// Enqueues the prompt and returns the id of the user message it created,
    /// which anchors the assistant reply lookup for this turn.
    fn submitPrompt(self: *Client, session_id: []const u8, request: provider_types.SendPromptRequest) !?[]u8 {
        if (turnLevel(request) == .supervised) ran_supervised.store(true, .release);
        const path = try self.apiPathAlloc("/session/{s}/prompt", .{session_id}, null);
        defer self.allocator.free(path);

        const body = try buildPromptBody(self.allocator, request);
        defer self.allocator.free(body);

        const response = try self.requestJson(.POST, path, body);
        defer self.allocator.free(response.body);

        if (response.status == .conflict) return error.OpencodeSessionBusy;
        if (response.status != .ok and response.status != .created and response.status != .no_content) {
            return error.OpencodeRequestFailed;
        }
        if (response.body.len == 0) return null;

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{}) catch return null;
        defer parsed.deinit();
        const data = getObjectField(parsed.value, "data") orelse return null;
        const id = getOptionalObjectString(data, "id") orelse return null;
        return try self.allocator.dupe(u8, id);
    }

    fn waitForPromptResult(
        self: *Client,
        allocator: std.mem.Allocator,
        session_id: []const u8,
        user_message_id: ?[]const u8,
        baseline_diff_payload: []const u8,
        request: provider_types.SendPromptRequest,
        event_stream_context: ?*EventStreamContext,
    ) ![]u8 {
        var handled_permission_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (handled_permission_ids.items) |id| self.allocator.free(id);
            handled_permission_ids.deinit(self.allocator);
        }

        var streamed_text = try self.allocator.dupe(u8, "");
        defer self.allocator.free(streamed_text);

        var last_diff_payload = try self.allocator.dupe(u8, baseline_diff_payload);
        defer self.allocator.free(last_diff_payload);

        var last_task_summary: ?[]u8 = null;
        defer if (last_task_summary) |summary| self.allocator.free(summary);

        var sessions: ChatSessions = .{ .allocator = self.allocator, .session_id = session_id, .level = turnLevel(request) };
        defer sessions.deinit();

        var prompt_listed = false;
        var attempt: usize = 0;
        while (attempt < MAX_POLL_ATTEMPTS) : (attempt += 1) {
            // Stop must end the turn even when OpenCode never acknowledges
            // the interrupt (the execution may already have failed), so the
            // interrupt is best-effort and never awaited.
            if (requestShouldStop(request)) {
                self.interruptThread(.{ .thread_id = session_id }) catch |err| {
                    log.warn("OpenCode interrupt after stop failed: {s}", .{@errorName(err)});
                };
                return error.OpencodeTurnInterrupted;
            }
            const has_pending_permissions = try self.handlePendingPermissions(session_id, .chat, request, &handled_permission_ids);
            var latest_snapshot = try self.fetchAssistantSnapshot(self.allocator, session_id, user_message_id, &prompt_listed);
            defer latest_snapshot.deinit(self.allocator);

            const stream_terminal = if (event_stream_context) |context| eventStreamReachedTerminal(context) else false;
            if (event_stream_context) |context| {
                try self.syncStreamedTextFromEventStream(context, &streamed_text);
            } else {
                try self.emitTaskProgressFromSnapshot(&latest_snapshot, request, &last_task_summary);
                try self.emitAssistantProgressFromSnapshot(&latest_snapshot, request, &streamed_text);
            }
            if (attempt % DIFF_POLL_STRIDE == 0) {
                try self.emitDiffProgress(request, baseline_diff_payload, &last_diff_payload);
            }

            const has_output_activity =
                std.mem.trim(u8, streamed_text, &std.ascii.whitespace).len > 0 or
                latest_snapshot.hasRenderableContent();

            // Read after the reply: a sub-agent is at work before the round
            // that started it ends, so none is overlooked here.
            try self.refreshChatSessions(&sessions);
            for (sessions.working_subagents.items) |subagent_id| {
                _ = try self.handlePendingPermissions(subagent_id, .subagent, request, &handled_permission_ids);
            }

            // Sub-agents work in the background while the chat's own round
            // ends; the turn lasts until they are done and the chat has
            // answered their reports.
            if (!has_pending_permissions and sessions.working_subagents.items.len == 0) {
                const at_rest = sessions.rest_polls >= if (sessions.had_subagents) SUBAGENT_REST_POLLS else 1;
                const round_ended = stream_terminal or latest_snapshot.isTerminalForPrompt();
                if (round_ended and (at_rest or !sessions.had_subagents)) break;

                if (event_stream_context == null) {
                    if (at_rest and has_output_activity) break;
                    if (at_rest and attempt + 1 >= EMPTY_IDLE_GRACE_POLLS) break;
                } else if (attempt + 1 >= EMPTY_IDLE_GRACE_POLLS and attempt % DIFF_POLL_STRIDE == 0) {
                    // The SSE subscription can miss a terminal event that fires
                    // before it connects (an execution that fails immediately),
                    // so periodically confirm the session is still running.
                    if (at_rest) break;
                }
            }

            if (self.poll_interval_ms > 0) sleepMs(self.poll_interval_ms);
        } else {
            return error.OpencodeRequestTimedOut;
        }

        try self.emitDiffProgress(request, baseline_diff_payload, &last_diff_payload);

        var final_snapshot = try self.fetchAssistantSnapshot(allocator, session_id, user_message_id, &prompt_listed);
        defer final_snapshot.deinit(allocator);

        if (std.mem.trim(u8, final_snapshot.text, &std.ascii.whitespace).len > 0) {
            return allocator.dupe(u8, final_snapshot.text);
        }
        if (final_snapshot.error_message) |error_message| {
            return allocator.dupe(u8, error_message);
        }
        if (std.mem.trim(u8, streamed_text, &std.ascii.whitespace).len > 0) {
            return allocator.dupe(u8, streamed_text);
        }

        // No reply at all: report why instead of committing an empty answer.
        const stream_error = if (event_stream_context) |context| try eventStreamExecutionErrorAlloc(self.allocator, context) else null;
        defer if (stream_error) |message| self.allocator.free(message);
        const outcome = final_snapshot.idle_outcome orelse "";
        if (final_snapshot.idle_error != null or stream_error != null or std.mem.eql(u8, outcome, "failed")) {
            const detail = final_snapshot.idle_error orelse stream_error orelse "OpenCode could not run this request.";
            const stream_reason: FailureReason = if (event_stream_context) |context| eventStreamExecutionFailureReason(context) else .other;
            const reason = if (final_snapshot.idle_reason != .other) final_snapshot.idle_reason else stream_reason;
            // OpenCode reports a model it does not offer the same way whether or
            // not the user is signed in; only its providers tell them apart.
            if (reason == .model_unavailable) {
                const real_auth = self.realAuthState() catch .unknown;
                if (real_auth == .signed_in) {
                    log.info("OpenCode does not offer the model: {s}", .{detail});
                    reportPromptFailure(self.allocator, request, "OpenCode doesn't offer {s} to your account. Choose another model, or sign in to its provider, then send your message again.", .{request.model orelse "this model"});
                    return error.OpencodeModelUnavailable;
                }
                if (self.readFreeModelAlloc(self.allocator)) |recorded| {
                    defer self.allocator.free(recorded);
                    log.info("OpenCode free-start model unavailable ({s}): {s}", .{ request.model orelse recorded, detail });
                    reportPromptFailure(self.allocator, request, "{s}", .{FREE_MODEL_UNAVAILABLE_MESSAGE});
                    return error.OpencodeModelUnavailable;
                }
            }
            if (reason != .other) {
                // Same actionable card as a signed-out Claude; the raw detail
                // (e.g. "Model unavailable: opencode/...") stays in the log.
                log.info("OpenCode execution needs sign-in: {s}", .{detail});
                reportPromptFailure(self.allocator, request, "{s}", .{SIGN_IN_REQUIRED_MESSAGE});
                return error.OpencodeSignedOut;
            }
            reportPromptFailure(self.allocator, request, "OpenCode error: {s}", .{detail});
            return error.OpencodeExecutionFailed;
        }
        // A tool-only turn legitimately ends with an empty assistant step;
        // only a turn that never produced an assistant message is suspect.
        const stream_finished = if (event_stream_context) |context| eventStreamReachedTerminal(context) else false;
        if (final_snapshot.message_id == null and std.mem.eql(u8, outcome, "interrupted")) {
            reportPromptFailure(self.allocator, request, "OpenCode stopped the reply before it produced any output.", .{});
            return error.OpencodeTurnInterrupted;
        }
        if (final_snapshot.message_id == null and outcome.len == 0 and !stream_finished) {
            reportPromptFailure(self.allocator, request, "OpenCode finished without a reply.", .{});
            return error.OpencodeEmptyReply;
        }

        return allocator.dupe(u8, "");
    }

    fn syncStreamedTextFromEventStream(
        self: *Client,
        context: *EventStreamContext,
        streamed_text: *[]u8,
    ) !void {
        context.mutex.lock();
        defer context.mutex.unlock();

        if (context.streamed_text.items.len <= streamed_text.*.len) return;
        if (!std.mem.startsWith(u8, context.streamed_text.items, streamed_text.*)) return;

        self.allocator.free(streamed_text.*);
        streamed_text.* = try self.allocator.dupe(u8, context.streamed_text.items);
    }

    fn emitTaskProgressFromSnapshot(
        self: *Client,
        snapshot: *const AssistantSnapshot,
        request: provider_types.SendPromptRequest,
        last_task_summary: *?[]u8,
    ) !void {
        _ = request;
        const summary = snapshot.task_summary orelse return;

        if (last_task_summary.*) |existing| {
            if (std.mem.eql(u8, existing, summary)) return;
            self.allocator.free(existing);
            last_task_summary.* = null;
        }

        // SSE `session.tool.*` already upserts one card per Task call. Keep
        // the summary for idle detection only — a shared poll-derived
        // `opencode-task` id would collapse every child into one row.
        last_task_summary.* = try self.allocator.dupe(u8, summary);
    }

    fn emitAssistantProgressFromSnapshot(
        self: *Client,
        snapshot: *const AssistantSnapshot,
        request: provider_types.SendPromptRequest,
        streamed_text: *[]u8,
    ) !void {
        const on_stream_delta = request.on_stream_delta orelse return;
        if (snapshot.message_id == null) return;

        if (!std.mem.startsWith(u8, snapshot.text, streamed_text.*)) return;
        const delta = snapshot.text[streamed_text.*.len..];
        if (delta.len == 0) return;

        on_stream_delta(request.stream_context, delta);

        self.allocator.free(streamed_text.*);
        streamed_text.* = try self.allocator.dupe(u8, snapshot.text);
    }

    fn emitDiffProgress(
        self: *Client,
        request: provider_types.SendPromptRequest,
        baseline_diff_payload: []const u8,
        last_diff_payload: *[]u8,
    ) !void {
        const on_stream_event = request.on_stream_event orelse return;

        const current_payload = try self.fetchWorkingDiffPayloadAlloc();
        defer self.allocator.free(current_payload);
        if (std.mem.eql(u8, current_payload, last_diff_payload.*)) return;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, current_payload, .{});
        defer parsed.deinit();

        var files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
        defer files.deinit(std.heap.page_allocator);
        try appendSessionDiffFiles(parsed.value, &files);
        var changed_files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
        defer changed_files.deinit(std.heap.page_allocator);
        try appendChangedSessionDiffFilesFromPayload(self.allocator, baseline_diff_payload, files.items, &changed_files);

        if (changed_files.items.len > 0) {
            on_stream_event(request.stream_context, .{ .diff = .{
                .files = changed_files.items,
            } });
        }

        const next_diff_payload = try self.allocator.dupe(u8, current_payload);
        self.allocator.free(last_diff_payload.*);
        last_diff_payload.* = next_diff_payload;
    }

    /// v2 has no per-session diff; the working-tree diff scoped to the
    /// workspace is the closest signal for edits made during a turn.
    fn fetchWorkingDiffPayloadAlloc(self: *Client) ![]u8 {
        if (self.config.working_directory == null) return self.allocator.dupe(u8, "");

        const path = try self.apiPathAlloc("/vcs/diff", .{}, "mode=working");
        defer self.allocator.free(path);

        const response = self.requestJson(.GET, path, null) catch return self.allocator.dupe(u8, "");
        defer self.allocator.free(response.body);

        if (response.status != .ok) return self.allocator.dupe(u8, "");
        return self.allocator.dupe(u8, response.body);
    }

    /// Answers what one session waits for; `requester` says whether that is the
    /// chat itself or a sub-agent. OpenCode takes an answer only through the
    /// session that asked.
    fn handlePendingPermissions(
        self: *Client,
        session_id: []const u8,
        requester: PermissionRequester,
        request: provider_types.SendPromptRequest,
        handled_permission_ids: *std.ArrayList([]u8),
    ) !bool {
        const path = try self.apiPathAlloc("/session/{s}/permission", .{session_id}, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return false;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        const pending = getObjectField(parsed.value, "data") orelse return false;
        if (pending != .array) return false;

        var found_pending_for_session = false;
        for (pending.array.items) |item| {
            if (item != .object) continue;
            if (getOptionalObjectString(item, "sessionID")) |pending_session_id| {
                if (!std.mem.eql(u8, pending_session_id, session_id)) continue;
            }

            found_pending_for_session = true;

            const request_id = getOptionalObjectString(item, "id") orelse continue;
            if (containsString(handled_permission_ids.items, request_id)) continue;

            const decision: provider_types.ApprovalDecision = if (try workspaceDirectoryApproved(self.allocator, item, request.workspace_roots)) .approve else switch (request.approval_policy orelse .on_request) {
                .never => .approve,
                .on_request => if (request.on_approval_request) |on_approval_request|
                    try self.requestPermissionApproval(session_id, item, request_id, requester, request.stream_context, on_approval_request)
                else
                    .deny,
            };

            try self.replyToPermission(session_id, request_id, decision);
            try handled_permission_ids.append(self.allocator, try self.allocator.dupe(u8, request_id));
        }

        return found_pending_for_session;
    }

    fn requestPermissionApproval(
        self: *Client,
        session_id: []const u8,
        value: std.json.Value,
        request_id: []const u8,
        requester: PermissionRequester,
        context: ?*anyopaque,
        on_approval_request: *const fn (?*anyopaque, provider_types.ApprovalRequest) provider_types.ApprovalDecision,
    ) !provider_types.ApprovalDecision {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Without the call the card says that something is missing.
        const call = self.permissionCall(arena, session_id, value) catch null;
        var details = try opencode_approval.read(arena, value, call);
        if (requester == .subagent) details.from = .sub_agent;
        return on_approval_request(context, .{
            .call_id = request_id,
            .details = details,
            // Its row already names the tool and what it asked for.
            .tool = if (opencode_approval.source(value)) |from| .{ .call_id = from.call_id, .title = "" } else null,
        });
    }

    fn permissionCall(self: *Client, arena: std.mem.Allocator, session_id: []const u8, permission: std.json.Value) !?opencode_approval.Call {
        const source = opencode_approval.source(permission) orelse return null;
        const path = try self.apiPathAlloc("/session/{s}/message/{s}", .{ session_id, source.message_id }, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);
        if (response.status != .ok) return null;
        const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, response.body, .{ .allocate = .alloc_always });
        return opencode_approval.findCall(message, source.call_id);
    }

    fn replyToPermission(
        self: *Client,
        session_id: []const u8,
        request_id: []const u8,
        decision: provider_types.ApprovalDecision,
    ) !void {
        const body = try buildPermissionReplyBody(self.allocator, decision);
        defer self.allocator.free(body);

        const path = try self.apiPathAlloc("/session/{s}/permission/{s}/reply", .{ session_id, request_id }, null);
        defer self.allocator.free(path);

        const response = try self.requestJson(.POST, path, body);
        defer self.allocator.free(response.body);

        // Not found: answered in the user's own OpenCode window meanwhile, or
        // the session that asked has ended.
        if (response.status != .ok and response.status != .no_content and response.status != .not_found) {
            return error.OpencodeRequestFailed;
        }
    }

    fn fetchAssistantSnapshot(
        self: *Client,
        allocator: std.mem.Allocator,
        session_id: []const u8,
        user_message_id: ?[]const u8,
        prompt_listed: *bool,
    ) !AssistantSnapshot {
        const query = try std.fmt.allocPrint(self.allocator, "order=desc&limit={d}", .{MESSAGE_POLL_LIMIT});
        defer self.allocator.free(query);
        const path = try self.apiPathAlloc("/session/{s}/message", .{session_id}, query);
        defer self.allocator.free(path);

        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        const messages = getObjectField(parsed.value, "data") orelse .null;
        // OpenCode can accept a prompt shortly before it lists it. Until then
        // the newest reply and idle row are the previous turn's. Once seen,
        // the prompt may scroll off this page during a long turn.
        if (!prompt_listed.*) prompt_listed.* = user_message_id == null or listsMessage(messages, user_message_id.?);
        if (!prompt_listed.*) return .{ .text = try allocator.dupe(u8, "") };
        var snapshot: AssistantSnapshot = if (findPrimaryAssistantAfterUser(messages, user_message_id)) |latest| .{
            .message_id = if (getOptionalObjectString(latest, "id")) |id| try allocator.dupe(u8, id) else null,
            .text = try extractAssistantTextAlloc(allocator, latest),
            .error_message = try extractAssistantErrorMessageAlloc(allocator, latest),
            .finish = try extractAssistantFinishAlloc(allocator, latest),
            .task_summary = try extractLatestAssistantTaskSummaryAlloc(allocator, messages, user_message_id),
        } else .{
            .text = try allocator.dupe(u8, ""),
        };
        errdefer snapshot.deinit(allocator);

        if (findIdleAfterUser(messages, user_message_id)) |idle| {
            snapshot.idle_outcome = try allocator.dupe(u8, getOptionalObjectString(idle, "outcome") orelse "succeeded");
            snapshot.idle_error = try extractAssistantErrorMessageAlloc(allocator, idle);
            snapshot.idle_reason = failureReason(idle);
        }
        return snapshot;
    }

    /// Reads which sessions the service is running (one that waits for an
    /// answer counts as running) and keeps the ones that belong to this chat.
    fn refreshChatSessions(self: *Client, sessions: *ChatSessions) !void {
        const path = try self.apiPathAlloc("/session/active", .{}, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);

        if (response.status != .ok) return error.OpencodeRequestFailed;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();

        sessions.chat_active = false;
        sessions.working_subagents.clearRetainingCapacity();
        const active = getObjectField(parsed.value, "data") orelse .null;
        if (active == .object) {
            for (active.object.keys()) |id| {
                if (std.mem.eql(u8, id, sessions.session_id)) {
                    sessions.chat_active = true;
                } else if (try self.sessionDescendsFromChat(sessions, id, 0) orelse false) {
                    // The map owns the id for as long as `sessions` lives.
                    try sessions.working_subagents.append(sessions.allocator, sessions.descends.getKey(id).?);
                }
            }
        }
        if (sessions.working_subagents.items.len > 0) sessions.had_subagents = true;
        const at_rest = !sessions.chat_active and sessions.working_subagents.items.len == 0;
        sessions.rest_polls = if (at_rest) sessions.rest_polls + 1 else 0;
    }

    /// Follows `parentID` upwards, so a sub-agent's own sub-agents count too.
    /// The service also runs other chats and the user's own window, whose
    /// sessions are not this chat's. Null when a session cannot be read; the
    /// next look asks again.
    fn sessionDescendsFromChat(self: *Client, sessions: *ChatSessions, session_id: []const u8, depth: usize) anyerror!?bool {
        if (sessions.descends.get(session_id)) |known| return known;
        if (depth >= MAX_SUBAGENT_DEPTH) return null;

        const path = try self.apiPathAlloc("/session/{s}", .{session_id}, null);
        defer self.allocator.free(path);
        const response = try self.requestJson(.GET, path, null);
        defer self.allocator.free(response.body);
        if (response.status != .ok) return null;

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();
        const session = getObjectField(parsed.value, "data") orelse return null;
        const descends = descends: {
            const parent_id = getOptionalObjectString(session, "parentID") orelse break :descends false;
            if (std.mem.eql(u8, parent_id, sessions.session_id)) break :descends true;
            break :descends try self.sessionDescendsFromChat(sessions, parent_id, depth + 1) orelse return null;
        };

        // What it does after the turn gets no more than the turn had. One that a
        // supervised turn left at work gets no more from being seen, only from
        // new work (`linkChildSubagent`).
        if (descends) try if (sessions.level == .supervised) codex_conversations.noteOpencode(session_id, sessions.session_id, .supervised) else codex_conversations.noteSeen(session_id);
        const owned_id = try sessions.allocator.dupe(u8, session_id);
        errdefer sessions.allocator.free(owned_id);
        try sessions.descends.put(sessions.allocator, owned_id, descends);
        return descends;
    }

    fn fetchAllMessagesAlloc(self: *Client, allocator: std.mem.Allocator, session_id: []const u8) ![]provider_types.ChatMessage {
        var messages: std.ArrayList(provider_types.ChatMessage) = .empty;
        errdefer {
            for (messages.items) |message| {
                allocator.free(message.author);
                allocator.free(message.body);
            }
            messages.deinit(allocator);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |value| self.allocator.free(value);

        var page: usize = 0;
        while (page < MAX_IMPORT_PAGES) : (page += 1) {
            var query: std.ArrayList(u8) = .empty;
            defer query.deinit(self.allocator);
            try query.appendSlice(self.allocator, "order=asc&limit=");
            try appendDecimal(&query, self.allocator, IMPORT_PAGE_LIMIT);
            if (cursor) |value| {
                try query.appendSlice(self.allocator, "&cursor=");
                try appendPercentEncoded(&query, self.allocator, value);
            }

            const path = try self.apiPathAlloc("/session/{s}/message", .{session_id}, query.items);
            defer self.allocator.free(path);
            const response = try self.requestJson(.GET, path, null);
            defer self.allocator.free(response.body);
            if (response.status != .ok) return error.OpencodeRequestFailed;

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
            defer parsed.deinit();

            try appendImportedApiMessages(allocator, &messages, getObjectField(parsed.value, "data") orelse .null);

            const next = blk: {
                const cursor_value = getObjectField(parsed.value, "cursor") orelse break :blk null;
                break :blk getOptionalObjectString(cursor_value, "next");
            };
            if (cursor) |value| self.allocator.free(value);
            cursor = null;
            const next_cursor = next orelse break;
            if (next_cursor.len == 0) break;
            cursor = try self.allocator.dupe(u8, next_cursor);
        }

        return messages.toOwnedSlice(allocator);
    }

    /// Builds `/api{path}` with the workspace `location[directory]` scope and
    /// any extra query string. v2 ignores a bare `directory` parameter, so the
    /// bracketed form is the only way to scope requests.
    fn apiPathAlloc(self: *Client, comptime path_fmt: []const u8, args: anytype, extra_query: ?[]const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        try out.appendSlice(self.allocator, "/api");
        const path = try std.fmt.allocPrint(self.allocator, path_fmt, args);
        defer self.allocator.free(path);
        try out.appendSlice(self.allocator, path);

        var separator: u8 = '?';
        if (self.config.working_directory) |directory| {
            try out.append(self.allocator, separator);
            try out.appendSlice(self.allocator, "location%5Bdirectory%5D=");
            try appendPercentEncoded(&out, self.allocator, directory);
            separator = '&';
        }
        if (extra_query) |query| {
            if (query.len > 0) {
                try out.append(self.allocator, separator);
                try out.appendSlice(self.allocator, query);
            }
        }

        return out.toOwnedSlice(self.allocator);
    }

    fn requestJson(
        self: *Client,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
    ) !HttpResponse {
        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ self.endpoint.base_url, path });
        defer self.allocator.free(url);

        var body_writer: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer body_writer.deinit();

        const auth_header = try makeAuthorizationHeaderAlloc(self.allocator, self.config.username, self.endpoint.password);
        defer if (auth_header) |header| self.allocator.free(header.value);

        var headers_storage: [2]std.http.Header = undefined;
        var header_count: usize = 0;
        if (payload != null) {
            headers_storage[header_count] = .{ .name = "content-type", .value = "application/json" };
            header_count += 1;
        }
        if (auth_header) |header| {
            headers_storage[header_count] = header;
            header_count += 1;
        }

        var threaded = std.Io.Threaded.init_single_threaded;
        var http_client: std.http.Client = .{ .allocator = self.allocator, .io = threaded.io() };
        defer http_client.deinit();

        const result = try http_client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            // The client reads a 204 without a length until the connection
            // ends, which OpenCode otherwise leaves open for seconds.
            .keep_alive = false,
            .response_writer = &body_writer.writer,
            .extra_headers = headers_storage[0..header_count],
        });

        return .{
            .status = result.status,
            .body = try body_writer.toOwnedSlice(),
        };
    }
};

// Service discovery -----------------------------------------------------------

const ServiceRegistration = struct {
    url: []u8,
    password: ?[]u8,
    pid: ?u32 = null,

    fn deinit(self: *ServiceRegistration, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        if (self.password) |value| allocator.free(value);
    }
};

fn resolveEndpoint(allocator: std.mem.Allocator, config: Config) !Endpoint {
    if (config.base_url) |base_url| {
        var endpoint = try Endpoint.init(allocator, base_url, config.password);
        errdefer endpoint.deinit(allocator);
        if (!checkHealth(allocator, endpoint.base_url, config.username, endpoint.password)) {
            return error.OpencodeServerUnavailable;
        }
        return endpoint;
    }

    if (try discoverHealthyService(allocator, config)) |endpoint| {
        // Whoever starts it at this moment notes it.
        if (service_launch_mutex.inner.tryLock()) {
            defer service_launch_mutex.unlock();
            noteOwnService(allocator);
        }
        return endpoint;
    }
    if (!config.launch_if_missing) return error.OpencodeServerUnavailable;

    service_launch_mutex.lock();
    defer service_launch_mutex.unlock();

    if (try discoverHealthyService(allocator, config)) |endpoint| {
        noteOwnService(allocator);
        return endpoint;
    }

    try startBackgroundService(allocator, config);

    var attempt: usize = 0;
    while (attempt < MAX_HEALTH_WAIT_ATTEMPTS) : (attempt += 1) {
        if (try discoverHealthyService(allocator, config)) |endpoint| {
            noteOwnService(allocator);
            return endpoint;
        }
        sleepMs(200);
    }
    return error.OpencodeServerUnavailable;
}

fn discoverHealthyService(allocator: std.mem.Allocator, config: Config) !?Endpoint {
    var registration = (readServiceRegistrationAlloc(allocator) catch |err| {
        log.debug("opencode service registration unreadable: {s}", .{@errorName(err)});
        return null;
    }) orelse return null;
    defer registration.deinit(allocator);

    var endpoint = try Endpoint.init(allocator, registration.url, registration.password);
    errdefer endpoint.deinit(allocator);
    if (!checkHealth(allocator, endpoint.base_url, config.username, endpoint.password)) {
        endpoint.deinit(allocator);
        return null;
    }
    return endpoint;
}

/// `service start` daemonizes the shared service itself and exits once the
/// registration file is written, so waiting for the CLI is bounded.
fn startBackgroundService(allocator: std.mem.Allocator, config: Config) !void {
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();

    const executable = try process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, config.executable);
    defer allocator.free(executable);

    const argv = [_][]const u8{ executable, "service", "start" };

    var threaded_spawn = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded_spawn.deinit();
    var child = try platform_process.spawn(allocator, threaded_spawn.io(), .{
        .argv = argv[0..],
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
        .environ_map = &env_map,
        .for_all_chats = true,
        .scope = .agent,
        // The service must outlive Verde; keep it out of any Verde-owned tree.
        .own_process_tree = false,
    });
    if (child.processId()) |pid| {
        agent_runs.noteStart(pid, .opencode_service);
        service_starter = peer_process.identify(pid);
    }
    const term = try child.wait(threaded_spawn.io());
    switch (term) {
        .exited => |code| if (code != 0) {
            log.warn("opencode service start exited with code {d}", .{code});
        },
        else => log.warn("opencode service start ended abnormally", .{}),
    }
}

/// What has started a service whose own process isn't noted yet. Guarded by
/// `service_launch_mutex`.
var service_starter: ?peer_process.Process = null;

/// Notes the process of the service that Verde has started, once it is there:
/// daemon/caller_check.zig tells it from one that an agent starts.
fn noteOwnService(allocator: std.mem.Allocator) void {
    const starter = service_starter orelse return;
    const registration = (readServiceRegistrationAlloc(allocator) catch return) orelse return;
    defer {
        var read = registration;
        read.deinit(allocator);
    }
    const service = peer_process.identify(registration.pid orelse return) orelse return;
    service_starter = null;
    // Somebody else's: from before, or from within another agent.
    if (service.started < starter.started) return;
    var buffer: [4096]u8 = undefined;
    if (own_scope.parseUnit(peer_process.unit(service.pid, &buffer) orelse "")) |scope|
        if (scope.kind != .daemon and (scope.kind != .agent or scope.pid != starter.pid)) return;
    agent_runs.noteStart(service.pid, .opencode_service);
}

/// What the OpenCode service on this computer knows of a conversation. The
/// person's own `opencode` uses the same service as Verde's chats.
pub const Conversation = union(enum) {
    /// The conversation, and whose sub-agent it is, up to the first.
    there: struct { ids: []const []const u8, service: u32 },
    not_there,
    /// It doesn't run, or didn't say in time.
    no_answer,
};

/// The process of the service, as its file names it. It needn't run any more.
pub fn serviceProcess(arena: std.mem.Allocator) ?u32 {
    const registration = (readServiceRegistrationAlloc(arena) catch |err| {
        peer_process.noteError(err);
        return null;
    }) orelse return null;
    return registration.pid;
}

const CONVERSATION_TIMEOUT_MS: u64 = 1_500;

/// Strings live in `arena`. Never starts the service, and takes no longer than
/// a request may wait.
pub fn askConversation(arena: std.mem.Allocator, id: []const u8) Conversation {
    if (id.len == 0) return .no_answer;
    if (!isId(id)) return .not_there;
    var endpoint = (discoverHealthyService(arena, .{ .allocator = arena }) catch return .no_answer) orelse return .no_answer;
    defer endpoint.deinit(arena);
    return askConversationAt(arena, .{ .allocator = arena, .base_url = endpoint.base_url, .password = endpoint.password }, endpoint, id) catch .no_answer;
}

fn isId(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return text.len > 0;
}

fn askConversationAt(arena: std.mem.Allocator, config: Config, endpoint: Endpoint, id: []const u8) !Conversation {
    return (try inTime(Conversation, followConversation, .{ arena, config, endpoint, id })) orelse .no_answer;
}

/// Null when `ask` takes longer than a request may wait.
fn inTime(comptime Answer: type, comptime ask: anytype, about: anytype) !?Answer {
    const Event = union(enum) { answer: anyerror!Answer, timeout: std.Io.Cancelable!void };
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var results: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.answer, ask, .{io} ++ about);
    try select.concurrent(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromMilliseconds(CONVERSATION_TIMEOUT_MS), std.Io.Clock.awake });
    return switch (try select.await()) {
        .answer => |answer| try answer,
        .timeout => null,
    };
}

fn followConversation(io: std.Io, arena: std.mem.Allocator, config: Config, endpoint: Endpoint, id: []const u8) anyerror!Conversation {
    const info = (try fetchData(arena, io, config, endpoint, "/api/info")) orelse return .no_answer;
    const service = info.object.get("pid") orelse return .no_answer;
    if (service != .integer) return .no_answer;
    var ids: std.ArrayList([]const u8) = .empty;
    var next = id;
    while (ids.items.len < MAX_SUBAGENT_DEPTH) {
        const answer = (try fetchData(arena, io, config, endpoint, try std.fmt.allocPrint(arena, "/api/session/{s}", .{next}))) orelse
            return if (ids.items.len == 0) .not_there else .no_answer;
        const session = getObjectField(answer, "data") orelse return .no_answer;
        if (!std.mem.eql(u8, getOptionalObjectString(session, "id") orelse "", next)) return .no_answer;
        try ids.append(arena, next);
        next = getOptionalObjectString(session, "parentID") orelse
            return .{ .there = .{ .ids = ids.items, .service = std.math.cast(u32, service.integer) orelse return .no_answer } };
    }
    return .no_answer;
}

pub const Shell = union(enum) {
    /// The conversation that opened it.
    of: []const u8,
    not_there,
    no_answer,
};

/// Whose shell one of the processes `pids` is, by what the service itself says.
/// It lists its shells by folder, so `id`, the conversation that a program in the
/// shell names, only says where to look. Strings live in `arena`.
pub fn askShell(arena: std.mem.Allocator, id: []const u8, pids: []const u32) Shell {
    if (!isId(id)) return .not_there;
    var endpoint = (discoverHealthyService(arena, .{ .allocator = arena }) catch return .no_answer) orelse return .no_answer;
    defer endpoint.deinit(arena);
    return askShellAt(arena, .{ .allocator = arena, .base_url = endpoint.base_url, .password = endpoint.password }, endpoint, id, pids) catch .no_answer;
}

fn askShellAt(arena: std.mem.Allocator, config: Config, endpoint: Endpoint, id: []const u8, pids: []const u32) !Shell {
    return (try inTime(Shell, followShell, .{ arena, config, endpoint, id, pids })) orelse .no_answer;
}

fn followShell(io: std.Io, arena: std.mem.Allocator, config: Config, endpoint: Endpoint, id: []const u8, pids: []const u32) anyerror!Shell {
    const session = (try fetchData(arena, io, config, endpoint, try std.fmt.allocPrint(arena, "/api/session/{s}", .{id}))) orelse return .not_there;
    const location = getObjectField(getObjectField(session, "data") orelse return .no_answer, "location") orelse return .no_answer;
    var path: std.Io.Writer.Allocating = .init(arena);
    try path.writer.writeAll("/api/shell?location%5Bdirectory%5D=");
    try std.Uri.Component.percentEncode(&path.writer, getOptionalObjectString(location, "directory") orelse return .no_answer, std.ascii.isAlphanumeric);
    const answer = (try fetchData(arena, io, config, endpoint, path.written())) orelse return .no_answer;
    const shells = getObjectField(answer, "data") orelse return .no_answer;
    if (shells != .array) return .no_answer;
    for (shells.array.items) |shell| {
        const pid = jsonInteger(getObjectField(shell, "pid")) orelse continue;
        if (!std.mem.eql(u8, getOptionalObjectString(shell, "status") orelse "", "running")) continue;
        for (pids) |one| if (one == pid)
            return .{ .of = getOptionalObjectString(getObjectField(shell, "metadata") orelse return .no_answer, "sessionID") orelse return .no_answer };
    }
    return .not_there;
}

/// Null when there is no such thing.
fn fetchData(arena: std.mem.Allocator, io: std.Io, config: Config, endpoint: Endpoint, path: []const u8) !?std.json.Value {
    var body: std.Io.Writer.Allocating = .init(arena);
    const header = try makeAuthorizationHeaderAlloc(arena, config.username, endpoint.password);
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = try std.mem.concat(arena, u8, &.{ endpoint.base_url, path }) },
        .keep_alive = false,
        .response_writer = &body.writer,
        .extra_headers = if (header) |*one| @as(*const [1]std.http.Header, one) else &.{},
    });
    if (result.status == .not_found) return null;
    if (result.status != .ok) return error.OpencodeRequestFailed;
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{});
    return if (value == .object) value else error.OpencodeRequestFailed;
}

fn serviceRegistrationPathAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |raw| {
        const state_home = std.mem.sliceTo(raw, 0);
        if (state_home.len > 0) {
            return std.fs.path.join(allocator, &.{ state_home, "opencode", "service.json" });
        }
    }
    const home_raw = std.c.getenv("HOME") orelse return error.EnvironmentVariableNotFound;
    const home = std.mem.sliceTo(home_raw, 0);
    if (home.len == 0) return error.EnvironmentVariableNotFound;
    return std.fs.path.join(allocator, &.{ home, ".local", "state", "opencode", "service.json" });
}

fn readServiceRegistrationAlloc(allocator: std.mem.Allocator) !?ServiceRegistration {
    const path = try serviceRegistrationPathAlloc(allocator);
    defer allocator.free(path);

    const contents = readServiceFileAlloc(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(contents);

    return try parseServiceRegistrationAlloc(allocator, contents);
}

/// Every request reads this, so it never waits, as it would for a pipe.
fn readServiceFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const file: std.Io.File = if (@import("builtin").os.tag == .windows)
        try std.Io.Dir.cwd().openFile(io, path, .{})
    else
        .{
            .handle = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0),
            .flags = .{ .nonblocking = true },
        };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotAFile;
    if (stat.size > MAX_SERVICE_FILE_BYTES) return error.StreamTooLong;
    const contents = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(contents);
    // One that is being written is shorter or longer: the next request sees it.
    return if (try file.readPositionalAll(io, contents, 0) == contents.len) contents else error.EndOfStream;
}

fn parseServiceRegistrationAlloc(allocator: std.mem.Allocator, contents: []const u8) !?ServiceRegistration {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, contents, .{});
    defer parsed.deinit();

    const url = getOptionalObjectString(parsed.value, "url") orelse return null;
    if (std.mem.trim(u8, url, &std.ascii.whitespace).len == 0) return null;
    const owned_url = try allocator.dupe(u8, url);
    errdefer allocator.free(owned_url);
    const password = getOptionalObjectString(parsed.value, "password");
    return .{
        .url = owned_url,
        .password = if (password) |value| try allocator.dupe(u8, value) else null,
        .pid = if (jsonInteger(getObjectField(parsed.value, "pid"))) |pid| std.math.cast(u32, pid) else null,
    };
}

// Health probes must complete in bounded time. A wedged server that accepts
// TCP but never answers (observed live 2026-07-15) previously blocked forever
// inside std.http.Client.fetch — which has no read timeout — hanging the
// provider-readiness worker and app shutdown, which joins that worker. So the
// probe speaks minimal HTTP/1.1 over a stream raced against a std.Io timeout.
//
// The probe targets `GET /api/info`: 2.0 GA dropped the beta `/api/health`
// route (404), and `/api/info` is the cheapest authenticated JSON route
// (`{version, pid, urls}`) that proves the service is alive and the
// registered password is accepted. Non-`/api` paths must not be used: the
// bundled web UI answers every unknown path with `200 text/html`.
fn checkHealth(allocator: std.mem.Allocator, base_url: []const u8, username: ?[]const u8, password: ?[]const u8) bool {
    return probeHealthBounded(allocator, base_url, username, password) catch |err| {
        log.debug("opencode health probe failed: {s}", .{@errorName(err)});
        return false;
    };
}

fn probeHealthBounded(allocator: std.mem.Allocator, base_url: []const u8, username: ?[]const u8, password: ?[]const u8) !bool {
    const uri = try std.Uri.parse(base_url);
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    // Raw host like 0.16 Uri.getHost: HostName.fromUri rejects IP literals.
    const host = (uri.host orelse return error.UriMissingHost).toRaw(&host_buffer) catch return error.NameTooLong;
    const port: u16 = uri.port orelse 80;

    // The service registers a literal loopback address; a hostname needing
    // DNS is never expected, so report unhealthy rather than fall back to an
    // unbounded fetch.
    const address = try std.Io.net.IpAddress.parse(host, port);

    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Threaded Io has no connect-timeout support yet. Loopback connects
    // resolve immediately (accept or ECONNREFUSED), so the receive timeout
    // below is the guard that matters for a live-but-stuck service.
    var stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const auth_header = try makeAuthorizationHeaderAlloc(allocator, username, password);
    defer if (auth_header) |header| allocator.free(header.value);
    const request = if (auth_header) |header|
        try std.fmt.allocPrint(
            allocator,
            "GET /api/info HTTP/1.1\r\nHost: {s}:{d}\r\n{s}: {s}\r\nConnection: close\r\n\r\n",
            .{ host, port, header.name, header.value },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "GET /api/info HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
            .{ host, port },
        );
    defer allocator.free(request);

    try streamWriteAllWithIo(io, stream, request);

    // Only the status line matters; 128 bytes is ample for
    // "HTTP/1.1 200 OK\r\n" plus slack for unusual reason phrases.
    const Event = union(enum) {
        read: std.Io.net.Stream.Reader.Error!usize,
        timeout: std.Io.Cancelable!void,
    };
    var response_buffer: [128]u8 = undefined;
    var result_buffer: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &result_buffer);
    defer select.cancelDiscard();

    var filled: usize = 0;
    try select.concurrent(.read, streamReadSomeWithIo, .{ io, stream, response_buffer[filled..] });
    try select.concurrent(.timeout, std.Io.sleep, .{
        io,
        std.Io.Duration.fromMilliseconds(HEALTH_PROBE_RECV_TIMEOUT_MS),
        std.Io.Clock.awake,
    });
    while (filled < response_buffer.len) {
        switch (try select.await()) {
            .read => |result| {
                const read_len = try result;
                if (read_len == 0) break;
                filled += read_len;
                if (std.mem.indexOf(u8, response_buffer[0..filled], "\r\n") != null) break;
                try select.concurrent(.read, streamReadSomeWithIo, .{ io, stream, response_buffer[filled..] });
            },
            .timeout => |result| {
                try result;
                return false;
            },
        }
    }
    return statusLineIsOk(response_buffer[0..filled]);
}

// Shared types and helpers ----------------------------------------------------

const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

const AssistantSnapshot = struct {
    message_id: ?[]u8 = null,
    text: []u8,
    error_message: ?[]u8 = null,
    finish: ?[]u8 = null,
    task_summary: ?[]u8 = null,
    /// Outcome of the `idle` row OpenCode appends when this turn's execution
    /// ends (`succeeded`, `failed`, `interrupted`). Executions that fail
    /// before any model step (e.g. `provider.no-route`) produce no assistant
    /// message, so this row is the only durable terminal signal.
    idle_outcome: ?[]u8 = null,
    idle_error: ?[]u8 = null,
    idle_reason: FailureReason = .other,

    fn deinit(self: *AssistantSnapshot, allocator: std.mem.Allocator) void {
        if (self.message_id) |id| allocator.free(id);
        allocator.free(self.text);
        if (self.error_message) |message| allocator.free(message);
        if (self.finish) |finish| allocator.free(finish);
        if (self.task_summary) |summary| allocator.free(summary);
        if (self.idle_outcome) |outcome| allocator.free(outcome);
        if (self.idle_error) |message| allocator.free(message);
    }

    fn isTerminalForPrompt(self: *const AssistantSnapshot) bool {
        if (self.idle_outcome != null) return true;
        if (self.message_id == null) return false;
        const finish = self.finish orelse return false;
        return !std.mem.eql(u8, finish, "tool-calls") and !std.mem.eql(u8, finish, "unknown");
    }

    fn hasRenderableContent(self: *const AssistantSnapshot) bool {
        if (self.message_id == null) return false;
        if (std.mem.trim(u8, self.text, &std.ascii.whitespace).len > 0) return true;
        return self.error_message != null;
    }
};

/// The turn ends before its prompt is sent. Other causes, such as a session
/// that is gone, keep their own message.
fn refuseUnconfirmedRules(allocator: std.mem.Allocator, request: provider_types.SendPromptRequest, cause: anyerror) anyerror {
    if (cause == error.OpencodeRulesNotConfirmed) reportPromptFailure(allocator, request, "{s}", .{RULES_UNCONFIRMED_MESSAGE});
    return cause;
}

/// A request about the rules that OpenCode turns down is one it doesn't know.
fn asUnconfirmed(err: anyerror) anyerror {
    return if (err == error.OpencodeRequestFailed) error.OpencodeRulesNotConfirmed else err;
}

/// One of OpenCode's permission rules. The last one that matches decides.
const PermissionRule = struct {
    action: []const u8,
    resource: []const u8,
    effect: []const u8,

    fn eql(a: PermissionRule, b: PermissionRule) bool {
        return std.mem.eql(u8, a.action, b.action) and std.mem.eql(u8, a.resource, b.resource) and std.mem.eql(u8, a.effect, b.effect);
    }
};

/// Supervised: OpenCode asks before everything except reading and searching.
const SUPERVISED_FIRST_RULES = [_]PermissionRule{
    .{ .action = "*", .resource = "*", .effect = "ask" },
    .{ .action = "read", .resource = "*", .effect = "allow" },
    .{ .action = "glob", .resource = "*", .effect = "allow" },
    .{ .action = "grep", .resource = "*", .effect = "allow" },
};
/// Tools a supervised chat goes without. Verde has no view for OpenCode's
/// question form, so the agent asks in its reply. The others are tools OpenCode
/// has no approval for: automations, other sessions and new worktrees.
const SUPERVISED_LAST_RULES = [_]PermissionRule{
    .{ .action = "question", .resource = "*", .effect = "deny" },
    .{ .action = "automation_*", .resource = "*", .effect = "deny" },
    .{ .action = "opencode_session_*", .resource = "*", .effect = "deny" },
    .{ .action = "opencode_worktree_create", .resource = "*", .effect = "deny" },
};

/// Session rules outrank the agent's own, among them the user's settings, so
/// those are carried along: what they refuse stays refused and what they ask
/// for still asks (reading `.env` files, by OpenCode's default). What they
/// allow is asked for, except reading and searching. A folder outside the
/// project that they name counts as reading; writing there asks by itself.
fn supervisedRules(arena: std.mem.Allocator, own_rules: []const PermissionRule) ![]const PermissionRule {
    var rules: std.ArrayList(PermissionRule) = .empty;
    try rules.appendSlice(arena, &SUPERVISED_FIRST_RULES);
    for (own_rules) |rule| {
        if (!std.mem.eql(u8, rule.effect, "allow") or isReadingAction(rule.action)) {
            try rules.append(arena, rule);
            continue;
        }
        try rules.append(arena, .{ .action = rule.action, .resource = rule.resource, .effect = "ask" });
        if (!std.mem.eql(u8, rule.action, "*")) continue;
        for (SUPERVISED_FIRST_RULES[1..]) |reading| {
            try rules.append(arena, .{ .action = reading.action, .resource = rule.resource, .effect = "allow" });
        }
    }
    try rules.appendSlice(arena, &SUPERVISED_LAST_RULES);
    return rules.items;
}

fn isReadingAction(action: []const u8) bool {
    for ([_][]const u8{ "read", "glob", "grep", "external_directory" }) |reading| {
        if (std.mem.eql(u8, action, reading)) return true;
    }
    return false;
}

fn areSupervisedRules(rules: []const PermissionRule) bool {
    if (rules.len < SUPERVISED_FIRST_RULES.len + SUPERVISED_LAST_RULES.len) return false;
    return samePermissionRules(rules[0..SUPERVISED_FIRST_RULES.len], &SUPERVISED_FIRST_RULES) and
        samePermissionRules(rules[rules.len - SUPERVISED_LAST_RULES.len ..], &SUPERVISED_LAST_RULES);
}

fn samePermissionRules(a: []const PermissionRule, b: []const PermissionRule) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!left.eql(right)) return false;
    }
    return true;
}

/// Null when a rule has a form Verde doesn't know.
fn parsePermissionRules(arena: std.mem.Allocator, value: std.json.Value) !?[]const PermissionRule {
    if (value != .array) return null;
    const rules = try arena.alloc(PermissionRule, value.array.items.len);
    for (value.array.items, rules) |item, *rule| rule.* = .{
        .action = getOptionalObjectString(item, "action") orelse return null,
        .resource = getOptionalObjectString(item, "resource") orelse return null,
        .effect = getOptionalObjectString(item, "effect") orelse return null,
    };
    return rules;
}

/// A session without an agent of its own uses the default, which OpenCode
/// lists first.
fn findAgent(agents: std.json.Value, agent_id: ?[]const u8) ?std.json.Value {
    if (agents != .array or agents.array.items.len == 0) return null;
    const wanted = agent_id orelse return agents.array.items[0];
    for (agents.array.items) |agent| {
        if (std.mem.eql(u8, getOptionalObjectString(agent, "id") orelse continue, wanted)) return agent;
    }
    return null;
}

const PermissionRequester = enum { chat, subagent };

/// Whether this daemon has given the service work of a supervised chat. What that
/// started may run on after its turn.
pub var ran_supervised: std.atomic.Value(bool) = .init(false);

fn turnLevel(request: provider_types.SendPromptRequest) access_level.Level {
    return if (request.approval_policy == .never) .full_access else .supervised;
}

/// Which of the service's running sessions belong to one chat. OpenCode gives
/// every sub-agent a session of its own, linked by `parentID`.
const ChatSessions = struct {
    allocator: std.mem.Allocator,
    session_id: []const u8,
    /// What the chat's turn runs at.
    level: ?access_level.Level = null,
    /// Session id → whether it descends from `session_id`. A session never
    /// changes its parent, so each one is looked up once.
    descends: std.StringHashMapUnmanaged(bool) = .empty,
    chat_active: bool = false,
    /// Sub-agents that work or wait right now; the ids belong to `descends`.
    working_subagents: std.ArrayListUnmanaged([]const u8) = .empty,
    had_subagents: bool = false,
    /// Consecutive looks at which neither the chat nor a sub-agent was running.
    rest_polls: usize = 0,

    fn deinit(self: *ChatSessions) void {
        var it = self.descends.keyIterator();
        while (it.next()) |id| self.allocator.free(id.*);
        self.descends.deinit(self.allocator);
        self.working_subagents.deinit(self.allocator);
    }
};

const EventStreamHandle = struct {
    worker: std.Thread,
    context: *EventStreamContext,
};

const EventStreamOpenState = enum {
    starting,
    ready,
    failed,
};

const EventStreamContext = struct {
    allocator: std.mem.Allocator,
    base_url: []const u8,
    username: ?[]const u8,
    password: ?[]const u8,
    working_directory: ?[]const u8,
    session_id: []u8,
    request: provider_types.SendPromptRequest,
    child: ?platform_process.OwnedChild = null,
    streamed_text: std.ArrayListUnmanaged(u8) = .empty,
    /// Tool call id → tool name, so success/failure events can be titled and
    /// classified. Child-session calls share the map: OpenCode call ids are
    /// unique across the service, and only the name lookup is shared.
    tool_names: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Child session id → the parent subagent call its activity streams into.
    /// Only the SSE worker touches this, so it needs no lock.
    child_subagents: std.StringHashMapUnmanaged(ChildSubagent) = .empty,
    /// Dedup keys (`assistantMessageID:eventID`) for `session.step.ended` usage
    /// events already forwarded to `on_usage`. Only touched by the SSE worker.
    emitted_usage_keys: std.StringHashMapUnmanaged(void) = .empty,
    mutex: Mutex = .{},
    condition: Condition = .{},
    open_state: EventStreamOpenState = .starting,
    stop_requested: bool = false,
    session_terminal: bool = false,
    /// Message from `session.execution.failed`, guarded by `mutex`.
    execution_error: ?[]u8 = null,
    /// That failure is one signing in resolves, guarded by `mutex`.
    execution_failure_reason: FailureReason = .other,

    fn deinit(self: *EventStreamContext) void {
        self.allocator.free(self.session_id);
        if (self.execution_error) |message| self.allocator.free(message);
        self.streamed_text.deinit(self.allocator);
        var it = self.tool_names.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.tool_names.deinit(self.allocator);
        var child_it = self.child_subagents.iterator();
        while (child_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.child_subagents.deinit(self.allocator);
        var usage_it = self.emitted_usage_keys.keyIterator();
        while (usage_it.next()) |key| self.allocator.free(key.*);
        self.emitted_usage_keys.deinit(self.allocator);
    }
};

/// Live link from a `task`/`subagent` child session to the parent tool call
/// whose append-only transcript its activity streams into.
const ChildSubagent = struct {
    call_id: []u8,
    /// Newest completed child answer. OpenCode's subagent tool result content
    /// is only a `<subagent sessionID=… />` marker, so the parent card's
    /// `Output:` has to come from the child's own stream.
    final_text: ?[]u8 = null,
    /// `assistantMessageID:ordinal` of blocks already appended, so a repeated
    /// `session.text.ended` cannot duplicate a bubble in the durable transcript.
    emitted_text: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *ChildSubagent, allocator: std.mem.Allocator) void {
        allocator.free(self.call_id);
        if (self.final_text) |text| allocator.free(text);
        var it = self.emitted_text.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        self.emitted_text.deinit(allocator);
    }
};

fn stringifyAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    if (@TypeOf(value) == std.json.Value) return tool_json.valueAlloc(allocator, value, .{});
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{
        .writer = &writer.writer,
        .options = .{},
    };
    try stringify.write(value);
    return writer.toOwnedSlice();
}

fn encodeBase64Alloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const size = std.base64.standard.Encoder.calcSize(bytes.len);
    const out = try allocator.alloc(u8, size);
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}

fn appendDecimal(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: usize) !void {
    var buffer: [20]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{d}", .{value});
    try list.appendSlice(allocator, text);
}

/// RFC 3986 unreserved characters pass through; everything else is `%XX`.
fn appendPercentEncoded(list: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8) !void {
    const HEX = "0123456789ABCDEF";
    for (raw) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try list.append(allocator, byte);
        } else {
            try list.appendSlice(allocator, &.{ '%', HEX[byte >> 4], HEX[byte & 0x0F] });
        }
    }
}

fn streamReadSomeWithIo(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) std.Io.net.Stream.Reader.Error!usize {
    var reader_buffer: [0]u8 = .{};
    var reader = stream.reader(io, &reader_buffer);
    var buffers: [1][]u8 = .{buffer};
    return reader.interface.readVec(&buffers) catch |err| switch (err) {
        error.EndOfStream => 0,
        error.ReadFailed => reader.err orelse error.Unexpected,
    };
}

fn streamWriteAllWithIo(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn readEventStreamLine(reader: *std.Io.Reader, line_writer: *std.Io.Writer.Allocating, max_line_bytes: usize) !?[]const u8 {
    line_writer.clearRetainingCapacity();
    const line_len = try reader.streamDelimiterLimit(&line_writer.writer, '\n', .limited(max_line_bytes));
    const next = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return if (line_len == 0) null else line_writer.written(),
        else => |read_err| return read_err,
    };
    std.debug.assert(next == '\n');
    reader.toss(1);
    return line_writer.written();
}

fn discardEventStreamLineRemainder(reader: *std.Io.Reader) !bool {
    _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return false,
        else => |read_err| return read_err,
    };
    return true;
}

// Accepts any HTTP version ("HTTP/1.1 200 OK", "HTTP/1.0 200 ...").
fn statusLineIsOk(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "HTTP/")) return false;
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
    if (line.len < space + 4) return false;
    return std.mem.eql(u8, line[space + 1 .. space + 4], "200");
}

fn makeAuthorizationHeaderAlloc(allocator: std.mem.Allocator, username: ?[]const u8, password: ?[]const u8) !?std.http.Header {
    const actual_password = password orelse return null;
    const actual_username = username orelse DEFAULT_SERVICE_USERNAME;
    const combined = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ actual_username, actual_password });
    defer allocator.free(combined);
    const encoded = try encodeBase64Alloc(allocator, combined);
    defer allocator.free(encoded);
    const value = try std.fmt.allocPrint(allocator, "Basic {s}", .{encoded});
    return .{ .name = "authorization", .value = value };
}

fn getObjectField(value: std.json.Value, field: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(field);
}

fn getOptionalObjectString(value: std.json.Value, field: []const u8) ?[]const u8 {
    const field_value = getObjectField(value, field) orelse return null;
    return switch (field_value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonBool(value: ?std.json.Value) ?bool {
    const actual = value orelse return null;
    return switch (actual) {
        .bool => |flag| flag,
        else => null,
    };
}

fn jsonInteger(value: ?std.json.Value) ?i64 {
    const actual = value orelse return null;
    return switch (actual) {
        .integer => |number| number,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn normalizeUnixTimestamp(value: ?i64) ?i64 {
    const timestamp = value orelse return null;
    if (timestamp >= 1_000_000_000_000) return @divFloor(timestamp, 1000);
    return timestamp;
}

fn messageType(value: std.json.Value) ?[]const u8 {
    return getOptionalObjectString(value, "type");
}

fn messageIs(value: std.json.Value, kind: []const u8) bool {
    const type_name = messageType(value) orelse return false;
    return std.mem.eql(u8, type_name, kind);
}

// Thread import ---------------------------------------------------------------

fn appendImportedApiMessages(
    allocator: std.mem.Allocator,
    messages: *std.ArrayList(provider_types.ChatMessage),
    value: std.json.Value,
) !void {
    if (value != .array) return;

    for (value.array.items) |item| {
        if (item != .object) continue;
        const role = parseImportedApiMessageRole(item) orelse continue;

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);

        switch (role) {
            .user => try appendImportedUserText(allocator, &body, item),
            .assistant => try appendImportedAssistantText(allocator, &body, item),
            .system => {},
        }

        const trimmed = std.mem.trim(u8, body.items, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;

        try messages.append(allocator, .{
            .role = role,
            .author = try allocator.dupe(u8, importedAuthorForRole(role)),
            .body = try allocator.dupe(u8, trimmed),
        });
    }
}

fn parseImportedApiMessageRole(item: std.json.Value) ?provider_types.MessageRole {
    const type_name = messageType(item) orelse return null;
    if (std.mem.eql(u8, type_name, "user")) return .user;
    if (std.mem.eql(u8, type_name, "assistant")) return .assistant;
    return null;
}

fn importedAuthorForRole(role: provider_types.MessageRole) []const u8 {
    return switch (role) {
        .user => "You",
        .assistant => "OpenCode",
        .system => "System",
    };
}

fn appendImportedUserText(allocator: std.mem.Allocator, body: *std.ArrayList(u8), item: std.json.Value) !void {
    const text = getOptionalObjectString(item, "text") orelse blk: {
        const payload = getObjectField(item, "payload") orelse break :blk null;
        break :blk getOptionalObjectString(payload, "text");
    };
    if (text) |value| try appendImportedBodySegment(allocator, body, value);

    const files = getObjectField(item, "files") orelse return;
    if (files != .array) return;
    for (files.array.items) |file| {
        const name = getOptionalObjectString(file, "name") orelse blk: {
            const source = getObjectField(file, "source") orelse break :blk null;
            break :blk getOptionalObjectString(source, "uri");
        } orelse continue;
        try appendImportedBodySegment(allocator, body, name);
    }
}

fn appendImportedAssistantText(allocator: std.mem.Allocator, body: *std.ArrayList(u8), item: std.json.Value) !void {
    const text = try extractAssistantTextAlloc(allocator, item);
    defer allocator.free(text);
    try appendImportedBodySegment(allocator, body, text);
}

fn appendImportedBodySegment(
    allocator: std.mem.Allocator,
    body: *std.ArrayList(u8),
    segment: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, segment, &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    if (body.items.len > 0) try body.appendSlice(allocator, "\n\n");
    try body.appendSlice(allocator, trimmed);
}

fn extractSessionUpdatedAt(value: std.json.Value) ?i64 {
    const time_value = getObjectField(value, "time") orelse return null;
    if (time_value == .object) {
        if (jsonInteger(getObjectField(time_value, "updated"))) |updated| {
            return normalizeUnixTimestamp(updated);
        }
        if (jsonInteger(getObjectField(time_value, "created"))) |created| {
            return normalizeUnixTimestamp(created);
        }
    }
    return null;
}

fn sessionDirectory(session_value: std.json.Value) ?[]const u8 {
    const location = getObjectField(session_value, "location") orelse return null;
    return getOptionalObjectString(location, "directory");
}

fn sessionMatchesWorkingDirectory(working_directory: ?[]const u8, session_directory: ?[]const u8) bool {
    const root = working_directory orelse return true;
    const candidate = session_directory orelse return true;
    if (std.mem.eql(u8, candidate, root)) return true;
    if (candidate.len <= root.len) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;

    const separator = std.fs.path.sep;
    return candidate[root.len] == separator;
}

// Models ----------------------------------------------------------------------

/// Parses `GET /api/model` (`{data: [Model.Info]}`); `providers_root` is the
/// optional `GET /api/provider` body used for display names.
/// Signed in means at least one provider with the user's own credential.
/// The service always lists its built-in `opencode` provider with the shared
/// `public` key once its catalog loads; that key serves only free models (a
/// default-model chat fails with `provider.no-route`). Counting it flipped
/// readiness to "ready" mid-`opencode auth login` and disagreed with the
/// offline credential check.
fn authStateFromProviders(providers: std.json.Value) provider_types.AuthState {
    if (providers != .array) return .unknown;
    for (providers.array.items) |provider| {
        if (provider != .object) continue;
        const settings = getObjectField(provider, "settings");
        const api_key = if (settings) |value| getOptionalObjectString(value, "apiKey") else null;
        if (api_key) |key| {
            if (std.mem.eql(u8, key, "public")) continue;
        }
        return .signed_in;
    }
    return .signed_out;
}

fn modelCatalogContains(models: []const provider_types.ModelInfo, full_id: []const u8) bool {
    const provider_id, const model_id = parseModelRef(full_id);
    for (models) |entry| {
        if (std.mem.eql(u8, entry.provider_id, provider_id) and
            std.mem.eql(u8, entry.model_id, model_id)) return true;
    }
    return false;
}

fn parseModelsAlloc(allocator: std.mem.Allocator, root: std.json.Value, providers_root: ?std.json.Value) ![]provider_types.ModelInfo {
    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    errdefer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }

    const list = getObjectField(root, "data") orelse root;
    if (list != .array) return models.toOwnedSlice(allocator);

    for (list.array.items) |model_value| {
        if (model_value != .object) continue;
        if (jsonBool(getObjectField(model_value, "enabled")) == false) continue;

        const provider_id = getOptionalObjectString(model_value, "providerID") orelse continue;
        const model_id = getOptionalObjectString(model_value, "modelID") orelse
            getOptionalObjectString(model_value, "id") orelse continue;
        const model_name = getOptionalObjectString(model_value, "name") orelse model_id;
        const provider_name = providerNameFor(providers_root, provider_id) orelse provider_id;

        const variant_keys = try collectVariantKeysSortedAlloc(allocator, model_value);
        errdefer if (variant_keys) |keys| {
            for (keys) |k| allocator.free(k);
            allocator.free(keys);
        };

        try models.append(allocator, .{
            .provider_id = try allocator.dupe(u8, provider_id),
            .provider_name = try allocator.dupe(u8, provider_name),
            .model_id = try allocator.dupe(u8, model_id),
            .model_name = try allocator.dupe(u8, model_name),
            // v2 exposes reasoning control only through named variants.
            .reasoning_supported = variant_keys != null,
            .reasoning_variant_keys = variant_keys,
        });
    }

    return models.toOwnedSlice(allocator);
}

fn providerNameFor(providers_root: ?std.json.Value, provider_id: []const u8) ?[]const u8 {
    const root = providers_root orelse return null;
    const list = getObjectField(root, "data") orelse root;
    if (list != .array) return null;
    for (list.array.items) |provider| {
        const id = getOptionalObjectString(provider, "id") orelse continue;
        if (!std.mem.eql(u8, id, provider_id)) continue;
        return getOptionalObjectString(provider, "name");
    }
    return null;
}

fn collectVariantKeysSortedAlloc(allocator: std.mem.Allocator, model_value: std.json.Value) !?[][:0]const u8 {
    const variants = getObjectField(model_value, "variants") orelse return null;

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer names.deinit(allocator);
    switch (variants) {
        .array => |items| for (items.items) |variant| {
            const id = switch (variant) {
                .string => |text| text,
                .object => getOptionalObjectString(variant, "id") orelse continue,
                else => continue,
            };
            try names.append(allocator, id);
        },
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| try names.append(allocator, entry.key_ptr.*);
        },
        else => return null,
    }
    if (names.items.len == 0) return null;

    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);

    const out = try allocator.alloc([:0]const u8, names.items.len);
    errdefer {
        for (out) |k| allocator.free(k);
        allocator.free(out);
    }
    for (names.items, 0..) |name, i| {
        out[i] = try allocator.dupeSentinel(u8, name, 0);
    }
    return out;
}

// Assistant messages ----------------------------------------------------------

fn extractAssistantTextAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    const content = getObjectField(value, "content") orelse return allocator.dupe(u8, "");
    if (content != .array) return allocator.dupe(u8, "");

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);

    for (content.array.items) |part| {
        if (part != .object) continue;
        const type_name = getOptionalObjectString(part, "type") orelse continue;
        if (!std.mem.eql(u8, type_name, "text")) continue;
        const chunk = getOptionalObjectString(part, "text") orelse "";
        try text.appendSlice(allocator, chunk);
    }

    return text.toOwnedSlice(allocator);
}

fn extractAssistantErrorMessageAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const error_value = getObjectField(value, "error") orelse return null;
    const message = switch (error_value) {
        .string => |text| text,
        .object => getOptionalObjectString(error_value, "message") orelse return null,
        else => return null,
    };
    return try allocator.dupe(u8, message);
}

/// The newest `idle` row after this turn's user message, if execution ended.
fn findIdleAfterUser(messages_desc: std.json.Value, user_message_id: ?[]const u8) ?std.json.Value {
    if (messages_desc != .array) return null;
    const items = messages_desc.array.items;
    const boundary = findUserBoundary(items, user_message_id);
    for (items[0..boundary]) |item| {
        if (messageIs(item, "idle")) return item;
    }
    return null;
}

fn extractAssistantFinishAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const finish = getOptionalObjectString(value, "finish") orelse return null;
    return try allocator.dupe(u8, finish);
}

fn parseOpenCodeTaskSummary(summary: []const u8) struct { title: []const u8, status: provider_types.ToolCallStatus } {
    if (std.mem.startsWith(u8, summary, "Running subtask: ")) {
        return .{ .title = summary["Running subtask: ".len..], .status = .in_progress };
    }
    if (std.mem.startsWith(u8, summary, "Completed subtask: ")) {
        return .{ .title = summary["Completed subtask: ".len..], .status = .completed };
    }
    if (std.mem.startsWith(u8, summary, "Failed subtask: ")) {
        return .{ .title = summary["Failed subtask: ".len..], .status = .failed };
    }
    if (std.mem.indexOf(u8, summary, " subtask: ")) |index| {
        return .{ .title = summary[index + " subtask: ".len ..], .status = .unknown };
    }
    return .{ .title = summary, .status = .unknown };
}

/// Scans the newest-first message window for the latest assistant step after
/// the anchoring user message and summarizes its subagent tool state.
fn extractLatestAssistantTaskSummaryAlloc(
    allocator: std.mem.Allocator,
    messages_desc: std.json.Value,
    user_message_id: ?[]const u8,
) !?[]u8 {
    if (messages_desc != .array) return null;
    const boundary = findUserBoundary(messages_desc.array.items, user_message_id);

    for (messages_desc.array.items[0..boundary]) |item| {
        if (!messageIs(item, "assistant")) continue;
        if (try extractAssistantTaskSummaryAlloc(allocator, item)) |summary| {
            return summary;
        }
    }

    return null;
}

fn extractAssistantTaskSummaryAlloc(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    const content = getObjectField(value, "content") orelse return null;
    if (content != .array) return null;

    var index = content.array.items.len;
    while (index > 0) {
        index -= 1;
        const part = content.array.items[index];
        if (part != .object) continue;
        const part_type = getOptionalObjectString(part, "type") orelse continue;
        if (!std.mem.eql(u8, part_type, "tool")) continue;
        const tool_name = getOptionalObjectString(part, "name") orelse continue;
        if (!provider_types.isSubagentToolName(tool_name)) continue;

        const state = getObjectField(part, "state") orelse continue;
        const status = getOptionalObjectString(state, "status") orelse continue;
        const title = openCodeTaskTitle(getObjectField(state, "input") orelse .null, "OpenCode task");

        if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "streaming")) {
            return try std.fmt.allocPrint(allocator, "Running subtask: {s}", .{title});
        }
        if (std.mem.eql(u8, status, "completed")) {
            return try std.fmt.allocPrint(allocator, "Completed subtask: {s}", .{title});
        }
        if (std.mem.eql(u8, status, "error")) {
            return try std.fmt.allocPrint(allocator, "Failed subtask: {s}", .{title});
        }

        return try std.fmt.allocPrint(allocator, "{s} subtask: {s}", .{ status, title });
    }

    return null;
}

/// Index of the anchoring user message in a newest-first window: the message
/// with `user_message_id`, else the newest user message. When the anchor has
/// already scrolled out of the window, every message in it belongs to the turn.
fn listsMessage(messages: std.json.Value, id: []const u8) bool {
    if (messages != .array) return false;
    for (messages.array.items) |item| {
        if (std.mem.eql(u8, getOptionalObjectString(item, "id") orelse continue, id)) return true;
    }
    return false;
}

fn findUserBoundary(items_desc: []const std.json.Value, user_message_id: ?[]const u8) usize {
    for (items_desc, 0..) |item, index| {
        if (!messageIs(item, "user")) continue;
        if (user_message_id) |wanted| {
            const id = getOptionalObjectString(item, "id") orelse continue;
            if (std.mem.eql(u8, id, wanted)) return index;
        } else {
            return index;
        }
    }
    return items_desc.len;
}

/// OpenCode creates one assistant message per model step. Prefer the latest
/// visible or terminal step for the current turn while retaining the first
/// step as an in-flight fallback. `messages_desc` is newest-first.
fn findPrimaryAssistantAfterUser(messages_desc: std.json.Value, user_message_id: ?[]const u8) ?std.json.Value {
    if (messages_desc != .array) return null;
    const items = messages_desc.array.items;
    const boundary = findUserBoundary(items, user_message_id);

    var first_assistant: ?std.json.Value = null;
    var reply_assistant: ?std.json.Value = null;
    var index = boundary;
    while (index > 0) {
        index -= 1;
        const item = items[index];
        if (!messageIs(item, "assistant")) continue;

        if (first_assistant == null) first_assistant = item;
        if (assistantMessageHasVisibleText(item) or assistantMessageIsTerminal(item) or assistantMessageHasError(item)) {
            reply_assistant = item;
        }
    }

    return reply_assistant orelse first_assistant;
}

fn assistantMessageHasVisibleText(value: std.json.Value) bool {
    const content = getObjectField(value, "content") orelse return false;
    if (content != .array) return false;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const part_type = getOptionalObjectString(part, "type") orelse continue;
        if (!std.mem.eql(u8, part_type, "text")) continue;
        const text = getOptionalObjectString(part, "text") orelse continue;
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len > 0) return true;
    }
    return false;
}

fn assistantMessageIsTerminal(value: std.json.Value) bool {
    const finish = getOptionalObjectString(value, "finish") orelse return false;
    return !std.mem.eql(u8, finish, "tool-calls") and !std.mem.eql(u8, finish, "unknown");
}

fn assistantMessageHasError(value: std.json.Value) bool {
    const error_value = getObjectField(value, "error") orelse return false;
    return error_value != .null;
}

// Event stream ----------------------------------------------------------------

fn startEventStream(self: *Client, allocator: std.mem.Allocator, session_id: []const u8, request: provider_types.SendPromptRequest) !?EventStreamHandle {
    if (request.on_stream_delta == null and request.on_stream_event == null and request.on_usage == null) return null;

    const owned_session_id = try allocator.dupe(u8, session_id);
    errdefer allocator.free(owned_session_id);

    const context = try allocator.create(EventStreamContext);
    errdefer allocator.destroy(context);

    context.* = .{
        .allocator = allocator,
        .base_url = self.endpoint.base_url,
        .username = self.config.username,
        .password = self.endpoint.password,
        .working_directory = self.config.working_directory,
        .session_id = owned_session_id,
        .request = request,
    };
    errdefer context.deinit();

    const worker = try std.Thread.spawn(.{}, runEventStream, .{context});
    context.mutex.lock();
    while (context.open_state == .starting) {
        context.condition.wait(&context.mutex);
    }
    const open_state = context.open_state;
    context.mutex.unlock();

    if (open_state == .failed) {
        worker.join();
        context.deinit();
        allocator.destroy(context);
        return null;
    }

    return .{
        .worker = worker,
        .context = context,
    };
}

fn runEventStream(context: *EventStreamContext) void {
    streamSessionEvents(context) catch |err| {
        log.warn("OpenCode event stream ended: {s}", .{@errorName(err)});
    };
}

fn eventStreamUrlAlloc(context: *EventStreamContext) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(context.allocator);
    try url.appendSlice(context.allocator, context.base_url);
    try url.appendSlice(context.allocator, "/api/event");
    if (context.working_directory) |directory| {
        try url.appendSlice(context.allocator, "?location%5Bdirectory%5D=");
        try appendPercentEncoded(&url, context.allocator, directory);
    }
    return url.toOwnedSlice(context.allocator);
}

fn streamSessionEvents(context: *EventStreamContext) !void {
    var opened = false;
    defer if (!opened) signalEventStreamOpenState(context, .failed);

    var env_map = try process_env.buildAugmentedEnvMap(context.allocator);
    defer env_map.deinit();

    const curl_executable = try process_env.resolveExecutableInEnvMapAlloc(context.allocator, &env_map, "curl");
    defer context.allocator.free(curl_executable);

    const url = try eventStreamUrlAlloc(context);
    defer context.allocator.free(url);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(context.allocator);

    try argv.appendSlice(context.allocator, &.{
        curl_executable,
        "--no-buffer",
        "--silent",
        "--show-error",
        "-H",
        "accept: text/event-stream",
    });

    var owned_auth_header: ?[]u8 = null;
    defer if (owned_auth_header) |header| context.allocator.free(header);
    if (try makeAuthorizationHeaderAlloc(context.allocator, context.username, context.password)) |header| {
        defer context.allocator.free(header.value);
        owned_auth_header = try std.fmt.allocPrint(context.allocator, "{s}: {s}", .{ header.name, header.value });
        try argv.appendSlice(context.allocator, &.{ "-H", owned_auth_header.? });
    }

    try argv.append(context.allocator, url);

    var threaded_spawn = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded_spawn.deinit();
    const child = try platform_process.spawn(context.allocator, threaded_spawn.io(), .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
        .environ_map = &env_map,
    });

    const stdout = child.child.stdout.?;
    context.mutex.lock();
    context.child = child;
    context.mutex.unlock();
    defer cleanupEventStreamChild(context);

    log.info("OpenCode event stream started session_len={d} pid={d}", .{ context.session_id.len, child.processId() orelse 0 });

    opened = true;
    signalEventStreamOpenState(context, .ready);

    var read_buffer: [64 * 1024]u8 = undefined;
    var threaded_read = std.Io.Threaded.init_single_threaded;
    var file_reader = stdout.reader(threaded_read.io(), &read_buffer);
    var line_writer: std.Io.Writer.Allocating = .init(context.allocator);
    defer line_writer.deinit();

    var event_name: std.ArrayList(u8) = .empty;
    defer event_name.deinit(context.allocator);
    var event_data: std.ArrayList(u8) = .empty;
    defer event_data.deinit(context.allocator);

    event_loop: while (true) {
        if (isEventStreamStopRequested(context)) return;
        const maybe_line = readEventStreamLine(&file_reader.interface, &line_writer, MAX_HTTP_BODY_BYTES) catch |err| switch (err) {
            error.StreamTooLong => {
                if (!try discardEventStreamLineRemainder(&file_reader.interface)) break :event_loop;
                event_name.clearRetainingCapacity();
                event_data.clearRetainingCapacity();
                continue :event_loop;
            },
            else => |read_err| return read_err,
        };
        if (maybe_line == null) break;

        const raw_line = maybe_line.?;
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        if (line.len == 0) {
            if (event_data.items.len > 0) {
                try processEventStreamMessage(context, event_name.items, event_data.items);
            }
            if (isEventStreamStopRequested(context)) return;
            event_name.clearRetainingCapacity();
            event_data.clearRetainingCapacity();
            continue;
        }

        if (line[0] == ':') continue;

        if (std.mem.startsWith(u8, line, "event:")) {
            event_name.clearRetainingCapacity();
            try event_name.appendSlice(context.allocator, std.mem.trimStart(u8, line["event:".len..], " "));
            continue;
        }

        if (std.mem.startsWith(u8, line, "data:")) {
            if (event_data.items.len > 0) {
                try event_data.append(context.allocator, '\n');
            }
            try event_data.appendSlice(context.allocator, std.mem.trimStart(u8, line["data:".len..], " "));
        }
    }

    if (event_data.items.len > 0) {
        try processEventStreamMessage(context, event_name.items, event_data.items);
    }
}

fn signalEventStreamOpenState(context: *EventStreamContext, next: EventStreamOpenState) void {
    context.mutex.lock();
    defer context.mutex.unlock();
    if (context.open_state != .starting) return;
    context.open_state = next;
    context.condition.broadcast();
}

fn signalEventStreamStop(handle: EventStreamHandle) void {
    log.info("stopping OpenCode event stream session_len={d}", .{handle.context.session_id.len});
    handle.context.mutex.lock();
    handle.context.stop_requested = true;
    if (handle.context.child) |*child| child.terminateTree();
    handle.context.mutex.unlock();
    handle.worker.join();
    handle.context.deinit();
    handle.context.allocator.destroy(handle.context);
}

fn isEventStreamStopRequested(context: *EventStreamContext) bool {
    context.mutex.lock();
    defer context.mutex.unlock();
    return context.stop_requested;
}

fn cleanupEventStreamChild(context: *EventStreamContext) void {
    context.mutex.lock();
    var maybe_child = context.child;
    context.child = null;
    context.mutex.unlock();

    if (maybe_child) |*owned_child| {
        if (owned_child.child.id != null) {
            var threaded = std.Io.Threaded.init_single_threaded;
            owned_child.kill(threaded.io());
        }
    }

    log.info("OpenCode event stream exited session_len={d}", .{context.session_id.len});
}

fn processEventStreamMessage(context: *EventStreamContext, raw_event_name: []const u8, raw_event_data: []const u8) !void {
    if (raw_event_data.len == 0) return;

    var parsed = try std.json.parseFromSlice(std.json.Value, context.allocator, raw_event_data, .{});
    defer parsed.deinit();

    const envelope = parseEventEnvelope(parsed.value, raw_event_name) orelse return;
    const event_type = envelope.event_type;
    const properties = envelope.properties;
    if (!eventTargetsSession(properties, context.session_id)) {
        // Task children run in their own session on the same global stream.
        // They must never produce parent rows or end the parent's turn.
        if (getOptionalObjectString(properties, "sessionID")) |child_session_id| {
            try handleChildSessionEvent(context, child_session_id, event_type, envelope.event_id, properties);
        }
        return;
    }

    if (eventTypeIs(event_type, "session.text.delta")) {
        try handleTextDelta(context, properties);
    } else if (eventTypeIs(event_type, "session.step.ended")) {
        try handleStepEnded(context, envelope.event_id, properties);
    } else if (eventTypeIs(event_type, "session.tool.input.started")) {
        try handleToolInputStarted(context, properties);
    } else if (eventTypeIs(event_type, "session.tool.called")) {
        try handleToolCalled(context, properties);
    } else if (eventTypeIs(event_type, "session.tool.progress")) {
        try handleToolProgress(context, properties);
    } else if (eventTypeIs(event_type, "session.tool.success")) {
        try handleToolFinished(context, properties, .completed);
    } else if (eventTypeIs(event_type, "session.tool.failed")) {
        try handleToolFinished(context, properties, .failed);
    } else if (eventTypeIs(event_type, "session.retried")) {
        try emitRetryMessage(context, properties);
    } else if (eventTypeIs(event_type, "session.status")) {
        const status = getObjectField(properties, "status") orelse return;
        if (std.mem.eql(u8, getOptionalObjectString(status, "type") orelse "", "retry")) {
            try emitRetryMessage(context, status);
        }
    } else if (eventTypeIs(event_type, "session.execution.failed")) {
        emitExecutionFailure(context, properties);
        rememberExecutionFailure(context, properties);
        signalEventStreamTerminal(context);
    } else if (eventTypeIs(event_type, "session.execution.succeeded") or
        eventTypeIs(event_type, "session.execution.interrupted") or
        eventTypeIs(event_type, "session.idle"))
    {
        signalEventStreamTerminal(context);
    }
}

/// Live services emit `session.text.delta`; the published schema also names
/// the same events `session.next.text.delta`. Accept both spellings.
fn eventTypeIs(event_type: []const u8, comptime canonical: []const u8) bool {
    if (std.mem.eql(u8, event_type, canonical)) return true;
    if (comptime std.mem.startsWith(u8, canonical, "session.")) {
        const with_next = "session.next." ++ canonical["session.".len..];
        return std.mem.eql(u8, event_type, with_next);
    }
    return false;
}

fn rememberExecutionFailure(context: *EventStreamContext, properties: std.json.Value) void {
    const message = (extractAssistantErrorMessageAlloc(context.allocator, properties) catch null) orelse
        (context.allocator.dupe(u8, "OpenCode could not run this request.") catch return);
    const reason = failureReason(properties);
    context.mutex.lock();
    defer context.mutex.unlock();
    if (context.execution_error) |old| context.allocator.free(old);
    context.execution_error = message;
    context.execution_failure_reason = reason;
}

fn eventStreamExecutionFailureReason(context: *EventStreamContext) FailureReason {
    context.mutex.lock();
    defer context.mutex.unlock();
    return context.execution_failure_reason;
}

const FailureReason = enum {
    /// A provider rejected the credentials; signing in resolves it.
    sign_in,
    /// No provider can serve the model (`provider.no-route`, "Model
    /// unavailable"): the user is signed out, or OpenCode does not offer it.
    model_unavailable,
    other,
};

fn failureReason(value: std.json.Value) FailureReason {
    const error_value = getObjectField(value, "error") orelse return .other;
    const message = switch (error_value) {
        .string => |text| text,
        .object => blk: {
            inline for (.{ "type", "name" }) |field| {
                const kind = getOptionalObjectString(error_value, field) orelse "";
                if (std.ascii.eqlIgnoreCase(kind, "provider.no-route")) return .model_unavailable;
                if (std.ascii.findIgnoreCase(kind, "auth") != null) return .sign_in;
            }
            break :blk getOptionalObjectString(error_value, "message") orelse return .other;
        },
        else => return .other,
    };
    for ([_][]const u8{ "model unavailable", "no route" }) |marker| {
        if (std.ascii.findIgnoreCase(message, marker) != null) return .model_unavailable;
    }
    for ([_][]const u8{ "unauthorized", "not authenticated", "invalid api key", "missing api key" }) |marker| {
        if (std.ascii.findIgnoreCase(message, marker) != null) return .sign_in;
    }
    return .other;
}

fn eventStreamExecutionErrorAlloc(allocator: std.mem.Allocator, context: *EventStreamContext) !?[]u8 {
    context.mutex.lock();
    defer context.mutex.unlock();
    const message = context.execution_error orelse return null;
    return try allocator.dupe(u8, message);
}

fn signalEventStreamTerminal(context: *EventStreamContext) void {
    context.mutex.lock();
    context.session_terminal = true;
    context.mutex.unlock();
}

fn eventStreamReachedTerminal(context: *EventStreamContext) bool {
    context.mutex.lock();
    defer context.mutex.unlock();
    return context.session_terminal;
}

const EventEnvelope = struct {
    event_type: []const u8,
    event_id: ?[]const u8 = null,
    properties: std.json.Value,
};

/// v2 frames are `{"id","type","data":{...}}`; older shapes used `properties`.
fn parseEventEnvelope(root: std.json.Value, event_name: []const u8) ?EventEnvelope {
    if (root == .object) {
        if (getOptionalObjectString(root, "type")) |root_type| {
            const props = getObjectField(root, "data") orelse getObjectField(root, "properties") orelse root;
            return .{
                .event_type = root_type,
                .event_id = getOptionalObjectString(root, "id") orelse getOptionalObjectString(props, "id"),
                .properties = props,
            };
        }
    }

    if (event_name.len == 0) return null;
    return .{
        .event_type = event_name,
        .event_id = getOptionalObjectString(root, "id"),
        .properties = root,
    };
}

fn eventTargetsSession(value: std.json.Value, session_id: []const u8) bool {
    const event_session_id = getOptionalObjectString(value, "sessionID") orelse return false;
    return std.mem.eql(u8, event_session_id, session_id);
}

fn handleTextDelta(context: *EventStreamContext, properties: std.json.Value) !void {
    const delta = getOptionalObjectString(properties, "delta") orelse return;
    if (delta.len == 0) return;

    {
        context.mutex.lock();
        defer context.mutex.unlock();
        try context.streamed_text.appendSlice(context.allocator, delta);
    }

    const on_stream_delta = context.request.on_stream_delta orelse return;
    on_stream_delta(context.request.stream_context, delta);
}

/// OpenCode 2 streams a tool's name once, on `session.tool.input.started`;
/// every later event for that call carries only its id.
fn handleToolInputStarted(context: *EventStreamContext, properties: std.json.Value) !void {
    const call_id = toolCallIdOf(properties) orelse return;
    const tool_name = toolNameOf(properties) orelse return;
    try rememberToolName(context, call_id, tool_name);
}

fn handleToolCalled(context: *EventStreamContext, properties: std.json.Value) !void {
    const call_id = toolCallIdOf(properties) orelse return;
    if (toolNameOf(properties)) |tool_name| try rememberToolName(context, call_id, tool_name);
    const tool_name = lookupToolName(context, call_id) orelse return;

    _ = try emitToolCalled(context.allocator, context.request, tool_name, properties);
}

/// The subagent tool reports `{sessionID, status}` as progress metadata as
/// soon as it has a child session, which is the only pre-completion link
/// between a task call and the session its transcript arrives on.
fn handleToolProgress(context: *EventStreamContext, properties: std.json.Value) !void {
    const call_id = toolCallIdOf(properties) orelse return;
    const tool_name = lookupToolName(context, call_id) orelse return;
    if (openCodeToolKind(tool_name) != .subagent) return;
    const metadata = getObjectField(properties, "metadata") orelse return;
    const child_session_id = getOptionalObjectString(metadata, "sessionID") orelse return;
    try linkChildSubagent(context, child_session_id, call_id);
}

fn handleToolFinished(context: *EventStreamContext, properties: std.json.Value, status: provider_types.ToolCallStatus) !void {
    const call_id = toolCallIdOf(properties) orelse return;

    const tool_name: []const u8 = lookupToolName(context, call_id) orelse "tool";

    _ = try emitToolResult(context.allocator, context.request, tool_name, properties, status);
    emitSubagentFinalOutput(context, call_id, status);
}

/// 2.0 keys tool events by `id`; the beta spelling was `callID`.
fn toolCallIdOf(properties: std.json.Value) ?[]const u8 {
    return getOptionalObjectString(properties, "callID") orelse getOptionalObjectString(properties, "id");
}

/// The beta repeated `tool` on every tool event; 2.0 names it `name` and sends
/// it only with the call's input.
fn toolNameOf(properties: std.json.Value) ?[]const u8 {
    return getOptionalObjectString(properties, "tool") orelse getOptionalObjectString(properties, "name");
}

fn rememberToolName(context: *EventStreamContext, call_id: []const u8, tool_name: []const u8) !void {
    context.mutex.lock();
    defer context.mutex.unlock();
    if (context.tool_names.get(call_id) != null) return;

    const owned_call_id = try context.allocator.dupe(u8, call_id);
    errdefer context.allocator.free(owned_call_id);
    const owned_name = try context.allocator.dupe(u8, tool_name);
    errdefer context.allocator.free(owned_name);
    try context.tool_names.put(context.allocator, owned_call_id, owned_name);
}

fn lookupToolName(context: *EventStreamContext, call_id: []const u8) ?[]const u8 {
    context.mutex.lock();
    defer context.mutex.unlock();
    return context.tool_names.get(call_id);
}

/// The turn puts a sub-agent to work, which then has what the turn has.
fn linkChildSubagent(context: *EventStreamContext, child_session_id: []const u8, call_id: []const u8) !void {
    if (context.child_subagents.contains(child_session_id)) return;
    try codex_conversations.noteOpencode(child_session_id, context.session_id, turnLevel(context.request));

    const owned_session_id = try context.allocator.dupe(u8, child_session_id);
    errdefer context.allocator.free(owned_session_id);
    const owned_call_id = try context.allocator.dupe(u8, call_id);
    errdefer context.allocator.free(owned_call_id);
    try context.child_subagents.put(context.allocator, owned_session_id, .{ .call_id = owned_call_id });
}

fn childSubagentForCall(context: *EventStreamContext, call_id: []const u8) ?*ChildSubagent {
    var it = context.child_subagents.valueIterator();
    while (it.next()) |child| {
        if (std.mem.eql(u8, child.call_id, call_id)) return child;
    }
    return null;
}

fn emitRetryMessage(context: *EventStreamContext, properties: std.json.Value) !void {
    const on_stream_event = context.request.on_stream_event orelse return;
    const attempt = jsonInteger(getObjectField(properties, "attempt")) orelse 0;
    const message = blk: {
        const error_value = getObjectField(properties, "error") orelse break :blk null;
        break :blk switch (error_value) {
            .string => |text| text,
            .object => getOptionalObjectString(error_value, "message"),
            else => null,
        };
    } orelse getOptionalObjectString(properties, "message") orelse "OpenCode is retrying the request.";

    const title = if (attempt > 0)
        try std.fmt.allocPrint(context.allocator, "OpenCode retry {d}", .{attempt})
    else
        try context.allocator.dupe(u8, "OpenCode retry");
    defer context.allocator.free(title);

    on_stream_event(context.request.stream_context, .{ .message = .{
        .title = title,
        .body = message,
    } });
}

fn emitExecutionFailure(context: *EventStreamContext, properties: std.json.Value) void {
    const on_stream_event = context.request.on_stream_event orelse return;
    const error_value = getObjectField(properties, "error") orelse return;
    const message = switch (error_value) {
        .string => |text| text,
        .object => getOptionalObjectString(error_value, "message") orelse return,
        else => return,
    };
    on_stream_event(context.request.stream_context, .{ .message = .{
        .title = "OpenCode error",
        .body = message,
    } });
}

fn openCodeToolKind(tool_name: []const u8) provider_types.ToolCallKind {
    if (provider_types.isSubagentToolName(tool_name)) return .subagent;
    if (std.mem.eql(u8, tool_name, "bash") or std.mem.eql(u8, tool_name, "shell")) return .execute;
    if (std.mem.eql(u8, tool_name, "read")) return .read;
    if (std.mem.eql(u8, tool_name, "edit") or std.mem.eql(u8, tool_name, "write") or std.mem.eql(u8, tool_name, "patch") or
        std.mem.eql(u8, tool_name, "multiedit") or std.mem.eql(u8, tool_name, "apply_patch")) return .edit;
    if (std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "glob") or std.mem.eql(u8, tool_name, "list")) return .search;
    if (std.mem.eql(u8, tool_name, "webfetch") or std.mem.eql(u8, tool_name, "websearch")) return .fetch;

    // OpenCode flattens MCP method names for some servers (for example,
    // `verde:list_processes` arrives as `verde_list_processes`). Treat tools
    // outside its built-in set as MCP calls so those methods remain visible.
    return .mcp;
}

fn openCodeTaskTitle(input: std.json.Value, fallback: []const u8) []const u8 {
    if (getOptionalObjectString(input, "description")) |description| {
        if (std.mem.trim(u8, description, &std.ascii.whitespace).len > 0) return description;
    }
    if (getOptionalObjectString(input, "prompt")) |prompt| {
        if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len > 0) return prompt;
    }
    return fallback;
}

/// Emits a `session.tool.called` event (`{id, input}`) as an in-progress tool row.
fn emitToolCalled(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
    tool_name: []const u8,
    properties: std.json.Value,
) !bool {
    const on_stream_event = request.on_stream_event orelse return false;
    const call_id = toolCallIdOf(properties) orelse return false;
    const input_value = getObjectField(properties, "input") orelse .null;
    const input = if (input_value != .null) try stringifyAlloc(allocator, input_value) else null;
    defer if (input) |value| allocator.free(value);

    const kind = openCodeToolKind(tool_name);
    const title = if (kind == .subagent) openCodeTaskTitle(input_value, tool_name) else tool_name;

    on_stream_event(request.stream_context, .{ .tool_call = .{
        .call_id = call_id,
        .title = title,
        .kind = kind,
        .status = .in_progress,
        .input = input,
    } });
    return true;
}

/// Emits a `session.tool.success` / `session.tool.failed` event as the final tool row.
fn emitToolResult(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
    tool_name: []const u8,
    properties: std.json.Value,
    status: provider_types.ToolCallStatus,
) !bool {
    const on_stream_event = request.on_stream_event orelse return false;
    const call_id = toolCallIdOf(properties) orelse return false;

    const output = try extractToolOutputAlloc(allocator, properties);
    defer if (output) |value| allocator.free(value);

    const error_text = extractToolErrorText(properties);

    const kind = openCodeToolKind(tool_name);
    // Result events often omit `input`. Leave subagent titles empty so the
    // in-progress description from `session.tool.called` is not overwritten
    // with the generic tool name (`task`).
    const input_value = getObjectField(properties, "input") orelse .null;
    const title = if (kind == .subagent) openCodeTaskTitle(input_value, "") else tool_name;

    on_stream_event(request.stream_context, .{ .tool_call = .{
        .call_id = call_id,
        .title = title,
        .kind = kind,
        .status = status,
        .output = output,
        .error_text = error_text,
    } });
    return true;
}

/// `error` is a string on older services and an error object on 2.0.
fn extractToolErrorText(properties: std.json.Value) ?[]const u8 {
    const error_value = getObjectField(properties, "error") orelse return null;
    return switch (error_value) {
        .string => |text| text,
        .object => getOptionalObjectString(error_value, "message"),
        else => null,
    };
}

fn extractToolOutputAlloc(allocator: std.mem.Allocator, properties: std.json.Value) !?[]u8 {
    const content = getObjectField(properties, "content") orelse return null;
    if (content == .string) return try allocator.dupe(u8, content.string);
    if (content != .array) return null;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (content.array.items) |part| {
        const chunk = switch (part) {
            .string => |value| value,
            .object => getOptionalObjectString(part, "text") orelse getOptionalObjectString(part, "uri") orelse continue,
            else => continue,
        };
        if (text.items.len > 0) try text.append(allocator, '\n');
        try text.appendSlice(allocator, chunk);
    }
    if (text.items.len == 0) return null;
    return try text.toOwnedSlice(allocator);
}

// Child subagent transcripts ---------------------------------------------------

/// Cap for one child tool result inside the durable transcript.
const MAX_CHILD_TRANSCRIPT_OUTPUT_BYTES = 4000;

/// Maps one event from a task's child session onto the parent subagent card's
/// append-only `transcript`. Events for sessions Verde has not linked to a
/// running task call are dropped, so unrelated sessions on the shared stream
/// stay out of this turn entirely.
fn jsonFloat(value: ?std.json.Value) ?f64 {
    const actual = value orelse return null;
    const f: f64 = switch (actual) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(f)) f else null;
}

fn jsonNonNegInt(value: ?std.json.Value) ?i64 {
    const n = jsonInteger(value) orelse return null;
    return if (n >= 0) n else null;
}

fn jsonIsNegative(value: ?std.json.Value) bool {
    const n = jsonInteger(value) orelse return false;
    return n < 0;
}

/// Captures per-step token and cost usage from `session.step.ended` /
/// `session.next.step.ended` (for both parent and linked child sessions).
/// Dedupes by `assistantMessageID` + event `id` and folds `reasoning` into `output`.
fn handleStepEnded(context: *EventStreamContext, event_id: ?[]const u8, properties: std.json.Value) !void {
    const on_usage = context.request.on_usage orelse return;

    const msg_id = getOptionalObjectString(properties, "assistantMessageID") orelse
        getOptionalObjectString(properties, "messageID") orelse "";
    const evt_id = event_id orelse getOptionalObjectString(properties, "id") orelse "";

    var key_buf: [256]u8 = undefined;
    const dedup_key: []const u8 = if (msg_id.len > 0 or evt_id.len > 0)
        std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ msg_id, evt_id }) catch ""
    else
        "";

    if (dedup_key.len > 0) {
        if (context.emitted_usage_keys.contains(dedup_key)) return;
        const owned_key = try context.allocator.dupe(u8, dedup_key);
        errdefer context.allocator.free(owned_key);
        try context.emitted_usage_keys.put(context.allocator, owned_key, {});
    }

    var input: ?i64 = null;
    var output: ?i64 = null;
    var cache_read: ?i64 = null;
    var cache_write: ?i64 = null;
    var reasoning: ?i64 = null;

    if (getObjectField(properties, "tokens")) |tokens| if (tokens == .object) {
        input = jsonNonNegInt(getObjectField(tokens, "input"));
        const raw_out_val = getObjectField(tokens, "output");
        const raw_reas_val = getObjectField(tokens, "reasoning");
        const raw_out = jsonNonNegInt(raw_out_val);
        reasoning = jsonNonNegInt(raw_reas_val);
        // OpenCode reports reasoning separately from output: fold it into output.
        if (jsonIsNegative(raw_out_val) or jsonIsNegative(raw_reas_val)) {
            output = null;
        } else if (raw_out != null and reasoning != null) {
            output = raw_out.? +| reasoning.?;
        } else {
            output = raw_out orelse reasoning;
        }
        if (getObjectField(tokens, "cache")) |cache| if (cache == .object) {
            cache_read = jsonNonNegInt(getObjectField(cache, "read"));
            cache_write = jsonNonNegInt(getObjectField(cache, "write"));
        };
        if (cache_read == null) cache_read = jsonNonNegInt(getObjectField(tokens, "cacheRead") orelse getObjectField(tokens, "cache_read"));
        if (cache_write == null) cache_write = jsonNonNegInt(getObjectField(tokens, "cacheWrite") orelse getObjectField(tokens, "cache_write"));
    };

    var cost_micros: ?i64 = null;
    var cost_basis: headless_provider_types.TurnCostBasis = .unavailable;
    if (jsonFloat(getObjectField(properties, "cost"))) |cost_usd| {
        if (cost_usd > 0.0) {
            const scaled = cost_usd * 1_000_000.0;
            if (std.math.isFinite(scaled) and scaled <= 9.0e15) {
                const micros: i64 = @intFromFloat(@round(scaled));
                if (micros > 0) {
                    cost_micros = micros;
                    cost_basis = .estimated;
                }
            }
        }
    }

    if (input == null and output == null and cache_read == null and cache_write == null and cost_micros == null) return;

    var model_buf: [256]u8 = undefined;
    const model: []const u8 = blk: {
        const mid = getOptionalObjectString(properties, "modelID") orelse getOptionalObjectString(properties, "model");
        if (mid) |m| if (m.len > 0) {
            if (getOptionalObjectString(properties, "providerID")) |pid| {
                if (pid.len > 0 and std.mem.indexOfScalar(u8, m, '/') == null) {
                    break :blk std.fmt.bufPrint(&model_buf, "{s}/{s}", .{ pid, m }) catch m;
                }
            }
            break :blk m;
        };
        break :blk context.request.model orelse "";
    };

    on_usage(context.request.stream_context, .{
        .mode = .add,
        .key = dedup_key,
        .model = model,
        .input = input,
        .output = output,
        .cache_read = cache_read,
        .cache_write = cache_write,
        .reasoning = reasoning,
        .cost_micros = cost_micros,
        .currency = "USD",
        .cost_basis = cost_basis,
        .coverage = .all_models,
    });
}

fn handleChildSessionEvent(
    context: *EventStreamContext,
    child_session_id: []const u8,
    event_type: []const u8,
    event_id: ?[]const u8,
    properties: std.json.Value,
) !void {
    const child = context.child_subagents.getPtr(child_session_id) orelse return;

    if (eventTypeIs(event_type, "session.step.ended")) {
        try handleStepEnded(context, event_id, properties);
        return;
    }
    if (eventTypeIs(event_type, "session.tool.input.started")) {
        const call_id = toolCallIdOf(properties) orelse return;
        const tool_name = toolNameOf(properties) orelse return;
        try rememberToolName(context, call_id, tool_name);
        return;
    }
    if (eventTypeIs(event_type, "session.text.ended")) {
        try appendChildText(context, child, properties);
        return;
    }
    if (eventTypeIs(event_type, "session.tool.called")) {
        try appendChildToolUse(context, child, properties);
        return;
    }
    if (eventTypeIs(event_type, "session.tool.success")) {
        try appendChildToolResult(context, child, properties, false);
        return;
    }
    if (eventTypeIs(event_type, "session.tool.failed")) {
        try appendChildToolResult(context, child, properties, true);
        return;
    }
    // `session.text.delta` is a partial block and the transcript is durable;
    // step and reasoning parts have no parent-side row to mirror.
}

/// Child assistant text lands on `session.text.ended`, which carries the whole
/// completed block, so the transcript never stores a half-written answer.
fn appendChildText(context: *EventStreamContext, child: *ChildSubagent, properties: std.json.Value) !void {
    const text = getOptionalObjectString(properties, "text") orelse return;
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return;

    const message_id = getOptionalObjectString(properties, "assistantMessageID") orelse "";
    const ordinal = jsonInteger(getObjectField(properties, "ordinal")) orelse 0;
    const key = try std.fmt.allocPrint(context.allocator, "{s}:{d}", .{ message_id, ordinal });
    errdefer context.allocator.free(key);
    if (child.emitted_text.contains(key)) {
        context.allocator.free(key);
        return;
    }
    try child.emitted_text.put(context.allocator, key, {});

    const owned_final = try context.allocator.dupe(u8, text);
    if (child.final_text) |existing| context.allocator.free(existing);
    child.final_text = owned_final;

    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(context.allocator);
    try appendTranscriptEntry(context.allocator, &lines, .{ .type = "text", .text = text });
    emitChildTranscript(context, child, lines.items);
}

fn appendChildToolUse(context: *EventStreamContext, child: *ChildSubagent, properties: std.json.Value) !void {
    const call_id = toolCallIdOf(properties) orelse return;
    if (toolNameOf(properties)) |tool_name| try rememberToolName(context, call_id, tool_name);
    const tool_name = lookupToolName(context, call_id) orelse "tool";

    const input_value = getObjectField(properties, "input") orelse .null;
    const kind = openCodeToolKind(tool_name);
    const title = if (kind == .subagent) openCodeTaskTitle(input_value, tool_name) else tool_name;
    const input = try childToolInputAlloc(context.allocator, kind, input_value);
    defer if (input) |value| context.allocator.free(value);

    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(context.allocator);
    try appendTranscriptEntry(context.allocator, &lines, .{
        .type = "tool_use",
        .id = call_id,
        .kind = @tagName(kind),
        .title = title,
        .input = input,
    });
    emitChildTranscript(context, child, lines.items);
}

fn appendChildToolResult(
    context: *EventStreamContext,
    child: *ChildSubagent,
    properties: std.json.Value,
    failed: bool,
) !void {
    const call_id = toolCallIdOf(properties) orelse return;

    const output = try extractToolOutputAlloc(context.allocator, properties);
    defer if (output) |value| context.allocator.free(value);
    const error_text = extractToolErrorText(properties);
    const body = if (failed) (error_text orelse output orelse "") else (output orelse "");

    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(context.allocator);
    try appendTranscriptEntry(context.allocator, &lines, .{
        .type = "tool_result",
        .id = call_id,
        .is_error = failed,
        .output = truncateChildTranscriptOutput(body),
    });
    emitChildTranscript(context, child, lines.items);
}

/// Child chunks ride the parent's call id with a null status, so the parent
/// card keeps the status its own `session.tool.*` events set.
fn emitChildTranscript(context: *EventStreamContext, child: *const ChildSubagent, lines: []const u8) void {
    const on_stream_event = context.request.on_stream_event orelse return;
    if (lines.len == 0) return;
    on_stream_event(context.request.stream_context, .{ .tool_call = .{
        .call_id = child.call_id,
        .title = "",
        .kind = .subagent,
        .status = null,
        .transcript = lines,
    } });
}

/// OpenCode's subagent result content is a `<subagent sessionID=… />` marker
/// rather than the answer, so the card's `Output:` is restored from the last
/// block the child streamed.
fn emitSubagentFinalOutput(
    context: *EventStreamContext,
    call_id: []const u8,
    status: provider_types.ToolCallStatus,
) void {
    const on_stream_event = context.request.on_stream_event orelse return;
    const child = childSubagentForCall(context, call_id) orelse return;
    const final_text = child.final_text orelse return;
    if (std.mem.trim(u8, final_text, &std.ascii.whitespace).len == 0) return;

    on_stream_event(context.request.stream_context, .{ .tool_call = .{
        .call_id = call_id,
        .title = "",
        .kind = .subagent,
        .status = status,
        .output = final_text,
    } });
}

fn appendTranscriptEntry(allocator: std.mem.Allocator, lines: *std.ArrayList(u8), entry: anytype) !void {
    const encoded = try stringifyAlloc(allocator, entry);
    defer allocator.free(encoded);
    try lines.appendSlice(allocator, encoded);
    try lines.append(allocator, '\n');
}

/// Shell cards read better with the bare command; everything else keeps the
/// pretty JSON the parent transcript already shows for tool inputs.
fn childToolInputAlloc(
    allocator: std.mem.Allocator,
    kind: provider_types.ToolCallKind,
    input_value: std.json.Value,
) !?[]u8 {
    if (input_value == .null) return null;
    if (kind == .execute) {
        if (getOptionalObjectString(input_value, "command")) |command| {
            return try allocator.dupe(u8, command);
        }
    }
    return try stringifyAlloc(allocator, input_value);
}

/// Trims on a UTF-8 boundary so a truncated result never carries a split
/// sequence into the JSON line.
fn truncateChildTranscriptOutput(text: []const u8) []const u8 {
    if (text.len <= MAX_CHILD_TRANSCRIPT_OUTPUT_BYTES) return text;
    var end: usize = MAX_CHILD_TRANSCRIPT_OUTPUT_BYTES;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// Permissions -----------------------------------------------------------------

/// Summarizes a `Permission.Request` (`action`, `resources`, `message`, `source`).
fn workspaceDirectoryApproved(allocator: std.mem.Allocator, value: std.json.Value, roots: []const []const u8) !bool {
    if (roots.len == 0) return false;
    const action = getOptionalObjectString(value, "action") orelse return false;
    if (!std.mem.eql(u8, action, "external_directory")) return false;
    const resources = getObjectField(value, "resources") orelse return false;
    if (resources != .array or resources.array.items.len == 0) return false;
    var io_state: std.Io.Threaded = .init(allocator, .{});
    defer io_state.deinit();
    for (resources.array.items) |resource| {
        if (resource != .string) return false;
        const path = if (std.mem.endsWith(u8, resource.string, "/*")) resource.string[0 .. resource.string.len - 2] else resource.string;
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfAny(u8, path, "*?[]") != null) return false;
        const real = std.Io.Dir.cwd().realPathFileAlloc(io_state.io(), path, allocator) catch return false;
        defer allocator.free(real);
        for (roots) |root| {
            if (root.len > 0 and (std.mem.eql(u8, real, root) or
                (std.mem.startsWith(u8, real, root) and real.len > root.len and
                    (std.fs.path.isSep(root[root.len - 1]) or std.fs.path.isSep(real[root.len]))))) break;
        } else return false;
    }
    return true;
}

fn buildPermissionReplyBody(allocator: std.mem.Allocator, decision: provider_types.ApprovalDecision) ![]u8 {
    return stringifyAlloc(allocator, .{ .decision = switch (decision) {
        .approve => "once",
        .deny => "reject",
    } });
}

// Diffs -----------------------------------------------------------------------

fn appendSessionDiffFiles(value: std.json.Value, files: *std.ArrayList(provider_types.StreamDiffFile)) !void {
    switch (value) {
        .array => |items| {
            for (items.items) |item| {
                try appendSessionDiffFile(item, files);
            }
        },
        .object => {
            if (getObjectField(value, "data") orelse getObjectField(value, "files")) |nested| {
                try appendSessionDiffFiles(nested, files);
                return;
            }
            try appendSessionDiffFile(value, files);
        },
        else => {},
    }
}

fn appendChangedSessionDiffFilesFromPayload(
    allocator: std.mem.Allocator,
    payload: []const u8,
    current: []const provider_types.StreamDiffFile,
    target: *std.ArrayList(provider_types.StreamDiffFile),
) !void {
    if (std.mem.trim(u8, payload, &std.ascii.whitespace).len == 0) {
        return appendChangedSessionDiffFiles(target, current, &.{});
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    var baseline: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer baseline.deinit(std.heap.page_allocator);
    try appendSessionDiffFiles(parsed.value, &baseline);
    // Decoded paths and patches borrow the JSON arena. Compare before freeing it;
    // only entries borrowed from the caller's current files may escape.
    try appendChangedSessionDiffFiles(target, current, baseline.items);
}

fn appendChangedSessionDiffFiles(
    target: *std.ArrayList(provider_types.StreamDiffFile),
    current: []const provider_types.StreamDiffFile,
    baseline: []const provider_types.StreamDiffFile,
) !void {
    for (current) |file| {
        const existing = findDiffFileByPath(baseline, file.path);
        if (existing) |before| {
            if (diffFilesEqual(before, file)) continue;
        }
        try target.append(std.heap.page_allocator, file);
    }
}

fn findDiffFileByPath(files: []const provider_types.StreamDiffFile, path: []const u8) ?provider_types.StreamDiffFile {
    for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file;
    }
    return null;
}

fn diffFilesEqual(a: provider_types.StreamDiffFile, b: provider_types.StreamDiffFile) bool {
    if (a.additions != b.additions or a.deletions != b.deletions) return false;
    return optionalStringsEqual(a.patch, b.patch);
}

fn optionalStringsEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn appendSessionDiffFile(item: std.json.Value, files: *std.ArrayList(provider_types.StreamDiffFile)) !void {
    if (item != .object) return;

    const path = getOptionalObjectString(item, "file") orelse
        getOptionalObjectString(item, "path") orelse return;
    const patch_text = getOptionalObjectString(item, "patch") orelse
        getOptionalObjectString(item, "diff");
    const patch = if (patch_text) |text|
        if (text.len > 0) text else null
    else
        null;

    try files.append(std.heap.page_allocator, .{
        .path = path,
        .additions = jsonInteger(getObjectField(item, "additions")) orelse countPatchLines(patch, '+'),
        .deletions = jsonInteger(getObjectField(item, "deletions")) orelse countPatchLines(patch, '-'),
        .patch = patch,
    });
}

fn countPatchLines(patch: ?[]const u8, prefix: u8) i64 {
    const diff = patch orelse return 0;
    var count: i64 = 0;
    var it = std.mem.tokenizeScalar(u8, diff, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] != prefix) continue;
        if (line.len >= 3 and std.mem.eql(u8, line[0..3], if (prefix == '+') "+++" else "---")) continue;
        count += 1;
    }
    return count;
}

fn containsString(items: []const []u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

// Request bodies --------------------------------------------------------------

fn buildSessionCreateBody(
    allocator: std.mem.Allocator,
    title: ?[]const u8,
    directory: ?[]const u8,
    request: provider_types.SendPromptRequest,
    rules: ?[]const PermissionRule,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };

    try stringify.beginObject();
    try stringify.objectField("title");
    try stringify.write(title orelse "Verde");
    if (directory) |path| {
        try stringify.objectField("location");
        try stringify.beginObject();
        try stringify.objectField("directory");
        try stringify.write(path);
        try stringify.endObject();
    }
    if (request.model != null) {
        try stringify.objectField("model");
        try writeModelRef(&stringify, request);
    }
    if (rules) |value| {
        try stringify.objectField("permissions");
        try stringify.write(value);
    }
    try stringify.endObject();
    return writer.toOwnedSlice();
}

/// Writes a v2 `Model.Ref` (`{providerID, id, variant?}`); the explicit
/// OpenCode variant wins over the generic reasoning-effort mapping.
fn writeModelRef(stringify: *std.json.Stringify, request: provider_types.SendPromptRequest) !void {
    const provider_id, const model_id = parseModelRef(request.model orelse "");
    try stringify.beginObject();
    try stringify.objectField("providerID");
    try stringify.write(provider_id);
    try stringify.objectField("id");
    try stringify.write(model_id);
    if (request.opencode_variant) |explicit| {
        try stringify.objectField("variant");
        try stringify.write(explicit);
    } else if (reasoningVariantName(request.reasoning_effort)) |variant_name| {
        try stringify.objectField("variant");
        try stringify.write(variant_name);
    }
    try stringify.endObject();
}

/// Builds the `/prompt` body: `{text, files?}` with inline base64 attachments.
fn buildPromptBody(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };

    try stringify.beginObject();
    try stringify.objectField("text");
    try stringify.write(request.prompt);
    if (request.image != null or request.images.len > 0) {
        try stringify.objectField("files");
        try stringify.beginArray();
        if (request.image) |image| {
            // Legacy single-image compatibility: skip when the full images
            // list already carries the same path so one attachment is never
            // inlined (and uploaded) twice.
            if (!promptImagesContainPath(request.images, image.path))
                try writeInlineFile(allocator, &stringify, image.path);
        }
        for (request.images) |image| try writeInlineFile(allocator, &stringify, image.path);
        try stringify.endArray();
    }
    try stringify.endObject();
    return writer.toOwnedSlice();
}

fn promptImagesContainPath(images: []const provider_types.ImageAttachment, path: []const u8) bool {
    for (images) |image| {
        if (std.mem.eql(u8, image.path, path)) return true;
    }
    return false;
}

fn writeInlineFile(allocator: std.mem.Allocator, stringify: *std.json.Stringify, path: []const u8) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, allocator, .limited(MAX_ATTACHMENT_BYTES));
    defer allocator.free(bytes);
    const encoded = try encodeBase64Alloc(allocator, bytes);
    defer allocator.free(encoded);

    try stringify.beginObject();
    try stringify.objectField("data");
    try stringify.write(encoded);
    try stringify.objectField("mime");
    try stringify.write(mimeTypeForPath(path, bytes));
    try stringify.objectField("name");
    try stringify.write(std.fs.path.basename(path));
    try stringify.objectField("source");
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("inline");
    try stringify.endObject();
    try stringify.endObject();
}

fn mimeTypeForPath(path: []const u8, bytes: []const u8) []const u8 {
    if (image_type.sniff(bytes)) |kind| return kind.mime();
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(extension, ".jpg") or std.ascii.eqlIgnoreCase(extension, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(extension, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(extension, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(extension, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(extension, ".txt") or std.ascii.eqlIgnoreCase(extension, ".md")) return "text/plain";
    return "application/octet-stream";
}

fn reasoningVariantName(value: ?provider_types.ReasoningEffort) ?[]const u8 {
    return switch (value orelse return null) {
        .minimal, .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max, .ultra, .persistent => "high",
    };
}

fn parseModelRef(model_ref: []const u8) struct { []const u8, []const u8 } {
    if (std.mem.indexOfScalar(u8, model_ref, '/')) |slash| {
        const provider_id = model_ref[0..slash];
        const model_id = model_ref[slash + 1 ..];
        if (provider_id.len > 0 and model_id.len > 0) {
            return .{ provider_id, model_id };
        }
    }

    return .{ "opencode", model_ref };
}

// Tests -----------------------------------------------------------------------

const OpenCodeTestTranscriptCapture = struct {
    transcript_buffer: [4096]u8 = undefined,
    transcript_len: usize = 0,
    output_buffer: [1024]u8 = undefined,
    output_len: usize = 0,
    transcript_updates: usize = 0,
    events: usize = 0,

    fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
        const self: *OpenCodeTestTranscriptCapture = @ptrCast(@alignCast(context orelse return));
        switch (event) {
            .tool_call => |tool_call| {
                self.events += 1;
                if (tool_call.transcript) |chunk| {
                    const take = @min(chunk.len, self.transcript_buffer.len - self.transcript_len);
                    @memcpy(self.transcript_buffer[self.transcript_len..][0..take], chunk[0..take]);
                    self.transcript_len += take;
                    self.transcript_updates += 1;
                }
                if (tool_call.output) |value| {
                    self.output_len = @min(value.len, self.output_buffer.len);
                    @memcpy(self.output_buffer[0..self.output_len], value[0..self.output_len]);
                }
            },
            else => {},
        }
    }

    fn transcript(self: *const OpenCodeTestTranscriptCapture) []const u8 {
        return self.transcript_buffer[0..self.transcript_len];
    }

    fn output(self: *const OpenCodeTestTranscriptCapture) []const u8 {
        return self.output_buffer[0..self.output_len];
    }
};

fn openCodeTestEventContext(
    session_id: []const u8,
    capture: *OpenCodeTestTranscriptCapture,
) !EventStreamContext {
    return .{
        .allocator = std.testing.allocator,
        .base_url = "http://127.0.0.1:1",
        .username = null,
        .password = null,
        .working_directory = null,
        .session_id = try std.testing.allocator.dupe(u8, session_id),
        .request = .{
            .prompt = "",
            .stream_context = capture,
            .on_stream_event = OpenCodeTestTranscriptCapture.handle,
        },
    };
}

fn feedOpenCodeTestEvents(context: *EventStreamContext, frames: []const []const u8) !void {
    for (frames) |frame| try processEventStreamMessage(context, "", frame);
}

test "OpenCode child subagent activity streams into the parent task transcript" {
    var capture: OpenCodeTestTranscriptCapture = .{};
    var context = try openCodeTestEventContext("ses_parent", &capture);
    defer context.deinit();

    try feedOpenCodeTestEvents(&context, &.{
        \\{"type":"session.tool.input.started","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","name":"subagent"}}
        ,
        \\{"type":"session.tool.called","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","input":{"agent":"explore","description":"Explore website package","prompt":"Find the router"}}}
        ,
        \\{"type":"session.tool.progress","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","metadata":{"sessionID":"ses_child","status":"running"}}}
        ,
        \\{"type":"session.tool.input.started","data":{"sessionID":"ses_child","assistantMessageID":"msg_2","id":"call-bash","name":"bash"}}
        ,
        \\{"type":"session.tool.called","data":{"sessionID":"ses_child","assistantMessageID":"msg_2","id":"call-bash","input":{"command":"ls packages"}}}
        ,
        \\{"type":"session.tool.success","data":{"sessionID":"ses_child","assistantMessageID":"msg_2","id":"call-bash","content":[{"type":"text","text":"web_app"}]}}
        ,
        \\{"type":"session.text.ended","data":{"sessionID":"ses_child","assistantMessageID":"msg_2","ordinal":0,"text":"The router lives in web_app."}}
        ,
        // A resent block must not duplicate a bubble in the durable transcript.
        \\{"type":"session.text.ended","data":{"sessionID":"ses_child","assistantMessageID":"msg_2","ordinal":0,"text":"The router lives in web_app."}}
        ,
        \\{"type":"session.tool.success","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","content":[{"type":"text","text":"<subagent sessionID=\"ses_child\" state=\"completed\">"}],"metadata":{"sessionID":"ses_child","status":"completed"}}}
        ,
    });

    try std.testing.expectEqual(@as(usize, 3), capture.transcript_updates);
    try std.testing.expectEqualStrings(
        \\{"type":"tool_use","id":"call-bash","kind":"execute","title":"bash","input":"ls packages"}
    ++ "\n" ++
        \\{"type":"tool_result","id":"call-bash","is_error":false,"output":"web_app"}
    ++ "\n" ++
        \\{"type":"text","text":"The router lives in web_app."}
    ++ "\n",
        capture.transcript(),
    );
    // The `<subagent …>` result marker never carries the answer, so the card's
    // Output is restored from the child's last block.
    try std.testing.expectEqualStrings("The router lives in web_app.", capture.output());
}

test "OpenCode tool input that is very deep is shortened" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try tool_json.nestedAlloc(arena, 300, "[", "]");
    const properties = try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.print("{{\"id\":\"call\",\"input\":{{\"data\":{s}}}}}", .{deep}), .{});

    const Capture = struct {
        shortened: bool = false,
        fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event == .tool_call) self.shortened = std.mem.indexOf(u8, event.tool_call.input orelse "", "[\"…\"]") != null;
        }
    };
    var capture: Capture = .{};
    try std.testing.expect(try emitToolCalled(arena, .{ .prompt = "", .stream_context = &capture, .on_stream_event = Capture.handle }, "edit", properties));
    try std.testing.expect(capture.shortened);

    // The same call by an agent of the agent.
    const input = (try childToolInputAlloc(arena, .edit, getObjectField(properties, "input").?)).?;
    try std.testing.expect(std.mem.indexOf(u8, input, "[\"…\"]") != null);
}

test "OpenCode ignores sessions that are not linked to a running task call" {
    var capture: OpenCodeTestTranscriptCapture = .{};
    var context = try openCodeTestEventContext("ses_parent", &capture);
    defer context.deinit();

    try feedOpenCodeTestEvents(&context, &.{
        \\{"type":"session.text.ended","data":{"sessionID":"ses_other","assistantMessageID":"msg_9","ordinal":0,"text":"unrelated"}}
        ,
        \\{"type":"session.tool.called","data":{"sessionID":"ses_other","id":"call-x","input":{}}}
        ,
        // A child session's idle must not end the parent turn either.
        \\{"type":"session.idle","data":{"sessionID":"ses_other"}}
        ,
    });

    try std.testing.expectEqual(@as(usize, 0), capture.events);
    try std.testing.expect(!eventStreamReachedTerminal(&context));
}

test "oversized SSE lines can be discarded before reading the next event" {
    var reader = std.Io.Reader.fixed("oversized\nok\n");
    var line_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer line_writer.deinit();

    try std.testing.expectError(error.StreamTooLong, readEventStreamLine(&reader, &line_writer, 4));
    try std.testing.expect(try discardEventStreamLineRemainder(&reader));
    try std.testing.expectEqualStrings("ok", (try readEventStreamLine(&reader, &line_writer, 4)).?);
}

test "findPrimaryAssistantAfterUser picks final step after tool calls" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[
        \\  {"id":"final","type":"assistant","finish":"stop","content":[{"type":"text","text":"complete report"}]},
        \\  {"id":"tool-2","type":"assistant","finish":"tool-calls","content":[{"type":"tool","name":"bash"}]},
        \\  {"id":"tool-1","type":"assistant","finish":"tool-calls","content":[{"type":"reasoning","text":"first"}]},
        \\  {"id":"u1","type":"user","text":"test it"},
        \\  {"id":"old","type":"assistant","finish":"stop","content":[{"type":"text","text":"previous turn"}]}
        \\]
    , .{});
    defer parsed.deinit();

    const item = findPrimaryAssistantAfterUser(parsed.value, "u1") orelse return error.TestUnexpectedNull;
    try std.testing.expectEqualStrings("final", getOptionalObjectString(item, "id") orelse return error.TestUnexpectedNull);
}

test "diff progress compares escaped baseline paths and patches while their JSON is alive" {
    const baseline =
        \\{"data":[
        \\  {"file":"src/\u0061.zig","patch":"@@ -1 +1 @@\n-old\n+same\n"},
        \\  {"file":"src/\u0062.zig","patch":"@@ -1 +1 @@\n-old\n+before\n"}
        \\]}
    ;
    const current = [_]provider_types.StreamDiffFile{
        .{ .path = "src/a.zig", .patch = "@@ -1 +1 @@\n-old\n+same\n", .additions = 1, .deletions = 1 },
        .{ .path = "src/b.zig", .patch = "@@ -1 +1 @@\n-old\n+after\n", .additions = 1, .deletions = 1 },
        .{ .path = "src/new.zig", .patch = "+new\n", .additions = 1, .deletions = 0 },
    };
    var changed: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer changed.deinit(std.heap.page_allocator);

    try appendChangedSessionDiffFilesFromPayload(std.testing.allocator, baseline, &current, &changed);
    try std.testing.expectEqual(@as(usize, 2), changed.items.len);
    try std.testing.expectEqualStrings("src/b.zig", changed.items[0].path);
    try std.testing.expectEqualStrings(current[1].patch.?, changed.items[0].patch.?);
    try std.testing.expectEqualStrings("src/new.zig", changed.items[1].path);
    // Results must still refer to the current snapshot after the baseline is freed.
    try std.testing.expectEqual(current[1].path.ptr, changed.items[0].path.ptr);
    try std.testing.expectEqual(current[1].patch.?.ptr, changed.items[0].patch.?.ptr);

    changed.clearRetainingCapacity();
    try appendChangedSessionDiffFilesFromPayload(std.testing.allocator, " \n", &current, &changed);
    try std.testing.expectEqual(current.len, changed.items.len);
}

test "buildPromptBody de-duplicates the legacy image against the full list" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "first.png", .data = "FIRSTBYTES" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "second.png", .data = "SECONDBYTES" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const first_path = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "first.png" });
    defer allocator.free(first_path);
    const second_path = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "second.png" });
    defer allocator.free(second_path);
    const images = [_]provider_types.ImageAttachment{
        .{ .path = first_path },
        .{ .path = second_path },
    };

    // Legacy image mirrors images[0]: each file must inline exactly once.
    const duplicated = try buildPromptBody(allocator, .{
        .prompt = "compare",
        .image = .{ .path = first_path },
        .images = &images,
    });
    defer allocator.free(duplicated);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, duplicated, .{});
    defer parsed.deinit();
    const files = parsed.value.object.get("files").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("first.png", files[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("second.png", files[1].object.get("name").?.string);

    // A distinct legacy image is preserved ahead of the full list.
    const distinct = try buildPromptBody(allocator, .{
        .prompt = "compare",
        .image = .{ .path = second_path },
        .images = &.{.{ .path = first_path }},
    });
    defer allocator.free(distinct);
    var parsed_distinct = try std.json.parseFromSlice(std.json.Value, allocator, distinct, .{});
    defer parsed_distinct.deinit();
    const distinct_files = parsed_distinct.value.object.get("files").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), distinct_files.len);
    try std.testing.expectEqualStrings("second.png", distinct_files[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("first.png", distinct_files[1].object.get("name").?.string);

    // Single legacy-only attachment still inlines.
    const solo = try buildPromptBody(allocator, .{
        .prompt = "compare",
        .image = .{ .path = first_path },
    });
    defer allocator.free(solo);
    var parsed_solo = try std.json.parseFromSlice(std.json.Value, allocator, solo, .{});
    defer parsed_solo.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_solo.value.object.get("files").?.array.items.len);
}

test "workspace directory approval checks real roots and never grants other tools" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "api/sub");
    try tmp.dir.createDirPath(io, "api-other");
    const root = try tmp.dir.realPathFileAlloc(io, "api", a);
    defer a.free(root);
    const sibling = try tmp.dir.realPathFileAlloc(io, "api-other", a);
    defer a.free(sibling);
    const inside = try std.fs.path.join(a, &.{ root, "sub" });
    defer a.free(inside);
    for ([_]struct { action: []const u8, path: []const u8, allowed: bool }{
        .{ .action = "external_directory", .path = root, .allowed = true },
        .{ .action = "external_directory", .path = inside, .allowed = true },
        .{ .action = "external_directory", .path = sibling, .allowed = false },
        .{ .action = "read", .path = inside, .allowed = false },
        .{ .action = "bash", .path = inside, .allowed = false },
    }) |case| {
        const source = try std.json.Stringify.valueAlloc(a, .{ .action = case.action, .resources = [_][]const u8{case.path} }, .{});
        defer a.free(source);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, source, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.allowed, try workspaceDirectoryApproved(a, parsed.value, &.{root}));
    }
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, sibling, "api/escape", .{ .is_directory = true });
        const escape = try std.fs.path.join(a, &.{ root, "escape" });
        defer a.free(escape);
        const source = try std.json.Stringify.valueAlloc(a, .{ .action = "external_directory", .resources = [_][]const u8{escape} }, .{});
        defer a.free(source);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, source, .{});
        defer parsed.deinit();
        try std.testing.expect(!try workspaceDirectoryApproved(a, parsed.value, &.{root}));
    }
}

test "Verde's own service serves every chat its level, and one from an agent's shell no more than that agent's" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const caller_check = @import("../daemon/caller_check.zig");
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var answers: FakeOpenCodeService = .{ .threaded = .init(std.testing.allocator, .{}) };
    try answers.start();
    defer answers.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "opencode");

    // `service start` leaves the service behind and ends. A shell runs below it.
    const executable = try std.fs.path.join(arena, &.{ folder, "service.sh" });
    try tmp.dir.writeFile(io, .{ .sub_path = "service.sh", .flags = .{ .permissions = .fromMode(0o755) }, .data = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\rm -f {0s}/shell
        \\setsid /bin/sh -c 'sleep 60 & echo $! > {0s}/shell; wait' > /dev/null 2>&1 &
        \\while [ ! -s {0s}/shell ]; do sleep 0.02; done
        \\echo "{{\"url\":\"http://127.0.0.1:{1d}\",\"pid\":$!}}" > {0s}/opencode/service.json
        \\
    , .{ folder, answers.port }) });
    const before = std.c.getenv("XDG_STATE_HOME");
    const kept = if (before) |value| try arena.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0) else null;
    _ = c.setenv("XDG_STATE_HOME", (try arena.dupeSentinel(u8, folder, 0)).ptr, 1);
    defer _ = if (kept) |value| c.setenv("XDG_STATE_HOME", value.ptr, 1) else c.unsetenv("XDG_STATE_HOME");
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer service_starter = null;
    defer caller_check.end();
    const H = struct {
        /// With its shell: `setsid` made it a group.
        fn stop(pid: u32) void {
            _ = std.c.kill(-@as(std.c.pid_t, @intCast(pid)), .KILL);
        }
        /// Who a call from the service's shell comes from, in a conversation of
        /// a chat with full access.
        fn asks(a: std.mem.Allocator, dir: std.Io.Dir, conversation: caller_check.Said.Conversation) !caller_check.Caller {
            const text = try dir.readFileAlloc(std.testing.io, "shell", a, .limited(32));
            const shell = try std.fmt.parseInt(u32, std.mem.trimEnd(u8, text, "\n"), 10);
            caller_check.begin(.{ .pid = shell, .accepted = std.math.maxInt(u64) });
            caller_check.settle(.{ .conversation = conversation });
            return caller_check.current();
        }
    };
    const low: caller_check.Agent = .{ .chat = .{ .workspace_id = "w", .thread_id = "low" }, .level = .supervised };
    const full: caller_check.Agent = .{ .chat = .{ .workspace_id = "w", .thread_id = "full" }, .level = .full_access };

    // The supervised chat's turn needs the service first.
    agent_runs.current = agent_runs.beginFor(low.chat, .{ .supervised = true });
    defer agent_runs.current = null;
    var endpoint = try resolveEndpoint(std.testing.allocator, .{ .allocator = std.testing.allocator, .executable = executable, .launch_if_missing = true });
    endpoint.deinit(std.testing.allocator);
    const own = serviceProcess(arena).?;
    defer H.stop(own);
    try std.testing.expectEqual(agent_runs.Whose.opencode_service, agent_runs.whoseIs(peer_process.identify(own).?).?);
    try std.testing.expectEqualDeep(caller_check.Caller{ .agent = full }, try H.asks(arena, tmp.dir, .{ .chat = full }));
    try std.testing.expectEqualDeep(caller_check.Caller{ .agent = low }, try H.asks(arena, tmp.dir, .{ .chat = low }));
    try std.testing.expectEqualDeep(caller_check.Caller.own_agent, try H.asks(arena, tmp.dir, .own));
    try std.testing.expectEqual(access_level.Level.supervised, (try H.asks(arena, tmp.dir, .none)).highestLevel());

    // Its agent starts another one from its shell.
    var agent = try platform_process.spawn(std.testing.allocator, io, .{ .argv = &.{ executable, "service", "start" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .scope = .agent });
    _ = try agent.wait(io);
    const other = serviceProcess(arena).?;
    defer H.stop(other);
    try std.testing.expect(other != own);
    endpoint = try resolveEndpoint(std.testing.allocator, .{ .allocator = std.testing.allocator, .executable = executable, .launch_if_missing = true });
    endpoint.deinit(std.testing.allocator);
    try std.testing.expect(agent_runs.whoseIs(peer_process.identify(other).?) == null);
    try std.testing.expectEqualDeep(caller_check.Caller{ .agent = .{ .chat = full.chat, .level = .supervised } }, try H.asks(arena, tmp.dir, .{ .chat = full }));
    try std.testing.expectEqualDeep(caller_check.Caller{ .agent = low }, try H.asks(arena, tmp.dir, .own));
}

test "the service says whose sub-agent a conversation is" {
    var service: FakeOpenCodeService = .{ .threaded = .init(std.testing.allocator, .{}), .subagent = .{} };
    try service.start();
    defer service.stop();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const endpoint: Endpoint = .{ .base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{service.port}), .password = null };
    const config: Config = .{ .allocator = arena };

    const child = (try askConversationAt(arena, config, endpoint, "ses_grandchild")).there;
    try std.testing.expectEqual(77, child.service);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "ses_grandchild", "ses_child", "ses_1" }), child.ids);
    try std.testing.expectEqual(1, (try askConversationAt(arena, config, endpoint, "ses_other")).there.ids.len);
    try std.testing.expectEqual(Conversation.not_there, try askConversationAt(arena, config, endpoint, "ses_nothere"));
    // Answers with something else, and an id that is no part of a path.
    try std.testing.expectEqual(Conversation.no_answer, try askConversationAt(arena, config, endpoint, "ses_odd"));
    try std.testing.expectEqual(Conversation.not_there, askConversation(arena, "ses_1/../x"));
}

test "the service says which conversation opened a shell" {
    var service: FakeOpenCodeService = .{ .threaded = .init(std.testing.allocator, .{}), .subagent = .{} };
    try service.start();
    defer service.stop();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const endpoint: Endpoint = .{ .base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{service.port}), .password = null };
    const config: Config = .{ .allocator = arena };
    const NOT: Shell = .not_there;
    // What it started counts with it. One of them runs no more.
    for ([_]struct { []const u8, []const u32, Shell }{
        .{ "ses_shell", &.{61}, .{ .of = "ses_shell" } },
        .{ "ses_shell", &.{ 9, 8, 61 }, .{ .of = "ses_shell" } },
        .{ "ses_shell", &.{62}, .{ .of = "ses_kid" } },
        .{ "ses_shell", &.{63}, NOT },
        .{ "ses_shell", &.{ 9, 8 }, NOT },
        .{ "ses_nothere", &.{61}, NOT },
        .{ "ses_1", &.{61}, .no_answer },
    }) |case| try std.testing.expectEqualDeep(case[2], try askShellAt(arena, config, endpoint, case[0], case[1]));
    try std.testing.expectEqual(NOT, askShell(arena, "ses_1/../x", &.{61}));
}

/// A sub-agent of the sub-agent `ses_child` of the chat `ses_1`. It runs until
/// its permission request is answered or it is stopped; the chat then takes
/// one more round. A session of another chat runs next to them all the time.
const FakeSubagent = struct {
    const Answer = enum(u8) { none, once, reject };

    /// Requests at which the chat still works after the sub-agent has ended.
    chat_rounds: usize = 3,
    ended: bool = false,
    answer: std.atomic.Value(Answer) = .init(.none),
    interrupts: std.atomic.Value(usize) = .init(0),
    other_session_touched: std.atomic.Value(bool) = .init(false),

    fn respond(self: *FakeSubagent, path: []const u8, request_body: []const u8) ?[]const u8 {
        if (std.mem.startsWith(u8, path, "/api/session/ses_other/")) self.other_session_touched.store(true, .release);
        if (std.mem.eql(u8, path, "/api/session/active")) {
            if (!self.ended) return "{\"data\":{\"ses_other\":{},\"ses_grandchild\":{}}}";
            if (self.chat_rounds == 0) return "{\"data\":{\"ses_other\":{}}}";
            self.chat_rounds -= 1;
            // First the moment in which nothing of the chat runs.
            if (self.chat_rounds == 2) return "{\"data\":{\"ses_other\":{}}}";
            return "{\"data\":{\"ses_other\":{},\"ses_1\":{}}}";
        }
        if (std.mem.eql(u8, path, "/api/session/ses_grandchild")) return "{\"data\":{\"id\":\"ses_grandchild\",\"parentID\":\"ses_child\"}}";
        if (std.mem.eql(u8, path, "/api/session/ses_child")) return "{\"data\":{\"id\":\"ses_child\",\"parentID\":\"ses_1\"}}";
        if (std.mem.eql(u8, path, "/api/session/ses_1")) return "{\"data\":{\"id\":\"ses_1\"}}";
        if (std.mem.eql(u8, path, "/api/info")) return "{\"version\":\"2.5.1\",\"pid\":77}";
        if (std.mem.eql(u8, path, "/api/session/ses_shell")) return "{\"data\":{\"id\":\"ses_shell\",\"location\":{\"directory\":\"/my work\"}}}";
        if (std.mem.eql(u8, path, "/api/shell?location%5Bdirectory%5D=%2Fmy%20work")) return
        \\{"data":[{"status":"exited","pid":63,"metadata":{"sessionID":"ses_shell"}},{"status":"running","pid":61,"metadata":{"sessionID":"ses_shell"}},{"status":"running","pid":62,"metadata":{"sessionID":"ses_kid"}}]}
        ;
        if (std.mem.eql(u8, path, "/api/session/ses_other")) return "{\"data\":{\"id\":\"ses_other\"}}";
        if (std.mem.eql(u8, path, "/api/session/ses_grandchild/permission")) {
            if (self.ended) return "{\"data\":[]}";
            return
            \\{"data":[{"id":"per_1","sessionID":"ses_grandchild","action":"shell","resources":["make"],"source":{"type":"tool","messageID":"msg_g","id":"call_1"}}]}
            ;
        }
        if (std.mem.eql(u8, path, "/api/session/ses_grandchild/message/msg_g")) return
        \\{"data":{"content":[{"type":"tool","id":"call_1","name":"shell","state":{"input":{"command":"make || true"}}}]}}
        ;
        if (std.mem.eql(u8, path, "/api/session/ses_grandchild/permission/per_1/reply")) {
            self.answer.store(if (std.mem.indexOf(u8, request_body, "once") != null) .once else .reject, .release);
            self.ended = true;
            return "{}";
        }
        if (std.mem.eql(u8, path, "/api/session/ses_grandchild/interrupt")) {
            _ = self.interrupts.fetchAdd(1, .acq_rel);
            self.ended = true;
            return "{}";
        }
        if (std.mem.eql(u8, path, "/api/session/ses_1/message")) {
            if (self.chat_rounds > 0) return
            \\{"data":[{"id":"idle_1","type":"idle","outcome":"succeeded"},{"id":"msg_a1","type":"assistant","finish":"stop","content":[{"type":"text","text":"started"}]},{"id":"msg_user","type":"user","text":"hello"}]}
            ;
            return
            \\{"data":[{"id":"idle_2","type":"idle","outcome":"succeeded"},{"id":"msg_a2","type":"assistant","finish":"stop","content":[{"type":"text","text":"built"}]},{"id":"syn_1","type":"synthetic","text":"report"},{"id":"idle_1","type":"idle","outcome":"succeeded"},{"id":"msg_a1","type":"assistant","finish":"stop","content":[{"type":"text","text":"started"}]},{"id":"msg_user","type":"user","text":"hello"}]}
            ;
        }
        return null;
    }
};

/// The chat `ses_1` with a sub-agent `ses_child`, both with rules that can be
/// set and read back, as `applyAccessRules` uses them.
const FakeRules = struct {
    const Mode = enum { keeps, no_route, forgets };

    mode: Mode = .keeps,
    /// Looks at the plugins until OpenCode has loaded them.
    loading: usize = 2,
    rules: [2]?[]u8 = .{ null, null },
    changes: usize = 0,
    buffer: [8192]u8 = undefined,

    const AGENTS =
        \\{"data":[{"id":"build","permissions":[{"action":"*","resource":"*","effect":"allow"},{"action":"read","resource":"*.env","effect":"ask"},{"action":"shell","resource":"rm *","effect":"deny"},{"action":"shell","resource":"git *","effect":"allow"}]},{"id":"plan","permissions":[{"action":"edit","resource":"*","effect":"deny"}]}]}
    ;

    fn deinit(self: *FakeRules) void {
        for (self.rules) |rules| if (rules) |text| std.testing.allocator.free(text);
    }

    fn respond(self: *FakeRules, method: std.http.Method, path: []const u8, target: []const u8, request_body: []const u8) !?FakeOpenCodeService.Reply {
        if (std.mem.eql(u8, path, "/api/plugin")) {
            if (self.loading == 0) return .{ .body = "{\"data\":[{\"id\":\"opencode.config\"}]}" };
            self.loading -= 1;
            return .{ .body = "{\"data\":[]}" };
        }
        if (std.mem.eql(u8, path, "/api/agent")) {
            // Not complete before the plugins are.
            return .{ .body = if (self.loading == 0) AGENTS else "{\"data\":[{\"id\":\"build\",\"permissions\":[]}]}" };
        }
        if (std.mem.eql(u8, path, "/api/session")) return .{
            .body = if (std.mem.indexOf(u8, target, "parentID=ses_1") != null)
                "{\"data\":[{\"id\":\"ses_child\",\"parentID\":\"ses_1\"}],\"cursor\":{}}"
            else
                "{\"data\":[],\"cursor\":{}}",
        };
        const index: usize = if (std.mem.eql(u8, path, "/api/session/ses_1")) 0 else if (std.mem.eql(u8, path, "/api/session/ses_child")) 1 else return null;
        if (method == .PATCH) {
            if (self.mode == .no_route) return .{ .status = .not_found, .body = "" };
            self.changes += 1;
            if (self.mode == .forgets) return .{ .status = .no_content, .body = "" };
            const start = "{\"permissions\":".len;
            if (self.rules[index]) |text| std.testing.allocator.free(text);
            self.rules[index] = try std.testing.allocator.dupe(u8, request_body[start .. request_body.len - 1]);
            return .{ .status = .no_content, .body = "" };
        }
        return .{ .body = try std.fmt.bufPrint(&self.buffer, "{{\"data\":{{\"id\":\"x\",\"permissions\":{s}}}}}", .{self.rules[index] orelse "null"}) };
    }
};

/// Loopback stand-in for the OpenCode service routes `waitForPromptResult`
/// polls. Bodies are fixed per fixture; interrupts are counted.
const FakeOpenCodeService = struct {
    threaded: std.Io.Threaded,
    listener: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    interrupts: std.atomic.Value(usize) = .init(0),
    prompts: std.atomic.Value(usize) = .init(0),
    messages_body: []const u8 = "{}",
    /// Served for the first requests instead, while `earlier_polls` lasts.
    earlier_messages_body: []const u8 = "",
    earlier_polls: usize = 0,
    active_body: []const u8 = "{\"data\":{}}",
    subagent: ?FakeSubagent = null,
    rules: ?FakeRules = null,
    /// `/model` answers with an empty list while `empty_model_lists` lasts.
    models_body: []const u8 = "{\"data\":[]}",
    providers_body: []const u8 = "{}",
    empty_model_lists: usize = 0,

    const Reply = struct { status: std.http.Status = .ok, body: []const u8 };

    fn start(self: *FakeOpenCodeService) !void {
        const io = self.threaded.io();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.listener = try address.listen(io, .{});
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *FakeOpenCodeService) void {
        const io = self.threaded.io();
        self.stopping.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port)) |address| {
            if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        } else |_| {}
        if (self.thread) |thread| thread.join();
        self.listener.deinit(io);
        self.threaded.deinit();
        if (self.rules) |*rules| rules.deinit();
    }

    fn serve(self: *FakeOpenCodeService) void {
        const io = self.threaded.io();
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;
            self.serveOne(io, stream) catch {};
        }
    }

    fn serveOne(self: *FakeOpenCodeService, io: std.Io, stream: std.Io.net.Stream) !void {
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        const target = request.head.target;
        const method = request.head.method;
        // Reading the body reuses the buffer the target points into.
        const full_target = try std.testing.allocator.dupe(u8, target);
        defer std.testing.allocator.free(full_target);
        const path = full_target[0 .. std.mem.indexOfScalar(u8, full_target, '?') orelse full_target.len];
        var request_body_buf: [8192]u8 = undefined;
        const request_body = if (request.head.content_length != null)
            try request.readerExpectNone(&request_body_buf).allocRemaining(std.testing.allocator, .limited(request_body_buf.len))
        else
            "";
        defer std.testing.allocator.free(request_body);
        if (self.rules) |*rules| if (try rules.respond(method, path, full_target, request_body)) |reply| {
            return request.respond(reply.body, .{ .status = reply.status, .keep_alive = false });
        };
        if (std.mem.endsWith(u8, path, "/prompt")) _ = self.prompts.fetchAdd(1, .acq_rel);
        const subagent_body = if (self.subagent) |*subagent| subagent.respond(if (std.mem.startsWith(u8, full_target, "/api/shell?")) full_target else path, request_body) else null;
        const body = if (subagent_body) |text| text else if (std.mem.endsWith(u8, path, "/interrupt")) blk: {
            _ = self.interrupts.fetchAdd(1, .acq_rel);
            break :blk "{}";
        } else if (std.mem.endsWith(u8, path, "/permission"))
            "{\"data\":[]}"
        else if (std.mem.endsWith(u8, path, "/message")) blk: {
            if (self.earlier_polls == 0) break :blk self.messages_body;
            self.earlier_polls -= 1;
            break :blk self.earlier_messages_body;
        } else if (std.mem.eql(u8, path, "/api/session/active"))
            self.active_body
        else if (std.mem.eql(u8, path, "/api/provider"))
            self.providers_body
        else if (std.mem.eql(u8, path, "/api/model")) blk: {
            if (self.empty_model_lists == 0) break :blk self.models_body;
            self.empty_model_lists -= 1;
            break :blk "{\"data\":[]}";
        } else "{}";
        try request.respond(body, .{
            .status = if (std.mem.eql(u8, path, "/api/session/ses_nothere")) .not_found else .ok,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }
};

const FakeOpenCodeSink = struct {
    stop_after_polls: ?usize = null,
    polls: usize = 0,
    failure_buffer: [512]u8 = undefined,
    failure_len: usize = 0,
    approvals: usize = 0,
    approval_from: provider_types.ApprovalOrigin = .chat,
    approval_command_buffer: [128]u8 = undefined,
    approval_command_len: usize = 0,

    fn approve(context: ?*anyopaque, request: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
        const self: *FakeOpenCodeSink = @ptrCast(@alignCast(context orelse return .deny));
        self.approvals += 1;
        const details = request.details orelse return .deny;
        const command = details.command orelse "";
        self.approval_from = details.from;
        self.approval_command_len = @min(command.len, self.approval_command_buffer.len);
        @memcpy(self.approval_command_buffer[0..self.approval_command_len], command[0..self.approval_command_len]);
        return .approve;
    }

    fn shouldStop(context: ?*anyopaque) bool {
        const self: *FakeOpenCodeSink = @ptrCast(@alignCast(context orelse return false));
        self.polls += 1;
        const limit = self.stop_after_polls orelse return false;
        return self.polls > limit;
    }

    fn onFailure(context: ?*anyopaque, message: []const u8) void {
        const self: *FakeOpenCodeSink = @ptrCast(@alignCast(context orelse return));
        self.failure_len = @min(message.len, self.failure_buffer.len);
        @memcpy(self.failure_buffer[0..self.failure_len], message[0..self.failure_len]);
    }

    fn failure(self: *const FakeOpenCodeSink) []const u8 {
        return self.failure_buffer[0..self.failure_len];
    }
};

fn fakeOpenCodeClient(service: *const FakeOpenCodeService) !Client {
    const allocator = std.testing.allocator;
    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{service.port});
    defer allocator.free(base_url);
    return .{
        .allocator = allocator,
        .config = .{ .allocator = allocator },
        .endpoint = try Endpoint.init(allocator, base_url, null),
        .poll_interval_ms = 0,
        .free_marker_path_override = "",
    };
}

test "OpenCode execution failure before any model step ends the turn with its error" {
    // `provider.no-route` fails the execution before an assistant message
    // exists, and the SSE event can fire before the subscription connects.
    // The durable idle row must still end the turn instead of polling for an hour.
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .messages_body =
        \\{"data":[{"id":"idle_1","type":"idle","outcome":"failed","error":{"type":"provider.no-route","message":"Model unavailable: opencode/gpt-5.5"}},{"id":"msg_user","type":"user","text":"hello"},{"id":"idle_0","type":"idle","outcome":"succeeded"}]}
        ,
        .active_body = "{\"data\":{}}",
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    var sink: FakeOpenCodeSink = .{};
    var capture: OpenCodeTestTranscriptCapture = .{};
    var stream_context = try openCodeTestEventContext("ses_1", &capture);
    defer stream_context.deinit();
    const request: provider_types.SendPromptRequest = .{
        .prompt = "hello",
        .stream_context = &sink,
        .on_failure = FakeOpenCodeSink.onFailure,
        .on_should_stop = FakeOpenCodeSink.shouldStop,
    };
    // No route for the model is what a signed-out OpenCode reports, so it
    // gets the same sign-in card a signed-out Claude does.
    try std.testing.expectError(
        error.OpencodeSignedOut,
        client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_user", "", request, &stream_context),
    );
    try std.testing.expectEqualStrings(SIGN_IN_REQUIRED_MESSAGE, sink.failure());
    try std.testing.expectEqual(@as(usize, 1), sink.polls);

    // Signed in, signing in again would not help.
    service.providers_body = "{\"data\":[{\"id\":\"opencode-go\",\"settings\":{\"apiKey\":\"test\"}}]}";
    var signed_in_request = request;
    signed_in_request.model = "opencode/gpt-5.5";
    try std.testing.expectError(
        error.OpencodeModelUnavailable,
        client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_user", "", signed_in_request, &stream_context),
    );
    try std.testing.expect(std.mem.indexOf(u8, sink.failure(), "opencode/gpt-5.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.failure(), "not signed in") == null);
}

test "OpenCode classifies no-route and auth failures apart" {
    const cases = [_]struct { json: []const u8, expected: FailureReason }{
        .{ .json = "{\"error\":{\"type\":\"provider.no-route\",\"message\":\"Model unavailable: opencode/gpt-5.5\"}}", .expected = .model_unavailable },
        .{ .json = "{\"error\":{\"name\":\"ProviderAuthError\",\"data\":{\"message\":\"bad key\"}}}", .expected = .sign_in },
        .{ .json = "{\"error\":\"401 Unauthorized\"}", .expected = .sign_in },
        .{ .json = "{\"error\":{\"type\":\"provider.overloaded\",\"message\":\"Rate limited, try again\"}}", .expected = .other },
        .{ .json = "{\"error\":\"context window exceeded\"}", .expected = .other },
        .{ .json = "{\"outcome\":\"failed\"}", .expected = .other },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, failureReason(parsed.value));
    }
}

test "OpenCode asks again while the model list is still empty" {
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .models_body = "{\"data\":[{\"providerID\":\"opencode-go\",\"modelID\":\"m1\"}]}",
        .empty_model_lists = 2,
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    const models = try client.listModels(std.testing.allocator);
    defer provider_types.freeModelInfos(std.testing.allocator, models);
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("m1", models[0].model_id);

    // A list that stays empty is an error, never a list without models.
    service.empty_model_lists = MODEL_LIST_ATTEMPTS;
    try std.testing.expectError(error.OpencodeModelsNotReady, client.listModels(std.testing.allocator));
}

test "OpenCode stop ends a turn the service never finishes" {
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .messages_body =
        \\{"data":[{"id":"msg_user","type":"user","text":"hello"}]}
        ,
        .active_body = "{\"data\":{\"ses_1\":{}}}",
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    var sink: FakeOpenCodeSink = .{ .stop_after_polls = 2 };
    var capture: OpenCodeTestTranscriptCapture = .{};
    var stream_context = try openCodeTestEventContext("ses_1", &capture);
    defer stream_context.deinit();
    const request: provider_types.SendPromptRequest = .{
        .prompt = "hello",
        .stream_context = &sink,
        .on_failure = FakeOpenCodeSink.onFailure,
        .on_should_stop = FakeOpenCodeSink.shouldStop,
    };
    try std.testing.expectError(
        error.OpencodeTurnInterrupted,
        client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_user", "", request, &stream_context),
    );
    try std.testing.expectEqual(@as(usize, 1), service.interrupts.load(.acquire));
}

test "OpenCode sub-agents ask in their chat and keep its turn open" {
    const cases = [_]struct { policy: provider_types.ApprovalPolicy, person: bool, asked: usize, answer: FakeSubagent.Answer }{
        .{ .policy = .on_request, .person = true, .asked = 1, .answer = .once },
        // Without a person to ask, supervised means no.
        .{ .policy = .on_request, .person = false, .asked = 0, .answer = .reject },
        // The user's own OpenCode rules can ask in a full-access chat too.
        .{ .policy = .never, .person = true, .asked = 0, .answer = .once },
    };
    defer codex_conversations.forgetAll();
    defer codex_conversations.forgetOpencodeForTest();
    for (cases) |case| {
        var service: FakeOpenCodeService = .{
            .threaded = .init(std.testing.allocator, .{}),
            .messages_body = "",
            .subagent = .{},
        };
        try service.start();
        defer service.stop();
        var client = try fakeOpenCodeClient(&service);
        defer client.deinit();

        var sink: FakeOpenCodeSink = .{};
        const reply = try client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_user", "", .{
            .prompt = "hello",
            .stream_context = &sink,
            .approval_policy = case.policy,
            .on_approval_request = if (case.person) FakeOpenCodeSink.approve else null,
        }, null);
        defer std.testing.allocator.free(reply);
        // The reply is the one the chat gives after the sub-agent's report.
        try std.testing.expectEqualStrings("built", reply);
        try std.testing.expectEqual(case.asked, sink.approvals);
        try std.testing.expectEqual(case.answer, service.subagent.?.answer.load(.acquire));
        try std.testing.expect(!service.subagent.?.other_session_touched.load(.acquire));
        // What the sub-agent goes on with later keeps the turn's level. The last
        // turn has full access, but only finds them at work.
        for ([_][]const u8{ "ses_child", "ses_grandchild" }) |id| {
            try std.testing.expectEqual(access_level.Level.supervised, (codex_conversations.Call{ .thread = id }).level().?);
            // And while that turn runs, Verde knows it for one of its.
            var chat: [codex_conversations.MAX_ID_LEN]u8 = undefined;
            try std.testing.expectEqualStrings("ses_1", codex_conversations.opencodeChat(id, &chat).?);
        }
        try std.testing.expect((codex_conversations.Call{ .thread = "ses_other" }).level() == null);
        if (case.asked == 0) continue;
        // The whole command, read from the session that asked.
        try std.testing.expectEqual(.sub_agent, sink.approval_from);
        try std.testing.expectEqualStrings("make || true", sink.approval_command_buffer[0..sink.approval_command_len]);
    }
}

test "OpenCode's sub-agent has the level of the turn that puts it to work" {
    defer codex_conversations.forgetAll();
    defer codex_conversations.forgetOpencodeForTest();
    for ([_]provider_types.ApprovalPolicy{ .on_request, .never, .on_request }, [_]access_level.Level{ .supervised, .full_access, .supervised }) |policy, level| {
        var capture: OpenCodeTestTranscriptCapture = .{};
        var context = try openCodeTestEventContext("ses_parent", &capture);
        defer context.deinit();
        context.request.approval_policy = policy;
        try feedOpenCodeTestEvents(&context, &.{
            \\{"type":"session.tool.input.started","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","name":"subagent"}}
            ,
            \\{"type":"session.tool.progress","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","id":"call-task","metadata":{"sessionID":"ses_kid","status":"running"}}}
            ,
        });
        try std.testing.expectEqual(level, (codex_conversations.Call{ .thread = "ses_kid" }).level().?);
    }
}

test "OpenCode stop ends the chat's sub-agents and no other session" {
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .messages_body = "",
        .subagent = .{},
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    try client.interruptThread(.{ .thread_id = "ses_1" });
    try std.testing.expectEqual(@as(usize, 1), service.subagent.?.interrupts.load(.acquire));
    // The chat itself, once more for each look at which the report woke it.
    try std.testing.expectEqual(@as(usize, 3), service.interrupts.load(.acquire));
    try std.testing.expect(!service.subagent.?.other_session_touched.load(.acquire));
}

fn expectOpenCodeRules(expected: []const u8, actual: ?[]const u8) !void {
    try std.testing.expectEqualStrings(expected, actual orelse return error.TestRulesMissing);
}

test "OpenCode asks in a supervised chat, except for reading and searching" {
    const allocator = std.testing.allocator;
    const supervised_rules =
        \\[{"action":"*","resource":"*","effect":"ask"},{"action":"read","resource":"*","effect":"allow"},{"action":"glob","resource":"*","effect":"allow"},{"action":"grep","resource":"*","effect":"allow"},
    ++
        \\{"action":"*","resource":"*","effect":"ask"},{"action":"read","resource":"*","effect":"allow"},{"action":"glob","resource":"*","effect":"allow"},{"action":"grep","resource":"*","effect":"allow"},
    ++
        // The user's own rules: refused stays refused, allowed is asked for.
        \\{"action":"read","resource":"*.env","effect":"ask"},{"action":"shell","resource":"rm *","effect":"deny"},{"action":"shell","resource":"git *","effect":"ask"},
    ++
        \\{"action":"question","resource":"*","effect":"deny"},{"action":"automation_*","resource":"*","effect":"deny"},{"action":"opencode_session_*","resource":"*","effect":"deny"},{"action":"opencode_worktree_create","resource":"*","effect":"deny"}]
    ;
    var service: FakeOpenCodeService = .{ .threaded = .init(allocator, .{}), .messages_body = "", .rules = .{} };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // From full access to supervised: the chat and its earlier sub-agent.
    const supervised: provider_types.SendPromptRequest = .{ .prompt = "", .thread_id = "ses_1", .approval_policy = .on_request };
    try client.applyAccessRules(arena, "ses_1", try client.accessRules(arena, supervised));
    for (service.rules.?.rules) |rules| try expectOpenCodeRules(supervised_rules, rules);
    // The next supervised turn finds them in place.
    try client.applyAccessRules(arena, "ses_1", try client.accessRules(arena, supervised));
    try std.testing.expectEqual(@as(usize, 2), service.rules.?.changes);

    // Back to full access: lifted from both, and rules of others stay.
    const full: provider_types.SendPromptRequest = .{ .prompt = "", .thread_id = "ses_1", .approval_policy = .never };
    try std.testing.expect(try client.accessRules(arena, full) == null);
    try client.applyAccessRules(arena, "ses_1", null);
    for (service.rules.?.rules) |rules| try expectOpenCodeRules("[]", rules);
    const others = [_]PermissionRule{.{ .action = "edit", .resource = "*", .effect = "deny" }};
    try client.applySessionRules(arena, "ses_1", &others);
    try client.applyAccessRules(arena, "ses_1", null);
    try expectOpenCodeRules("[{\"action\":\"edit\",\"resource\":\"*\",\"effect\":\"deny\"}]", service.rules.?.rules[0]);

    // A new session has them from its first moment.
    const body = try buildSessionCreateBody(allocator, "Title", null, supervised, try client.accessRules(arena, supervised));
    defer allocator.free(body);
    try std.testing.expectEqualStrings("{\"title\":\"Title\",\"permissions\":" ++ supervised_rules ++ "}", body);
}

test "OpenCode supervised prompt is not sent when the rules are not confirmed" {
    for ([_]FakeRules.Mode{ .no_route, .forgets }) |mode| {
        var service: FakeOpenCodeService = .{ .threaded = .init(std.testing.allocator, .{}), .messages_body = "", .rules = .{ .mode = mode } };
        try service.start();
        defer service.stop();
        var client = try fakeOpenCodeClient(&service);
        defer client.deinit();

        var sink: FakeOpenCodeSink = .{};
        try std.testing.expectError(error.OpencodeRulesNotConfirmed, client.sendPrompt(std.testing.allocator, .{
            .prompt = "hello",
            .thread_id = "ses_1",
            .stream_context = &sink,
            .approval_policy = .on_request,
            .on_failure = FakeOpenCodeSink.onFailure,
        }));
        try std.testing.expectEqualStrings(RULES_UNCONFIRMED_MESSAGE, sink.failure());
        try std.testing.expectEqual(@as(usize, 0), service.prompts.load(.acquire));
    }
}

test "OpenCode follow-up waits for its own prompt instead of taking the last reply" {
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .earlier_polls = 3,
        .earlier_messages_body =
        \\{"data":[{"id":"idle_1","type":"idle","outcome":"succeeded"},{"id":"msg_a1","type":"assistant","finish":"stop","content":[{"type":"text","text":"old reply"}]},{"id":"msg_u1","type":"user","text":"first"}]}
        ,
        .messages_body =
        \\{"data":[{"id":"idle_2","type":"idle","outcome":"succeeded"},{"id":"msg_a2","type":"assistant","finish":"stop","content":[{"type":"text","text":"new reply"}]},{"id":"msg_u2","type":"user","text":"second"},{"id":"idle_1","type":"idle","outcome":"succeeded"}]}
        ,
        .active_body = "{\"data\":{\"ses_1\":{}}}",
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    const reply = try client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_u2", "", .{ .prompt = "second" }, null);
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqualStrings("new reply", reply);
}

test "OpenCode turn ends when the session goes idle without a terminal event" {
    // Older services append no idle row; an inactive session with no reply
    // must still end the streamed turn once the start grace has passed.
    var service: FakeOpenCodeService = .{
        .threaded = .init(std.testing.allocator, .{}),
        .messages_body =
        \\{"data":[{"id":"msg_user","type":"user","text":"hello"}]}
        ,
        .active_body = "{\"data\":{}}",
    };
    try service.start();
    defer service.stop();
    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    var sink: FakeOpenCodeSink = .{};
    var capture: OpenCodeTestTranscriptCapture = .{};
    var stream_context = try openCodeTestEventContext("ses_1", &capture);
    defer stream_context.deinit();
    const request: provider_types.SendPromptRequest = .{
        .prompt = "hello",
        .stream_context = &sink,
        .on_failure = FakeOpenCodeSink.onFailure,
    };
    try std.testing.expectError(
        error.OpencodeEmptyReply,
        client.waitForPromptResult(std.testing.allocator, "ses_1", "msg_user", "", request, &stream_context),
    );
    try std.testing.expectEqualStrings("OpenCode finished without a reply.", sink.failure());
}

test "OpenCode's public built-in provider alone is not a sign-in" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { body: []const u8, expected: provider_types.AuthState }{
        .{ .body = "[]", .expected = .signed_out },
        .{ .body =
        \\[{"id":"opencode","settings":{"apiKey":"public","baseURL":"https://opencode.ai/inference/openai/v1"}}]
        , .expected = .signed_out },
        .{ .body =
        \\[{"id":"anthropic","integrationID":"anthropic"},{"id":"opencode","settings":{"apiKey":"public"}}]
        , .expected = .signed_in },
        .{ .body =
        \\[{"id":"opencode","settings":{"apiKey":"sk-zen-user"}}]
        , .expected = .signed_in },
        .{ .body = "{}", .expected = .unknown },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, case.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, authStateFromProviders(parsed.value));
    }
}

test "OpenCode free-start marker enables authState, yields to real sign-in, and refuses silent fallback" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    const marker_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/opencode-free-accepted", .{tmp.sub_path});
    defer allocator.free(marker_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = "opencode/deepseek-v4.1-flash-free\n" });

    var service: FakeOpenCodeService = .{
        .threaded = .init(allocator, .{}),
        .providers_body =
        \\{"data":[{"id":"opencode","settings":{"apiKey":"public","baseURL":"https://opencode.ai/inference/openai/v1"}}]}
        ,
        .models_body =
        \\{"data":[{"providerID":"opencode","modelID":"big-pickle","name":"Big Pickle","enabled":true},{"providerID":"opencode","modelID":"deepseek-v4.1-flash-free","name":"DeepSeek V4.1 Flash Free","enabled":true}]}
        ,
    };
    try service.start();
    defer service.stop();

    var client = try fakeOpenCodeClient(&service);
    defer client.deinit();

    // Without the marker, public-only OpenCode is still signed out.
    try std.testing.expectEqual(provider_types.AuthState.signed_out, try client.authState());

    // With the marker, public-only OpenCode counts as signed in and selects the recorded free model.
    client.free_marker_path_override = marker_path;
    try std.testing.expectEqual(provider_types.AuthState.signed_in, try client.authState());

    const resolved = (try client.resolveEffectiveFreeModelAlloc(allocator, .{ .prompt = "hi" })) orelse return error.TestUnexpectedResult;
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings("opencode/deepseek-v4.1-flash-free", resolved);

    // If the recorded free model disappears from the catalog, show one plain sentence
    // with a choice and never silently switch to Big Pickle.
    service.models_body =
        \\{"data":[{"providerID":"opencode","modelID":"big-pickle","name":"Big Pickle","enabled":true}]}
    ;
    var sink: FakeOpenCodeSink = .{};
    const missing_req: provider_types.SendPromptRequest = .{
        .prompt = "hi",
        .stream_context = &sink,
        .on_failure = FakeOpenCodeSink.onFailure,
    };
    try std.testing.expectError(
        error.OpencodeModelUnavailable,
        client.resolveEffectiveFreeModelAlloc(allocator, missing_req),
    );
    try std.testing.expectEqualStrings(FREE_MODEL_UNAVAILABLE_MESSAGE, sink.failure());
    try std.testing.expect(std.mem.indexOf(u8, sink.failure(), "deepseek") == null);
    try std.testing.expect(std.mem.indexOf(u8, sink.failure(), "big-pickle") == null);

    // Also when the chat explicitly names the recorded free model (new chats always name a model).
    var sink_named: FakeOpenCodeSink = .{};
    const named_missing_req: provider_types.SendPromptRequest = .{
        .prompt = "hi",
        .model = "opencode/deepseek-v4.1-flash-free",
        .stream_context = &sink_named,
        .on_failure = FakeOpenCodeSink.onFailure,
    };
    try std.testing.expectError(
        error.OpencodeModelUnavailable,
        client.resolveEffectiveFreeModelAlloc(allocator, named_missing_req),
    );
    try std.testing.expectEqualStrings(FREE_MODEL_UNAVAILABLE_MESSAGE, sink_named.failure());

    // A real sign-in always wins over the marker (does not substitute the free model).
    service.providers_body =
        \\{"data":[{"id":"openai","settings":{"apiKey":"sk-real"}},{"id":"opencode","settings":{"apiKey":"public"}}]}
    ;
    try std.testing.expectEqual(provider_types.AuthState.signed_in, try client.authState());
    try std.testing.expectEqual(@as(?[]u8, null), try client.resolveEffectiveFreeModelAlloc(allocator, .{ .prompt = "hi" }));
}

test "OpenCode event stream signals failure when worker fails before spawn" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var context: EventStreamContext = .{
        .allocator = failing.allocator(),
        .base_url = "http://127.0.0.1:1",
        .username = null,
        .password = null,
        .working_directory = null,
        .session_id = try std.testing.allocator.dupe(u8, "ses_fail"),
        .request = .{ .prompt = "hi" },
    };
    defer std.testing.allocator.free(context.session_id);

    runEventStream(&context);
    try std.testing.expectEqual(EventStreamOpenState.failed, context.open_state);
}

test "OpenCode step.ended captures usage across both spellings, dedupes, folds reasoning into output, and includes linked children" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        items: [4]headless_provider_types.TurnUsage = undefined,
        count: usize = 0,
        fn onUsage(context: ?*anyopaque, usage: headless_provider_types.TurnUsage) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            if (self.count >= self.items.len) return;
            self.items[self.count] = usage;
            self.count += 1;
        }
    };
    var capture: Capture = .{};
    var ctx: EventStreamContext = .{
        .allocator = allocator,
        .base_url = "http://127.0.0.1:1",
        .username = null,
        .password = null,
        .working_directory = null,
        .session_id = try allocator.dupe(u8, "ses_parent"),
        .request = .{
            .prompt = "hi",
            .model = "anthropic/claude-sonnet-4-5",
            .stream_context = &capture,
            .on_usage = Capture.onUsage,
        },
    };
    defer ctx.deinit();

    // Link one child session directly into child_subagents.
    try ctx.child_subagents.put(allocator, try allocator.dupe(u8, "ses_child"), .{
        .call_id = try allocator.dupe(u8, "call_sub_1"),
    });

    // 1. Canonical spelling `session.step.ended` with reasoning folded into output and positive cost.
    const step1 =
        \\{"id":"evt_1","type":"session.step.ended","data":{"sessionID":"ses_parent","assistantMessageID":"msg_1","cost":0.0125,"tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":400,"write":100}}}}
    ;
    try processEventStreamMessage(&ctx, "", step1);
    // Duplicate (same assistantMessageID + event id) must be ignored.
    try processEventStreamMessage(&ctx, "", step1);

    // 2. `session.next.step.ended` spelling on linked child session with zero cost -> unavailable.
    const child_step =
        \\{"id":"evt_2","type":"session.next.step.ended","data":{"sessionID":"ses_child","assistantMessageID":"msg_c1","cost":0,"tokens":{"input":300,"output":80,"reasoning":20,"cache":{"read":50,"write":0}}}}
    ;
    try processEventStreamMessage(&ctx, "", child_step);

    // 3. Unrelated session on global SSE stream must be ignored.
    const unrelated =
        \\{"id":"evt_3","type":"session.next.step.ended","data":{"sessionID":"ses_stranger","assistantMessageID":"msg_x","cost":1.0,"tokens":{"input":9999,"output":9999}}}
    ;
    try processEventStreamMessage(&ctx, "", unrelated);

    try std.testing.expectEqual(@as(usize, 2), capture.count);
    try std.testing.expectEqual(headless_provider_types.TurnUsage.Mode.add, capture.items[0].mode);
    try std.testing.expectEqual(@as(?i64, 1000), capture.items[0].input);
    // output (200) + reasoning (50) = 250
    try std.testing.expectEqual(@as(?i64, 250), capture.items[0].output);
    try std.testing.expectEqual(@as(?i64, 50), capture.items[0].reasoning);
    try std.testing.expectEqual(@as(?i64, 400), capture.items[0].cache_read);
    try std.testing.expectEqual(@as(?i64, 100), capture.items[0].cache_write);
    try std.testing.expectEqual(@as(?i64, 12_500), capture.items[0].cost_micros);
    try std.testing.expectEqual(headless_provider_types.TurnCostBasis.estimated, capture.items[0].cost_basis);

    try std.testing.expectEqual(@as(?i64, 300), capture.items[1].input);
    try std.testing.expectEqual(@as(?i64, 100), capture.items[1].output);
    try std.testing.expectEqual(@as(?i64, 20), capture.items[1].reasoning);
    try std.testing.expectEqual(@as(?i64, null), capture.items[1].cost_micros);
    try std.testing.expectEqual(headless_provider_types.TurnCostBasis.unavailable, capture.items[1].cost_basis);
}
