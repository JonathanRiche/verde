//! Codex provider harness backed by `codex app-server`.

const std = @import("std");
const builtin = @import("builtin");
const headless_provider_types = @import("headless").provider_types;
const provider_diagnostics = @import("diagnostics.zig");
const chat_temp = @import("chat_temp.zig");
const codex_agents = @import("codex_agents.zig");
const codex_chat_keys = @import("codex_chat_keys.zig");
const codex_commands = @import("codex_commands.zig");
const codex_conversations = @import("codex_conversations.zig");
const codex_full_access = @import("codex_full_access.zig");
const codex_launch = @import("codex_launch.zig");
const codex_orphans = @import("codex_orphans.zig");
const codex_peer = @import("codex_peer.zig");
const codex_project = @import("codex_project.zig");
const codex_reviewer = @import("codex_reviewer.zig");
const codex_stop = @import("codex_stop.zig");
const chat_keys = @import("../daemon/chat_keys.zig");
const access_level = @import("../daemon/access_level.zig");
const secret_text = @import("../daemon/secret_text.zig");
const provider_mcp = @import("mcp.zig");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const process_env = @import("../platform/env.zig");
const provider_types = @import("types.zig");
const runtime_log = @import("../runtime/log.zig");
const tool_json = @import("tool_json.zig");
const codex_approval = @import("codex_approval.zig");
// runtime_log is a no-op in the daemon; lifecycle lines that explain a
// stuck thread must reach the daemon's stderr log.
const lifecycle_log = std.log.scoped(.codex);

const OVERLOAD_ERROR_CODE = -32001;
const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
/// Room for `ws://127.0.0.1:<port>` of the owned app-server.
const OWNED_URL_CAPACITY = 64;
/// Hex of the 256-bit password of the owned app-server's socket.
const SOCKET_TOKEN_LEN = 64;
/// The whole start of an app-server, during which other chats wait for it.
const START_TIMEOUT_MS = if (builtin.is_test) 6_000 else 15_000;
/// Its part for asking whether this Codex can lock its socket.
const SOCKET_TOKEN_PROBE_TIMEOUT_MS = 5_000;
/// Its part that is left for a start without a lock when the lock fails.
const UNLOCKED_START_MS = if (builtin.is_test) 3_000 else 5_000;
/// How long a running app-server may take to answer before it is replaced.
const RUNNING_SERVER_TIMEOUT_MS = if (builtin.is_test) 3_000 else 12_000;
/// How long Verde still tries to reach a running app-server while it stops.
const STOPPING_CONNECT_MS = 1_000;
/// How often an app-server without a lock is asked whether it may be replaced.
const IDLE_QUESTION_MS = 60_000;
/// How long a new app-server has to be recognised at the other end of a
/// connection, or it is started again without a password.
const RECOGNISE_TIMEOUT_MS = if (builtin.is_test) 500 else 3_000;
/// How long a chat waits for a running one to be recognised. Shorter than
/// `STOPPING_CONNECT_MS`, and shorter still once it was not.
const HOLDER_WAIT_MS = 500;
const HOLDER_RECHECK_MS = 100;
// Codex can return saved thread history in one frame; match its own app-server client limit.
const MAX_WS_MESSAGE_BYTES = 128 * 1024 * 1024;
const MAX_HTTP_LINE_BYTES = 16 * 1024;
const MAX_RPC_RETRIES = 4;
const INTERRUPTIBLE_READ_POLL_MS = 250;
// Control-plane RPCs (initialize, thread/resume, turn/interrupt, thread/list,
// ...) answer immediately on a healthy app-server. Total socket silence beyond
// this window means the socket or the server is wedged (e.g. after a network
// drop), so fail the call instead of blocking the send thread forever.
const RPC_IDLE_TIMEOUT_MS: u64 = 30_000;
// An accepted turn/start emits thread events promptly. Silence after acceptance
// means the turn is queued behind a wedged turn or the server died; once the
// turn produces any event, long quiet stretches are legitimate again (model
// thinking, long tool runs) and no deadline applies.
const TURN_ACCEPT_IDLE_TIMEOUT_MS: u64 = 30_000;
// The websocket upgrade targets a local or forwarded port; a wedged server can
// accept the TCP connection and then never answer the upgrade request.
const HANDSHAKE_IDLE_TIMEOUT_MS = 10_000;

/// Controls how long a blocking websocket read may wait and which cancellation
/// signals it honors between poll intervals.
const ReadWait = struct {
    /// In-flight send whose stop callback is polled between reads.
    request: ?provider_types.SendPromptRequest = null,
    /// Fail with `error.CodexServerUnresponsive` from then on, whatever else
    /// arrives. In monotonic time.
    until_ns: ?u64 = null,
    /// Fail with `error.CodexServerUnresponsive` after this much complete
    /// socket silence. Null waits indefinitely.
    idle_timeout_ms: ?u64 = null,
    /// Lets a turn read on after a user's Stop.
    stop_grace: ?*StopGrace = null,
    /// For a slash command: whether its chat is supervised.
    supervised: ?bool = null,
    /// Set only while a slash command waits for Codex to be done: ends the wait
    /// when the person stopped the message that waits for the command.
    use: ?*const codex_full_access.Use = null,
    /// For `thread/archive`, which fails when nothing was saved of the thread.
    archives: bool = false,

    /// False as well when it isn't known.
    fn fullAccess(self: ReadWait) bool {
        return if (self.request) |request| shouldAutoApproveRequest(request) else self.supervised == false;
    }
};

/// Codex announces a command up to 100 ms after starting it. A stopped turn
/// reads on until Codex confirms the interrupt, so that such a command is known
/// and ends too.
const StopGrace = struct {
    since_ns: ?u64 = null,

    const LIMIT_NS: u64 = 500 * std.time.ns_per_ms;

    fn over(self: *StopGrace, now_ns: u64) bool {
        const since = self.since_ns orelse now_ns;
        self.since_ns = since;
        return now_ns -| since >= LIMIT_NS;
    }
};

/// What the switch to supervised may take (`Client.Switch`): until nothing is
/// left at work, for each archiving within that, and for bringing back.
const SWITCH_LIMIT_MS: u64 = 20_000;
const ARCHIVE_LIMIT_MS: u64 = 10_000;
const BRING_BACK_LIMIT_MS: u64 = 20_000;
var test_limit_divisor: u64 = 1;

/// Default wait for fast control-plane RPC responses.
const RPC_WAIT: ReadWait = .{ .idle_timeout_ms = RPC_IDLE_TIMEOUT_MS };
/// Questions asked only to give a chat its key. They take milliseconds; a
/// chat must not wait for them when they do not.
const CHAT_KEY_IDLE_TIMEOUT_MS: u64 = 2_000;
/// Older versions either do not merge a chat's own headers into its `verde`
/// server (before 0.143.0) or write them to their log database at every
/// `config/mcpServer/reload`, which Verde sends (before 0.146.0). Verde's own
/// Authorization header is written there too. The reload stays all the same
/// until a supervised chat is loaded (`codex_project.mayReload`): where a
/// resume does not load the chat anew (0.121.0) nothing else brings it an
/// edited MCP server, and other chats at work need it with any version.
///
/// On Windows a file in the user's own Codex folder, `managed_config.toml`,
/// outranks what Verde sends for a chat, its address included, until 0.149.0.
///
/// Before relying on a Codex newer than 0.180.0, the last one compared, compare
/// the settings of its MCP servers (`McpServerConfig`): Verde does not notice a
/// new one that sends requests elsewhere (`writeChatKeyConfig` pins those known).
fn chatKeyMinVersion(os: std.Target.Os.Tag) std.SemanticVersion {
    return .{ .major = 0, .minor = if (os == .windows) 149 else 146, .patch = 0 };
}
/// `.{}` would be written as an empty list, which Codex refuses here.
const NO_PARAMS: struct {} = .{};
/// More loaded threads than this that are no Verde chat with a key are not
/// searched for sub-agents.
const MAX_SUB_AGENT_CHECKS = 64;
const MAX_PROTOCOL_INIT_ATTEMPTS = 8;
/// How long a resume waits for a leftover app-server to finish its turn and
/// release the thread before giving up with a readable conflict.
pub const ORPHAN_TURN_WAIT_MS: u64 = 20 * 60 * 1000;
pub const ORPHAN_POLL_MS: u64 = 3_000;
const JSON_RPC_METHOD_NOT_FOUND: i64 = -32601;

const ServerRequestKind = enum {
    command_approval,
    file_change_approval,
    permissions_approval,
    mcp_elicitation,
    dynamic_tool,
    unsupported,
};

const CODEX_SLASH_COMMANDS = [_]provider_types.ProviderSlashCommand{
    .{
        .id = .usage,
        .name = "/usage",
        .summary = "Show Codex account and usage information.",
        .usage = "/usage",
        .requires_thread = false,
    },
    .{
        .id = .goal,
        .name = "/goal",
        .summary = "View, set, clear, or update the current Codex goal.",
        .usage = "/goal [status|clear|active|paused|blocked|complete|<objective>]",
        .requires_thread = true,
    },
    .{
        .id = .compact,
        .name = "/compact",
        .summary = "Compact the current Codex thread context.",
        .usage = "/compact",
        .requires_thread = true,
    },
    .{
        .id = .review,
        .name = "/review",
        .summary = "Start a Codex code review for changes, a base branch, a commit, or custom instructions.",
        .usage = "/review [changes|base <branch>|commit <sha> [title]|custom <instructions>]",
        .requires_thread = true,
    },
    .{
        .id = .shell,
        .name = "/shell",
        .summary = "Run an unsandboxed Codex shell command after explicit typed confirmation.",
        .usage = "/shell confirm <command>",
        .requires_thread = true,
        .destructive_or_sensitive = true,
    },
};

pub fn providerSlashCommands() []const provider_types.ProviderSlashCommand {
    return CODEX_SLASH_COMMANDS[0..];
}

fn sleepMs(ms: u64) void {
    platform_runtime.sleepMillis(ms);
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

pub const Transport = enum(u8) {
    websocket,
    stdio_jsonl,
};

pub const Config = struct {
    executable: []const u8 = "codex",
    cwd: ?[]const u8 = null,
    transport: Transport = .websocket,
    /// Explicit app-server to use (and launch there when allowed). Null, the
    /// default, means a private app-server this process spawns and owns.
    websocket_url: ?[]const u8 = null,
    launch_on_connect: bool = true,
};

const SharedServerState = struct {
    mutex: Mutex = .{},
    child: ?platform_process.OwnedChild = null,
    owns_child: bool = false,
    /// Monotonic generation bumped when the owned child changes so a stale
    /// Client closing later never underflows the current child's refcount.
    generation: u64 = 0,
    /// Live Clients currently connected to the owned app-server.
    active_clients: usize = 0,
    /// Loopback URL the owned child listens on; empty without one.
    url_bytes: [OWNED_URL_CAPACITY]u8 = undefined,
    url_len: usize = 0,
    /// Password of the owned child's socket, fresh for every child. Lives only
    /// here: a copy in a log, file or environment would let any local process
    /// act as Verde. Meaningful only while `socket_locked`.
    socket_token: [SOCKET_TOKEN_LEN]u8 = @splat(0),
    socket_locked: bool = false,
    /// The process that got the port when the owned child started: the child,
    /// or the real Codex behind a launcher. Only it is ever told the password.
    /// Set while `socket_locked`.
    server_process: ?codex_peer.Process = null,
    /// It has no lock because this Codex, or this system, never could have
    /// one. False when locking it merely failed.
    cannot_lock: bool = false,
    /// The system no longer says who holds a connection to `server_process`.
    holder_unknown: std.atomic.Value(bool) = .init(false),
    /// Stays when the owned child ends.
    lock_retry: codex_launch.LockRetry = .{},
    /// When the owned child was last asked whether it has any threads.
    idle_question_ms: ?i64 = null,
    /// Counts the connections made to owned children.
    clients_served: u64 = 0,
    /// Keeps reading what the owned child prints.
    output_watch: ?codex_launch.OutputWatch = null,
    /// Canonical executable path resolved when the owned child was spawned, so
    /// upgrades or relocations of `codex` recycle an idle server automatically.
    executable_bytes: [std.Io.Dir.max_path_bytes]u8 = undefined,
    executable_len: usize = 0,
    /// Set when a running turn observes a missing sibling helper such as
    /// `codex-code-mode-host`, so the server recycles as soon as it goes idle.
    needs_recycle: bool = false,
};

var shared_server_state: SharedServerState = .{};

fn turnSteerRequestPayloadAlloc(
    allocator: std.mem.Allocator,
    id: u64,
    request: provider_types.SteerThreadRequest,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var stringify: std.json.Stringify = .{
        .writer = &writer.writer,
        .options = .{},
    };

    try stringify.beginObject();
    try stringify.objectField("method");
    try stringify.write("turn/steer");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("threadId");
    try stringify.write(request.thread_id);
    try stringify.objectField("input");
    try stringify.beginArray();
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("text");
    try stringify.objectField("text");
    try stringify.write(request.prompt);
    try stringify.endObject();
    for (request.images) |image| {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("localImage");
        try stringify.objectField("path");
        try stringify.write(image.path);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.objectField("expectedTurnId");
    try stringify.write(request.turn_id);
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

/// Serialize turn/start input items: prompt text, then each local image. The
/// legacy single `image` is compatibility-only and is skipped when the full
/// `images` list already carries the same path, so one attachment never
/// serializes twice (matching the Claude/Pi/ACP de-duplication contract).
fn writeTurnStartInputItems(stringify: *std.json.Stringify, request: provider_types.SendPromptRequest) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("text");
    try stringify.objectField("text");
    try stringify.write(request.prompt);
    try stringify.endObject();
    if (request.image) |image| {
        if (!turnInputImagesContainPath(request.images, image.path))
            try writeLocalImageInputItem(stringify, image.path);
    }
    for (request.images) |image| try writeLocalImageInputItem(stringify, image.path);
}

fn writeLocalImageInputItem(stringify: *std.json.Stringify, path: []const u8) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("localImage");
    try stringify.objectField("path");
    try stringify.write(path);
    try stringify.endObject();
}

fn turnInputImagesContainPath(images: []const provider_types.ImageAttachment, path: []const u8) bool {
    for (images) |image| {
        if (std.mem.eql(u8, image.path, path)) return true;
    }
    return false;
}

pub const Client = struct {
    allocator: std.mem.Allocator,
    config: Config,
    stream: ?std.Io.net.Stream = null,
    owned_server_generation: ?u64 = null,
    /// See `socketIsLocked`.
    socket_locked: bool = false,
    initialized: bool = false,
    /// What `initialize` said.
    chat_keys: ChatKeySupport = .unknown,
    reviewer: codex_reviewer.Support = .answers,
    /// The 180 in 0.180.0, if that can be told.
    codex_minor: ?u64 = null,
    /// How long, in seconds, the user's own config lets Verde's tools take, if
    /// it says so. Otherwise Codex is told to wait for the person.
    verde_timeout: ?u32 = null,
    review_follows_access: bool = false,
    /// While set, `watched_unload` turns true when Codex says it unloaded this
    /// thread. Borrowed.
    watched_thread: ?[]const u8 = null,
    watched_unload: bool = false,
    /// Set once Codex loaded the watched thread anew: whether that request left
    /// out what the project brings along.
    loaded_left_out: ?bool = null,
    /// And whether it named a temp folder of the chat's own (`chat_temp`).
    loaded_limits: ?codex_project.Limits = null,
    /// For the chat, once its message is accepted (`codex_project`).
    left_out_line: ?[]u8 = null,
    next_request_id: u64 = 1,
    /// With what Codex last said about the reviewer.
    loaded_threads: std.StringHashMap(codex_reviewer.Answer),
    /// Codex answered `turn/start` with an error.
    turn_refused: bool = false,
    /// The next chat to load is being switched to supervised.
    switching: bool = false,
    /// See `SendPromptRequest.spares_full_access`.
    spares_full_access: bool = false,
    file_changes: codex_approval.Changes = .{},

    pub fn init(allocator: std.mem.Allocator, config: Config) !Client {
        runtime_log.trace(
            "codex.Client.init begin transport={s} url_len={d} cwd={s} launch_on_connect={}",
            .{
                @tagName(config.transport),
                if (config.websocket_url) |url| url.len else 0,
                config.cwd orelse "(inherit)",
                config.launch_on_connect,
            },
        );
        var client: Client = .{
            .allocator = allocator,
            .config = config,
            .loaded_threads = .init(allocator),
        };
        errdefer client.deinit();
        client.ensureConnected() catch |err| {
            runtime_log.diagnostic("codex.Client.init ensureConnected failed: {s}", .{@errorName(err)});
            return err;
        };
        runtime_log.trace("codex.Client.init connected initialized={}", .{client.initialized});
        return client;
    }

    /// Whether the connected app-server refuses every other local process.
    /// False for an older Codex, for a configured URL, while disconnected, and
    /// when the system does not say who is at the other end; nothing that
    /// identifies one chat may be handed to such a server.
    pub fn socketIsLocked(self: *const Client) bool {
        return self.stream != null and self.socket_locked;
    }

    pub fn deinit(self: *Client) void {
        self.closeStream();
        self.freeLoadedThreads();
        self.loaded_threads.deinit();
        if (self.left_out_line) |line| self.allocator.free(line);
        self.file_changes.deinit(self.allocator);
    }

    pub fn authState(self: *Client) !provider_types.AuthState {
        try self.ensureConnected();

        const params = .{ .refreshToken = false };
        const payload = try self.callRpcForResultAlloc("account/read", params);
        defer self.allocator.free(payload);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();

        const account = getObjectField(parsed.value, "account") orelse return .signed_out;
        return switch (account) {
            .null => .signed_out,
            .object => .signed_in,
            else => .unknown,
        };
    }

    pub fn listThreads(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ChatThreadSummary {
        try self.ensureConnected();

        var threads: std.ArrayList(provider_types.ChatThreadSummary) = .empty;
        errdefer {
            for (threads.items) |thread| {
                allocator.free(thread.id);
                allocator.free(thread.title);
            }
            threads.deinit(allocator);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |owned_cursor| self.allocator.free(owned_cursor);

        while (true) {
            const params = .{
                .limit = 100,
                .sortKey = "updated_at",
                .archived = false,
                .cwd = self.config.cwd,
                .cursor = cursor,
            };
            const payload = try self.callRpcForResultAlloc("thread/list", params);
            defer self.allocator.free(payload);

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
            defer parsed.deinit();

            const threads_value = getObjectField(parsed.value, "data") orelse break;
            if (threads_value != .array) break;

            for (threads_value.array.items) |item| {
                if (item != .object) continue;
                const id_value = item.object.get("id") orelse continue;
                const id = stringValue(id_value) orelse continue;
                const title = getOptionalObjectString(item, "name") orelse
                    getOptionalObjectString(item, "title") orelse
                    getOptionalObjectString(item, "preview") orelse
                    id;

                const owned_id = try allocator.dupe(u8, id);
                errdefer allocator.free(owned_id);
                const owned_title = try allocator.dupe(u8, title);
                errdefer allocator.free(owned_title);
                try threads.append(allocator, .{
                    .id = owned_id,
                    .title = owned_title,
                });
            }

            if (cursor) |owned_cursor| {
                self.allocator.free(owned_cursor);
                cursor = null;
            }

            const next_cursor = getOptionalObjectString(parsed.value, "nextCursor") orelse break;
            cursor = try self.allocator.dupe(u8, next_cursor);
        }

        return threads.toOwnedSlice(allocator);
    }

    pub fn listModels(self: *Client, allocator: std.mem.Allocator) ![]provider_types.ModelInfo {
        try self.ensureConnected();

        var models: std.ArrayList(provider_types.ModelInfo) = .empty;
        errdefer {
            for (models.items) |model| model.deinit(allocator);
            models.deinit(allocator);
        }

        var default_index: ?usize = null;
        var cursor: ?[]u8 = null;
        defer if (cursor) |owned_cursor| self.allocator.free(owned_cursor);

        while (true) {
            const params = .{
                .limit = 100,
                .includeHidden = false,
                .cursor = cursor,
            };
            const payload = try self.callRpcForResultAlloc("model/list", params);
            defer self.allocator.free(payload);

            const next_cursor = try parseModelListPageAlloc(
                allocator,
                self.allocator,
                payload,
                &models,
                &default_index,
            );
            // A server that echoes the same cursor would page forever.
            const repeated = if (next_cursor) |next| (if (cursor) |prev| std.mem.eql(u8, prev, next) else false) else false;
            if (cursor) |owned_cursor| {
                self.allocator.free(owned_cursor);
                cursor = null;
            }
            if (next_cursor) |owned_next| {
                if (repeated) {
                    self.allocator.free(owned_next);
                    break;
                }
                cursor = owned_next;
            } else {
                break;
            }
        }

        promoteDefaultModelFirst(models.items, default_index);
        return models.toOwnedSlice(allocator);
    }

    pub fn readThread(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
    ) !provider_types.ReadThreadResult {
        try self.ensureConnected();

        const params = .{
            .threadId = thread_id,
            .includeTurns = true,
        };
        const payload = try self.callRpcForResultAlloc("thread/read", params);
        defer self.allocator.free(payload);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();

        const thread = getObjectField(parsed.value, "thread") orelse return error.MissingThreadId;
        const id = getOptionalObjectString(thread, "id") orelse return error.MissingThreadId;
        const title = getOptionalObjectString(thread, "name") orelse
            getOptionalObjectString(thread, "title") orelse
            getOptionalObjectString(thread, "preview") orelse
            id;

        var messages: std.ArrayList(provider_types.ChatMessage) = .empty;
        defer {
            for (messages.items) |message| {
                allocator.free(message.author);
                allocator.free(message.body);
            }
            messages.deinit(allocator);
        }

        const turns_value = getObjectField(thread, "turns");
        if (turns_value != null and turns_value.? == .array) {
            for (turns_value.?.array.items) |turn| {
                const items_value = getObjectField(turn, "items") orelse continue;
                if (items_value != .array) continue;
                for (items_value.array.items) |item| {
                    try appendImportedMessagesForItem(allocator, item, &messages);
                }
            }
        }

        const owned_messages = try messages.toOwnedSlice(allocator);
        messages = .empty;

        return .{
            .thread_id = try allocator.dupe(u8, id),
            .title = try allocator.dupe(u8, title),
            .updated_at = getOptionalObjectInteger(thread, "updatedAt"),
            .messages = owned_messages,
        };
    }

    pub fn sendPrompt(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) !provider_types.SendPromptResult {
        runtime_log.trace(
            "codex.sendPrompt begin thread_id_len={d} model_len={d} prompt_len={d}",
            .{ if (request.thread_id) |thread_id| thread_id.len else 0, if (request.model) |model| model.len else 0, request.prompt.len },
        );
        try self.ensureConnected();

        self.spares_full_access = request.spares_full_access;
        const thread_id = if (request.thread_id) |existing| blk: {
            runtime_log.trace("codex.sendPrompt using existing thread_id_len={d}", .{existing.len});
            break :blk try allocator.dupe(u8, existing);
        } else blk: {
            runtime_log.trace("codex.sendPrompt starting new thread", .{});
            break :blk try self.startThread(allocator, request);
        };
        errdefer allocator.free(thread_id);
        const supervised = !shouldAutoApproveRequest(request);
        const setup_wait: ReadWait = .{ .request = request, .idle_timeout_ms = RPC_IDLE_TIMEOUT_MS };
        var use: codex_full_access.Use = .{};
        defer use.release();
        // A side reply has a conversation of its own.
        var switches = false;
        if (!request.mid_task_reply) {
            switches = try self.takeForMessage(&use, thread_id, supervised, request);
            // The chat never hears of a new conversation nothing was sent to.
            if (!supervised and accessNow(request) != .full_access) return error.CodexChatLowered;
            if (request.thread_id != null) try self.refuseWhereSomethingRuns(thread_id, switches);
        }
        // A refused new conversation has no history, so the chat mustn't
        // remember it: Codex couldn't resume it.
        if (supervised and request.thread_id == null) try self.confirmPersonDecides(thread_id, request.cwd, setup_wait);

        if (request.on_thread_id) |on_thread_id| {
            on_thread_id(request.stream_context, thread_id);
        }

        runtime_log.trace("codex.sendPrompt ensuring thread loaded thread_id_len={d}", .{thread_id.len});
        if (supervised and request.thread_id != null and !request.mid_task_reply) {
            if (switches) {
                try self.switchOver(&use, thread_id, setup_wait, request);
            } else if (try self.loadSupervised(thread_id, setup_wait)) tellGoalPaused(request, GOAL_PAUSED_BY_SWITCH);
        } else try self.loadForUse(&use, thread_id, setup_wait);
        if (supervised and request.thread_id != null) try self.confirmPersonDecides(thread_id, request.cwd, setup_wait);
        if (self.left_out_line) |line| {
            if (request.on_stream_event) |on_event| if (!request.mid_task_reply)
                on_event(request.stream_context, .{ .message = .{ .title = "Supervised chat", .body = line } });
            self.allocator.free(line);
            self.left_out_line = null;
        }

        // Last before the message goes out, so that no refusal loses it.
        if (supervised) sayFullAccessBefore(&use, request);
        runtime_log.trace("codex.sendPrompt starting turn thread_id_len={d}", .{thread_id.len});
        const sent_before = use.sent;
        use.sent = true;
        const reply = self.startTurnAndCollectReply(allocator, thread_id, request) catch |err| {
            if (self.turn_refused) use.sent = sent_before;
            return err;
        };
        errdefer allocator.free(reply);
        self.emitBackgroundTerminals(thread_id, request) catch |err| {
            // The endpoint is experimental; a missing/older server must not
            // turn an otherwise successful conversation turn into a failure.
            runtime_log.diagnostic("codex background terminal list unavailable: {s}", .{@errorName(err)});
        };
        runtime_log.trace("codex.sendPrompt completed thread_id_len={d} reply_len={d}", .{ thread_id.len, reply.len });

        return .{
            .thread_id = thread_id,
            .reply_text = reply,
        };
    }

    /// Takes the chat for a message, which may have to wait for that. What was
    /// saved about the chat's access can be old by the time this returns. True
    /// when the chat has to be switched over first.
    fn takeForMessage(self: *Client, use: *codex_full_access.Use, thread_id: []const u8, supervised: bool, request: provider_types.SendPromptRequest) !bool {
        var told = false;
        var switches = false;
        while (true) {
            const server = self.owned_server_generation orelse 0;
            while (true) {
                const waits_for = switch (try codex_full_access.take(server, thread_id, use, .message, !supervised)) {
                    .use => {
                        switches = false;
                        break;
                    },
                    .first_supervised => {
                        switches = true;
                        break;
                    },
                    .waits_for => |kind| kind,
                };
                if (request.spares_full_access and waits_for != null) return error.CodexFullAccessRuns;
                // It can take long, and nobody reads from the connection.
                self.closeStream();
                if (waits_for) |kind| if (!told) {
                    told = true;
                    if (request.on_stream_event) |on_event| on_event(request.stream_context, .{ .message = .{
                        .title = "Waiting for Codex",
                        .body = if (kind == .review) WAITS_FOR_REVIEW else WAITS_FOR_CHAT,
                    } });
                };
                if (readWaitShouldStop(.{ .request = request })) {
                    if (userStopped(request)) codex_full_access.endCommands(server, thread_id);
                    return error.CodexTurnInterrupted;
                }
                sleepMs(INTERRUPTIBLE_READ_POLL_MS);
            }
            try self.ensureConnected();
            if ((self.owned_server_generation orelse 0) == server) return switches;
            use.release();
        }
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
        self.spares_full_access = request.spares_full_access;
        var use: codex_full_access.Use = .{};
        defer use.release();
        return switch (request.command) {
            .usage => self.runUsageSlashCommand(allocator),
            .goal => self.runGoalSlashCommand(allocator, request, &use),
            .compact => self.runCompactSlashCommand(allocator, request, &use),
            .review => self.runReviewSlashCommand(allocator, request, &use),
            .shell => self.runShellSlashCommand(allocator, request, &use),
            .custom => error.UnsupportedOperation,
        };
    }

    fn runUsageSlashCommand(self: *Client, allocator: std.mem.Allocator) !provider_types.RunSlashCommandResult {
        try self.ensureConnected();

        const payload = try self.callRpcForResultAlloc("account/usage/read", @as(?u8, null));
        defer self.allocator.free(payload);
        const maybe_rate_payload = self.callRpcForResultAlloc("account/rateLimits/read", @as(?u8, null)) catch |err| blk: {
            runtime_log.diagnostic("codex.runUsageSlashCommand rate limits unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        defer if (maybe_rate_payload) |rate_payload| self.allocator.free(rate_payload);

        return self.slashUsageResultAlloc(allocator, payload, maybe_rate_payload) catch |err| switch (err) {
            // If Codex changes the shape, keep the command useful instead of
            // failing the GUI action just because the prettier formatter broke.
            error.InvalidUsagePayload => self.slashJsonResultAlloc(allocator, "Usage", "Codex usage loaded.", payload),
            else => return err,
        };
    }

    /// Turn-free plan usage payloads as the app-server returned them, owned
    /// by `allocator`. `account` is null when `account/read` failed; rate
    /// limits are required.
    pub const UsagePayloads = struct {
        rate_limits: []u8,
        account: ?[]u8,
    };

    pub fn readUsagePayloadsAlloc(self: *Client, allocator: std.mem.Allocator) !UsagePayloads {
        try self.ensureConnected();
        const rate = try self.callRpcForResultAlloc("account/rateLimits/read", @as(?u8, null));
        defer self.allocator.free(rate);
        const maybe_account = self.callRpcForResultAlloc("account/read", .{}) catch |err| blk: {
            runtime_log.diagnostic("codex.readUsagePayloads account unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        defer if (maybe_account) |account| self.allocator.free(account);
        const rate_copy = try allocator.dupe(u8, rate);
        errdefer allocator.free(rate_copy);
        return .{
            .rate_limits = rate_copy,
            .account = if (maybe_account) |account| try allocator.dupe(u8, account) else null,
        };
    }

    fn runGoalSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
        use: *codex_full_access.Use,
    ) !provider_types.RunSlashCommandResult {
        const thread_id = request.thread_id orelse return error.MissingThreadId;
        self.loadForCommand(use, thread_id, request) catch |err|
            return self.slashTextResultAlloc(allocator, "Goal", "Codex goal not changed.", codex_reviewer.refusalText(err) orelse return err);
        if (request.supervised) sayFullAccessBefore(use, request);

        const args = std.mem.trim(u8, request.args, " \t\r\n");
        if (args.len == 0 or std.mem.eql(u8, args, "status")) {
            const payload = try self.callRpcForResultAlloc("thread/goal/get", .{ .threadId = thread_id });
            defer self.allocator.free(payload);
            return self.slashGoalResultAlloc(allocator, "Codex goal loaded.", payload);
        }

        if (std.mem.eql(u8, args, "clear")) {
            const payload = try self.callRpcForResultAlloc("thread/goal/clear", .{ .threadId = thread_id });
            defer self.allocator.free(payload);
            return self.slashGoalResultAlloc(allocator, "Codex goal cleared.", payload);
        }

        // From here on Codex works towards the goal by itself, also between
        // messages, when nobody is there to answer it.
        const works = !isGoalStatus(args) or std.mem.eql(u8, args, "active");
        if (works) {
            if (request.supervised) return self.slashTextResultAlloc(allocator, "Goal", "Codex goal not set.", GOAL_NEEDS_FULL_ACCESS);
            const now = try self.changeAccess(thread_id, false);
            if (now.?.asks) return self.slashTextResultAlloc(allocator, "Goal", "Codex goal not set.", "Codex still has this chat as supervised. Send a message first, then set the goal again.");
        }

        if (isGoalStatus(args)) {
            const payload = try self.callRpcForResultAlloc("thread/goal/set", .{
                .threadId = thread_id,
                .status = args,
            });
            defer self.allocator.free(payload);
            if (works) if (try self.pausedAgainAlloc(allocator, use, thread_id, request)) |paused| return paused;

            const notice = try std.fmt.allocPrint(allocator, "Codex goal marked {s}.", .{args});
            defer allocator.free(notice);
            return self.slashGoalResultAlloc(allocator, notice, payload);
        }

        const payload = try self.callRpcForResultAlloc("thread/goal/set", .{
            .threadId = thread_id,
            .objective = args,
        });
        defer self.allocator.free(payload);
        if (try self.pausedAgainAlloc(allocator, use, thread_id, request)) |paused| return paused;
        return self.slashGoalResultAlloc(allocator, "Codex goal updated.", payload);
    }

    /// Loading a chat can take long, and the person may have made it supervised
    /// before it had the goal. Then this pauses the goal, ends what Codex began
    /// for it, and says so. Null while the chat has full access.
    fn pausedAgainAlloc(self: *Client, allocator: std.mem.Allocator, use: *codex_full_access.Use, thread_id: []const u8, request: provider_types.RunSlashCommandRequest) !?provider_types.RunSlashCommandResult {
        const text = switch (accessNow(request)) {
            .full_access => return null,
            .supervised => GOAL_PAUSED_BY_SWITCH,
            .unknown => codex_reviewer.refusalText(error.CodexChatAccessUnknown).?,
        };
        // Else the goal's turn would pass for this command's. A message at work
        // keeps the access it began with.
        use.release();
        self.pauseNewGoal(thread_id) catch |err|
            return try self.slashTextResultAlloc(allocator, "Goal", "Codex goal not changed.", codex_reviewer.refusalText(err) orelse return err);
        return try self.slashTextResultAlloc(allocator, "Goal", "Codex goal marked paused.", text);
    }

    fn pauseNewGoal(self: *Client, thread_id: []const u8) !void {
        // Making the chat supervised may have paused it, but ends no turn while
        // a command is at work.
        _ = try self.pauseGoal(thread_id);
        // Its turn may only just begin.
        for (0..5) |_| {
            try self.stopRunningTurn(thread_id);
            sleepMs(100);
        }
    }

    fn loadForCommand(self: *Client, use: *codex_full_access.Use, thread_id: []const u8, request: provider_types.RunSlashCommandRequest) !void {
        try self.ensureConnected();
        const supervised = request.supervised;
        const switches = switch (try codex_full_access.take(self.owned_server_generation orelse 0, thread_id, use, if (request.command == .review) .review else .command, !supervised)) {
            .use => false,
            .first_supervised => true,
            .waits_for => unreachable,
        };
        if (!supervised) switch (accessNow(request)) {
            .full_access => {},
            .supervised => return error.CodexChatLowered,
            .unknown => return error.CodexChatAccessUnknown,
        };
        try self.refuseWhereSomethingRuns(thread_id, switches);
        const wait: ReadWait = .{ .idle_timeout_ms = RPC_IDLE_TIMEOUT_MS, .supervised = supervised };
        if (switches) return self.switchOver(use, thread_id, wait, request);
        if (supervised) _ = try self.loadSupervised(thread_id, wait) else try self.loadForUse(use, thread_id, wait);
    }

    /// Codex goes on with a chat's goal as soon as it loads the chat.
    fn loadForUse(self: *Client, use: *codex_full_access.Use, thread_id: []const u8, wait: ReadWait) !void {
        // A new one has nothing to go on with.
        if (self.loaded_threads.contains(thread_id)) return;
        use.sent = true;
        self.ensureThreadLoaded(thread_id, wait) catch |err| {
            if (err == error.CodexRpcFailed) use.sent = false;
            return err;
        };
    }

    /// A review never asks, so its sandbox and rules are all that counts.
    fn prepareReview(self: *Client, use: *codex_full_access.Use, thread_id: []const u8, request: provider_types.RunSlashCommandRequest) !void {
        try self.loadForCommand(use, thread_id, request);
        // An older one goes by what the chat was loaded with.
        if (request.supervised and !self.review_follows_access and !codex_project.limits(self.owned_server_generation orelse 0, thread_id).supervised) return error.CodexReviewTooOld;
        const now = try self.changeAccess(thread_id, request.supervised);
        if (!request.supervised) return;
        if (if (now) |answer| answer.unlimited else self.review_follows_access) return error.CodexReviewerNotConfirmed;
        try self.confirmPersonDecides(thread_id, request.cwd, RPC_WAIT);
    }

    fn runCompactSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
        use: *codex_full_access.Use,
    ) !provider_types.RunSlashCommandResult {
        const thread_id = request.thread_id orelse return error.MissingThreadId;
        self.loadForCommand(use, thread_id, request) catch |err|
            return self.slashTextResultAlloc(allocator, "Compact", "Thread context not compacted.", codex_reviewer.refusalText(err) orelse return err);

        self.callThreadCompactAndWait(thread_id, use) catch |err|
            return if (err == error.CodexTurnInterrupted) self.slashTextResultAlloc(allocator, "Compact", "Compacting stopped.", STOPPED_WITH_MESSAGE) else err;

        return self.slashTextResultAlloc(
            allocator,
            "Compact",
            "Compacted thread context.",
            "Thread context compacted.\n\nFuture Codex turns will continue from the compacted conversation summary.",
        );
    }

    fn runReviewSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
        use: *codex_full_access.Use,
    ) !provider_types.RunSlashCommandResult {
        const thread_id = request.thread_id orelse return error.MissingThreadId;
        self.prepareReview(use, thread_id, request) catch |err|
            return self.slashTextResultAlloc(allocator, "Review", "Codex review not started.", codex_reviewer.refusalText(err) orelse if (err == error.CodexReviewTooOld) REVIEW_TOO_OLD else return err);
        if (request.supervised) sayFullAccessBefore(use, request);

        const review = self.callReviewStartAndWait(allocator, thread_id, request, use) catch |err|
            return if (err == error.CodexTurnInterrupted) self.slashTextResultAlloc(allocator, "Review", "Codex review stopped.", STOPPED_WITH_MESSAGE) else err;
        defer allocator.free(review.text);
        const found = if (std.mem.trim(u8, review.text, &std.ascii.whitespace).len == 0)
            "Codex review completed with no findings."
        else
            review.text;
        const body = if (review.refused) try std.mem.concat(allocator, u8, &.{ found, REVIEW_REFUSED }) else found;
        defer if (review.refused) allocator.free(body);

        return self.slashTextResultAlloc(
            allocator,
            "Review",
            "Codex review completed.",
            body,
        );
    }

    fn runShellSlashCommand(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.RunSlashCommandRequest,
        use: *codex_full_access.Use,
    ) !provider_types.RunSlashCommandResult {
        const thread_id = request.thread_id orelse return error.MissingThreadId;
        if (request.supervised) return self.slashTextResultAlloc(allocator, "Shell", "Shell command was not run.", SHELL_NEEDS_FULL_ACCESS);
        const command = confirmedShellCommand(request.args) orelse {
            return self.slashTextResultAlloc(
                allocator,
                "Shell",
                "Shell command was not run.",
                "Codex shell commands run unsandboxed with full access. To confirm, use:\n\n/shell confirm <command>",
            );
        };
        self.loadForCommand(use, thread_id, request) catch |err|
            return self.slashTextResultAlloc(allocator, "Shell", "Shell command was not run.", codex_reviewer.refusalText(err) orelse return err);

        const output = try self.callShellCommandAndWait(allocator, thread_id, command, use);
        defer allocator.free(output);
        const body = try formatShellCommandResultAlloc(allocator, command, output);
        defer allocator.free(body);

        return self.slashTextResultAlloc(
            allocator,
            "Shell",
            "Codex shell command completed.",
            body,
        );
    }

    fn slashTextResultAlloc(
        self: *Client,
        allocator: std.mem.Allocator,
        title: []const u8,
        notice: []const u8,
        body_text: []const u8,
    ) !provider_types.RunSlashCommandResult {
        _ = self;
        const owned_notice = try allocator.dupe(u8, notice);
        errdefer allocator.free(owned_notice);
        const owned_title = try allocator.dupe(u8, title);
        errdefer allocator.free(owned_title);
        const body = try allocator.dupe(u8, body_text);
        errdefer allocator.free(body);

        return .{
            .handled = true,
            .notice = owned_notice,
            .transcript_title = owned_title,
            .transcript_body = body,
        };
    }

    fn slashJsonResultAlloc(
        self: *Client,
        allocator: std.mem.Allocator,
        title: []const u8,
        notice: []const u8,
        payload: []const u8,
    ) !provider_types.RunSlashCommandResult {
        _ = self;
        const owned_notice = try allocator.dupe(u8, notice);
        errdefer allocator.free(owned_notice);
        const owned_title = try allocator.dupe(u8, title);
        errdefer allocator.free(owned_title);
        const body = try std.fmt.allocPrint(allocator, "```json\n{s}\n```", .{payload});
        errdefer allocator.free(body);

        return .{
            .handled = true,
            .notice = owned_notice,
            .transcript_title = owned_title,
            .transcript_body = body,
        };
    }

    fn slashGoalResultAlloc(
        self: *Client,
        allocator: std.mem.Allocator,
        notice: []const u8,
        payload: []const u8,
    ) !provider_types.RunSlashCommandResult {
        _ = self;

        const body = formatGoalSummaryAlloc(allocator, payload) catch |err| switch (err) {
            error.InvalidGoalPayload => try std.fmt.allocPrint(allocator, "```json\n{s}\n```", .{payload}),
            else => return err,
        };
        errdefer allocator.free(body);
        const owned_notice = try allocator.dupe(u8, notice);
        errdefer allocator.free(owned_notice);
        const owned_title = try allocator.dupe(u8, "Goal");
        errdefer allocator.free(owned_title);

        return .{
            .handled = true,
            .notice = owned_notice,
            .transcript_title = owned_title,
            .transcript_body = body,
        };
    }

    fn slashUsageResultAlloc(
        self: *Client,
        allocator: std.mem.Allocator,
        payload: []const u8,
        maybe_rate_payload: ?[]const u8,
    ) !provider_types.RunSlashCommandResult {
        _ = self;

        const body = try formatUsageSummaryAlloc(allocator, payload, maybe_rate_payload);
        errdefer allocator.free(body);
        const owned_notice = try allocator.dupe(u8, "Codex usage loaded.");
        errdefer allocator.free(owned_notice);
        const owned_title = try allocator.dupe(u8, "Usage");
        errdefer allocator.free(owned_title);

        return .{
            .handled = true,
            .notice = owned_notice,
            .transcript_title = owned_title,
            .transcript_body = body,
        };
    }

    pub fn interruptThread(self: *Client, request: provider_types.InterruptThreadRequest) !void {
        try self.ensureConnected();

        if (request.turn_id) |turn_id| {
            const payload = self.callRpcForResultAlloc("turn/interrupt", .{
                .threadId = request.thread_id,
                .turnId = turn_id,
            }) catch |err| switch (err) {
                error.CodexRpcFailed => blk: {
                    break :blk try self.callRpcForResultAlloc("turn/interrupt", .{
                        .threadId = request.thread_id,
                    });
                },
                else => return err,
            };
            self.allocator.free(payload);
            return;
        }

        const payload = try self.callRpcForResultAlloc("turn/interrupt", .{
            .threadId = request.thread_id,
        });
        self.allocator.free(payload);
    }

    /// Terminates one retained terminal without interrupting its owning turn.
    pub fn terminateBackgroundTerminal(self: *Client, thread_id: []const u8, process_id: []const u8) !void {
        try self.ensureConnected();
        const short = self.beginShort(thread_id) orelse return error.BackgroundTerminalNotTerminated;
        defer short.end();
        if (!try self.mayHaveCommands(thread_id)) return error.BackgroundTerminalNotTerminated;
        try self.ensureThreadLoaded(thread_id, RPC_WAIT);
        const payload = try self.callRpcForResultAlloc("thread/backgroundTerminals/terminate", .{
            .threadId = thread_id,
            .processId = process_id,
        });
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const terminated = getObjectField(parsed.value, "terminated") orelse return error.InvalidBackgroundTerminalResponse;
        if (terminated != .bool or !terminated.bool) return error.BackgroundTerminalNotTerminated;
    }

    /// Reports whether one retained terminal is still present in the provider.
    pub fn backgroundTerminalIsRunning(self: *Client, thread_id: []const u8, process_id: []const u8) !bool {
        try self.ensureConnected();
        // Asked again soon.
        const short = self.beginShort(thread_id) orelse return true;
        defer short.end();
        if (!try self.mayHaveCommands(thread_id)) return false;
        // Polling uses a fresh app-server connection. Thread-scoped RPCs are
        // rejected until that connection resumes the persisted thread.
        try self.ensureThreadLoaded(thread_id, RPC_WAIT);
        const payload = try self.callRpcForResultAlloc("thread/backgroundTerminals/list", .{ .threadId = thread_id });
        defer self.allocator.free(payload);
        return backgroundTerminalListContainsProcess(self.allocator, payload, process_id);
    }

    fn emitBackgroundTerminals(self: *Client, thread_id: []const u8, request: provider_types.SendPromptRequest) !void {
        const on_stream_event = request.on_stream_event orelse return;
        var identities: std.Io.Writer.Allocating = .init(self.allocator);
        defer identities.deinit();
        try identities.writer.print("Provider thread ID: {s}", .{thread_id});
        const payload = try self.callRpcForResultAlloc("thread/backgroundTerminals/list", .{ .threadId = thread_id });
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const data = getObjectField(parsed.value, "data") orelse return error.InvalidBackgroundTerminalResponse;
        if (data != .array) return error.InvalidBackgroundTerminalResponse;
        for (data.array.items) |item| {
            const item_id = getOptionalObjectString(item, "itemId") orelse continue;
            const process_id = getOptionalObjectString(item, "processId") orelse continue;
            const command = getOptionalObjectString(item, "command") orelse continue;
            const cwd = getOptionalObjectString(item, "cwd") orelse "";
            const body = try std.fmt.allocPrint(self.allocator, "{s}\n\nProvider: codex\nCodex item ID: {s}\nProcess ID: {s}\nProvider thread ID: {s}\nCWD: {s}", .{ command, item_id, process_id, thread_id, cwd });
            defer self.allocator.free(body);
            on_stream_event(request.stream_context, .{ .message = .{ .title = "Background command", .body = body } });
            try identities.writer.print("\nCodex item ID: {s}", .{item_id});
        }
        const marker = try identities.toOwnedSlice();
        defer self.allocator.free(marker);
        on_stream_event(request.stream_context, .{ .message = .{ .title = "__verde_codex_background_snapshot", .body = marker } });
    }

    pub fn steerThread(self: *Client, request: provider_types.SteerThreadRequest) !void {
        try self.ensureConnected();
        const short = self.beginShort(request.thread_id) orelse return error.SteerNotDelivered;
        defer short.end();
        try self.ensureThreadLoaded(request.thread_id, RPC_WAIT);

        const payload = try self.callTurnSteerForResultAlloc(request);
        defer self.allocator.free(payload);
    }

    fn beginShort(self: *const Client, thread_id: []const u8) ?codex_full_access.Short {
        return codex_full_access.beginShort(self.owned_server_generation orelse 0, thread_id);
    }

    fn ensureConnected(self: *Client) !void {
        if (self.stream == null) {
            runtime_log.trace("codex.ensureConnected stream=null transport={s}", .{@tagName(self.config.transport)});
            switch (self.config.transport) {
                .websocket => self.connectWebSocket() catch |err| {
                    runtime_log.diagnostic("codex.ensureConnected connectWebSocket failed: {s}", .{@errorName(err)});
                    return err;
                },
                .stdio_jsonl => return error.TransportNotImplemented,
            }
        }

        if (!self.initialized) {
            runtime_log.trace("codex.ensureConnected initializing protocol", .{});
            self.initializeProtocol() catch |err| {
                runtime_log.diagnostic("codex.ensureConnected initializeProtocol failed: {s}", .{@errorName(err)});
                return err;
            };
            runtime_log.trace("codex.ensureConnected protocol initialized", .{});
        }
    }

    fn closeStream(self: *Client) void {
        if (self.stream) |stream| {
            self.writeCloseFrame(stream) catch {};
            var threaded = std.Io.Threaded.init_single_threaded;
            stream.close(threaded.io());
            self.stream = null;
        }
        if (self.owned_server_generation) |generation| {
            releaseOwnedClientRef(generation);
            self.owned_server_generation = null;
        }

        self.socket_locked = false;
        self.initialized = false;
        self.chat_keys = .unknown;
        self.reviewer = .answers;
        self.codex_minor = null;
    }

    fn connectWebSocket(self: *Client) !void {
        if (self.config.websocket_url == null) return self.connectOwnedWebSocket();
        const raw_url = self.effectiveWebSocketUrl() orelse return error.MissingWebSocketUrl;
        runtime_log.trace("codex.connectWebSocket begin url_len={d}", .{raw_url.len});
        const uri = std.Uri.parse(raw_url) catch |err| {
            runtime_log.diagnostic("codex.connectWebSocket Uri.parse failed: {s}", .{@errorName(err)});
            return err;
        };
        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        // Raw host like 0.16 Uri.getHost: HostName.fromUri rejects IP literals.
        const host = rawUriHost(uri, &host_buffer) catch |err| {
            runtime_log.diagnostic("codex.connectWebSocket getHost failed: {s}", .{@errorName(err)});
            return err;
        };

        if (!std.ascii.eqlIgnoreCase(uri.scheme, "ws")) {
            return error.UnsupportedWebSocketScheme;
        }

        const port = uri.port orelse 80;
        runtime_log.trace("codex.connectWebSocket target host_len={d} port={d}", .{ host.len, port });
        if (try self.tryConnectWebSocket(uri, host, port, null, runningServerDeadline())) |reached| {
            runtime_log.trace("codex.connectWebSocket connected existing server", .{});
            self.stream = reached.stream;
            return;
        }

        if (!self.config.launch_on_connect) {
            return error.NotConnected;
        }

        shared_server_state.mutex.lock();
        defer shared_server_state.mutex.unlock();
        runtime_log.trace("codex.connectWebSocket acquired shared server lock owns_child={} has_child={}", .{
            shared_server_state.owns_child,
            shared_server_state.child != null,
        });

        const deadline: codex_launch.Deadline = .after(START_TIMEOUT_MS);
        if (try self.tryConnectWebSocket(uri, host, port, null, deadline.leaving(UNLOCKED_START_MS))) |reached| {
            runtime_log.trace("codex.connectWebSocket connected after lock", .{});
            self.stream = reached.stream;
            return;
        }

        if (shared_server_state.owns_child) {
            if (try self.waitForWebSocket(uri, host, port, deadline.leaving(UNLOCKED_START_MS))) |stream| {
                self.stream = stream;
                return;
            }
            stopOwnedServerLocked();
            if (try self.tryConnectWebSocket(uri, host, port, null, deadline)) |reached| {
                self.stream = reached.stream;
                return;
            }
        }

        self.spawnWebSocketServer(.{ .configured_url = raw_url }, deadline) catch |err| {
            runtime_log.diagnostic("codex.connectWebSocket spawnWebSocketServer failed: {s}", .{@errorName(err)});
            return err;
        };

        // Brief pause so the child can bind and accept before we hammer the port.
        sleepMs(80);

        if (try self.waitForWebSocket(uri, host, port, deadline)) |stream| {
            runtime_log.trace("codex.connectWebSocket connected after spawn", .{});
            self.stream = stream;
            return;
        }

        stopOwnedServerLocked();
        if (try self.tryConnectWebSocket(uri, host, port, null, deadline.within(1_000))) |reached| {
            self.stream = reached.stream;
            return;
        }

        return error.NotConnected;
    }

    fn effectiveWebSocketUrl(self: *const Client) ?[]const u8 {
        return self.config.websocket_url;
    }

    /// Connects only to the app-server this process spawned and still owns.
    /// Codex answers on loopback without authenticating itself, so a shared
    /// well-known port let whatever listened there (the user's own Codex from
    /// another HOME/CODEX_HOME, another account, any local process) serve
    /// Verde's chats and readiness with its own account. A fresh ephemeral
    /// port per spawn plus a liveness check on the spawned child replaces
    /// trusting the port number. Without `launch_on_connect` (readiness
    /// probes) no owned server means `NotConnected`.
    fn connectOwnedWebSocket(self: *Client) !void {
        if (self.config.launch_on_connect) {
            recycleIdleStaleOwnedServer(self.allocator, self.config.executable);
        }
        var url_buffer: [OWNED_URL_CAPACITY]u8 = undefined;
        var tried_generation: ?u64 = null;
        if (ownedServerUrl(&url_buffer)) |running| {
            // Other chats must not wait for this one, so without the lock.
            const attempts: Attempts = if (self.config.launch_on_connect) .until_deadline else .one;
            if (try self.connectOwnedUrl(running.url, runningServerDeadline(), attempts, false)) |connected| return self.useOwned(connected);
            tried_generation = running.generation;
        }
        if (!self.config.launch_on_connect) return error.NotConnected;

        shared_server_state.mutex.lock();
        defer shared_server_state.mutex.unlock();
        const deadline: codex_launch.Deadline = .after(START_TIMEOUT_MS);
        if (shared_server_state.owns_child and shared_server_state.url_len > 0 and
            (tried_generation == null or tried_generation.? != shared_server_state.generation))
        {
            const url = url_buffer[0..shared_server_state.url_len];
            @memcpy(url, shared_server_state.url_bytes[0..url.len]);
            // Another client started it meanwhile, and has reached it.
            if (try self.connectOwnedUrl(url, deadline.leaving(UNLOCKED_START_MS), .until_deadline, true)) |connected| return self.useOwned(connected);
        }
        // Also one launched for an explicit URL, which is not on a private port.
        if (shared_server_state.child != null) stopOwnedServerLocked();

        while (true) {
            self.spawnWebSocketServer(.private, deadline) catch |err| {
                runtime_log.diagnostic("codex.connectOwnedWebSocket spawnWebSocketServer failed: {s}", .{@errorName(err)});
                return err;
            };
            const locked = shared_server_state.socket_locked;
            // Without the lock it has yet to bind its port.
            if (!locked) sleepMs(80);
            const url = url_buffer[0..shared_server_state.url_len];
            @memcpy(url, shared_server_state.url_bytes[0..url.len]);
            const until = if (locked) deadline.leaving(UNLOCKED_START_MS) else deadline;
            if (try self.connectOwnedUrl(url, until, .until_deadline, true)) |connected| {
                runtime_log.trace("codex.connectOwnedWebSocket connected after spawn", .{});
                return self.useOwned(connected);
            }
            const file = codex_launch.FileIdentity.of(shared_server_state.executable_bytes[0..shared_server_state.executable_len]);
            stopOwnedServerLocked();
            if (!locked or codex_launch.stopping()) return error.NotConnected;
            // The lock came about and still kept the chat out, so once more
            // without it.
            shared_server_state.lock_retry.failed(file);
        }
    }

    const ConnectedOwnedStream = struct {
        stream: std.Io.net.Stream,
        generation: u64,
        socket_locked: bool,
    };

    fn useOwned(self: *Client, connected: ConnectedOwnedStream) void {
        self.stream = connected.stream;
        self.owned_server_generation = connected.generation;
        self.socket_locked = connected.socket_locked;
    }

    const Attempts = enum { one, until_deadline };

    /// A port reserved for a codex without the lock can be taken before it
    /// binds it; codex then exits. Keep a connection only while the spawned
    /// child still runs and still owns `url`.
    fn connectOwnedUrl(
        self: *Client,
        url: []const u8,
        deadline: codex_launch.Deadline,
        attempts: Attempts,
        comptime caller_holds_lock: bool,
    ) !?ConnectedOwnedStream {
        const uri = try std.Uri.parse(url);
        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = try rawUriHost(uri, &host_buffer);
        const port = uri.port orelse return error.MissingWebSocketPort;
        var threaded = std.Io.Threaded.init_single_threaded;
        while (true) {
            var token_buffer: [SOCKET_TOKEN_LEN]u8 = undefined;
            defer std.crypto.secureZero(u8, &token_buffer);
            // Asked again each time: it may have ended since.
            const access = ownedServerAccess(url, &token_buffer, caller_holds_lock) orelse return null;
            const connected = self.tryConnectWebSocket(uri, host, port, access, deadline) catch |err| switch (err) {
                error.NotOurCodex => return null,
            };
            if (connected) |reached| {
                if (acquireOwnedClientRef(url, caller_holds_lock)) |generation| {
                    return .{ .stream = reached.stream, .generation = generation, .socket_locked = reached.recognised };
                }
                reached.stream.close(threaded.io());
                return null;
            }
            if (attempts == .one or deadline.passed()) return null;
            sleepMs(100);
        }
    }

    fn runningServerDeadline() codex_launch.Deadline {
        return codex_launch.Deadline.after(RUNNING_SERVER_TIMEOUT_MS).despiteStop(STOPPING_CONNECT_MS);
    }

    const ServerPurpose = union(enum) {
        /// Only this process connects, so the socket gets a password.
        private,
        /// Others may be told this URL, and cannot learn a password.
        configured_url: []const u8,
    };

    /// Starts the shared child and, for a private one, records its URL.
    fn spawnWebSocketServer(self: *Client, purpose: ServerPurpose, deadline: codex_launch.Deadline) !void {
        if (shared_server_state.child != null) return;
        if (codex_launch.stopping()) return error.NotConnected;

        runtime_log.trace("codex.spawnWebSocketServer begin purpose={s}", .{@tagName(purpose)});
        var env_map = process_env.buildAugmentedEnvMap(self.allocator) catch |err| {
            runtime_log.diagnostic("codex.spawnWebSocketServer buildAugmentedEnvMap failed: {s}", .{@errorName(err)});
            return err;
        };
        defer env_map.deinit();

        const executable = process_env.resolveExecutableInEnvMapAlloc(self.allocator, &env_map, self.config.executable) catch |err| {
            runtime_log.diagnostic("codex.spawnWebSocketServer resolve executable failed executable={s}: {s}", .{ self.config.executable, @errorName(err) });
            return err;
        };
        defer self.allocator.free(executable);
        runtime_log.trace("codex.spawnWebSocketServer executable={s}", .{executable});

        var canonical_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const canonical_executable = canonicalExecutablePath(executable, &canonical_buf);

        // A Verde that died without stopping its server leaves it holding
        // Codex thread-writer locks; clear those before the first launch.
        reapOrphanedServersOnce(self.allocator);
        chat_temp.removeUnused(self.allocator);
        // Tag the server with its owner so a later Verde can tell an orphan
        // from another live instance's server.
        var owner_buffer: [48]u8 = undefined;
        if (codex_orphans.ownerMarker(&owner_buffer)) |marker| {
            env_map.put(codex_orphans.OWNER_ENV, marker) catch |err| {
                runtime_log.diagnostic("codex.spawnWebSocketServer owner marker failed: {s}", .{@errorName(err)});
            };
        }

        switch (purpose) {
            .configured_url => |url| try self.launchServer(executable, &.{url}, &env_map, .ignore),
            .private => {
                const file = codex_launch.FileIdentity.of(canonical_executable);
                const retry = &shared_server_state.lock_retry;
                const lock: codex_launch.SocketLock, const locked = if (codex_peer.supported and retry.mayTry(file)) tried: {
                    const lock = codex_launch.socketLock(self.allocator, executable, &env_map, deadline.within(SOCKET_TOKEN_PROBE_TIMEOUT_MS));
                    const locked = lock == .available and try self.launchLockedServer(executable, &env_map, deadline.leaving(UNLOCKED_START_MS));
                    // Verde gave up, which says nothing about this Codex.
                    if (!locked and codex_launch.stopping()) return error.NotConnected;
                    if (locked) {
                        retry.* = .{};
                    } else if (lock == .too_old) {
                        retry.* = .{ .file = file };
                    } else retry.failed(file);
                    break :tried .{ lock, locked };
                } else .{ .unknown, false };
                if (!locked) {
                    warnSocketNotLockedOnce(lock);
                    const url = try reserveLoopbackWebSocketUrl(&shared_server_state.url_bytes);
                    try self.launchServer(executable, &.{url}, &env_map, .ignore);
                    shared_server_state.url_len = url.len;
                    shared_server_state.cannot_lock = !codex_peer.supported or lock == .too_old;
                }
            },
        }

        if (canonical_executable.len <= shared_server_state.executable_bytes.len) {
            @memcpy(shared_server_state.executable_bytes[0..canonical_executable.len], canonical_executable);
            shared_server_state.executable_len = canonical_executable.len;
        } else {
            shared_server_state.executable_len = 0;
        }
    }

    /// Lets Codex pick its own port. A port chosen here could be taken by
    /// another program before Codex binds it, and that program would then be
    /// told the password. False, with no child left, when Codex does not say
    /// which port it got, or it cannot be shown to hold that port and a
    /// connection to it: every later chat depends on that.
    fn launchLockedServer(
        self: *Client,
        executable: []const u8,
        env_map: *const std.process.Environ.Map,
        deadline: codex_launch.Deadline,
    ) !bool {
        var token = try newSocketToken();
        defer std.crypto.secureZero(u8, &token);
        const token_hash = socketTokenHash(&token);
        const pair: ?codex_launch.OutputPair = if (comptime builtin.os.tag == .windows) null else codex_launch.OutputPair.open() catch return false;
        var output: ?std.Io.File = if (pair) |ends| ends.ours else null;
        var threaded = std.Io.Threaded.init_single_threaded;
        errdefer if (output) |file| file.close(threaded.io());
        // Only the hash is an argument: other processes can read those.
        const launched = self.launchServer(executable, &.{
            "ws://127.0.0.1:0",
            "--ws-auth",
            "capability-token",
            codex_launch.SOCKET_TOKEN_HASH_FLAG,
            &token_hash,
        }, env_map, if (pair) |ends| .{ .file = ends.childs } else .pipe);
        if (pair) |ends| ends.childs.close(threaded.io());
        try launched;
        errdefer stopOwnedServerLocked();

        const child = &shared_server_state.child.?;
        if (pair == null) {
            output = child.child.stderr.?;
            child.child.stderr = null;
        }
        const watched = output.?;
        output = null;
        if (codex_launch.OutputWatch.start(watched, .listen_port)) |watch| {
            shared_server_state.output_watch = watch;
            if (watch.wait(deadline)) |port| listening: {
                // Now, while no chat has run a command in it.
                const server = codex_peer.findListener(child, @intCast(port)) orelse {
                    runtime_log.diagnostic("codex.launchLockedServer the named port is not Codex's", .{});
                    break :listening;
                };
                if (!isRecognised(server, @intCast(port), deadline.within(RECOGNISE_TIMEOUT_MS))) {
                    runtime_log.diagnostic("codex.launchLockedServer the system does not show Codex's connections", .{});
                    break :listening;
                }
                shared_server_state.server_process = server;
                codex_commands.noteServer(.{ .pid = server.pid, .started = server.started });
                shared_server_state.holder_unknown.store(false, .release);
                const url = try std.fmt.bufPrint(&shared_server_state.url_bytes, "ws://127.0.0.1:{d}", .{port});
                shared_server_state.url_len = url.len;
                shared_server_state.socket_token = token;
                shared_server_state.socket_locked = true;
                return true;
            }
        } else |err| {
            runtime_log.diagnostic("codex.launchLockedServer cannot read output: {s}", .{@errorName(err)});
        }
        stopOwnedServerLocked();
        return false;
    }

    /// Whether the system shows `server` at the other end of a connection.
    fn isRecognised(server: codex_peer.Process, port: u16, deadline: codex_launch.Deadline) bool {
        var threaded = std.Io.Threaded.init_single_threaded;
        const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
        const stream = address.connect(threaded.io(), .{ .mode = .stream }) catch return false;
        defer stream.close(threaded.io());
        return codex_peer.connectionHolder(server, stream.socket.address.getPort(), port, deadline) == .server;
    }

    /// `listen` is the URL to listen on and any options after it.
    fn launchServer(
        self: *Client,
        executable: []const u8,
        listen: []const []const u8,
        env_map: *const std.process.Environ.Map,
        stderr: std.process.SpawnOptions.StdIo,
    ) !void {
        const launch = [_][]const u8{ executable, "app-server", "--listen" };
        const argv = try std.mem.concat(self.allocator, []const u8, &.{ &launch, listen });
        defer self.allocator.free(argv);

        var threaded_spawn = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer threaded_spawn.deinit();
        const child = platform_process.spawn(self.allocator, threaded_spawn.io(), .{
            .argv = argv,
            .stdin = .ignore,
            // codex prints a startup banner. A detached daemon may have dead
            // inherited pipes, so app-server stdio goes to the null device or
            // to a pipe that this process reads to the end.
            .stdout = .ignore,
            .stderr = stderr,
            .for_all_chats = true,
            // The app-server is shared across projects and outlives individual
            // workspaces. Keep its process cwd daemon-owned; request cwd is
            // carried explicitly by each thread/list/start/resume RPC.
            .cwd = .inherit,
            .environ_map = env_map,
            .scope = .agent,
            .ends_with_daemon = true,
        }) catch |err| {
            runtime_log.diagnostic("codex.spawnWebSocketServer process.spawn failed: {s}", .{@errorName(err)});
            return err;
        };

        lifecycle_log.info("owned app-server started pid={d}", .{child.processId() orelse 0});
        shared_server_state.child = child;
        shared_server_state.owns_child = true;
        shared_server_state.generation +%= 1;
        shared_server_state.active_clients = 0;
    }

    const Reached = struct {
        stream: std.Io.net.Stream,
        /// Whether the system showed our own locked Codex at the other end.
        recognised: bool = false,
    };

    /// A Codex that runs with a password goes on asking for it, also when the
    /// system stops saying who holds a connection. The chat then still connects,
    /// without counting as locked, because a new app-server would end what other
    /// chats run in this one. Should another program have the connection after
    /// all, it gets the password, which only this one Codex takes. It also gets
    /// the prompt and answers in Codex's place, as with a Codex without a
    /// password. On Linux and macOS Codex must have stopped listening for that;
    /// on Windows two programs can share a port, so it may still be running. A
    /// chat key is never sent here: that takes a connection that is recognised.
    fn tryConnectWebSocket(
        self: *Client,
        uri: std.Uri,
        host: []const u8,
        port: u16,
        access: ?OwnedServerAccess,
        deadline: codex_launch.Deadline,
    ) !?Reached {
        var threaded = std.Io.Threaded.init_single_threaded;
        const address = std.Io.net.IpAddress.parse(host, port) catch
            std.Io.net.IpAddress.resolve(threaded.io(), host, port) catch return null;
        const stream = address.connect(threaded.io(), .{ .mode = .stream }) catch return null;
        errdefer stream.close(threaded.io());

        const answer_deadline = deadline.within(HANDSHAKE_IDLE_TIMEOUT_MS);
        const holder_unknown = &shared_server_state.holder_unknown;
        var recognised = false;
        if (access) |owned| {
            const wait_ms: i64 = if (holder_unknown.load(.acquire)) HOLDER_RECHECK_MS else HOLDER_WAIT_MS;
            recognised = try holdsConnection(owned.process, stream, port, answer_deadline.within(wait_ms));
        }
        self.performWebSocketHandshake(stream, uri, host, port, if (access) |owned| owned.token else null, answer_deadline) catch |err| {
            runtime_log.trace("codex.tryConnectWebSocket handshake not ready: {s}", .{@errorName(err)});
            stream.close(threaded.io());
            return null;
        };
        if (access) |owned| {
            // A busy Codex may have accepted it only now.
            if (!recognised) recognised = try holdsConnection(owned.process, stream, port, answer_deadline.within(HOLDER_RECHECK_MS));
            if (holder_unknown.swap(!recognised, .acq_rel) == recognised) {
                lifecycle_log.warn("codex app-server {s}", .{if (recognised) "is recognised again" else "cannot be recognised on its port; its chats go on without counting as locked"});
            }
        }
        return .{ .stream = stream, .recognised = recognised };
    }

    /// False when the system does not say. An error when it is someone else.
    fn holdsConnection(server: codex_peer.Process, stream: std.Io.net.Stream, port: u16, deadline: codex_launch.Deadline) error{NotOurCodex}!bool {
        const holder = codex_peer.connectionHolder(server, stream.socket.address.getPort(), port, deadline);
        if (holder == .server) return true;
        if (holder == .unknown and !codex_peer.portIsTaken(server, port)) return false;
        runtime_log.diagnostic("codex.tryConnectWebSocket the port is no longer Codex's", .{});
        return error.NotOurCodex;
    }

    fn waitForWebSocket(
        self: *Client,
        uri: std.Uri,
        host: []const u8,
        port: u16,
        deadline: codex_launch.Deadline,
    ) !?std.Io.net.Stream {
        while (true) {
            if (try self.tryConnectWebSocket(uri, host, port, null, deadline)) |reached| return reached.stream;
            if (deadline.passed()) return null;
            sleepMs(100);
        }
    }

    fn performWebSocketHandshake(
        self: *Client,
        stream: std.Io.net.Stream,
        uri: std.Uri,
        host: []const u8,
        port: u16,
        token: ?[]const u8,
        deadline: codex_launch.Deadline,
    ) !void {
        var nonce: [16]u8 = undefined;
        var threaded = std.Io.Threaded.init_single_threaded;
        try std.Io.randomSecure(threaded.io(), &nonce);

        const key = try encodeBase64Alloc(self.allocator, &nonce);
        defer self.allocator.free(key);

        const accept_expected = try computeAcceptKeyAlloc(self.allocator, key);
        defer self.allocator.free(accept_expected);

        const host_header = if (port == 80)
            try self.allocator.dupe(u8, host)
        else
            try std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ host, port });
        defer self.allocator.free(host_header);

        const request_target = try buildRequestTargetAlloc(self.allocator, uri);
        defer self.allocator.free(request_target);

        // Sized up front: memory that grows leaves copies of the password behind.
        const format_len = 256;
        const token_len = if (token) |value| value.len else 0;
        const request_buffer = try self.allocator.alloc(u8, format_len + request_target.len + host_header.len + key.len + token_len);
        defer {
            if (token != null) std.crypto.secureZero(u8, request_buffer);
            self.allocator.free(request_buffer);
        }
        const request = try std.fmt.bufPrint(
            request_buffer,
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n{s}{s}{s}\r\n",
            .{
                request_target,
                host_header,
                key,
                if (token != null) "Authorization: Bearer " else "",
                token orelse "",
                if (token != null) "\r\n" else "",
            },
        );
        try streamWriteAll(stream, request);

        const status_line = try readHttpLineAlloc(self.allocator, stream, deadline);
        defer self.allocator.free(status_line);
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101")) {
            return error.WebSocketUpgradeRejected;
        }

        var accept_header: ?[]u8 = null;
        defer if (accept_header) |line| self.allocator.free(line);

        while (true) {
            const line = try readHttpLineAlloc(self.allocator, stream, deadline);
            if (line.len == 0) {
                self.allocator.free(line);
                break;
            }

            if (std.ascii.startsWithIgnoreCase(line, "sec-websocket-accept:")) {
                accept_header = line;
            } else {
                self.allocator.free(line);
            }
        }

        const accept_line = accept_header orelse return error.MissingWebSocketAccept;
        const colon_index = std.mem.indexOfScalar(u8, accept_line, ':') orelse return error.MissingWebSocketAccept;
        const accept_value = std.mem.trim(u8, accept_line[colon_index + 1 ..], " \t");
        if (!std.mem.eql(u8, accept_value, accept_expected)) {
            return error.WebSocketAcceptMismatch;
        }
    }

    fn initializeProtocol(self: *Client) !void {
        const params = .{
            .clientInfo = .{
                .name = "editorts_native",
                .title = "EditorTs Native",
                .version = "0.1.0",
            },
            .capabilities = .{
                .experimentalApi = true,
            },
        };

        var attempt: usize = 0;
        while (attempt < MAX_PROTOCOL_INIT_ATTEMPTS) : (attempt += 1) {
            const payload = self.callRpcForResultAlloc("initialize", params) catch |err| switch (err) {
                error.CodexRpcFailed, error.ServerOverloaded => {
                    if (attempt + 1 >= MAX_PROTOCOL_INIT_ATTEMPTS) return err;
                    runtime_log.diagnostic("codex.initializeProtocol retry attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
                    sleepMs(120 + @as(u64, attempt) * 80);
                    continue;
                },
                else => return err,
            };
            defer self.allocator.free(payload);
            self.chat_keys = initializedChatKeySupport(self.allocator, payload, builtin.os.tag);
            self.reviewer = codex_reviewer.support(self.allocator, payload);
            self.codex_minor = codex_reviewer.minorVersion(self.allocator, payload);
            self.review_follows_access = codex_reviewer.reviewFollowsAccess(self.allocator, payload);

            try self.sendNotification("initialized", .{});
            self.initialized = true;
            return;
        }
        return error.CodexRpcFailed;
    }

    fn startThread(
        self: *Client,
        allocator: std.mem.Allocator,
        request: provider_types.SendPromptRequest,
    ) ![]u8 {
        const supervised = !shouldAutoApproveRequest(request);
        var project = try self.projectSettingsAlloc(request.cwd orelse self.config.cwd, supervised);
        defer if (project) |*settings| settings.deinit();
        const brought: ?*const codex_project.Settings = if (project) |*settings| settings else null;
        const left_out = if (supervised) brought else null;
        const server = self.owned_server_generation orelse 0;
        if (supervised) codex_project.supervise(server);

        const temp = if (self.hasTempFolder(request)) chat_temp.createAlloc(self.allocator) else null;
        defer if (temp) |path| self.allocator.free(path);
        errdefer if (temp) |path| chat_temp.discard(path);
        var given: ?codex_chat_keys.Turn = null;
        const payload = try self.startThreadWithKeyAlloc(request, &given, left_out, temp);
        defer self.allocator.free(payload);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();

        const thread = getObjectField(parsed.value, "thread") orelse return error.MissingThreadId;
        const id = getOptionalObjectString(thread, "id") orelse return error.MissingThreadId;
        const how = try self.noteLoaded(server, id, parsed.value, brought, left_out != null);
        if (supervised and !how.clean()) return error.CodexProjectUnanswered;
        try self.rememberLoadedThread(id, parsed.value);
        if (temp) |path| chat_temp.bind(path, id);
        codex_project.noteLimits(server, id, .{ .temp = temp != null, .supervised = supervised });
        if (given) |turn| {
            if (codex_chat_keys.bind(turn, self.owned_server_generation orelse 0, id)) |_|
                settleChatKey(turn, .given, "sent with the new chat")
            else |err| {
                codex_chat_keys.forgetChat(turn.registry, turn.chat);
                settleNoChatKey(turn, err);
            }
        }
        return allocator.dupe(u8, id);
    }

    /// Starts the thread with the chat's key where Codex can take it. `given`
    /// is set only then; otherwise the turn is settled as having none.
    fn startThreadWithKeyAlloc(self: *Client, request: provider_types.SendPromptRequest, given: *?codex_chat_keys.Turn, left_out: ?*const codex_project.Settings, temp: ?[]const u8) ![]u8 {
        const turn = chatKeyTurn(request) orelse return self.callThreadStartAlloc(request, null, left_out, temp);
        // The chat's earlier conversation speaks for it no more, whether or
        // not the new one gets a key.
        codex_chat_keys.forgetChat(turn.registry, turn.chat);
        var sent = self.newThreadKey(turn, request) catch |err| {
            settleNoChatKey(turn, err);
            return self.callThreadStartAlloc(request, null, left_out, temp);
        };
        defer sent.deinit(self.allocator);
        const payload = self.callThreadStartAlloc(request, &sent, left_out, temp) catch |err| {
            codex_chat_keys.forgetChat(turn.registry, turn.chat);
            settleNoChatKey(turn, err);
            // Codex may refuse only the key.
            if (err != error.CodexRpcFailed) return err;
            return self.callThreadStartAlloc(request, null, left_out, temp);
        };
        given.* = turn;
        return payload;
    }

    /// What the project of a chat brings along, looked up before every message.
    fn projectSettingsAlloc(self: *Client, folder: ?[]const u8, supervised: bool) !?codex_project.Settings {
        var settings = try codex_project.lookAlloc(self.allocator, folder orelse ".") orelse return null;
        if (supervised and settings.without_config) if (self.codex_minor) |minor| if (minor < codex_project.LEAVES_ALL_OUT) {
            settings.deinit();
            return error.CodexProjectTooOld;
        };
        return settings;
    }

    /// Notes how Codex loaded a chat, by the folder it names in `result`.
    /// `brought` was there before, and `left_out` is whether Codex was asked to
    /// leave that out. Settings that appeared meanwhile count as loaded.
    fn noteLoaded(self: *Client, server: u64, thread_id: []const u8, result: std.json.Value, brought: ?*const codex_project.Settings, left_out: bool) !codex_project.Loaded {
        const folder = getOptionalObjectString(result, "cwd") orelse {
            try codex_project.note(server, thread_id, .unknown, ".");
            return .unknown;
        };
        const covered = if (brought) |settings| settings.covers(folder) else false;
        const how: codex_project.Loaded = if (covered)
            (if (left_out) .left_out else .with)
        else if (try codex_project.lookAlloc(self.allocator, folder)) |found| other: {
            var settings = found;
            settings.deinit();
            break :other .with;
        } else .without;
        try codex_project.note(server, thread_id, how, folder);
        if (how == .left_out) try self.sayLeftOut(brought.?, result);
        return how;
    }

    /// For the chat. `result` is what Codex answered when it loaded it.
    fn sayLeftOut(self: *Client, settings: *const codex_project.Settings, result: std.json.Value) !void {
        const line = try settings.lineAlloc(self.allocator, result);
        if (self.left_out_line) |old| self.allocator.free(old);
        self.left_out_line = line;
    }

    fn newThreadKey(self: *Client, turn: codex_chat_keys.Turn, request: provider_types.SendPromptRequest) !SentKey {
        const server = try self.chatKeyServer();
        const cwd = request.cwd orelse return error.NoFolder;
        const url = try self.verdeUrlTakingKeyAlloc(cwd, null, request);
        errdefer self.allocator.free(url);
        return .{ .url = url, .key = try codex_chat_keys.keyFor(turn, server, null, .{ .url = url, .cwd = cwd }), .own_timeout = self.verde_timeout };
    }

    /// Whether the turn's chat works in a temp folder of its own
    /// (`chat_temp`). Titles and other work beside a chat don't, nor does a
    /// Codex that Verde didn't start.
    fn hasTempFolder(self: *const Client, request: provider_types.SendPromptRequest) bool {
        return self.owned_server_generation != null and chatKeyTurn(request) != null and
            !shouldAutoApproveRequest(request) and request.sandbox_mode == .workspace_write;
    }

    /// The app-server a chat key may be sent to: our own, closed to every
    /// other process, and new enough.
    fn chatKeyServer(self: *const Client) !u64 {
        const server = self.owned_server_generation orelse return error.NotOurCodex;
        // What an open socket says of its version may be another program's word.
        if (!self.socketIsLocked()) return if (ownedServerCannotLock(server)) error.CodexCannotLock else error.SocketNotLocked;
        return switch (self.chat_keys) {
            .known => server,
            .too_old => error.CodexTooOld,
            .unknown => error.UnknownCodexVersion,
        };
    }

    /// The address of the `verde` server a chat in `cwd` uses, if that is the
    /// one Verde set up for the user and its headers can take the key as it
    /// is. Everything else is somebody else's server or choice. `expected` is
    /// where a key went before; null asks Verde for its own address.
    ///
    /// The config can change right after. What must hold for as long as Codex
    /// has the key is therefore sent with it (`writeChatKeyConfig`).
    fn verdeUrlTakingKeyAlloc(self: *Client, cwd: []const u8, expected: ?[]const u8, request: ?provider_types.SendPromptRequest) ![]u8 {
        const url = if (expected) |value| try self.allocator.dupe(u8, value) else try verdeUrlAlloc(self.allocator);
        errdefer self.allocator.free(url);
        const payload = try self.callRpcForResultAllocWait("config/read", .{ .cwd = cwd, .includeLayers = true }, chatKeyWait(request));
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        if (!verdeTakesChatKey(parsed.value, url)) return error.OtherVerdeServer;
        self.verde_timeout = verdeOwnTimeout(parsed.value);
        return url;
    }

    /// The folder a chat works in, as Codex keeps it.
    fn chatFolderAlloc(self: *Client, thread_id: []const u8, wait: ReadWait) ![]u8 {
        const payload = try self.callRpcForResultAllocWait("thread/read", .{ .threadId = thread_id, .includeTurns = false }, wait);
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const thread = getObjectField(parsed.value, "thread") orelse return error.MissingRpcResult;
        return self.allocator.dupe(u8, getOptionalObjectString(thread, "cwd") orelse return error.MissingRpcResult);
    }

    /// Codex ends a chat's commands when it drops the chat. Loading it only to
    /// look would give it the limits of a supervised one: the access isn't known.
    fn mayHaveCommands(self: *Client, thread_id: []const u8) !bool {
        return self.threadIsLoaded(thread_id, RPC_WAIT) catch |err| switch (err) {
            error.CodexTurnInterrupted, error.ConnectionClosed => err,
            else => true,
        };
    }

    fn threadIsLoaded(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        const payload = try self.callRpcForResultAllocWait("thread/loaded/list", NO_PARAMS, wait);
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        for ((try completeList(parsed.value)).items) |id| {
            if (id == .string and std.mem.eql(u8, id.string, thread_id)) return true;
        }
        return false;
    }

    /// Tells the person of a supervised chat, before `request` goes out, that
    /// something may still run with full access.
    fn sayFullAccessBefore(use: *const codex_full_access.Use, request: anytype) void {
        const on_event = request.on_stream_event orelse return;
        if (codex_full_access.sayNow(use)) on_event(request.stream_context, .{ .message = .{ .title = "Supervised chat", .body = codex_full_access.LINE } });
    }

    /// The chat's access as saved now. Work beside a chat isn't asked about.
    fn accessNow(request: anytype) provider_types.ChatAccess {
        const ask = request.chat_access orelse return .full_access;
        return ask(request.stream_context);
    }

    /// Whether Codex may load this idle thread anew without ending anything
    /// that still runs for it. Codex lists every command it kept running; a
    /// sub-agent is a loaded thread of its own. Anything unclear means no.
    fn reloadEndsNothing(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        {
            const payload = try self.callRpcForResultAllocWait("thread/backgroundTerminals/list", .{ .threadId = thread_id }, wait);
            defer self.allocator.free(payload);
            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
            defer parsed.deinit();
            if ((try completeList(parsed.value)).items.len != 0) return false;
        }
        const payload = try self.callRpcForResultAllocWait("thread/loaded/list", NO_PARAMS, wait);
        defer self.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const loaded = try completeList(parsed.value);
        var checks: usize = 0;
        for (loaded.items) |id| {
            if (id != .string) return false;
            if (std.mem.eql(u8, id.string, thread_id)) continue;
            // Another chat's own conversation, as most of them are.
            if (codex_chat_keys.isChat(self.owned_server_generation orelse 0, id.string)) continue;
            checks += 1;
            if (checks > MAX_SUB_AGENT_CHECKS) return false;
            const read = try self.callRpcForResultAllocWait("thread/read", .{ .threadId = id.string, .includeTurns = false }, wait);
            defer self.allocator.free(read);
            var other = try std.json.parseFromSlice(std.json.Value, self.allocator, read, .{});
            defer other.deinit();
            const thread = getObjectField(other.value, "thread") orelse return false;
            if (mayBeSubAgentOf(thread, thread_id)) return false;
        }
        return true;
    }

    /// How to load a thread so that its chat has its key, if that is possible
    /// without ending anything. Also settles whether this turn's agent has it,
    /// unless loading the thread does.
    /// `folder` is the chat's.
    fn chatKeyResume(self: *Client, thread_id: []const u8, folder: ?[]const u8, wait: ReadWait) ThreadResume {
        const request = wait.request;
        var plan: ThreadResume = .{
            .service_tier = if (request) |value| value.service_tier else null,
            // For a command `changeAccess` sets the rest. Full access asks nobody.
            .person_reviews = if (request) |value| !shouldAutoApproveRequest(value) else true,
        };
        const turn: ?codex_chat_keys.Turn = if (request) |value| chatKeyTurn(value) else null;
        self.planChatKey(thread_id, folder, turn, request, &plan) catch |err| {
            if (turn) |value| settleNoChatKey(value, err);
        };
        return plan;
    }

    /// A service tier, a config or another reviewer makes Codex load an idle
    /// thread anew. That is how a chat notices an edited `AGENTS.md` and most
    /// of `config.toml`, and it ends the chat's background commands and drops
    /// its key. So while something runs a loaded thread is left as it is:
    /// `turn/start` sets the tier, `confirmPersonDecides` the reviewer.
    /// Otherwise it is resumed as always, and gets its key again if that
    /// dropped it.
    fn planChatKey(
        self: *Client,
        thread_id: []const u8,
        folder: ?[]const u8,
        turn: ?codex_chat_keys.Turn,
        request: ?provider_types.SendPromptRequest,
        plan: *ThreadResume,
    ) !void {
        const server = self.chatKeyServer() catch |err| {
            if (err == error.SocketNotLocked) self.planWithHeldKey(thread_id, turn, request, plan);
            return err;
        };
        var held = try codex_chat_keys.held(self.allocator, turn, server, thread_id);
        defer if (held) |*value| value.deinit(self.allocator);
        // Any key the chat still has is another conversation's.
        if (held == null) if (turn) |value| codex_chat_keys.forgetChat(value.registry, value.chat);
        // Only a chat's own turn hands it a first key.
        if (held == null and turn == null) return;

        const loaded = try self.threadIsLoaded(thread_id, chatKeyWait(request));
        const busy = loaded and (turn == null or !(self.reloadEndsNothing(thread_id, chatKeyWait(request)) catch false));
        const tier = plan.service_tier;
        if (busy) plan.leaveLoaded();
        if (loaded and turn == null) return;

        const cwd = (if (request) |value| value.cwd else folder) orelse return error.NoFolder;
        const url = self.verdeUrlTakingKeyAlloc(cwd, if (request == null) held.?.place.url else null, request) catch |err| {
            // Whatever `verde` is now, the key is not for it, and the chat is
            // to use that one.
            if (err == error.OtherVerdeServer or err == error.NoVerdeServer) {
                codex_chat_keys.forgetConversation(thread_id);
                plan.load_anew = held != null and loaded and !busy;
            }
            return err;
        };
        defer self.allocator.free(url);

        const kept = if (held) |value| loaded and std.mem.eql(u8, value.place.url, url) else false;
        if (busy) {
            if (!kept) return error.KeyLostWhileWorkRuns;
            return settleChatKey(turn.?, .given, "kept");
        }
        plan.place = try (codex_chat_keys.Place{ .url = url, .cwd = cwd }).dupe(self.allocator);
        plan.turn = turn;
        plan.server = server;
        plan.must_reload = loaded;
        plan.key = if (!kept or (tier != null and held.?.reloading_tier == tier)) .now else .if_dropped;
        if (turn == null) plan.held_key = held.?.key;
    }

    /// Plans what `codex_project.decide` says: a supervised chat without what
    /// its project brings along and with a temp folder of its own, one with full
    /// access the other way round. Returns whether Codex has the chat loaded,
    /// null without a clear answer.
    fn planProject(self: *Client, access: codex_project.Access, server: u64, thread_id: []const u8, folder: ?[]const u8, project: ?*const codex_project.Settings, plan: *ThreadResume, wait: ReadWait) !?bool {
        // Full access goes on without an answer, so it doesn't wait for long.
        const loaded: ?bool = self.threadIsLoaded(thread_id, if (access == .full) chatKeyWait(wait.request) else wait) catch |err| switch (err) {
            error.CodexTurnInterrupted, error.ConnectionClosed => return err,
            else => null,
        };
        if (access != .full) codex_project.supervise(server);
        if (self.owned_server_generation != null) plan.temp = switch (access) {
            .full => null,
            .supervised => if (self.hasTempFolder(wait.request.?)) chat_temp.ensureAlloc(self.allocator, thread_id) else null,
            .command => if (wait.supervised != null) chat_temp.ensureAlloc(self.allocator, thread_id) else chat_temp.existingAlloc(self.allocator, thread_id),
        };
        const how = codex_project.howLoaded(server, thread_id);
        const has_temp = codex_project.limits(server, thread_id).temp;
        const temp_fits = if (access == .full) !has_temp else has_temp or plan.temp == null;
        // Only a turn carries limits of its own, so a supervised command isn't
        // sent without a clear answer.
        if (wait.supervised == true and loaded == null) return error.CodexProjectUnanswered;
        // A supervised command has a loaded chat changed over too. Where a
        // message would be refused for it, the command goes on.
        const asks = if (wait.supervised == true) .supervised else access;
        var act = try codex_project.decide(asks, loaded, how, project != null, temp_fits, null);
        if (act == .ask_what_runs) act = codex_project.decide(asks, loaded, how, project != null, temp_fits, try self.whatRuns(thread_id, wait)) catch |err|
            if (asks == access) return err else .as_loaded;
        plan.cwd = folder;
        plan.supervised = access != .full;
        if (plan.supervised) plan.left_out = project;
        if (wait.request) |request| plan.workspace_roots = request.workspace_roots;
        switch (act) {
            .ask_what_runs => unreachable,
            .load => plan.loads = true,
            .load_anew => {
                plan.load_anew = true;
                // The key goes along instead of afterwards.
                if (plan.key == .if_dropped) plan.key = .now;
            },
            .as_loaded => {
                plan.moves = loaded != null and !codex_project.usedIn(server, thread_id, folder orelse ".");
                // What is loaded stays as it is, unless the chat's key needs it.
                if (how == .left_out or (access == .command and how == .with) or (plan.supervised and project != null)) plan.leaveLoaded();
                // Settings that came later: Codex doesn't use them either.
                if (access == .supervised and how == .without) if (project) |settings| {
                    try self.sayLeftOut(settings, .null);
                    codex_project.kept(server, thread_id, .left_out);
                };
            },
        }
        return loaded;
    }

    fn whatRuns(self: *Client, thread_id: []const u8, wait: ReadWait) !codex_project.Runs {
        return if (self.reloadEndsNothing(thread_id, wait) catch |err| return switch (err) {
            error.CodexTurnInterrupted, error.ConnectionClosed => err,
            error.CodexRpcFailed => if ((self.codex_minor orelse 0) < codex_project.SAYS_WHAT_RUNS) .cannot_say else .no_answer,
            else => .no_answer,
        }) .nothing else .something;
    }

    /// The system no longer shows who is at the other end of this connection,
    /// so no key is sent on it, but Codex may hold one from before. What runs
    /// is left alone as ever. Where loading the thread drops the key, the chat
    /// forgets it, and gets one again as soon as the connection is recognised.
    fn planWithHeldKey(self: *Client, thread_id: []const u8, turn: ?codex_chat_keys.Turn, request: ?provider_types.SendPromptRequest, plan: *ThreadResume) void {
        if (!codex_chat_keys.isChat(self.owned_server_generation orelse return, thread_id)) return;
        const loaded = self.threadIsLoaded(thread_id, chatKeyWait(request)) catch true;
        if (loaded and (turn == null or !(self.reloadEndsNothing(thread_id, chatKeyWait(request)) catch false))) {
            plan.leaveLoaded();
        } else codex_chat_keys.forgetConversation(thread_id);
    }

    /// Loads a thread as planned. The key never decides whether that works.
    fn resumeThreadAlloc(self: *Client, thread_id: []const u8, plan: *ThreadResume, wait: ReadWait) ![]u8 {
        self.watched_thread = thread_id;
        self.watched_unload = false;
        self.loaded_left_out = null;
        self.loaded_limits = null;
        defer self.watched_thread = null;
        if (plan.key != .now) {
            const payload = try self.resumeThreadOnceAlloc(thread_id, plan, null, wait);
            if (plan.key == .if_dropped) codex_chat_keys.noteResume(plan.server, thread_id, plan.service_tier, self.watched_unload);
            // Codex loaded it anew after all, for the tier say, and without
            // what goes along when it does.
            if (!self.watched_unload or (plan.key == .no and (!plan.supervised or plan.sendsConfig(null)))) {
                if (plan.key == .if_dropped) settleChatKey(plan.turn.?, .given, "kept");
                return payload;
            }
            self.allocator.free(payload);
            if (plan.supervised) plan.load_anew = true;
            // Codex ignores a config from a connection that has the thread
            // open. It says so below if this did not close it.
            if (self.callRpcForResultAllocWait("thread/unsubscribe", .{ .threadId = thread_id }, chatKeyWait(wait.request))) |answer|
                self.allocator.free(answer)
            else |err| if (err == error.CodexTurnInterrupted or err == error.ConnectionClosed) return err;
            // Only what it says from here on counts for the next request.
            self.watched_unload = false;
            if (plan.key == .no) return self.resumeThreadOnceAlloc(thread_id, plan, null, wait);
        }
        const payload = self.resumeWithKeyAlloc(thread_id, plan, wait) catch |err| {
            codex_chat_keys.forgetConversation(thread_id);
            if (plan.turn) |turn| settleNoChatKey(turn, err);
            if (err != error.CodexRpcFailed) return err;
            return self.resumeThreadOnceAlloc(thread_id, plan, null, wait);
        };
        // Codex ignores a config for a thread somebody else has open. Only
        // its own word that it loaded the thread anew counts.
        if (plan.must_reload and !self.watched_unload) {
            codex_chat_keys.forgetConversation(thread_id);
            if (plan.turn) |turn| settleChatKey(turn, .withheld, "not loaded anew");
        } else if (plan.turn) |turn| settleChatKey(turn, .given, if (plan.must_reload) "sent again" else "sent on load");
        return payload;
    }

    fn resumeWithKeyAlloc(self: *Client, thread_id: []const u8, plan: *ThreadResume, wait: ReadWait) ![]u8 {
        const place = plan.place.?;
        var sent: SentKey = .{
            .url = place.url,
            .key = if (plan.turn) |turn| try codex_chat_keys.keyFor(turn, plan.server, thread_id, place) else plan.held_key.?,
            .own_timeout = self.verde_timeout,
        };
        defer std.crypto.secureZero(u8, &sent.key);
        return self.resumeThreadOnceAlloc(thread_id, plan, &sent, wait);
    }

    fn resumeThreadOnceAlloc(self: *Client, thread_id: []const u8, plan: *ThreadResume, sent: ?*const SentKey, wait: ReadWait) ![]u8 {
        return self.callThreadResumeAlloc(thread_id, plan, sent, wait) catch |err| switch (err) {
            // Usually an app-server orphaned by an earlier Verde still owns
            // the thread. Reap it and retry once; otherwise the thread is
            // open in another Codex (a terminal session, say) and the
            // readable error tells the user what to close.
            error.CodexThreadActiveWriter => {
                // So our own Codex doesn't have it loaded.
                plan.loads = true;
                return self.resumeAfterOrphanAlloc(thread_id, plan, sent, wait);
            },
            else => err,
        };
    }

    fn buildThreadStartPayloadAlloc(
        allocator: std.mem.Allocator,
        id: u64,
        request: provider_types.SendPromptRequest,
        key: ?*const SentKey,
        left_out: ?*const codex_project.Settings,
        temp: ?[]const u8,
    ) ![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();

        var stringify: std.json.Stringify = .{
            .writer = &writer.writer,
            .options = .{},
        };

        try stringify.beginObject();
        try stringify.objectField("method");
        try stringify.write("thread/start");
        try stringify.objectField("id");
        try stringify.write(id);
        try stringify.objectField("params");
        try stringify.beginObject();
        if (request.cwd) |working_dir| {
            try stringify.objectField("cwd");
            try stringify.write(working_dir);
        }
        if (request.model) |selected_model| {
            try stringify.objectField("model");
            try stringify.write(selected_model);
        }
        try writeServiceTierOverride(&stringify, request.service_tier);
        if (request.approval_policy) |approval_policy| {
            try stringify.objectField("approvalPolicy");
            try stringify.write(approvalPolicyString(approval_policy));
        }
        // A supervised chat gets its sandbox with every turn
        // (`writeTurnPolicyOverrides`). With a wider one here, Codex would
        // note in the person's own settings that it trusts the folder.
        const supervised = !shouldAutoApproveRequest(request);
        if (request.sandbox_mode) |sandbox_mode| {
            try stringify.objectField("sandbox");
            try stringify.write(if (request.mid_task_reply or supervised) "read-only" else sandboxModeString(sandbox_mode));
        }
        if (supervised) try writePersonReviews(&stringify);
        try stringify.objectField("experimentalRawEvents");
        try stringify.write(false);
        if (request.mid_task_reply) {
            try stringify.objectField("ephemeral");
            try stringify.write(true);
        }
        try stringify.objectField("persistExtendedHistory");
        try stringify.write(!request.mid_task_reply);
        if (key != null or supervised) try writeThreadConfig(&stringify, key, left_out, supervised, request.cwd, request.workspace_roots, temp);
        try stringify.endObject();
        try stringify.endObject();

        return writer.toOwnedSlice();
    }

    fn callThreadStartAlloc(self: *Client, request: provider_types.SendPromptRequest, key: ?*const SentKey, left_out: ?*const codex_project.Settings, temp: ?[]const u8) ![]u8 {
        const id = self.next_request_id;
        self.next_request_id += 1;

        const payload = try buildThreadStartPayloadAlloc(self.allocator, id, request, key, left_out, temp);
        defer {
            std.crypto.secureZero(u8, payload);
            self.allocator.free(payload);
        }
        runtime_log.trace("Codex RPC thread/start id={d} payload_len={d}", .{ id, payload.len });
        try self.writeTextMessage(payload);
        const result = try self.awaitResultPayloadAlloc(id, .{
            .request = request,
            .idle_timeout_ms = RPC_IDLE_TIMEOUT_MS,
        });
        runtime_log.trace("Codex RPC thread/start id={d} result_len={d}", .{ id, result.len });
        return result;
    }

    fn buildThreadResumePayloadAlloc(
        allocator: std.mem.Allocator,
        id: u64,
        thread_id: []const u8,
        plan: *const ThreadResume,
        sent: ?*const SentKey,
    ) ![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();

        var stringify: std.json.Stringify = .{
            .writer = &writer.writer,
            .options = .{},
        };

        try stringify.beginObject();
        try stringify.objectField("method");
        try stringify.write("thread/resume");
        try stringify.objectField("id");
        try stringify.write(id);
        try stringify.objectField("params");
        try stringify.beginObject();
        try stringify.objectField("threadId");
        try stringify.write(thread_id);
        try writeServiceTierOverride(&stringify, plan.service_tier);
        if (plan.person_reviews) try writePersonReviews(&stringify);
        // The folder that was checked; the turn runs there too. A new one makes
        // Codex load the thread anew, which ends what it runs, so it is only
        // named where Codex may load the thread anyway.
        if (!plan.moves or plan.loads or plan.service_tier != null or plan.sendsConfig(sent)) if (plan.cwd) |cwd| {
            try stringify.objectField("cwd");
            try stringify.write(cwd);
        };
        if (plan.supervised and (plan.loads or plan.load_anew)) if (plan.cwd) |cwd| try writeWorkspaceRoots(&stringify, cwd, plan.temp);
        if (plan.sendsConfig(sent)) try writeThreadConfig(&stringify, sent, plan.left_out, plan.supervised, plan.cwd, plan.workspace_roots, plan.temp);
        // Verde already owns the visible transcript, so avoid returning the
        // potentially very large saved history merely to resume the thread.
        try stringify.objectField("excludeTurns");
        try stringify.write(true);
        try stringify.endObject();
        try stringify.endObject();

        return writer.toOwnedSlice();
    }

    fn callThreadResumeAlloc(
        self: *Client,
        thread_id: []const u8,
        plan: *const ThreadResume,
        sent: ?*const SentKey,
        wait: ReadWait,
    ) ![]u8 {
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const id = self.next_request_id;
            self.next_request_id += 1;
            const payload = try buildThreadResumePayloadAlloc(self.allocator, id, thread_id, plan, sent);
            defer {
                std.crypto.secureZero(u8, payload);
                self.allocator.free(payload);
            }
            runtime_log.trace("Codex RPC thread/resume id={d} payload_len={d}", .{ id, payload.len });
            try self.writeTextMessage(payload);
            const maybe_payload = self.awaitResultPayloadAlloc(id, wait);
            if (maybe_payload) |result| {
                if (self.watched_unload) {
                    self.loaded_left_out = plan.leavesOut(sent);
                    self.loaded_limits = plan.limits(sent);
                }
                return result;
            } else |err| switch (err) {
                error.ServerOverloaded => {
                    if (attempt + 1 >= MAX_RPC_RETRIES) return err;
                    sleepMs(@min(@as(u64, 100) * (@as(u64, 1) << @intCast(attempt)), 1500));
                    continue;
                },
                else => return err,
            }
        }
    }

    fn ensureThreadLoaded(self: *Client, thread_id: []const u8, wait: ReadWait) !void {
        if (self.loaded_threads.contains(thread_id)) return;
        try self.bringBackArchived(thread_id, wait);
        return self.loadThread(thread_id, wait);
    }

    /// Codex refuses to load an archived chat, and 0.128.0 to 0.135.0 work on in
    /// it where nobody finds it. One can be archived because the person did that
    /// in Codex. It comes back with its sub-agents.
    fn bringBackArchived(self: *Client, thread_id: []const u8, wait: ReadWait) !void {
        const loaded = self.threadIsLoaded(thread_id, chatKeyWait(wait.request)) catch |err| switch (err) {
            error.CodexTurnInterrupted, error.ConnectionClosed => return err,
            else => false,
        };
        if (loaded) return;
        const was_archived = self.unarchive(thread_id, wait) catch |err| switch (err) {
            // Loading it says what is wrong.
            error.CodexRpcFailed, error.CodexThreadActiveWriter => return,
            else => return err,
        };
        if (!was_archived) return;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const agents = self.archivedAgentsAlloc(arena_state.allocator(), thread_id, wait) catch |err| return self.goOnWithoutAgents(err);
        for (agents) |agent| if (self.unarchive(agent, wait)) |_| {} else |err| try self.goOnWithoutAgents(err);
    }

    /// The chat works without its earlier sub-agents.
    fn goOnWithoutAgents(_: *Client, err: anyerror) !void {
        if (err == error.CodexTurnInterrupted) return error.CodexTurnInterrupted;
        if (err == error.ConnectionClosed) return error.ConnectionClosed;
        runtime_log.diagnostic("archived Codex sub-agents not brought back: {s}", .{@errorName(err)});
    }

    /// False if the thread wasn't archived.
    fn unarchive(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        const payload = self.callRpcForResultAllocWait("thread/unarchive", .{ .threadId = thread_id }, wait) catch |err|
            return if (err == error.CodexNotArchived) false else err;
        self.allocator.free(payload);
        return true;
    }

    /// The chat's archived sub-agents among the newest 100 there are.
    fn archivedAgentsAlloc(self: *Client, arena: std.mem.Allocator, thread_id: []const u8, wait: ReadWait) ![]const []const u8 {
        const payload = try self.callRpcForResultAllocWait("thread/list", .{
            .archived = true,
            .sourceKinds = [_][]const u8{"subAgentThreadSpawn"},
            // Of every model provider.
            .modelProviders = [_][]const u8{},
            .limit = 100,
        }, wait);
        defer self.allocator.free(payload);
        const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{ .allocate = .alloc_always });
        return codex_agents.belowAlloc(arena, try codex_agents.listedAlloc(arena, listed), thread_id);
    }

    fn loadThread(self: *Client, thread_id: []const u8, wait: ReadWait) !void {
        // A command may name another folder than the chat's.
        const own_folder = if (wait.request == null) try self.chatFolderAlloc(thread_id, wait) else null;
        defer if (own_folder) |folder| self.allocator.free(folder);
        const folder = own_folder orelse wait.request.?.cwd orelse self.config.cwd;
        const access: codex_project.Access = if (wait.fullAccess()) .full else if (wait.request != null) .supervised else .command;
        var project = try self.projectSettingsAlloc(folder, access != .full);
        defer if (project) |*settings| settings.deinit();
        const brought: ?*const codex_project.Settings = if (project) |*settings| settings else null;
        const server = self.owned_server_generation orelse 0;

        var plan = self.chatKeyResume(thread_id, folder, wait);
        defer plan.deinit(self.allocator);
        const loaded = try self.planProject(access, server, thread_id, folder, brought, &plan, wait);
        // Codex ignores what it is sent for a chat it has loaded already, and
        // doesn't say so.
        if (self.switching and loaded != false) return error.CodexLoadedMeanwhile;
        const before = try codex_project.expect(server, thread_id, loaded, if (brought == null) .without else if (plan.leavesOut(null)) .left_out else .with, folder orelse ".");
        const payload = try self.resumeThreadAlloc(thread_id, &plan, wait);
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        // Only Codex's own word that it loaded the chat anew counts.
        const now_left_out = self.loaded_left_out orelse if (plan.loads) plan.leavesOut(null) else null;
        if (now_left_out) |left_out| {
            const how = try self.noteLoaded(server, thread_id, parsed.value, brought, left_out);
            codex_project.noteLimits(server, thread_id, self.loaded_limits orelse plan.limits(null));
            if (access != .full and !how.clean()) return if (how == .with) error.CodexProjectUnanswered else error.CodexProjectUnknown;
        } else if (loaded != null) {
            codex_project.kept(server, thread_id, before);
            if (access == .supervised and !before.clean()) return if (before == .with) error.CodexProjectStays else error.CodexProjectUnknown;
        }
        if (!codex_project.mayReload(server)) return self.rememberLoadedThread(thread_id, parsed.value);
        defer codex_project.reloaded();

        // Codex persists a thread's MCP policy snapshot. Refresh after resume
        // so chats created before Verde's managed approval mode inherit it.
        const reload_payload = self.callRpcForResultAllocWait(
            "config/mcpServer/reload",
            @as(?u8, null),
            wait,
        ) catch |err| switch (err) {
            // Older app-server versions do not expose this RPC. Resuming the
            // thread remains useful there, even though its MCP snapshot stays.
            error.CodexRpcFailed => {
                runtime_log.diagnostic("codex MCP config refresh after resume unavailable: {s}", .{@errorName(err)});
                try self.rememberLoadedThread(thread_id, parsed.value);
                return;
            },
            else => return err,
        };
        defer self.allocator.free(reload_payload);

        try self.rememberLoadedThread(thread_id, parsed.value);
    }

    /// Loads a supervised chat's thread so that nothing goes on by itself in it
    /// that nobody could be asked about, or that may do more. True when a goal
    /// was paused for that.
    fn loadSupervised(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        const loads = !self.loaded_threads.contains(thread_id);
        // Codex doesn't find an archived chat's goal.
        if (loads) try self.bringBackArchived(thread_id, wait);
        // Codex takes up an active goal as soon as it loads the thread.
        const paused = try self.pauseGoalToSwitch(thread_id, wait);
        if (loads) {
            try self.loadThread(thread_id, wait);
            if (try self.settleGoal(thread_id)) return paused;
        }
        const now = self.loaded_threads.get(thread_id) orelse return paused;
        if (!now.running) return paused;
        // A prompt would join the running turn, with that turn's access. The
        // goal's turn may also wait for an answer nobody was asked for.
        if (paused) _ = try self.stopLastTurn(thread_id, .any, wait) else if (now.unlimited) return error.CodexStillUnlimited;
        return paused;
    }

    /// Ends what Codex still runs for a chat from its time with full access, and
    /// loads the chat anew as a supervised one. For the first supervised message
    /// or command, which goes out only if all of this worked: a sub-agent, a
    /// shell or a goal keeps the access it began with.
    fn switchOver(self: *Client, use: *codex_full_access.Use, thread_id: []const u8, wait: ReadWait, request: anytype) !void {
        const server = self.owned_server_generation orelse {
            // Not Verde's Codex, so the chat only hears that it may be so.
            codex_full_access.switched(use, false);
            if (try self.loadSupervised(thread_id, wait)) tellGoalPaused(request, GOAL_PAUSED_BY_SWITCH);
            return;
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        var change: Switch = .{ .client = self, .arena = arena_state.allocator(), .use = use, .thread_id = thread_id, .wait = wait, .until_ns = inMs(SWITCH_LIMIT_MS / test_limit_divisor) };
        self.switching = true;
        defer self.switching = false;
        while (true) {
            try change.end();
            if (self.owned_server_generation != server) return error.CodexNotAllEnded;
            if (self.loadThread(thread_id, wait)) |_| {
                if (!self.loaded_threads.get(thread_id).?.unlimited) break;
                self.forgetLoadedThread(thread_id);
            } else |err| if (err != error.CodexLoadedMeanwhile) return err;
            // Somebody else loaded the chat in between.
            if (isOver(change.until_ns)) return error.CodexNotAllEnded;
        }
        if (try self.settleGoal(thread_id)) change.goal_paused = true;
        codex_full_access.switched(use, true);
        if (change.goal_paused) tellGoalPaused(request, GOAL_PAUSED);
        // Then nothing ran any more.
        if (self.spares_full_access) return;
        if (request.on_stream_event) |on_event| if (try codex_full_access.lineAlloc(change.arena, .{ .agents = change.agents.items.len, .commands = change.commands })) |line|
            on_event(request.stream_context, .{ .message = .{ .title = "Supervised chat", .body = line } });
    }

    /// Ends what a chat's earlier conversation still runs with full access, and
    /// adds it to `ended`. `request` is the message that waits for that, null
    /// for a command. False when Verde's Codex isn't the one it ran in any more.
    pub fn endOlderThread(self: *Client, older: codex_full_access.Older, request: ?provider_types.SendPromptRequest, ended: *codex_full_access.Ended) !bool {
        try self.ensureConnected();
        if (self.owned_server_generation != older.server) return false;
        var use: codex_full_access.Use = .{};
        defer use.release();
        if (!(if (request) |message| try self.takeForMessage(&use, older.thread_id, true, message) else try codex_full_access.take(older.server, older.thread_id, &use, .command, false) == .first_supervised)) return true;
        if (self.owned_server_generation != older.server) return false;
        try self.refuseWhereSomethingRuns(older.thread_id, true);
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        var change: Switch = .{ .client = self, .arena = arena_state.allocator(), .use = &use, .thread_id = older.thread_id, .wait = .{ .request = request }, .until_ns = inMs(SWITCH_LIMIT_MS / test_limit_divisor) };
        try change.end();
        codex_full_access.switched(&use, true);
        if (self.spares_full_access) return true;
        ended.agents += change.agents.items.len;
        ended.commands = if (ended.commands != null and change.commands != null) ended.commands.? + change.commands.? else null;
        return true;
    }

    /// For a message or command that mustn't end what the chat's person started.
    fn refuseWhereSomethingRuns(self: *Client, thread_id: []const u8, sent: bool) !void {
        if (!self.spares_full_access) return;
        try self.confirmNothingRuns(thread_id, if (sent) self.owned_server_generation orelse 0 else null);
    }

    /// Refuses while something of the chat still runs that may have full access,
    /// and when Codex doesn't say whether it does. Loads and ends nothing.
    /// `sent_to` is the app-server something was sent to with full access.
    pub fn confirmNothingRuns(self: *Client, thread_id: []const u8, sent_to: ?u64) !void {
        try self.ensureConnected();
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        var look: Switch = .{ .client = self, .arena = arena_state.allocator(), .use = undefined, .thread_id = thread_id, .wait = .{}, .until_ns = inMs(SWITCH_LIMIT_MS / test_limit_divisor) };
        // Codex goes on with one by itself as soon as it loads the chat.
        if (try self.goalIsActive(thread_id, look.reads())) return error.CodexFullAccessRuns;
        if (sent_to == null or sent_to.? != (self.owned_server_generation orelse 0)) return;
        const runs = look.somethingRuns() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            runtime_log.diagnostic("Codex didn't say what a chat still runs: {s}", .{@errorName(err)});
            return error.CodexFullAccessUnclear;
        };
        if (runs) return error.CodexFullAccessRuns;
    }

    /// Codex can end single commands and turns, but not everything a chat
    /// started. It ends all of that when it archives the chat, so Verde has it
    /// do so for a moment.
    const Switch = struct {
        client: *Client,
        arena: std.mem.Allocator,
        use: *codex_full_access.Use,
        thread_id: []const u8,
        /// Only for the person's Stop, which counts while nothing is archived.
        wait: ReadWait,
        until_ns: u64,
        /// The chat's sub-agents that had been archived before and stay so.
        /// Null when Codex doesn't name them.
        archived_before: ?[]const []const u8 = null,
        /// What was still there.
        agents: std.ArrayList([]const u8) = .empty,
        commands: ?usize = 0,
        goal_paused: bool = false,
        rounds: usize = 0,

        const Loaded = struct {
            chat: bool = false,
            agents: []const []const u8 = &.{},
            /// There is one that may be the chat's: Codex can't say yet for whom
            /// it works.
            unclear: bool = false,
        };

        /// Returns once Codex has nothing of the chat loaded any more. The chat
        /// itself isn't archived then, whatever else is wrong.
        fn end(self: *Switch) !void {
            self.endFallible() catch |err| return switch (err) {
                error.CodexTurnInterrupted, error.CodexThreadActiveWriter => err,
                else => if (codex_reviewer.refusalText(err) != null) err else {
                    runtime_log.diagnostic("a Codex chat was not switched to supervised: {s}", .{@errorName(err)});
                    return error.CodexNotAllEnded;
                },
            };
        }

        fn endFallible(self: *Switch) !void {
            while (!codex_full_access.shortsAreOver(self.use)) {
                if (isOver(self.until_ns)) return error.CodexNotAllEnded;
                sleepMs(5);
            }
            if (self.rounds == 0) {
                // Codex doesn't find an archived chat's goal.
                try self.client.bringBackArchived(self.thread_id, self.reads());
                if (try self.client.pauseGoalToSwitch(self.thread_id, self.reads())) self.goal_paused = true;
                self.archived_before = self.client.archivedAgentsAlloc(self.arena, self.thread_id, self.reads()) catch |err| switch (err) {
                    error.CodexRpcFailed, error.InvalidCodexList => null,
                    else => return err,
                };
            }
            while (true) : (self.rounds += 1) {
                const loaded = try self.loadedNow();
                if (self.rounds == 0) try self.countCommands(loaded);
                for (loaded.agents) |agent| if (!codex_agents.contains(self.agents.items, agent)) try self.agents.append(self.arena, agent);
                if (!loaded.chat and loaded.agents.len == 0 and !loaded.unclear) {
                    // Then nothing brought it back for certain yet.
                    return if (self.rounds == 0) self.bringBack(&.{self.thread_id}, false);
                }
                if (isOver(self.until_ns)) return error.CodexNotAllEnded;
                if (readWaitShouldStop(self.wait)) return error.CodexTurnInterrupted;
                if (self.rounds != 0) sleepMs(100);

                var away: std.ArrayList([]const u8) = .empty;
                const ended = self.archive(loaded, &away);
                // Nothing may keep the chat from coming back.
                if (self.bringBack(away.items, if (ended) |_| false else |_| true)) |_| {} else |err| {
                    // While this Codex runs, trying again doesn't help. Whatever
                    // uses the chat next brings it back.
                    ended catch |first| if (first == error.CodexCannotEnd) return first;
                    return err;
                }
                try ended;
            }
        }

        fn reads(self: *const Switch) ReadWait {
            return .{ .until_ns = self.until_ns, .supervised = true };
        }

        fn loadedNow(self: *Switch) !Loaded {
            var out: Loaded = .{};
            const listed = try self.ask("thread/loaded/list", NO_PARAMS);
            var ids: std.ArrayList([]const u8) = .empty;
            for ((try completeList(listed)).items) |id| {
                if (id != .string) return error.InvalidCodexList;
                if (std.mem.eql(u8, id.string, self.thread_id)) out.chat = true else if (!codex_chat_keys.isChat(self.client.owned_server_generation orelse 0, id.string)) try ids.append(self.arena, id.string);
            }
            const loaded = ids.items.len;
            var known: std.ArrayList(codex_agents.Agent) = .empty;
            var next: usize = 0;
            while (next < ids.items.len) : (next += 1) {
                const id = ids.items[next];
                const read = self.ask("thread/read", .{ .threadId = id, .includeTurns = false }) catch |err| switch (err) {
                    // Also one that isn't loaded: what works for it may work for
                    // the chat.
                    error.CodexRpcFailed => {
                        out.unclear = true;
                        continue;
                    },
                    else => return err,
                };
                switch (codex_agents.parentOf(getObjectField(read, "thread") orelse .null)) {
                    .none => {},
                    .unknown => if (next < loaded) {
                        out.unclear = true;
                    },
                    .thread => |parent| {
                        try known.append(self.arena, .{ .id = id, .parent = parent });
                        // One it works for may not be loaded any more.
                        if (!std.mem.eql(u8, parent, self.thread_id) and !codex_agents.contains(ids.items, parent)) try ids.append(self.arena, parent);
                    },
                }
            }
            var agents: std.ArrayList([]const u8) = .empty;
            for (try codex_agents.belowAlloc(self.arena, known.items, self.thread_id)) |agent|
                if (codex_agents.contains(ids.items[0..loaded], agent)) try agents.append(self.arena, agent);
            out.agents = agents.items;
            return out;
        }

        /// Whether the chat or one of its sub-agents works on something or has
        /// a command in the background. A sub-agent that is done doesn't count.
        fn somethingRuns(self: *Switch) !bool {
            const loaded = try self.loadedNow();
            if (loaded.chat and try self.isAtWork(self.thread_id)) return true;
            for (loaded.agents) |agent| if (try self.isAtWork(agent)) return true;
            if (loaded.unclear) return error.InvalidCodexList;
            // Codex says what runs from 0.140 on.
            if (loaded.chat and try self.hasCommands(self.thread_id)) return true;
            for (loaded.agents) |agent| if (try self.hasCommands(agent)) return true;
            return false;
        }

        fn isAtWork(self: *Switch, thread_id: []const u8) !bool {
            const read = try self.ask("thread/read", .{ .threadId = thread_id, .includeTurns = false });
            const status = getObjectField(getObjectField(read, "thread") orelse .null, "status") orelse return error.InvalidCodexList;
            const now = getOptionalObjectString(status, "type") orelse return error.InvalidCodexList;
            if (std.mem.eql(u8, now, "active")) return true;
            for ([_][]const u8{ "idle", "notLoaded", "systemError" }) |rests| if (std.mem.eql(u8, now, rests)) return false;
            return error.InvalidCodexList;
        }

        fn hasCommands(self: *Switch, thread_id: []const u8) !bool {
            const listed = try self.ask("thread/backgroundTerminals/list", .{ .threadId = thread_id });
            return (try completeList(listed)).items.len != 0;
        }

        /// Codex says what runs from 0.140 on.
        fn countCommands(self: *Switch, loaded: Loaded) !void {
            if (loaded.chat) try self.countCommandsOf(self.thread_id);
            for (loaded.agents) |agent| try self.countCommandsOf(agent);
        }

        fn countCommandsOf(self: *Switch, thread_id: []const u8) !void {
            const listed = self.ask("thread/backgroundTerminals/list", .{ .threadId = thread_id }) catch |err| switch (err) {
                error.CodexRpcFailed => {
                    self.commands = null;
                    return;
                },
                else => return err,
            };
            const list = completeList(listed) catch {
                self.commands = null;
                return;
            };
            if (self.commands) |*count| count.* += list.items.len;
        }

        fn ask(self: *Switch, method: []const u8, params: anytype) !std.json.Value {
            const payload = try self.client.callRpcForResultAllocWait(method, params, self.reads());
            defer self.client.allocator.free(payload);
            return std.json.parseFromSliceLeaky(std.json.Value, self.arena, payload, .{ .allocate = .alloc_always });
        }

        /// `away` is what may be archived afterwards.
        fn archive(self: *Switch, loaded: Loaded, away: *std.ArrayList([]const u8)) !void {
            if (loaded.chat) try away.append(self.arena, self.thread_id);
            // From 0.125.0 on they are archived along with the chat.
            try away.appendSlice(self.arena, loaded.agents);
            if (loaded.chat) {
                self.archiveOne(self.thread_id, away) catch |err| {
                    if (err != error.CodexNothingSaved) return err;
                    // Archived already, or nothing was ever saved of it: then
                    // Codex can't end what it runs.
                    if (!try self.client.unarchive(self.thread_id, self.reads())) return error.CodexNotAllEnded;
                };
            }
            // Up to 0.121.0 each has to be archived by itself. One that is just
            // starting can't be yet.
            for ((try self.loadedNow()).agents) |agent| self.archiveOne(agent, away) catch |err| if (err != error.CodexNothingSaved) return err;
        }

        fn archiveOne(self: *Switch, thread_id: []const u8, away: *std.ArrayList([]const u8)) !void {
            const until_ns = inMs(ARCHIVE_LIMIT_MS / test_limit_divisor);
            if (!codex_agents.contains(away.items, thread_id)) try away.append(self.arena, thread_id);
            const payload = self.client.callRpcForResultAllocWait("thread/archive", .{ .threadId = thread_id }, .{ .until_ns = until_ns, .supervised = true, .archives = true }) catch |err| switch (err) {
                // Whether something is left is told by the loaded list alone.
                error.CodexRpcFailed, error.CodexThreadActiveWriter, error.ServerOverloaded => return,
                error.CodexServerUnresponsive => return self.cannotEnd(),
                else => return err,
            };
            self.client.allocator.free(payload);
            // Codex waits that long for what it ends, and then says yes as well.
            if (isOver(until_ns)) return self.cannotEnd();
        }

        /// Codex doesn't list the thread any more, although it still runs.
        fn cannotEnd(self: *Switch) error{CodexCannotEnd} {
            codex_full_access.cannotEnd(self.use);
            return error.CodexCannotEnd;
        }

        /// Heeds no Stop, and has time of its own.
        fn bringBack(self: *Switch, away: []const []const u8, broken_off: bool) !void {
            if (away.len == 0) return;
            const wait: ReadWait = .{ .until_ns = inMs(BRING_BACK_LIMIT_MS / test_limit_divisor), .supervised = true };
            // Part of an answer may be lost on this connection.
            var connected = !broken_off;
            while (true) {
                const back = blk: {
                    if (!connected) self.client.reconnect() catch |err| break :blk err;
                    connected = true;
                    break :blk self.bringBackOnce(away, wait);
                };
                if (back) |_| return else |err| switch (err) {
                    // Codex ended, or can't be reached. The chat comes back before
                    // it is loaded again.
                    error.NotConnected, error.CodexThreadActiveWriter, error.OutOfMemory => return err,
                    error.CodexRpcFailed, error.ServerOverloaded => {},
                    else => connected = false,
                }
                if (isOver(wait.until_ns.?)) return error.CodexNotAllEnded;
                sleepMs(100);
            }
        }

        fn bringBackOnce(self: *Switch, away: []const []const u8, wait: ReadWait) !void {
            // The chat can go on without its sub-agents.
            for (away) |thread_id| if (self.client.unarchive(thread_id, wait)) |_| {} else |err| if (err != error.CodexRpcFailed or std.mem.eql(u8, thread_id, self.thread_id)) return err;
            // Those Codex archived along with it.
            const before = self.archived_before orelse return;
            const now = self.client.archivedAgentsAlloc(self.arena, self.thread_id, wait) catch |err| return switch (err) {
                error.CodexRpcFailed, error.InvalidCodexList => {},
                else => err,
            };
            for (now) |agent| if (!codex_agents.contains(before, agent)) {
                if (self.client.unarchive(agent, wait)) |_| {} else |err| if (err != error.CodexRpcFailed) return err;
            };
        }
    };

    /// A new connection to the Codex that runs, without starting one.
    fn reconnect(self: *Client) !void {
        self.closeStream();
        self.freeLoadedThreads();
        self.loaded_threads.clearRetainingCapacity();
        const launches = self.config.launch_on_connect;
        self.config.launch_on_connect = false;
        defer self.config.launch_on_connect = launches;
        try self.ensureConnected();
    }

    fn forgetLoadedThread(self: *Client, thread_id: []const u8) void {
        if (self.loaded_threads.fetchRemove(thread_id)) |entry| self.allocator.free(entry.key);
    }

    /// 0.128.0 takes up a paused goal when it loads the chat, and begins a turn
    /// that only ends by its id. True when there was such a goal.
    fn settleGoal(self: *Client, thread_id: []const u8) !bool {
        const wait: ReadWait = .{ .until_ns = inMs(SWITCH_LIMIT_MS / test_limit_divisor), .supervised = true };
        if (!try self.pauseActiveGoal(thread_id, wait)) return false;
        // The turn may only just begin.
        var idle: usize = 0;
        while (idle < 5) {
            if (try self.stopLastTurn(thread_id, .any, wait)) idle = 0 else idle += 1;
            if (isOver(wait.until_ns.?)) return error.CodexNotAllEnded;
            sleepMs(100);
        }
        return true;
    }

    /// Stops Codex from going on with a goal by itself. False without an active
    /// one. Doesn't load the thread and doesn't end a running turn.
    pub fn pauseGoal(self: *Client, thread_id: []const u8) !bool {
        // What switches the chat over pauses its goal itself.
        const short = self.beginShort(thread_id) orelse return false;
        defer short.end();
        return self.pauseActiveGoal(thread_id, RPC_WAIT);
    }

    /// Ends the turn the thread runs, if any, unless it is a message's or a
    /// command's.
    pub fn stopRunningTurn(self: *Client, thread_id: []const u8) !void {
        const short = self.beginShort(thread_id) orelse return;
        defer short.end();
        _ = try self.stopLastTurn(thread_id, .goals, RPC_WAIT);
    }

    fn goalIsActive(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        const payload = self.callRpcForResultAllocWait("thread/goal/get", .{ .threadId = thread_id }, wait) catch |err| switch (err) {
            // Codex without goals, or with goals turned off.
            error.CodexRpcFailed => return false,
            else => return err,
        };
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        return codex_reviewer.goalIsActive(parsed.value);
    }

    /// Only what may end the chat's work may pause its goal.
    fn pauseGoalToSwitch(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        if (self.spares_full_access) return if (try self.goalIsActive(thread_id, wait)) error.CodexFullAccessRuns else false;
        return self.pauseActiveGoal(thread_id, wait);
    }

    fn pauseActiveGoal(self: *Client, thread_id: []const u8, wait: ReadWait) !bool {
        if (!try self.goalIsActive(thread_id, wait)) return false;
        const payload = self.callRpcForResultAllocWait("thread/goal/set", .{ .threadId = thread_id, .status = "paused" }, wait) catch |err| return switch (err) {
            error.CodexRpcFailed => error.CodexGoalNotPaused,
            else => err,
        };
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        return if (codex_reviewer.goalIsActive(parsed.value)) error.CodexGoalNotPaused else true;
    }

    /// False if none runs any more.
    fn stopLastTurn(self: *Client, thread_id: []const u8, which: enum { any, goals }, wait: ReadWait) !bool {
        const payload = self.callRpcForResultAllocWait("thread/turns/list", .{ .threadId = thread_id, .limit = 1 }, wait) catch |err| return switch (err) {
            error.CodexRpcFailed => error.CodexStillUnlimited,
            else => err,
        };
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const turns = getObjectField(parsed.value, "data") orelse return error.CodexStillUnlimited;
        if (turns != .array or turns.array.items.len == 0) return error.CodexStillUnlimited;
        const turn = turns.array.items[0];
        // It ended by itself meanwhile.
        if (!std.mem.eql(u8, getOptionalObjectString(turn, "status") orelse "", "inProgress")) return false;
        // Asked after the turn's id, so that one that begins now isn't hit.
        if (which == .goals and codex_full_access.atWork(self.owned_server_generation orelse 0, thread_id)) return true;
        const answered = self.callRpcForResultAllocWait("turn/interrupt", .{ .threadId = thread_id, .turnId = getOptionalObjectString(turn, "id") orelse return error.CodexStillUnlimited }, wait) catch |err| return switch (err) {
            error.CodexRpcFailed => error.CodexStillUnlimited,
            else => err,
        };
        self.allocator.free(answered);
        return true;
    }

    /// Gives a loaded thread the access of its chat, which otherwise only a
    /// message does, and returns what Codex says it has then. Null when it
    /// should be supervised and this Codex can't change it without a message.
    fn changeAccess(self: *Client, thread_id: []const u8, supervised: bool) !?codex_reviewer.Answer {
        const temp = if (supervised) chat_temp.existingAlloc(self.allocator, thread_id) else null;
        defer if (temp) |path| self.allocator.free(path);
        // The limits a message has (`writeTurnPolicyOverrides`).
        const changed = if (supervised) self.callRpcForResultAlloc("thread/settings/update", .{
            .threadId = thread_id,
            .approvalPolicy = "on-request",
            .sandboxPolicy = .{
                .type = "workspaceWrite",
                .writableRoots = if (temp) |path| @as([]const []const u8, &.{path}) else &.{},
                .excludeSlashTmp = true,
                .excludeTmpdirEnvVar = true,
            },
            .approvalsReviewer = "user",
        }) else self.callRpcForResultAlloc("thread/settings/update", .{
            .threadId = thread_id,
            .approvalPolicy = "never",
            .sandboxPolicy = .{ .type = "dangerFullAccess" },
        });
        if (changed) |payload| self.allocator.free(payload) else |err| {
            if (err != error.CodexRpcFailed) return err;
            // The last message may have given it full access already.
            if (supervised) return null;
        }
        const payload = try self.callRpcForResultAlloc("thread/resume", .{ .threadId = thread_id, .excludeTurns = true });
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        const now = codex_reviewer.answer(parsed.value);
        if (self.loaded_threads.getPtr(thread_id)) |known| known.* = now;
        return now;
    }

    /// Lets a supervised turn start only once Codex said that a person answers
    /// its requests. Everything unclear is a refusal (`codex_reviewer`).
    fn confirmPersonDecides(self: *Client, thread_id: []const u8, cwd: ?[]const u8, wait: ReadWait) !void {
        self.askWhoDecides(thread_id, cwd, wait) catch |err| return switch (err) {
            error.CodexRpcFailed, error.MissingRpcResult => error.CodexReviewerNotConfirmed,
            else => err,
        };
    }

    fn askWhoDecides(self: *Client, thread_id: []const u8, cwd: ?[]const u8, wait: ReadWait) !void {
        const answered = self.loaded_threads.getPtr(thread_id) orelse return error.CodexReviewerNotConfirmed;
        switch (self.reviewer) {
            .none => return,
            .silent => return error.CodexReviewerTooOld,
            .answers => {},
        }
        if (!answered.person) {
            {
                const payload = try self.callRpcForResultAllocWait("configRequirements/read", @as(?u8, null), wait);
                defer self.allocator.free(payload);
                const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
                defer parsed.deinit();
                if (codex_reviewer.organizationForces(parsed.value)) return error.CodexReviewerForced;
            }
            // A loaded chat with something running wasn't told on resume
            // (`ThreadResume.leaveLoaded`). This loads nothing anew.
            self.allocator.free(try self.callRpcForResultAllocWait("thread/settings/update", .{ .threadId = thread_id, .approvalsReviewer = "user" }, wait));
            const payload = try self.callRpcForResultAllocWait("thread/resume", .{ .threadId = thread_id, .excludeTurns = true }, wait);
            defer self.allocator.free(payload);
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
            defer parsed.deinit();
            answered.* = codex_reviewer.answer(parsed.value);
            if (!answered.person) return error.CodexReviewerNotConfirmed;
        }
        // Without a folder Codex answers with no project's settings, as this
        // chat was loaded. Only a command also uses a chat loaded with them.
        const clean = codex_project.howLoaded(self.owned_server_generation orelse 0, thread_id).clean();
        const payload = try self.callRpcForResultAllocWait("config/read", .{ .cwd = if (clean) null else cwd, .includeLayers = false }, wait);
        defer self.allocator.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        if (getObjectField(parsed.value, "config") == null) return error.CodexReviewerNotConfirmed;
        if (codex_reviewer.appsDiffer(parsed.value)) return error.CodexReviewerForApps;
    }

    /// Ends what a person no longer watches over. The turn asking may be a
    /// sub-agent's, which the end of its parent's doesn't stop.
    fn stopTakenOverTurn(self: *Client, thread_id: []const u8, turn_id: ?[]const u8, taken: codex_reviewer.TakenOver) void {
        const turns = [_]codex_reviewer.TakenOver{ taken, .{ .thread_id = thread_id, .turn_id = turn_id } };
        for (turns, 0..) |turn, index| {
            const thread = turn.thread_id orelse continue;
            const id = turn.turn_id orelse continue;
            if (index == 0 and turn_id != null and std.mem.eql(u8, id, turn_id.?)) continue;
            const payload = self.callRpcForResultAllocWait("turn/interrupt", .{ .threadId = thread, .turnId = id }, RPC_WAIT) catch |err| {
                runtime_log.diagnostic("failed to stop a Codex turn nobody watches: {s}", .{@errorName(err)});
                continue;
            };
            self.allocator.free(payload);
        }
    }

    /// Another process holds the thread's writer lock. An idle server left
    /// by an earlier Verde is reaped and the resume retried at once. One still
    /// finishing a turn is left alone (its work lands in this thread's
    /// history), and the resume waits for its lock to drop. Anything else is
    /// a real Codex session the user has open, so the conflict is returned.
    fn resumeAfterOrphanAlloc(
        self: *Client,
        thread_id: []const u8,
        plan: *const ThreadResume,
        sent: ?*const SentKey,
        wait: ReadWait,
    ) ![]u8 {
        var announced = false;
        var waited_ms: u64 = 0;
        while (true) {
            const reap = codex_orphans.reapOrphans(self.allocator);
            if (reap.reaped == 0 and reap.busy == 0) return error.CodexThreadActiveWriter;
            if (reap.busy > 0) {
                // A command has nobody who could stop the wait.
                if (waited_ms >= ORPHAN_TURN_WAIT_MS or wait.request == null) return error.CodexThreadActiveWriter;
                if (!announced) {
                    announced = true;
                    lifecycle_log.info("thread/resume waiting for a busy orphaned app-server to release the thread", .{});
                    if (wait.request) |request| if (request.on_stream_event) |on_event| on_event(request.stream_context, .{ .message = .{
                        .title = "Waiting for Codex",
                        .body = WAITS_FOR_LEFTOVER,
                    } });
                }
                var slept: u64 = 0;
                while (slept < ORPHAN_POLL_MS) : (slept += 250) {
                    if (readWaitShouldStop(wait)) return error.CodexTurnInterrupted;
                    sleepMs(250);
                }
                waited_ms += ORPHAN_POLL_MS;
            }
            if (self.callThreadResumeAlloc(thread_id, plan, sent, wait)) |payload| {
                lifecycle_log.info("thread/resume succeeded after an orphaned app-server released the thread", .{});
                // The leftover that just finished is idle now; clear it.
                if (reap.busy > 0) _ = codex_orphans.reapOrphans(self.allocator);
                return payload;
            } else |err| switch (err) {
                error.CodexThreadActiveWriter => continue,
                else => return err,
            }
        }
    }

    /// `result` is what Codex answered when it loaded the thread.
    fn rememberLoadedThread(self: *Client, thread_id: []const u8, result: std.json.Value) !void {
        const owned = try self.allocator.dupe(u8, thread_id);
        errdefer self.allocator.free(owned);

        const gop = try self.loaded_threads.getOrPut(owned);
        if (gop.found_existing) {
            self.allocator.free(owned);
            return;
        }
        gop.value_ptr.* = codex_reviewer.answer(result);
    }

    fn startTurnAndCollectReply(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
        request: provider_types.SendPromptRequest,
    ) ![]u8 {
        const level = conversationLevel(request);
        // What else runs supervised here, such as a title, gets no yes to
        // anything, and its sandbox lets nothing call.
        if (level == .supervised and chatKeyTurn(request) != null) codex_commands.noteSupervised();
        try noteConversation(thread_id, level);
        // A title has no sub-agents. Whether a chat has a key was settled when
        // it was loaded.
        if (level == .supervised and !(if (chatKeyTurn(request)) |turn| turn.outcome.load(.acquire) == .given else !request.mid_task_reply))
            codex_conversations.noteSupervisedWithoutKey();
        const request_id = try self.sendTurnStartRequest(thread_id, request);
        var turn_started = false;
        var told_goal_paused = false;
        var started_turn_id: ?[]u8 = null;
        defer if (started_turn_id) |turn_id| allocator.free(turn_id);
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(allocator);
        // Collab children live inside the turn that spawned them, so their
        // routing table dies with it.
        var collab_agents: CollabAgentTracker = .{ .allocator = self.allocator, .level = level };
        defer collab_agents.deinit();
        var unplaced: UnplacedRequests = .{ .allocator = self.allocator };
        defer unplaced.deinit();

        // True once the accepted turn has produced any message after its
        // turn/start response; before that, total socket silence can only mean
        // a dead connection or a turn wedged behind stale app-server state.
        var saw_turn_activity = false;
        var saw_mcp_tool_call = false;
        var stop_grace: StopGrace = .{};
        var running_commands: codex_stop.RunningCommands = .{ .allocator = self.allocator };
        defer running_commands.deinit();
        // After a reply, `sendPrompt` lists them.
        errdefer self.listCommandsAfterStop(thread_id, request);
        // On every exit: a stopped turn can end as interrupted, idle or failed.
        defer self.endAwaitedCommands(thread_id, started_turn_id, &running_commands, request);
        var last_delta_item_id: ?[]u8 = null;
        defer if (last_delta_item_id) |id| allocator.free(id);
        var had_non_text_item_since_delta = false;
        var turn_usage_tracker: CodexTurnUsageTracker = .{};

        while (true) {
            const wait: ReadWait = .{
                .request = request,
                .idle_timeout_ms = if (saw_turn_activity) null else TURN_ACCEPT_IDLE_TIMEOUT_MS,
                .stop_grace = &stop_grace,
            };
            const message = self.readTextMessageAllocInterruptible(self.allocator, wait) catch |err| {
                if (err == error.CodexTurnInterrupted or err == error.CodexServerUnresponsive) {
                    // The app-server keeps running a turn after its client
                    // disconnects. Do not await this response: cancelling the
                    // in-flight read may have discarded bytes from that stream.
                    _ = self.sendRequest("turn/interrupt", .{
                        .threadId = thread_id,
                    }) catch |interrupt_err| {
                        runtime_log.diagnostic("failed to interrupt stopped Codex turn: {s}", .{@errorName(interrupt_err)});
                    };
                }
                return err;
            };
            defer self.allocator.free(message);
            // Only messages read after the turn/start response processed in a
            // prior iteration count as turn activity.
            if (turn_started) saw_turn_activity = true;
            if (std.mem.indexOf(u8, message, "codex-code-mode-host") != null) {
                markOwnedServerNeedsRecycle();
            }

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            if (request.on_input_tokens) |on_input_tokens| {
                if (extractNotificationInputTokens(root)) |tokens| {
                    on_input_tokens(request.stream_context, tokens);
                }
            }
            if (!shouldAutoApproveRequest(request)) {
                if (codex_reviewer.takenOver(root, thread_id)) |taken| {
                    self.stopTakenOverTurn(thread_id, started_turn_id, taken);
                    return error.CodexReviewerTookOver;
                }
                // The agent may set itself a goal. Once this turn is over nobody
                // could answer what Codex asks on the way to it.
                if (codex_reviewer.goalStarted(root)) |goal_thread| {
                    _ = try self.sendRequest("thread/goal/set", .{ .threadId = goal_thread, .status = "paused" });
                    if (!told_goal_paused) tellGoalPaused(request, GOAL_PAUSED);
                    told_goal_paused = true;
                }
                try self.file_changes.note(self.allocator, root);
            }
            if (try self.placeServerRequest(&unplaced, root, message, thread_id, request)) continue;
            if (try self.maybeHandleServerRequest(root, request)) {
                continue;
            }
            if (try self.maybeHandleMatchingResponse(root, request_id, request)) {
                turn_started = true;
                if (started_turn_id == null) {
                    if (extractTurnIdFromStartResponse(root)) |turn_id| {
                        started_turn_id = try allocator.dupe(u8, turn_id);
                        if (request.on_turn_id) |on_turn_id| {
                            on_turn_id(request.stream_context, turn_id);
                        }
                    }
                }
                continue;
            }

            if (!turn_started) continue;

            if (started_turn_id == null) {
                if (extractTurnIdFromStartedNotification(root, thread_id)) |turn_id| {
                    started_turn_id = try allocator.dupe(u8, turn_id);
                    if (request.on_turn_id) |on_turn_id| {
                        on_turn_id(request.stream_context, turn_id);
                    }
                }
            }

            turn_usage_tracker.observe(root, thread_id, started_turn_id, request);

            try running_commands.observe(root, thread_id, platform_runtime.unixTimestampMs());

            if (try emitCollabChildNotification(self.allocator, &collab_agents, root, request)) continue;
            if (try self.handleCollabChildItemsResponse(&collab_agents, root, request)) continue;

            saw_mcp_tool_call = saw_mcp_tool_call or isMcpToolCallNotification(root);
            if (isNonAgentMessageItemEvent(root)) {
                had_non_text_item_since_delta = true;
            }

            try emitNotificationEvent(self, root, thread_id, started_turn_id, &collab_agents, request);

            if (isAgentMessageDeltaNotification(root)) {
                if (extractNotificationDelta(root)) |delta| {
                    const item_id = extractAgentMessageDeltaItemId(root);
                    if (try maybeInsertAgentMessageSeparator(
                        allocator,
                        &reply,
                        &last_delta_item_id,
                        item_id,
                        had_non_text_item_since_delta,
                    )) |sep| {
                        if (request.on_stream_delta) |on_stream_delta| {
                            on_stream_delta(request.stream_context, sep);
                        }
                    }
                    try reply.appendSlice(allocator, delta);
                    if (request.on_stream_delta) |on_stream_delta| {
                        on_stream_delta(request.stream_context, delta);
                    }
                    had_non_text_item_since_delta = false;
                }
                continue;
            }

            if (detectTurnTerminalState(root, thread_id, started_turn_id)) |terminal_state| {
                switch (terminal_state) {
                    .completed => break,
                    .failed => {
                        emitTurnFailure(root, request);
                        return error.CodexTurnFailed;
                    },
                    .interrupted => return error.CodexTurnInterrupted,
                }
            }
        }

        // Fast MCP completion notifications may carry the terminal status
        // before app-server attaches the persisted result. Hydrate only this
        // turn's items before the UI commits its pending tool cards.
        if (saw_mcp_tool_call) {
            self.emitHydratedMcpToolOutputs(thread_id, started_turn_id, request) catch |err| {
                runtime_log.diagnostic("failed to hydrate Codex MCP outputs: {s}", .{@errorName(err)});
            };
        }

        self.emitCollabChildFinalItems(&collab_agents, request) catch |err| {
            runtime_log.diagnostic("failed to read Codex collab child items: {s}", .{@errorName(err)});
        };

        return reply.toOwnedSlice(allocator);
    }

    /// Ends the commands Codex was waiting for when the user pressed Stop.
    /// Codex keeps every command alive when a turn is interrupted.
    fn endAwaitedCommands(
        self: *Client,
        thread_id: []const u8,
        turn_id: ?[]const u8,
        commands: *const codex_stop.RunningCommands,
        request: provider_types.SendPromptRequest,
    ) void {
        if (!userStopped(request) or commands.items.items.len == 0) return;
        self.tryEndAwaitedCommands(thread_id, turn_id orelse return, commands) catch |err| {
            runtime_log.diagnostic("failed to end stopped Codex commands: {s}", .{@errorName(err)});
        };
    }

    fn tryEndAwaitedCommands(
        self: *Client,
        thread_id: []const u8,
        turn_id: []const u8,
        commands: *const codex_stop.RunningCommands,
    ) !void {
        var client = try self.connectAfterStop();
        defer client.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const payload = try client.callRpcForResultAlloc("thread/read", .{ .threadId = thread_id, .includeTurns = false });
        defer self.allocator.free(payload);
        const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{});
        const thread = getObjectField(result, "thread") orelse return;
        const path = getOptionalObjectString(thread, "path") orelse return;
        const calls = try codex_stop.readCutOffCalls(arena, path, turn_id);
        for (commands.items.items) |command| {
            if (!commands.wasAwaited(command, calls)) continue;
            client.terminateBackgroundTerminal(thread_id, command.process_id) catch |err| {
                runtime_log.diagnostic("failed to end a stopped Codex command: {s}", .{@errorName(err)});
            };
        }
    }

    /// Shows the commands that keep running after a Stop, as after any reply.
    fn listCommandsAfterStop(self: *Client, thread_id: []const u8, request: provider_types.SendPromptRequest) void {
        if (!userStopped(request)) return;
        var client = self.connectAfterStop() catch return;
        defer client.deinit();
        client.emitBackgroundTerminals(thread_id, request) catch |err| {
            runtime_log.diagnostic("codex background terminal list unavailable: {s}", .{@errorName(err)});
        };
    }

    /// Not the turn's own connection: a cancelled read may have cost it part of
    /// a message, and Codex drops requests of a closed one.
    fn connectAfterStop(self: *Client) !Client {
        var config = self.config;
        config.launch_on_connect = false;
        var client = try Client.init(self.allocator, config);
        errdefer client.deinit();
        try client.ensureConnected();
        return client;
    }

    fn emitHydratedMcpToolOutputs(
        self: *Client,
        thread_id: []const u8,
        turn_id: ?[]const u8,
        request: provider_types.SendPromptRequest,
    ) !void {
        const on_stream_event = request.on_stream_event orelse return;
        const payload = try self.callRpcForResultAlloc("thread/read", .{
            .threadId = thread_id,
            .includeTurns = true,
        });
        defer self.allocator.free(payload);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
        defer parsed.deinit();
        _ = try emitHydratedMcpToolOutputsFromThreadValue(
            self.allocator,
            parsed.value,
            turn_id,
            request.stream_context,
            on_stream_event,
        );
    }

    /// Asks for a collab child's items without waiting: a blocking RPC here
    /// would consume the turn's own notifications, so the response is matched
    /// back in the turn loop.
    fn requestCollabChildItems(
        self: *Client,
        collab_agents: *CollabAgentTracker,
        thread_id: []const u8,
    ) void {
        const child = collab_agents.lookup(thread_id) orelse return;
        if (child.pending_read_id != null) return;
        const id = self.sendRequest("thread/read", .{
            .threadId = thread_id,
            .includeTurns = true,
        }) catch |err| {
            runtime_log.diagnostic("failed to request Codex collab child items: {s}", .{@errorName(err)});
            return;
        };
        child.pending_read_id = id;
    }

    /// Every collab item names the child threads it touched; refresh them so
    /// the card keeps up with a child this connection cannot subscribe to.
    fn requestCollabChildItemsForItem(
        self: *Client,
        collab_agents: *CollabAgentTracker,
        root: std.json.Value,
    ) void {
        const params = getObjectField(root, "params") orelse return;
        const item = getObjectField(params, "item") orelse return;
        if (getOptionalObjectString(item, "agentThreadId")) |thread_id| {
            self.requestCollabChildItems(collab_agents, thread_id);
        }
        const field = getObjectField(item, "receiverThreadIds") orelse return;
        if (field != .array) return;
        for (field.array.items) |entry| {
            const thread_id = stringValue(entry) orelse continue;
            self.requestCollabChildItems(collab_agents, thread_id);
        }
    }

    fn handleCollabChildItemsResponse(
        self: *Client,
        collab_agents: *CollabAgentTracker,
        root: std.json.Value,
        request: provider_types.SendPromptRequest,
    ) !bool {
        const response_id = parseMessageId(root) orelse return false;
        const thread_id = collab_agents.threadForPendingRead(response_id) orelse return false;
        if (collab_agents.lookup(thread_id)) |child| child.pending_read_id = null;
        const on_stream_event = request.on_stream_event orelse return true;
        // An error payload (a paginated thread rejects `includeTurns`) simply
        // leaves the card on whatever the live notifications carried.
        const result = getObjectField(root, "result") orelse return true;
        try emitCollabChildThreadItems(
            self.allocator,
            collab_agents,
            thread_id,
            result,
            request.stream_context,
            on_stream_event,
        );
        return true;
    }

    /// Final catch-up once the parent turn is done: reads each child thread so
    /// the card ends with the child's full activity and closing report.
    fn emitCollabChildFinalItems(
        self: *Client,
        collab_agents: *CollabAgentTracker,
        request: provider_types.SendPromptRequest,
    ) !void {
        const on_stream_event = request.on_stream_event orelse return;
        if (collab_agents.children.count() == 0) return;

        // Reads register grandchild threads, so iterate over a stable copy.
        var thread_ids: std.ArrayList([]const u8) = .empty;
        defer thread_ids.deinit(self.allocator);
        var entries = collab_agents.children.keyIterator();
        while (entries.next()) |key| try thread_ids.append(self.allocator, key.*);

        for (thread_ids.items) |thread_id| {
            const payload = self.callRpcForResultAlloc("thread/read", .{
                .threadId = thread_id,
                .includeTurns = true,
            }) catch |err| {
                runtime_log.diagnostic("failed to read Codex collab child thread: {s}", .{@errorName(err)});
                continue;
            };
            defer self.allocator.free(payload);

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{});
            defer parsed.deinit();
            try emitCollabChildThreadItems(
                self.allocator,
                collab_agents,
                thread_id,
                parsed.value,
                request.stream_context,
                on_stream_event,
            );

            const child = collab_agents.lookup(thread_id) orelse continue;
            const report = child.last_text orelse continue;
            on_stream_event(request.stream_context, .{ .tool_call = .{
                .call_id = child.parent_call_id,
                .title = "",
                .kind = .subagent,
                .status = null,
                .output = report,
            } });
        }
    }

    fn buildTurnStartPayloadAlloc(
        allocator: std.mem.Allocator,
        id: u64,
        thread_id: []const u8,
        request: provider_types.SendPromptRequest,
        temp: ?[]const u8,
    ) ![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();

        var stringify: std.json.Stringify = .{
            .writer = &writer.writer,
            .options = .{},
        };

        try stringify.beginObject();
        try stringify.objectField("method");
        try stringify.write("turn/start");
        try stringify.objectField("id");
        try stringify.write(id);
        try stringify.objectField("params");
        try stringify.beginObject();
        try stringify.objectField("threadId");
        try stringify.write(thread_id);
        if (request.cwd) |working_dir| {
            try stringify.objectField("cwd");
            try stringify.write(working_dir);
        }
        if (request.model) |selected_model| {
            try stringify.objectField("model");
            try stringify.write(selected_model);
        }
        try writeServiceTierOverride(&stringify, request.service_tier);
        if (request.reasoning_effort) |effort| {
            try stringify.objectField("effort");
            try stringify.write(effort);
        }
        try writeTurnPolicyOverrides(&stringify, request, temp);
        try stringify.objectField("input");
        try stringify.beginArray();
        try writeTurnStartInputItems(&stringify, request);
        try stringify.endArray();
        try stringify.endObject();
        try stringify.endObject();

        return writer.toOwnedSlice();
    }

    fn sendTurnStartRequest(
        self: *Client,
        thread_id: []const u8,
        request: provider_types.SendPromptRequest,
    ) !u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;

        const temp = if (self.hasTempFolder(request)) chat_temp.ensureAlloc(self.allocator, thread_id) else null;
        defer if (temp) |path| self.allocator.free(path);
        const payload = try buildTurnStartPayloadAlloc(self.allocator, id, thread_id, request, temp);
        defer self.allocator.free(payload);
        runtime_log.trace("Codex RPC turn/start id={d} thread_id_len={d} payload_len={d}", .{ id, thread_id.len, payload.len });
        try self.writeTextMessage(payload);
        return id;
    }

    fn freeLoadedThreads(self: *Client) void {
        var it = self.loaded_threads.keyIterator();
        while (it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
    }

    fn sendNotification(self: *Client, method: []const u8, params: anytype) !void {
        const message = .{
            .method = method,
            .params = params,
        };
        const payload = try stringifyAlloc(self.allocator, message);
        defer self.allocator.free(payload);
        try self.writeTextMessage(payload);
    }

    fn sendRequest(self: *Client, method: []const u8, params: anytype) !u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;

        const message = .{
            .method = method,
            .id = id,
            .params = params,
        };

        const payload = try stringifyAlloc(self.allocator, message);
        defer self.allocator.free(payload);
        try self.writeTextMessage(payload);
        return id;
    }

    fn callTurnSteerForResultAlloc(self: *Client, request: provider_types.SteerThreadRequest) ![]u8 {
        var attempt: usize = 0;
        var retried_turn_mismatch = false;
        var retry_turn_id: ?[]u8 = null;
        defer if (retry_turn_id) |turn_id| self.allocator.free(turn_id);
        while (true) : (attempt += 1) {
            var current_request = request;
            if (retry_turn_id) |turn_id| current_request.turn_id = turn_id;
            const id = try self.sendTurnSteerRequest(current_request);
            const maybe_payload = self.awaitTurnSteerResultPayloadAlloc(id, &retry_turn_id);
            if (maybe_payload) |payload| {
                return payload;
            } else |err| switch (err) {
                error.CodexExpectedTurnMismatch => {
                    if (retried_turn_mismatch or retry_turn_id == null) return error.CodexRpcFailed;
                    retried_turn_mismatch = true;
                    continue;
                },
                error.ServerOverloaded => {
                    if (attempt + 1 >= MAX_RPC_RETRIES) return err;
                    sleepMs(@min(@as(u64, 100) * (@as(u64, 1) << @intCast(attempt)), 1500));
                    continue;
                },
                else => return err,
            }
        }
    }

    fn sendTurnSteerRequest(self: *Client, request: provider_types.SteerThreadRequest) !u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;
        const payload = try turnSteerRequestPayloadAlloc(self.allocator, id, request);
        defer self.allocator.free(payload);
        try self.writeTextMessage(payload);
        return id;
    }

    fn callRpcForResultAlloc(self: *Client, method: []const u8, params: anytype) ![]u8 {
        return self.callRpcForResultAllocWait(method, params, RPC_WAIT);
    }

    fn callRpcForResultAllocWait(self: *Client, method: []const u8, params: anytype, wait: ReadWait) ![]u8 {
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const id = try self.sendRequest(method, params);
            const maybe_payload = self.awaitResultPayloadAlloc(id, wait);
            if (maybe_payload) |payload| {
                return payload;
            } else |err| switch (err) {
                error.ServerOverloaded => {
                    if (attempt + 1 >= MAX_RPC_RETRIES) return err;
                    sleepMs(@min(@as(u64, 100) * (@as(u64, 1) << @intCast(attempt)), 1500));
                    continue;
                },
                else => return err,
            }
        }
    }

    fn callThreadCompactAndWait(self: *Client, thread_id: []const u8, use: *const codex_full_access.Use) !void {
        const id = try self.sendRequest("thread/compact/start", .{ .threadId = thread_id });
        var response_received = false;
        var compaction_completed = false;
        var turn: LastTurn = .{ .allocator = self.allocator };
        defer turn.deinit();

        while (true) {
            const message = try self.readForCommandAlloc(thread_id, &turn, use);
            defer self.allocator.free(message);
            runtime_log.trace("Codex RPC compact await id={d} message_len={d}", .{ id, message.len });

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            try turn.note(root, thread_id);
            if (isContextCompactionCompleted(root, thread_id) or isThreadCompactionIdle(root, thread_id)) {
                compaction_completed = true;
            }

            if (parseMessageId(root)) |response_id| {
                if (response_id != id) continue;

                if (getObjectField(root, "error")) |rpc_error| {
                    provider_diagnostics.logError(
                        .codex_compact_rpc,
                        getOptionalObjectInteger(rpc_error, "code"),
                        message,
                    );
                    if (getOptionalObjectInteger(rpc_error, "code")) |code| {
                        if (code == OVERLOAD_ERROR_CODE) return error.ServerOverloaded;
                    }
                    return error.CodexRpcFailed;
                }

                _ = getObjectField(root, "result") orelse return error.MissingRpcResult;
                response_received = true;
            }

            if (response_received and compaction_completed) return;
        }
    }

    fn callReviewStartAndWait(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
        request: provider_types.RunSlashCommandRequest,
        use: *const codex_full_access.Use,
    ) !struct { text: []u8, refused: bool } {
        try noteConversation(thread_id, if (request.supervised) .supervised else .full_access);
        if (request.supervised) codex_conversations.noteSupervisedWithoutKey();
        if (request.supervised) codex_commands.noteSupervised();
        const id = try self.sendReviewStartRequest(thread_id, request.args);
        // Codex waits for an answer to what it asks, which older versions do
        // here. A command can't show a card.
        var refused = false;
        const answers: provider_types.SendPromptRequest = .{
            .prompt = "",
            .approval_policy = if (request.supervised) .on_request else .never,
            .stream_context = &refused,
            .on_approval_request = if (request.supervised) refuseInCommand else approveAll,
        };
        var unplaced: UnplacedRequests = .{ .allocator = self.allocator, .asks_a_person = false };
        defer unplaced.deinit();
        var response_received = false;
        var review_text: std.ArrayList(u8) = .empty;
        defer review_text.deinit(allocator);
        var turn: LastTurn = .{ .allocator = self.allocator };
        defer turn.deinit();

        while (true) {
            const message = try self.readForCommandAlloc(thread_id, &turn, use);
            defer self.allocator.free(message);
            runtime_log.trace("Codex RPC review await id={d} message_len={d}", .{ id, message.len });

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            try turn.note(root, thread_id);
            if (try self.placeServerRequest(&unplaced, root, message, thread_id, answers)) continue;
            if (try self.maybeHandleServerRequest(root, answers)) continue;
            if (extractReviewCompletedText(root, thread_id)) |text| {
                review_text.clearRetainingCapacity();
                try review_text.appendSlice(allocator, text);
            } else if (try appendNotificationDelta(root, allocator, &review_text)) {
                // Keep assistant deltas as a fallback for protocol versions that
                // complete review without an `exitedReviewMode` payload.
            }

            if (parseMessageId(root)) |response_id| {
                if (response_id != id) continue;
                if (getObjectField(root, "error")) |rpc_error| {
                    provider_diagnostics.logError(
                        .codex_review_rpc,
                        getOptionalObjectInteger(rpc_error, "code"),
                        message,
                    );
                    if (getOptionalObjectInteger(rpc_error, "code")) |code| {
                        if (code == OVERLOAD_ERROR_CODE) return error.ServerOverloaded;
                    }
                    return error.CodexRpcFailed;
                }
                _ = getObjectField(root, "result") orelse return error.MissingRpcResult;
                response_received = true;
            }

            if (response_received and isThreadCompactionIdle(root, thread_id)) {
                return .{ .text = try review_text.toOwnedSlice(allocator), .refused = refused };
            }
        }
    }

    fn callShellCommandAndWait(
        self: *Client,
        allocator: std.mem.Allocator,
        thread_id: []const u8,
        command: []const u8,
        use: *codex_full_access.Use,
    ) ![]u8 {
        const id = try self.sendRequest("thread/shellCommand", .{
            .threadId = thread_id,
            .command = command,
        });
        var response_received = false;
        var command_completed = false;
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        var turn: LastTurn = .{ .allocator = self.allocator };
        defer turn.deinit();

        while (true) {
            const message = try self.readForCommandAlloc(thread_id, &turn, use);
            defer self.allocator.free(message);
            runtime_log.trace("Codex RPC shell await id={d} message_len={d}", .{ id, message.len });

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            try turn.note(root, thread_id);
            if (extractShellOutputDelta(root)) |delta| try output.appendSlice(allocator, delta);
            if (isShellCommandCompleted(root, thread_id)) command_completed = true;

            if (parseMessageId(root)) |response_id| {
                if (response_id != id) continue;
                if (getObjectField(root, "error")) |rpc_error| {
                    provider_diagnostics.logError(
                        .codex_shell_rpc,
                        getOptionalObjectInteger(rpc_error, "code"),
                        message,
                    );
                    if (getOptionalObjectInteger(rpc_error, "code")) |code| {
                        if (code == OVERLOAD_ERROR_CODE) return error.ServerOverloaded;
                    }
                    return error.CodexRpcFailed;
                }
                _ = getObjectField(root, "result") orelse return error.MissingRpcResult;
                response_received = true;
                // It may run for as long as it likes, like a background command.
                use.release();
            }

            if (response_received and command_completed) return output.toOwnedSlice(allocator);
        }
    }

    /// What Codex says while a command waits for it. If the person stops the
    /// message that waits for the command, this ends the command's turn.
    fn readForCommandAlloc(self: *Client, thread_id: []const u8, turn: *const LastTurn, use: *const codex_full_access.Use) ![]u8 {
        return self.readTextMessageAllocInterruptible(self.allocator, .{ .use = use }) catch |err| {
            if (err == error.CodexTurnInterrupted) if (turn.id) |id| self.interruptAfterStop(thread_id, id) catch |interrupt_err|
                runtime_log.diagnostic("failed to end a Codex command: {s}", .{@errorName(interrupt_err)});
            return err;
        };
    }

    fn interruptAfterStop(self: *Client, thread_id: []const u8, turn_id: []const u8) !void {
        var client = try self.connectAfterStop();
        defer client.deinit();
        self.allocator.free(try client.callRpcForResultAlloc("turn/interrupt", .{ .threadId = thread_id, .turnId = turn_id }));
    }

    fn sendReviewStartRequest(self: *Client, thread_id: []const u8, args: []const u8) !u64 {
        const id = self.next_request_id;
        self.next_request_id += 1;

        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();

        var stringify: std.json.Stringify = .{
            .writer = &writer.writer,
            .options = .{},
        };

        try stringify.beginObject();
        try stringify.objectField("method");
        try stringify.write("review/start");
        try stringify.objectField("id");
        try stringify.write(id);
        try stringify.objectField("params");
        try stringify.beginObject();
        try stringify.objectField("threadId");
        try stringify.write(thread_id);
        try stringify.objectField("delivery");
        try stringify.write("inline");
        try stringify.objectField("target");
        try writeReviewTarget(&stringify, args);
        try stringify.endObject();
        try stringify.endObject();

        const payload = try writer.toOwnedSlice();
        defer self.allocator.free(payload);
        runtime_log.trace("Codex RPC review/start id={d} thread_id_len={d} payload_len={d}", .{ id, thread_id.len, payload.len });
        try self.writeTextMessage(payload);
        return id;
    }

    fn awaitResultPayloadAlloc(self: *Client, id: u64, wait: ReadWait) ![]u8 {
        while (true) {
            const message = try self.readTextMessageAllocInterruptible(self.allocator, wait);
            defer self.allocator.free(message);
            runtime_log.trace("Codex RPC await id={d} message_len={d}", .{ id, message.len });

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            const response_id = parseMessageId(root) orelse {
                if (self.watched_thread) |thread_id| {
                    if (saysThreadUnloaded(root, thread_id)) self.watched_unload = true;
                }
                continue;
            };

            if (response_id != id) continue;

            if (getObjectField(root, "error")) |rpc_error| {
                if (saysNotArchived(getOptionalObjectString(rpc_error, "message"))) return error.CodexNotArchived;
                if (wait.archives and std.mem.indexOf(u8, getOptionalObjectString(rpc_error, "message") orelse "", "no rollout found") != null) return error.CodexNothingSaved;
                // Codex may quote the config it was sent.
                secret_text.hide(message);
                provider_diagnostics.logError(
                    .codex_rpc,
                    getOptionalObjectInteger(rpc_error, "code"),
                    message,
                );
                if (getOptionalObjectInteger(rpc_error, "code")) |code| {
                    if (code == OVERLOAD_ERROR_CODE) return error.ServerOverloaded;
                }
                if (isActiveWriterConflict(getOptionalObjectString(rpc_error, "message"))) return error.CodexThreadActiveWriter;
                return requestRefusal(rpc_error, wait.request);
            }

            const result = getObjectField(root, "result") orelse return error.MissingRpcResult;
            const payload = try stringifyAlloc(self.allocator, result);
            runtime_log.trace("Codex RPC response id={d} message_len={d} result_len={d}", .{ id, message.len, payload.len });
            return payload;
        }
    }

    fn awaitTurnSteerResultPayloadAlloc(self: *Client, id: u64, retry_turn_id: *?[]u8) ![]u8 {
        while (true) {
            const message = try self.readTextMessageAllocInterruptible(self.allocator, RPC_WAIT);
            defer self.allocator.free(message);

            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, message, .{});
            defer parsed.deinit();

            const root = parsed.value;
            const response_id = parseMessageId(root) orelse {
                continue;
            };

            if (response_id != id) continue;

            if (getObjectField(root, "error")) |rpc_error| {
                if (std.mem.indexOf(u8, message, "activeTurnNotSteerable") != null or
                    std.mem.indexOf(u8, message, "active_turn_not_steerable") != null or
                    std.mem.indexOf(u8, message, "active turn not steerable") != null)
                {
                    return error.CodexActiveTurnNotSteerable;
                }
                if (getOptionalObjectString(rpc_error, "message")) |error_message| {
                    if (extractActualTurnIdFromSteerMismatch(error_message)) |actual_turn_id| {
                        if (retry_turn_id.*) |old_turn_id| self.allocator.free(old_turn_id);
                        retry_turn_id.* = try self.allocator.dupe(u8, actual_turn_id);
                        return error.CodexExpectedTurnMismatch;
                    }
                }
                if (std.mem.indexOf(u8, message, "code") != null) {
                    if (getObjectField(getObjectField(root, "error").?, "code")) |code_value| {
                        if (code_value == .integer and code_value.integer == OVERLOAD_ERROR_CODE) {
                            return error.ServerOverloaded;
                        }
                    }
                }
                return error.CodexRpcFailed;
            }

            const result = getObjectField(root, "result") orelse return error.MissingRpcResult;
            return try stringifyAlloc(self.allocator, result);
        }
    }

    fn maybeHandleMatchingResponse(self: *Client, root: std.json.Value, id: u64, request: provider_types.SendPromptRequest) !bool {
        const response_id = parseMessageId(root) orelse return false;
        if (response_id != id) return false;

        if (getObjectField(root, "error")) |rpc_error| {
            self.turn_refused = true;
            if (getOptionalObjectInteger(rpc_error, "code")) |code| {
                if (code == OVERLOAD_ERROR_CODE) {
                    return error.ServerOverloaded;
                }
            }
            return requestRefusal(rpc_error, request);
        }

        return true;
    }

    /// A turn answers only for its own conversation and the sub-agents below it.
    /// For any other thread it asks Codex for the parents first, without
    /// waiting: the turn's own messages arrive on the same connection. True
    /// when `root` is dealt with here.
    fn placeServerRequest(
        self: *Client,
        unplaced: *UnplacedRequests,
        root: std.json.Value,
        message: []const u8,
        thread_id: []const u8,
        request: provider_types.SendPromptRequest,
    ) !bool {
        if (getOptionalObjectString(root, "method")) |method| {
            if (parseServerRequestId(root) == null) return false;
            const params = getObjectField(root, "params") orelse .null;
            const about = getOptionalObjectString(params, "threadId") orelse
                return !unplaced.mayAnswer(serverRequestKind(method), request);
            if (std.mem.eql(u8, about, thread_id)) return false;
            const owned = try self.allocator.dupe(u8, message);
            errdefer self.allocator.free(owned);
            try unplaced.items.append(self.allocator, .{ .message = owned, .read_id = try self.requestThreadParent(about) });
            return true;
        }

        const index = unplaced.indexOf(parseMessageId(root) orelse return false) orelse return false;
        const parent = threadParent(root);
        if (parent == .thread and !std.mem.eql(u8, parent.thread, thread_id)) {
            unplaced.items.items[index].read_id = try self.requestThreadParent(parent.thread);
            return true;
        }
        const item = unplaced.items.swapRemove(index);
        defer self.allocator.free(item.message);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, item.message, .{});
        defer parsed.deinit();
        const answers = switch (parent) {
            .thread => true,
            // Another chat's.
            .none => false,
            .unknown => unplaced.mayAnswer(serverRequestKind(getOptionalObjectString(parsed.value, "method").?), request),
        };
        if (answers) {
            _ = try self.maybeHandleServerRequest(parsed.value, request);
        } else runtime_log.diagnostic("left a Codex request to the chat it belongs to", .{});
        return true;
    }

    fn requestThreadParent(self: *Client, thread_id: []const u8) !u64 {
        return self.sendRequest("thread/read", .{ .threadId = thread_id, .includeTurns = false });
    }

    fn maybeHandleServerRequest(self: *Client, root: std.json.Value, request: provider_types.SendPromptRequest) !bool {
        const method = getOptionalObjectString(root, "method") orelse return false;
        const request_id = parseServerRequestId(root) orelse return false;

        switch (serverRequestKind(method)) {
            .command_approval => try handleApprovalRequest(self, .command, root, request_id, request),
            .file_change_approval => try handleApprovalRequest(self, .file_change, root, request_id, request),
            .permissions_approval => try handleApprovalRequest(self, .permissions, root, request_id, request),
            .mcp_elicitation => try handleMcpElicitationRequest(self, root, request_id, request),
            .dynamic_tool => try handleDynamicToolCallRequest(self, root, request_id, request),
            .unsupported => {
                // App-server stops the turn while a server request is unanswered.
                // A protocol addition must fail explicitly instead of becoming a
                // silent infinite "Working" state in the GUI.
                try handleUnsupportedServerRequest(self, method, request_id, request);
            },
        }
        return true;
    }

    fn writeTextMessage(self: *Client, payload: []const u8) !void {
        const stream = self.stream orelse return error.NotConnected;
        try writeClientFrame(self.allocator, stream, payload, .text);
    }

    fn writeCloseFrame(self: *Client, stream: std.Io.net.Stream) !void {
        try writeClientFrame(self.allocator, stream, "", .connection_close);
    }

    fn readTextMessageAlloc(self: *Client, allocator: std.mem.Allocator) ![]u8 {
        const stream = self.stream orelse return error.NotConnected;

        while (true) {
            const frame = try readServerFrameAlloc(allocator, stream);
            errdefer allocator.free(frame.payload);

            switch (frame.opcode) {
                .pong => {
                    allocator.free(frame.payload);
                    continue;
                },
                .ping => {
                    defer allocator.free(frame.payload);
                    try writeClientFrame(self.allocator, stream, frame.payload, .pong);
                    continue;
                },
                .connection_close => {
                    allocator.free(frame.payload);
                    return error.ConnectionClosed;
                },
                .text => {
                    codex_commands.hear(frame.payload);
                    return frame.payload;
                },
                else => {
                    allocator.free(frame.payload);
                    return error.UnexpectedWebSocketFrame;
                },
            }
        }
    }

    fn readTextMessageAllocInterruptible(
        self: *Client,
        allocator: std.mem.Allocator,
        wait: ReadWait,
    ) ![]u8 {
        const stream = self.stream orelse return error.NotConnected;

        while (true) {
            const frame = try readServerFrameAllocInterruptible(allocator, stream, wait);
            errdefer allocator.free(frame.payload);

            switch (frame.opcode) {
                .pong => {
                    allocator.free(frame.payload);
                    continue;
                },
                .ping => {
                    defer allocator.free(frame.payload);
                    try writeClientFrame(self.allocator, stream, frame.payload, .pong);
                    continue;
                },
                .connection_close => {
                    allocator.free(frame.payload);
                    return error.ConnectionClosed;
                },
                .text => {
                    codex_commands.hear(frame.payload);
                    return frame.payload;
                },
                else => {
                    allocator.free(frame.payload);
                    return error.UnexpectedWebSocketFrame;
                },
            }
        }
    }
};

/// A chat's key, and the only address it may go to.
const SentKey = struct {
    key: codex_chat_keys.Key,
    url: []const u8,
    /// See `Client.verde_timeout`.
    own_timeout: ?u32 = null,

    fn deinit(self: *SentKey, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &self.key);
        allocator.free(self.url);
        self.* = undefined;
    }
};

/// The last turn Codex said it began in a thread. It takes only that one's id to
/// end it: a review answers with another one.
const LastTurn = struct {
    allocator: std.mem.Allocator,
    id: ?[]u8 = null,

    fn deinit(self: *LastTurn) void {
        if (self.id) |id| self.allocator.free(id);
    }

    fn note(self: *LastTurn, root: std.json.Value, thread_id: []const u8) !void {
        const id = try self.allocator.dupe(u8, extractTurnIdFromStartedNotification(root, thread_id) orelse return);
        self.deinit();
        self.id = id;
    }
};

const ChatKeySupport = enum { unknown, too_old, known };

/// How `thread/resume` loads a thread.
const ThreadResume = struct {
    service_tier: ?provider_types.ServiceTier = null,
    /// See `writePersonReviews`.
    person_reviews: bool = false,
    /// Load an idle thread anew, so that it forgets a key and address, or how
    /// it was loaded before.
    load_anew: bool = false,
    /// What this project brings along, to be left out whenever the thread is
    /// loaded (`codex_project`).
    left_out: ?*const codex_project.Settings = null,
    /// Also for a command, unless its chat has full access.
    supervised: bool = false,
    workspace_roots: []const []const u8 = &.{},
    /// Codex doesn't have the thread loaded.
    loads: bool = false,
    /// The chat's folder. Codex may load the chat, and would take the one the
    /// chat had before, and the settings there.
    cwd: ?[]const u8 = null,
    /// Whether that is another folder than the loaded chat was in.
    moves: bool = false,
    /// The temp folder for the commands of a supervised chat.
    temp: ?[]u8 = null,
    key: enum {
        no,
        now,
        /// Without it first; then with it if Codex loaded the thread anew.
        if_dropped,
    } = .no,
    /// The thread is loaded, so the key arrives only if it is loaded anew.
    must_reload: bool = false,
    /// Set with `key`.
    place: ?codex_chat_keys.Place = null,
    server: u64 = 0,
    /// The turn to settle once Codex answered, and to take the key from.
    turn: ?codex_chat_keys.Turn = null,
    /// The key without a turn.
    held_key: ?codex_chat_keys.Key = null,

    fn leavesOut(self: *const ThreadResume, sent: ?*const SentKey) bool {
        return self.left_out != null and self.sendsConfig(sent);
    }

    /// Whether the resume carries a `config`, and with it what is left out.
    fn sendsConfig(self: *const ThreadResume, sent: ?*const SentKey) bool {
        return sent != null or self.load_anew or (self.loads and self.supervised);
    }

    /// What the chat has once Codex loaded it with this resume.
    fn limits(self: *const ThreadResume, sent: ?*const SentKey) codex_project.Limits {
        const sends = self.sendsConfig(sent);
        return .{ .temp = sends and self.temp != null, .supervised = sends and self.supervised };
    }

    /// Nothing that would make Codex load the thread anew.
    fn leaveLoaded(self: *ThreadResume) void {
        self.service_tier = null;
        self.person_reviews = false;
    }

    fn deinit(self: *ThreadResume, allocator: std.mem.Allocator) void {
        if (self.held_key) |*key| std.crypto.secureZero(u8, key);
        if (self.place) |place| place.free(allocator);
        if (self.temp) |path| allocator.free(path);
        self.* = undefined;
    }
};

/// The turn whose agent should get the chat's key, null for everything else
/// that talks to Codex.
fn chatKeyTurn(request: provider_types.SendPromptRequest) ?codex_chat_keys.Turn {
    return if (request.mid_task_reply) null else codex_chat_keys.currentTurn();
}

/// A side reply only reads, whatever its chat may do.
fn conversationLevel(request: provider_types.SendPromptRequest) access_level.Level {
    return if (request.sandbox_mode == .danger_full_access and !request.mid_task_reply) .full_access else .supervised;
}

/// Codex's ids always fit. A conversation Verde could not note is one it does
/// not know.
fn noteConversation(id: []const u8, level: access_level.Level) error{OutOfMemory}!void {
    codex_conversations.note(id, level) catch |err| switch (err) {
        error.InvalidId => {},
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn chatKeyWait(request: ?provider_types.SendPromptRequest) ReadWait {
    return .{ .request = request, .idle_timeout_ms = CHAT_KEY_IDLE_TIMEOUT_MS };
}

fn settleChatKey(turn: codex_chat_keys.Turn, outcome: codex_chat_keys.Outcome, why: []const u8) void {
    turn.outcome.store(outcome, .release);
    lifecycle_log.info("chat key {s} thread={s}: {s}", .{ if (outcome == .given) "held" else "not held", turn.chat.thread_id, why });
}

/// `error.CodexTooOld` and `error.CodexCannotLock` alone say that no agent of
/// this Codex could have a key (`codex_chat_keys.Outcome.cannot`).
fn settleNoChatKey(turn: codex_chat_keys.Turn, err: anyerror) void {
    settleChatKey(turn, switch (err) {
        error.CodexTooOld, error.CodexCannotLock => .cannot,
        else => .withheld,
    }, @errorName(err));
}

/// The one place that writes a thread's `config`, which counts for that thread
/// alone. Empty it only makes Codex load the thread anew.
///
/// A supervised thread leaves the temp folders out. `writeTurnPolicyOverrides`
/// says so with every turn, but what runs before the first one, and a review of
/// some Codex versions, only has the thread's own settings.
fn writeThreadConfig(stringify: *std.json.Stringify, sent: ?*const SentKey, left_out: ?*const codex_project.Settings, supervised: bool, cwd: ?[]const u8, folders: []const []const u8, temp: ?[]const u8) !void {
    try stringify.objectField("config");
    try stringify.beginObject();
    if (sent) |value| try writeChatKeyConfig(stringify, value);
    if (left_out) |settings| {
        try stringify.objectField("projects");
        try stringify.beginObject();
        for (settings.folders) |folder| {
            try stringify.objectField(folder);
            try stringify.write(.{ .trust_level = "untrusted" });
        }
        try stringify.endObject();
    }
    if (supervised) for ([_][]const u8{ "exclude_slash_tmp", "exclude_tmpdir_env_var" }) |name| {
        var key: [64]u8 = undefined;
        try stringify.objectField(try std.fmt.bufPrint(&key, "sandbox_workspace_write.{s}", .{name}));
        try stringify.write(true);
    };
    // For /review and /goal, which run by these settings. The person's own may
    // name other folders, or say full access.
    if (supervised) {
        try stringify.objectField("sandbox_workspace_write.writable_roots");
        try writeFolders(stringify, cwd, folders, temp);
        try stringify.objectField("sandbox_mode");
        try stringify.write("workspace-write");
        try stringify.objectField("approval_policy");
        try stringify.write("on-request");
    }
    // The person's own `shell_environment_policy.set` stays beside these.
    if (temp) |path| {
        const set = "shell_environment_policy.set.";
        const names: []const []const u8 = if (builtin.os.tag == .windows) &.{ set ++ "TMPDIR", set ++ "TEMP", set ++ "TMP" } else &.{set ++ "TMPDIR"};
        for (names) |name| {
            try stringify.objectField(name);
            try stringify.write(path);
        }
        // zsh, the shell on macOS, puts here-documents into /tmp otherwise.
        var prefix: [std.Io.Dir.max_path_bytes + "/zsh".len]u8 = undefined;
        try stringify.objectField(set ++ "TMPPREFIX");
        try stringify.write(try std.fmt.bufPrint(&prefix, "{s}/zsh", .{path}));
    }
    try stringify.endObject();
}

/// Merges the key's header into the `verde` server of the user's own config,
/// and pins where that server is and that Codex itself talks to it. Codex
/// reads the config files again whenever any chat is resumed, and then adds
/// this to what they say: without the address and the environment, a `verde`
/// written into the project after the check would be sent the key.
fn writeChatKeyConfig(stringify: *std.json.Stringify, sent: *const SentKey) !void {
    const verde = "mcp_servers.verde.";
    try stringify.objectField(verde ++ "url");
    try stringify.write(sent.url);
    try stringify.objectField(verde ++ "environment_id");
    try stringify.write(provider_mcp.CODEX_OWN_ENVIRONMENT);
    try stringify.objectField(verde ++ "http_headers." ++ provider_mcp.CHAT_KEY_HEADER);
    try stringify.write(@as([]const u8, &sent.key));
    // Also for a `verde` that was registered before this belonged to it.
    if (sent.own_timeout == null) {
        try stringify.objectField(verde ++ provider_mcp.CODEX_TIMEOUT_KEY);
        try stringify.write(provider_mcp.PERSON_WAIT_SECONDS);
    }
    var number: [10]u8 = undefined;
    try stringify.objectField(verde ++ "http_headers." ++ provider_mcp.TOOL_TIMEOUT_HEADER);
    try stringify.write(try std.fmt.bufPrint(&number, "{d}", .{sent.own_timeout orelse provider_mcp.PERSON_WAIT_SECONDS}));
}

/// Verde's MCP address, as it is registered with the providers.
fn verdeUrlAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.is_test) return allocator.dupe(u8, test_verde_url orelse return error.NoVerdeServer);
    var connection = (try provider_mcp.loadHttpConnection(allocator)) orelse return error.NoVerdeServer;
    defer connection.deinit(allocator);
    return allocator.dupe(u8, connection.url);
}

var test_verde_url: ?[]const u8 = null;

/// Which Codex answered `initialize`. Its user agent starts with
/// `<our client name>/<version> (`. A pre-release close to the first good
/// version and a local build (0.0.0) say too little.
fn initializedChatKeySupport(allocator: std.mem.Allocator, payload: []const u8, os: std.Target.Os.Tag) ChatKeySupport {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return .unknown;
    defer parsed.deinit();
    const agent = getOptionalObjectString(parsed.value, "userAgent") orelse return .unknown;
    const slash = std.mem.indexOfScalar(u8, agent, '/') orelse return .unknown;
    const rest = agent[slash + 1 ..];
    const version = std.SemanticVersion.parse(rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]) catch return .unknown;
    const release: std.SemanticVersion = .{ .major = version.major, .minor = version.minor, .patch = version.patch };
    if (release.order(.{ .major = 0, .minor = 0, .patch = 0 }) == .eq) return .unknown;
    if (release.order(chatKeyMinVersion(os)) == .lt) return .too_old;
    return if (version.pre == null) .known else .unknown;
}

/// How long Codex waits for Verde's tools by its config files, in seconds.
fn verdeOwnTimeout(result: std.json.Value) ?u32 {
    const servers = getObjectField(getObjectField(result, "config") orelse return null, "mcp_servers") orelse return null;
    const verde = getObjectField(servers, "verde") orelse return null;
    const seconds: f64 = switch (getObjectField(verde, provider_mcp.CODEX_TIMEOUT_KEY) orelse return null) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => return null,
    };
    return @trunc(std.math.clamp(seconds, 1, 1e9));
}

/// Judges what `config/read` answered for a chat's folder.
fn verdeTakesChatKey(result: std.json.Value, url: []const u8) bool {
    const servers = getObjectField(getObjectField(result, "config") orelse return false, "mcp_servers") orelse return false;
    const verde = getObjectField(servers, "verde") orelse return false;
    if (!provider_mcp.isManagedCodexServer(verde, url)) return false;
    // Named by the user's own config alone, not by a project, launch flags or
    // an administrator. A project Codex does not trust yet is listed with its
    // layer switched off, and starting a chat there may switch it on.
    const layers = getObjectField(result, "layers") orelse return false;
    if (layers != .array) return false;
    var by_user = false;
    for (layers.array.items) |layer| {
        const config = getObjectField(layer, "config") orelse return false;
        const named = getObjectField(config, "mcp_servers") orelse continue;
        if (getObjectField(named, "verde") == null) continue;
        const source = getObjectField(layer, "name") orelse return false;
        if (!std.mem.eql(u8, getOptionalObjectString(source, "type") orelse return false, "user")) return false;
        by_user = true;
    }
    return by_user;
}

/// The `data` of an answer that is not one page of several.
fn completeList(result: std.json.Value) !std.json.Array {
    const data = getObjectField(result, "data") orelse return error.InvalidCodexList;
    if (data != .array) return error.InvalidCodexList;
    if (getObjectField(result, "nextCursor")) |cursor| if (cursor != .null) return error.InvalidCodexList;
    return data.array;
}

/// A sub-agent whose session Codex does not name is taken to be anyone's.
fn mayBeSubAgentOf(thread: std.json.Value, parent_id: []const u8) bool {
    for ([_][]const u8{ "parentThreadId", "sessionId" }) |name| {
        if (getOptionalObjectString(thread, name)) |id| if (std.mem.eql(u8, id, parent_id)) return true;
    }
    if (getOptionalObjectString(thread, "sessionId") != null) return false;
    if (getOptionalObjectString(thread, "parentThreadId") != null) return true;
    const source = getObjectField(thread, "source") orelse return false;
    return source == .object;
}

fn saysThreadUnloaded(message: std.json.Value, thread_id: []const u8) bool {
    if (!std.mem.eql(u8, getOptionalObjectString(message, "method") orelse return false, "thread/status/changed")) return false;
    const params = getObjectField(message, "params") orelse return false;
    if (!std.mem.eql(u8, getOptionalObjectString(params, "threadId") orelse return false, thread_id)) return false;
    const status = getObjectField(params, "status") orelse return false;
    return std.mem.eql(u8, getOptionalObjectString(status, "type") orelse return false, "notLoaded");
}

/// Codex refuses to open a thread another live process is writing:
/// "thread-store conflict: thread <id> already has an active writer".
fn isActiveWriterConflict(message: ?[]const u8) bool {
    const text = message orelse return false;
    return std.mem.indexOf(u8, text, "already has an active writer") != null;
}

/// The usual answer to `thread/unarchive`: "no archived rollout found for
/// thread id <id>".
fn saysNotArchived(message: ?[]const u8) bool {
    return std.mem.indexOf(u8, message orelse return false, "no archived rollout found") != null;
}

var orphan_reap_once = std.atomic.Value(bool).init(false);

/// Runs the orphan sweep at most once per process, before its first launch.
fn reapOrphanedServersOnce(allocator: std.mem.Allocator) void {
    if (orphan_reap_once.swap(true, .acq_rel)) return;
    const reap = codex_orphans.reapOrphans(allocator);
    if (reap.reaped > 0 or reap.busy > 0) lifecycle_log.info("before launch: reaped {d} idle orphaned app-server(s), kept {d} busy", .{ reap.reaped, reap.busy });
}

pub fn shutdownOwnedServer() void {
    {
        // Whoever starts one now gives up and with it the lock.
        codex_launch.beginStop();
        defer codex_launch.endStop();
        shared_server_state.mutex.lock();
    }
    defer shared_server_state.mutex.unlock();
    stopOwnedServerLocked();
}

pub fn refuseStarts(refuse: bool) void {
    codex_launch.refuseStarts(refuse);
}

fn extractActualTurnIdFromSteerMismatch(message: []const u8) ?[]const u8 {
    const prefix = "expected active turn id `";
    const separator = "` but found `";
    if (!std.mem.startsWith(u8, message, prefix) or !std.mem.endsWith(u8, message, "`")) return null;
    const remainder = message[prefix.len .. message.len - 1];
    const separator_index = std.mem.indexOf(u8, remainder, separator) orelse return null;
    const actual_turn_id = remainder[separator_index + separator.len ..];
    return if (actual_turn_id.len == 0) null else actual_turn_id;
}

const RunningServer = struct { url: []const u8, generation: u64 };

fn ownedServerUrl(buffer: *[OWNED_URL_CAPACITY]u8) ?RunningServer {
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    if (!shared_server_state.owns_child or shared_server_state.url_len == 0) return null;
    const url = buffer[0..shared_server_state.url_len];
    @memcpy(url, shared_server_state.url_bytes[0..url.len]);
    return .{ .url = url, .generation = shared_server_state.generation };
}

const OwnedServerAccess = struct {
    token: []const u8,
    /// The only one that may be told it.
    process: codex_peer.Process,
};

/// How to connect to the owned child at `url`: outer null when it is gone,
/// inner null when it has no password.
fn ownedServerAccess(
    url: []const u8,
    token_buffer: *[SOCKET_TOKEN_LEN]u8,
    comptime caller_holds_lock: bool,
) ??OwnedServerAccess {
    if (!caller_holds_lock) shared_server_state.mutex.lock();
    defer if (!caller_holds_lock) shared_server_state.mutex.unlock();
    if (!ownedChildRunningLocked(url)) return null;
    if (!shared_server_state.socket_locked) return @as(?OwnedServerAccess, null);
    const process = shared_server_state.server_process orelse return null;
    token_buffer.* = shared_server_state.socket_token;
    return .{ .token = token_buffer, .process = process };
}

/// The owned app-server is gone or about to be, and with it what it was told.
fn forgetSocketTokenLocked() void {
    codex_chat_keys.forgetAll();
    codex_conversations.forgetAll();
    codex_commands.forgetAll();
    std.crypto.secureZero(u8, &shared_server_state.socket_token);
    shared_server_state.socket_locked = false;
    shared_server_state.server_process = null;
    shared_server_state.cannot_lock = false;
}

fn ownedServerCannotLock(generation: u64) bool {
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    return shared_server_state.generation == generation and shared_server_state.cannot_lock;
}

fn newSocketToken() ![SOCKET_TOKEN_LEN]u8 {
    var secret: [SOCKET_TOKEN_LEN / 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    var threaded = std.Io.Threaded.init_single_threaded;
    try std.Io.randomSecure(threaded.io(), &secret);
    return std.fmt.bytesToHex(secret, .lower);
}

fn socketTokenHash(token: *const [SOCKET_TOKEN_LEN]u8) [2 * std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

var socket_not_locked_warned = std.atomic.Value(bool).init(false);

fn warnSocketNotLockedOnce(lock: codex_launch.SocketLock) void {
    if (socket_not_locked_warned.swap(true, .acq_rel)) return;
    lifecycle_log.warn("codex app-server socket is not locked: {s}", .{switch (lock) {
        .too_old => "this Codex is too old",
        .available => "it could not be shown that this Codex listens on it",
        .unknown => "this Codex could not be checked",
    }});
}

/// Reaps an owned child that exited (e.g. it lost the port race) so a later
/// connect spawns a fresh one instead of trusting the stale URL. Also stops a
/// launcher that stayed when the real Codex behind it ended.
fn ownedChildRunningLocked(url: []const u8) bool {
    if (!shared_server_state.owns_child) return false;
    if (!std.mem.eql(u8, shared_server_state.url_bytes[0..shared_server_state.url_len], url)) return false;
    const child = if (shared_server_state.child) |*value| value else return false;
    var threaded = std.Io.Threaded.init_single_threaded;
    const exited = child.poll(threaded.io()) catch return false;
    if (exited == null) {
        const server = shared_server_state.server_process orelse return true;
        if (server.isRunning()) return true;
        lifecycle_log.warn("codex app-server ended behind its launcher", .{});
        stopOwnedServerLocked();
        return false;
    }
    runtime_log.diagnostic("codex owned app-server exited before serving", .{});
    shared_server_state.child = null;
    shared_server_state.owns_child = false;
    forgetSocketTokenLocked();
    releaseOutputWatchLocked();
    shared_server_state.url_len = 0;
    shared_server_state.executable_len = 0;
    shared_server_state.active_clients = 0;
    shared_server_state.needs_recycle = false;
    shared_server_state.generation +%= 1;
    return false;
}

/// Whether the app-server with this number still runs, or may: one that doesn't
/// answer does. Whoever asks after `NotConnected` learns what that meant.
pub fn ownedServerRuns(generation: u64) bool {
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    if (shared_server_state.generation != generation) return false;
    // Clears what it finds ended, and only that.
    _ = ownedChildRunningLocked(shared_server_state.url_bytes[0..shared_server_state.url_len]);
    return shared_server_state.generation == generation and shared_server_state.child != null;
}

fn acquireOwnedClientRef(url: []const u8, comptime caller_holds_lock: bool) ?u64 {
    if (!caller_holds_lock) shared_server_state.mutex.lock();
    defer if (!caller_holds_lock) shared_server_state.mutex.unlock();
    if (!ownedChildRunningLocked(url)) return null;
    shared_server_state.active_clients += 1;
    shared_server_state.clients_served += 1;
    return shared_server_state.generation;
}

fn releaseOwnedClientRef(generation: u64) void {
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    if (shared_server_state.generation == generation and shared_server_state.active_clients > 0) {
        shared_server_state.active_clients -= 1;
        if (shared_server_state.active_clients == 0 and shared_server_state.needs_recycle and shared_server_state.owns_child) {
            runtime_log.diagnostic("codex owned app-server flagged for recycle; stopping idle server", .{});
            stopOwnedServerLocked();
        }
    }
}

fn markOwnedServerNeedsRecycle() void {
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    if (!shared_server_state.owns_child or shared_server_state.child == null) return;
    shared_server_state.needs_recycle = true;
    if (shared_server_state.active_clients == 0) {
        runtime_log.diagnostic("codex owned app-server missing sibling helper; stopping idle server", .{});
        stopOwnedServerLocked();
    }
}

/// If the owned `codex app-server` is idle and its underlying binary was
/// deleted or replaced (for example by a package or mise upgrade), stop it so
/// the next connect spawns a fresh server whose sibling helpers (`codex-code-mode-host`)
/// exist alongside the running executable. An unlocked server gets a new try
/// once that is due, but never at the cost of work: Codex goes on with turns
/// and background commands that no client of Verde is connected for.
fn recycleIdleStaleOwnedServer(allocator: std.mem.Allocator, configured_executable: []const u8) void {
    var recorded_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var recorded_len: usize = 0;
    var snapshot_generation: u64 = 0;
    var snapshot_pid: ?u32 = null;
    var forced_recycle = false;
    var unlocked = false;
    var retry: codex_launch.LockRetry = .{};
    var served: u64 = 0;

    {
        shared_server_state.mutex.lock();
        defer shared_server_state.mutex.unlock();
        if (!shared_server_state.owns_child or shared_server_state.child == null) return;
        if (shared_server_state.active_clients > 0) return;
        snapshot_generation = shared_server_state.generation;
        snapshot_pid = if (shared_server_state.child) |child| child.processId() else null;
        forced_recycle = shared_server_state.needs_recycle;
        unlocked = codex_peer.supported and shared_server_state.url_len > 0 and !shared_server_state.socket_locked;
        retry = shared_server_state.lock_retry;
        served = shared_server_state.clients_served;
        recorded_len = shared_server_state.executable_len;
        if (recorded_len > 0) {
            @memcpy(recorded_buf[0..recorded_len], shared_server_state.executable_bytes[0..recorded_len]);
        }
    }

    var proc_exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const proc_exe: ?[]const u8 = if (snapshot_pid) |pid| readLinuxProcExe(pid, &proc_exe_buf) else null;

    const current_executable = resolveConfiguredExecutableCanonicalAlloc(allocator, configured_executable);
    defer if (current_executable) |path| allocator.free(path);

    if (!forced_recycle and !executableIdentityStale(recorded_buf[0..recorded_len], current_executable, proc_exe)) {
        const file = if (current_executable) |path| codex_launch.FileIdentity.of(path) else null;
        if (!unlocked or !retry.isDue(file)) return;
        if (!ownedServerIsWithoutThreads(allocator, configured_executable)) return;
        // Its own connection.
        served += 1;
    } else served = 0;

    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    if (!shared_server_state.owns_child or shared_server_state.child == null) return;
    if (shared_server_state.generation != snapshot_generation) return;
    if (shared_server_state.active_clients > 0) return;
    // Someone may have given it work since it was asked.
    if (served != 0 and shared_server_state.clients_served != served) return;

    runtime_log.diagnostic(
        "codex owned app-server is stale or can be locked again; restarting pid={d}",
        .{snapshot_pid orelse 0},
    );
    stopOwnedServerLocked();
}

/// Whether the owned app-server says that it has nothing loaded, and so nothing
/// to lose. Not asked again for a while after another answer.
fn ownedServerIsWithoutThreads(allocator: std.mem.Allocator, configured_executable: []const u8) bool {
    {
        shared_server_state.mutex.lock();
        defer shared_server_state.mutex.unlock();
        const now = codex_launch.nowMs();
        if (shared_server_state.idle_question_ms) |asked| if (now - asked < IDLE_QUESTION_MS) return false;
        shared_server_state.idle_question_ms = now;
    }
    var client = Client.init(allocator, .{ .executable = configured_executable, .launch_on_connect = false }) catch return false;
    defer client.deinit();
    const payload = client.callRpcForResultAlloc("thread/loaded/list", NO_PARAMS) catch return false;
    defer allocator.free(payload);
    return isEmptyThreadList(allocator, payload);
}

fn isEmptyThreadList(allocator: std.mem.Allocator, payload: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const threads = parsed.value.object.get("data") orelse return false;
    const more = parsed.value.object.get("nextCursor") orelse .null;
    return threads == .array and threads.array.items.len == 0 and more == .null;
}

fn executableIdentityStale(
    recorded_executable: []const u8,
    current_executable: ?[]const u8,
    proc_exe: ?[]const u8,
) bool {
    if (proc_exe) |exe| {
        if (std.mem.endsWith(u8, exe, " (deleted)")) return true;
    }
    if (recorded_executable.len > 0) {
        if (current_executable) |current| {
            if (!std.mem.eql(u8, recorded_executable, current)) return true;
        }
    }
    return false;
}

fn canonicalExecutablePath(path: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) []const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    var threaded = std.Io.Threaded.init_single_threaded;
    const len = std.Io.Dir.realPathFileAbsolute(threaded.io(), path, buffer) catch return path;
    return buffer[0..len];
}

fn resolveConfiguredExecutableCanonicalAlloc(allocator: std.mem.Allocator, configured_executable: []const u8) ?[]u8 {
    var env_map = process_env.buildAugmentedEnvMap(allocator) catch return null;
    defer env_map.deinit();
    const resolved = process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, configured_executable) catch return null;
    defer allocator.free(resolved);
    var canonical_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const canonical = canonicalExecutablePath(resolved, &canonical_buf);
    return allocator.dupe(u8, canonical) catch null;
}

fn readLinuxProcExe(pid: u32, buffer: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
    if (builtin.os.tag != .linux or pid == 0) return null;
    var link_path_buf: [64]u8 = undefined;
    const link_path = std.fmt.bufPrintSentinel(&link_path_buf, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const len = std.c.readlink(link_path.ptr, buffer.ptr, buffer.len);
    if (len <= 0) return null;
    return buffer[0..@intCast(len)];
}

/// Picks a free loopback port for a new app-server. The kernel hands out
/// ephemeral ports, so this never lands on another server's fixed port.
fn reserveLoopbackWebSocketUrl(buffer: *[OWNED_URL_CAPACITY]u8) ![]const u8 {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    const port = server.socket.address.getPort();
    server.deinit(io);
    return std.fmt.bufPrint(buffer, "ws://127.0.0.1:{d}", .{port});
}

fn stopOwnedServerLocked() void {
    forgetSocketTokenLocked();
    shared_server_state.url_len = 0;
    shared_server_state.executable_len = 0;
    shared_server_state.active_clients = 0;
    shared_server_state.needs_recycle = false;
    shared_server_state.generation +%= 1;
    if (shared_server_state.child) |*child| {
        if (shared_server_state.owns_child) {
            lifecycle_log.info("stopping owned app-server pid={d}", .{child.processId() orelse 0});
            var threaded = std.Io.Threaded.init_single_threaded;
            child.kill(threaded.io());
        }
        shared_server_state.child = null;
        shared_server_state.owns_child = false;
    }
    releaseOutputWatchLocked();
}

fn releaseOutputWatchLocked() void {
    if (shared_server_state.output_watch) |watch| watch.release();
    shared_server_state.output_watch = null;
}

const FrameOpcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    connection_close = 8,
    ping = 9,
    pong = 10,
    _,
};

const Frame = struct {
    opcode: FrameOpcode,
    payload: []u8,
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

fn computeAcceptKeyAlloc(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    var sha_input: std.ArrayList(u8) = .empty;
    defer sha_input.deinit(allocator);
    try sha_input.appendSlice(allocator, key);
    try sha_input.appendSlice(allocator, WS_GUID);

    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    std.crypto.hash.Sha1.hash(sha_input.items, &digest, .{});
    return encodeBase64Alloc(allocator, &digest);
}

fn buildRequestTargetAlloc(allocator: std.mem.Allocator, uri: std.Uri) ![]u8 {
    const path = switch (uri.path) {
        .raw => |raw| if (raw.len == 0) "/" else raw,
        .percent_encoded => |encoded| if (encoded.len == 0) "/" else encoded,
    };

    var target = std.ArrayList(u8).empty;
    defer target.deinit(allocator);
    try target.appendSlice(allocator, path);

    if (uri.query) |query| {
        try target.append(allocator, '?');
        switch (query) {
            .raw => |raw| try target.appendSlice(allocator, raw),
            .percent_encoded => |encoded| try target.appendSlice(allocator, encoded),
        }
    }

    return target.toOwnedSlice(allocator);
}

fn readHttpLineAlloc(allocator: std.mem.Allocator, stream: std.Io.net.Stream, deadline: codex_launch.Deadline) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);

    while (true) {
        var byte: [1]u8 = undefined;
        // A wedged app-server can accept the TCP connection without ever
        // answering the upgrade; never block connect (and therefore stop and
        // resume paths) forever on that.
        const read = try readBefore(stream, &byte, deadline);
        if (read == 0) return error.EndOfStream;

        if (byte[0] == '\n') break;
        if (line.items.len >= MAX_HTTP_LINE_BYTES) return error.HttpLineTooLong;
        if (byte[0] != '\r') {
            try line.append(allocator, byte[0]);
        }
    }

    return line.toOwnedSlice(allocator);
}

fn readBefore(stream: std.Io.net.Stream, buffer: []u8, deadline: codex_launch.Deadline) !usize {
    if (comptime builtin.os.tag == .windows) {
        const left = deadline.at_ms - codex_launch.nowMs();
        if (left <= 0 or deadline.passed()) return error.CodexServerUnresponsive;
        return streamReadInterruptible(stream, buffer, .{ .idle_timeout_ms = @intCast(left) });
    }
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    while (try std.posix.poll(&fds, 20) == 0) {
        if (deadline.passed()) return error.CodexServerUnresponsive;
    }
    return streamRead(stream, buffer);
}

fn readExact(stream: std.Io.net.Stream, buffer: []u8) !void {
    var index: usize = 0;
    while (index < buffer.len) {
        const amt = try streamRead(stream, buffer[index..]);
        if (amt == 0) return error.EndOfStream;
        index += amt;
    }
}

fn readExactInterruptible(
    stream: std.Io.net.Stream,
    buffer: []u8,
    wait: ReadWait,
) !void {
    var index: usize = 0;
    while (index < buffer.len) {
        const amt = try streamReadInterruptible(stream, buffer[index..], wait);
        if (amt == 0) return error.EndOfStream;
        index += amt;
    }
}

fn writeClientFrame(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    payload: []const u8,
    opcode: FrameOpcode,
) !void {
    var header: [14]u8 = undefined;
    var index: usize = 0;

    header[index] = @as(u8, 0x80) | @as(u8, @intCast(@backingInt(opcode)));
    index += 1;

    if (payload.len <= 125) {
        header[index] = 0x80 | @as(u8, @intCast(payload.len));
        index += 1;
    } else if (payload.len <= std.math.maxInt(u16)) {
        header[index] = 0x80 | 126;
        index += 1;
        var len16: [2]u8 = undefined;
        std.mem.writeInt(u16, &len16, @intCast(payload.len), .big);
        @memcpy(header[index .. index + len16.len], &len16);
        index += 2;
    } else {
        header[index] = 0x80 | 127;
        index += 1;
        var len64: [8]u8 = undefined;
        std.mem.writeInt(u64, &len64, payload.len, .big);
        @memcpy(header[index .. index + len64.len], &len64);
        index += 8;
    }

    var mask: [4]u8 = undefined;
    var threaded = std.Io.Threaded.init_single_threaded;
    try std.Io.randomSecure(threaded.io(), &mask);
    @memcpy(header[index .. index + 4], &mask);
    index += 4;

    // One write: with the header in a packet of its own, the rest waits up to
    // 40 ms for its acknowledgement.
    const frame = try allocator.alloc(u8, index + payload.len);
    defer allocator.free(frame);
    @memcpy(frame[0..index], header[0..index]);
    for (frame[index..], payload, 0..) |*byte, plain, i| byte.* = plain ^ mask[i % mask.len];

    try streamWriteAll(stream, frame);
}

fn streamRead(stream: std.Io.net.Stream, buffer: []u8) !usize {
    if (buffer.len == 0) return 0;
    var threaded = std.Io.Threaded.init_single_threaded;
    return streamReadWithIo(threaded.io(), stream, buffer);
}

fn userStopped(request: provider_types.SendPromptRequest) bool {
    const user_stop = request.on_user_stop orelse return false;
    return user_stop(request.stream_context);
}

fn inMs(ms: u64) u64 {
    return platform_runtime.monotonicTimestampNs() + ms * std.time.ns_per_ms;
}

fn isOver(until_ns: u64) bool {
    return platform_runtime.monotonicTimestampNs() >= until_ns;
}

fn readWaitShouldStop(wait: ReadWait) bool {
    if (wait.use) |use| if (use.ended.load(.acquire)) return true;
    const request = wait.request orelse return false;
    const should_stop = request.on_should_stop orelse return false;
    if (!should_stop(request.stream_context)) return false;
    const grace = wait.stop_grace orelse return true;
    // A turn suspended for a daemon restart stops at once.
    const user_stop = request.on_user_stop orelse return true;
    return !user_stop(request.stream_context) or grace.over(platform_runtime.monotonicTimestampNs());
}

fn streamReadInterruptible(
    stream: std.Io.net.Stream,
    buffer: []u8,
    wait: ReadWait,
) !usize {
    if (buffer.len == 0) return 0;
    if (readWaitShouldStop(wait)) return error.CodexTurnInterrupted;
    if (wait.until_ns) |until| if (isOver(until)) return error.CodexServerUnresponsive;

    const Event = union(enum) {
        read: std.Io.net.Stream.Reader.Error!usize,
        poll: std.Io.Cancelable!void,
    };
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var result_buffer: [2]Event = undefined;
    var select = std.Io.Select(Event).init(io, &result_buffer);
    defer select.cancelDiscard();

    try select.concurrent(.read, streamReadWithIo, .{ io, stream, buffer });
    try select.concurrent(.poll, std.Io.sleep, .{
        io,
        std.Io.Duration.fromMilliseconds(INTERRUPTIBLE_READ_POLL_MS),
        std.Io.Clock.awake,
    });
    // Idle accounting restarts on every call, so any received byte anywhere in
    // the message stream resets the deadline.
    var idle_ms: u64 = 0;
    while (true) {
        switch (try select.await()) {
            .read => |result| return try result,
            .poll => |result| {
                try result;
                if (readWaitShouldStop(wait)) return error.CodexTurnInterrupted;
                if (wait.until_ns) |until| if (isOver(until)) return error.CodexServerUnresponsive;
                idle_ms += INTERRUPTIBLE_READ_POLL_MS;
                if (wait.idle_timeout_ms) |limit| {
                    if (idle_ms >= limit) return error.CodexServerUnresponsive;
                }
                try select.concurrent(.poll, std.Io.sleep, .{
                    io,
                    std.Io.Duration.fromMilliseconds(INTERRUPTIBLE_READ_POLL_MS),
                    std.Io.Clock.awake,
                });
            },
        }
    }
}

fn streamReadWithIo(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) std.Io.net.Stream.Reader.Error!usize {
    var reader_buffer: [0]u8 = .{};
    var reader = stream.reader(io, &reader_buffer);
    return reader.interface.readSliceShort(buffer) catch {
        return reader.err orelse error.Unexpected;
    };
}

fn streamWriteAll(stream: std.Io.net.Stream, bytes: []const u8) !void {
    // Unbuffered: a buffer would keep a copy of the socket password.
    var threaded = std.Io.Threaded.init_single_threaded;
    var writer = stream.writer(threaded.io(), &.{});
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn readServerFrameAlloc(allocator: std.mem.Allocator, stream: std.Io.net.Stream) !Frame {
    var header: [2]u8 = undefined;
    try readExact(stream, &header);

    const opcode: FrameOpcode = @fromBackingInt(@intCast(header[0] & 0x0f));
    const masked = (header[1] & 0x80) != 0;
    const len_marker = header[1] & 0x7f;

    const payload_len: usize = switch (len_marker) {
        126 => blk: {
            var buf: [2]u8 = undefined;
            try readExact(stream, &buf);
            break :blk std.mem.readInt(u16, &buf, .big);
        },
        127 => blk: {
            var buf: [8]u8 = undefined;
            try readExact(stream, &buf);
            const long = std.mem.readInt(u64, &buf, .big);
            break :blk std.math.cast(usize, long) orelse return error.WebSocketMessageTooLarge;
        },
        else => len_marker,
    };

    if (payload_len > MAX_WS_MESSAGE_BYTES) {
        runtime_log.diagnostic(
            "websocket frame too large opcode={s} masked={} payload_len={d}",
            .{ @tagName(opcode), masked, payload_len },
        );
        return error.WebSocketMessageTooLarge;
    }

    var mask: [4]u8 = undefined;
    if (masked) {
        try readExact(stream, &mask);
    }

    const payload = allocator.alloc(u8, payload_len) catch |err| {
        runtime_log.diagnostic(
            "websocket payload alloc failed opcode={s} payload_len={d}: {s}",
            .{ @tagName(opcode), payload_len, @errorName(err) },
        );
        return err;
    };
    errdefer allocator.free(payload);
    try readExact(stream, payload);

    if (masked) {
        for (payload, 0..) |*byte, i| {
            byte.* ^= mask[i % mask.len];
        }
    }

    return .{
        .opcode = opcode,
        .payload = payload,
    };
}

fn readServerFrameAllocInterruptible(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    wait: ReadWait,
) !Frame {
    var header: [2]u8 = undefined;
    try readExactInterruptible(stream, &header, wait);

    const opcode: FrameOpcode = @fromBackingInt(@intCast(header[0] & 0x0f));
    const masked = (header[1] & 0x80) != 0;
    const len_marker = header[1] & 0x7f;

    const payload_len: usize = switch (len_marker) {
        126 => blk: {
            var buf: [2]u8 = undefined;
            try readExactInterruptible(stream, &buf, wait);
            break :blk std.mem.readInt(u16, &buf, .big);
        },
        127 => blk: {
            var buf: [8]u8 = undefined;
            try readExactInterruptible(stream, &buf, wait);
            const long = std.mem.readInt(u64, &buf, .big);
            break :blk std.math.cast(usize, long) orelse return error.WebSocketMessageTooLarge;
        },
        else => len_marker,
    };

    if (payload_len > MAX_WS_MESSAGE_BYTES) {
        runtime_log.diagnostic(
            "websocket frame too large opcode={s} masked={} payload_len={d}",
            .{ @tagName(opcode), masked, payload_len },
        );
        return error.WebSocketMessageTooLarge;
    }

    var mask: [4]u8 = undefined;
    if (masked) {
        try readExactInterruptible(stream, &mask, wait);
    }

    const payload = allocator.alloc(u8, payload_len) catch |err| {
        runtime_log.diagnostic(
            "websocket payload alloc failed opcode={s} payload_len={d}: {s}",
            .{ @tagName(opcode), payload_len, @errorName(err) },
        );
        return err;
    };
    errdefer allocator.free(payload);
    try readExactInterruptible(stream, payload, wait);

    if (masked) {
        for (payload, 0..) |*byte, i| {
            byte.* ^= mask[i % mask.len];
        }
    }

    return .{
        .opcode = opcode,
        .payload = payload,
    };
}

fn parseMessageId(root: std.json.Value) ?u64 {
    const id_value = getObjectField(root, "id") orelse return null;
    return switch (id_value) {
        .integer => |value| if (value < 0) null else @as(u64, @intCast(value)),
        else => null,
    };
}

fn parseServerRequestId(root: std.json.Value) ?std.json.Value {
    const id_value = getObjectField(root, "id") orelse return null;
    return switch (id_value) {
        .integer, .string => id_value,
        else => null,
    };
}

fn serverRequestKind(method: []const u8) ServerRequestKind {
    if (std.mem.eql(u8, method, "item/commandExecution/requestApproval")) return .command_approval;
    if (std.mem.eql(u8, method, "item/fileChange/requestApproval")) return .file_change_approval;
    if (std.mem.eql(u8, method, "item/permissions/requestApproval")) return .permissions_approval;
    if (std.mem.eql(u8, method, "mcpServer/elicitation/request")) return .mcp_elicitation;
    if (std.mem.eql(u8, method, "item/tool/call")) return .dynamic_tool;
    return .unsupported;
}

fn parseModelListPageAlloc(
    allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    payload: []const u8,
    models: *std.ArrayList(provider_types.ModelInfo),
    default_index: *?usize,
) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, scratch_allocator, payload, .{});
    defer parsed.deinit();

    const data_value = getObjectField(parsed.value, "data") orelse return null;
    if (data_value != .array) return null;

    for (data_value.array.items) |item| {
        if (item != .object) continue;
        if (getOptionalObjectBool(item, "hidden") orelse false) continue;

        const raw_model_id = getOptionalObjectString(item, "model") orelse
            getOptionalObjectString(item, "id") orelse continue;
        const model_id = std.mem.trim(u8, raw_model_id, &std.ascii.whitespace);
        if (model_id.len == 0) continue;

        const raw_display_name = getOptionalObjectString(item, "displayName");
        const model_name = if (raw_display_name) |display_name| blk: {
            const trimmed = std.mem.trim(u8, display_name, &std.ascii.whitespace);
            break :blk if (trimmed.len > 0) trimmed else model_id;
        } else model_id;

        const raw_description = getOptionalObjectString(item, "description");
        const description_text = if (raw_description) |desc| blk: {
            const trimmed = std.mem.trim(u8, desc, &std.ascii.whitespace);
            break :blk if (trimmed.len > 0) trimmed else null;
        } else null;

        var codex_efforts: ?[]const [:0]const u8 = null;
        errdefer if (codex_efforts) |values| {
            for (values) |value| allocator.free(value);
            allocator.free(values);
        };
        if (getObjectField(item, "supportedReasoningEfforts")) |efforts_value| {
            if (efforts_value == .array) {
                var effort_list: std.ArrayList([:0]const u8) = .empty;
                errdefer {
                    for (effort_list.items) |value| allocator.free(value);
                    effort_list.deinit(allocator);
                }
                for (efforts_value.array.items) |entry| {
                    if (entry != .object) continue;
                    const raw_effort = getOptionalObjectString(entry, "reasoningEffort") orelse continue;
                    const trimmed_effort = std.mem.trim(u8, raw_effort, &std.ascii.whitespace);
                    if (trimmed_effort.len == 0) continue;
                    // Drop tiers the daemon's ReasoningEffort enum cannot represent.
                    if (std.meta.stringToEnum(provider_types.ReasoningEffort, trimmed_effort) == null) continue;
                    const owned_effort = try allocator.dupeSentinel(u8, trimmed_effort, 0);
                    errdefer allocator.free(owned_effort);
                    try effort_list.append(allocator, owned_effort);
                }
                codex_efforts = try effort_list.toOwnedSlice(allocator);
            }
        }

        const provider_id_owned = try allocator.dupe(u8, "codex");
        errdefer allocator.free(provider_id_owned);
        const provider_name_owned = try allocator.dupe(u8, "Codex");
        errdefer allocator.free(provider_name_owned);
        const model_id_owned = try allocator.dupe(u8, model_id);
        errdefer allocator.free(model_id_owned);
        const model_name_owned = try allocator.dupe(u8, model_name);
        errdefer allocator.free(model_name_owned);
        const description_owned = if (description_text) |text| try allocator.dupe(u8, text) else null;
        errdefer if (description_owned) |text| allocator.free(text);

        const reasoning_supported = codex_efforts == null or codex_efforts.?.len > 0;
        const item_index = models.items.len;
        try models.append(allocator, .{
            .provider_id = provider_id_owned,
            .provider_name = provider_name_owned,
            .model_id = model_id_owned,
            .model_name = model_name_owned,
            .description = description_owned,
            .reasoning_supported = reasoning_supported,
            .codex_effort_values = codex_efforts,
        });

        if (default_index.* == null and (getOptionalObjectBool(item, "isDefault") orelse false)) {
            default_index.* = item_index;
        }
    }

    if (getOptionalObjectString(parsed.value, "nextCursor")) |next_cursor| {
        if (next_cursor.len > 0) {
            return try scratch_allocator.dupe(u8, next_cursor);
        }
    }
    return null;
}

fn promoteDefaultModelFirst(items: []provider_types.ModelInfo, default_index: ?usize) void {
    const idx = default_index orelse return;
    if (idx == 0 or idx >= items.len) return;
    const default_item = items[idx];
    var i: usize = idx;
    while (i > 0) : (i -= 1) {
        items[i] = items[i - 1];
    }
    items[0] = default_item;
}

fn getObjectField(value: std.json.Value, field: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(field);
}

fn stringValue(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn getOptionalObjectString(value: std.json.Value, field: []const u8) ?[]const u8 {
    const field_value = getObjectField(value, field) orelse return null;
    return stringValue(field_value);
}

fn getOptionalObjectInteger(value: std.json.Value, field: []const u8) ?i64 {
    const field_value = getObjectField(value, field) orelse return null;
    return switch (field_value) {
        .integer => |number| number,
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

fn backgroundTerminalListContainsProcess(allocator: std.mem.Allocator, payload: []const u8, process_id: []const u8) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const data = getObjectField(parsed.value, "data") orelse return error.InvalidBackgroundTerminalResponse;
    if (data != .array) return error.InvalidBackgroundTerminalResponse;
    for (data.array.items) |item| {
        const candidate = getOptionalObjectString(item, "processId") orelse continue;
        if (std.mem.eql(u8, candidate, process_id)) return true;
    }
    return false;
}

fn isContextCompactionCompleted(root: std.json.Value, thread_id: []const u8) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "item/completed")) return false;

    const params = getObjectField(root, "params") orelse return false;
    if (getOptionalObjectString(params, "threadId")) |notification_thread_id| {
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return false;
    }

    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    return std.mem.eql(u8, item_type, "contextCompaction");
}

fn isThreadCompactionIdle(root: std.json.Value, thread_id: []const u8) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (std.mem.eql(u8, method, "turn/completed")) {
        const params = getObjectField(root, "params") orelse return false;
        const notification_thread_id = getOptionalObjectString(params, "threadId") orelse return false;
        return std.mem.eql(u8, notification_thread_id, thread_id);
    }
    if (std.mem.eql(u8, method, "thread/status/changed")) {
        const params = getObjectField(root, "params") orelse return false;
        const notification_thread_id = getOptionalObjectString(params, "threadId") orelse return false;
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return false;
        const status = getObjectField(params, "status") orelse return false;
        const type_name = getOptionalObjectString(status, "type") orelse return false;
        return std.mem.eql(u8, type_name, "idle");
    }
    return false;
}

fn writeReviewTarget(stringify: *std.json.Stringify, raw_args: []const u8) !void {
    const args = std.mem.trim(u8, raw_args, " \t\r\n");
    if (args.len == 0 or std.mem.eql(u8, args, "changes") or std.mem.eql(u8, args, "uncommitted")) {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("uncommittedChanges");
        try stringify.endObject();
        return;
    }

    var parts = std.mem.tokenizeAny(u8, args, " \t\r\n");
    const kind = parts.next() orelse "";
    if (std.mem.eql(u8, kind, "base")) {
        const branch = parts.next() orelse "main";
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("baseBranch");
        try stringify.objectField("branch");
        try stringify.write(branch);
        try stringify.endObject();
        return;
    }
    if (std.mem.eql(u8, kind, "commit")) {
        const sha = parts.next() orelse args;
        const title = std.mem.trim(u8, parts.rest(), " \t\r\n");
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("commit");
        try stringify.objectField("sha");
        try stringify.write(sha);
        if (title.len > 0) {
            try stringify.objectField("title");
            try stringify.write(title);
        }
        try stringify.endObject();
        return;
    }

    const instructions = if (std.mem.startsWith(u8, args, "custom"))
        std.mem.trim(u8, args["custom".len..], " \t\r\n")
    else
        args;
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("custom");
    try stringify.objectField("instructions");
    try stringify.write(instructions);
    try stringify.endObject();
}

fn confirmedShellCommand(raw_args: []const u8) ?[]const u8 {
    const args = std.mem.trim(u8, raw_args, " \t\r\n");
    if (!std.mem.startsWith(u8, args, "confirm")) return null;
    if (args.len > "confirm".len and !std.ascii.isWhitespace(args["confirm".len])) return null;
    const command = std.mem.trim(u8, args["confirm".len..], " \t\r\n");
    return if (command.len == 0) null else command;
}

fn formatShellCommandResultAlloc(allocator: std.mem.Allocator, command: []const u8, output: []const u8) ![]u8 {
    const trimmed_output = std.mem.trim(u8, output, "\r\n");
    if (trimmed_output.len == 0) {
        return std.fmt.allocPrint(allocator, "Command:\n{s}\n\nNo output captured.", .{command});
    }
    return std.fmt.allocPrint(allocator, "Command:\n{s}\n\nOutput:\n{s}", .{ command, trimmed_output });
}

fn extractReviewCompletedText(root: std.json.Value, thread_id: []const u8) ?[]const u8 {
    const method = getOptionalObjectString(root, "method") orelse return null;
    if (!std.mem.eql(u8, method, "item/completed")) return null;
    const params = getObjectField(root, "params") orelse return null;
    if (getOptionalObjectString(params, "threadId")) |notification_thread_id| {
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return null;
    }
    const item = getObjectField(params, "item") orelse return null;
    const item_type = getOptionalObjectString(item, "type") orelse return null;
    if (!std.mem.eql(u8, item_type, "exitedReviewMode")) return null;
    return getOptionalObjectString(item, "review");
}

fn extractShellOutputDelta(root: std.json.Value) ?[]const u8 {
    const method = getOptionalObjectString(root, "method") orelse return null;
    if (!std.mem.eql(u8, method, "item/commandExecution/outputDelta")) return null;
    const params = getObjectField(root, "params") orelse return null;
    return findFirstStringByPath(params, &.{ "delta", "text" }) orelse
        findFirstStringByPath(params, &.{ "delta", "output" }) orelse
        findFirstStringByPath(params, &.{"delta"}) orelse
        findFirstStringByPath(params, &.{"output"}) orelse
        findFirstStringByPath(params, &.{"text"});
}

fn isShellCommandCompleted(root: std.json.Value, thread_id: []const u8) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "item/completed")) return false;
    const params = getObjectField(root, "params") orelse return false;
    if (getOptionalObjectString(params, "threadId")) |notification_thread_id| {
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return false;
    }
    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    return std.mem.eql(u8, item_type, "commandExecution");
}

const SHELL_NEEDS_FULL_ACCESS =
    "Codex runs shell commands outside its sandbox, and this chat is supervised. " ++
    "Ask Codex in a normal message to run the command, or give the chat full access first.";

const GOAL_NEEDS_FULL_ACCESS =
    "Codex works towards a goal by itself, also between your messages, and can't ask you anything then. " ++
    "So a supervised chat can't have an active goal. Send what you want as a normal message, or give the chat full access first. " ++
    "If it already has full access, update the Verde app you are using.";

const REVIEW_TOO_OLD =
    "Nothing was run. This chat is supervised, and this version of Codex may run /review with more access than that. " ++
    "Update Codex, or ask for the review in a normal message.";

const REVIEW_REFUSED =
    "\n\nCodex wanted to do something during the review that needs your approval. A slash command can't ask you, so it was refused. " ++
    "If it is needed, ask for it in a normal message.";

pub const WAITS_FOR_LEFTOVER = "Verde stopped unexpectedly while Codex was working. This chat goes on once that Codex has finished; Stop ends the waiting.";
const WAITS_FOR_REVIEW = "A review this chat started with full access is still running. Your message goes out supervised once it's done. Stop ends the review too.";
const WAITS_FOR_CHAT = "Something this chat started with full access is still running. Your message goes out supervised once it's done. Stop ends it too.";
const STOPPED_WITH_MESSAGE = "You stopped the message that was waiting for this, so this was stopped too.";

pub const GOAL_PAUSED_TITLE = "Goal paused";
const GOAL_PAUSED =
    "This chat is supervised, and Codex can't ask you anything while it works towards a goal by itself. " ++
    "The goal stays paused until you resume it: give the chat full access, then send /goal active.";
/// For a goal Codex worked towards with more access than the chat has now.
pub const GOAL_PAUSED_BY_SWITCH = GOAL_PAUSED ++ " What is already running, such as a command, may still finish.";

fn tellGoalPaused(request: anytype, body: []const u8) void {
    if (request.on_stream_event) |on_event| on_event(request.stream_context, .{ .message = .{
        .title = GOAL_PAUSED_TITLE,
        .body = body,
    } });
}

fn approveAll(_: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
    return .approve;
}

fn refuseInCommand(refused: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
    @as(*bool, @ptrCast(@alignCast(refused.?))).* = true;
    return .deny;
}

fn isGoalStatus(args: []const u8) bool {
    return std.mem.eql(u8, args, "active") or
        std.mem.eql(u8, args, "paused") or
        std.mem.eql(u8, args, "blocked") or
        std.mem.eql(u8, args, "complete");
}

fn formatGoalSummaryAlloc(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return error.InvalidGoalPayload;
    defer parsed.deinit();

    const root = getObjectField(parsed.value, "result") orelse parsed.value;
    const goal = if (getObjectField(root, "goal")) |goal_value| switch (goal_value) {
        .null => return allocator.dupe(u8, "Codex goal\n\nNo active Codex goal."),
        else => goal_value,
    } else root;

    const objective = getOptionalObjectString(goal, "objective") orelse
        getOptionalObjectString(goal, "text") orelse
        getOptionalObjectString(goal, "description");
    const status = getOptionalObjectString(goal, "status");
    const token_budget = getOptionalObjectInteger(goal, "tokenBudget") orelse
        getOptionalObjectInteger(goal, "token_budget");

    if (objective == null and status == null and token_budget == null) {
        return allocator.dupe(u8, "Codex goal\n\nNo active Codex goal.");
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();

    try writer.writer.print("Codex goal\n\n", .{});
    if (status) |value| try writer.writer.print("Status: {s}\n", .{value});
    if (objective) |value| try writer.writer.print("Objective: {s}\n", .{value});
    if (token_budget) |value| try writer.writer.print("Token budget: {d}\n", .{value});

    return writer.toOwnedSlice();
}

fn formatUsageSummaryAlloc(
    allocator: std.mem.Allocator,
    payload: []const u8,
    maybe_rate_payload: ?[]const u8,
) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return error.InvalidUsagePayload;
    defer parsed.deinit();

    const root = getObjectField(parsed.value, "result") orelse parsed.value;
    const summary = getObjectField(root, "summary") orelse return error.InvalidUsagePayload;
    const buckets = getObjectField(root, "dailyUsageBuckets");

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();

    try writer.writer.print("Codex usage\n\n", .{});
    if (maybe_rate_payload) |rate_payload| {
        try appendRateLimitsSummary(allocator, &writer.writer, rate_payload);
    }

    try writer.writer.print("Summary\n", .{});
    if (getOptionalObjectInteger(summary, "lifetimeTokens")) |tokens| {
        try writer.writer.print("• Lifetime tokens: ", .{});
        try writeTokenCount(&writer.writer, tokens);
        try writer.writer.print("\n", .{});
    }
    if (getOptionalObjectInteger(summary, "peakDailyTokens")) |tokens| {
        try writer.writer.print("• Peak day: ", .{});
        try writeTokenCount(&writer.writer, tokens);
        if (peakUsageDate(buckets, tokens)) |date| try writer.writer.print(" on {s}", .{date});
        try writer.writer.print("\n", .{});
    }
    if (getOptionalObjectInteger(summary, "currentStreakDays")) |current| {
        try writer.writer.print("• Current streak: {d} day{s}", .{ current, pluralSuffix(current) });
        if (getOptionalObjectInteger(summary, "longestStreakDays")) |longest| {
            try writer.writer.print(" (longest {d})", .{longest});
        }
        try writer.writer.print("\n", .{});
    }
    if (getOptionalObjectInteger(summary, "longestRunningTurnSec")) |seconds| {
        try writer.writer.print("• Longest turn: ", .{});
        try writeDuration(&writer.writer, seconds);
        try writer.writer.print("\n", .{});
    }

    if (buckets) |daily| {
        try appendRecentUsageBuckets(&writer.writer, daily, 7);
    }

    return writer.toOwnedSlice();
}

fn appendRateLimitsSummary(allocator: std.mem.Allocator, writer: anytype, payload: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return;
    defer parsed.deinit();

    const root = getObjectField(parsed.value, "result") orelse parsed.value;
    var wrote_header = false;
    if (getObjectField(root, "rateLimits")) |limits| {
        try appendRateLimitBlock(writer, limits, &wrote_header);
    }
    if (getObjectField(root, "rateLimitsByLimitId")) |by_id| {
        if (by_id == .object) {
            var it = by_id.object.iterator();
            while (it.next()) |entry| {
                const limits = entry.value_ptr.*;
                if (isDefaultCodexLimit(limits)) continue;
                try appendRateLimitBlock(writer, limits, &wrote_header);
            }
        }
    }
    if (getObjectField(root, "rateLimitResetCredits")) |credits| {
        if (getOptionalObjectInteger(credits, "availableCount")) |count| {
            if (!wrote_header) {
                try writer.print("Limits\n", .{});
                wrote_header = true;
            }
            try writer.print("• Reset credits: {d} available\n", .{count});
        }
    }
    if (wrote_header) try writer.print("\n", .{});
}

fn appendRateLimitBlock(writer: anytype, limits: std.json.Value, wrote_header: *bool) !void {
    const label = getOptionalObjectString(limits, "limitName") orelse "Codex";
    if (!wrote_header.*) {
        try writer.print("Limits\n", .{});
        wrote_header.* = true;
    }

    if (getObjectField(limits, "primary")) |primary| {
        try appendWindowLimit(writer, label, slashWindowLabel(primary, "5h"), primary);
    }
    if (getObjectField(limits, "secondary")) |secondary| {
        try appendWindowLimit(writer, label, slashWindowLabel(secondary, "weekly"), secondary);
    }
    if (getObjectField(limits, "credits")) |credits| {
        if (getOptionalObjectBool(credits, "unlimited") == true) {
            try writer.print("• {s} credits: unlimited\n", .{label});
        } else if (getOptionalObjectString(credits, "balance")) |balance| {
            if (getOptionalObjectBool(credits, "hasCredits") == true) {
                try writer.print("• {s} credits: {s}\n", .{ label, balance });
            }
        }
    }
}

fn appendWindowLimit(writer: anytype, label: []const u8, window_label: []const u8, window: std.json.Value) !void {
    const used_percent = getOptionalObjectInteger(window, "usedPercent") orelse return;
    const left = @max(@as(i64, 0), 100 - @min(@as(i64, 100), @max(@as(i64, 0), used_percent)));
    try writer.print("• {s} {s}: {d}% left", .{ label, window_label, left });
    if (getOptionalObjectInteger(window, "resetsAt")) |resets_at| {
        try writer.print(" (resets ", .{});
        try writeResetTime(writer, resets_at);
        try writer.print(")", .{});
    }
    try writer.print("\n", .{});
}

/// Codex names windows by their stated length; `primary` is not always the
/// 5-hour one (a weekly-only plan reports its weekly window as primary).
fn slashWindowLabel(window: std.json.Value, fallback: []const u8) []const u8 {
    const minutes = getOptionalObjectInteger(window, "windowDurationMins") orelse return fallback;
    return switch (minutes) {
        5 * 60 => "5h",
        24 * 60 => "daily",
        7 * 24 * 60 => "weekly",
        else => fallback,
    };
}

fn isDefaultCodexLimit(limits: std.json.Value) bool {
    const id = getOptionalObjectString(limits, "limitId") orelse return false;
    return std.mem.eql(u8, id, "codex");
}

fn appendRecentUsageBuckets(writer: anytype, buckets: std.json.Value, max_rows: usize) !void {
    if (buckets != .array or buckets.array.items.len == 0) return;

    try writer.print("\nRecent daily usage\n", .{});
    const start = if (buckets.array.items.len > max_rows) buckets.array.items.len - max_rows else 0;
    for (buckets.array.items[start..]) |bucket| {
        const date = getOptionalObjectString(bucket, "startDate") orelse continue;
        const tokens = getOptionalObjectInteger(bucket, "tokens") orelse continue;
        try writer.print("• {s}: ", .{date});
        try writeTokenCount(writer, tokens);
        try writer.print("\n", .{});
    }
}

fn peakUsageDate(maybe_buckets: ?std.json.Value, peak_tokens: i64) ?[]const u8 {
    const buckets = maybe_buckets orelse return null;
    if (buckets != .array) return null;
    for (buckets.array.items) |bucket| {
        const tokens = getOptionalObjectInteger(bucket, "tokens") orelse continue;
        if (tokens == peak_tokens) return getOptionalObjectString(bucket, "startDate");
    }
    return null;
}

fn writeTokenCount(writer: anytype, tokens: i64) !void {
    const value: u64 = if (tokens <= 0) 0 else @intCast(tokens);
    if (value >= 1_000_000_000) return writeFixedOne(writer, value, 1_000_000_000, "B tokens");
    if (value >= 1_000_000) return writeFixedOne(writer, value, 1_000_000, "M tokens");
    if (value >= 1_000) return writeFixedOne(writer, value, 1_000, "K tokens");
    try writer.print("{d} tokens", .{value});
}

fn writeFixedOne(writer: anytype, value: u64, scale: u64, suffix: []const u8) !void {
    const whole = value / scale;
    const fraction = (value % scale) * 10 / scale;
    if (fraction == 0) {
        try writer.print("{d} {s}", .{ whole, suffix });
    } else {
        try writer.print("{d}.{d} {s}", .{ whole, fraction, suffix });
    }
}

fn writeDuration(writer: anytype, seconds: i64) !void {
    const value: u64 = if (seconds <= 0) 0 else @intCast(seconds);
    const hours = value / 3600;
    const minutes = (value % 3600) / 60;
    if (hours > 0) {
        try writer.print("{d}h {d}m", .{ hours, minutes });
    } else if (minutes > 0) {
        try writer.print("{d}m", .{minutes});
    } else {
        try writer.print("{d}s", .{value});
    }
}

fn writeResetTime(writer: anytype, resets_at: i64) !void {
    const now = unixTimestampSeconds();
    if (now <= 0 or resets_at <= now) {
        try writer.print("soon", .{});
        return;
    }

    try writer.print("in ", .{});
    try writeDuration(writer, resets_at - now);
}

fn unixTimestampSeconds() i64 {
    return @divTrunc(platform_runtime.unixTimestampMs(), std.time.ms_per_s);
}

fn pluralSuffix(count: i64) []const u8 {
    return if (count == 1) "" else "s";
}

fn appendImportedMessagesForItem(
    allocator: std.mem.Allocator,
    item: std.json.Value,
    messages: *std.ArrayList(provider_types.ChatMessage),
) !void {
    const item_type = getOptionalObjectString(item, "type") orelse return;

    if (std.mem.eql(u8, item_type, "userMessage")) {
        const content = getObjectField(item, "content") orelse return;
        const body = try flattenUserMessageContentAlloc(allocator, content);
        defer allocator.free(body);
        if (std.mem.trim(u8, body, &std.ascii.whitespace).len == 0) return;
        try appendImportedMessage(allocator, messages, .user, "You", body);
        return;
    }

    if (std.mem.eql(u8, item_type, "agentMessage")) {
        const text = getOptionalObjectString(item, "text") orelse return;
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return;
        try appendImportedMessage(allocator, messages, .assistant, "Codex", text);
        return;
    }

    if (std.mem.eql(u8, item_type, "commandExecution")) {
        const command = getOptionalObjectString(item, "command") orelse return;
        const status = getOptionalObjectString(item, "status") orelse "completed";
        const author: []const u8 = if (std.mem.eql(u8, status, "failed")) "Command failed" else if (std.mem.eql(u8, status, "declined")) "Command denied" else "Ran command";
        try appendImportedMessage(allocator, messages, .system, author, command);
        return;
    }

    if (std.mem.eql(u8, item_type, "mcpToolCall")) {
        const status = getOptionalObjectString(item, "status") orelse return;
        if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "failed")) return;
        var label_buf: [512]u8 = undefined;
        const label = formatMcpToolCallLabel(&label_buf, item) orelse return;
        const author: []const u8 = if (std.mem.eql(u8, status, "failed")) "Command failed" else "Ran command";
        try appendImportedMessage(allocator, messages, .system, author, label);
        return;
    }

    if (std.mem.eql(u8, item_type, "fileChange")) {
        const changes = getObjectField(item, "changes") orelse return;
        const body = try buildImportedFileChangeSummaryAlloc(allocator, changes);
        defer allocator.free(body);
        if (std.mem.trim(u8, body, &std.ascii.whitespace).len == 0) return;
        const status = getOptionalObjectString(item, "status") orelse "completed";
        const author: []const u8 = if (std.mem.eql(u8, status, "completed")) "Changed files" else if (std.mem.eql(u8, status, "declined")) "Edit denied" else "Edit";
        try appendImportedMessage(allocator, messages, .system, author, body);
        return;
    }

    if (std.mem.eql(u8, item_type, "webSearch")) {
        const query = getOptionalObjectString(item, "query") orelse return;
        if (std.mem.trim(u8, query, &std.ascii.whitespace).len == 0) return;
        try appendImportedMessage(allocator, messages, .system, "Web search", query);
        return;
    }

    if (std.mem.eql(u8, item_type, "collabAgentToolCall") or std.mem.eql(u8, item_type, "subAgentActivity")) {
        const body = getOptionalObjectString(item, "prompt") orelse
            getOptionalObjectString(item, "agentPath") orelse
            getOptionalObjectString(item, "agent_path") orelse
            getOptionalObjectString(item, "tool") orelse
            "Codex subagent";
        if (std.mem.trim(u8, body, &std.ascii.whitespace).len == 0) return;
        try appendImportedMessage(allocator, messages, .system, "Subagent", body);
    }
}

fn appendImportedMessage(
    allocator: std.mem.Allocator,
    messages: *std.ArrayList(provider_types.ChatMessage),
    role: provider_types.MessageRole,
    author: []const u8,
    body: []const u8,
) !void {
    try messages.append(allocator, .{
        .role = role,
        .author = try allocator.dupe(u8, author),
        .body = try allocator.dupe(u8, body),
    });
}

fn flattenUserMessageContentAlloc(allocator: std.mem.Allocator, content: std.json.Value) ![]u8 {
    if (content != .array) return allocator.dupe(u8, "");

    var builder: std.ArrayList(u8) = .empty;
    defer builder.deinit(allocator);

    for (content.array.items) |entry| {
        if (entry != .object) continue;
        const content_type = getOptionalObjectString(entry, "type") orelse continue;
        var segment: ?[]const u8 = null;

        if (std.mem.eql(u8, content_type, "text")) {
            segment = getOptionalObjectString(entry, "text");
        } else if (std.mem.eql(u8, content_type, "mention")) {
            segment = getOptionalObjectString(entry, "path") orelse getOptionalObjectString(entry, "name");
        } else if (std.mem.eql(u8, content_type, "skill")) {
            segment = getOptionalObjectString(entry, "name");
        }

        if (segment) |text| {
            if (text.len == 0) continue;
            if (builder.items.len > 0) try builder.appendSlice(allocator, "\n\n");
            try builder.appendSlice(allocator, text);
            continue;
        }

        if (std.mem.eql(u8, content_type, "localImage")) {
            const path = getOptionalObjectString(entry, "path") orelse continue;
            if (builder.items.len > 0) try builder.appendSlice(allocator, "\n\n");
            const label = try std.fmt.allocPrint(allocator, "[Image: {s}]", .{path});
            defer allocator.free(label);
            try builder.appendSlice(allocator, label);
            continue;
        }

        if (std.mem.eql(u8, content_type, "image")) {
            const url = getOptionalObjectString(entry, "url") orelse continue;
            if (builder.items.len > 0) try builder.appendSlice(allocator, "\n\n");
            const label = try std.fmt.allocPrint(allocator, "[Image: {s}]", .{url});
            defer allocator.free(label);
            try builder.appendSlice(allocator, label);
        }
    }

    return builder.toOwnedSlice(allocator);
}

fn buildImportedFileChangeSummaryAlloc(allocator: std.mem.Allocator, changes: std.json.Value) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);

    if (changes != .array) return allocator.dupe(u8, "");

    for (changes.array.items) |change| {
        const path = getOptionalObjectString(change, "path") orelse continue;
        const additions = countDiffLines(change, '+');
        const deletions = countDiffLines(change, '-');
        if (body.items.len > 0) try body.append(allocator, '\n');
        const line = try std.fmt.allocPrint(allocator, "{s}  +{d} / -{d}", .{
            path,
            additions,
            deletions,
        });
        defer allocator.free(line);
        try body.appendSlice(allocator, line);
    }

    return body.toOwnedSlice(allocator);
}

fn appendNotificationDelta(
    root: std.json.Value,
    allocator: std.mem.Allocator,
    reply: *std.ArrayList(u8),
) !bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "item/agentMessage/delta")) {
        return false;
    }

    const params = getObjectField(root, "params") orelse return true;

    if (findFirstStringByPath(params, &.{ "delta", "text" })) |text| {
        try reply.appendSlice(allocator, text);
        return true;
    }
    if (findFirstStringByPath(params, &.{"delta"})) |text| {
        try reply.appendSlice(allocator, text);
        return true;
    }
    if (findFirstStringByPath(params, &.{ "item", "text" })) |text| {
        try reply.appendSlice(allocator, text);
        return true;
    }
    if (findFirstStringByPath(params, &.{"text"})) |text| {
        try reply.appendSlice(allocator, text);
        return true;
    }

    return true;
}

fn isAgentMessageDeltaNotification(root: std.json.Value) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    return std.mem.eql(u8, method, "item/agentMessage/delta");
}

fn extractAgentMessageDeltaItemId(root: std.json.Value) ?[]const u8 {
    if (!isAgentMessageDeltaNotification(root)) return null;
    const params = getObjectField(root, "params") orelse return null;
    return getOptionalObjectString(params, "itemId") orelse
        getOptionalObjectString(params, "item_id") orelse
        findFirstStringByPath(params, &.{ "item", "id" });
}

fn isNonAgentMessageItemEvent(root: std.json.Value) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "item/started") and !std.mem.eql(u8, method, "item/completed")) return false;
    const params = getObjectField(root, "params") orelse return false;
    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    return !std.mem.eql(u8, item_type, "agentMessage");
}

/// Inserts a paragraph break when Codex starts streaming a distinct
/// `agentMessage` item without an intervening tool/command event, preventing
/// commentary and final-answer segments from gluing together without spaces.
fn maybeInsertAgentMessageSeparator(
    allocator: std.mem.Allocator,
    reply: *std.ArrayList(u8),
    last_item_id: *?[]u8,
    item_id: ?[]const u8,
    had_non_text_item_since_delta: bool,
) !?[]const u8 {
    const current_id = item_id orelse return null;
    var sep: ?[]const u8 = null;
    if (last_item_id.*) |prev_id| {
        if (!std.mem.eql(u8, prev_id, current_id)) {
            if (!had_non_text_item_since_delta and reply.items.len > 0) {
                if (std.mem.endsWith(u8, reply.items, "\n\n")) {
                    sep = null;
                } else if (std.mem.endsWith(u8, reply.items, "\n")) {
                    sep = "\n";
                } else {
                    sep = "\n\n";
                }
            }
            const next_owned = try allocator.dupe(u8, current_id);
            allocator.free(prev_id);
            last_item_id.* = next_owned;
        }
    } else {
        last_item_id.* = try allocator.dupe(u8, current_id);
    }
    if (sep) |value| try reply.appendSlice(allocator, value);
    return sep;
}

fn extractNotificationInputTokens(root: std.json.Value) ?i64 {
    const method = getOptionalObjectString(root, "method") orelse return null;
    const params = getObjectField(root, "params") orelse return null;
    if (std.mem.eql(u8, method, "thread/tokenUsage/updated") or std.mem.eql(u8, method, "turn/completed")) {
        const paths = [_][]const []const u8{
            &.{ "tokenUsage", "last", "inputTokens" },
            &.{ "tokenUsage", "last", "totalTokens" },
            &.{ "tokenUsage", "total", "inputTokens" },
            &.{ "usage", "input_tokens" },
            &.{ "usage", "inputTokens" },
            &.{ "turn", "usage", "input_tokens" },
            &.{ "turn", "usage", "inputTokens" },
        };
        for (paths) |path| {
            var cur = params;
            var ok = true;
            for (path) |key| {
                if (cur != .object) {
                    ok = false;
                    break;
                }
                cur = cur.object.get(key) orelse {
                    ok = false;
                    break;
                };
            }
            if (ok and cur == .integer and cur.integer > 0) return cur.integer;
        }
    }
    return null;
}

const CodexTokenBreakdown = struct {
    input: ?i64 = null,
    cached: ?i64 = null,
    output: ?i64 = null,
    reasoning: ?i64 = null,
};

/// Tracks `thread/tokenUsage/updated` `{total, last}` for one active Codex turn.
///
/// At the first matching update of the turn, `baseline = total - last`; every
/// update then computes `turn = total - baseline` (never summing `last`, because
/// updates may repeat). Foreign `turnId`s (e.g. replayed on resume) are ignored.
const CodexTurnUsageTracker = struct {
    has_baseline: bool = false,
    baseline: CodexTokenBreakdown = .{},

    fn observe(
        self: *CodexTurnUsageTracker,
        root: std.json.Value,
        active_thread_id: []const u8,
        active_turn_id: ?[]const u8,
        request: provider_types.SendPromptRequest,
    ) void {
        const on_usage = request.on_usage orelse return;
        const method = getOptionalObjectString(root, "method") orelse return;
        if (!std.mem.eql(u8, method, "thread/tokenUsage/updated")) return;

        const expected_turn_id = active_turn_id orelse return;
        const params = getObjectField(root, "params") orelse return;
        if (params != .object) return;

        if (getOptionalObjectString(params, "threadId") orelse getOptionalObjectString(params, "thread_id")) |tid| {
            if (active_thread_id.len > 0 and !std.mem.eql(u8, tid, active_thread_id)) return;
        }
        const turn_id = getOptionalObjectString(params, "turnId") orelse getOptionalObjectString(params, "turn_id") orelse return;
        if (!std.mem.eql(u8, turn_id, expected_turn_id)) return;

        const token_usage = getObjectField(params, "tokenUsage") orelse return;
        if (token_usage != .object) return;
        const total_val = getObjectField(token_usage, "total") orelse return;
        if (total_val != .object) return;
        const total = parseCodexTokenBreakdown(total_val);

        if (!self.has_baseline) {
            const last_val = getObjectField(token_usage, "last") orelse return;
            if (last_val != .object) return;
            const last = parseCodexTokenBreakdown(last_val);
            self.baseline = .{
                .input = subNonNeg(total.input, last.input),
                .cached = subNonNeg(total.cached, last.cached),
                .output = subNonNeg(total.output, last.output),
                .reasoning = subNonNeg(total.reasoning, last.reasoning),
            };
            self.has_baseline = true;
        }

        const raw_input = subNonNeg(total.input, self.baseline.input);
        const cached = subNonNeg(total.cached, self.baseline.cached);
        const output = subNonNeg(total.output, self.baseline.output);
        var reasoning = subNonNeg(total.reasoning, self.baseline.reasoning);
        if (reasoning != null and output != null and reasoning.? > output.?) {
            reasoning = null;
        }

        // Codex `inputTokens` includes cached input: subtract cached (null if impossible).
        const uncached_input: ?i64 = if (raw_input != null and cached != null)
            (if (raw_input.? >= cached.?) raw_input.? - cached.? else null)
        else
            raw_input;

        on_usage(request.stream_context, .{
            .mode = .turn_total,
            .model = request.model orelse "",
            .input = uncached_input,
            .output = output,
            .cache_read = cached,
            .cache_write = null,
            .reasoning = reasoning,
            .cost_micros = null,
            .currency = "USD",
            .cost_basis = .unavailable,
            .coverage = .all_models,
        });
    }

    fn parseCodexTokenBreakdown(obj: std.json.Value) CodexTokenBreakdown {
        return .{
            .input = optionalNonNegInt(obj, "inputTokens") orelse optionalNonNegInt(obj, "input_tokens"),
            .cached = optionalNonNegInt(obj, "cachedInputTokens") orelse optionalNonNegInt(obj, "cached_input_tokens"),
            .output = optionalNonNegInt(obj, "outputTokens") orelse optionalNonNegInt(obj, "output_tokens"),
            .reasoning = optionalNonNegInt(obj, "reasoningOutputTokens") orelse optionalNonNegInt(obj, "reasoning_output_tokens"),
        };
    }

    fn optionalNonNegInt(obj: std.json.Value, field: []const u8) ?i64 {
        const val = getObjectField(obj, field) orelse return null;
        return switch (val) {
            .integer => |n| if (n >= 0) n else null,
            else => null,
        };
    }

    fn subNonNeg(a: ?i64, b: ?i64) ?i64 {
        const lhs = a orelse return null;
        const rhs = b orelse return null;
        if (lhs < 0 or rhs < 0 or lhs < rhs) return null;
        return lhs - rhs;
    }
};

fn extractNotificationDelta(root: std.json.Value) ?[]const u8 {
    const method = getOptionalObjectString(root, "method") orelse return null;
    if (!std.mem.eql(u8, method, "item/agentMessage/delta")) {
        return null;
    }

    const params = getObjectField(root, "params") orelse return null;

    return findFirstStringByPath(params, &.{ "delta", "text" }) orelse
        findFirstStringByPath(params, &.{"delta"}) orelse
        findFirstStringByPath(params, &.{ "item", "text" }) orelse
        findFirstStringByPath(params, &.{"text"});
}

fn writeServiceTierOverride(
    stringify: *std.json.Stringify,
    service_tier: ?provider_types.ServiceTier,
) !void {
    const tier = service_tier orelse return;
    try stringify.objectField("serviceTier");
    switch (tier) {
        // Explicit JSON null tells Codex app-server to clear any config.toml or
        // prior-thread service_tier override back to standard speed.
        .standard => try stringify.write(null),
        .fast => try stringify.write("fast"),
        .flex => try stringify.write("flex"),
    }
}

fn emitNotificationEvent(
    self: *Client,
    root: std.json.Value,
    thread_id: []const u8,
    turn_id: ?[]const u8,
    collab_agents: *CollabAgentTracker,
    request: provider_types.SendPromptRequest,
) !void {
    const method = getOptionalObjectString(root, "method") orelse return;

    if (std.mem.eql(u8, method, "error")) {
        _ = try emitErrorNotificationEvent(
            self.allocator,
            root,
            thread_id,
            turn_id,
            request.stream_context,
            request.on_stream_event,
        );
        return;
    }

    const on_stream_event = request.on_stream_event orelse return;

    if (std.mem.eql(u8, method, "item/started") or std.mem.eql(u8, method, "item/completed")) {
        if (try emitCollabAgentItem(collab_agents, root, request.stream_context, on_stream_event)) {
            self.requestCollabChildItemsForItem(collab_agents, root);
            return;
        }
        if (try emitItemEvent(self.allocator, root, request.stream_context, on_stream_event)) {
            return;
        }
        const params = getObjectField(root, "params") orelse getObjectField(root, "item");
        const item = if (params) |value| getObjectField(value, "item") orelse value else null;
        if (item) |value| {
            if (getOptionalObjectString(value, "type")) |item_type| {
                runtime_log.diagnostic("codex.unhandled_item method={s} type={s}", .{ method, item_type });
            }
        }
    }

    if (std.mem.eql(u8, method, "turn/diff/updated")) {
        if (buildDiffSummary(root, .turn_snapshot, request.stream_context, on_stream_event)) {
            return;
        }
    }

    if (std.mem.eql(u8, method, "item/fileChange/outputDelta")) {
        if (buildDiffSummary(root, .incremental, request.stream_context, on_stream_event)) {
            return;
        }
    }

    if (std.mem.indexOf(u8, method, "toolCall") != null or
        std.mem.indexOf(u8, method, "exec") != null or
        std.mem.eql(u8, method, "command/exec"))
    {
        if (extractCommandSummary(root)) |command| {
            on_stream_event(request.stream_context, .{ .message = .{
                .title = "Ran command",
                .body = command,
            } });
            return;
        }

        on_stream_event(request.stream_context, .{ .message = .{
            .title = "Tool call",
            .body = method,
        } });
    }
}

const CodexErrorInfoSummary = struct {
    label: ?[]const u8 = null,
    http_status: ?i64 = null,
};

fn summarizeCodexErrorInfo(value: ?std.json.Value) CodexErrorInfoSummary {
    const info = value orelse return .{};
    switch (info) {
        .string => |name| return .{ .label = friendlyCodexErrorInfoLabel(name) },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const status = if (entry.value_ptr.* == .object)
                    getOptionalObjectInteger(entry.value_ptr.*, "httpStatusCode")
                else
                    null;
                return .{
                    .label = friendlyCodexErrorInfoLabel(entry.key_ptr.*),
                    .http_status = status,
                };
            }
            return .{};
        },
        else => return .{},
    }
}

fn friendlyCodexErrorInfoLabel(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "rateLimitExceeded")) return "Rate limit exceeded";
    if (std.mem.eql(u8, name, "usageLimitExceeded")) return "Usage limit exceeded";
    if (std.mem.eql(u8, name, "serverOverloaded")) return "Server overloaded";
    if (std.mem.eql(u8, name, "contextWindowExceeded")) return "Context window exceeded";
    if (std.mem.eql(u8, name, "sessionBudgetExceeded")) return "Session budget exceeded";
    if (std.mem.eql(u8, name, "apiKeySpendLimitExceeded")) return "API key spend limit exceeded";
    if (std.mem.eql(u8, name, "projectSpendLimitExceeded")) return "Project spend limit exceeded";
    if (std.mem.eql(u8, name, "organizationSpendLimitExceeded")) return "Organization spend limit exceeded";
    if (std.mem.eql(u8, name, "unauthorized")) return "Unauthorized";
    if (std.mem.eql(u8, name, "responseStreamDisconnected")) return "Stream disconnected";
    if (std.mem.eql(u8, name, "responseStreamConnectionFailed")) return "Stream connection failed";
    if (std.mem.eql(u8, name, "httpConnectionFailed")) return "HTTP connection failed";
    if (std.mem.eql(u8, name, "responseTooManyFailedAttempts")) return "Too many failed attempts";
    if (std.mem.eql(u8, name, "internalServerError")) return "Internal server error";
    if (std.mem.eql(u8, name, "other") or name.len == 0) return null;
    return name;
}

/// Surfaces Codex app-server `error` notifications (including transient
/// `willRetry: true` rate-limit / disconnect backoffs) so long retry waits
/// appear in the transcript instead of looking stalled.
fn emitErrorNotificationEvent(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    thread_id: []const u8,
    turn_id: ?[]const u8,
    context: ?*anyopaque,
    on_stream_event: ?*const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "error")) return false;
    const params = getObjectField(root, "params") orelse return false;

    if (getOptionalObjectString(params, "threadId")) |notification_thread_id| {
        if (notification_thread_id.len > 0 and !std.mem.eql(u8, notification_thread_id, thread_id)) return false;
    }
    if (turn_id) |expected_turn_id| {
        if (getOptionalObjectString(params, "turnId")) |notification_turn_id| {
            if (notification_turn_id.len > 0 and !std.mem.eql(u8, notification_turn_id, expected_turn_id)) return false;
        }
    }

    const will_retry = getOptionalObjectBool(params, "willRetry") orelse false;
    const error_obj = getObjectField(params, "error");
    const raw_message = if (error_obj) |obj|
        std.mem.trim(u8, getOptionalObjectString(obj, "message") orelse "", &std.ascii.whitespace)
    else
        "";
    const additional_details = if (error_obj) |obj|
        std.mem.trim(u8, getOptionalObjectString(obj, "additionalDetails") orelse "", &std.ascii.whitespace)
    else
        "";
    const info = summarizeCodexErrorInfo(if (error_obj) |obj| getObjectField(obj, "codexErrorInfo") else null);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    if (raw_message.len > 0) {
        try body.appendSlice(allocator, raw_message);
    } else if (info.label) |label| {
        try body.appendSlice(allocator, label);
    } else {
        try body.appendSlice(
            allocator,
            if (will_retry)
                "Codex encountered a transient error and is retrying."
            else
                "Codex reported an error.",
        );
    }
    if (additional_details.len > 0 and std.mem.indexOf(u8, body.items, additional_details) == null) {
        try body.append(allocator, '\n');
        try body.appendSlice(allocator, additional_details);
    }
    if (info.http_status) |status_code| {
        var code_buf: [24]u8 = undefined;
        const code_text = std.fmt.bufPrint(&code_buf, "{d}", .{status_code}) catch "";
        if (code_text.len > 0 and std.mem.indexOf(u8, body.items, code_text) == null) {
            const suffix = try std.fmt.allocPrint(allocator, " (HTTP {d})", .{status_code});
            defer allocator.free(suffix);
            try body.appendSlice(allocator, suffix);
        }
    } else if (info.label) |label| {
        if (raw_message.len > 0 and std.ascii.findIgnoreCase(body.items, label) == null) {
            try body.appendSlice(allocator, " (");
            try body.appendSlice(allocator, label);
            try body.append(allocator, ')');
        }
    }

    runtime_log.diagnostic(
        "codex.error_notification will_retry={} thread_id={s} message={s}",
        .{ will_retry, thread_id, body.items },
    );
    if (on_stream_event) |callback| {
        callback(context, .{ .message = .{
            .title = if (will_retry) "Codex retrying" else "Codex error",
            .body = body.items,
        } });
    }
    return true;
}

// Long-running items surface as structured tool-call lifecycle updates
// (started -> in_progress, completed -> completed/failed) keyed by the Codex
// item id, so the transcript shows work while it runs instead of staying on
// "Waiting for streamed output..." until each item finishes. Titles stay empty
// for execute/think/search kinds so the shared upsert derives the contract
// authors ("Ran command", "Command failed", "Think", ...) and compact rows.
fn emitItemEvent(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    const params = getObjectField(root, "params") orelse return false;
    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    const started = std.mem.eql(u8, method, "item/started");

    if (std.mem.eql(u8, item_type, "commandExecution")) {
        const command = getOptionalObjectString(item, "command") orelse return false;
        const call_id = getOptionalObjectString(item, "id") orelse "";
        if (started) {
            on_stream_event(context, .{ .tool_call = .{
                .call_id = call_id,
                .title = "",
                .kind = .execute,
                .status = .in_progress,
                .input = command,
            } });
            return true;
        }
        const status = getOptionalObjectString(item, "status") orelse "completed";
        const output = try formatCommandExecutionOutputAlloc(allocator, item);
        defer if (output) |text| allocator.free(text);
        on_stream_event(context, .{ .tool_call = .{
            .call_id = call_id,
            .title = "",
            .kind = .execute,
            .status = toolCallStatusFromCodex(status),
            .input = command,
            .output = output,
        } });
        return true;
    }

    if (std.mem.eql(u8, item_type, "mcpToolCall"))
        return emitMcpToolCallItem(allocator, item, started, context, on_stream_event);

    if (std.mem.eql(u8, item_type, "reasoning")) {
        const call_id = getOptionalObjectString(item, "id") orelse return false;
        // Reasoning surfaces only as a transient "Thinking" liveness row: no
        // summary output is attached, so the shared upsert removes the row
        // again once the terminal status lands.
        on_stream_event(context, .{ .tool_call = .{
            .call_id = call_id,
            .title = "",
            .kind = .think,
            .status = if (started) .in_progress else .completed,
        } });
        return true;
    }

    if (std.mem.eql(u8, item_type, "webSearch")) {
        const call_id = getOptionalObjectString(item, "id") orelse return false;
        const query = getOptionalObjectString(item, "query") orelse "";
        on_stream_event(context, .{ .tool_call = .{
            .call_id = call_id,
            .title = "",
            .kind = .search,
            .status = if (started) .in_progress else .completed,
            .input = if (query.len > 0) query else null,
        } });
        return true;
    }

    if (std.mem.eql(u8, item_type, "fileChange")) {
        const call_id = getOptionalObjectString(item, "id") orelse "";
        const status = getOptionalObjectString(item, "status") orelse if (started) "inProgress" else "completed";
        const changes = getObjectField(item, "changes");
        const input = if (changes) |value|
            try buildImportedFileChangeSummaryAlloc(allocator, value)
        else
            null;
        defer if (input) |text| allocator.free(text);
        on_stream_event(context, .{ .tool_call = .{
            .call_id = call_id,
            .title = "",
            .kind = .edit,
            .status = if (started) .in_progress else toolCallStatusFromCodex(status),
            .input = if (input) |text| if (text.len > 0) text else null else null,
        } });
        // A denied or failed patch changed nothing.
        if (started or toolCallStatusFromCodex(status) != .completed) return true;
        if (buildFileChangeItemSummary(item, context, on_stream_event)) {
            return true;
        }
        return true;
    }

    if (std.mem.eql(u8, item_type, "contextCompaction")) {
        if (!std.mem.eql(u8, method, "item/completed")) return false;
        on_stream_event(context, .{ .message = .{
            .title = "Context compacted",
            .body = "Codex summarized earlier conversation context to make room for the rest of this turn.",
        } });
        return true;
    }

    return false;
}

fn emitMcpToolCallItem(
    allocator: std.mem.Allocator,
    item: std.json.Value,
    started: bool,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    // Input carries the call arguments too so the transcript shows what an
    // orchestrating agent actually sent (e.g. a child chat's prompt).
    const input = try formatMcpToolCallInputAlloc(allocator, item) orelse return false;
    defer allocator.free(input);
    const call_id = getOptionalObjectString(item, "id") orelse "";
    if (started) {
        on_stream_event(context, .{ .tool_call = .{
            .call_id = call_id,
            .title = "",
            .kind = .mcp,
            .status = .in_progress,
            .input = input,
        } });
        return true;
    }

    const status = getOptionalObjectString(item, "status") orelse return false;
    if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "failed")) return true;
    const output = try formatMcpToolCallOutputAlloc(allocator, item);
    defer if (output) |text| allocator.free(text);
    const error_text = if (getObjectField(item, "error")) |error_value|
        getOptionalObjectString(error_value, "message")
    else
        null;
    on_stream_event(context, .{ .tool_call = .{
        .call_id = call_id,
        .title = "",
        .kind = .mcp,
        .status = toolCallStatusFromCodex(status),
        .input = input,
        .output = output,
        .error_text = error_text,
    } });
    return true;
}

fn emitHydratedMcpToolOutputsFromThreadValue(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    turn_id: ?[]const u8,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !usize {
    const thread = getObjectField(root, "thread") orelse return 0;
    const turns = getObjectField(thread, "turns") orelse return 0;
    if (turns != .array or turns.array.items.len == 0) return 0;

    var selected_turn: std.json.Value = turns.array.items[turns.array.items.len - 1];
    if (turn_id) |expected_id| {
        for (turns.array.items) |turn| {
            const candidate_id = getOptionalObjectString(turn, "id") orelse continue;
            if (std.mem.eql(u8, candidate_id, expected_id)) {
                selected_turn = turn;
                break;
            }
        }
    }

    const items = getObjectField(selected_turn, "items") orelse return 0;
    if (items != .array) return 0;

    var emitted: usize = 0;
    for (items.array.items) |item| {
        const item_type = getOptionalObjectString(item, "type") orelse continue;
        if (!std.mem.eql(u8, item_type, "mcpToolCall")) continue;
        if (try emitMcpToolCallItem(allocator, item, false, context, on_stream_event)) emitted += 1;
    }
    return emitted;
}

fn isMcpToolCallNotification(root: std.json.Value) bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    if (!std.mem.eql(u8, method, "item/started") and !std.mem.eql(u8, method, "item/completed")) return false;
    const params = getObjectField(root, "params") orelse return false;
    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    return std.mem.eql(u8, item_type, "mcpToolCall");
}

fn toolCallStatusFromCodex(status: []const u8) provider_types.ToolCallStatus {
    if (std.mem.eql(u8, status, "failed")) return .failed;
    if (std.mem.eql(u8, status, "declined") or std.mem.eql(u8, status, "cancelled")) return .cancelled;
    return .completed;
}

/// The command itself travels in the tool-call `input` field; this collects
/// the remaining execution details for the `output` field.
fn formatCommandExecutionOutputAlloc(allocator: std.mem.Allocator, item: std.json.Value) !?[]u8 {
    const output = getOptionalObjectString(item, "aggregatedOutput") orelse "";
    const cwd = getOptionalObjectString(item, "cwd") orelse "";
    const exit_code = getOptionalObjectInteger(item, "exitCode");
    const duration = getOptionalObjectInteger(item, "durationMs");
    if (output.len == 0 and cwd.len == 0 and exit_code == null and duration == null) return null;
    return try std.fmt.allocPrint(allocator, "CWD: {s}\nExit code: {d}\nDuration ms: {d}\n\n{s}", .{
        cwd, exit_code orelse -1, duration orelse -1, output,
    });
}

fn formatMcpToolCallLabel(buffer: []u8, item: std.json.Value) ?[]const u8 {
    const server = getOptionalObjectString(item, "server") orelse return null;
    const tool = getOptionalObjectString(item, "tool") orelse return null;
    return std.fmt.bufPrint(buffer, "{s}.{s}", .{ server, tool }) catch tool;
}

/// Caps the arguments section of an MCP tool-call input so a huge payload
/// (e.g. a pasted file) cannot bloat the persisted transcript row.
const MCP_TOOL_ARGUMENTS_LIMIT: usize = 16 * 1024;
/// String arguments at least this long (or multiline) render as a block.
const MCP_TOOL_ARGUMENT_BLOCK_MIN_LEN: usize = 80;

/// Tool-call input for an MCP item: `server.tool` on the first line (the
/// card header keys off it), then the call arguments. Returns null when the
/// item has no server/tool; returns the bare label when there are no
/// arguments.
fn formatMcpToolCallInputAlloc(allocator: std.mem.Allocator, item: std.json.Value) !?[]u8 {
    var label_buf: [512]u8 = undefined;
    const label = formatMcpToolCallLabel(&label_buf, item) orelse return null;

    const arguments = getObjectField(item, "arguments") orelse return try allocator.dupe(u8, label);
    var args_writer: std.Io.Writer.Allocating = .init(allocator);
    defer args_writer.deinit();
    try writeMcpToolArguments(&args_writer.writer, arguments);
    const args_text = std.mem.trim(u8, args_writer.written(), &std.ascii.whitespace);
    if (args_text.len == 0) return try allocator.dupe(u8, label);

    if (args_text.len <= MCP_TOOL_ARGUMENTS_LIMIT)
        return try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ label, args_text });

    var end: usize = MCP_TOOL_ARGUMENTS_LIMIT;
    while (end > 0 and args_text[end] & 0xC0 == 0x80) end -= 1;
    return try std.fmt.allocPrint(allocator, "{s}\n{s}\n… [arguments truncated: {d} of {d} bytes shown]", .{
        label,
        args_text[0..end],
        end,
        args_text.len,
    });
}

/// Pretty JSON, except objects carrying long/multiline string values render
/// one `key: value` per line with those strings as indented text blocks so
/// prompts stay readable. Indenting also keeps a `\n\nOutput:\n`-looking line
/// inside a prompt from being parsed as the card's next body section.
fn writeMcpToolArguments(writer: *std.Io.Writer, arguments: std.json.Value) !void {
    switch (arguments) {
        .null => return,
        .string => |text| return writeMcpIndentedBlock(writer, text),
        .object => |object| {
            if (object.count() == 0) return;
            if (!hasMcpBlockStringArgument(object)) return writeMcpPrettyJson(writer, arguments);
            var first = true;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (!first) try writer.writeAll("\n");
                first = false;
                const value = entry.value_ptr.*;
                if (value == .string and isMcpBlockString(value.string)) {
                    try writer.print("{s}:\n", .{entry.key_ptr.*});
                    try writeMcpIndentedBlock(writer, value.string);
                    continue;
                }
                try writer.print("{s}: ", .{entry.key_ptr.*});
                var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
                try tool_json.write(&stringify, value);
            }
        },
        else => return writeMcpPrettyJson(writer, arguments),
    }
}

fn writeMcpPrettyJson(writer: *std.Io.Writer, value: std.json.Value) !void {
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try tool_json.write(&stringify, value);
}

fn hasMcpBlockStringArgument(object: std.json.ObjectMap) bool {
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const value = entry.value_ptr.*;
        if (value == .string and isMcpBlockString(value.string)) return true;
    }
    return false;
}

fn isMcpBlockString(text: []const u8) bool {
    return text.len >= MCP_TOOL_ARGUMENT_BLOCK_MIN_LEN or std.mem.indexOfScalar(u8, text, '\n') != null;
}

/// Writes `text` with every non-empty line indented two spaces; blank lines
/// stay empty so copies do not pick up trailing whitespace.
fn writeMcpIndentedBlock(writer: *std.Io.Writer, text_raw: []const u8) !void {
    const text = std.mem.trimEnd(u8, text_raw, &std.ascii.whitespace);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line_raw| {
        if (!first) try writer.writeAll("\n");
        first = false;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        try writer.print("  {s}", .{line});
    }
}

/// Extracts readable MCP text results while retaining structured-only data.
fn formatMcpToolCallOutputAlloc(allocator: std.mem.Allocator, item: std.json.Value) !?[]u8 {
    const result = getObjectField(item, "result") orelse return null;
    if (result == .null) return null;

    if (getObjectField(result, "content")) |content| {
        if (content == .array) {
            var writer: std.Io.Writer.Allocating = .init(allocator);
            errdefer writer.deinit();
            var wrote = false;
            for (content.array.items) |content_item| {
                const text = getOptionalObjectString(content_item, "text") orelse continue;
                if (text.len == 0) continue;
                if (wrote) try writer.writer.writeAll("\n");
                try writer.writer.writeAll(text);
                wrote = true;
            }
            if (wrote) return try writer.toOwnedSlice();
            writer.deinit();
        }
    }

    if (getObjectField(result, "structuredContent")) |structured| {
        if (structured != .null) return try stringifyAlloc(allocator, structured);
    }
    return try stringifyAlloc(allocator, result);
}

fn firstReceiverThreadId(item: std.json.Value) ?[]const u8 {
    const field = getObjectField(item, "receiverThreadIds") orelse getObjectField(item, "receiver_thread_ids") orelse return null;
    if (field != .array or field.array.items.len == 0) return null;
    return stringValue(field.array.items[0]);
}

fn collabAgentCallId(item: std.json.Value) []const u8 {
    return firstReceiverThreadId(item) orelse
        getOptionalObjectString(item, "id") orelse
        "";
}

fn collabAgentStatus(item: std.json.Value, started: bool) provider_types.ToolCallStatus {
    if (started) return .in_progress;
    const status = getOptionalObjectString(item, "status") orelse return .completed;
    if (std.mem.eql(u8, status, "inProgress") or std.mem.eql(u8, status, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, status, "failed")) return .failed;
    if (std.mem.eql(u8, status, "interrupted")) return .cancelled;
    return .completed;
}

/// Routes the collab-agent item types, which need the child-thread routing
/// table that plain items never touch.
fn emitCollabAgentItem(
    collab_agents: *CollabAgentTracker,
    root: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    const params = getObjectField(root, "params") orelse return false;
    const item = getObjectField(params, "item") orelse return false;
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    const started = std.mem.eql(u8, method, "item/started");

    if (std.mem.eql(u8, item_type, "collabAgentToolCall"))
        return emitCollabAgentToolCallItem(collab_agents, item, started, context, on_stream_event);

    if (std.mem.eql(u8, item_type, "subAgentActivity"))
        return emitSubAgentActivityItem(collab_agents, item, context, on_stream_event);

    return false;
}

fn emitCollabAgentToolCallItem(
    collab_agents: *CollabAgentTracker,
    item: std.json.Value,
    started: bool,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    const tool = getOptionalObjectString(item, "tool") orelse "";
    const call_id = collabAgentCallId(item);
    if (call_id.len == 0) return false;
    // Every collab tool names the child threads it targets. Track them before
    // the child's own items start arriving on the shared connection.
    try trackCollabReceivers(collab_agents, item, call_id);

    // Spawn/resume are child-agent lifecycle. Wait/send/list are parent
    // orchestration around an already-visible child and would duplicate rows;
    // only their hand-back matters, as the child's answer to the parent.
    const is_child_lifecycle = std.mem.eql(u8, tool, "spawnAgent") or
        std.mem.eql(u8, tool, "resumeAgent") or
        tool.len == 0;
    if (!is_child_lifecycle) {
        if (started) return true;
        // `wait` carries no receiver thread, so there is no card to update and
        // no id that would not mint a stray one.
        if (firstReceiverThreadId(item) == null) return true;
        const report = collabAgentReportText(item) orelse return true;
        on_stream_event(context, .{
            .tool_call = .{
                .call_id = call_id,
                .title = "",
                .kind = .subagent,
                // A null status leaves the card's own lifecycle status untouched.
                .status = null,
                .output = report,
            },
        });
        return true;
    }

    const prompt = getOptionalObjectString(item, "prompt");
    const model = getOptionalObjectString(item, "model");
    const input = if (prompt) |text|
        text
    else if (model) |text|
        text
    else
        tool;
    const error_text = if (getObjectField(item, "error")) |error_value|
        getOptionalObjectString(error_value, "message")
    else
        null;
    on_stream_event(context, .{
        .tool_call = .{
            .call_id = call_id,
            .title = if (prompt) |text| text else "Codex subagent",
            .kind = .subagent,
            .status = collabAgentStatus(item, started),
            .input = if (input.len > 0) input else null,
            // The subagent pane reads its final "Child agent" bubble from the
            // card output; fall back to the last message the child streamed.
            .output = if (started) null else collabAgentReportText(item) orelse collab_agents.lastText(call_id),
            .error_text = error_text,
        },
    });
    return true;
}

fn emitSubAgentActivityItem(
    collab_agents: *CollabAgentTracker,
    item: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !bool {
    const call_id = getOptionalObjectString(item, "agentThreadId") orelse
        getOptionalObjectString(item, "id") orelse
        return false;
    const kind = getOptionalObjectString(item, "kind") orelse "";
    const finished = std.mem.eql(u8, kind, "completed") or std.mem.eql(u8, kind, "interrupted");
    const status: provider_types.ToolCallStatus = if (std.mem.eql(u8, kind, "completed"))
        .completed
    else if (std.mem.eql(u8, kind, "interrupted"))
        .cancelled
    else
        .in_progress;
    const path = getOptionalObjectString(item, "agentPath") orelse "Codex subagent";
    // Activity for a tracked child updates a card the collab tool call already
    // filled in; its prompt input and streamed transcript must survive.
    const tracked = collab_agents.lookup(call_id) != null;
    if (getOptionalObjectString(item, "agentThreadId")) |thread_id| {
        try collab_agents.track(thread_id, call_id);
    }
    on_stream_event(context, .{ .tool_call = .{
        .call_id = call_id,
        .title = path,
        .kind = .subagent,
        .status = status,
        .input = if (tracked) null else path,
        .output = if (finished) collab_agents.lastText(call_id) else null,
    } });
    return true;
}

/// Server requests of threads that may be another chat's, while Codex is asked
/// for the thread's parents.
const UnplacedRequests = struct {
    const Item = struct { message: []u8, read_id: u64 };

    allocator: std.mem.Allocator,
    /// False for a slash command, which decides by itself.
    asks_a_person: bool = true,
    items: std.ArrayList(Item) = .empty,

    fn deinit(self: *UnplacedRequests) void {
        for (self.items.items) |item| self.allocator.free(item.message);
        self.items.deinit(self.allocator);
    }

    fn indexOf(self: *const UnplacedRequests, read_id: u64) ?usize {
        for (self.items.items, 0..) |item, index| if (item.read_id == read_id) return index;
        return null;
    }

    /// Whether a turn answers a request nobody can place. A turn with somebody to
    /// ask does, or the chat that waits for it would hang. Verde never approves one
    /// by itself.
    fn mayAnswer(self: *const UnplacedRequests, kind: ServerRequestKind, request: provider_types.SendPromptRequest) bool {
        const person = self.asks_a_person and request.on_approval_request != null;
        return switch (kind) {
            .command_approval, .file_change_approval, .permissions_approval => person and !shouldAutoApproveRequest(request),
            .mcp_elicitation => person,
            // Verde can't do these, so it says so.
            .dynamic_tool, .unsupported => true,
        };
    }
};

/// `root` is the answer to `thread/read`.
fn threadParent(root: std.json.Value) codex_agents.Parent {
    const result = getObjectField(root, "result") orelse return .unknown;
    return codex_agents.parentOf(getObjectField(result, "thread") orelse return .unknown);
}

/// Collab children run as their own app-server threads, which this connection
/// is not subscribed to: their items arrive only when the server does tag them
/// with the child `threadId`, otherwise they must be read back per thread. The
/// tracker maps each child thread to the parent subagent call, remembers which
/// of its items already reached the card, and keeps one read in flight.
const CollabAgentTracker = struct {
    const Child = struct {
        parent_call_id: []const u8,
        /// Last message the child completed, used as the parent card output
        /// when the collab tool call reports no final text of its own.
        last_text: ?[]u8 = null,
        /// Item ids already streamed, mapped to whether their terminal entry
        /// was written, so live events and item reads never duplicate a row.
        emitted: std.StringHashMapUnmanaged(bool) = .empty,
        /// In-flight `thread/read` request id for this child, if any.
        pending_read_id: ?u64 = null,
    };

    allocator: std.mem.Allocator,
    /// What the turn runs at, and its children with it.
    level: ?access_level.Level = null,
    children: std.StringHashMapUnmanaged(Child) = .empty,

    fn deinit(self: *CollabAgentTracker) void {
        var entries = self.children.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.parent_call_id);
            if (entry.value_ptr.last_text) |text| self.allocator.free(text);
            var emitted = entry.value_ptr.emitted.iterator();
            while (emitted.next()) |emitted_entry| self.allocator.free(emitted_entry.key_ptr.*);
            entry.value_ptr.emitted.deinit(self.allocator);
        }
        self.children.deinit(self.allocator);
    }

    fn track(self: *CollabAgentTracker, child_thread_id: []const u8, parent_call_id: []const u8) !void {
        if (child_thread_id.len == 0 or parent_call_id.len == 0) return;
        if (self.children.contains(child_thread_id)) return;
        if (self.level) |level| try noteConversation(child_thread_id, level);
        const key = try self.allocator.dupe(u8, child_thread_id);
        errdefer self.allocator.free(key);
        const call_id = try self.allocator.dupe(u8, parent_call_id);
        errdefer self.allocator.free(call_id);
        try self.children.put(self.allocator, key, .{ .parent_call_id = call_id });
    }

    fn lookup(self: *CollabAgentTracker, thread_id: []const u8) ?*Child {
        return self.children.getPtr(thread_id);
    }

    fn lastText(self: *CollabAgentTracker, thread_id: []const u8) ?[]const u8 {
        const child = self.children.getPtr(thread_id) orelse return null;
        return child.last_text;
    }

    fn rememberText(self: *CollabAgentTracker, thread_id: []const u8, text: []const u8) !void {
        const child = self.children.getPtr(thread_id) orelse return;
        const owned = try self.allocator.dupe(u8, text);
        if (child.last_text) |previous| self.allocator.free(previous);
        child.last_text = owned;
    }

    /// Records that `item_id` reached the card. Returns false when this stage
    /// was already streamed, so the caller drops the duplicate entry.
    fn markEmitted(self: *CollabAgentTracker, thread_id: []const u8, item_id: []const u8, terminal: bool) !bool {
        const child = self.children.getPtr(thread_id) orelse return false;
        if (child.emitted.getPtr(item_id)) |stage| {
            if (stage.* or !terminal) return false;
            stage.* = true;
            return true;
        }
        const key = try self.allocator.dupe(u8, item_id);
        errdefer self.allocator.free(key);
        try child.emitted.put(self.allocator, key, terminal);
        return true;
    }

    fn sawItem(self: *CollabAgentTracker, thread_id: []const u8, item_id: []const u8) bool {
        const child = self.children.getPtr(thread_id) orelse return false;
        return child.emitted.contains(item_id);
    }

    fn threadForPendingRead(self: *CollabAgentTracker, request_id: u64) ?[]const u8 {
        var entries = self.children.iterator();
        while (entries.next()) |entry| {
            const pending = entry.value_ptr.pending_read_id orelse continue;
            if (pending == request_id) return entry.key_ptr.*;
        }
        return null;
    }
};

fn trackCollabReceivers(collab_agents: *CollabAgentTracker, item: std.json.Value, parent_call_id: []const u8) !void {
    if (getOptionalObjectString(item, "agentThreadId")) |thread_id| {
        try collab_agents.track(thread_id, parent_call_id);
    }
    const field = getObjectField(item, "receiverThreadIds") orelse
        getObjectField(item, "receiver_thread_ids") orelse
        return;
    if (field != .array) return;
    for (field.array.items) |entry| {
        const thread_id = stringValue(entry) orelse continue;
        try collab_agents.track(thread_id, parent_call_id);
    }
}

/// The app-server labels a collab hand-back differently across versions and
/// tools; accept the first field carrying text so the parent card keeps a real
/// `Output:` section for the subagent pane.
fn collabAgentReportText(item: std.json.Value) ?[]const u8 {
    const keys = [_][]const u8{ "output", "result", "response", "finalResponse", "report", "lastAgentMessage" };
    for (keys) |key| {
        const value = getObjectField(item, key) orelse continue;
        if (value == .string) {
            if (value.string.len > 0) return value.string;
            continue;
        }
        if (value != .object) continue;
        for ([_][]const u8{ "text", "message", "content", "output" }) |nested| {
            const text = getOptionalObjectString(value, nested) orelse continue;
            if (text.len > 0) return text;
        }
    }
    return null;
}

// Child tool output is display-only context inside the parent card, and the
// card is persisted with the chat; cap one noisy command from bloating it.
const CHILD_TRANSCRIPT_OUTPUT_LIMIT = 4000;

/// Returns true when the notification belongs to a tracked collab child
/// thread. Those items stream into the parent subagent card's transcript and
/// must never reach the parent transcript or its reply text.
fn emitCollabChildNotification(
    allocator: std.mem.Allocator,
    collab_agents: *CollabAgentTracker,
    root: std.json.Value,
    request: provider_types.SendPromptRequest,
) !bool {
    const method = getOptionalObjectString(root, "method") orelse return false;
    const params = getObjectField(root, "params") orelse return false;
    const thread_id = getOptionalObjectString(params, "threadId") orelse return false;
    const child = collab_agents.lookup(thread_id) orelse return false;
    // The tracker owns this slice for the whole turn, so it survives the map
    // insertions a nested collab item may trigger below.
    const parent_call_id = child.parent_call_id;
    const on_stream_event = request.on_stream_event orelse return true;

    if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
        const delta = extractNotificationDelta(root) orelse return true;
        on_stream_event(request.stream_context, .{ .tool_call = .{
            .call_id = parent_call_id,
            .title = "",
            .kind = .subagent,
            .status = null,
            .transcript_delta = delta,
        } });
        return true;
    }

    if (!std.mem.eql(u8, method, "item/started") and !std.mem.eql(u8, method, "item/completed")) return true;
    const item = getObjectField(params, "item") orelse return true;
    const started = std.mem.eql(u8, method, "item/started");
    const item_id = getOptionalObjectString(item, "id") orelse "";
    // An item read may already have streamed this stage from the child thread.
    if (item_id.len > 0 and !try collab_agents.markEmitted(thread_id, item_id, !started)) return true;

    var entries: std.Io.Writer.Allocating = .init(allocator);
    defer entries.deinit();
    if (!try writeChildTranscriptEntry(allocator, collab_agents, thread_id, parent_call_id, item, started, &entries.writer)) return true;

    const chunk = entries.written();
    if (chunk.len == 0) return true;
    on_stream_event(request.stream_context, .{
        .tool_call = .{
            .call_id = parent_call_id,
            .title = "",
            .kind = .subagent,
            // A null status keeps the parent card on its own lifecycle status.
            .status = null,
            .transcript = chunk,
        },
    });
    return true;
}

/// Streams the items a `thread/read` returned for a child thread. Items the
/// live notifications already covered are skipped, and an item seen only as
/// started contributes just its terminal entry.
fn emitCollabChildThreadItems(
    allocator: std.mem.Allocator,
    collab_agents: *CollabAgentTracker,
    thread_id: []const u8,
    result: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) !void {
    const child = collab_agents.lookup(thread_id) orelse return;
    const parent_call_id = child.parent_call_id;
    const thread = getObjectField(result, "thread") orelse return;
    const turns = getObjectField(thread, "turns") orelse return;
    if (turns != .array) return;

    var entries: std.Io.Writer.Allocating = .init(allocator);
    defer entries.deinit();

    for (turns.array.items) |turn| {
        const items = getObjectField(turn, "items") orelse continue;
        if (items != .array) continue;
        for (items.array.items) |item| {
            const item_id = getOptionalObjectString(item, "id") orelse continue;
            const saw_start = collab_agents.sawItem(thread_id, item_id);
            if (!try collab_agents.markEmitted(thread_id, item_id, true)) continue;
            // A read only ever returns settled items, so both entries of an
            // unseen tool call are written in one go.
            if (!saw_start) _ = try writeChildTranscriptEntry(allocator, collab_agents, thread_id, parent_call_id, item, true, &entries.writer);
            _ = try writeChildTranscriptEntry(allocator, collab_agents, thread_id, parent_call_id, item, false, &entries.writer);
        }
    }

    const chunk = entries.written();
    if (chunk.len == 0) return;
    on_stream_event(context, .{ .tool_call = .{
        .call_id = parent_call_id,
        .title = "",
        .kind = .subagent,
        .status = null,
        .transcript = chunk,
    } });
}

/// Maps one child-thread item to JSON-Lines transcript entries. Returns false
/// for item types the pane has no row for (reasoning, todo lists, ...).
fn writeChildTranscriptEntry(
    allocator: std.mem.Allocator,
    collab_agents: *CollabAgentTracker,
    thread_id: []const u8,
    parent_call_id: []const u8,
    item: std.json.Value,
    started: bool,
    writer: *std.Io.Writer,
) !bool {
    const item_type = getOptionalObjectString(item, "type") orelse return false;
    const call_id = getOptionalObjectString(item, "id") orelse "";

    if (std.mem.eql(u8, item_type, "agentMessage")) {
        if (started) return false;
        const text = getOptionalObjectString(item, "text") orelse return false;
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return false;
        try collab_agents.rememberText(thread_id, text);
        try writeChildTextEntry(writer, text);
        return true;
    }

    if (std.mem.eql(u8, item_type, "commandExecution")) {
        const command = getOptionalObjectString(item, "command") orelse return false;
        if (started) {
            try writeChildToolUseEntry(writer, call_id, "execute", "", command);
            return true;
        }
        const status = getOptionalObjectString(item, "status") orelse "completed";
        const output = try formatCommandExecutionOutputAlloc(allocator, item);
        defer if (output) |text| allocator.free(text);
        try writeChildToolResultEntry(allocator, writer, call_id, isFailedCodexStatus(status), output orelse "");
        return true;
    }

    if (std.mem.eql(u8, item_type, "fileChange")) {
        const changes = getObjectField(item, "changes");
        const summary = if (changes) |value| try buildImportedFileChangeSummaryAlloc(allocator, value) else null;
        defer if (summary) |text| allocator.free(text);
        if (started) {
            try writeChildToolUseEntry(writer, call_id, "edit", "", summary orelse "");
            return true;
        }
        const status = getOptionalObjectString(item, "status") orelse "completed";
        try writeChildToolResultEntry(allocator, writer, call_id, isFailedCodexStatus(status), summary orelse "");
        return true;
    }

    if (std.mem.eql(u8, item_type, "mcpToolCall")) {
        var label_buf: [512]u8 = undefined;
        const label = formatMcpToolCallLabel(&label_buf, item) orelse return false;
        if (started) {
            const arguments = if (getObjectField(item, "arguments")) |value| try stringifyAlloc(allocator, value) else null;
            defer if (arguments) |text| allocator.free(text);
            try writeChildToolUseEntry(writer, call_id, "mcp", label, arguments orelse "");
            return true;
        }
        const status = getOptionalObjectString(item, "status") orelse "completed";
        const output = try formatMcpToolCallOutputAlloc(allocator, item);
        defer if (output) |text| allocator.free(text);
        try writeChildToolResultEntry(allocator, writer, call_id, isFailedCodexStatus(status), output orelse "");
        return true;
    }

    if (std.mem.eql(u8, item_type, "webSearch")) {
        const query = getOptionalObjectString(item, "query") orelse "";
        if (started) {
            try writeChildToolUseEntry(writer, call_id, "search", "Web search", query);
            return true;
        }
        try writeChildToolResultEntry(allocator, writer, call_id, false, query);
        return true;
    }

    // A child that spawns its own agent keeps streaming into the same card:
    // route the grandchild's thread there too instead of losing its items.
    if (std.mem.eql(u8, item_type, "collabAgentToolCall")) {
        const child_call_id = collabAgentCallId(item);
        if (child_call_id.len == 0) return false;
        try trackCollabReceivers(collab_agents, item, parent_call_id);
        const prompt = getOptionalObjectString(item, "prompt") orelse "";
        if (started) {
            try writeChildToolUseEntry(writer, child_call_id, "subagent", prompt, prompt);
            return true;
        }
        const report = collabAgentReportText(item) orelse collab_agents.lastText(child_call_id) orelse "";
        try writeChildToolResultEntry(allocator, writer, child_call_id, false, report);
        return true;
    }

    return false;
}

fn isFailedCodexStatus(status: []const u8) bool {
    return toolCallStatusFromCodex(status) == .failed;
}

fn writeChildTextEntry(writer: *std.Io.Writer, text: []const u8) !void {
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("text");
    try stringify.objectField("text");
    try stringify.write(text);
    try stringify.endObject();
    try writer.writeAll("\n");
}

fn writeChildToolUseEntry(
    writer: *std.Io.Writer,
    call_id: []const u8,
    kind: []const u8,
    title: []const u8,
    input: []const u8,
) !void {
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("tool_use");
    try stringify.objectField("id");
    try stringify.write(call_id);
    try stringify.objectField("kind");
    try stringify.write(kind);
    try stringify.objectField("title");
    try stringify.write(title);
    try stringify.objectField("input");
    try stringify.write(input);
    try stringify.endObject();
    try writer.writeAll("\n");
}

fn writeChildToolResultEntry(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    call_id: []const u8,
    is_error: bool,
    output: []const u8,
) !void {
    const capped = try truncateChildOutputAlloc(allocator, output);
    defer if (capped) |text| allocator.free(text);
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("tool_result");
    try stringify.objectField("id");
    try stringify.write(call_id);
    try stringify.objectField("is_error");
    try stringify.write(is_error);
    try stringify.objectField("output");
    try stringify.write(capped orelse output);
    try stringify.endObject();
    try writer.writeAll("\n");
}

/// Returns null when `text` already fits. Truncation stops on a UTF-8
/// boundary so the entry stays valid JSON.
fn truncateChildOutputAlloc(allocator: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (text.len <= CHILD_TRANSCRIPT_OUTPUT_LIMIT) return null;
    var end: usize = CHILD_TRANSCRIPT_OUTPUT_LIMIT;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return try std.fmt.allocPrint(allocator, "{s}\n… ({d} more characters)", .{ text[0..end], text.len - end });
}

/// The item an approval is about, which is the call id of its transcript row.
fn approvalItemId(params: std.json.Value) []const u8 {
    return getOptionalObjectString(params, "itemId") orelse getOptionalObjectString(params, "callId") orelse "";
}

const ApprovalSort = enum { command, file_change, permissions };

fn handleApprovalRequest(self: *Client, sort: ApprovalSort, root: std.json.Value, request_id: std.json.Value, request: provider_types.SendPromptRequest) !void {
    const params = getObjectField(root, "params") orelse std.json.Value.null;
    const decision: provider_types.ApprovalDecision = if (shouldAutoApproveRequest(request))
        .approve
    else if (request.on_approval_request != null) blk: {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const details = switch (sort) {
            .command => try codex_approval.command(arena, params, request.cwd),
            .file_change => try codex_approval.fileChange(arena, params, request.cwd, &self.file_changes),
            .permissions => try codex_approval.permissions(arena, params, request.cwd),
        };
        const row: provider_types.ToolCallUpdate = .{
            .call_id = approvalItemId(params),
            .title = "",
            .kind = if (sort == .command) .execute else .edit,
            .input = details.command,
        };
        // More access is no call of its own.
        break :blk try askPerson(self, request_id, request, details, if (sort == .permissions) null else row);
    } else .deny;

    if (decision == .approve and sort != .file_change) if (getOptionalObjectString(params, "threadId")) |conversation| codex_commands.noteAnswer(conversation);
    // Codex takes any other answer to this one as a no.
    if (sort == .permissions) return respondToServerRequest(request_id, self, codex_approval.grant(params, decision));
    try respondToServerRequest(request_id, self, .{
        .decision = approvalDecisionString(decision),
    });
}

fn askPerson(self: *Client, request_id: std.json.Value, request: provider_types.SendPromptRequest, details: provider_types.ApprovalDetails, tool: ?provider_types.ToolCallUpdate) !provider_types.ApprovalDecision {
    const callback = request.on_approval_request orelse return .deny;
    const call_id = try serverRequestApprovalIdAlloc(self.allocator, request_id);
    defer self.allocator.free(call_id);
    return callback(request.stream_context, .{ .call_id = call_id, .details = details, .tool = tool });
}

fn handleMcpElicitationRequest(
    self: *Client,
    root: std.json.Value,
    request_id: std.json.Value,
    request: provider_types.SendPromptRequest,
) !void {
    const params = getObjectField(root, "params") orelse .null;
    const elicitation = getObjectField(params, "request") orelse params;
    const mode = getOptionalObjectString(elicitation, "mode") orelse "form";
    const message = getOptionalObjectString(elicitation, "message") orelse "Codex requested additional input.";
    const server_name = getOptionalObjectString(params, "serverName") orelse "MCP server";

    // Verde currently supports the binary confirmation subset of form
    // elicitations. Structured forms must be declined because accepting them
    // without schema-valid content would terminate the turn with a protocol
    // error in app-server.
    if (!std.mem.eql(u8, mode, "form") and !std.mem.eql(u8, mode, "openai/form")) {
        try respondMcpElicitation(request_id, self, .deny);
        return;
    }
    const schema = getObjectField(elicitation, "requestedSchema") orelse .null;
    if (!mcpElicitationAllowsEmptyContent(schema)) {
        if (request.on_stream_event) |on_stream_event| {
            on_stream_event(request.stream_context, .{ .message = .{
                .title = "Input request unsupported",
                .body = message,
            } });
        }
        try respondMcpElicitation(request_id, self, .deny);
        return;
    }

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const decision = try askPerson(self, request_id, request, try codex_approval.elicitation(arena_state.allocator(), params, server_name, getOptionalObjectString(elicitation, "message")), null);
    try respondMcpElicitation(request_id, self, decision);
}

fn serverRequestApprovalIdAlloc(allocator: std.mem.Allocator, request_id: std.json.Value) ![]u8 {
    return switch (request_id) {
        .integer => |value| std.fmt.allocPrint(allocator, "rpc-int:{d}", .{value}),
        .string => |value| std.fmt.allocPrint(allocator, "rpc-string:{s}", .{value}),
        else => error.InvalidServerRequestId,
    };
}

fn mcpElicitationAllowsEmptyContent(schema: std.json.Value) bool {
    if (schema == .null) return true;
    if (schema != .object) return false;
    const required = schema.object.get("required") orelse return true;
    return required == .array and required.array.items.len == 0;
}

fn respondMcpElicitation(
    request_id: std.json.Value,
    self: *Client,
    decision: provider_types.ApprovalDecision,
) !void {
    switch (decision) {
        .approve => try respondToServerRequest(request_id, self, .{
            .action = "accept",
            .content = .{},
            ._meta = @as(?u8, null),
        }),
        .deny => try respondToServerRequest(request_id, self, .{
            .action = "decline",
            .content = @as(?u8, null),
            ._meta = @as(?u8, null),
        }),
    }
}

fn handleDynamicToolCallRequest(
    self: *Client,
    root: std.json.Value,
    request_id: std.json.Value,
    request: provider_types.SendPromptRequest,
) !void {
    const params = getObjectField(root, "params") orelse .null;
    const tool = getOptionalObjectString(params, "tool") orelse "unknown";
    const message = try std.fmt.allocPrint(
        self.allocator,
        "Verde cannot execute client-hosted Codex tool `{s}`. Continue without it or use built-in Codex tools instead.",
        .{tool},
    );
    defer self.allocator.free(message);

    if (request.on_stream_event) |on_stream_event| {
        on_stream_event(request.stream_context, .{ .message = .{
            .title = "Tool unavailable",
            .body = message,
        } });
    }

    const payload = try dynamicToolFailurePayloadAlloc(self.allocator, request_id, message);
    defer self.allocator.free(payload);
    try self.writeTextMessage(payload);
}

fn handleUnsupportedServerRequest(
    self: *Client,
    method: []const u8,
    request_id: std.json.Value,
    request: provider_types.SendPromptRequest,
) !void {
    const message = try std.fmt.allocPrint(self.allocator, "Unsupported Codex app-server request: {s}", .{method});
    defer self.allocator.free(message);
    runtime_log.diagnostic("Codex server request unsupported method={s}", .{method});

    if (request.on_stream_event) |on_stream_event| {
        on_stream_event(request.stream_context, .{ .message = .{
            .title = "Codex request unsupported",
            .body = message,
        } });
    }

    try respondServerError(request_id, self, JSON_RPC_METHOD_NOT_FOUND, message);
}

fn dynamicToolFailurePayloadAlloc(allocator: std.mem.Allocator, request_id: std.json.Value, message: []const u8) ![]u8 {
    const ContentItem = struct {
        type: []const u8,
        text: []const u8,
    };
    const content_items = [_]ContentItem{.{
        .type = "inputText",
        .text = message,
    }};
    return stringifyAlloc(allocator, .{
        .id = request_id,
        .result = .{
            .success = false,
            .contentItems = &content_items,
        },
    });
}

fn respondToServerRequest(request_id: std.json.Value, self: *Client, result: anytype) !void {
    const payload = try stringifyAlloc(self.allocator, .{
        .id = request_id,
        .result = result,
    });
    defer self.allocator.free(payload);
    try self.writeTextMessage(payload);
}

fn serverErrorPayloadAlloc(allocator: std.mem.Allocator, request_id: std.json.Value, code: i64, message: []const u8) ![]u8 {
    return stringifyAlloc(allocator, .{
        .id = request_id,
        .@"error" = .{
            .code = code,
            .message = message,
        },
    });
}

fn respondServerError(request_id: std.json.Value, self: *Client, code: i64, message: []const u8) !void {
    const payload = try serverErrorPayloadAlloc(self.allocator, request_id, code, message);
    defer self.allocator.free(payload);
    try self.writeTextMessage(payload);
}

fn buildDiffSummary(
    root: std.json.Value,
    scope: provider_types.StreamDiffScope,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) bool {
    const params = getObjectField(root, "params") orelse return false;
    var files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer files.deinit(std.heap.page_allocator);

    if (!appendDiffFiles(params, &files)) return false;
    on_stream_event(context, .{ .diff = .{
        .files = files.items,
        .scope = scope,
    } });
    return true;
}

fn buildFileChangeItemSummary(
    item: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) bool {
    const changes = getObjectField(item, "changes") orelse return false;
    var files: std.ArrayList(provider_types.StreamDiffFile) = .empty;
    defer files.deinit(std.heap.page_allocator);

    if (!appendDiffFiles(changes, &files)) return false;
    on_stream_event(context, .{ .diff = .{
        .files = files.items,
    } });
    return true;
}

fn appendDiffFiles(value: std.json.Value, files: *std.ArrayList(provider_types.StreamDiffFile)) bool {
    switch (value) {
        .object => |obj| {
            if (extractPathFromValue(value)) |path| {
                const additions = findFirstIntegerByField(value, "additions") orelse
                    findFirstIntegerByField(value, "addedLines") orelse
                    findFirstIntegerByField(value, "added") orelse
                    countDiffLines(value, '+');
                const deletions = findFirstIntegerByField(value, "deletions") orelse
                    findFirstIntegerByField(value, "removedLines") orelse
                    findFirstIntegerByField(value, "removed") orelse
                    countDiffLines(value, '-');
                const patch = findFirstStringByField(value, "diff") orelse
                    findFirstStringByField(value, "patch");

                appendOrReplaceDiffFile(files, .{
                    .path = path,
                    .additions = additions,
                    .deletions = deletions,
                    .patch = patch,
                }) catch return false;
            }

            var found = false;
            var it = obj.iterator();
            while (it.next()) |entry| {
                found = appendDiffFiles(entry.value_ptr.*, files) or found;
            }
            return found or extractPathFromValue(value) != null;
        },
        .array => |arr| {
            var found = false;
            for (arr.items) |item| {
                found = appendDiffFiles(item, files) or found;
            }
            return found;
        },
        else => return false,
    }
}

fn appendOrReplaceDiffFile(
    files: *std.ArrayList(provider_types.StreamDiffFile),
    next: provider_types.StreamDiffFile,
) !void {
    for (files.items) |*existing| {
        if (!std.mem.eql(u8, existing.path, next.path)) continue;

        existing.additions = next.additions;
        existing.deletions = next.deletions;
        existing.patch = next.patch;
        return;
    }

    try files.append(std.heap.page_allocator, next);
}

fn appendChangedFiles(value: std.json.Value, lines: *std.ArrayList(u8)) bool {
    switch (value) {
        .object => |obj| {
            if (obj.get("path")) |path_value| {
                if (stringValue(path_value)) |path| {
                    appendChangedFileLine(lines, path, value);
                    return true;
                }
            }
            if (obj.get("filePath")) |path_value| {
                if (stringValue(path_value)) |path| {
                    appendChangedFileLine(lines, path, value);
                    return true;
                }
            }

            var found = false;
            var it = obj.iterator();
            while (it.next()) |entry| {
                found = appendChangedFiles(entry.value_ptr.*, lines) or found;
            }
            return found;
        },
        .array => |arr| {
            var found = false;
            for (arr.items) |item| {
                found = appendChangedFiles(item, lines) or found;
            }
            return found;
        },
        else => return false,
    }
}

fn appendChangedFileLine(lines: *std.ArrayList(u8), path: []const u8, value: std.json.Value) void {
    const additions = findFirstIntegerByField(value, "additions") orelse
        findFirstIntegerByField(value, "addedLines") orelse
        findFirstIntegerByField(value, "added") orelse
        countDiffLines(value, '+');
    const deletions = findFirstIntegerByField(value, "deletions") orelse
        findFirstIntegerByField(value, "removedLines") orelse
        findFirstIntegerByField(value, "removed") orelse
        countDiffLines(value, '-');

    if (lines.items.len > 0) {
        lines.append(std.heap.page_allocator, '\n') catch return;
    }
    const line = std.fmt.allocPrint(std.heap.page_allocator, "{s}  +{d} / -{d}", .{ path, additions, deletions }) catch return;
    defer std.heap.page_allocator.free(line);
    lines.appendSlice(std.heap.page_allocator, line) catch return;
}

fn extractPathFromValue(value: std.json.Value) ?[]const u8 {
    if (getObjectField(value, "path")) |path_value| {
        if (stringValue(path_value)) |path| return path;
    }
    if (getObjectField(value, "filePath")) |path_value| {
        if (stringValue(path_value)) |path| return path;
    }
    return null;
}

fn extractCommandSummary(root: std.json.Value) ?[]const u8 {
    const params = getObjectField(root, "params") orelse return null;
    return findFirstStringByField(params, "command") orelse
        findFirstStringByField(params, "rawInput") orelse
        findFirstStringByField(params, "cmd") orelse
        findFirstStringByField(params, "commandLine");
}

const TurnTerminalState = enum {
    completed,
    failed,
    interrupted,
};

fn extractTurnIdFromStartResponse(root: std.json.Value) ?[]const u8 {
    const result = getObjectField(root, "result") orelse return null;
    const turn = getObjectField(result, "turn") orelse return null;
    return getOptionalObjectString(turn, "id");
}

fn extractTurnIdFromStartedNotification(root: std.json.Value, thread_id: []const u8) ?[]const u8 {
    const method = getOptionalObjectString(root, "method") orelse return null;
    if (!std.mem.eql(u8, method, "turn/started")) return null;

    const params = getObjectField(root, "params") orelse return null;
    const notification_thread_id = getOptionalObjectString(params, "threadId") orelse return null;
    if (!std.mem.eql(u8, notification_thread_id, thread_id)) return null;

    const turn = getObjectField(params, "turn") orelse return null;
    return getOptionalObjectString(turn, "id");
}

test "only a user's Stop lets a Codex turn read on, and only briefly" {
    const Stop = struct {
        fn yes(_: ?*anyopaque) bool {
            return true;
        }
        fn no(_: ?*anyopaque) bool {
            return false;
        }
    };
    var grace: StopGrace = .{};
    var request: provider_types.SendPromptRequest = .{ .prompt = "", .on_should_stop = Stop.yes, .on_user_stop = Stop.no };
    try std.testing.expect(readWaitShouldStop(.{ .request = request, .stop_grace = &grace }));
    request.on_user_stop = Stop.yes;
    try std.testing.expect(readWaitShouldStop(.{ .request = request }));
    try std.testing.expect(!readWaitShouldStop(.{ .request = request, .stop_grace = &grace }));
    try std.testing.expect(!grace.over(grace.since_ns.? + StopGrace.LIMIT_NS - 1));
    try std.testing.expect(grace.over(grace.since_ns.? + StopGrace.LIMIT_NS));
}

fn detectTurnTerminalState(root: std.json.Value, thread_id: []const u8, turn_id: ?[]const u8) ?TurnTerminalState {
    const method = getOptionalObjectString(root, "method") orelse return null;
    const params = getObjectField(root, "params") orelse return null;

    if (std.mem.eql(u8, method, "turn/completed")) {
        const notification_thread_id = getOptionalObjectString(params, "threadId") orelse return null;
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return null;

        const turn = getObjectField(params, "turn") orelse return null;
        if (turn_id) |expected_turn_id| {
            const completed_turn_id = getOptionalObjectString(turn, "id") orelse return null;
            if (!std.mem.eql(u8, completed_turn_id, expected_turn_id)) return null;
        }

        const status = getOptionalObjectString(turn, "status") orelse return .completed;
        if (std.mem.eql(u8, status, "completed")) return .completed;
        if (std.mem.eql(u8, status, "failed")) return .failed;
        if (std.mem.eql(u8, status, "interrupted")) return .interrupted;
        return null;
    }

    if (std.mem.eql(u8, method, "thread/status/changed")) {
        const notification_thread_id = getOptionalObjectString(params, "threadId") orelse return null;
        if (!std.mem.eql(u8, notification_thread_id, thread_id)) return null;

        const status = getObjectField(params, "status") orelse return null;
        const type_name = getOptionalObjectString(status, "type") orelse return null;
        if (std.mem.eql(u8, type_name, "idle")) return .completed;
    }

    return null;
}

fn extractTurnFailureMessage(root: std.json.Value) ?[]const u8 {
    const params = getObjectField(root, "params") orelse return null;
    const turn = getObjectField(params, "turn") orelse return null;
    const error_value = getObjectField(turn, "error") orelse return null;
    return getOptionalObjectString(error_value, "message");
}

fn emitTurnFailure(root: std.json.Value, request: provider_types.SendPromptRequest) void {
    const on_failure = request.on_failure orelse return;
    const message = extractTurnFailureMessage(root) orelse return;
    on_failure(request.stream_context, message);
}

fn findFirstStringByPath(value: std.json.Value, fields: []const []const u8) ?[]const u8 {
    var current = value;
    for (fields) |field| {
        current = getObjectField(current, field) orelse return null;
    }
    return stringValue(current);
}

fn findFirstStringByField(value: std.json.Value, field: []const u8) ?[]const u8 {
    switch (value) {
        .object => |obj| {
            if (obj.get(field)) |candidate| {
                if (stringValue(candidate)) |text| return text;
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (findFirstStringByField(entry.value_ptr.*, field)) |text| return text;
            }
            return null;
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (findFirstStringByField(item, field)) |text| return text;
            }
            return null;
        },
        else => return null,
    }
}

fn findFirstIntegerByField(value: std.json.Value, field: []const u8) ?i64 {
    switch (value) {
        .object => |obj| {
            if (obj.get(field)) |candidate| {
                switch (candidate) {
                    .integer => |number| return number,
                    else => {},
                }
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (findFirstIntegerByField(entry.value_ptr.*, field)) |number| return number;
            }
            return null;
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (findFirstIntegerByField(item, field)) |number| return number;
            }
            return null;
        },
        else => return null,
    }
}

fn countDiffLines(value: std.json.Value, prefix: u8) i64 {
    const diff = findFirstStringByField(value, "diff") orelse return 0;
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

fn approvalPolicyString(value: provider_types.ApprovalPolicy) []const u8 {
    return switch (value) {
        .on_request => "on-request",
        .never => "never",
    };
}

fn shouldAutoApproveRequest(request: provider_types.SendPromptRequest) bool {
    return (request.approval_policy orelse .on_request) == .never;
}

/// An organization's rules can refuse full access too, but that isn't about who
/// answers.
fn requestRefusal(rpc_error: std.json.Value, request: ?provider_types.SendPromptRequest) (codex_reviewer.Refusal || error{CodexRpcFailed}) {
    if (request) |value| if (shouldAutoApproveRequest(value)) return error.CodexRpcFailed;
    return codex_reviewer.refusedFor(getOptionalObjectString(rpc_error, "message") orelse "") orelse error.CodexRpcFailed;
}

fn sandboxModeString(value: provider_types.SandboxMode) []const u8 {
    return switch (value) {
        .workspace_write => "workspace-write",
        .danger_full_access => "danger-full-access",
    };
}

/// A supervised chat promises that a person is asked, so Verde names them every
/// time.
fn writePersonReviews(stringify: *std.json.Stringify) !void {
    try stringify.objectField("approvalsReviewer");
    try stringify.write("user");
}

/// A thread keeps writable folders its settings once gave it, whatever the
/// policy says, unless this replaces them. The policy names the workspace's.
/// `temp` is among them because /review may not get the policy.
fn writeWorkspaceRoots(stringify: *std.json.Stringify, cwd: []const u8, temp: ?[]const u8) !void {
    try stringify.objectField("runtimeWorkspaceRoots");
    try writeFolders(stringify, cwd, &.{}, temp);
}

fn writeFolders(stringify: *std.json.Stringify, cwd: ?[]const u8, folders: []const []const u8, temp: ?[]const u8) !void {
    try stringify.beginArray();
    if (cwd) |folder| try stringify.write(folder);
    for (folders) |folder| if (cwd == null or !std.mem.eql(u8, folder, cwd.?)) try stringify.write(folder);
    if (temp) |path| try stringify.write(path);
    try stringify.endArray();
}

fn writeTurnPolicyOverrides(
    stringify: *std.json.Stringify,
    request: provider_types.SendPromptRequest,
    temp: ?[]const u8,
) !void {
    if (!shouldAutoApproveRequest(request)) try writePersonReviews(stringify);
    if (request.approval_policy) |approval_policy| {
        try stringify.objectField("approvalPolicy");
        try stringify.write(approvalPolicyString(approval_policy));
    }
    if (!shouldAutoApproveRequest(request)) if (request.cwd) |cwd| try writeWorkspaceRoots(stringify, cwd, temp);
    if (request.sandbox_mode) |sandbox_mode| {
        // thread/start accepts the legacy string-valued `sandbox`, while
        // turn/start requires a SandboxPolicy object. Sending it on every turn
        // keeps resumed threads aligned with Verde's current access picker.
        try stringify.objectField("sandboxPolicy");
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write(if (request.mid_task_reply) "readOnly" else switch (sandbox_mode) {
            .workspace_write => "workspaceWrite",
            .danger_full_access => "dangerFullAccess",
        });
        if (!request.mid_task_reply and sandbox_mode == .workspace_write) {
            try stringify.objectField("writableRoots");
            try writeFolders(stringify, null, request.workspace_roots, temp);
            // Other programs use the temp folders too, so a supervised chat
            // asks before it writes there. Codex would include them.
            for ([_][]const u8{ "excludeSlashTmp", "excludeTmpdirEnvVar" }) |name| {
                try stringify.objectField(name);
                try stringify.write(true);
            }
        }
        try stringify.endObject();
    }
}

test "turn policy overrides preserve supervised and full access on resumed threads" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        approval_policy: provider_types.ApprovalPolicy,
        sandbox_mode: provider_types.SandboxMode,
        expected_approval: []const u8,
        expected_sandbox_type: []const u8,
    }{
        .{ .approval_policy = .on_request, .sandbox_mode = .workspace_write, .expected_approval = "on-request", .expected_sandbox_type = "workspaceWrite" },
        .{ .approval_policy = .never, .sandbox_mode = .danger_full_access, .expected_approval = "never", .expected_sandbox_type = "dangerFullAccess" },
    };

    for (cases) |case| {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
        try stringify.beginObject();
        try writeTurnPolicyOverrides(&stringify, .{
            .prompt = "hi",
            .approval_policy = case.approval_policy,
            .sandbox_mode = case.sandbox_mode,
            .workspace_roots = &.{ "/work/app", "/work/api" },
        }, null);
        try stringify.endObject();
        const payload = try writer.toOwnedSlice();
        defer allocator.free(payload);

        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.expected_approval, parsed.value.object.get("approvalPolicy").?.string);
        try std.testing.expectEqual(case.approval_policy == .on_request, parsed.value.object.get("approvalsReviewer") != null);
        const policy = parsed.value.object.get("sandboxPolicy").?.object;
        if (case.sandbox_mode == .workspace_write) {
            const roots = policy.get("writableRoots").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), roots.len);
            try std.testing.expectEqualStrings("/work/api", roots[1].string);
            try std.testing.expect(policy.get("excludeSlashTmp").?.bool and policy.get("excludeTmpdirEnvVar").?.bool);
        } else try std.testing.expectEqual(@as(usize, 1), policy.count());
        try std.testing.expectEqualStrings(
            case.expected_sandbox_type,
            parsed.value.object.get("sandboxPolicy").?.object.get("type").?.string,
        );
    }
}

test "a supervised Codex chat names the person who answers approvals" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { request: provider_types.SendPromptRequest, person: bool }{
        .{ .request = .{ .prompt = "hi", .approval_policy = .on_request, .sandbox_mode = .workspace_write }, .person = true },
        .{ .request = .{ .prompt = "hi", .approval_policy = .on_request, .sandbox_mode = .workspace_write, .mid_task_reply = true }, .person = true },
        // Verde asks here too (`shouldAutoApproveRequest`).
        .{ .request = .{ .prompt = "hi" }, .person = true },
        .{ .request = .{ .prompt = "hi", .approval_policy = .never, .sandbox_mode = .danger_full_access }, .person = false },
    };
    for (cases) |case| {
        const start = try Client.buildThreadStartPayloadAlloc(allocator, 1, case.request, null, null, null);
        defer allocator.free(start);
        const turn = try Client.buildTurnStartPayloadAlloc(allocator, 2, "thr-1", case.request, null);
        defer allocator.free(turn);
        for ([_][]const u8{ start, turn }) |payload| {
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
            defer parsed.deinit();
            const params = parsed.value.object.get("params").?.object;
            const reviewer = params.get("approvalsReviewer");
            try std.testing.expectEqualStrings(if (case.person) "user" else "", if (reviewer) |value| value.string else "");
            // With a wider one, Codex would note that it trusts the folder.
            if (params.get("sandbox")) |sandbox| try std.testing.expectEqualStrings(if (case.person) "read-only" else "danger-full-access", sandbox.string);
        }
    }

    var plan: ThreadResume = .{ .service_tier = .fast, .person_reviews = true };
    const asks = try Client.buildThreadResumePayloadAlloc(allocator, 3, "thr-1", &plan, null);
    defer allocator.free(asks);
    try std.testing.expect(std.mem.indexOf(u8, asks, "\"approvalsReviewer\":\"user\"") != null);
    // A chat with something running must not be loaded anew.
    plan.leaveLoaded();
    const left = try Client.buildThreadResumePayloadAlloc(allocator, 4, "thr-1", &plan, null);
    defer allocator.free(left);
    try std.testing.expect(std.mem.indexOf(u8, left, "approvalsReviewer") == null);
    try std.testing.expect(std.mem.indexOf(u8, left, "serviceTier") == null);
}

fn approvalDecisionString(value: provider_types.ApprovalDecision) []const u8 {
    return switch (value) {
        .approve => "accept",
        .deny => "decline",
    };
}

const TestFailureCapture = struct {
    message: ?[]const u8 = null,

    fn handle(context: ?*anyopaque, message: []const u8) void {
        const self: *TestFailureCapture = @ptrCast(@alignCast(context orelse return));
        self.message = message;
    }
};

const TestStreamEventCapture = struct {
    title: ?[]const u8 = null,
    body: ?[]const u8 = null,
    message_count: usize = 0,
    title_storage: [128]u8 = undefined,
    body_storage: [1024]u8 = undefined,
    tool_call_count: usize = 0,
    tool_call_id: ?[]const u8 = null,
    tool_kind: ?provider_types.ToolCallKind = null,
    tool_status: ?provider_types.ToolCallStatus = null,
    tool_input: ?[]const u8 = null,
    tool_output: ?[]const u8 = null,
    transcript_storage: [4096]u8 = undefined,
    transcript_len: usize = 0,
    transcript_delta_storage: [512]u8 = undefined,
    transcript_delta_len: usize = 0,
    diff_count: usize = 0,
    diff_path: ?[]const u8 = null,
    diff_patch: ?[]const u8 = null,
    diff_scope: ?provider_types.StreamDiffScope = null,
    tool_call_id_storage: [128]u8 = undefined,
    tool_input_storage: [1024]u8 = undefined,
    tool_output_storage: [1024]u8 = undefined,
    diff_path_storage: [512]u8 = undefined,
    diff_patch_storage: [2048]u8 = undefined,

    fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
        const self: *TestStreamEventCapture = @ptrCast(@alignCast(context orelse return));
        switch (event) {
            .message => |message| {
                const title_len = @min(message.title.len, self.title_storage.len);
                const body_len = @min(message.body.len, self.body_storage.len);
                @memcpy(self.title_storage[0..title_len], message.title[0..title_len]);
                @memcpy(self.body_storage[0..body_len], message.body[0..body_len]);
                self.title = self.title_storage[0..title_len];
                self.body = self.body_storage[0..body_len];
                self.message_count += 1;
            },
            .tool_call => |tool_call| {
                const id_len = @min(tool_call.call_id.len, self.tool_call_id_storage.len);
                @memcpy(self.tool_call_id_storage[0..id_len], tool_call.call_id[0..id_len]);
                self.tool_call_id = self.tool_call_id_storage[0..id_len];
                self.tool_kind = tool_call.kind;
                self.tool_status = tool_call.status;
                if (tool_call.input) |input| {
                    const input_len = @min(input.len, self.tool_input_storage.len);
                    @memcpy(self.tool_input_storage[0..input_len], input[0..input_len]);
                    self.tool_input = self.tool_input_storage[0..input_len];
                } else {
                    self.tool_input = null;
                }
                if (tool_call.output) |output| {
                    const output_len = @min(output.len, self.tool_output_storage.len);
                    @memcpy(self.tool_output_storage[0..output_len], output[0..output_len]);
                    self.tool_output = self.tool_output_storage[0..output_len];
                } else {
                    self.tool_output = null;
                }
                // Transcript chunks are append-only, exactly as consumers merge them.
                if (tool_call.transcript) |chunk| {
                    const room = self.transcript_storage.len - self.transcript_len;
                    const len = @min(chunk.len, room);
                    @memcpy(self.transcript_storage[self.transcript_len..][0..len], chunk[0..len]);
                    self.transcript_len += len;
                }
                if (tool_call.transcript_delta) |chunk| {
                    const room = self.transcript_delta_storage.len - self.transcript_delta_len;
                    const len = @min(chunk.len, room);
                    @memcpy(self.transcript_delta_storage[self.transcript_delta_len..][0..len], chunk[0..len]);
                    self.transcript_delta_len += len;
                }
                self.tool_call_count += 1;
            },
            .diff => |diff| {
                if (diff.files.len == 0) return;
                self.diff_scope = diff.scope;
                const file = diff.files[0];
                const path_len = @min(file.path.len, self.diff_path_storage.len);
                @memcpy(self.diff_path_storage[0..path_len], file.path[0..path_len]);
                self.diff_path = self.diff_path_storage[0..path_len];
                if (file.patch) |patch| {
                    const patch_len = @min(patch.len, self.diff_patch_storage.len);
                    @memcpy(self.diff_patch_storage[0..patch_len], patch[0..patch_len]);
                    self.diff_patch = self.diff_patch_storage[0..patch_len];
                }
                self.diff_count += 1;
            },
            .supervised_notice => {},
        }
    }

    fn transcript(self: *const TestStreamEventCapture) []const u8 {
        return self.transcript_storage[0..self.transcript_len];
    }

    fn transcriptDelta(self: *const TestStreamEventCapture) []const u8 {
        return self.transcript_delta_storage[0..self.transcript_delta_len];
    }
};

test "turn start input de-duplicates the legacy image against the full list" {
    const allocator = std.testing.allocator;
    const images = [_]provider_types.ImageAttachment{
        .{ .path = "/tmp/first.png" },
        .{ .path = "/tmp/second.jpg" },
    };
    const cases = [_]struct {
        request: provider_types.SendPromptRequest,
        expected_items: usize,
        first_image_path: []const u8,
    }{
        // Legacy image mirrors images[0]: it must serialize exactly once.
        .{
            .request = .{ .prompt = "compare", .image = .{ .path = "/tmp/first.png" }, .images = &images },
            .expected_items = 3,
            .first_image_path = "/tmp/first.png",
        },
        // Distinct legacy image is preserved ahead of the full list.
        .{
            .request = .{ .prompt = "compare", .image = .{ .path = "/tmp/solo.png" }, .images = &images },
            .expected_items = 4,
            .first_image_path = "/tmp/solo.png",
        },
        // Single legacy-only attachment still serializes.
        .{
            .request = .{ .prompt = "compare", .image = .{ .path = "/tmp/solo.png" }, .images = &.{} },
            .expected_items = 2,
            .first_image_path = "/tmp/solo.png",
        },
    };
    for (cases) |case| {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
        try stringify.beginArray();
        try writeTurnStartInputItems(&stringify, case.request);
        try stringify.endArray();
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, writer.written(), .{});
        defer parsed.deinit();
        const items = parsed.value.array.items;
        try std.testing.expectEqual(case.expected_items, items.len);
        try std.testing.expectEqualStrings("text", items[0].object.get("type").?.string);
        try std.testing.expectEqualStrings(case.first_image_path, items[1].object.get("path").?.string);
        for (items[1..]) |item| {
            try std.testing.expectEqualStrings("localImage", item.object.get("type").?.string);
        }
        // No path may appear twice regardless of the legacy/list overlap.
        for (items[1..], 1..) |item, index| {
            for (items[index + 1 ..]) |later| {
                try std.testing.expect(!std.mem.eql(u8, item.object.get("path").?.string, later.object.get("path").?.string));
            }
        }
    }
}

test "turn steer mismatch extracts the server active turn id" {
    try std.testing.expectEqualStrings(
        "turn-current",
        extractActualTurnIdFromSteerMismatch("expected active turn id `turn-stale` but found `turn-current`").?,
    );
    try std.testing.expect(extractActualTurnIdFromSteerMismatch("no active turn to steer") == null);
    try std.testing.expect(extractActualTurnIdFromSteerMismatch("expected active turn id `old` but found ``") == null);
}

test "confirmedShellCommand requires explicit confirmation" {
    try std.testing.expect(confirmedShellCommand("git status") == null);
    try std.testing.expect(confirmedShellCommand("confirm") == null);
    try std.testing.expect(confirmedShellCommand("confirmed git status") == null);
    try std.testing.expectEqualStrings("git status --short", confirmedShellCommand(" confirm git status --short ").?);
}

test "dynamic tool server request returns a failure result instead of hanging" {
    const allocator = std.testing.allocator;
    const request_json =
        \\{
        \\  "id": "server-request-1",
        \\  "method": "item/tool/call",
        \\  "params": {
        \\    "threadId": "thread-123",
        \\    "turnId": "turn-456",
        \\    "callId": "call-789",
        \\    "tool": "exec",
        \\    "arguments": {}
        \\  }
        \\}
    ;

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, request_json, .{});
    defer parsed.deinit();

    const method = getOptionalObjectString(parsed.value, "method").?;
    try std.testing.expectEqual(ServerRequestKind.dynamic_tool, serverRequestKind(method));
    const request_id = parseServerRequestId(parsed.value).?;
    const payload = try dynamicToolFailurePayloadAlloc(allocator, request_id, "Tool unavailable.");
    defer allocator.free(payload);
    try std.testing.expectEqualStrings(
        "{\"id\":\"server-request-1\",\"result\":{\"success\":false,\"contentItems\":[{\"type\":\"inputText\",\"text\":\"Tool unavailable.\"}]}}",
        payload,
    );
}

test "MCP elicitation only accepts content-free schemas" {
    const allocator = std.testing.allocator;
    var empty_schema = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"type":"object","properties":{}}
    , .{});
    defer empty_schema.deinit();
    try std.testing.expect(mcpElicitationAllowsEmptyContent(empty_schema.value));

    var required_schema = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}
    , .{});
    defer required_schema.deinit();
    try std.testing.expect(!mcpElicitationAllowsEmptyContent(required_schema.value));
}

test "detectTurnTerminalState matches turn completion status for the started turn" {
    const allocator = std.testing.allocator;
    const json =
        \\{
        \\  "method": "turn/completed",
        \\  "params": {
        \\    "threadId": "thread-123",
        \\    "turn": {
        \\      "id": "turn-456",
        \\      "status": "failed",
        \\      "items": [],
        \\      "error": { "message": "boom", "codexErrorInfo": null, "additionalDetails": null }
        \\    }
        \\  }
        \\}
    ;

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    const terminal = detectTurnTerminalState(parsed.value, "thread-123", "turn-456");
    try std.testing.expectEqual(TurnTerminalState.failed, terminal.?);
    try std.testing.expectEqual(@as(?TurnTerminalState, null), detectTurnTerminalState(parsed.value, "thread-123", "other-turn"));
    try std.testing.expectEqualStrings("boom", extractTurnFailureMessage(parsed.value).?);

    var capture: TestFailureCapture = .{};
    emitTurnFailure(parsed.value, .{
        .prompt = "test",
        .stream_context = &capture,
        .on_failure = TestFailureCapture.handle,
    });
    try std.testing.expectEqualStrings("boom", capture.message.?);
}

test "command execution emits lifecycle tool call updates" {
    const allocator = std.testing.allocator;
    const started_json =
        \\{
        \\  "method": "item/started",
        \\  "params": {
        \\    "item": {
        \\      "id": "command-1",
        \\      "type": "commandExecution",
        \\      "command": "git status",
        \\      "status": "inProgress"
        \\    }
        \\  }
        \\}
    ;
    var started = try std.json.parseFromSlice(std.json.Value, allocator, started_json, .{});
    defer started.deinit();

    var capture: TestStreamEventCapture = .{};
    try std.testing.expect(try emitItemEvent(allocator, started.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 0), capture.message_count);
    try std.testing.expectEqual(@as(usize, 1), capture.tool_call_count);
    try std.testing.expectEqualStrings("command-1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.execute, capture.tool_kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.in_progress, capture.tool_status.?);
    try std.testing.expectEqualStrings("git status", capture.tool_input.?);

    const completed_json =
        \\{
        \\  "method": "item/completed",
        \\  "params": {
        \\    "item": {
        \\      "id": "command-1",
        \\      "type": "commandExecution",
        \\      "command": "git status",
        \\      "status": "completed",
        \\      "aggregatedOutput": "clean tree",
        \\      "exitCode": 0
        \\    }
        \\  }
        \\}
    ;
    var completed = try std.json.parseFromSlice(std.json.Value, allocator, completed_json, .{});
    defer completed.deinit();

    try std.testing.expect(try emitItemEvent(allocator, completed.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 0), capture.message_count);
    try std.testing.expectEqual(@as(usize, 2), capture.tool_call_count);
    try std.testing.expectEqualStrings("command-1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.tool_status.?);
    try std.testing.expectEqualStrings("git status", capture.tool_input.?);
    try std.testing.expect(std.mem.indexOf(u8, capture.tool_output.?, "clean tree") != null);
}

test "a file change that was declined or failed changed nothing" {
    for ([_][]const u8{ "declined", "failed" }) |status| {
        const payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"method\":\"item/completed\",\"params\":{{\"item\":{{\"id\":\"p\",\"type\":\"fileChange\",\"status\":\"{s}\",\"changes\":[{{\"path\":\"/w/a\",\"kind\":{{\"type\":\"update\"}},\"diff\":\"@@ -1 +1 @@\\n-old\\n+new\\n\"}}]}}}}}}", .{status});
        defer std.testing.allocator.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        defer parsed.deinit();
        var capture: TestStreamEventCapture = .{};
        try std.testing.expect(try emitItemEvent(std.testing.allocator, parsed.value, &capture, TestStreamEventCapture.handle));
        try std.testing.expectEqual(@as(usize, 1), capture.tool_call_count);
        try std.testing.expectEqual(@as(usize, 0), capture.diff_count);

        // Read back from Codex's own history.
        var messages: std.ArrayList(provider_types.ChatMessage) = .empty;
        defer {
            for (messages.items) |message| {
                std.testing.allocator.free(message.author);
                std.testing.allocator.free(message.body);
            }
            messages.deinit(std.testing.allocator);
        }
        try appendImportedMessagesForItem(std.testing.allocator, getObjectField(getObjectField(parsed.value, "params").?, "item").?, &messages);
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, status, "declined")) "Edit denied" else "Edit", messages.items[0].author);
    }
}

test "a Codex approval names the item it decides about" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"id\":1,\"params\":{\"itemId\":\"item-3\",\"command\":\"rm a\"}}", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("item-3", approvalItemId(getObjectField(parsed.value, "params").?));
}

test "file change items emit edit lifecycle and diff events" {
    const payload =
        \\{
        \\  "method": "item/completed",
        \\  "params": {
        \\    "item": {
        \\      "id": "call_apply_patch_1",
        \\      "type": "fileChange",
        \\      "status": "completed",
        \\      "changes": [{
        \\        "path": "/work/test.ts",
        \\        "kind": {"type": "update"},
        \\        "diff": "@@ -1 +1 @@\n-old\n+new\n"
        \\      }]
        \\    }
        \\  }
        \\}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();

    var capture: TestStreamEventCapture = .{};
    try std.testing.expect(try emitItemEvent(std.testing.allocator, parsed.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 1), capture.tool_call_count);
    try std.testing.expectEqualStrings("call_apply_patch_1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.edit, capture.tool_kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.tool_status.?);
    try std.testing.expect(std.mem.indexOf(u8, capture.tool_input.?, "/work/test.ts") != null);
    try std.testing.expectEqual(@as(usize, 1), capture.diff_count);
    try std.testing.expectEqualStrings("/work/test.ts", capture.diff_path.?);
    try std.testing.expect(std.mem.indexOf(u8, capture.diff_patch.?, "+new") != null);
}

test "very deep MCP arguments and results are shortened" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try tool_json.nestedAlloc(arena, 300, "{\"a\":[", "]}");
    // Alone, as pretty JSON; beside a long text, one line for each argument.
    for ([_][]const u8{ "", "\"text\":\"one\\ntwo\"," }) |beside| {
        const payload = try arena.print(
            \\{{"type":"mcpToolCall","id":"m","server":"files","tool":"edit","arguments":{{{s}"data":{s}}},"result":{{"structuredContent":{s}}}}}
        , .{ beside, deep, deep });
        const item = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{});
        const input = (try formatMcpToolCallInputAlloc(arena, item)).?;
        try std.testing.expect(std.mem.startsWith(u8, input, "files.edit\n"));
        try std.testing.expect(std.mem.indexOf(u8, input, "\"…\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, (try formatMcpToolCallOutputAlloc(arena, item)).?, "\"…\"") != null);

        // The same call by an agent of the agent.
        var agents: CollabAgentTracker = .{ .allocator = std.testing.allocator };
        defer agents.deinit();
        var entry: std.Io.Writer.Allocating = .init(arena);
        try std.testing.expect(try writeChildTranscriptEntry(arena, &agents, "child", "parent", item, true, &entry.writer));
        try std.testing.expect(std.mem.indexOf(u8, entry.written(), "…") != null);
    }
    // A result that is neither text nor structured is written as a whole.
    const other = try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.print("{{\"result\":{{\"other\":{s}}}}}", .{deep}), .{});
    try std.testing.expect(std.mem.indexOf(u8, (try formatMcpToolCallOutputAlloc(arena, other)).?, "\"…\"") != null);
}

test "MCP calls emit lifecycle tool call updates" {
    const allocator = std.testing.allocator;
    const started_json =
        \\{
        \\  "method": "item/started",
        \\  "params": {
        \\    "item": {
        \\      "id": "mcp-1",
        \\      "type": "mcpToolCall",
        \\      "server": "verde",
        \\      "tool": "capture_browser_screenshot",
        \\      "status": "inProgress"
        \\    }
        \\  }
        \\}
    ;
    var started = try std.json.parseFromSlice(std.json.Value, allocator, started_json, .{});
    defer started.deinit();

    var capture: TestStreamEventCapture = .{};
    try std.testing.expect(try emitItemEvent(allocator, started.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 0), capture.message_count);
    try std.testing.expectEqual(@as(usize, 1), capture.tool_call_count);
    try std.testing.expectEqual(provider_types.ToolCallKind.mcp, capture.tool_kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.in_progress, capture.tool_status.?);
    try std.testing.expectEqualStrings("verde.capture_browser_screenshot", capture.tool_input.?);

    const completed_json =
        \\{
        \\  "method": "item/completed",
        \\  "params": {
        \\    "item": {
        \\      "id": "mcp-1",
        \\      "type": "mcpToolCall",
        \\      "server": "verde",
        \\      "tool": "capture_browser_screenshot",
        \\      "status": "completed",
        \\      "result": {
        \\        "content": [
        \\          { "type": "text", "text": "{\"ok\":true,\"items\":[1,2]}" }
        \\        ]
        \\      }
        \\    }
        \\  }
        \\}
    ;
    var completed = try std.json.parseFromSlice(std.json.Value, allocator, completed_json, .{});
    defer completed.deinit();

    try std.testing.expect(try emitItemEvent(allocator, completed.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 2), capture.tool_call_count);
    try std.testing.expectEqualStrings("mcp-1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.tool_status.?);
    try std.testing.expectEqualStrings("verde.capture_browser_screenshot", capture.tool_input.?);
    try std.testing.expectEqualStrings("{\"ok\":true,\"items\":[1,2]}", capture.tool_output.?);

    const failed_json =
        \\{
        \\  "method": "item/completed",
        \\  "params": {
        \\    "item": {
        \\      "id": "mcp-2",
        \\      "type": "mcpToolCall",
        \\      "server": "blender",
        \\      "tool": "execute_blender_code",
        \\      "status": "failed"
        \\    }
        \\  }
        \\}
    ;
    var failed = try std.json.parseFromSlice(std.json.Value, allocator, failed_json, .{});
    defer failed.deinit();

    try std.testing.expect(try emitItemEvent(allocator, failed.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 3), capture.tool_call_count);
    try std.testing.expectEqualStrings("mcp-2", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.failed, capture.tool_status.?);
    try std.testing.expectEqualStrings("blender.execute_blender_code", capture.tool_input.?);
}

test "collab agent spawn emits subagent lifecycle updates" {
    const allocator = std.testing.allocator;
    const started_json =
        \\{
        \\  "method": "item/started",
        \\  "params": {
        \\    "item": {
        \\      "id": "collab-1",
        \\      "type": "collabAgentToolCall",
        \\      "tool": "spawnAgent",
        \\      "status": "inProgress",
        \\      "senderThreadId": "parent-1",
        \\      "receiverThreadIds": ["child-1"],
        \\      "prompt": "Explore the web app",
        \\      "model": "gpt-5"
        \\    }
        \\  }
        \\}
    ;
    var started = try std.json.parseFromSlice(std.json.Value, allocator, started_json, .{});
    defer started.deinit();

    var collab_agents: CollabAgentTracker = .{ .allocator = allocator };
    defer collab_agents.deinit();
    var capture: TestStreamEventCapture = .{};
    try std.testing.expect(try emitCollabAgentItem(&collab_agents, started.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 1), capture.tool_call_count);
    try std.testing.expectEqualStrings("child-1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallKind.subagent, capture.tool_kind.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.in_progress, capture.tool_status.?);
    try std.testing.expectEqualStrings("Explore the web app", capture.tool_input.?);
    try std.testing.expect(collab_agents.lookup("child-1") != null);

    const activity_json =
        \\{
        \\  "method": "item/completed",
        \\  "params": {
        \\    "item": {
        \\      "id": "activity-1",
        \\      "type": "subAgentActivity",
        \\      "kind": "completed",
        \\      "agentThreadId": "child-1",
        \\      "agentPath": "Explore the web app"
        \\    }
        \\  }
        \\}
    ;
    var activity = try std.json.parseFromSlice(std.json.Value, allocator, activity_json, .{});
    defer activity.deinit();

    try std.testing.expect(try emitCollabAgentItem(&collab_agents, activity.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(@as(usize, 2), capture.tool_call_count);
    try std.testing.expectEqualStrings("child-1", capture.tool_call_id.?);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.tool_status.?);
    // The spawn call already stored the child prompt the pane shows as "You";
    // activity must not overwrite that input with the agent path.
    try std.testing.expect(capture.tool_input == null);
}

test "collab child thread items stream into the parent card transcript" {
    const allocator = std.testing.allocator;
    var collab_agents: CollabAgentTracker = .{ .allocator = allocator };
    defer collab_agents.deinit();
    var capture: TestStreamEventCapture = .{};
    const request: provider_types.SendPromptRequest = .{
        .prompt = "Delegate",
        .stream_context = &capture,
        .on_stream_event = TestStreamEventCapture.handle,
    };

    const notifications = [_][]const u8{
        \\{"method":"item/started","params":{"threadId":"parent-1","item":{"id":"collab-1","type":"collabAgentToolCall","tool":"spawnAgent","status":"inProgress","senderThreadId":"parent-1","receiverThreadIds":["child-1"],"prompt":"Audit the parser"}}}
        ,
        \\{"method":"item/started","params":{"threadId":"child-1","item":{"id":"child-cmd-1","type":"commandExecution","command":"rg todo","status":"inProgress"}}}
        ,
        \\{"method":"item/completed","params":{"threadId":"child-1","item":{"id":"child-cmd-1","type":"commandExecution","command":"rg todo","status":"completed","aggregatedOutput":"src/main.zig: TODO","exitCode":0}}}
        ,
        \\{"method":"item/agentMessage/delta","params":{"threadId":"child-1","delta":{"text":"Found "}}}
        ,
        \\{"method":"item/completed","params":{"threadId":"child-1","item":{"id":"child-msg-1","type":"agentMessage","text":"Found one TODO."}}}
        ,
        \\{"method":"item/completed","params":{"threadId":"child-1","item":{"id":"child-reasoning-1","type":"reasoning"}}}
        ,
    };

    for (notifications, 0..) |payload, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
        defer parsed.deinit();
        const routed = try emitCollabChildNotification(allocator, &collab_agents, parsed.value, request);
        // The spawn notification belongs to the parent thread and stays there.
        try std.testing.expectEqual(index != 0, routed);
        if (index == 0) {
            try std.testing.expect(try emitCollabAgentItem(&collab_agents, parsed.value, &capture, TestStreamEventCapture.handle));
        }
    }

    // Every child event lands on the parent's call id, never as its own row.
    try std.testing.expectEqualStrings("child-1", capture.tool_call_id.?);
    try std.testing.expectEqualStrings("Found ", capture.transcriptDelta());
    try std.testing.expectEqualStrings(
        \\{"type":"tool_use","id":"child-cmd-1","kind":"execute","title":"","input":"rg todo"}
    ++ "\n" ++
        \\{"type":"tool_result","id":"child-cmd-1","is_error":false,"output":"CWD: \nExit code: 0\nDuration ms: -1\n\nsrc/main.zig: TODO"}
    ++ "\n" ++
        \\{"type":"text","text":"Found one TODO."}
    ++ "\n",
        capture.transcript(),
    );

    // The child's last message stands in as the card output when the collab
    // tool call reports no final text of its own.
    const completed_json =
        \\{"method":"item/completed","params":{"threadId":"parent-1","item":{"id":"collab-1","type":"collabAgentToolCall","tool":"spawnAgent","status":"completed","receiverThreadIds":["child-1"],"prompt":"Audit the parser"}}}
    ;
    var completed = try std.json.parseFromSlice(std.json.Value, allocator, completed_json, .{});
    defer completed.deinit();
    try std.testing.expect(try emitCollabAgentItem(&collab_agents, completed.value, &capture, TestStreamEventCapture.handle));
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.tool_status.?);
    try std.testing.expectEqualStrings("Audit the parser", capture.tool_input.?);
    try std.testing.expectEqualStrings("Found one TODO.", capture.tool_output.?);
}

test "collab child thread reads backfill items the connection never received" {
    const allocator = std.testing.allocator;
    var collab_agents: CollabAgentTracker = .{ .allocator = allocator };
    defer collab_agents.deinit();
    var capture: TestStreamEventCapture = .{};
    const request: provider_types.SendPromptRequest = .{
        .prompt = "Delegate",
        .stream_context = &capture,
        .on_stream_event = TestStreamEventCapture.handle,
    };
    try collab_agents.track("child-1", "child-1");

    const started_json =
        \\{"method":"item/started","params":{"threadId":"child-1","item":{"id":"child-cmd-1","type":"commandExecution","command":"zig build","status":"inProgress"}}}
    ;
    var started = try std.json.parseFromSlice(std.json.Value, allocator, started_json, .{});
    defer started.deinit();
    try std.testing.expect(try emitCollabChildNotification(allocator, &collab_agents, started.value, request));

    const read_json =
        \\{
        \\  "thread": {
        \\    "id": "child-1",
        \\    "turns": [{
        \\      "id": "turn-1",
        \\      "items": [
        \\        {"id": "child-cmd-1", "type": "commandExecution", "command": "zig build", "status": "completed", "aggregatedOutput": "ok"},
        \\        {"id": "child-msg-1", "type": "agentMessage", "text": "Build is green."},
        \\        {"id": "child-reasoning-1", "type": "reasoning"}
        \\      ]
        \\    }]
        \\  }
        \\}
    ;
    var read = try std.json.parseFromSlice(std.json.Value, allocator, read_json, .{});
    defer read.deinit();
    try emitCollabChildThreadItems(allocator, &collab_agents, "child-1", read.value, &capture, TestStreamEventCapture.handle);

    // The started entry came from the live notification, so the read adds only
    // the result and the child's message.
    try std.testing.expectEqualStrings(
        \\{"type":"tool_use","id":"child-cmd-1","kind":"execute","title":"","input":"zig build"}
    ++ "\n" ++
        \\{"type":"tool_result","id":"child-cmd-1","is_error":false,"output":"CWD: \nExit code: -1\nDuration ms: -1\n\nok"}
    ++ "\n" ++
        \\{"type":"text","text":"Build is green."}
    ++ "\n",
        capture.transcript(),
    );
    try std.testing.expectEqualStrings("Build is green.", collab_agents.lastText("child-1").?);

    // A later read of the same thread repeats nothing.
    const before = capture.tool_call_count;
    try emitCollabChildThreadItems(allocator, &collab_agents, "child-1", read.value, &capture, TestStreamEventCapture.handle);
    try std.testing.expectEqual(before, capture.tool_call_count);
}

test "child transcript entries cap oversized tool output" {
    const allocator = std.testing.allocator;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();

    const output = &@as([CHILD_TRANSCRIPT_OUTPUT_LIMIT + 32]u8, @splat('x'));
    try writeChildToolResultEntry(allocator, &writer.writer, "child-cmd-2", true, output);

    const line = writer.written();
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, line, "\"is_error\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "(32 more characters)") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const parsed_output = getOptionalObjectString(parsed.value, "output").?;
    try std.testing.expect(parsed_output.len < output.len);
}

test "codex /usage labels windows by their stated length, not their slot" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try appendRateLimitsSummary(std.testing.allocator, &out.writer,
        \\{"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":1,"windowDurationMins":10080},"secondary":{"usedPercent":30}}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "• Codex weekly: 99% left") != null);
    // No stated length keeps the historical slot name.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "• Codex weekly: 70% left") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "5h") == null);
}

test "codex owned server staleness detects deleted proc exe and binary relocation" {
    // Healthy server: same canonical binary and non-deleted /proc/pid/exe.
    try std.testing.expect(!executableIdentityStale(
        "/usr/lib/openai-codex/bin/codex",
        "/usr/lib/openai-codex/bin/codex",
        "/usr/lib/openai-codex/bin/codex",
    ));

    // In-place package overwrite keeps the wrapper path the same, while Linux
    // marks the running process binary as deleted.
    try std.testing.expect(executableIdentityStale(
        "/usr/bin/codex",
        "/usr/bin/codex",
        "/usr/lib/openai-codex/bin/codex (deleted)",
    ));

    // Cross-installer migration or mise/brew version upgrade changes canonical path.
    try std.testing.expect(executableIdentityStale(
        "/home/volt/.local/share/mise/installs/codex/0.174.0/bin/codex",
        "/usr/bin/codex",
        null,
    ));

    // Transient lookup failure (current == null) without a deleted proc exe
    // should not trigger a spurious restart.
    try std.testing.expect(!executableIdentityStale(
        "/usr/bin/codex",
        null,
        "/usr/lib/openai-codex/bin/codex",
    ));
}

test "codex owned server client ref count ignores releases from older generations" {
    shared_server_state.mutex.lock();
    const saved_generation = shared_server_state.generation;
    const saved_clients = shared_server_state.active_clients;
    shared_server_state.generation = 41;
    shared_server_state.active_clients = 2;
    shared_server_state.mutex.unlock();
    defer {
        shared_server_state.mutex.lock();
        shared_server_state.generation = saved_generation;
        shared_server_state.active_clients = saved_clients;
        shared_server_state.mutex.unlock();
    }

    // Releasing an older generation must not touch the current active count.
    releaseOwnedClientRef(40);
    try std.testing.expectEqual(@as(usize, 2), shared_server_state.active_clients);

    // Matching generation decrements cleanly and saturates at zero.
    releaseOwnedClientRef(41);
    try std.testing.expectEqual(@as(usize, 1), shared_server_state.active_clients);
    releaseOwnedClientRef(41);
    try std.testing.expectEqual(@as(usize, 0), shared_server_state.active_clients);
    releaseOwnedClientRef(41);
    try std.testing.expectEqual(@as(usize, 0), shared_server_state.active_clients);
}

test "codex delta separator prevents glued agentMessage items without intervening tool events" {
    const allocator = std.testing.allocator;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(allocator);
    var last_id: ?[]u8 = null;
    defer if (last_id) |id| allocator.free(id);

    // First item streams commentary.
    try std.testing.expectEqual(@as(?[]const u8, null), try maybeInsertAgentMessageSeparator(allocator, &reply, &last_id, "item-1", false));
    try reply.appendSlice(allocator, "I'll check that.");
    // Same item continues without a separator.
    try std.testing.expectEqual(@as(?[]const u8, null), try maybeInsertAgentMessageSeparator(allocator, &reply, &last_id, "item-1", false));
    // Distinct item with no tool card between them inserts a paragraph break.
    const sep = try maybeInsertAgentMessageSeparator(allocator, &reply, &last_id, "item-2", false);
    try std.testing.expectEqualStrings("\n\n", sep.?);
    try reply.appendSlice(allocator, "Done.");
    try std.testing.expectEqualStrings("I'll check that.\n\nDone.", reply.items);

    // Intervening tool event suppresses redundant separator.
    try std.testing.expectEqual(@as(?[]const u8, null), try maybeInsertAgentMessageSeparator(allocator, &reply, &last_id, "item-3", true));
}

test "codex extracts input token counts from tokenUsage and turn completion notifications" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"last":{"inputTokens":48200,"outputTokens":310}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?i64, 48200), extractNotificationInputTokens(parsed.value));
}

test "codex turn usage tracker baselines total-last, ignores foreign turnIds, handles repeats, and subtracts cached input" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        latest: ?headless_provider_types.TurnUsage = null,
        count: usize = 0,
        fn onUsage(context: ?*anyopaque, usage: headless_provider_types.TurnUsage) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.latest = usage;
            self.count += 1;
        }
    };
    var capture: Capture = .{};
    const req: provider_types.SendPromptRequest = .{
        .prompt = "hi",
        .model = "gpt-5.3-codex",
        .stream_context = &capture,
        .on_usage = Capture.onUsage,
    };

    var tracker: CodexTurnUsageTracker = .{};

    // Foreign turnId (e.g. replayed on resume) must be ignored.
    {
        var p = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-1","turnId":"turn-old","tokenUsage":{"total":{"inputTokens":5000,"cachedInputTokens":1000,"outputTokens":500,"reasoningOutputTokens":100},"last":{"inputTokens":5000,"cachedInputTokens":1000,"outputTokens":500,"reasoningOutputTokens":100}}}}
        , .{});
        defer p.deinit();
        tracker.observe(p.value, "thr-1", "turn-2", req);
        try std.testing.expectEqual(@as(usize, 0), capture.count);
    }

    // First matching update on resumed thread: prior total was (5000 in, 1000 cached, 500 out, 100 reas).
    // Step 1 adds (2000 in incl 800 cached, 300 out incl 50 reas).
    {
        var p = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-1","turnId":"turn-2","tokenUsage":{"total":{"inputTokens":7000,"cachedInputTokens":1800,"outputTokens":800,"reasoningOutputTokens":150},"last":{"inputTokens":2000,"cachedInputTokens":800,"outputTokens":300,"reasoningOutputTokens":50}}}}
        , .{});
        defer p.deinit();
        tracker.observe(p.value, "thr-1", "turn-2", req);
        try std.testing.expectEqual(@as(usize, 1), capture.count);
        const u = capture.latest.?;
        try std.testing.expectEqual(headless_provider_types.TurnUsage.Mode.turn_total, u.mode);
        try std.testing.expectEqualStrings("gpt-5.3-codex", u.model);
        // Uncached input = 2000 - 800 = 1200.
        try std.testing.expectEqual(@as(?i64, 1200), u.input);
        try std.testing.expectEqual(@as(?i64, 800), u.cache_read);
        try std.testing.expectEqual(@as(?i64, 300), u.output);
        try std.testing.expectEqual(@as(?i64, 50), u.reasoning);
        try std.testing.expectEqual(@as(?i64, null), u.cost_micros);
        try std.testing.expectEqual(headless_provider_types.TurnCostBasis.unavailable, u.cost_basis);
    }

    // Repeated notification with identical total (and non-zero last) must NOT double-count.
    {
        var p = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-1","turnId":"turn-2","tokenUsage":{"total":{"inputTokens":7000,"cachedInputTokens":1800,"outputTokens":800,"reasoningOutputTokens":150},"last":{"inputTokens":2000,"cachedInputTokens":800,"outputTokens":300,"reasoningOutputTokens":50}}}}
        , .{});
        defer p.deinit();
        tracker.observe(p.value, "thr-1", "turn-2", req);
        const u = capture.latest.?;
        try std.testing.expectEqual(@as(?i64, 1200), u.input);
        try std.testing.expectEqual(@as(?i64, 800), u.cache_read);
        try std.testing.expectEqual(@as(?i64, 300), u.output);
    }

    // Second step in same turn advances total by (+1500 in incl +500 cached, +200 out incl +40 reas).
    {
        var p = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-1","turnId":"turn-2","tokenUsage":{"total":{"inputTokens":8500,"cachedInputTokens":2300,"outputTokens":1000,"reasoningOutputTokens":190},"last":{"inputTokens":1500,"cachedInputTokens":500,"outputTokens":200,"reasoningOutputTokens":40}}}}
        , .{});
        defer p.deinit();
        tracker.observe(p.value, "thr-1", "turn-2", req);
        const u = capture.latest.?;
        // Total turn raw input = 3500, cached = 1300 -> uncached input = 2200.
        try std.testing.expectEqual(@as(?i64, 2200), u.input);
        try std.testing.expectEqual(@as(?i64, 1300), u.cache_read);
        try std.testing.expectEqual(@as(?i64, 500), u.output);
        try std.testing.expectEqual(@as(?i64, 90), u.reasoning);
    }

    // Impossible cachedInputTokens > inputTokens yields null input (never clamped to 0).
    var bad_tracker: CodexTurnUsageTracker = .{};
    {
        var p = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"method":"thread/tokenUsage/updated","params":{"threadId":"thr-1","turnId":"turn-bad","tokenUsage":{"total":{"inputTokens":100,"cachedInputTokens":250,"outputTokens":40,"reasoningOutputTokens":60},"last":{"inputTokens":100,"cachedInputTokens":250,"outputTokens":40,"reasoningOutputTokens":60}}}}
        , .{});
        defer p.deinit();
        bad_tracker.observe(p.value, "thr-1", "turn-bad", req);
        const u = capture.latest.?;
        try std.testing.expectEqual(@as(?i64, null), u.input);
        try std.testing.expectEqual(@as(?i64, 250), u.cache_read);
        try std.testing.expectEqual(@as(?i64, 40), u.output);
        try std.testing.expectEqual(@as(?i64, null), u.reasoning);
    }
}

test "codex serviceTier override writes explicit null for standard mode on thread start, resume, and turn start" {
    const allocator = std.testing.allocator;

    const start_standard = try Client.buildThreadStartPayloadAlloc(allocator, 1, .{
        .prompt = "hi",
        .service_tier = .standard,
    }, null, null, null);
    defer allocator.free(start_standard);
    try std.testing.expect(std.mem.indexOf(u8, start_standard, "\"serviceTier\":null") != null);

    const start_fast = try Client.buildThreadStartPayloadAlloc(allocator, 2, .{
        .prompt = "hi",
        .service_tier = .fast,
    }, null, null, null);
    defer allocator.free(start_fast);
    try std.testing.expect(std.mem.indexOf(u8, start_fast, "\"serviceTier\":\"fast\"") != null);

    const start_omitted = try Client.buildThreadStartPayloadAlloc(allocator, 3, .{
        .prompt = "hi",
        .service_tier = null,
    }, null, null, null);
    defer allocator.free(start_omitted);
    try std.testing.expect(std.mem.indexOf(u8, start_omitted, "\"serviceTier\"") == null);

    const resume_standard = try Client.buildThreadResumePayloadAlloc(allocator, 4, "thr-1", &.{ .service_tier = .standard }, null);
    defer allocator.free(resume_standard);
    try std.testing.expect(std.mem.indexOf(u8, resume_standard, "\"serviceTier\":null") != null);

    const resume_omitted = try Client.buildThreadResumePayloadAlloc(allocator, 5, "thr-1", &.{}, null);
    defer allocator.free(resume_omitted);
    try std.testing.expect(std.mem.indexOf(u8, resume_omitted, "\"serviceTier\"") == null);

    const turn_standard = try Client.buildTurnStartPayloadAlloc(allocator, 6, "thr-1", .{
        .prompt = "hi",
        .service_tier = .standard,
    }, null);
    defer allocator.free(turn_standard);
    try std.testing.expect(std.mem.indexOf(u8, turn_standard, "\"serviceTier\":null") != null);

    const turn_fast = try Client.buildTurnStartPayloadAlloc(allocator, 7, "thr-1", .{
        .prompt = "hi",
        .service_tier = .fast,
    }, null);
    defer allocator.free(turn_fast);
    try std.testing.expect(std.mem.indexOf(u8, turn_fast, "\"serviceTier\":\"fast\"") != null);
}

test "codex error notifications surface retrying and non-retrying status and filter by thread and turn" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        allocator: std.mem.Allocator,
        titles: std.ArrayList([]u8) = .empty,
        bodies: std.ArrayList([]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.titles.items) |t| self.allocator.free(t);
            for (self.bodies.items) |b| self.allocator.free(b);
            self.titles.deinit(self.allocator);
            self.bodies.deinit(self.allocator);
        }

        fn onEvent(ctx: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .message => |msg| {
                    self.titles.append(self.allocator, self.allocator.dupe(u8, msg.title) catch return) catch return;
                    self.bodies.append(self.allocator, self.allocator.dupe(u8, msg.body) catch return) catch return;
                },
                else => {},
            }
        }
    };

    var capture: Capture = .{ .allocator = allocator };
    defer capture.deinit();

    // Retryable 429 rate-limit backoff notification emits "Codex retrying".
    {
        const raw =
            \\{"method":"error","params":{"threadId":"thr-1","turnId":"turn-1","willRetry":true,"error":{"message":"Reconnecting... 1/5","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":429}},"additionalDetails":"exceeded retry limit, last status: 429 Too Many Requests"}}}
        ;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
        defer parsed.deinit();
        try std.testing.expect(try emitErrorNotificationEvent(allocator, parsed.value, "thr-1", "turn-1", &capture, Capture.onEvent));
        try std.testing.expectEqual(@as(usize, 1), capture.titles.items.len);
        try std.testing.expectEqualStrings("Codex retrying", capture.titles.items[0]);
        try std.testing.expect(std.mem.indexOf(u8, capture.bodies.items[0], "Reconnecting... 1/5") != null);
        try std.testing.expect(std.mem.indexOf(u8, capture.bodies.items[0], "429 Too Many Requests") != null);
    }

    // Non-retrying error with rateLimitExceeded emits "Codex error" with readable label.
    {
        const raw =
            \\{"method":"error","params":{"threadId":"thr-1","turnId":"turn-1","willRetry":false,"error":{"message":"Request rejected","codexErrorInfo":"rateLimitExceeded","additionalDetails":null}}}
        ;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
        defer parsed.deinit();
        try std.testing.expect(try emitErrorNotificationEvent(allocator, parsed.value, "thr-1", "turn-1", &capture, Capture.onEvent));
        try std.testing.expectEqual(@as(usize, 2), capture.titles.items.len);
        try std.testing.expectEqualStrings("Codex error", capture.titles.items[1]);
        try std.testing.expectEqualStrings("Request rejected (Rate limit exceeded)", capture.bodies.items[1]);
    }

    // Notifications for a different thread or turn are ignored.
    {
        const other_thread =
            \\{"method":"error","params":{"threadId":"thr-other","turnId":"turn-1","willRetry":true,"error":{"message":"ignore"}}}
        ;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, other_thread, .{});
        defer parsed.deinit();
        try std.testing.expect(!try emitErrorNotificationEvent(allocator, parsed.value, "thr-1", "turn-1", &capture, Capture.onEvent));
        try std.testing.expectEqual(@as(usize, 2), capture.titles.items.len);
    }
    {
        const other_turn =
            \\{"method":"error","params":{"threadId":"thr-1","turnId":"turn-other","willRetry":true,"error":{"message":"ignore"}}}
        ;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, other_turn, .{});
        defer parsed.deinit();
        try std.testing.expect(!try emitErrorNotificationEvent(allocator, parsed.value, "thr-1", "turn-1", &capture, Capture.onEvent));
        try std.testing.expectEqual(@as(usize, 2), capture.titles.items.len);
    }
}

test "codex parseModelListPageAlloc filters hidden models, parses efforts, and promotes default first" {
    const allocator = std.testing.allocator;
    const page1 =
        \\{
        \\  "data": [
        \\    {
        \\      "id": "gpt-6.2-sol",
        \\      "model": "gpt-6.2-sol",
        \\      "displayName": "GPT-6.2-Sol",
        \\      "description": "Fast flagship model.",
        \\      "hidden": false,
        \\      "isDefault": false,
        \\      "supportedReasoningEfforts": [
        \\        {"reasoningEffort": "low"},
        \\        {"reasoningEffort": "medium"},
        \\        {"reasoningEffort": "high"},
        \\        {"reasoningEffort": "xhigh"},
        \\        {"reasoningEffort": "max"},
        \\        {"reasoningEffort": "ultra"}
        \\      ]
        \\    },
        \\    {
        \\      "id": "gpt-hidden-internal",
        \\      "model": "gpt-hidden-internal",
        \\      "displayName": "Hidden Model",
        \\      "hidden": true,
        \\      "isDefault": false
        \\    }
        \\  ],
        \\  "nextCursor": "page-2"
        \\}
    ;
    const page2 =
        \\{
        \\  "data": [
        \\    {
        \\      "id": "gpt-6.3-astra",
        \\      "model": "gpt-6.3-astra",
        \\      "displayName": "GPT-6.3-Astra",
        \\      "description": "Our most capable and intuitive model.",
        \\      "hidden": false,
        \\      "isDefault": true,
        \\      "supportedReasoningEfforts": [
        \\        {"reasoningEffort": "low"},
        \\        {"reasoningEffort": "medium"},
        \\        {"reasoningEffort": "high"},
        \\        {"reasoningEffort": "xhigh"},
        \\        {"reasoningEffort": "max"},
        \\        {"reasoningEffort": "ultra"},
        \\        {"reasoningEffort": "persistent"}
        \\      ]
        \\    },
        \\    {
        \\      "id": "gpt-6-luna",
        \\      "model": "gpt-6-luna",
        \\      "displayName": "GPT-6-Luna",
        \\      "description": "",
        \\      "hidden": false,
        \\      "isDefault": false,
        \\      "supportedReasoningEfforts": [
        \\        {"reasoningEffort": "low"},
        \\        {"reasoningEffort": "medium"},
        \\        {"reasoningEffort": "high"},
        \\        {"reasoningEffort": "xhigh"},
        \\        {"reasoningEffort": "max"}
        \\      ]
        \\    }
        \\  ],
        \\  "nextCursor": null
        \\}
    ;

    var models: std.ArrayList(provider_types.ModelInfo) = .empty;
    defer {
        for (models.items) |model| model.deinit(allocator);
        models.deinit(allocator);
    }

    var default_index: ?usize = null;
    const cursor1 = try parseModelListPageAlloc(allocator, allocator, page1, &models, &default_index);
    defer if (cursor1) |c| allocator.free(c);
    try std.testing.expect(cursor1 != null);
    try std.testing.expectEqualStrings("page-2", cursor1.?);

    const cursor2 = try parseModelListPageAlloc(allocator, allocator, page2, &models, &default_index);
    defer if (cursor2) |c| allocator.free(c);
    try std.testing.expect(cursor2 == null);

    try std.testing.expectEqual(@as(usize, 3), models.items.len);
    try std.testing.expectEqual(@as(?usize, 1), default_index);

    promoteDefaultModelFirst(models.items, default_index);

    try std.testing.expectEqualStrings("codex", models.items[0].provider_id);
    try std.testing.expectEqualStrings("Codex", models.items[0].provider_name);
    try std.testing.expectEqualStrings("gpt-6.3-astra", models.items[0].model_id);
    try std.testing.expectEqualStrings("GPT-6.3-Astra", models.items[0].model_name);
    try std.testing.expectEqualStrings("Our most capable and intuitive model.", models.items[0].description.?);
    try std.testing.expect(models.items[0].reasoning_supported);
    try std.testing.expectEqual(@as(usize, 7), models.items[0].codex_effort_values.?.len);
    try std.testing.expectEqualStrings("ultra", models.items[0].codex_effort_values.?[5]);
    try std.testing.expectEqualStrings("persistent", models.items[0].codex_effort_values.?[6]);

    try std.testing.expectEqualStrings("gpt-6.2-sol", models.items[1].model_id);
    try std.testing.expectEqual(@as(usize, 6), models.items[1].codex_effort_values.?.len);
    try std.testing.expectEqualStrings("ultra", models.items[1].codex_effort_values.?[5]);

    try std.testing.expectEqualStrings("gpt-6-luna", models.items[2].model_id);
    try std.testing.expect(models.items[2].description == null);
    try std.testing.expectEqual(@as(usize, 5), models.items[2].codex_effort_values.?.len);
    try std.testing.expectEqualStrings("max", models.items[2].codex_effort_values.?[4]);
}

/// The URI's raw host (IP literals and underscores allowed, as with Zig 0.16
/// `Uri.getHost`); `std.Io.net.HostName.fromUri` accepts only RFC 1123 names.
fn rawUriHost(uri: std.Uri, buffer: *[std.Io.net.HostName.max_len]u8) error{ UriMissingHost, NameTooLong }![]const u8 {
    const component = uri.host orelse return error.UriMissingHost;
    return component.toRaw(buffer) catch error.NameTooLong;
}

/// Loopback stand-in for `codex app-server`. Checks each connection's password
/// as Codex does, answers `initialize`, and fails every other request.
const FakeAppServer = struct {
    threaded: std.Io.Threaded,
    listener: std.Io.net.Server = undefined,
    url_buffer: [OWNED_URL_CAPACITY]u8 = undefined,
    url: []const u8 = "",
    /// Null accepts connections without a password, and only those.
    token: ?[]const u8,
    /// Its answer to `thread/loaded/list`.
    loaded: ?[]const u8 = null,
    accept_thread: ?std.Thread = null,
    connection_threads: std.ArrayList(std.Thread) = .empty,
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(usize) = .init(0),
    refused: std.atomic.Value(usize) = .init(0),
    /// Answers more than `initialize` when set.
    chats: ?*FakeCodexChats = null,

    const allocator = std.testing.allocator;

    fn start(self: *FakeAppServer) !void {
        return self.startOn(0);
    }

    fn startOn(self: *FakeAppServer, port: u16) !void {
        const io = self.threaded.io();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        self.listener = try address.listen(io, .{});
        errdefer self.listener.deinit(io);
        self.url = try std.fmt.bufPrint(&self.url_buffer, "ws://127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Call after closing every client.
    fn stop(self: *FakeAppServer) void {
        const io = self.threaded.io();
        self.stopping.store(true, .release);
        const address = self.listener.socket.address;
        if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        self.accept_thread.?.join();
        for (self.connection_threads.items) |thread| thread.join();
        self.connection_threads.deinit(allocator);
        self.listener.deinit(io);
        self.threaded.deinit();
    }

    fn acceptLoop(self: *FakeAppServer) void {
        const io = self.threaded.io();
        while (true) {
            const stream = self.listener.accept(io) catch return;
            if (self.stopping.load(.acquire)) return stream.close(io);
            const thread = std.Thread.spawn(.{}, serveConnection, .{ self, stream }) catch return stream.close(io);
            self.connection_threads.append(allocator, thread) catch {
                thread.join();
                return;
            };
        }
    }

    fn serveConnection(self: *FakeAppServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.threaded.io());
        self.serve(stream) catch {};
    }

    fn serve(self: *FakeAppServer, stream: std.Io.net.Stream) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const bearer = "Authorization: Bearer ";
        const key_header = "Sec-WebSocket-Key: ";
        var presented: ?[]const u8 = null;
        var key: []const u8 = "";
        while (true) {
            const line = try readHttpLineAlloc(arena, stream, .after(30_000));
            if (line.len == 0) break;
            if (std.mem.startsWith(u8, line, bearer)) presented = line[bearer.len..];
            if (std.mem.startsWith(u8, line, key_header)) key = line[key_header.len..];
        }
        const welcome = if (self.token) |token|
            presented != null and std.mem.eql(u8, presented.?, token)
        else
            presented == null;
        if (!welcome) {
            _ = self.refused.fetchAdd(1, .acq_rel);
            return streamWriteAll(stream, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n");
        }
        const connection = self.accepted.fetchAdd(1, .acq_rel);
        defer if (self.chats) |chats| chats.left(connection);
        try streamWriteAll(stream, try arena.print(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
            .{try computeAcceptKeyAlloc(arena, key)},
        ));

        while (true) {
            var header: [2]u8 = undefined;
            try readExact(stream, &header);
            var len: usize = header[1] & 0x7f;
            if (len == 126) {
                var extended: [2]u8 = undefined;
                try readExact(stream, &extended);
                len = std.mem.readInt(u16, &extended, .big);
            }
            var mask: [4]u8 = undefined;
            try readExact(stream, &mask);
            const payload = try arena.alloc(u8, len);
            try readExact(stream, payload);
            for (payload, 0..) |*byte, index| byte.* ^= mask[index % 4];
            if (header[0] & 0x0f != @backingInt(FrameOpcode.text)) return;

            const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{});
            const id = message.object.get("id") orelse continue;
            const method = if (message.object.get("method")) |value| value.string else {
                if (try self.chats.?.answered(id.integer, payload)) |reply| try send(stream, reply);
                continue;
            };
            if (self.chats) |chats| {
                chats.waitIfHeld(method, &self.stopping);
                for (try chats.answer(arena, connection, id.integer, method, message.object.get("params") orelse .null, payload)) |reply| try send(stream, reply);
                if (chats.commands_stay and std.mem.eql(u8, method, "thread/shellCommand")) {
                    while (!chats.shell_ends.load(.acquire) and !self.stopping.load(.acquire)) sleepMs(2);
                    try send(stream, "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"c-0\",\"item\":{\"type\":\"commandExecution\"}}}");
                }
                continue;
            }
            try send(stream, if (std.mem.eql(u8, method, "initialize"))
                try arena.print("{{\"id\":{d},\"result\":{{}}}}", .{id.integer})
            else if (self.loaded != null and std.mem.eql(u8, method, "thread/loaded/list"))
                try arena.print("{{\"id\":{d},\"result\":{s}}}", .{ id.integer, self.loaded.? })
            else
                try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"no\"}}}}", .{id.integer}));
        }
    }

    fn send(stream: std.Io.net.Stream, text: []const u8) !void {
        if (text.len < 126) {
            try streamWriteAll(stream, &.{ 0x81, @intCast(text.len) });
        } else {
            var header: [4]u8 = .{ 0x81, 126, 0, 0 };
            std.mem.writeInt(u16, header[2..], @intCast(text.len), .big);
            try streamWriteAll(stream, &header);
        }
        try streamWriteAll(stream, text);
    }
};

/// The part of a real app-server that decides what becomes of a chat's key,
/// as measured with Codex 0.146.0, 0.160.0 and 0.179.0: a loaded chat keeps
/// the headers it was loaded with, and is loaded anew, losing them and its
/// background commands, when a resume brings a config or a service tier. A
/// connection that has the chat open brings neither.
const FakeCodexChats = struct {
    mutex: @import("../platform/fair_mutex.zig").Mutex = .{},
    version: []const u8 = "0.146.0",
    verde: []const u8 = OUR_VERDE,
    layer: []const u8 = "user",
    /// A project Codex does not trust yet names a `verde` of its own.
    project_verde: bool = false,
    refuses_key: bool = false,
    /// Somebody else has every chat open, so a config is ignored.
    open_elsewhere: bool = false,
    /// Codex can say what still runs for a chat.
    lists_background: bool = true,
    /// Or whether it is at work.
    says_status: bool = true,
    /// 0.179.0: the tier the chat already has is no reason to load it anew.
    keeps_same_tier: bool = false,
    /// Who decides where nobody is named.
    prefers: []const u8 = "user",
    /// The only reviewer its rules allow.
    allows_only: ?[]const u8 = null,
    /// A Codex that doesn't know the reviewer Verde names, and one that
    /// doesn't say who decides.
    ignores_reviewer: bool = false,
    says_reviewer: bool = true,
    /// `apps` in its settings, and in those of a project if it names some.
    apps: []const u8 = "null",
    project_apps: ?[]const u8 = null,
    /// How it says which chats are loaded. `outdated` ones it drops right after,
    /// the first `keeps_outdated` times not yet.
    keeps_outdated: usize = 0,
    says_loaded: enum { clearly, late, not_at_all, with_an_error, unreadably, outdated } = .clearly,
    /// It loads a chat, but its answer to that doesn't arrive.
    says_resumed: bool = true,
    /// Its answer to `turn/start`, if that is an error.
    refuses_turn: ?[]const u8 = null,
    /// Told while a turn runs.
    during_turn: ?enum { sub_agent_review, other_reviewer, goal } = null,
    /// It pauses no goal, and changes no access without a message.
    keeps_goal: bool = false,
    keeps_access: bool = false,
    /// 0.125.0: a sub-agent's parent stands in its source.
    parent_in_source: bool = false,
    /// 0.128.0 to 0.135.0: an archived chat is loaded, and stays archived.
    loads_archived: bool = false,
    lists_archived: bool = true,
    /// Asked while a turn or a review runs, for the thread it names if any. That
    /// ends once the client answered one more request, of its own thread.
    asks: ?struct { method: []const u8, thread: ?[]const u8 } = null,
    /// More than one connection at a time.
    several: bool = false,
    /// Requests it doesn't answer until `goOn`, and how many have come.
    holds: ?[]const u8 = null,
    held: usize = 0,
    /// What a slash command begins doesn't end by itself. A shell command does
    /// once `shell_ends`.
    commands_stay: bool = false,
    shell_ends: std.atomic.Value(bool) = .init(false),
    /// Up to 0.121.0 it archives a chat without its sub-agents.
    archives: enum { with_agents, alone, silently } = .with_agents,
    refuses_unarchive: bool = false,
    /// How often somebody else loads a chat as soon as it is back.
    others_load: usize = 0,
    /// 0.128.0: takes up a paused goal when it loads the chat.
    resumes_goals: bool = false,
    /// It begins a turn as soon as a goal is set.
    goals_begin: bool = false,
    chats: [8]Chat = @splat(.{}),
    count: usize = 0,
    /// Every request, one per line.
    log: std.ArrayList(u8) = .empty,

    const URL = "http://127.0.0.1:4777/mcp";
    const OUR_VERDE =
        \\{"url":"http://127.0.0.1:4777/mcp","enabled":true,"command":null,"http_headers":{"Authorization":"Bearer x","X-Verde-MCP-Managed":"1"},"env_http_headers":null}
    ;
    const Chat = struct {
        told_timeout: ?i64 = null,
        promised: i64 = 0,
        loaded: bool = false,
        key: ?codex_chat_keys.Key = null,
        background: bool = false,
        killed: bool = false,
        /// A connection has it open, the last one this.
        open: bool = false,
        opener: usize = 0,
        tier: ?[]const u8 = null,
        reviewer: ?[]const u8 = null,
        /// Its own settings leave the temp folders out.
        limited: bool = false,
        /// The temp folder they name.
        temp: ?[std.Io.Dir.max_path_bytes]u8 = null,
        loads: usize = 0,
        /// Loaded without what the project brings along.
        left_out: bool = false,
        cwd_storage: [256]u8 = undefined,
        cwd_len: usize = 0,
        /// Index of the chat whose sub-agent this is.
        parent: ?usize = null,
        /// Without a parent.
        source: []const u8 = "\"appServer\"",
        full_access: bool = false,
        running: bool = false,
        goal_active: bool = false,
        has_goal: bool = false,
        archived: bool = false,
        /// `thread/read` fails for it.
        unreadable: bool = false,
        /// How often it says that nothing was saved of it, as while a sub-agent
        /// is starting.
        unsaved: usize = 0,

        fn cwd(self: *const Chat) []const u8 {
            return if (self.cwd_len == 0) "/repo" else self.cwd_storage[0..self.cwd_len];
        }

        fn enter(self: *Chat, params: std.json.Value) void {
            const folder = getOptionalObjectString(params, "cwd") orelse return;
            @memcpy(self.cwd_storage[0..folder.len], folder);
            self.cwd_len = folder.len;
        }
    };

    fn statusOf(self: *const FakeCodexChats, chat: *const Chat) []const u8 {
        return if (!self.says_status) "another" else if (chat.running) "active" else "idle";
    }

    fn deinit(self: *FakeCodexChats) void {
        self.log.deinit(std.testing.allocator);
    }

    fn clearLog(self: *FakeCodexChats) void {
        self.log.clearRetainingCapacity();
    }

    fn asked(self: *FakeCodexChats, what: []const u8) usize {
        return std.mem.count(u8, self.log.items, what);
    }

    fn ok(arena: std.mem.Allocator, id: i64, result: []const u8) ![]const u8 {
        return arena.print("{{\"id\":{d},\"result\":{s}}}", .{ id, result });
    }

    fn left(self: *FakeCodexChats, connection: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.chats) |*chat| if (chat.opener == connection) {
            chat.open = false;
        };
    }

    fn waitIfHeld(self: *FakeCodexChats, method: []const u8, stopping: *const std.atomic.Value(bool)) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!std.mem.eql(u8, method, self.holds orelse return)) return;
        self.held += 1;
        while (self.holds != null and !stopping.load(.acquire)) {
            self.mutex.unlock();
            defer self.mutex.lock();
            sleepMs(2);
        }
    }

    /// Lets go what `holds` holds.
    fn goOn(self: *FakeCodexChats) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.holds = null;
        self.held = 0;
    }

    /// Waits until Codex was asked `what` so often, held requests included.
    fn waitAsked(self: *FakeCodexChats, what: union(enum) { held, request: []const u8 }, times: usize) !void {
        for (0..5_000) |_| {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if ((switch (what) {
                    .held => self.held,
                    .request => |text| self.asked(text),
                }) >= times) return;
            }
            sleepMs(2);
        }
        return error.CodexWasNotAsked;
    }

    fn answer(self: *FakeCodexChats, arena: std.mem.Allocator, connection: usize, id: i64, method: []const u8, params: std.json.Value, raw: []const u8) ![]const []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.log.appendSlice(std.testing.allocator, raw);
        try self.log.append(std.testing.allocator, '\n');
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        var out: std.ArrayList([]const u8) = .empty;
        if (params == .array) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"expected struct\"}}}}", .{id}));
        } else if (is(method, "initialize")) {
            // The last one is closed already, unless a test makes several.
            if (!self.several) for (&self.chats) |*chat| {
                chat.open = false;
            };
            try out.append(arena, try ok(arena, id, try arena.print("{{\"userAgent\":\"editorts_native/{s} (Test 1; x86_64) x\"}}", .{self.version})));
        } else if (is(method, "config/read")) {
            try out.append(arena, try ok(arena, id, try arena.print(
                "{{\"config\":{{\"apps\":{s},\"mcp_servers\":{{\"verde\":{s}}}}},\"layers\":[{{\"name\":{{\"type\":\"project\"}},\"disabledReason\":\"not trusted\",\"config\":{{\"mcp_servers\":{{{s}}}}}}},{{\"name\":{{\"type\":\"{s}\"}},\"config\":{{\"mcp_servers\":{{\"verde\":{{}}}}}}}},{{\"name\":{{\"type\":\"system\"}},\"config\":{{}}}}]}}",
                .{ if (getOptionalObjectString(params, "cwd") == null) self.apps else self.project_apps orelse self.apps, self.verde, if (self.project_verde) "\"verde\":{}" else "\"other\":{}", self.layer },
            )));
        } else if (is(method, "configRequirements/read")) {
            try out.append(arena, try ok(arena, id, if (self.allows_only) |only|
                try arena.print("{{\"requirements\":{{\"allowedApprovalsReviewers\":[\"{s}\"]}}}}", .{only})
            else
                "{\"requirements\":null}"));
        } else if (is(method, "thread/settings/update")) {
            if (self.keeps_access) {
                try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"unknown variant\"}}}}", .{id}));
                return out.items;
            }
            const chat = self.named(params);
            chat.reviewer = self.reviewerFor(getOptionalObjectString(params, "approvalsReviewer"));
            if (getOptionalObjectString(params, "approvalPolicy")) |policy| chat.full_access = is(policy, "never");
            try out.append(arena, try ok(arena, id, "{}"));
        } else if (is(method, "thread/loaded/list") and self.says_loaded == .not_at_all) {
            return out.items;
        } else if (is(method, "thread/loaded/list") and self.says_loaded == .unreadably) {
            try out.append(arena, try ok(arena, id, "{}"));
        } else if (is(method, "thread/loaded/list") and self.says_loaded == .with_an_error) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"busy\"}}}}", .{id}));
        } else if (is(method, "thread/unarchive") and !self.named(params).archived) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"no archived rollout found for thread id {s}\"}}}}", .{ id, getOptionalObjectString(params, "threadId").? }));
        } else if (is(method, "thread/unarchive")) {
            if (self.refuses_unarchive) {
                try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"failed\"}}}}", .{id}));
                return out.items;
            }
            const chat = self.named(params);
            chat.archived = false;
            if (self.others_load != 0 and chat.parent == null) {
                self.others_load -= 1;
                chat.loaded = true;
            }
            try out.append(arena, try ok(arena, id, "{\"thread\":{}}"));
        } else if (is(method, "thread/archive")) {
            const index = self.indexOf(params);
            const chat = &self.chats[index];
            if (self.archives == .silently) {
                // It takes the chat out of its list before it ends it.
                chat.loaded = false;
                chat.archived = true;
                return out.items;
            }
            if (chat.unsaved != 0 or chat.archived) {
                chat.unsaved -|= 1;
                try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"no rollout found for thread id c-{d}\"}}}}", .{ id, index }));
                return out.items;
            }
            for (self.chats[0..self.count], 0..) |*other, number| {
                if (number != index and (self.archives == .alone or !self.isBelow(number, index) or other.unsaved != 0)) continue;
                other.archived = true;
                other.loaded = false;
                other.open = false;
                other.background = false;
                other.running = false;
            }
            try out.append(arena, try ok(arena, id, "{}"));
        } else if (is(method, "thread/list") and self.lists_archived) {
            var found: std.ArrayList(u8) = .empty;
            for (self.chats[0..self.count], 0..) |chat, index| if (chat.archived and chat.parent != null)
                try found.print(arena, "{s}{s}", .{ if (found.items.len == 0) "" else ",", try self.agent(arena, index) });
            try out.append(arena, try ok(arena, id, try arena.print("{{\"data\":[{s}],\"nextCursor\":null}}", .{found.items})));
        } else if (is(method, "thread/resume") and self.named(params).archived and !self.loads_archived) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"no rollout found for thread id {s}\"}}}}", .{ id, getOptionalObjectString(params, "threadId").? }));
        } else if ((is(method, "thread/goal/get") and self.named(params).archived) or is(method, "thread/list")) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"thread not found\"}}}}", .{id}));
        } else if (is(method, "thread/goal/get") or is(method, "thread/goal/set")) {
            const chat = self.named(params);
            if (is(method, "thread/goal/set") and !self.keeps_goal) chat.goal_active = !is(getOptionalObjectString(params, "status") orelse "active", "paused");
            if (is(method, "thread/goal/set") and self.goals_begin and chat.goal_active) chat.running = true;
            try out.append(arena, try ok(arena, id, if (chat.goal_active) "{\"goal\":{\"objective\":\"g\",\"status\":\"active\"}}" else "{\"goal\":{\"objective\":\"g\",\"status\":\"paused\"}}"));
        } else if (is(method, "thread/turns/list")) {
            try out.append(arena, try ok(arena, id, if (self.named(params).running) "{\"data\":[{\"id\":\"old\",\"status\":\"inProgress\"}]}" else "{\"data\":[{\"id\":\"old\",\"status\":\"completed\"}]}"));
        } else if (self.commands_stay and (is(method, "review/start") or is(method, "thread/compact/start") or is(method, "thread/shellCommand"))) {
            // A review names another turn than the one that can be ended.
            try out.append(arena, try ok(arena, id, "{\"turn\":{\"id\":\"first\"}}"));
            for ([_][]const u8{ "first", "last" }) |turn| try out.append(arena, try arena.print("{{\"method\":\"turn/started\",\"params\":{{\"threadId\":\"c-{d}\",\"turn\":{{\"id\":\"{s}\"}}}}}}", .{ self.indexOf(params), turn }));
        } else if (is(method, "turn/interrupt") and (self.resumes_goals or self.goals_begin)) {
            self.named(params).running = false;
            try out.append(arena, try ok(arena, id, "{}"));
        } else if (is(method, "review/start")) {
            try out.append(arena, try ok(arena, id, "{}"));
            if (self.asks == null) try out.append(arena, LAST_TURN_OVER) else try self.ask(arena, &out);
        } else if (is(method, "thread/loaded/list")) {
            if (self.says_loaded == .late) sleepMs(CHAT_KEY_IDLE_TIMEOUT_MS + 300);
            var ids: std.ArrayList(u8) = .empty;
            for (self.chats[0..self.count], 0..) |chat, index| if (chat.loaded)
                try ids.print(arena, "{s}\"c-{d}\"", .{ if (ids.items.len == 0) "" else ",", index });
            try out.append(arena, try ok(arena, id, try arena.print("{{\"data\":[{s}],\"nextCursor\":null}}", .{ids.items})));
            if (self.says_loaded != .outdated) return out.items;
            if (self.keeps_outdated != 0) self.keeps_outdated -= 1 else for (self.chats[0..self.count], 0..) |*chat, index| if (chat.loaded) {
                chat.loaded = false;
                try out.append(arena, try notLoaded(arena, index));
            };
        } else if (is(method, "thread/backgroundTerminals/list") and !self.lists_background) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"unknown variant\"}}}}", .{id}));
        } else if (is(method, "thread/backgroundTerminals/list")) {
            const chat = self.named(params);
            try out.append(arena, try ok(arena, id, if (chat.background) "{\"data\":[{\"itemId\":\"i\"}],\"nextCursor\":null}" else "{\"data\":[],\"nextCursor\":null}"));
        } else if (is(method, "thread/read") and (!std.mem.startsWith(u8, getOptionalObjectString(params, "threadId").?, "c-") or self.named(params).unreadable)) {
            try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"thread not found\"}}}}", .{id}));
            if (self.asks != null) try out.append(arena, LAST_QUESTION);
        } else if (is(method, "thread/read")) {
            const parent = self.named(params).parent;
            const name = getOptionalObjectString(params, "threadId").?;
            defer if (self.asks != null and (parent orelse 0) == 0) out.append(arena, LAST_QUESTION) catch unreachable;
            try out.append(arena, try ok(arena, id, if (parent != null)
                try arena.print("{{\"thread\":{s}}}", .{try self.agent(arena, self.indexOf(params))})
            else
                try arena.print("{{\"thread\":{{\"id\":\"{s}\",\"status\":{{\"type\":\"{s}\"}},\"source\":{s},\"sessionId\":\"{s}\",\"cwd\":\"{s}\"}}}}", .{ name, self.statusOf(self.named(params)), self.named(params).source, name, self.named(params).cwd() })));
        } else if (is(method, "thread/start") or is(method, "thread/resume")) {
            const starting = is(method, "thread/start");
            const config = getObjectField(params, "config");
            if (config != null and self.refuses_key and config.?.object.contains("mcp_servers.verde.url")) {
                try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"invalid transport\"}}}}", .{id}));
                return out.items;
            }
            if (starting) self.count += 1;
            const index = if (starting) self.count - 1 else self.indexOf(params);
            const chat = &self.chats[index];
            const tier: ?[]const u8 = if (getObjectField(params, "serviceTier")) |value| (if (value == .string) "fast" else "standard") else null;
            const same_tier = tier == null or (self.keeps_same_tier and chat.tier != null and is(chat.tier.?, tier.?));
            const named_reviewer = getOptionalObjectString(params, "approvalsReviewer");
            const same_reviewer = named_reviewer == null or chat.reviewer == null or is(chat.reviewer.?, self.reviewerFor(named_reviewer));
            const folder = getOptionalObjectString(params, "cwd") orelse chat.cwd();
            const overrides = (config != null or !same_tier or !same_reviewer or !is(folder, chat.cwd())) and !chat.open;
            if (!chat.loaded or (overrides and !self.open_elsewhere)) {
                if (chat.loaded) try out.append(arena, try notLoaded(arena, index));
                if (chat.background) chat.killed = true;
                chat.* = .{ .loaded = true, .killed = chat.killed, .parent = chat.parent, .source = chat.source, .tier = tier orelse chat.tier, .reviewer = if (named_reviewer == null and chat.reviewer != null) chat.reviewer else self.reviewerFor(named_reviewer), .loads = chat.loads + 1, .left_out = if (config) |value| getObjectField(value, "projects") != null else false, .cwd_storage = chat.cwd_storage, .cwd_len = chat.cwd_len, .full_access = if (starting) false else chat.full_access, .running = chat.running, .goal_active = chat.goal_active, .has_goal = chat.has_goal, .archived = chat.archived, .unsaved = chat.unsaved };
                chat.enter(params);
                if (config) |value| chat.limited = value.object.contains("sandbox_workspace_write.exclude_slash_tmp") and value.object.contains("sandbox_workspace_write.exclude_tmpdir_env_var") and value.object.contains("sandbox_workspace_write.writable_roots") and
                    std.mem.eql(u8, getOptionalObjectString(value, "sandbox_mode") orelse "", "workspace-write") and std.mem.eql(u8, getOptionalObjectString(value, "approval_policy") orelse "", "on-request");
                if (chat.limited and !chat.running) chat.full_access = false;
                if (self.resumes_goals and chat.has_goal) {
                    chat.goal_active = true;
                    chat.running = true;
                }
                if (config) |value| if (getOptionalObjectString(value, "shell_environment_policy.set.TMPDIR")) |path| {
                    chat.temp = @splat(0);
                    @memcpy(chat.temp.?[0..path.len], path);
                };
                if (config) |value| if (getOptionalObjectString(value, "mcp_servers.verde.http_headers.X-Verde-Chat-Key")) |key| {
                    chat.key = key[0..chat_keys.KEY_LEN].*;
                    chat.told_timeout = if (value.object.get("mcp_servers.verde.tool_timeout_sec")) |seconds| seconds.integer else null;
                    chat.promised = try std.fmt.parseInt(i64, getOptionalObjectString(value, "mcp_servers.verde.http_headers.X-Verde-Tool-Timeout").?, 10);
                    // The key never goes without where it may go.
                    try std.testing.expectEqualStrings(URL, getOptionalObjectString(value, "mcp_servers.verde.url").?);
                    try std.testing.expectEqualStrings("local", getOptionalObjectString(value, "mcp_servers.verde.environment_id").?);
                };
            }
            chat.open = true;
            chat.opener = connection;
            if (!starting and !self.says_resumed) return out.items;
            const reviewer = if (self.says_reviewer) try arena.print(",\"approvalsReviewer\":\"{s}\"", .{chat.reviewer orelse self.reviewerFor(null)}) else "";
            try out.append(arena, try ok(arena, id, try arena.print("{{\"thread\":{{\"id\":\"c-{d}\",\"status\":{{\"type\":\"{s}\"}}}},\"cwd\":\"{s}\",\"approvalPolicy\":\"{s}\"{s}}}", .{
                index,
                if (chat.running) "active" else "idle",
                chat.cwd(),
                if (chat.full_access) "never" else "on-request",
                reviewer,
            })));
        } else if (is(method, "thread/unsubscribe")) {
            self.named(params).open = false;
            try out.append(arena, try ok(arena, id, "{\"status\":\"unsubscribed\"}"));
        } else if (is(method, "review/start")) {
            try out.append(arena, try ok(arena, id, "{\"turn\":{\"id\":\"t\"}}"));
            try out.append(arena, try arena.print("{{\"method\":\"thread/status/changed\",\"params\":{{\"threadId\":\"c-{d}\",\"status\":{{\"type\":\"idle\"}}}}}}", .{self.indexOf(params)}));
        } else if (is(method, "thread/compact/start")) {
            try out.append(arena, try ok(arena, id, "{}"));
            try out.append(arena, try arena.print("{{\"method\":\"turn/completed\",\"params\":{{\"threadId\":\"c-{d}\",\"turn\":{{\"id\":\"t\",\"status\":\"completed\"}}}}}}", .{self.indexOf(params)}));
        } else if (is(method, "thread/shellCommand")) {
            try out.append(arena, try ok(arena, id, "{}"));
            try out.append(arena, try arena.print("{{\"method\":\"item/completed\",\"params\":{{\"threadId\":\"c-{d}\",\"item\":{{\"type\":\"commandExecution\"}}}}}}", .{self.indexOf(params)}));
        } else if (is(method, "turn/start")) {
            const index = self.indexOf(params);
            self.chats[index].enter(params);
            if (self.refuses_turn) |message| {
                try out.append(arena, try arena.print("{{\"id\":{d},\"error\":{{\"code\":-32600,\"message\":\"{s}\"}}}}", .{ id, message }));
                return out.items;
            }
            try out.append(arena, try ok(arena, id, "{\"turn\":{\"id\":\"t\"}}"));
            if (self.asks != null) {
                try self.ask(arena, &out);
                return out.items;
            }
            if (self.during_turn) |what| {
                if (what == .goal) {
                    // Codex says so again and again while it works.
                    for (0..2) |_| try out.append(arena, try arena.print("{{\"method\":\"thread/goal/updated\",\"params\":{{\"threadId\":\"c-{d}\",\"goal\":{{\"status\":\"active\"}}}}}}", .{index}));
                    try out.append(arena, try arena.print("{{\"method\":\"turn/completed\",\"params\":{{\"threadId\":\"c-{d}\",\"turn\":{{\"id\":\"t\",\"status\":\"completed\"}}}}}}", .{index}));
                    return out.items;
                }
                try out.append(arena, switch (what) {
                    .goal => unreachable,
                    .sub_agent_review => "{\"method\":\"item/autoApprovalReview/started\",\"params\":{\"threadId\":\"kid\",\"turnId\":\"kid-turn\"}}",
                    .other_reviewer => try arena.print("{{\"method\":\"thread/settings/updated\",\"params\":{{\"threadId\":\"c-{d}\",\"threadSettings\":{{\"approvalPolicy\":\"on-request\",\"approvalsReviewer\":\"auto_review\"}}}}}}", .{index}),
                });
                return out.items;
            }
            try out.append(arena, try arena.print("{{\"method\":\"turn/completed\",\"params\":{{\"threadId\":\"c-{d}\",\"turn\":{{\"id\":\"t\",\"status\":\"completed\"}}}}}}", .{index}));
        } else try out.append(arena, try ok(arena, id, "{}"));
        return out.items;
    }

    fn isBelow(self: *const FakeCodexChats, index: usize, above: usize) bool {
        var next = self.chats[index].parent;
        while (next) |parent| : (next = self.chats[parent].parent) if (parent == above) return true;
        return false;
    }

    /// A sub-agent as Codex describes it.
    fn agent(self: *const FakeCodexChats, arena: std.mem.Allocator, index: usize) ![]const u8 {
        const parent = self.chats[index].parent.?;
        return if (self.parent_in_source)
            arena.print("{{\"id\":\"c-{d}\",\"status\":{{\"type\":\"{s}\"}},\"source\":{{\"subAgent\":{{\"thread_spawn\":{{\"parent_thread_id\":\"c-{d}\",\"depth\":1}}}}}}}}", .{ index, self.statusOf(&self.chats[index]), parent })
        else
            arena.print("{{\"id\":\"c-{d}\",\"status\":{{\"type\":\"{s}\"}},\"source\":{{\"subAgent\":{{}}}},\"sessionId\":\"c-{d}\",\"parentThreadId\":\"c-{d}\"}}", .{ index, self.statusOf(&self.chats[index]), parent, parent });
    }

    fn notLoaded(arena: std.mem.Allocator, index: usize) ![]const u8 {
        return arena.print("{{\"method\":\"thread/status/changed\",\"params\":{{\"threadId\":\"c-{d}\",\"status\":{{\"type\":\"notLoaded\"}}}}}}", .{index});
    }

    fn ask(self: *const FakeCodexChats, arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
        const question = self.asks.?;
        const about = if (question.thread) |name| try arena.print("\"threadId\":\"{s}\",", .{name}) else "";
        try out.append(arena, try arena.print("{{\"id\":900,\"method\":\"{s}\",\"params\":{{{s}\"serverName\":\"s\",\"message\":\"m\",\"command\":\"x\",\"permissions\":{s}}}}}", .{ question.method, about, MORE_ACCESS }));
        if (question.thread == null or std.mem.eql(u8, question.thread.?, "c-0")) try out.append(arena, LAST_QUESTION);
    }

    const MORE_ACCESS = "{\"network\":null,\"fileSystem\":{\"read\":null,\"write\":[\"/a\"]}}";
    const GIVES_ACCESS = "{\"id\":900,\"result\":{\"permissions\":" ++ MORE_ACCESS ++ ",\"scope\":\"turn\"}}";
    const GIVES_NOTHING = "{\"id\":900,\"result\":{\"permissions\":{},\"scope\":\"turn\"}}";
    const LAST_QUESTION = "{\"id\":901,\"method\":\"later/kind\",\"params\":{\"threadId\":\"c-0\"}}";
    const LAST_TURN_OVER = "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"c-0\",\"turn\":{\"id\":\"t\",\"status\":\"completed\"}}}";

    /// The client's answer to a request of Codex's.
    fn answered(self: *FakeCodexChats, id: i64, raw: []const u8) !?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.log.appendSlice(std.testing.allocator, raw);
        try self.log.append(std.testing.allocator, '\n');
        return if (id == 901) LAST_TURN_OVER else null;
    }

    fn reviewerFor(self: *const FakeCodexChats, named_reviewer: ?[]const u8) []const u8 {
        if (self.allows_only) |only| return only;
        return if (self.ignores_reviewer) self.prefers else if (named_reviewer) |_| "user" else self.prefers;
    }

    fn indexOf(_: *FakeCodexChats, params: std.json.Value) usize {
        return std.fmt.parseInt(usize, getOptionalObjectString(params, "threadId").?[2..], 10) catch unreachable;
    }

    fn named(self: *FakeCodexChats, params: std.json.Value) *Chat {
        return &self.chats[self.indexOf(params)];
    }
};

/// What the daemon keeps for its chats, and a turn worker's use of Codex.
const ChatKeyTest = struct {
    registry: chat_keys.Registry = .{},
    codex: FakeCodexChats = .{},
    server: FakeAppServer = undefined,
    token: [SOCKET_TOKEN_LEN]u8 = undefined,

    const allocator = std.testing.allocator;

    fn start(self: *ChatKeyTest, locked: bool) !void {
        self.token = try newSocketToken();
        self.server = .{ .threaded = .init(allocator, .{}), .token = if (locked) &self.token else null, .chats = &self.codex };
        try self.server.start();
        errdefer self.server.stop();
        test_verde_url = FakeCodexChats.URL;
        try adoptOwnedServerForTest(self.server.url, if (locked) &self.token else null);
    }

    fn stop(self: *ChatKeyTest) void {
        shutdownOwnedServer();
        test_verde_url = null;
        self.server.stop();
        self.codex.deinit();
        self.registry.deinit(allocator);
    }

    fn chat(name: []const u8) chat_keys.Chat {
        return .{ .workspace_id = "ws", .thread_id = name };
    }

    /// One turn, on a connection of its own as in the daemon.
    fn turn(self: *ChatKeyTest, name: []const u8, thread_id: ?[]const u8, tier: ?provider_types.ServiceTier) !codex_chat_keys.Outcome {
        return self.turnIn("/repo", name, thread_id, tier);
    }

    fn turnIn(self: *ChatKeyTest, cwd: []const u8, name: []const u8, thread_id: ?[]const u8, tier: ?provider_types.ServiceTier) !codex_chat_keys.Outcome {
        var outcome: std.atomic.Value(codex_chat_keys.Outcome) = .init(.undecided);
        codex_chat_keys.setTurn(.{ .registry = &self.registry, .allocator = allocator, .chat = chat(name), .outcome = &outcome });
        defer codex_chat_keys.setTurn(null);
        const result = try prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = cwd, .service_tier = tier });
        defer allocator.free(result.thread_id);
        defer allocator.free(result.reply_text);
        if (thread_id) |id| try std.testing.expectEqualStrings(id, result.thread_id);
        return outcome.load(.acquire);
    }

    fn prompt(request: provider_types.SendPromptRequest) !provider_types.SendPromptResult {
        var client = try Client.init(allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        return client.sendPrompt(allocator, request);
    }

    /// From here on only what the project does to the chat counts.
    fn forgetFullAccess(thread_id: []const u8) !void {
        var use: codex_full_access.Use = .{};
        defer use.release();
        if (try codex_full_access.take(shared_server_state.generation, thread_id, &use, .message, false) == .first_supervised) codex_full_access.switched(&use, true);
    }

    /// Whose key the app-server holds for a conversation, if it still works.
    fn holder(self: *ChatKeyTest, index: usize) !?[]const u8 {
        const key = self.codex.chats[index].key orelse return null;
        const live = struct {
            fn live(_: void, _: std.mem.Allocator, owner: chat_keys.Chat, _: ?[]const u8) error{OutOfMemory}!?[]const u8 {
                return owner.thread_id;
            }
        }.live;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const found = (try self.registry.resolve(arena_state.allocator(), &key, {}, live)) orelse return null;
        for ([_][]const u8{ "boss", "peer", "third" }) |name| if (std.mem.eql(u8, name, found.chat.thread_id)) return name;
        return null;
    }

    fn expectHolder(self: *ChatKeyTest, name: ?[]const u8, index: usize) !void {
        const found = try self.holder(index);
        if (name) |value| return std.testing.expectEqualStrings(value, found orelse return error.NoKey);
        try std.testing.expect(found == null);
    }
};

test "a chat in a Codex that isn't Verde's says once that it had full access before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    try tmp.dir.createDirPath(std.testing.io, ".codex/rules");

    const Chat = struct {
        t: *ChatKeyTest,
        lines: usize = 0,
        project_lines: usize = 0,
        /// What Codex had to do before this.
        earlier: usize = 0,
        cwd: []const u8 = "/repo",

        fn event(context: ?*anyopaque, update: provider_types.StreamEvent) void {
            const chat: *@This() = @ptrCast(@alignCast(context.?));
            if (update != .message) return;
            if (std.mem.eql(u8, update.message.body, codex_full_access.LINE)) {
                chat.lines += 1;
                // The person reads it before Codex has the message or command.
                std.testing.expectEqual(chat.earlier, chat.begun()) catch unreachable;
            }
            if (std.mem.startsWith(u8, update.message.body, "This project has its own Codex settings")) chat.project_lines += 1;
        }

        fn connect(chat: *@This()) !Client {
            return Client.init(allocator, .{ .launch_on_connect = false, .websocket_url = chat.t.server.url });
        }

        fn send(chat: *@This(), thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy) !void {
            return chat.sendAs(thread_id, policy, false);
        }

        fn sendAs(chat: *@This(), thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy, side_reply: bool) !void {
            chat.earlier = chat.begun();
            var client = try chat.connect();
            defer client.deinit();
            const result = try client.sendPrompt(allocator, .{
                .prompt = "hi",
                .thread_id = thread_id,
                .cwd = chat.cwd,
                .approval_policy = policy,
                .sandbox_mode = if (policy == .never) .danger_full_access else .workspace_write,
                .mid_task_reply = side_reply,
                .stream_context = chat,
                .on_stream_event = event,
            });
            allocator.free(result.thread_id);
            allocator.free(result.reply_text);
        }

        fn command(chat: *@This(), id: provider_types.ProviderSlashCommandId, supervised: bool) !void {
            chat.earlier = chat.begun();
            var client = try chat.connect();
            defer client.deinit();
            // A supervised chat gets no goal.
            const begins: usize = if (id == .goal and supervised) 0 else 1;
            const result = try client.runSlashCommand(allocator, .{
                .command = id,
                .thread_id = "c-0",
                .raw_text = "",
                .args = if (id == .goal) "x" else "",
                .supervised = supervised,
                .on_stream_event = if (supervised) event else null,
                .stream_context = chat,
            });
            result.deinit(allocator);
            try std.testing.expectEqual(chat.earlier + begins, chat.begun());
        }

        fn begun(chat: *@This()) usize {
            return chat.t.codex.asked("\"turn/start\"") + chat.t.codex.asked("\"review/start\"") + chat.t.codex.asked("\"thread/goal/set\"") - chat.t.codex.asked("\"status\":\"paused\"");
        }

        fn said(chat: *@This(), count: usize) !void {
            try std.testing.expectEqual(count, chat.lines);
            chat.lines = 0;
        }
    };
    var t: ChatKeyTest = .{ .codex = .{ .version = "0.180.0" } };
    try t.start(false);
    defer t.stop();
    var seen: Chat = .{ .t = &t };

    // Never full access: not after a command that loads the chat either, nor
    // for a side reply.
    try seen.send(null, .on_request);
    for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |id| {
        t.codex.chats[0].loaded = false;
        try seen.command(id, true);
    }
    try seen.send("c-0", .on_request);
    try seen.sendAs("c-0", .never, true);
    try seen.send("c-0", .on_request);
    try seen.said(0);

    // Once per switch, there and back twice, and for that chat only.
    try seen.send(null, .on_request);
    for (0..2) |_| {
        for (0..2) |_| try seen.send("c-0", .never);
        try seen.said(0);
        try seen.send("c-1", .on_request);
        try seen.said(0);
        try seen.send("c-0", .on_request);
        try seen.said(1);
        try seen.send("c-0", .on_request);
        try seen.said(0);
    }

    // A refused message in between doesn't lose it. Refused by Codex itself, it
    // has said so already.
    for ([_]bool{ false, true }) |by_codex| {
        try seen.send("c-0", .never);
        t.codex.says_reviewer = by_codex;
        t.codex.refuses_turn = if (by_codex) "no" else null;
        try std.testing.expect(if (seen.send("c-0", .on_request)) |_| false else |_| true);
        t.codex.says_reviewer = true;
        t.codex.refuses_turn = null;
        try seen.said(@intFromBool(by_codex));
        try seen.send("c-0", .on_request);
        try seen.said(@intFromBool(!by_codex));
    }

    // Beside the line about the project's settings.
    try seen.send("c-0", .never);
    seen.cwd = tmp.path;
    try seen.send("c-0", .on_request);
    try std.testing.expectEqual(@as(usize, 1), seen.project_lines);
    try seen.said(1);

    // A command that comes first says it, and then no message does. One of a
    // chat that has full access doesn't.
    for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |id| {
        try seen.send("c-0", .never);
        try seen.command(id, false);
        try seen.said(0);
        try seen.command(id, true);
        try seen.said(1);
        try seen.command(id, true);
        try seen.send("c-0", .on_request);
        try seen.said(0);
    }

    // What the chat runs there isn't Verde's to end.
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"thread/archive\""));
}

/// Messages and commands for one Codex chat, each on a thread and a connection
/// of its own as in the daemon.
const AtOnceTest = struct {
    keys: ChatKeyTest = .{ .codex = .{ .count = 1, .version = "0.180.0", .several = true } },

    const allocator = std.testing.allocator;

    const Job = struct {
        what: union(enum) { message, command: provider_types.ProviderSlashCommandId } = .message,
        args: []const u8 = "",
        supervised: bool = false,
        spares: bool = false,
        new: bool = false,
        /// What the chat's saved access is by the time it is asked for.
        access: provider_types.ChatAccess = .full_access,
        /// What it is from the second time on.
        later: ?provider_types.ChatAccess = null,
        thread: ?std.Thread = null,
        stop: std.atomic.Value(bool) = .init(false),
        waits: std.atomic.Value(usize) = .init(0),
        lines: std.atomic.Value(usize) = .init(0),
        line: []u8 = &.{},
        goals_paused: std.atomic.Value(usize) = .init(0),
        asked_access: std.atomic.Value(usize) = .init(0),
        /// The conversations the daemon heard of.
        told_ids: std.atomic.Value(usize) = .init(0),
        failure: ?anyerror = null,
        notice: []u8 = &.{},
        body: []u8 = &.{},

        fn begin(job: *Job) !void {
            job.thread = try std.Thread.spawn(.{}, work, .{job});
        }

        fn end(job: *Job) !void {
            job.thread.?.join();
            job.thread = null;
            if (job.failure) |err| return err;
        }

        fn run(job: *Job) !void {
            job.work();
            if (job.failure) |err| return err;
        }

        fn forget(job: *Job) void {
            if (job.thread) |thread| thread.join();
            allocator.free(job.line);
            allocator.free(job.notice);
            allocator.free(job.body);
        }

        fn work(job: *Job) void {
            job.workFallible() catch |err| {
                job.failure = err;
            };
        }

        fn workFallible(job: *Job) !void {
            var client = try Client.init(allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            switch (job.what) {
                .message => {
                    const result = try client.sendPrompt(allocator, .{
                        .prompt = "hi",
                        .thread_id = if (job.new) null else "c-0",
                        .cwd = "/repo",
                        .approval_policy = if (job.supervised) .on_request else .never,
                        .sandbox_mode = if (job.supervised) .workspace_write else .danger_full_access,
                        .stream_context = job,
                        .on_stream_event = event,
                        .on_thread_id = threadId,
                        .on_should_stop = stopped,
                        .on_user_stop = stopped,
                        .chat_access = accessNow,
                        .spares_full_access = job.spares,
                    });
                    allocator.free(result.thread_id);
                    allocator.free(result.reply_text);
                },
                .command => |id| {
                    const result = try client.runSlashCommand(allocator, .{ .command = id, .thread_id = "c-0", .raw_text = "", .args = job.args, .supervised = job.supervised, .on_stream_event = event, .stream_context = job, .chat_access = accessNow, .spares_full_access = job.spares });
                    defer result.deinit(allocator);
                    job.notice = try allocator.dupe(u8, result.notice.?);
                    job.body = try allocator.dupe(u8, result.transcript_body orelse "");
                },
            }
        }

        fn event(context: ?*anyopaque, update: provider_types.StreamEvent) void {
            const job: *Job = @ptrCast(@alignCast(context.?));
            if (update != .message) return;
            for ([_][]const u8{ WAITS_FOR_REVIEW, WAITS_FOR_CHAT }) |text| if (std.mem.eql(u8, text, update.message.body)) {
                _ = job.waits.fetchAdd(1, .acq_rel);
            };
            if (std.mem.startsWith(u8, update.message.body, "Before going on supervised")) {
                _ = job.lines.fetchAdd(1, .acq_rel);
                allocator.free(job.line);
                job.line = allocator.dupe(u8, update.message.body) catch unreachable;
            }
            if (std.mem.eql(u8, update.message.title, GOAL_PAUSED_TITLE)) _ = job.goals_paused.fetchAdd(1, .acq_rel);
        }

        fn threadId(context: ?*anyopaque, _: []const u8) void {
            const job: *Job = @ptrCast(@alignCast(context.?));
            _ = job.told_ids.fetchAdd(1, .acq_rel);
        }

        fn stopped(context: ?*anyopaque) bool {
            const job: *Job = @ptrCast(@alignCast(context.?));
            return job.stop.load(.acquire);
        }

        fn accessNow(context: ?*anyopaque) provider_types.ChatAccess {
            const job: *Job = @ptrCast(@alignCast(context.?));
            const before = job.asked_access.fetchAdd(1, .acq_rel);
            return if (before == 0) job.access else job.later orelse job.access;
        }

        /// Until it says that it waits.
        fn waitsNow(job: *Job) !void {
            for (0..5_000) |_| {
                if (job.waits.load(.acquire) != 0) return;
                sleepMs(2);
            }
            return error.DoesNotWait;
        }
    };

    fn codex(self: *AtOnceTest) *FakeCodexChats {
        return &self.keys.codex;
    }

    const FULL: Job = .{};
    const SUPERVISED: Job = .{ .supervised = true };

    /// The caller owns what it says.
    fn once(job: Job) !Job {
        var own = job;
        errdefer own.forget();
        try own.run();
        return own;
    }

    /// Whatever fails, nothing is left waiting.
    fn stop(self: *AtOnceTest, jobs: []const *Job) void {
        self.codex().goOn();
        self.codex().shell_ends.store(true, .release);
        for (jobs) |job| job.stop.store(true, .release);
        codex_full_access.endCommands(shared_server_state.generation, "c-0");
        for (jobs) |job| job.forget();
        self.keys.stop();
    }
};

test "a supervised message waits until its Codex chat has nothing at work with full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: AtOnceTest = .{};
    try t.keys.start(true);
    var full: AtOnceTest.Job = .{};
    var waiting: AtOnceTest.Job = .{ .supervised = true };
    var refused: AtOnceTest.Job = .{ .supervised = true, .what = .{ .command = .compact } };
    var next: AtOnceTest.Job = .{ .supervised = true };
    defer t.stop(&.{ &full, &waiting, &refused, &next });
    const codex = t.codex();

    codex.holds = "turn/start";
    try full.begin();
    try codex.waitAsked(.held, 1);
    try waiting.begin();
    try waiting.waitsNow();
    // Nobody could stop a command that waits.
    try refused.run();
    try std.testing.expectEqualStrings("Thread context not compacted.", refused.notice);
    try std.testing.expectEqualStrings(codex_reviewer.refusalText(error.CodexChatBusy).?, refused.body);
    try std.testing.expectEqual(@as(usize, 0), codex.asked("\"turn/start\""));
    codex.goOn();
    try full.end();
    try waiting.end();
    try std.testing.expectEqual(@as(usize, 2), codex.asked("\"turn/start\""));
    try std.testing.expectEqual(@as(usize, 1), waiting.waits.load(.acquire));
    // Only then what the chat still has with full access is ended.
    try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    const log = codex.log.items;
    try std.testing.expect(std.mem.indexOf(u8, log, "\"turn/start\"").? < std.mem.indexOf(u8, log, "\"thread/archive\"").?);
    // What is supervised waits for nothing.
    codex.holds = "turn/start";
    try next.begin();
    try codex.waitAsked(.held, 1);
    var beside: AtOnceTest.Job = .{ .supervised = true, .what = .{ .command = .compact } };
    defer beside.forget();
    try beside.run();
    try std.testing.expectEqualStrings("Compacted thread context.", beside.notice);
    codex.goOn();
    try next.end();
    try std.testing.expectEqual(@as(usize, 0), next.waits.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
}

test "Stop of a message that waits for a Codex command ends the command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { command: provider_types.ProviderSlashCommandId, notice: []const u8 }{
        .{ .command = .review, .notice = "Codex review stopped." },
        .{ .command = .compact, .notice = "Compacting stopped." },
    }) |case| {
        var t: AtOnceTest = .{};
        t.codex().commands_stay = true;
        try t.keys.start(true);
        var command: AtOnceTest.Job = .{ .what = .{ .command = case.command } };
        var second: AtOnceTest.Job = .{ .what = .{ .command = .review } };
        var refused: AtOnceTest.Job = .{ .supervised = true, .what = .{ .command = .review } };
        var waiting: AtOnceTest.Job = .{ .supervised = true };
        var next: AtOnceTest.Job = .{ .supervised = true };
        defer t.stop(&.{ &command, &second, &refused, &waiting, &next });
        const codex = t.codex();

        try command.begin();
        // Work with full access goes on beside it, as ever.
        try codex.waitAsked(.{ .request = if (case.command == .review) "\"review/start\"" else "\"thread/compact/start\"" }, 1);
        try second.begin();
        try codex.waitAsked(.{ .request = "\"review/start\"" }, if (case.command == .review) 2 else 1);
        try refused.run();
        try std.testing.expectEqualStrings(codex_reviewer.refusalText(error.CodexChatBusy).?, refused.body);

        try waiting.begin();
        try waiting.waitsNow();
        waiting.stop.store(true, .release);
        try std.testing.expectError(error.CodexTurnInterrupted, waiting.end());
        try command.end();
        try second.end();
        try std.testing.expectEqualStrings(case.notice, command.notice);
        try std.testing.expectEqualStrings(STOPPED_WITH_MESSAGE, command.body);
        // Codex takes only the id it told last.
        try std.testing.expectEqual(@as(usize, 2), codex.asked("\"turn/interrupt\""));
        try std.testing.expectEqual(@as(usize, 2), codex.asked("\"turnId\":\"last\""));
        try std.testing.expectEqual(@as(usize, 0), codex.asked("\"turn/start\""));
        try next.run();
        try std.testing.expectEqual(@as(usize, 0), next.waits.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    }
}

test "no message waits for a Codex shell command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: AtOnceTest = .{};
    t.codex().commands_stay = true;
    try t.keys.start(true);
    var shell: AtOnceTest.Job = .{ .what = .{ .command = .shell }, .args = "confirm sleep 1000" };
    var next: AtOnceTest.Job = .{ .supervised = true };
    defer t.stop(&.{ &shell, &next });
    try shell.begin();
    try t.codex().waitAsked(.{ .request = "\"thread/shellCommand\"" }, 1);
    try next.run();
    try std.testing.expectEqual(@as(usize, 1), t.codex().asked("\"thread/archive\""));
    t.codex().shell_ends.store(true, .release);
    try shell.end();
}

test "a Codex chat gets full access only while it still has it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { access: provider_types.ChatAccess, refusal: anyerror }{
        .{ .access = .supervised, .refusal = error.CodexChatLowered },
        .{ .access = .unknown, .refusal = error.CodexChatAccessUnknown },
    }) |case| {
        for ([_]struct { command: provider_types.ProviderSlashCommandId, args: []const u8 = "" }{
            .{ .command = .goal, .args = "ship it" },
            .{ .command = .compact },
            .{ .command = .review },
            .{ .command = .shell, .args = "confirm touch a" },
        }) |command| {
            var t: AtOnceTest = .{};
            try t.keys.start(true);
            var job: AtOnceTest.Job = .{ .what = .{ .command = command.command }, .args = command.args, .access = case.access };
            defer t.stop(&.{&job});
            try job.run();
            try std.testing.expectEqualStrings(codex_reviewer.refusalText(case.refusal).?, job.body);
            for ([_][]const u8{ "thread/resume", "thread/settings/update", "thread/goal", "thread/compact", "review/start", "thread/shellCommand" }) |method|
                try std.testing.expectEqual(@as(usize, 0), t.codex().asked(method));
        }
        for ([_]bool{ false, true }) |new| {
            var t: AtOnceTest = .{};
            if (new) t.codex().count = 0;
            try t.keys.start(true);
            var job: AtOnceTest.Job = .{ .new = new, .access = case.access };
            var again: AtOnceTest.Job = .{ .new = new, .supervised = true, .access = case.access };
            var next: AtOnceTest.Job = .{ .supervised = true };
            defer t.stop(&.{ &job, &again, &next });
            // The daemon sends it once more, supervised. It never hears of a
            // conversation nothing was sent to.
            try std.testing.expectError(error.CodexChatLowered, job.run());
            try std.testing.expectEqual(@as(usize, 0), job.told_ids.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), t.codex().asked("\"turn/start\""));
            try again.run();
            try std.testing.expectEqual(@as(usize, 1), again.told_ids.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), again.asked_access.load(.acquire));
            try std.testing.expectEqual(@as(usize, 1), t.codex().asked("\"turn/start\""));
            // Nothing was sent, so nothing can run with full access.
            try std.testing.expectEqual(@as(usize, 0), t.codex().asked("\"thread/archive\""));
            if (new) try std.testing.expectEqual(@as(usize, 2), t.codex().asked("\"thread/start\""));
        }
    }
}

test "the first supervised message or command ends what its Codex chat has from its time with full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const goal: AtOnceTest.Job = .{ .what = .{ .command = .goal }, .args = "status" };
    const compact: AtOnceTest.Job = .{ .what = .{ .command = .compact } };
    const review: AtOnceTest.Job = .{ .what = .{ .command = .review } };
    const shell: AtOnceTest.Job = .{ .what = .{ .command = .shell }, .args = "confirm true" };
    const Case = struct { began: AtOnceTest.Job = .{}, first: AtOnceTest.Job = .{}, old: bool = false, left: bool = true };
    for ([_]Case{
        .{},
        .{ .old = true },
        .{ .left = false },
        .{ .left = false, .old = true },
        .{ .first = goal },
        .{ .first = compact, .old = true },
        .{ .first = review },
        .{ .first = review, .old = true },
        .{ .began = goal },
        .{ .began = compact },
        .{ .began = review },
        .{ .began = shell },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var t: AtOnceTest = .{};
        const codex = t.codex();
        if (case.old) {
            codex.version = "0.115.0";
            codex.archives = .alone;
            codex.parent_in_source = true;
            codex.lists_background = false;
        }
        codex.count = 7;
        // The chat's sub-agent, one of that, another chat with its own, one of
        // the chat's that isn't loaded and one that was archived before.
        for ([_]?usize{ null, 0, 1, null, 3, 0, 0 }, 0..) |parent, index| codex.chats[index] = .{ .loaded = index != 0 and index < 5 and (case.left or index > 2), .parent = parent, .archived = index == 6 };
        try t.keys.start(true);
        defer t.stop(&.{});
        var began = try AtOnceTest.once(case.began);
        began.forget();
        codex.chats[0].background = case.left;
        codex.chats[0].goal_active = case.left;
        codex.clearLog();

        var supervised = case.first;
        supervised.supervised = true;
        var first = try AtOnceTest.once(supervised);
        defer first.forget();
        for ([_]bool{ true, false, false, true, true, false, false }, codex.chats[0..7]) |loaded, chat| try std.testing.expectEqual(loaded, chat.loaded);
        for (codex.chats[0..7], 0..) |chat, index| try std.testing.expectEqual(index == 6, chat.archived);
        try std.testing.expect(codex.chats[0].limited and !codex.chats[0].background and !codex.chats[0].goal_active);
        try std.testing.expectEqual(@as(usize, if (case.left) 1 else 0), first.goals_paused.load(.acquire));
        // In this order, and before anything goes out.
        var at: usize = 0;
        for ([_][]const u8{ if (case.left) "\"paused\"" else "\"thread/goal/get\"", "\"thread/archive\"", "\"thread/unarchive\"", "\"thread/loaded/list\"", "\"thread/resume\"" }) |request|
            at = std.mem.indexOfPos(u8, codex.log.items, at, request) orelse return error.NotAsked;
        for ([_][]const u8{ "\"turn/start\"", "\"review/start\"", "\"thread/compact/start\"" }) |request|
            if (std.mem.indexOf(u8, codex.log.items, request)) |sent| try std.testing.expect(sent > at);
        // Only this chat and what works for it.
        var requests = std.mem.splitScalar(u8, codex.log.items, '\n');
        while (requests.next()) |request| if (std.mem.indexOf(u8, request, "archive\"") != null) for ([_][]const u8{ "\"c-3\"", "\"c-4\"", "\"c-6\"" }) |other|
            try std.testing.expect(std.mem.indexOf(u8, request, other) == null);
        const says: []const u8 = if (case.old and case.left) "2 sub-agents and its background commands." else if (case.old) "Verde ended the background commands this chat may still have had." else if (case.left) "still had: 2 sub-agents and 1 command." else "";
        try std.testing.expectEqual(@as(usize, @intFromBool(says.len != 0)), first.lines.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, first.line, says) != null);

        // From then on it is a supervised chat like any other.
        codex.clearLog();
        var next = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        defer next.forget();
        try std.testing.expectEqual(@as(usize, 0), codex.asked("\"thread/archive\"") + next.lines.load(.acquire));
        // Switched there and back, all of it again.
        var full = try AtOnceTest.once(AtOnceTest.FULL);
        full.forget();
        var again = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        again.forget();
        try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    }
}

test "what is supervised only for its device ends nothing and doesn't go out while something runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const RUNS = error.CodexFullAccessRuns;
    const UNCLEAR = error.CodexFullAccessUnclear;
    const Left = enum { nothing, agent_that_is_done, command, agent_at_work, agents_command, goal, goal_from_before, message, unknown_parent, no_list, unknown_status, nothing_loaded };
    for ([_]struct { left: Left, refusal: ?anyerror = null, old: ?anyerror = null }{
        // Before 0.140 Codex doesn't say which commands run.
        .{ .left = .nothing, .old = UNCLEAR },
        .{ .left = .agent_that_is_done, .old = UNCLEAR },
        .{ .left = .command, .refusal = RUNS, .old = UNCLEAR },
        .{ .left = .agent_at_work, .refusal = RUNS, .old = RUNS },
        .{ .left = .agents_command, .refusal = RUNS, .old = UNCLEAR },
        .{ .left = .goal, .refusal = RUNS, .old = RUNS },
        .{ .left = .goal_from_before, .refusal = RUNS, .old = RUNS },
        .{ .left = .message, .refusal = RUNS, .old = RUNS },
        .{ .left = .unknown_parent, .refusal = UNCLEAR, .old = UNCLEAR },
        .{ .left = .no_list, .refusal = UNCLEAR, .old = UNCLEAR },
        .{ .left = .unknown_status, .refusal = UNCLEAR, .old = UNCLEAR },
        .{ .left = .nothing_loaded },
    }) |case| for ([_]bool{ false, true }) |old| {
        errdefer std.debug.print("{t} {}\n", .{ case.left, old });
        const refusal = if (old) case.old else case.refusal;
        var t: AtOnceTest = .{};
        const codex = t.codex();
        codex.lists_background = !old;
        codex.count = 4;
        const has_agents = switch (case.left) {
            .agent_that_is_done, .agent_at_work, .agents_command => true,
            else => false,
        };
        // A sub-agent, one of that, and another chat, which is at work.
        codex.chats[1] = .{ .loaded = has_agents, .parent = 0 };
        codex.chats[2] = .{ .loaded = has_agents, .parent = 1 };
        codex.chats[3] = .{ .loaded = true, .running = true, .background = true };
        try t.keys.start(true);
        var full: AtOnceTest.Job = .{};
        defer t.stop(&.{&full});
        if (case.left == .message) {
            codex.holds = "turn/start";
            try full.begin();
            try codex.waitAsked(.held, 1);
        } else if (case.left != .goal_from_before) try full.run();
        const chats = &codex.chats;
        switch (case.left) {
            .command => chats[0].background = true,
            .agent_at_work => chats[2].running = true,
            .agents_command => chats[2].background = true,
            .goal, .goal_from_before => chats[0].goal_active = true,
            .unknown_parent => chats[3].source = "\"unknown\"",
            .no_list => codex.says_loaded = .with_an_error,
            .unknown_status => codex.says_status = false,
            .nothing_loaded => chats[0].loaded = false,
            .nothing, .agent_that_is_done, .message => {},
        }
        const before = codex.chats;
        codex.clearLog();

        const from_device: AtOnceTest.Job = .{ .supervised = true, .spares = true };
        for ([_]?provider_types.ProviderSlashCommandId{ null, .review, .compact, .goal }) |command| {
            var job = from_device;
            defer job.forget();
            if (command) |id| job.what = .{ .command = id };
            if (refusal) |expected| {
                if (command == null) {
                    try std.testing.expectError(expected, job.run());
                } else {
                    try job.run();
                    // A command doesn't wait for a message anyway.
                    try std.testing.expectEqualStrings(codex_reviewer.refusalText(if (case.left == .message) error.CodexChatBusy else expected).?, job.body);
                }
                for ([_][]const u8{ "\"thread/archive\"", "\"thread/goal/set\"", "\"turn/interrupt\"", "\"turn/start\"", "\"review/start\"", "\"thread/compact/start\"", "\"thread/resume\"" }) |request|
                    try std.testing.expectEqual(@as(usize, 0), codex.asked(request));
                for (before[0..4], chats[0..4]) |was, now| try std.testing.expect(was.loaded == now.loaded and was.running == now.running and was.background == now.background and was.goal_active == now.goal_active);
            } else {
                try job.run();
                // It ended nothing, so it says nothing.
                try std.testing.expectEqual(@as(usize, 0), job.lines.load(.acquire));
            }
            try std.testing.expectEqual(@as(usize, 0), job.waits.load(.acquire));
        }
        codex.goOn();
        if (full.thread != null) try full.end();
        if (refusal == null) {
            // What had full access is supervised from now on.
            try std.testing.expect(codex.asked("\"thread/archive\"") == 1 or case.left == .nothing_loaded);
            try std.testing.expect(chats[0].limited);
            continue;
        }
        if (case.left == .no_list or case.left == .unknown_status or case.left == .unknown_parent) continue;
        // The person who makes the chat supervised ends it, as ever.
        var person = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        person.forget();
        try std.testing.expect(!chats[0].background and !chats[0].goal_active and !chats[2].loaded);
        // And then the device's go out.
        var after = try AtOnceTest.once(from_device);
        after.forget();
    };
}

test "a sub-agent of one that Codex can't read may be the chat's" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer test_limit_divisor = 1;
    var t: AtOnceTest = .{};
    const codex = t.codex();
    codex.archives = .alone;
    codex.count = 3;
    codex.chats[1] = .{ .parent = 0, .unreadable = true };
    codex.chats[2] = .{ .loaded = true, .parent = 1 };
    try t.keys.start(true);
    defer t.stop(&.{});
    var full = try AtOnceTest.once(AtOnceTest.FULL);
    full.forget();
    codex.clearLog();
    test_limit_divisor = 40;
    try std.testing.expectError(error.CodexNotAllEnded, AtOnceTest.once(AtOnceTest.SUPERVISED));
    try std.testing.expectEqual(@as(usize, 0), codex.asked("\"turn/start\""));
    try std.testing.expect(codex.chats[2].loaded);
    test_limit_divisor = 1;
    codex.chats[1].unreadable = false;
    var next = try AtOnceTest.once(AtOnceTest.SUPERVISED);
    next.forget();
    try std.testing.expect(!codex.chats[2].loaded);
}

test "nothing supervised goes out while a Codex chat may still have something with full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer test_limit_divisor = 1;
    const Wrong = enum { no_list, list_fails, goal_stays, never_starts, unknown_parent, nothing_saved, no_answer, no_answer_at_all, stays_archived, always_loaded };
    for (std.enums.values(Wrong)) |wrong| {
        errdefer std.debug.print("{t}\n", .{wrong});
        test_limit_divisor = 40;
        var t: AtOnceTest = .{};
        const codex = t.codex();
        codex.count = 3;
        codex.chats[1] = .{ .loaded = true, .parent = 0 };
        codex.chats[2] = .{ .loaded = true };
        try t.keys.start(true);
        defer t.stop(&.{});
        var full = try AtOnceTest.once(AtOnceTest.FULL);
        full.forget();
        codex.clearLog();
        switch (wrong) {
            .no_list => codex.says_loaded = .not_at_all,
            .list_fails => codex.says_loaded = .with_an_error,
            .goal_stays => {
                codex.keeps_goal = true;
                codex.chats[0].goal_active = true;
            },
            .never_starts => codex.chats[1].unsaved = std.math.maxInt(usize),
            .unknown_parent => codex.chats[2].source = "\"unknown\"",
            .nothing_saved => codex.chats[0].unsaved = std.math.maxInt(usize),
            .no_answer => codex.archives = .silently,
            .no_answer_at_all => {
                codex.archives = .silently;
                codex.refuses_unarchive = true;
            },
            .stays_archived => codex.refuses_unarchive = true,
            .always_loaded => codex.others_load = std.math.maxInt(usize),
        }
        const refusal: anyerror = switch (wrong) {
            .goal_stays => error.CodexGoalNotPaused,
            .no_answer, .no_answer_at_all => error.CodexCannotEnd,
            else => error.CodexNotAllEnded,
        };
        try std.testing.expect(codex_reviewer.refusalText(refusal) != null);
        try std.testing.expectError(refusal, AtOnceTest.once(AtOnceTest.SUPERVISED));
        var command = try AtOnceTest.once(.{ .supervised = true, .what = .{ .command = .review } });
        defer command.forget();
        try std.testing.expectEqualStrings(codex_reviewer.refusalText(refusal).?, command.body);
        for ([_][]const u8{ "\"turn/start\"", "\"review/start\"" }) |request| try std.testing.expectEqual(@as(usize, 0), codex.asked(request));
        try std.testing.expectEqual(wrong == .stays_archived or wrong == .no_answer_at_all, codex.chats[0].archived);
        // Codex wasn't asked to end what it can't, and another chat's stays.
        if (wrong == .no_list or wrong == .list_fails or wrong == .goal_stays) try std.testing.expectEqual(@as(usize, 0), codex.asked("\"thread/archive\""));
        if (wrong == .nothing_saved) try std.testing.expectEqual(@as(usize, 2), codex.asked("\"thread/archive\""));
        try std.testing.expect(codex.chats[2].loaded);
        if (wrong == .no_answer) {
            // It came back over a connection of its own, and isn't tried again.
            const archived = std.mem.indexOf(u8, codex.log.items, "\"thread/archive\"").?;
            const connected = std.mem.indexOfPos(u8, codex.log.items, archived, "\"initialize\"").?;
            try std.testing.expect(connected < std.mem.indexOfPos(u8, codex.log.items, archived, "\"thread/unarchive\"").?);
            try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
        }

        // Full access goes on as ever, and once Codex does what it is asked,
        // so does the supervised chat.
        test_limit_divisor = 1;
        codex.says_loaded = .clearly;
        codex.keeps_goal = false;
        codex.archives = .with_agents;
        codex.refuses_unarchive = false;
        codex.others_load = 0;
        for (codex.chats[0..3]) |*chat| chat.unsaved = 0;
        codex.chats[2].source = "\"appServer\"";
        full = try AtOnceTest.once(AtOnceTest.FULL);
        full.forget();
        codex.clearLog();
        const cannot_end = refusal == error.CodexCannotEnd;
        if (cannot_end) {
            try std.testing.expectError(refusal, AtOnceTest.once(AtOnceTest.SUPERVISED));
            // A new Codex has nothing loaded, and runs nothing with full access.
            for (codex.chats[0..3]) |*chat| chat.loaded = false;
            try adoptOwnedServerForTest(t.keys.server.url, &t.keys.token);
        }
        var next = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        next.forget();
        try std.testing.expectEqual(@as(usize, 1), codex.asked("\"turn/start\""));
        try std.testing.expect(!codex.chats[0].archived);
        try std.testing.expectEqual(!cannot_end, codex.asked("\"thread/archive\"") != 0);
    }
}

test "a Codex chat is switched to supervised again when something came in between" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Between = enum { agent_starts, somebody_loads, was_archived, goal_goes_on };
    for (std.enums.values(Between)) |between| {
        errdefer std.debug.print("{t}\n", .{between});
        var t: AtOnceTest = .{};
        const codex = t.codex();
        codex.count = 2;
        codex.chats[1] = .{ .loaded = true, .parent = 0 };
        try t.keys.start(true);
        defer t.stop(&.{});
        var full = try AtOnceTest.once(AtOnceTest.FULL);
        full.forget();
        codex.clearLog();
        switch (between) {
            .agent_starts => codex.chats[1].unsaved = 2,
            .somebody_loads => codex.others_load = 2,
            .was_archived => codex.chats[0].archived = true,
            .goal_goes_on => {
                codex.resumes_goals = true;
                codex.chats[0].has_goal = true;
            },
        }
        var first = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        defer first.forget();
        try std.testing.expectEqual(@as(usize, 1), codex.asked("\"turn/start\""));
        try std.testing.expect(codex.chats[0].loaded and codex.chats[0].limited and !codex.chats[1].loaded);
        try std.testing.expect(!codex.chats[0].archived and !codex.chats[1].archived);
        try std.testing.expect(!codex.chats[0].goal_active and !codex.chats[0].running);
        if (between == .goal_goes_on) {
            // Ended by its id, and only then the message.
            try std.testing.expectEqual(@as(usize, 1), first.goals_paused.load(.acquire));
            try std.testing.expect(std.mem.indexOf(u8, codex.log.items, "\"turnId\":\"old\"").? < std.mem.indexOf(u8, codex.log.items, "\"turn/start\"").?);
        }
        try std.testing.expectEqualStrings("1 sub-agent.", first.line[std.mem.indexOf(u8, first.line, "had: ").? + 5 ..][0..12]);
    }
}

test "what a chat's earlier Codex conversation has with full access can be ended without it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var t: AtOnceTest = .{};
    const codex = t.codex();
    codex.count = 2;
    codex.chats[1] = .{ .loaded = true, .parent = 0 };
    try t.keys.start(true);
    var review: AtOnceTest.Job = .{ .what = .{ .command = .review } };
    defer t.stop(&.{&review});
    var full = try AtOnceTest.once(AtOnceTest.FULL);
    full.forget();
    codex.chats[0].background = true;
    codex.clearLog();

    var client = try Client.init(allocator, .{ .launch_on_connect = false });
    defer client.deinit();
    var older: codex_full_access.Older = .{ .thread_id = "c-0", .server = shared_server_state.generation };
    var ended: codex_full_access.Ended = .{};
    // It is at work: a command says so, a message waits.
    codex.commands_stay = true;
    try review.begin();
    try codex.waitAsked(.{ .request = "\"review/start\"" }, 1);
    try std.testing.expectError(error.CodexChatBusy, client.endOlderThread(older, null, &ended));
    try std.testing.expectEqual(@as(usize, 0), codex.asked("\"thread/archive\""));
    codex_full_access.endCommands(older.server, "c-0");
    try review.end();

    try std.testing.expect(try client.endOlderThread(older, .{ .prompt = "" }, &ended));
    try std.testing.expectEqual(codex_full_access.Ended{ .agents = 1, .commands = 1 }, ended);
    for (codex.chats[0..2]) |chat| try std.testing.expect(!chat.loaded and !chat.archived);
    try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    // Then nothing is left to do, and the conversation can be used.
    try std.testing.expect(try client.endOlderThread(older, .{ .prompt = "" }, &ended));
    try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    var next = try AtOnceTest.once(AtOnceTest.SUPERVISED);
    next.forget();
    // Another Codex has nothing of it.
    older.server += 1;
    try std.testing.expect(!try client.endOlderThread(older, .{ .prompt = "" }, &ended));
}

test "nothing stays known of a Codex conversation that got no message" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |refused| {
        var t: AtOnceTest = .{};
        t.codex().count = 0;
        t.codex().refuses_turn = if (refused) "no" else null;
        try t.keys.start(true);
        defer t.stop(&.{});
        if (AtOnceTest.once(.{ .new = true })) |job| {
            var done = job;
            done.forget();
        } else |_| try std.testing.expect(refused);
        t.codex().refuses_turn = null;
        var next = try AtOnceTest.once(AtOnceTest.SUPERVISED);
        next.forget();
        try std.testing.expectEqual(@as(usize, @intFromBool(!refused)), t.codex().asked("\"thread/archive\""));
    }
}

test "while a Codex chat is switched to supervised, nothing else uses it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |stops| {
        var t: AtOnceTest = .{};
        const codex = t.codex();
        try t.keys.start(true);
        var switching = AtOnceTest.SUPERVISED;
        var full = AtOnceTest.FULL;
        defer t.stop(&.{ &switching, &full });
        var before = try AtOnceTest.once(AtOnceTest.FULL);
        before.forget();
        codex.clearLog();
        codex.holds = "thread/unarchive";
        try switching.begin();
        try codex.waitAsked(.held, 1);
        try std.testing.expect(codex_full_access.anySwitch());
        for ([_]provider_types.ProviderSlashCommandId{ .goal, .compact, .review, .shell }) |id| for ([_]bool{ true, false }) |supervised| {
            if (id == .shell and supervised) continue;
            var command = try AtOnceTest.once(.{ .supervised = supervised, .what = .{ .command = id }, .args = if (id == .shell) "confirm true" else "" });
            defer command.forget();
            try std.testing.expectEqualStrings(codex_reviewer.refusalText(error.CodexChatSwitching).?, command.body);
        };
        {
            var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            try std.testing.expect(try client.backgroundTerminalIsRunning("c-0", "1"));
            try std.testing.expectError(error.BackgroundTerminalNotTerminated, client.terminateBackgroundTerminal("c-0", "1"));
            try std.testing.expect(!try client.pauseGoal("c-0"));
        }
        try full.begin();
        if (stops) switching.stop.store(true, .release);
        try std.testing.expectEqual(@as(usize, 0), codex.asked("\"thread/resume\""));
        codex.goOn();
        // Stopped, the chat still comes back first.
        if (stops) try std.testing.expectError(error.CodexTurnInterrupted, switching.end()) else try switching.end();
        try full.end();
        try std.testing.expect(!codex.chats[0].archived and !codex_full_access.anySwitch());
        try std.testing.expectEqual(@as(usize, if (stops) 1 else 2), codex.asked("\"turn/start\""));
    }
}

test "a supervised Codex chat leaves the project's own Codex settings out, a chat with full access doesn't" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "with/.codex/rules");
    try tmp.dir.createDirPath(io, "plain");
    const root = tmp.path;
    const with = try std.fs.path.join(allocator, &.{ root, "with" });
    defer allocator.free(with);
    const plain = try std.fs.path.join(allocator, &.{ root, "plain" });
    defer allocator.free(plain);

    const Chat = struct {
        lines: usize = 0,

        fn event(context: ?*anyopaque, update: provider_types.StreamEvent) void {
            const chat: *@This() = @ptrCast(@alignCast(context.?));
            if (update == .message and std.mem.startsWith(u8, update.message.body, "This project has its own Codex settings (`.codex/rules`).")) chat.lines += 1;
        }

        fn send(chat: *@This(), cwd: []const u8, thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy) !void {
            const result = try ChatKeyTest.prompt(.{
                .prompt = "hi",
                .thread_id = thread_id,
                .cwd = cwd,
                .approval_policy = policy,
                .sandbox_mode = if (policy == .never) .danger_full_access else .workspace_write,
                .stream_context = chat,
                .on_stream_event = event,
            });
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
        }
    };
    const RELOAD = "config/mcpServer/reload";
    {
        var t: ChatKeyTest = .{};
        try t.start(true);
        defer t.stop();
        const chat = &t.codex.chats[0];
        var seen: Chat = .{};
        // Full access uses Codex as it is, and other chats notice edited servers.
        try seen.send(with, null, .never);
        try seen.send(with, "c-0", .never);
        try std.testing.expect(!chat.left_out);
        try std.testing.expectEqual(@as(usize, 1), t.codex.asked(RELOAD));
        try std.testing.expectEqual(@as(usize, 0), seen.lines);
        // Switched to supervised: loaded anew, and said once.
        const before = chat.loads;
        for (0..3) |_| try seen.send(with, "c-0", .on_request);
        try std.testing.expect(chat.left_out);
        try std.testing.expectEqual(before + 1, chat.loads);
        try std.testing.expectEqual(@as(usize, 1), seen.lines);
        // A command doesn't load a chat anew.
        {
            var client = try Client.init(allocator, .{ .launch_on_connect = false, .cwd = with });
            defer client.deinit();
            try client.ensureConnected();
            try client.ensureThreadLoaded("c-0", RPC_WAIT);
        }
        try std.testing.expectEqual(before + 1, chat.loads);
        // And back. With something running it stays as it is.
        chat.background = true;
        try seen.send(with, "c-0", .never);
        try std.testing.expect(chat.left_out and !chat.killed);
        chat.background = false;
        try seen.send(with, "c-0", .never);
        try std.testing.expect(!chat.left_out);
        // Nothing sent while something of the chat runs.
        try ChatKeyTest.forgetFullAccess("c-0");
        chat.background = true;
        t.codex.clearLog();
        try std.testing.expectError(error.CodexProjectBusy, seen.send(with, "c-0", .on_request));
        try std.testing.expect(!chat.killed);
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"turn/start\""));
        chat.background = false;
        // Codex doesn't load it anew, or doesn't say so.
        t.codex.open_elsewhere = true;
        try std.testing.expectError(error.CodexProjectStays, seen.send(with, "c-0", .on_request));
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"turn/start\""));
        t.codex.open_elsewhere = false;
        // Nor does a version that can't say what still runs. A newer one that
        // doesn't say it may do so later.
        t.codex.lists_background = false;
        try std.testing.expectError(error.CodexProjectUnanswered, seen.send(with, "c-0", .on_request));
        t.codex.version = "0.135.0";
        try std.testing.expectError(error.CodexProjectStays, seen.send(with, "c-0", .on_request));
        // The same without a note about the chat.
        codex_project.forgetAll(0);
        try std.testing.expectError(error.CodexProjectUnknown, seen.send(with, "c-0", .on_request));
        t.codex.version = "0.146.0";
        t.codex.lists_background = true;
        chat.background = true;
        try std.testing.expectError(error.CodexProjectUnknown, seen.send(with, "c-0", .on_request));
        chat.background = false;
        t.codex.open_elsewhere = true;
        try std.testing.expectError(error.CodexProjectUnknown, seen.send(with, "c-0", .on_request));
        t.codex.open_elsewhere = false;
        try std.testing.expect(!chat.killed);
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"turn/start\""));
        try std.testing.expect(codex_reviewer.refusalText(error.CodexProjectUnknown) != null);
        try seen.send(with, "c-0", .on_request);
        try std.testing.expect(chat.left_out);
        // Codex dropped it in the meantime; a command comes first.
        chat.loaded = false;
        chat.left_out = false;
        {
            var client = try Client.init(allocator, .{ .launch_on_connect = false, .cwd = with });
            defer client.deinit();
            try client.ensureConnected();
            try client.ensureThreadLoaded("c-0", RPC_WAIT);
        }
        try std.testing.expect(chat.left_out);
        // A new chat, also with a key of its own.
        t.codex.clearLog();
        try seen.send(with, null, .on_request);
        try std.testing.expect(t.codex.chats[1].left_out);
        try std.testing.expect(t.codex.asked("\"projects\":{") == 1);
        // No chat gets the settings on disk any more.
        try seen.send(plain, null, .never);
        try seen.send(plain, "c-2", .never);
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked(RELOAD));
    }
    // Versions that can't leave a folder out that has only rules.
    for ([_][]const u8{ "0.121.0", "0.124.0" }, [_]?anyerror{ error.CodexProjectTooOld, null }) |version, refusal| {
        var t: ChatKeyTest = .{ .codex = .{ .version = version } };
        try t.start(true);
        defer t.stop();
        var seen: Chat = .{};
        try seen.send(with, null, .never);
        const result = seen.send(with, null, .on_request);
        if (refusal) |err| try std.testing.expectError(err, result) else try result;
        try std.testing.expectEqual(@as(usize, if (refusal == null) 2 else 1), t.codex.asked("\"turn/start\""));
    }
    // Settings that appear later don't count for what is loaded already.
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    var seen: Chat = .{};
    try seen.send(plain, null, .on_request);
    try std.testing.expect(!t.codex.chats[0].left_out);
    try tmp.dir.createDirPath(io, "plain/.codex/rules");
    const loads = t.codex.chats[0].loads;
    for (0..2) |_| try seen.send(plain, "c-0", .on_request);
    try std.testing.expectEqual(loads, t.codex.chats[0].loads);
    try std.testing.expectEqual(@as(usize, 1), seen.lines);
    // The chat's key is worth loading it anew, without them.
    try std.testing.expectEqual(codex_chat_keys.Outcome.given, try t.turnIn(plain, "boss", "c-0", null));
    try std.testing.expect(t.codex.chats[0].left_out);
    try t.expectHolder("boss", 0);
}

test "a supervised message waits for Codex to say whether the chat is still loaded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    try tmp.dir.createDirPath(std.testing.io, "with/.codex/rules");
    try tmp.dir.createDirPath(std.testing.io, "plain");
    const with = try std.fs.path.join(allocator, &.{ tmp.path, "with" });
    defer allocator.free(with);
    const plain = try std.fs.path.join(allocator, &.{ tmp.path, "plain" });
    defer allocator.free(plain);

    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    const Stop = struct {
        fn stop(context: ?*anyopaque) bool {
            const asked: *usize = @ptrCast(@alignCast(context.?));
            asked.* += 1;
            return asked.* > 3;
        }
        fn send(cwd: []const u8, thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy, asked: ?*usize) !void {
            const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = cwd, .approval_policy = policy, .sandbox_mode = if (policy == .never) .danger_full_access else .workspace_write, .stream_context = asked, .on_should_stop = if (asked != null) stop else null });
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
        }
    };
    for ([_][]const u8{ with, plain }) |cwd| try Stop.send(cwd, null, .on_request, null);
    const chat = &t.codex.chats[0];
    for ([_]@FieldType(FakeCodexChats, "says_loaded"){ .late, .not_at_all, .with_an_error, .unreadably, .outdated }) |how| {
        errdefer std.debug.print("says_loaded {s}\n", .{@tagName(how)});
        // Codex dropped the chat, or drops it now.
        chat.loaded = how == .outdated;
        t.codex.keeps_outdated = 1;
        t.codex.says_loaded = how;
        t.codex.clearLog();
        var asked: usize = 0;
        const result = Stop.send(with, "c-0", .on_request, if (how == .not_at_all) &asked else null);
        switch (how) {
            // An outdated one is loaded once more, without the settings.
            .late, .outdated => try result,
            // Stop works while Verde waits.
            .not_at_all => try std.testing.expectError(error.CodexTurnInterrupted, result),
            else => try std.testing.expectError(error.CodexProjectUnanswered, result),
        }
        try std.testing.expectEqual(@as(usize, if (how == .late or how == .outdated) 1 else 0), t.codex.asked("\"turn/start\""));
        if (how == .outdated) try std.testing.expect(chat.left_out and chat.limited);
        if (how == .with_an_error) {
            // A project without settings and a chat with full access go on.
            try Stop.send(plain, "c-1", .on_request, null);
            try Stop.send(with, "c-0", .never, null);
            // Without a note about the chat only full access does.
            codex_project.forgetAll(0);
            try std.testing.expectError(error.CodexProjectUnanswered, Stop.send(plain, "c-1", .on_request, null));
            try Stop.send(plain, "c-1", .never, null);
            try std.testing.expectEqual(codex_project.Loaded.unknown, codex_project.howLoaded(shared_server_state.generation, "c-1"));
        }
        t.codex.says_loaded = .clearly;
        try Stop.send(with, "c-0", .on_request, null);
        try std.testing.expect(chat.left_out);
    }
    // Loaded with the settings, and not once more.
    t.codex.says_loaded = .outdated;
    t.codex.keeps_outdated = 1;
    t.codex.open_elsewhere = true;
    try std.testing.expectError(error.CodexProjectUnanswered, Stop.send(with, "c-0", .on_request, null));
    try std.testing.expect(codex_reviewer.refusalText(error.CodexProjectUnanswered) != null);
}

test "a Codex chat is loaded in its own folder, and without the settings there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "with/.codex/rules");
    try tmp.dir.createDirPath(io, "plain");
    const with = try std.fs.path.join(allocator, &.{ tmp.path, "with" });
    defer allocator.free(with);
    const plain = try std.fs.path.join(allocator, &.{ tmp.path, "plain" });
    defer allocator.free(plain);
    const send = struct {
        fn send(cwd: []const u8, thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy) !void {
            const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = cwd, .approval_policy = policy, .sandbox_mode = if (policy == .never) .danger_full_access else .workspace_write });
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
        }
    }.send;
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    const chat = &t.codex.chats[0];

    // A command that names another folder loads the chat, with full access too.
    for ([_]provider_types.ApprovalPolicy{ .on_request, .never }) |policy| {
        try send(with, if (t.codex.count == 0) null else "c-0", policy);
        chat.loaded = false;
        chat.left_out = false;
        var client = try Client.init(allocator, .{ .launch_on_connect = false, .cwd = plain });
        defer client.deinit();
        const result = try client.runSlashCommand(allocator, .{ .command = .goal, .raw_text = "/goal status", .args = "status", .thread_id = "c-0", .cwd = plain });
        for ([_]?[]const u8{ result.notice, result.transcript_title, result.transcript_body }) |text| allocator.free(text.?);
        try std.testing.expectEqualStrings(with, chat.cwd());
        try std.testing.expect(chat.left_out);
    }

    // A chat that moves to another folder isn't loaded with the first one's.
    try send(with, null, .never);
    const moved = &t.codex.chats[1];
    moved.background = true;
    try ChatKeyTest.forgetFullAccess("c-1");
    try std.testing.expectError(error.CodexProjectBusy, send(plain, "c-1", .on_request));
    moved.background = false;
    const loads = moved.loads;
    try send(plain, "c-1", .on_request);
    try std.testing.expectEqual(loads + 1, moved.loads);
    try std.testing.expectEqualStrings(plain, moved.cwd());
    try std.testing.expect(!moved.killed);
}

test "a supervised message goes by all that happened to its chat before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    var paths: [3][]const u8 = undefined;
    for ([_][]const u8{ "with/.codex/rules", "plain", "gets" }, &paths) |name, *path| {
        try tmp.dir.createDirPath(io, name);
        path.* = try std.fs.path.join(allocator, &.{ tmp.path, name[0 .. std.mem.indexOfScalar(u8, name, '/') orelse name.len] });
    }
    defer for (paths) |path| allocator.free(path);
    const with, const plain, const gets = paths;
    const Send = struct {
        /// Stops once Codex was asked to load the chat.
        fn stop(context: ?*anyopaque) bool {
            const codex: *FakeCodexChats = @ptrCast(@alignCast(context.?));
            codex.mutex.lock();
            defer codex.mutex.unlock();
            return codex.asked("thread/resume") > 0;
        }
        fn send(cwd: []const u8, thread_id: ?[]const u8, policy: provider_types.ApprovalPolicy, stops: ?*FakeCodexChats) !void {
            const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = cwd, .approval_policy = policy, .sandbox_mode = if (policy == .never) .danger_full_access else .workspace_write, .stream_context = stops, .on_should_stop = if (stops != null) stop else null });
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
        }
    };
    const send = Send.send;

    for ([_][]const u8{ "0.125.0", "0.146.0" }) |version| {
        errdefer std.debug.print("{s}\n", .{version});
        const can_load_anew = std.mem.eql(u8, version, "0.146.0");
        var t: ChatKeyTest = .{ .codex = .{ .version = version, .lists_background = can_load_anew } };
        try t.start(true);
        defer t.stop();

        // Settings appear, and another chat has Codex read the MCP servers
        // again: that gives them to the first one.
        const first = &t.codex.chats[0];
        try send(gets, null, .never, null);
        try send(plain, null, .never, null);
        try tmp.dir.createDirPath(io, "gets/.codex/rules");
        try send(plain, "c-1", .never, null);
        first.background = true;
        try ChatKeyTest.forgetFullAccess("c-0");
        try std.testing.expectError(if (can_load_anew) error.CodexProjectBusy else error.CodexProjectStays, send(gets, "c-0", .on_request, null));
        first.background = false;
        if (can_load_anew) {
            try send(gets, "c-0", .on_request, null);
            try std.testing.expect(first.left_out);
        }
        try std.testing.expect(!first.killed);
        try tmp.dir.deleteTree(io, "gets/.codex");

        // Full access moves a chat to another folder after Codex dropped it.
        try send(with, null, .never, null);
        const moved = &t.codex.chats[2];
        moved.loaded = false;
        try send(plain, "c-2", .never, null);
        moved.background = true;
        try ChatKeyTest.forgetFullAccess("c-2");
        try send(plain, "c-2", .on_request, null);
        try std.testing.expectEqualStrings(plain, moved.cwd());
        try std.testing.expect(!moved.killed);

        // Stop, after Codex was asked to load a chat with the settings and
        // before it answers.
        try send(with, null, .on_request, null);
        const stopped = &t.codex.chats[3];
        for ([_]bool{ false, true }) |loaded| {
            if (loaded and !can_load_anew) continue;
            stopped.loaded = loaded;
            t.codex.says_resumed = false;
            t.codex.clearLog();
            try std.testing.expectError(error.CodexTurnInterrupted, send(with, "c-3", .never, &t.codex));
            try std.testing.expect(!stopped.left_out);
            t.codex.says_resumed = true;
            stopped.background = true;
            try ChatKeyTest.forgetFullAccess("c-3");
            t.codex.clearLog();
            try std.testing.expectError(if (can_load_anew) error.CodexProjectBusy else error.CodexProjectStays, send(with, "c-3", .on_request, null));
            try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"turn/start\""));
            stopped.background = false;
            if (!can_load_anew) continue;
            try send(with, "c-3", .on_request, null);
            try std.testing.expect(stopped.left_out);
        }
    }
}

test "a Codex chat in a project without settings is never refused for them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    try tmp.dir.createDirPath(std.testing.io, "other");
    const other = try std.fs.path.join(allocator, &.{ tmp.path, "other" });
    defer allocator.free(other);
    for ([_][]const u8{ "0.115.0", "0.135.0", "0.146.0" }) |version| {
        var t: ChatKeyTest = .{ .codex = .{ .version = version, .lists_background = std.mem.eql(u8, version, "0.146.0") } };
        try t.start(true);
        defer t.stop();
        const chat = &t.codex.chats[0];
        const send = struct {
            fn send(cwd: []const u8, thread_id: ?[]const u8, full: bool) !void {
                const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = cwd, .approval_policy = if (full) .never else .on_request, .sandbox_mode = if (full) .danger_full_access else .workspace_write });
                std.testing.allocator.free(result.thread_id);
                std.testing.allocator.free(result.reply_text);
            }
        }.send;
        try send(tmp.path, null, true);
        for ([_][]const u8{ tmp.path, other }) |cwd| for ([_]bool{ true, false }) |loaded| for ([_]bool{ true, false }) |background| {
            errdefer std.debug.print("{s}: loaded {}, background {}\n", .{ version, loaded, background });
            // Full access twice, a command, then supervised twice.
            chat.background = background and loaded;
            for (0..5) |step| {
                if (step == 0 or step == 3) chat.loaded = loaded;
                if (step != 2) {
                    try send(cwd, "c-0", step < 2);
                    continue;
                }
                var client = try Client.init(allocator, .{ .launch_on_connect = false, .cwd = other });
                defer client.deinit();
                try client.ensureConnected();
                try client.ensureThreadLoaded("c-0", RPC_WAIT);
            }
            try std.testing.expect(!chat.killed);
        };
    }
}

test "a supervised Codex chat sends no prompt until Codex says that a person decides" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const AUTO = "auto_review";
    const APP_AUTO = "{\"x\":{\"approvals_reviewer\":\"auto_review\"}}";
    const APP_USER = "{\"x\":{\"approvals_reviewer\":\"user\"}}";
    const Case = struct {
        codex: FakeCodexChats,
        refusal: ?anyerror = null,
        /// Codex itself refuses the turn.
        turns: usize = 0,
        /// Turns ended when Codex took them from the person: a sub-agent's too.
        stops: usize = 0,
    };
    const cases = [_]Case{
        // Codex confirms it.
        .{ .codex = .{} },
        .{ .codex = .{ .prefers = AUTO } },
        // Versions that can't say it (`codex_reviewer.Support`).
        .{ .codex = .{ .version = "0.112.0", .says_reviewer = false } },
        .{ .codex = .{ .version = "0.114.0", .says_reviewer = false }, .refusal = error.CodexReviewerTooOld },
        // No answer, another answer, and a version nobody knows yet.
        .{ .codex = .{ .says_reviewer = false }, .refusal = error.CodexReviewerNotConfirmed },
        .{ .codex = .{ .prefers = AUTO, .ignores_reviewer = true }, .refusal = error.CodexReviewerNotConfirmed },
        .{ .codex = .{ .version = "1.4.0", .says_reviewer = false }, .refusal = error.CodexReviewerNotConfirmed },
        .{ .codex = .{ .version = "0.0.0", .says_reviewer = false }, .refusal = error.CodexReviewerNotConfirmed },
        .{ .codex = .{ .allows_only = AUTO }, .refusal = error.CodexReviewerForced },
        .{ .codex = .{ .apps = APP_AUTO }, .refusal = error.CodexReviewerForApps },
        // What a project says about an app doesn't count, as it is left out.
        .{ .codex = .{ .apps = APP_AUTO, .project_apps = APP_USER }, .refusal = error.CodexReviewerForApps },
        .{ .codex = .{ .apps = APP_USER, .project_apps = APP_AUTO } },
        // Codex changes its mind.
        .{ .codex = .{ .refuses_turn = "To use model `m`, you need to use auto review." }, .refusal = error.CodexReviewerForced, .turns = 1 },
        .{ .codex = .{ .during_turn = .sub_agent_review }, .refusal = error.CodexReviewerTookOver, .turns = 1, .stops = 2 },
        .{ .codex = .{ .during_turn = .other_reviewer }, .refusal = error.CodexReviewerTookOver, .turns = 1, .stops = 1 },
    };
    const Told = struct {
        fn threadId(context: ?*anyopaque, _: []const u8) void {
            const told: *bool = @ptrCast(@alignCast(context.?));
            told.* = true;
        }
    };
    for (cases) |case| {
        var t: ChatKeyTest = .{ .codex = case.codex };
        try t.start(true);
        defer t.stop();
        for ([_]provider_types.SendPromptRequest{
            .{ .prompt = "hi", .cwd = "/repo", .approval_policy = .on_request, .sandbox_mode = .workspace_write },
            .{ .prompt = "hi", .cwd = "/repo", .approval_policy = .on_request, .sandbox_mode = .workspace_write, .mid_task_reply = true },
            // Again on resume, also of a chat Codex still has loaded.
            .{ .prompt = "hi", .cwd = "/repo", .approval_policy = .on_request, .sandbox_mode = .workspace_write, .thread_id = "c-0" },
        }) |request| {
            t.codex.clearLog();
            var told = false;
            var asked = request;
            asked.stream_context = &told;
            asked.on_thread_id = Told.threadId;
            if (ChatKeyTest.prompt(asked)) |result| {
                std.testing.allocator.free(result.thread_id);
                std.testing.allocator.free(result.reply_text);
                try std.testing.expect(case.refusal == null);
                try std.testing.expectEqual(@as(usize, 1), t.codex.asked("\"turn/start\""));
            } else |err| {
                try std.testing.expectEqual(case.refusal orelse return err, err);
                try std.testing.expect(codex_reviewer.refusalText(err) != null);
                try std.testing.expectEqual(case.turns, t.codex.asked("\"turn/start\""));
                // A conversation without history isn't remembered.
                try std.testing.expectEqual(request.thread_id != null or case.turns != 0, told);
                try std.testing.expectEqual(case.stops, t.codex.asked("\"turn/interrupt\""));
            }
        }
        // Full access is never held up, and names nobody.
        if (case.codex.during_turn != null) continue;
        for ([_]?[]const u8{ null, "c-0" }) |thread_id| {
            t.codex.clearLog();
            const result = ChatKeyTest.prompt(.{ .prompt = "hi", .approval_policy = .never, .sandbox_mode = .danger_full_access, .thread_id = thread_id }) catch |err| {
                // Codex's own refusal isn't about a supervised chat.
                try std.testing.expect(case.codex.refuses_turn != null and err == error.CodexRpcFailed);
                continue;
            };
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
            try std.testing.expectEqual(@as(usize, 1), t.codex.asked("\"turn/start\""));
            try std.testing.expectEqual(@as(usize, 0), t.codex.asked("approvalsReviewer"));
        }
    }
}

test "a Codex turn answers only for its own conversation and sub-agents" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const COMMAND = "item/commandExecution/requestApproval";
    const FILE = "item/fileChange/requestApproval";
    const PERMISSIONS = "item/permissions/requestApproval";
    const MCP = "mcpServer/elicitation/request";
    const TOOL = "item/tool/call";
    const LATER = "later/kind";
    const Answer = enum { itself, person, nobody };
    const Case = struct { thread: ?[]const u8, methods: []const []const u8 = &.{COMMAND}, full: Answer, supervised: Answer, unattended: Answer, parent_in_source: bool = false };
    const approvals: []const []const u8 = &.{ COMMAND, FILE, PERMISSIONS };
    const cases = [_]Case{
        // The conversation, its sub-agent and that one's.
        .{ .thread = "c-0", .full = .itself, .supervised = .person, .unattended = .itself },
        .{ .thread = "c-1", .full = .itself, .supervised = .person, .unattended = .itself },
        .{ .thread = "c-2", .methods = approvals, .full = .itself, .supervised = .person, .unattended = .itself },
        .{ .thread = "c-2", .methods = &.{MCP}, .full = .person, .supervised = .person, .unattended = .itself },
        .{ .thread = "c-2", .methods = &.{ TOOL, LATER }, .full = .itself, .supervised = .itself, .unattended = .itself },
        .{ .thread = "c-1", .full = .itself, .supervised = .person, .unattended = .itself, .parent_in_source = true },
        .{ .thread = "c-2", .full = .itself, .supervised = .person, .unattended = .itself, .parent_in_source = true },
        // Another chat, its sub-agent and that one's.
        .{ .thread = "c-3", .full = .nobody, .supervised = .nobody, .unattended = .nobody },
        .{ .thread = "c-4", .full = .nobody, .supervised = .nobody, .unattended = .nobody },
        .{ .thread = "c-5", .methods = &.{ COMMAND, FILE, PERMISSIONS, MCP, TOOL, LATER }, .full = .nobody, .supervised = .nobody, .unattended = .nobody },
        .{ .thread = "c-4", .full = .nobody, .supervised = .nobody, .unattended = .nobody, .parent_in_source = true },
        .{ .thread = "c-5", .full = .nobody, .supervised = .nobody, .unattended = .nobody, .parent_in_source = true },
        // Codex can't say whose it is, or named no thread.
        .{ .thread = "x", .methods = approvals, .full = .nobody, .supervised = .person, .unattended = .nobody },
        .{ .thread = "x", .methods = &.{MCP}, .full = .person, .supervised = .person, .unattended = .nobody },
        .{ .thread = "c-6", .full = .nobody, .supervised = .person, .unattended = .nobody },
        .{ .thread = "c-7", .full = .nobody, .supervised = .person, .unattended = .nobody },
        .{ .thread = null, .full = .nobody, .supervised = .person, .unattended = .nobody },
        .{ .thread = null, .methods = &.{LATER}, .full = .itself, .supervised = .itself, .unattended = .itself },
    };
    const Person = struct {
        fn decide(context: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const cards: *usize = @ptrCast(@alignCast(context.?));
            cards.* += 1;
            return .deny;
        }
    };
    for (cases) |case| {
        // Each its own: the owned server of a test lives for a minute.
        var t: ChatKeyTest = .{ .codex = .{ .count = 8, .parent_in_source = case.parent_in_source } };
        for ([_]?usize{ null, 0, 1, null, 3, 4 }, 0..) |parent, index| t.codex.chats[index].parent = parent;
        t.codex.chats[6].source = "\"unknown\"";
        t.codex.chats[7].source = "{\"subAgent\":\"review\"}";
        try t.start(true);
        defer t.stop();
        for (case.methods) |method| {
            for ([_]Answer{ case.full, case.supervised, case.unattended }, 0..) |expected, run| {
                errdefer std.debug.print("{?s} {s} {d}\n", .{ case.thread, method, run });
                t.codex.asks = .{ .method = method, .thread = case.thread };
                t.codex.clearLog();
                var cards: usize = 0;
                const result = try ChatKeyTest.prompt(.{
                    .prompt = "hi",
                    .thread_id = "c-0",
                    .approval_policy = if (run == 0) .never else .on_request,
                    .sandbox_mode = if (run == 0) .danger_full_access else .workspace_write,
                    .stream_context = &cards,
                    // A title or a commit message has nobody to ask.
                    .on_approval_request = if (run == 2) null else Person.decide,
                });
                std.testing.allocator.free(result.thread_id);
                std.testing.allocator.free(result.reply_text);
                try std.testing.expectEqual(@as(usize, if (expected == .person) 1 else 0), cards);
                try std.testing.expectEqual(@as(usize, if (expected == .nobody) 0 else 1), t.codex.asked("{\"id\":900"));
                const yes = t.codex.asked("\"decision\":\"accept\"") + t.codex.asked(FakeCodexChats.GIVES_ACCESS);
                try std.testing.expectEqual(@as(usize, if (run == 0 and expected == .itself and method.ptr != TOOL.ptr and method.ptr != LATER.ptr) 1 else 0), yes);
            }
        }
    }
}

test "a supervised Codex chat's own settings leave the temp folders out whenever it is loaded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // With a chat key, and a version that gets none.
    for ([_][]const u8{ "0.146.0", "0.125.0" }) |version| {
        var t: ChatKeyTest = .{ .codex = .{ .version = version } };
        try t.start(true);
        defer t.stop();
        const FULL: provider_types.SendPromptRequest = .{ .prompt = "hi", .cwd = "/repo", .approval_policy = .never, .sandbox_mode = .danger_full_access };
        _ = try t.turn("boss", null, null);
        const boss = &t.codex.chats[0];
        try std.testing.expect(boss.limited);
        // Left as it is while it stays loaded.
        _ = try t.turn("boss", "c-0", null);
        try std.testing.expectEqual(@as(usize, 1), boss.loads);
        // Codex loads it anew for the tier.
        _ = try t.turn("boss", "c-0", .fast);
        try std.testing.expect(boss.limited and boss.loads > 1);
        // A Codex that was started anew.
        boss.* = .{};
        _ = try t.turn("boss", "c-0", null);
        try std.testing.expect(boss.limited);
        // A command before the first message: by its chat's access.
        for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |command| for ([_]bool{ true, false }) |supervised| {
            boss.* = .{};
            t.codex.clearLog();
            var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            (try client.runSlashCommand(std.testing.allocator, .{ .thread_id = "c-0", .command = command, .raw_text = "", .args = "", .supervised = supervised })).deinit(std.testing.allocator);
            try std.testing.expectEqual(supervised, boss.limited);
            try std.testing.expectEqual(@as(usize, @intFromBool(supervised)), t.codex.asked("sandbox_workspace_write.writable_roots"));
        };
        // Looking after its background command doesn't load a chat for it.
        boss.* = .{};
        {
            var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            try std.testing.expect(!try client.backgroundTerminalIsRunning("c-0", "1"));
            try std.testing.expectError(error.BackgroundTerminalNotTerminated, client.terminateBackgroundTerminal("c-0", "1"));
            try std.testing.expect(!boss.loaded);
        }
        // Full access has none, and gives a loaded chat none.
        for ([_]?[]const u8{ null, "c-1" }) |thread_id| {
            var request = FULL;
            request.thread_id = thread_id;
            const result = try ChatKeyTest.prompt(request);
            std.testing.allocator.free(result.thread_id);
            std.testing.allocator.free(result.reply_text);
            try std.testing.expect(!t.codex.chats[1].limited);
        }
        // Supervised from here on: it is loaded anew.
        const loads = t.codex.chats[1].loads;
        _ = try t.turn("peer", "c-1", null);
        try std.testing.expect(t.codex.chats[1].loads > loads and t.codex.chats[1].limited);
    }
}

test "a supervised Codex chat's messages and commands go by neither the project's settings nor the person's own access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = try codex_project.TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    try tmp.dir.createDirPath(std.testing.io, ".codex");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".codex/config.toml", .data = "sandbox_mode = \"danger-full-access\"\n[sandbox_workspace_write]\nwritable_roots = [\"/\"]\nnetwork_access = true\n" });
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    const chat = &t.codex.chats[0];
    // New, then each the first thing after Codex has loaded the chat anew.
    // With full access a command leaves both as they are.
    for ([_]?provider_types.ProviderSlashCommandId{ null, .goal, .review, .goal, .review, null }, 0..) |command, index| {
        errdefer std.debug.print("{d}\n", .{index});
        const supervised = index < 3 or command == null;
        chat.loaded = false;
        if (command) |id| {
            var client = try Client.init(allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            (try client.runSlashCommand(allocator, .{ .thread_id = "c-0", .cwd = tmp.path, .command = id, .raw_text = "", .args = "", .supervised = supervised })).deinit(allocator);
        } else {
            const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = if (index == 0) null else "c-0", .cwd = tmp.path, .approval_policy = .on_request, .sandbox_mode = .workspace_write });
            allocator.free(result.thread_id);
            allocator.free(result.reply_text);
        }
        try std.testing.expect(chat.loaded and chat.left_out == supervised and chat.limited == supervised);
    }
    // Right after full access, also when something of the chat still runs.
    for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |command| for ([_]bool{ true, false }) |background| {
        errdefer std.debug.print("{s} {}\n", .{ @tagName(command), background });
        chat.background = false;
        const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = "c-0", .cwd = tmp.path, .approval_policy = .never, .sandbox_mode = .danger_full_access });
        allocator.free(result.thread_id);
        allocator.free(result.reply_text);
        try std.testing.expect(!chat.left_out and !chat.limited);
        chat.background = background;
        var client = try Client.init(allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        (try client.runSlashCommand(allocator, .{ .thread_id = "c-0", .command = command, .raw_text = "", .args = "" })).deinit(allocator);
        try std.testing.expect(!chat.background and !chat.killed and chat.left_out and chat.limited);
    };
    // Without a word from Codex about what is loaded, it isn't sent, and a
    // command with full access is.
    codex_project.forgetAll(0);
    t.codex.says_loaded = .with_an_error;
    for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |command| for ([_]bool{ true, false }) |supervised| {
        var client = try Client.init(allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        t.codex.clearLog();
        try ChatKeyTest.forgetFullAccess("c-0");
        if (client.runSlashCommand(allocator, .{ .thread_id = "c-0", .command = command, .raw_text = "", .args = "", .supervised = supervised })) |result| {
            defer result.deinit(allocator);
            try std.testing.expectEqual(supervised, std.mem.eql(u8, codex_reviewer.refusalText(error.CodexProjectUnanswered).?, result.transcript_body.?));
        } else |err| return err;
        // A review asks once more, for the access the chat has now.
        try std.testing.expectEqual(@as(usize, if (supervised) 0 else if (command == .review) 2 else 1), t.codex.asked("\"thread/resume\""));
    };
    // The same in a project without settings, whether or not Verde knows how
    // the chat was loaded.
    try tmp.dir.deleteTree(std.testing.io, ".codex");
    for ([_]provider_types.ProviderSlashCommandId{ .goal, .review }) |command| for ([_]bool{ true, false }) |known| for ([_]bool{ true, false }) |supervised| {
        errdefer std.debug.print("{s} known {} supervised {}\n", .{ @tagName(command), known, supervised });
        t.codex.says_loaded = .clearly;
        chat.loaded = false;
        const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = "c-0", .cwd = tmp.path, .approval_policy = .never, .sandbox_mode = .danger_full_access });
        allocator.free(result.thread_id);
        allocator.free(result.reply_text);
        try std.testing.expectEqual(codex_project.Loaded.without, codex_project.howLoaded(shared_server_state.generation, "c-0"));
        if (!known) codex_project.forgetAll(0);
        t.codex.says_loaded = .with_an_error;
        var client = try Client.init(allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        t.codex.clearLog();
        try ChatKeyTest.forgetFullAccess("c-0");
        if (client.runSlashCommand(allocator, .{ .thread_id = "c-0", .command = command, .raw_text = "", .args = "", .supervised = supervised })) |ran| {
            defer ran.deinit(allocator);
            try std.testing.expectEqual(supervised, std.mem.eql(u8, codex_reviewer.refusalText(error.CodexProjectUnanswered).?, ran.transcript_body.?));
        } else |err| return err;
        // A review asks once more, for the access the chat has now.
        try std.testing.expectEqual(@as(usize, if (supervised) 0 else if (command == .review) 2 else 1), t.codex.asked("\"thread/resume\""));
    };
}

test "a supervised Codex chat gets a temp folder of its own, for its commands and as a writable one" {
    const allocator = std.testing.allocator;
    const TEMP = "/Users/x/Library/Caches/verde/chat-tmp/0123456789ab/t";
    const request: provider_types.SendPromptRequest = .{ .prompt = "hi", .approval_policy = .on_request, .sandbox_mode = .workspace_write, .cwd = "/repo", .workspace_roots = &.{ "/repo", "/Users/x/My \"app\"" } };
    const LIMITS = "\"sandbox_workspace_write.exclude_slash_tmp\":true,\"sandbox_workspace_write.exclude_tmpdir_env_var\":true,\"sandbox_workspace_write.writable_roots\":";
    const ACCESS = ",\"sandbox_mode\":\"workspace-write\",\"approval_policy\":\"on-request\"";
    const ITS_OWN = ",\"shell_environment_policy.set.TMPDIR\":\"" ++ TEMP ++ "\",\"shell_environment_policy.set.TMPPREFIX\":\"" ++ TEMP ++ "/zsh\"";
    if (builtin.os.tag != .windows) for ([_]?[]const u8{ null, TEMP }) |temp| {
        const folders = if (temp != null) "[\"/repo\",\"/Users/x/My \\\"app\\\"\",\"" ++ TEMP ++ "\"]" else "[\"/repo\",\"/Users/x/My \\\"app\\\"\"]";
        const config = try allocator.print("\"config\":{{" ++ LIMITS ++ "{s}" ++ ACCESS ++ "{s}}}", .{ folders, if (temp != null) ITS_OWN else "" });
        defer allocator.free(config);
        const start = try Client.buildThreadStartPayloadAlloc(allocator, 1, request, null, null, temp);
        defer allocator.free(start);
        try std.testing.expect(std.mem.indexOf(u8, start, config) != null);
        const plan: ThreadResume = .{ .supervised = true, .workspace_roots = request.workspace_roots, .loads = true, .cwd = "/repo", .temp = if (temp) |path| @constCast(path) else null };
        const load = try Client.buildThreadResumePayloadAlloc(allocator, 2, "thr-1", &plan, null);
        defer allocator.free(load);
        try std.testing.expect(std.mem.indexOf(u8, load, config) != null);
        try std.testing.expect(std.mem.indexOf(u8, load, if (temp != null) "\"runtimeWorkspaceRoots\":[\"/repo\",\"" ++ TEMP ++ "\"]" else "\"runtimeWorkspaceRoots\":[\"/repo\"]") != null);
        const turn = try Client.buildTurnStartPayloadAlloc(allocator, 3, "thr-1", request, temp);
        defer allocator.free(turn);
        const policy = try allocator.print("\"sandboxPolicy\":{{\"type\":\"workspaceWrite\",\"writableRoots\":{s},\"excludeSlashTmp\":true,\"excludeTmpdirEnvVar\":true}}", .{folders});
        defer allocator.free(policy);
        try std.testing.expect(std.mem.indexOf(u8, turn, policy) != null);
    };
    const full = try Client.buildThreadStartPayloadAlloc(allocator, 4, .{ .prompt = "hi", .approval_policy = .never, .sandbox_mode = .danger_full_access }, null, null, null);
    defer allocator.free(full);
    try std.testing.expect(std.mem.indexOf(u8, full, "config") == null);
}

test "a Codex chat's temp folder stays the same from its first message on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // With a chat key, and a version that gets none.
    for ([_][]const u8{ "0.146.0", "0.125.0" }) |version| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(base);
        chat_temp.test_base = base;
        defer chat_temp.test_base = null;
        const can_reload = std.mem.eql(u8, version, "0.146.0");
        var t: ChatKeyTest = .{ .codex = .{ .version = version, .lists_background = can_reload } };
        try t.start(true);
        defer t.stop();
        const Send = struct {
            fn send(fixture: *ChatKeyTest, name: []const u8, thread_id: ?[]const u8, full: bool) !void {
                var outcome: std.atomic.Value(codex_chat_keys.Outcome) = .init(.undecided);
                codex_chat_keys.setTurn(.{ .registry = &fixture.registry, .allocator = std.testing.allocator, .chat = ChatKeyTest.chat(name), .outcome = &outcome });
                defer codex_chat_keys.setTurn(null);
                fixture.codex.clearLog();
                const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = thread_id, .cwd = "/repo", .approval_policy = if (full) .never else .on_request, .sandbox_mode = if (full) .danger_full_access else .workspace_write });
                std.testing.allocator.free(result.thread_id);
                std.testing.allocator.free(result.reply_text);
            }

            /// Its commands' temp folder is there, and writable for the turn.
            fn expectIn(fixture: *ChatKeyTest, index: usize) ![]const u8 {
                const path = std.mem.sliceTo(&fixture.codex.chats[index].temp.?, 0);
                try std.Io.Dir.cwd().access(std.testing.io, path, .{});
                const roots = try std.testing.allocator.print("\"writableRoots\":[\"{s}\"]", .{path});
                defer std.testing.allocator.free(roots);
                try std.testing.expectEqual(@as(usize, 1), fixture.codex.asked(roots));
                return path;
            }
        };
        try Send.send(&t, "boss", null, false);
        var first: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const boss = try std.fmt.bufPrint(&first, "{s}", .{try Send.expectIn(&t, 0)});
        try Send.send(&t, "peer", null, false);
        try std.testing.expect(!std.mem.eql(u8, boss, try Send.expectIn(&t, 1)));
        // Loaded, gone, and with a Codex that was started anew.
        try Send.send(&t, "boss", "c-0", false);
        try std.testing.expectEqualStrings(boss, try Send.expectIn(&t, 0));
        try std.Io.Dir.cwd().deleteTree(std.testing.io, boss);
        try Send.send(&t, "boss", "c-0", false);
        try std.testing.expectEqualStrings(boss, try Send.expectIn(&t, 0));
        t.codex.chats[0] = .{};
        try Send.send(&t, "boss", "c-0", false);
        try std.testing.expectEqualStrings(boss, try Send.expectIn(&t, 0));
        // Full access uses none, before and after.
        t.codex.chats[0] = .{};
        try Send.send(&t, "boss", "c-0", true);
        try std.testing.expect(t.codex.chats[0].temp == null and t.codex.asked("TMPDIR") + t.codex.asked("xcludeSlashTmp") + t.codex.asked("exclude_slash_tmp") == 0);
        t.codex.chats[0] = .{};
        try Send.send(&t, "boss", "c-0", false);
        try std.testing.expectEqualStrings(boss, try Send.expectIn(&t, 0));
        // An open chat gets none any more with full access where Codex can load
        // it anew, and only while nothing of it runs. It works on either way.
        const peer = &t.codex.chats[1];
        try Send.send(&t, "peer", "c-1", true);
        try std.testing.expectEqual(can_reload, peer.temp == null);
        try Send.send(&t, "peer", "c-1", false);
        _ = try Send.expectIn(&t, 1);
        peer.background = true;
        const loads = peer.loads;
        try Send.send(&t, "peer", "c-1", true);
        try std.testing.expect(peer.loads == loads and !peer.killed and peer.temp != null);
        peer.background = false;
        try Send.send(&t, "peer", "c-1", true);
        peer.background = can_reload;
        try Send.send(&t, "peer", "c-1", false);
        try std.testing.expect(!peer.killed and !peer.background and peer.temp != null);
        // Also for a command that comes first.
        peer.background = false;
        if (can_reload) {
            try Send.send(&t, "peer", "c-1", true);
            try std.testing.expect(peer.temp == null and !peer.limited);
            var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
            defer client.deinit();
            (try client.runSlashCommand(std.testing.allocator, .{ .thread_id = "c-1", .command = .goal, .raw_text = "/goal", .args = "" })).deinit(std.testing.allocator);
            try std.testing.expect(peer.temp != null and peer.limited);
        }
        // A title or other work beside a chat has none.
        const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .cwd = "/repo", .approval_policy = .on_request, .sandbox_mode = .workspace_write });
        std.testing.allocator.free(result.thread_id);
        std.testing.allocator.free(result.reply_text);
        try std.testing.expect(t.codex.chats[2].temp == null and t.codex.chats[2].limited);
    }
}

test "more access for Codex is what the request named and for one turn, or none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Person = struct {
        decision: provider_types.ApprovalDecision,
        asked: usize = 0,

        fn decide(context: ?*anyopaque, request: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (request.details.?.kind == .permissions) self.asked += 1;
            return self.decision;
        }
    };
    var t: ChatKeyTest = .{ .codex = .{ .count = 1, .asks = .{ .method = "item/permissions/requestApproval", .thread = "c-0" } } };
    try t.start(true);
    defer t.stop();
    for ([_]struct { full_access: bool = false, person: ?provider_types.ApprovalDecision, gives: bool }{
        .{ .person = .approve, .gives = true },
        .{ .person = .deny, .gives = false },
        // A title or a commit message has nobody to ask.
        .{ .person = null, .gives = false },
        .{ .full_access = true, .person = .deny, .gives = true },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        t.codex.clearLog();
        var person: Person = .{ .decision = case.person orelse .deny };
        const result = try ChatKeyTest.prompt(.{
            .prompt = "hi",
            .thread_id = "c-0",
            .approval_policy = if (case.full_access) .never else .on_request,
            .sandbox_mode = if (case.full_access) .danger_full_access else .workspace_write,
            .stream_context = &person,
            .on_approval_request = if (case.person == null) null else Person.decide,
        });
        std.testing.allocator.free(result.thread_id);
        std.testing.allocator.free(result.reply_text);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.person != null and !case.full_access)), person.asked);
        try std.testing.expectEqual(@as(usize, 1), t.codex.asked("{\"id\":900"));
        try std.testing.expectEqual(@as(usize, 1), t.codex.asked(if (case.gives) FakeCodexChats.GIVES_ACCESS else FakeCodexChats.GIVES_NOTHING));
    }
}

test "a busy Codex chat changes to a person's answers without being loaded anew" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: ChatKeyTest = .{ .codex = .{ .prefers = "auto_review" } };
    try t.start(true);
    defer t.stop();
    try std.testing.expectEqual(.given, try t.turn("boss", null, null));
    // Something still runs, and Codex names another reviewer.
    t.codex.chats[0].reviewer = "auto_review";
    t.codex.chats[0].background = true;
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", null));
    try std.testing.expectEqualStrings("user", t.codex.chats[0].reviewer.?);
    try std.testing.expect(!t.codex.chats[0].killed);
}

test "a supervised Codex chat runs no shell command outside the sandbox" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: ChatKeyTest = .{ .codex = .{ .count = 1 } };
    try t.start(true);
    defer t.stop();
    for ([_]bool{ true, false }) |supervised| for ([_][]const u8{ "confirm touch a", "touch a" }) |args| {
        // Only a confirmed one with full access is run, which the fake can't.
        if (!supervised and std.mem.startsWith(u8, args, "confirm")) continue;
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        const result = try client.runSlashCommand(std.testing.allocator, .{ .command = .shell, .thread_id = "c-0", .raw_text = "/shell", .args = args, .supervised = supervised });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("Shell command was not run.", result.notice.?);
        try std.testing.expectEqual(supervised, std.mem.eql(u8, SHELL_NEEDS_FULL_ACCESS, result.transcript_body.?));
    };
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("shell"));
}

test "a Codex goal is set only with full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { supervised: bool, keeps_access: bool = false, had_full_access: bool = false, sets: usize }{
        .{ .supervised = true, .sets = 0 },
        .{ .supervised = false, .sets = 1 },
        // Codex would go on with the access of the last message.
        .{ .supervised = false, .keeps_access = true, .sets = 0 },
        .{ .supervised = false, .keeps_access = true, .had_full_access = true, .sets = 1 },
    }) |case| for ([_][]const u8{ "ship it", "active" }) |args| {
        var t: ChatKeyTest = .{ .codex = .{ .count = 1, .keeps_access = case.keeps_access } };
        t.codex.chats[0].full_access = case.had_full_access;
        try t.start(true);
        defer t.stop();
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        const result = try client.runSlashCommand(std.testing.allocator, .{ .command = .goal, .thread_id = "c-0", .raw_text = "/goal", .args = args, .supervised = case.supervised });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.sets, t.codex.asked("\"thread/goal/set\""));
        try std.testing.expectEqual(case.sets == 0, std.mem.eql(u8, "Codex goal not set.", result.notice.?));
        try std.testing.expectEqual(case.sets == 1, t.codex.chats[0].full_access);
    };
}

test "a Codex goal is paused when its chat became supervised while it was set" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { args: []const u8, later: provider_types.ChatAccess, beside: bool = false }{
        .{ .args = "ship it", .later = .supervised },
        .{ .args = "active", .later = .unknown },
        // A message at work goes on.
        .{ .args = "ship it", .later = .supervised, .beside = true },
    }) |case| {
        var t: AtOnceTest = .{};
        const codex = t.codex();
        codex.goals_begin = true;
        try t.keys.start(true);
        var message: AtOnceTest.Job = .{};
        var goal: AtOnceTest.Job = .{ .what = .{ .command = .goal }, .args = case.args, .later = case.later };
        var next: AtOnceTest.Job = .{ .supervised = true };
        defer t.stop(&.{ &message, &goal, &next });
        if (case.beside) {
            codex.holds = "turn/start";
            try message.begin();
            try codex.waitAsked(.held, 1);
        }
        try goal.run();
        try std.testing.expectEqualStrings("Codex goal marked paused.", goal.notice);
        try std.testing.expectEqualStrings(if (case.later == .supervised) GOAL_PAUSED_BY_SWITCH else codex_reviewer.refusalText(error.CodexChatAccessUnknown).?, goal.body);
        try std.testing.expect(!codex.chats[0].goal_active);
        try std.testing.expectEqual(case.beside, codex.chats[0].running);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.beside)), codex.asked("\"turn/interrupt\""));
        if (case.beside) {
            codex.goOn();
            try message.end();
            codex.chats[0].running = false;
        }
        // The goal had full access, so what is left of it ends like the rest.
        try next.run();
        try std.testing.expectEqual(@as(usize, 1), codex.asked("\"thread/archive\""));
    }
}

test "nothing goes on by itself in a supervised Codex chat" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Told = struct {
        times: usize = 0,
        by_switch: bool = false,

        fn event(context: ?*anyopaque, what: provider_types.StreamEvent) void {
            const told: *@This() = @ptrCast(@alignCast(context.?));
            if (what != .message or !std.mem.eql(u8, what.message.title, GOAL_PAUSED_TITLE)) return;
            told.times += 1;
            told.by_switch = std.mem.eql(u8, what.message.body, GOAL_PAUSED_BY_SWITCH);
        }
    };
    const Case = struct { chat: FakeCodexChats.Chat, keeps_goal: bool = false, resumes_goals: bool = false, sets_goal: bool = false, refusal: ?anyerror = null, pauses: usize = 0, stops: usize = 0 };
    for ([_]Case{
        .{ .chat = .{ .loaded = true } },
        .{ .chat = .{ .loaded = true, .goal_active = true, .full_access = true }, .pauses = 1 },
        // Loading it would take the goal up again.
        .{ .chat = .{ .goal_active = true, .full_access = true }, .pauses = 1 },
        .{ .chat = .{ .loaded = true, .goal_active = true, .full_access = true, .running = true }, .pauses = 1, .stops = 1 },
        .{ .chat = .{ .loaded = true, .goal_active = true, .running = true }, .pauses = 1, .stops = 1 },
        .{ .chat = .{ .loaded = true, .goal_active = true }, .keeps_goal = true, .refusal = error.CodexGoalNotPaused, .pauses = 1 },
        // This Codex takes up a paused one too. That was told when it was paused.
        .{ .chat = .{ .has_goal = true }, .resumes_goals = true, .pauses = 1, .stops = 1 },
        // A turn without a goal ends by itself. A supervised one is joined.
        .{ .chat = .{ .loaded = true, .full_access = true, .running = true }, .refusal = error.CodexStillUnlimited },
        .{ .chat = .{ .loaded = true, .running = true } },
        // The agent sets itself a goal.
        .{ .chat = .{ .loaded = true }, .sets_goal = true, .pauses = 2 },
    }) |case| {
        var t: ChatKeyTest = .{ .codex = .{ .count = 1, .keeps_goal = case.keeps_goal, .resumes_goals = case.resumes_goals, .during_turn = if (case.sets_goal) .goal else null } };
        t.codex.chats[0] = case.chat;
        try t.start(true);
        defer t.stop();
        var told: Told = .{};
        const result = ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = "c-0", .approval_policy = .on_request, .sandbox_mode = .workspace_write, .stream_context = &told, .on_stream_event = Told.event });
        if (result) |reply| {
            std.testing.allocator.free(reply.thread_id);
            std.testing.allocator.free(reply.reply_text);
            try std.testing.expect(case.refusal == null);
        } else |err| {
            try std.testing.expectEqual(case.refusal orelse return err, err);
            try std.testing.expect(codex_reviewer.refusalText(err) != null);
        }
        try std.testing.expectEqual(@as(usize, if (case.refusal == null) 1 else 0), t.codex.asked("\"turn/start\""));
        try std.testing.expectEqual(case.pauses, t.codex.asked("\"thread/goal/set\""));
        try std.testing.expectEqual(case.stops, t.codex.asked("\"turn/interrupt\""));
        try std.testing.expectEqual(@as(usize, if (case.pauses != 0 and case.refusal == null and !case.resumes_goals) 1 else 0), told.times);
        if (told.times != 0) try std.testing.expectEqual(!case.sets_goal, told.by_switch);
        if (case.chat.goal_active) try std.testing.expect(std.mem.indexOf(u8, t.codex.log.items, "\"paused\"").? < std.mem.indexOf(u8, t.codex.log.items, "\"thread/resume\"") orelse std.math.maxInt(usize));

        // With full access Verde leaves goals alone: a paused one stays paused.
        if (case.sets_goal) continue;
        t.codex.clearLog();
        const full = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = "c-0", .approval_policy = .never, .sandbox_mode = .danger_full_access });
        std.testing.allocator.free(full.thread_id);
        std.testing.allocator.free(full.reply_text);
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"thread/goal/"));
        try std.testing.expectEqual(case.keeps_goal, t.codex.chats[0].goal_active);
    }
}

test "an archived Codex chat comes back with its sub-agents before it is used" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Use = union(enum) { message, command: provider_types.ProviderSlashCommandId };
    const Case = struct { use: Use = .message, supervised: bool = true, old: bool = false, lists: bool = true };
    for ([_]Case{
        .{},
        .{ .old = true },
        // The chat goes on without them.
        .{ .lists = false },
        .{ .supervised = false },
        .{ .supervised = false, .old = true },
        .{ .use = .{ .command = .goal } },
        .{ .use = .{ .command = .goal }, .supervised = false },
        .{ .use = .{ .command = .review } },
        .{ .use = .{ .command = .compact } },
        .{ .use = .{ .command = .shell }, .supervised = false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var t: ChatKeyTest = .{ .codex = .{ .count = 5, .loads_archived = case.old, .parent_in_source = case.old, .lists_archived = case.lists } };
        // The second is a sub-agent, the third one's of its own, the fifth
        // another chat's.
        for ([_]?usize{ null, 0, 1, null, 3 }, 0..) |parent, index| t.codex.chats[index] = .{ .archived = true, .parent = parent };
        t.codex.chats[0].goal_active = case.supervised;
        try t.start(true);
        defer t.stop();
        // Once it is loaded, Codex isn't asked again.
        for ([_]bool{ true, false }) |first| {
            t.codex.clearLog();
            switch (case.use) {
                .message => {
                    const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .thread_id = "c-0", .approval_policy = if (case.supervised) .on_request else .never, .sandbox_mode = if (case.supervised) .workspace_write else .danger_full_access });
                    allocator.free(result.thread_id);
                    allocator.free(result.reply_text);
                    try std.testing.expectEqual(@as(usize, 1), t.codex.asked("\"turn/start\""));
                },
                .command => |id| {
                    var client = try Client.init(allocator, .{ .launch_on_connect = false });
                    defer client.deinit();
                    const args = switch (id) {
                        .goal => "status",
                        .shell => "confirm true",
                        else => "",
                    };
                    const result = try client.runSlashCommand(allocator, .{ .command = id, .thread_id = "c-0", .raw_text = "", .args = args, .supervised = case.supervised });
                    result.deinit(allocator);
                },
            }
            try std.testing.expectEqual(first, t.codex.asked("\"thread/unarchive\"") != 0);
        }
        for ([_]bool{ false, !case.lists, !case.lists, true, true }, t.codex.chats[0..5]) |archived, chat| try std.testing.expectEqual(archived, chat.archived);
        // Codex would take the goal up again, and doesn't find it before.
        try std.testing.expect(!t.codex.chats[0].goal_active);
    }

    // One that isn't archived is only asked about, and an error is no reason
    // not to load it.
    var t: ChatKeyTest = .{ .codex = .{ .count = 1 } };
    try t.start(true);
    defer t.stop();
    _ = try t.turn("boss", "c-0", null);
    try std.testing.expectEqual(@as(usize, 1), t.codex.asked("\"thread/unarchive\""));
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"thread/list\""));
}

test "a goal is paused without loading its thread, and its turn can be ended" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]struct { chat: FakeCodexChats.Chat, paused: bool, stops: usize }{
        .{ .chat = .{ .full_access = true }, .paused = false, .stops = 0 },
        .{ .chat = .{ .loaded = true, .full_access = true, .goal_active = true }, .paused = true, .stops = 0 },
        .{ .chat = .{ .loaded = true, .full_access = true, .goal_active = true, .running = true }, .paused = true, .stops = 1 },
    }) |case| {
        var t: ChatKeyTest = .{ .codex = .{ .count = 1 } };
        t.codex.chats[0] = case.chat;
        try t.start(true);
        defer t.stop();
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        try std.testing.expectEqual(case.paused, try client.pauseGoal("c-0"));
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"turn/interrupt\""));
        if (case.paused) try client.stopRunningTurn("c-0");
        try std.testing.expectEqual(case.stops, t.codex.asked("\"turn/interrupt\""));
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("\"thread/resume\""));
    }
}

test "a Codex review has the chat's access and gets an answer to everything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const COMMAND = "item/commandExecution/requestApproval";
    const MCP = "mcpServer/elicitation/request";
    const Case = struct { version: []const u8 = "0.180.0", supervised: bool, asks: ?[]const u8 = null, thread: ?[]const u8 = "c-0", answers: bool = true, keeps_access: bool = false, loaded: bool = false, background: bool = false, runs: bool = true };
    for ([_]Case{
        .{ .supervised = true },
        .{ .supervised = true, .asks = COMMAND },
        // An older one goes by what the chat was loaded with, and one with a
        // command still running isn't loaded anew.
        .{ .supervised = true, .version = "0.146.0" },
        .{ .supervised = true, .version = "0.146.0", .loaded = true },
        .{ .supervised = true, .version = "0.146.0", .loaded = true, .background = true, .runs = false },
        .{ .supervised = true, .keeps_access = true, .runs = false },
        .{ .supervised = false },
        .{ .supervised = false, .asks = COMMAND },
        .{ .supervised = false, .version = "0.146.0", .asks = COMMAND },
        .{ .supervised = false, .keeps_access = true },
        // Its sub-agent, another chat's, and one Codex doesn't know.
        .{ .supervised = true, .asks = COMMAND, .thread = "c-1" },
        .{ .supervised = true, .asks = MCP, .thread = "c-1" },
        .{ .supervised = false, .asks = COMMAND, .thread = "c-1" },
        .{ .supervised = true, .asks = COMMAND, .thread = "c-3", .answers = false },
        .{ .supervised = false, .asks = COMMAND, .thread = "c-3", .answers = false },
        .{ .supervised = false, .asks = MCP, .thread = "c-3", .answers = false },
        .{ .supervised = true, .asks = COMMAND, .thread = "x", .answers = false },
        .{ .supervised = false, .asks = COMMAND, .thread = "x", .answers = false },
        .{ .supervised = false, .asks = MCP, .thread = "x", .answers = false },
        .{ .supervised = false, .asks = MCP, .thread = null, .answers = false },
    }) |case| {
        errdefer std.debug.print("{?s} {?s} {}\n", .{ case.asks, case.thread, case.supervised });
        var t: ChatKeyTest = .{ .codex = .{ .count = 4, .version = case.version, .keeps_access = case.keeps_access } };
        if (case.asks) |method| t.codex.asks = .{ .method = method, .thread = case.thread };
        t.codex.chats[0].full_access = case.supervised;
        t.codex.chats[0].loaded = case.loaded;
        t.codex.chats[0].background = case.background;
        t.codex.chats[1].parent = 0;
        t.codex.chats[3].parent = 2;
        try t.start(true);
        defer t.stop();
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        const result = try client.runSlashCommand(std.testing.allocator, .{ .command = .review, .thread_id = "c-0", .raw_text = "/review", .args = "", .supervised = case.supervised });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.runs, t.codex.asked("\"review/start\"") == 1);
        try std.testing.expectEqual(case.runs, std.mem.eql(u8, "Codex review completed.", result.notice.?));
        if (case.runs and !case.keeps_access) try std.testing.expectEqual(!case.supervised, t.codex.chats[0].full_access);
        const answered = case.asks != null and case.answers;
        try std.testing.expectEqual(@as(usize, if (answered) 1 else 0), t.codex.asked("{\"id\":900"));
        try std.testing.expectEqual(@as(usize, if (answered and !case.supervised) 1 else 0), t.codex.asked("\"accept\""));
        try std.testing.expectEqual(answered and case.supervised, std.mem.endsWith(u8, result.transcript_body.?, REVIEW_REFUSED));
    }
}

test "each Codex chat gets its own key once and keeps it across turns" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    try std.testing.expectEqual(.given, try t.turn("boss", null, .standard));
    try std.testing.expectEqual(.given, try t.turn("peer", null, null));
    try t.expectHolder("boss", 0);
    try t.expectHolder("peer", 1);
    const first = t.codex.chats[0].key.?;

    // Loaded chats keep key and background commands, whatever the tier.
    t.codex.chats[0].background = true;
    for ([_]?provider_types.ServiceTier{ .standard, .fast, null }) |tier| {
        t.codex.clearLog();
        try std.testing.expectEqual(.given, try t.turn("boss", "c-0", tier));
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("X-Verde-Chat-Key"));
        // `turn/start` alone brings the tier.
        try std.testing.expectEqual(@as(usize, if (tier == null) 0 else 1), t.codex.asked("serviceTier"));
    }
    try std.testing.expect(!t.codex.chats[0].killed);
    try std.testing.expectEqual(first, t.codex.chats[0].key.?);

    // Unloaded after a while: the same key goes along when it is loaded again,
    // whoever loads it.
    t.codex.chats[0].loaded = false;
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", .fast));
    try std.testing.expectEqual(first, t.codex.chats[0].key.?);
    for ([_]*const fn (*Client) anyerror!void{ OwnedServerUses.goal, OwnedServerUses.steer }) |use| {
        t.codex.chats[0] = .{};
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        use(&client) catch {};
        try std.testing.expectEqual(first, t.codex.chats[0].key.?);
    }
    // A command for a loaded chat, and one for a chat without a key, are as
    // plain as ever.
    t.codex.chats[2] = .{};
    t.codex.count = 3;
    t.codex.clearLog();
    for ([_][]const u8{ "c-0", "c-2" }) |id| {
        var client = try Client.init(std.testing.allocator, .{ .launch_on_connect = false });
        defer client.deinit();
        try client.ensureThreadLoaded(id, RPC_WAIT);
    }
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("X-Verde-Chat-Key"));
    try t.expectHolder(null, 2);

    // A new app-server knows no key, and the old ones are over.
    try adoptOwnedServerForTest(t.server.url, &t.token);
    try t.expectHolder(null, 0);
    try t.expectHolder(null, 1);
    t.codex.chats[0] = .{};
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", null));
    try t.expectHolder("boss", 0);
    try std.testing.expect(!std.mem.eql(u8, &first, &t.codex.chats[0].key.?));
}

test "an idle Codex chat is resumed as ever and gets its key again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Step = struct { tier: ?provider_types.ServiceTier, resumes: usize, sent: usize, loads: usize };
    const always = [_]Step{
        // Loaded anew as without a key, then once more with it.
        .{ .tier = .standard, .resumes = 2, .sent = 1, .loads = 2 },
        .{ .tier = .standard, .resumes = 2, .sent = 1, .loads = 2 },
        // Twice the same: this Codex always does.
        .{ .tier = .standard, .resumes = 1, .sent = 1, .loads = 1 },
        .{ .tier = .fast, .resumes = 2, .sent = 1, .loads = 2 },
        .{ .tier = null, .resumes = 1, .sent = 0, .loads = 0 },
    };
    const on_change = [_]Step{
        .{ .tier = .standard, .resumes = 1, .sent = 0, .loads = 0 },
        .{ .tier = .fast, .resumes = 2, .sent = 1, .loads = 2 },
        .{ .tier = .fast, .resumes = 1, .sent = 0, .loads = 0 },
        .{ .tier = .fast, .resumes = 1, .sent = 0, .loads = 0 },
        .{ .tier = .standard, .resumes = 2, .sent = 1, .loads = 2 },
    };
    for ([_][]const Step{ &always, &on_change }, [_]bool{ false, true }) |steps, keeps_same_tier| {
        var t: ChatKeyTest = .{ .codex = .{ .keeps_same_tier = keeps_same_tier } };
        try t.start(true);
        defer t.stop();
        try std.testing.expectEqual(.given, try t.turn("boss", null, .standard));
        try std.testing.expectEqual(.given, try t.turn("peer", null, null));
        const key = t.codex.chats[0].key.?;
        for (steps, 0..) |step, index| {
            errdefer std.debug.print("keeps_same_tier {} step {d}\n", .{ keeps_same_tier, index });
            t.codex.clearLog();
            const loads = t.codex.chats[0].loads;
            try std.testing.expectEqual(.given, try t.turn("boss", "c-0", step.tier));
            try std.testing.expectEqual(key, t.codex.chats[0].key.?);
            // Another chat is not asked whose sub-agent it is.
            try std.testing.expectEqual(@as(usize, 0), t.codex.asked("thread/read"));
            try std.testing.expectEqual(step.resumes, t.codex.asked("\"thread/resume\""));
            try std.testing.expectEqual(step.sent, t.codex.asked("X-Verde-Chat-Key"));
            try std.testing.expectEqual(step.loads, t.codex.chats[0].loads - loads);
            // Every resume brings the tier, as it does without a key.
            try std.testing.expectEqual(if (step.tier == null) 0 else step.resumes + 1, t.codex.asked("serviceTier"));
        }
    }
}

test "a lost Codex key comes back only when nothing runs that it would end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    _ = try t.turn("boss", null, null);
    _ = try t.turn("peer", null, null);
    const lose = struct {
        fn lose(test_: *ChatKeyTest) void {
            codex_chat_keys.forgetConversation("c-0");
            test_.codex.chats[0] = .{ .loaded = true };
            test_.codex.clearLog();
        }
    }.lose;

    lose(&t);
    t.codex.chats[0].background = true;
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", .fast));
    try std.testing.expect(!t.codex.chats[0].killed and t.codex.chats[0].key == null);
    // Its command ended meanwhile.
    t.codex.chats[0].background = false;
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", .fast));
    try t.expectHolder("boss", 0);

    // A sub-agent is still loaded, somebody has the chat open, or Codex does
    // not take the config.
    t.codex.count = 3;
    t.codex.chats[2] = .{ .loaded = true, .parent = 0 };
    lose(&t);
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", null));
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("X-Verde-Chat-Key"));
    t.codex.chats[2] = .{ .loaded = true, .parent = 1 };
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", null));
    lose(&t);
    t.codex.open_elsewhere = true;
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", null));
    try std.testing.expect(try codex_chat_keys.held(std.testing.allocator, null, shared_server_state.generation, "c-0") == null);
    t.codex.open_elsewhere = false;
    t.codex.refuses_key = true;
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", null));
    t.codex.chats[0].loaded = false;
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", null));
    try std.testing.expect(t.codex.chats[0].loaded and t.codex.chats[0].key == null);
    try std.testing.expectEqual(.withheld, try t.turn("third", null, null));

    // A conversation that belongs to another chat now does not keep the key
    // of the first one.
    t.codex.refuses_key = false;
    try std.testing.expectEqual(.given, try t.turn("boss", "c-0", null));
    try std.testing.expectEqual(.given, try t.turn("third", "c-0", null));
    try t.expectHolder("third", 0);
}

test "a Codex chat keeps what it has while the system does not show its connection" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer codex_peer.test_holder = null;
    for ([_]enum { busy, idle, unloaded }{ .busy, .idle, .unloaded }) |state| {
        errdefer std.debug.print("{t}\n", .{state});
        codex_peer.test_holder = null;
        var t: ChatKeyTest = .{};
        try t.start(true);
        defer t.stop();
        try std.testing.expectEqual(.given, try t.turn("boss", null, .standard));
        const key = t.codex.chats[0].key.?;
        t.codex.chats[0].background = state == .busy;
        t.codex.chats[0].loaded = state != .unloaded;
        t.codex.clearLog();

        codex_peer.test_holder = .unknown;
        try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", .fast));
        try std.testing.expectEqual(.withheld, try t.turn("peer", null, null));
        try std.testing.expectEqual(@as(usize, 0), t.codex.asked("X-Verde-Chat-Key"));
        try std.testing.expect(!t.codex.chats[0].killed);
        // What Codex still holds stays good, what it dropped is over.
        try t.expectHolder(if (state == .busy) "boss" else null, 0);
        try std.testing.expectEqual(state == .busy, codex_chat_keys.isChat(shared_server_state.generation, "c-0"));

        codex_peer.test_holder = null;
        try std.testing.expectEqual(.given, try t.turn("boss", "c-0", .fast));
        try t.expectHolder("boss", 0);
        try std.testing.expectEqual(state == .busy, std.mem.eql(u8, &key, &t.codex.chats[0].key.?));
        try std.testing.expect(!t.codex.chats[0].killed);
        try std.testing.expectEqual(.given, try t.turn("peer", "c-1", null));
    }
}

test "a Codex chat whose key ended gets a new one that reaches Codex" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Way = enum { forgotten, moved, new_conversation, other_conversation, app_server_gone };
    for (std.enums.values(Way)) |way| {
        errdefer std.debug.print("{t}\n", .{way});
        var t: ChatKeyTest = .{};
        try t.start(true);
        defer t.stop();
        try std.testing.expectEqual(.given, try t.turn("boss", null, null));
        try std.testing.expectEqual(.given, try t.turn("peer", null, null));
        const old = t.codex.chats[0].key.?;
        const peer = t.codex.chats[1].key.?;
        const name: []const u8, const conversation: ?[]const u8, const index: usize = switch (way) {
            // Deleted and made again, or moved to another workspace. Codex
            // still has the conversation loaded, with the old key.
            .forgotten => .{ "boss", "c-0", 0 },
            .moved => .{ "third", "c-0", 0 },
            .new_conversation => .{ "boss", null, 2 },
            .other_conversation => .{ "boss", "c-2", 2 },
            .app_server_gone => .{ "boss", "c-0", 0 },
        };
        switch (way) {
            .forgotten, .moved => {
                codex_chat_keys.forgetChat(&t.registry, ChatKeyTest.chat("boss"));
                try t.expectHolder(null, 0);
            },
            .new_conversation => {},
            .other_conversation => t.codex.count = 3,
            .app_server_gone => {
                try adoptOwnedServerForTest(t.server.url, &t.token);
                try t.expectHolder(null, 0);
                for (t.codex.chats[0..2]) |*chat| chat.* = .{};
            },
        }
        try std.testing.expectEqual(.given, try t.turn(name, conversation, null));
        try t.expectHolder(name, index);
        try std.testing.expect(!std.mem.eql(u8, &old, &t.codex.chats[index].key.?));
        // The old one is dead even now that the chat runs again.
        t.codex.chats[0].key = old;
        try t.expectHolder(null, 0);
        // The other chat kept its own, unless Codex itself was gone.
        t.codex.chats[1].key = peer;
        try t.expectHolder(if (way == .app_server_gone) null else "peer", 1);
    }

    // A new conversation ends the old key also where it gets none itself.
    for ([_]bool{ true, false }) |starting| {
        var t: ChatKeyTest = .{};
        try t.start(true);
        defer t.stop();
        _ = try t.turn("boss", null, null);
        try t.expectHolder("boss", 0);
        t.codex.layer = "project";
        if (!starting) t.codex.count = 2;
        try std.testing.expectEqual(.withheld, try t.turn("boss", if (starting) null else "c-1", null));
        try t.expectHolder(null, 0);
    }
}

test "a Codex chat that cannot take a key runs as before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const verde = FakeCodexChats.OUR_VERDE;
    const Case = struct { version: []const u8 = "0.146.0", verde: []const u8 = verde, layer: []const u8 = "user", project_verde: bool = false, locked: bool = true, cannot_lock: bool = false, keyed: bool = false, cannot: bool = false, own_timeout: ?i64 = null };
    const headers = "{\"url\":\"" ++ FakeCodexChats.URL ++ "\",\"http_headers\":{\"X-Verde-MCP-Managed\":\"1\"";
    for ([_]Case{
        .{ .keyed = true },
        .{ .version = "1.0.0", .keyed = true },
        .{ .version = "0.145.9", .cannot = true },
        .{ .version = "0.120.0-alpha.3", .cannot = true },
        .{ .version = "0.146.0-alpha.3" },
        .{ .version = "0.0.0" },
        .{ .version = "" },
        // Locking it failed, which another program can cause. Then nothing it
        // says counts, its version included.
        .{ .locked = false },
        .{ .locked = false, .version = "0.145.9" },
        .{ .locked = false, .cannot_lock = true, .cannot = true },
        .{ .layer = "project" },
        .{ .project_verde = true },
        .{ .layer = "sessionFlags" },
        .{ .verde = "null" },
        .{ .verde = "{\"command\":\"verde\",\"args\":[\"mcp\"],\"env\":{\"VERDE_MCP_MANAGED\":\"1\"}}" },
        .{ .verde = headers ++ "},\"enabled\":false}" },
        // As Verde writes it today, and with a limit of the person's own.
        .{ .verde = headers ++ ",\"X-Verde-Tool-Timeout\":\"86400\"},\"tool_timeout_sec\":86400.0}", .keyed = true, .own_timeout = 86_400 },
        .{ .verde = headers ++ ",\"X-Verde-Tool-Timeout\":\"86400\"},\"tool_timeout_sec\":45}", .keyed = true, .own_timeout = 45 },
        .{ .verde = headers ++ "},\"tool_timeout_sec\":null}", .keyed = true },
        .{ .verde = headers ++ "}}", .keyed = true },
        .{ .verde = headers ++ "},\"environment_id\":null}", .keyed = true },
        .{ .verde = headers ++ "},\"environment_id\":\"local\"}", .keyed = true },
        .{ .verde = headers ++ "},\"environment_id\":\"box\"}" },
        .{ .verde = headers ++ ",\"x-verde-chat-key\":\"mine\"}}" },
        .{ .verde = headers ++ "},\"env_http_headers\":{\"X-VERDE-Chat-Key\":\"HOME\"}}" },
        .{ .verde = headers ++ "},\"http_headers_helper\":\"/bin/x\"}" },
        .{ .verde = "{\"url\":\"" ++ FakeCodexChats.URL ++ "\",\"http_headers\":{}}" },
        .{ .verde = "{\"url\":\"http://127.0.0.1:4778/mcp\",\"http_headers\":{\"X-Verde-MCP-Managed\":\"1\"}}" },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var t: ChatKeyTest = .{ .codex = .{ .version = case.version, .verde = case.verde, .layer = case.layer, .project_verde = case.project_verde } };
        try t.start(case.locked);
        defer t.stop();
        shared_server_state.cannot_lock = case.cannot_lock;
        const expected: codex_chat_keys.Outcome = if (case.keyed) .given else if (case.cannot) .cannot else .withheld;
        try std.testing.expectEqual(expected, try t.turn("boss", null, .fast));
        t.codex.chats[0].loaded = false;
        try std.testing.expectEqual(expected, try t.turn("boss", "c-0", .fast));
        try std.testing.expectEqual(case.keyed, try t.holder(0) != null);
        if (!case.keyed) try std.testing.expectEqual(@as(usize, 0), t.codex.asked("mcp_servers"));
        // Codex waits for the person unless its config says otherwise, and
        // Verde's server hears what holds.
        if (case.keyed) {
            try std.testing.expectEqual(if (case.own_timeout == null) @as(?i64, provider_mcp.PERSON_WAIT_SECONDS) else null, t.codex.chats[0].told_timeout);
            try std.testing.expectEqual(case.own_timeout orelse provider_mcp.PERSON_WAIT_SECONDS, t.codex.chats[0].promised);
        }
    }

    // The entry changed hands while the chat was open: no more proof.
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    _ = try t.turn("boss", null, null);
    try t.expectHolder("boss", 0);
    t.codex.layer = "project";
    try std.testing.expectEqual(.withheld, try t.turn("boss", "c-0", null));
    try t.expectHolder(null, 0);
    // Codex forgot the key and address, so the chat uses that entry.
    try std.testing.expect(t.codex.chats[0].key == null);
}

test "Windows needs a newer Codex for chat keys" {
    for ([_]struct { []const u8, ChatKeySupport, ChatKeySupport }{
        .{ "0.145.9", .too_old, .too_old },
        .{ "0.146.0", .known, .too_old },
        .{ "0.148.9", .known, .too_old },
        .{ "0.149.0-alpha.1", .unknown, .unknown },
        .{ "0.149.0", .known, .known },
    }) |case| {
        const payload = try std.testing.allocator.print("{{\"userAgent\":\"editorts_native/{s} (x)\"}}", .{case[0]});
        defer std.testing.allocator.free(payload);
        try std.testing.expectEqual(case[1], initializedChatKeySupport(std.testing.allocator, payload, .linux));
        try std.testing.expectEqual(case[1], initializedChatKeySupport(std.testing.allocator, payload, .macos));
        try std.testing.expectEqual(case[2], initializedChatKeySupport(std.testing.allocator, payload, .windows));
    }
}

test "only a chat's own turn hands Codex a key" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: ChatKeyTest = .{};
    try t.start(true);
    defer t.stop();
    var outcome: std.atomic.Value(codex_chat_keys.Outcome) = .init(.undecided);
    // A title, or anything else without a turn; then a side reply, which even
    // inside one is another session.
    for ([_]bool{ false, true }) |side| {
        if (side) codex_chat_keys.setTurn(.{ .registry = &t.registry, .allocator = std.testing.allocator, .chat = ChatKeyTest.chat("boss"), .outcome = &outcome });
        defer codex_chat_keys.setTurn(null);
        const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .cwd = "/repo", .mid_task_reply = side });
        std.testing.allocator.free(result.thread_id);
        std.testing.allocator.free(result.reply_text);
    }
    try std.testing.expectEqual(.undecided, outcome.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), t.codex.asked("X-Verde-Chat-Key") + t.codex.asked("\"includeLayers\":true"));
    // Without a folder nobody can say which `verde` it would be.
    codex_chat_keys.setTurn(.{ .registry = &t.registry, .allocator = std.testing.allocator, .chat = ChatKeyTest.chat("boss"), .outcome = &outcome });
    defer codex_chat_keys.setTurn(null);
    const result = try ChatKeyTest.prompt(.{ .prompt = "hi" });
    std.testing.allocator.free(result.thread_id);
    std.testing.allocator.free(result.reply_text);
    try std.testing.expectEqual(.withheld, outcome.load(.acquire));
}

test "Verde remembers what level a Codex chat ran at, and whether without a key" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |keyed| {
        var t: ChatKeyTest = .{ .codex = .{ .version = if (keyed) "0.146.0" else "0.145.9" } };
        try t.start(true);
        defer t.stop();
        codex_commands.forgetAllForTest();
        defer codex_commands.forgetAllForTest();
        const later: codex_commands.Process = .{ .pid = 1, .started = std.math.maxInt(u32) };
        const stranger: codex_conversations.Call = .{ .thread = "somebody" };
        const run = struct {
            fn run(test_: *ChatKeyTest, thread_id: ?[]const u8, mode: provider_types.SandboxMode) !void {
                var outcome: std.atomic.Value(codex_chat_keys.Outcome) = .init(.undecided);
                codex_chat_keys.setTurn(.{ .registry = &test_.registry, .allocator = std.testing.allocator, .chat = ChatKeyTest.chat("boss"), .outcome = &outcome });
                defer codex_chat_keys.setTurn(null);
                const result = try ChatKeyTest.prompt(.{ .prompt = "hi", .cwd = "/repo", .thread_id = thread_id, .sandbox_mode = mode });
                std.testing.allocator.free(result.thread_id);
                std.testing.allocator.free(result.reply_text);
            }
        }.run;
        const boss: codex_conversations.Call = .{ .thread = "c-0", .session = "c-0" };
        try run(&t, null, .danger_full_access);
        try std.testing.expect(boss.level() == .full_access and !stranger.mayBeSupervised());
        // A title is no chat, and has no sub-agents.
        const title = try ChatKeyTest.prompt(.{ .prompt = "hi", .sandbox_mode = .workspace_write });
        std.testing.allocator.free(title.thread_id);
        std.testing.allocator.free(title.reply_text);
        try std.testing.expect((codex_conversations.Call{ .thread = "c-1" }).level() == .supervised and !stranger.mayBeSupervised());
        // Nor can it make a command of another one unclear.
        try std.testing.expect(!codex_commands.mayBeSupervised(later) and !codex_commands.mayBeLeftBySupervised(later));
        try run(&t, "c-0", .workspace_write);
        try std.testing.expectEqual(builtin.os.tag == .linux, codex_commands.mayBeSupervised(later));
        try std.testing.expect(boss.level() == .supervised);
        try std.testing.expectEqual(!keyed, stranger.mayBeSupervised());
        // All of it is over with the app-server.
        try adoptOwnedServerForTest(t.server.url, &t.token);
        try std.testing.expect(boss.level() == null and !stranger.mayBeSupervised());
        try std.testing.expect(!codex_commands.mayBeSupervised(later));
        try std.testing.expectEqual(builtin.os.tag == .linux, codex_commands.mayBeLeftBySupervised(later));
    }
}

fn ownProcessForTest() codex_peer.Process {
    return codex_peer.identify(platform_runtime.processId()).?;
}

/// Makes `url` the owned app-server of this process, with a harmless child in
/// front of it as a launcher would be.
fn adoptOwnedServerForTest(url: []const u8, token: ?[]const u8) !void {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const child = try platform_process.spawn(std.testing.allocator, threaded.io(), .{
        .argv = &.{ "sleep", "60" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    stopOwnedServerLocked();
    shared_server_state.child = child;
    shared_server_state.owns_child = true;
    @memcpy(shared_server_state.url_bytes[0..url.len], url);
    shared_server_state.url_len = url.len;
    if (token) |value| shared_server_state.socket_token = value[0..SOCKET_TOKEN_LEN].*;
    shared_server_state.socket_locked = token != null;
    if (token != null) shared_server_state.server_process = ownProcessForTest();
    shared_server_state.holder_unknown.store(false, .release);
}

/// Makes a process that serves nothing the owned app-server at `url`, and
/// returns its number.
pub fn runUnansweringServerForTest(url: []const u8) !u64 {
    try adoptOwnedServerForTest(url, null);
    shared_server_state.mutex.lock();
    defer shared_server_state.mutex.unlock();
    return shared_server_state.generation;
}

const OwnedServerUses = struct {
    const thread: []const u8 = "c-0";

    fn authState(client: *Client) !void {
        _ = try client.authState();
    }
    fn listThreads(client: *Client) !void {
        _ = try client.listThreads(std.testing.allocator);
    }
    fn listModels(client: *Client) !void {
        _ = try client.listModels(std.testing.allocator);
    }
    fn sendPrompt(client: *Client) !void {
        _ = try client.sendPrompt(std.testing.allocator, .{ .prompt = "hi", .thread_id = thread });
    }
    fn startThread(client: *Client) !void {
        _ = try client.sendPrompt(std.testing.allocator, .{ .prompt = "hi" });
    }
    fn sideReply(client: *Client) !void {
        _ = try client.sendPrompt(std.testing.allocator, .{ .prompt = "hi", .mid_task_reply = true });
    }
    fn usage(client: *Client) !void {
        _ = try client.runSlashCommand(std.testing.allocator, .{ .command = .usage, .thread_id = null, .raw_text = "/usage", .args = "" });
    }
    fn planUsage(client: *Client) !void {
        _ = try client.readUsagePayloadsAlloc(std.testing.allocator);
    }
    fn goal(client: *Client) !void {
        (try client.runSlashCommand(std.testing.allocator, .{ .command = .goal, .thread_id = thread, .raw_text = "/goal", .args = "" })).deinit(std.testing.allocator);
    }
    fn compact(client: *Client) !void {
        _ = try client.runSlashCommand(std.testing.allocator, .{ .command = .compact, .thread_id = thread, .raw_text = "/compact", .args = "" });
    }
    fn review(client: *Client) !void {
        _ = try client.runSlashCommand(std.testing.allocator, .{ .command = .review, .thread_id = thread, .raw_text = "/review", .args = "" });
    }
    fn stop(client: *Client) !void {
        try client.interruptThread(.{ .thread_id = thread, .turn_id = "turn-1" });
    }
    fn steer(client: *Client) !void {
        try client.steerThread(.{ .thread_id = thread, .turn_id = "turn-1", .prompt = "hi" });
    }
    fn endBackgroundCommand(client: *Client) !void {
        try client.terminateBackgroundTerminal(thread, "1");
    }
    fn pollBackgroundCommand(client: *Client) !void {
        _ = try client.backgroundTerminalIsRunning(thread, "1");
    }
    fn afterStop(client: *Client) !void {
        try client.ensureConnected();
        var second = try client.connectAfterStop();
        second.deinit();
    }
};

test "every use of the owned Codex app-server presents its socket password" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    const token = try newSocketToken();
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &token };
    try server.start();
    defer server.stop();
    try adoptOwnedServerForTest(server.url, &token);

    var expected: usize = 0;
    inline for (@typeInfo(OwnedServerUses).@"struct".decl_names) |name| {
        if (comptime std.mem.eql(u8, name, "thread")) continue;
        var client = try Client.init(std.testing.allocator, .{});
        defer client.deinit();
        try std.testing.expect(client.socketIsLocked());
        // The use itself has to connect again.
        client.closeStream();
        try std.testing.expect(!client.socketIsLocked());
        if (@field(OwnedServerUses, name)(&client)) |_| {} else |err| {
            errdefer std.debug.print("{s} failed with {s}\n", .{ name, @errorName(err) });
            try std.testing.expect(err != error.NotConnected);
        }
        expected += if (comptime std.mem.eql(u8, name, "afterStop")) 3 else 2;
        errdefer std.debug.print("after {s}\n", .{name});
        try std.testing.expectEqual(expected, server.accepted.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), server.refused.load(.acquire));
    }
}

test "a Codex app-server that wants another password or none is not used as the owned one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    const token = try newSocketToken();
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &token };
    try server.start();
    defer server.stop();

    const other = try newSocketToken();
    try adoptOwnedServerForTest(server.url, &other);
    try std.testing.expectError(error.NotConnected, Client.init(std.testing.allocator, .{ .launch_on_connect = false }));
    try adoptOwnedServerForTest(server.url, null);
    try std.testing.expectError(error.NotConnected, Client.init(std.testing.allocator, .{ .launch_on_connect = false }));
    try std.testing.expectEqual(@as(usize, 2), server.refused.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.accepted.load(.acquire));
}

test "Codex servers without a password still work, and say that they are not locked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    // Refuses a connection that does present one.
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = null };
    try server.start();
    defer server.stop();

    // An older Codex that this process owns.
    try adoptOwnedServerForTest(server.url, null);
    {
        var client = try Client.init(std.testing.allocator, .{});
        defer client.deinit();
        try std.testing.expect(client.owned_server_generation != null);
        try std.testing.expect(!client.socketIsLocked());
    }

    // A configured URL, even while this process owns a locked server.
    const token = try newSocketToken();
    try adoptOwnedServerForTest("ws://127.0.0.1:1", &token);
    var client = try Client.init(std.testing.allocator, .{ .websocket_url = server.url });
    defer client.deinit();
    try std.testing.expect(client.owned_server_generation == null);
    try std.testing.expect(!client.socketIsLocked());
    try std.testing.expectEqual(@as(usize, 2), server.accepted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.refused.load(.acquire));
}

/// A `codex` that notes how it was launched, then idles like a server. Told to
/// pick a port it names the one in the file `port`, if there is one.
const FakeCodexCli = struct {
    tmp: std.testing.TmpDir,
    directory: []u8,
    executable: []u8,

    const allocator = std.testing.allocator;

    fn init(help: []const u8) !FakeCodexCli {
        // The sweep looks at every process on this machine, real ones included.
        orphan_reap_once.store(true, .release);
        shutdownOwnedServer();
        shared_server_state.lock_retry = .{};
        shared_server_state.idle_question_ms = null;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(directory);
        const owned_directory = try allocator.dupe(u8, directory);
        errdefer allocator.free(owned_directory);
        const script = try allocator.print(
            \\#!/bin/sh
            \\cd '{s}' || exit 1
            \\if [ "$2" = --help ]; then echo probed >> probes; echo '{s}'; exit 0; fi
            \\echo "$3" >> launches
            \\env > env
            \\printf '%s\n' "$@" > args.tmp
            \\mv args.tmp args
            \\if [ "$3" = ws://127.0.0.1:0 ] && [ -f port ]; then
            \\  printf 'codex app-server (WebSockets)\n  listening on: ws://127.0.0.1:%s\n' "$(cat port)" >&2
            \\fi
            \\exec sleep 60
            \\
        , .{ directory, help });
        defer allocator.free(script);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "codex", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
        return .{ .tmp = tmp, .directory = owned_directory, .executable = try std.fs.path.join(allocator, &.{ owned_directory, "codex" }) };
    }

    fn deinit(self: *FakeCodexCli) void {
        allocator.free(self.executable);
        allocator.free(self.directory);
        self.tmp.cleanup();
    }

    fn read(self: *FakeCodexCli, name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, name, allocator, .limited(64 * 1024));
    }

    fn tellPort(self: *FakeCodexCli, port: u16) !void {
        var buffer: [8]u8 = undefined;
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "port", .data = try std.fmt.bufPrint(&buffer, "{d}", .{port}) });
    }

    /// Where it was told to listen, one a line for every launch.
    fn expectLaunches(self: *FakeCodexCli, count: usize) ![]u8 {
        // The last one may only just have started.
        var waited: usize = 0;
        const launches = while (true) : (waited += 10) {
            const launches = try self.read("launches");
            if (std.mem.count(u8, launches, "\n") >= count or waited >= 5_000) break launches;
            allocator.free(launches);
            sleepMs(10);
        };
        errdefer allocator.free(launches);
        try std.testing.expectEqual(count, std.mem.count(u8, launches, "\n"));
        return launches;
    }

    /// Launches it as the owned server and returns its arguments, one a line.
    /// The port it names may be one of this process.
    fn launch(self: *FakeCodexCli, purpose: Client.ServerPurpose) ![]u8 {
        codex_peer.test_listener_pid = ownProcessForTest().pid;
        defer codex_peer.test_listener_pid = null;
        shutdownOwnedServer();
        self.tmp.dir.deleteFile(std.testing.io, "args") catch {};
        var client: Client = .{
            .allocator = allocator,
            .config = .{ .executable = self.executable },
            .loaded_threads = .init(allocator),
        };
        defer client.deinit();
        {
            shared_server_state.mutex.lock();
            defer shared_server_state.mutex.unlock();
            try client.spawnWebSocketServer(purpose, .after(START_TIMEOUT_MS));
        }
        var waited: usize = 0;
        while (waited < 10_000) : (waited += 20) {
            return self.read("args") catch {
                sleepMs(20);
                continue;
            };
        }
        return error.FakeCodexDidNotStart;
    }
};

test "a private Codex app-server gets a fresh password of which only the hash is passed on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    var codex = try FakeCodexCli.init("      --ws-token-sha256 <HEX>");
    defer codex.deinit();
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = null };
    try server.start();
    defer server.stop();
    try codex.tellPort(server.listener.socket.address.getPort());

    var previous: [SOCKET_TOKEN_LEN]u8 = @splat(0);
    for (0..2) |_| {
        const args = try codex.launch(.private);
        defer std.testing.allocator.free(args);
        try std.testing.expect(shared_server_state.socket_locked);
        try std.testing.expectEqual(codex_launch.LockRetry{}, shared_server_state.lock_retry);
        var url_buffer: [OWNED_URL_CAPACITY]u8 = undefined;
        try std.testing.expectEqualStrings(server.url, ownedServerUrl(&url_buffer).?.url);
        const token = shared_server_state.socket_token;
        try std.testing.expect(!std.mem.eql(u8, &previous, &token));
        previous = token;

        const expected = try std.testing.allocator.print(
            "app-server\n--listen\nws://127.0.0.1:0\n--ws-auth\ncapability-token\n--ws-token-sha256\n{s}\n",
            .{&socketTokenHash(&token)},
        );
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, args);
        const environment = try codex.read("env");
        defer std.testing.allocator.free(environment);
        try std.testing.expect(std.mem.indexOf(u8, environment, &token) == null);
    }

    shutdownOwnedServer();
    try std.testing.expect(!shared_server_state.socket_locked);
    try std.testing.expect(std.mem.allEqual(u8, &shared_server_state.socket_token, 0));
}

test "a Codex app-server that is too old or has a configured URL starts as before" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    {
        // What 0.120.0 offers: a password, but only through a file.
        var old = try FakeCodexCli.init("--ws-auth <MODE> --ws-token-file <PATH>");
        defer old.deinit();
        const args = try old.launch(.private);
        defer std.testing.allocator.free(args);
        var url_buffer: [OWNED_URL_CAPACITY]u8 = undefined;
        const expected = try std.testing.allocator.print("app-server\n--listen\n{s}\n", .{ownedServerUrl(&url_buffer).?.url});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, args);
        try std.testing.expect(!shared_server_state.socket_locked);
        // Its agents can have no key, whoever interferes.
        try std.testing.expect(ownedServerCannotLock(shared_server_state.generation));
        // Launched and asked once only, and not to be tried again.
        const probes = try old.read("probes");
        defer std.testing.allocator.free(probes);
        try std.testing.expectEqualStrings("probed\n", probes);
        std.testing.allocator.free(try old.expectLaunches(1));
        try std.testing.expectEqual(@as(?i64, null), shared_server_state.lock_retry.not_before_ms);
    }
    var current = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer current.deinit();
    const args = try current.launch(.{ .configured_url = "ws://127.0.0.1:1" });
    defer std.testing.allocator.free(args);
    try std.testing.expectEqualStrings("app-server\n--listen\nws://127.0.0.1:1\n", args);
    try std.testing.expect(!shared_server_state.socket_locked);
}

test "a program on the port of a silent Codex never sees a password" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    // Runs, like one stopped before it could bind, but never says where.
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();

    // Takes the port of the launch without a password as soon as it is known.
    const Impostor = struct {
        codex: *FakeCodexCli,
        server: FakeAppServer,
        listening: bool = false,

        fn run(self: *@This()) void {
            for (0..1_500) |_| {
                sleepMs(10);
                const launches = self.codex.read("launches") catch continue;
                defer std.testing.allocator.free(launches);
                var lines = std.mem.tokenizeScalar(u8, launches, '\n');
                while (lines.next()) |url| {
                    const port = std.fmt.parseInt(u16, url["ws://127.0.0.1:".len..], 10) catch continue;
                    if (port == 0) continue;
                    self.server.startOn(port) catch return;
                    self.listening = true;
                    return;
                }
            }
        }
    };
    var impostor: Impostor = .{
        .codex = &codex,
        // Refuses, and counts, a connection that does present a password.
        .server = .{ .threaded = .init(std.testing.allocator, .{}), .token = null },
    };
    defer if (impostor.listening) impostor.server.stop() else impostor.server.threaded.deinit();
    {
        const thread = try std.Thread.spawn(.{}, Impostor.run, .{&impostor});
        defer thread.join();
        // Works as it did before there was a password, and says so.
        var client = try Client.init(std.testing.allocator, .{ .executable = codex.executable });
        defer client.deinit();
        try std.testing.expect(!client.socketIsLocked());
        try std.testing.expect(shared_server_state.child != null);
        // This one could have a lock, and somebody may have prevented it.
        try std.testing.expectError(error.SocketNotLocked, client.chatKeyServer());
    }
    try std.testing.expect(!shared_server_state.socket_locked);
    try std.testing.expect(std.mem.allEqual(u8, &shared_server_state.socket_token, 0));
    try std.testing.expectEqual(@as(usize, 1), impostor.server.accepted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), impostor.server.refused.load(.acquire));

    // It stays, so later chats do not wait again,
    const pid = shared_server_state.child.?.processId();
    recycleIdleStaleOwnedServer(std.testing.allocator, codex.executable);
    try std.testing.expectEqual(pid, shared_server_state.child.?.processId());
    std.testing.allocator.free(try codex.expectLaunches(2));
    // until the lock is due for another try and it has nothing left to do.
    try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
    shared_server_state.lock_retry.not_before_ms = codex_launch.nowMs();
    shared_server_state.active_clients = 1;
    impostor.server.loaded = "{\"data\":[],\"nextCursor\":null}";
    recycleIdleStaleOwnedServer(std.testing.allocator, codex.executable);
    try std.testing.expect(shared_server_state.child != null);
    shared_server_state.active_clients = 0;
    for ([_]?[]const u8{ null, "{}", "{\"data\":[\"thread-1\"],\"nextCursor\":null}", "{\"data\":[],\"nextCursor\":\"more\"}" }) |loaded| {
        impostor.server.loaded = loaded;
        shared_server_state.idle_question_ms = null;
        recycleIdleStaleOwnedServer(std.testing.allocator, codex.executable);
        try std.testing.expect(shared_server_state.child != null);
    }
    impostor.server.loaded = "{\"data\":[],\"nextCursor\":null}";
    // Just asked.
    recycleIdleStaleOwnedServer(std.testing.allocator, codex.executable);
    try std.testing.expect(shared_server_state.child != null);
    shared_server_state.idle_question_ms = null;
    recycleIdleStaleOwnedServer(std.testing.allocator, codex.executable);
    try std.testing.expect(shared_server_state.child == null);

    // A restart before that does not wait for the lock again.
    shared_server_state.lock_retry.not_before_ms = codex_launch.nowMs() + 60_000;
    const began = codex_launch.nowMs();
    std.testing.allocator.free(try codex.launch(.private));
    try std.testing.expect(codex_launch.nowMs() - began < 2_000);
    const launches = try codex.expectLaunches(3);
    defer std.testing.allocator.free(launches);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, launches, "ws://127.0.0.1:0\n"));
    try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
}

test "a moment without free file handles does not end the running Codex" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer shutdownOwnedServer();
    const url = "ws://127.0.0.1:1";
    const token = try newSocketToken();
    try adoptOwnedServerForTest(url, &token);
    var token_buffer: [SOCKET_TOKEN_LEN]u8 = undefined;
    {
        const handles = try codex_peer.NoFreeHandles.begin();
        defer handles.end();
        try std.testing.expect(ownedServerAccess(url, &token_buffer, false) != null);
    }
    try std.testing.expect(shared_server_state.child != null and shared_server_state.socket_locked);
    try std.testing.expect(ownedServerAccess(url, &token_buffer, false).? != null);
}

test "a program that has the port instead of Codex is never told the password" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer shutdownOwnedServer();
    var impostor: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = null };
    try impostor.start();
    defer impostor.stop();
    const token = try newSocketToken();
    const io = std.testing.io;

    for ([_]bool{ true, false }) |real_codex_ended| {
        // The launcher runs on in both cases.
        try adoptOwnedServerForTest(impostor.url, &token);
        var real = try platform_process.spawn(std.testing.allocator, io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        defer if (real.child.id != null) real.kill(io);
        shared_server_state.server_process = codex_peer.identify(real.processId().?).?;
        if (real_codex_ended) real.kill(io);
        try std.testing.expectError(error.NotConnected, Client.init(std.testing.allocator, .{ .launch_on_connect = false }));
        // The launcher goes too when what it launched is gone.
        try std.testing.expectEqual(real_codex_ended, shared_server_state.child == null);
    }

    // A Codex whose named port turns out to be someone else's.
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();
    try codex.tellPort(impostor.listener.socket.address.getPort());
    var client: Client = .{ .allocator = std.testing.allocator, .config = .{ .executable = codex.executable }, .loaded_threads = .init(std.testing.allocator) };
    defer client.deinit();
    {
        shared_server_state.mutex.lock();
        defer shared_server_state.mutex.unlock();
        try client.spawnWebSocketServer(.private, .after(START_TIMEOUT_MS));
    }
    try std.testing.expect(!shared_server_state.socket_locked);
    try std.testing.expect(std.mem.allEqual(u8, &shared_server_state.socket_token, 0));
    try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
    try std.testing.expectEqual(@as(usize, 0), impostor.accepted.load(.acquire) + impostor.refused.load(.acquire));
}

test "a new Codex that the system does not show on its port is started without a password" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    defer codex_peer.test_holder = null;
    for ([_]codex_peer.Holder{ .unknown, .other }) |answer| {
        var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
        defer codex.deinit();
        var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &shared_server_state.socket_token };
        try server.start();
        defer server.stop();
        try codex.tellPort(server.listener.socket.address.getPort());

        codex_peer.test_holder = answer;
        const began = codex_launch.nowMs();
        std.testing.allocator.free(try codex.launch(.private));
        const took = codex_launch.nowMs() - began;
        try std.testing.expect(took < RECOGNISE_TIMEOUT_MS + 2_000);
        try std.testing.expect(!shared_server_state.socket_locked);
        try std.testing.expect(shared_server_state.child != null);
        try std.testing.expect(std.mem.allEqual(u8, &shared_server_state.socket_token, 0));
        try std.testing.expectEqual(@as(usize, 0), server.accepted.load(.acquire) + server.refused.load(.acquire));
        // Waits before the next try, as for a Codex that names no port.
        try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
        const wait = shared_server_state.lock_retry.not_before_ms.? - codex_launch.nowMs();
        try std.testing.expect(wait > 9 * 60_000 and wait <= 10 * 60_000);
        const launches = try codex.expectLaunches(2);
        defer std.testing.allocator.free(launches);
        try std.testing.expect(std.mem.startsWith(u8, launches, "ws://127.0.0.1:0\n"));

        // The next start does not try it again before that.
        std.testing.allocator.free(try codex.launch(.private));
        std.testing.allocator.free(try codex.expectLaunches(3));
        try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);

        // It does afterwards, and locks once the system says it again.
        codex_peer.test_holder = null;
        shared_server_state.lock_retry.not_before_ms = codex_launch.nowMs();
        std.testing.allocator.free(try codex.launch(.private));
        try std.testing.expect(shared_server_state.socket_locked);
        try std.testing.expectEqual(codex_launch.LockRetry{}, shared_server_state.lock_retry);
    }
}

test "a running Codex keeps its chats when the system stops showing its connections" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer shutdownOwnedServer();
    defer codex_peer.test_holder = null;
    const token = try newSocketToken();
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &token };
    try server.start();
    defer server.stop();
    try adoptOwnedServerForTest(server.url, &token);
    const pid = shared_server_state.child.?.processId();
    const generation = shared_server_state.generation;
    var busy = try Client.init(std.testing.allocator, .{});
    defer busy.deinit();
    try std.testing.expect(busy.socketIsLocked());

    codex_peer.test_holder = .unknown;
    for ([_]i64{ HOLDER_WAIT_MS + HOLDER_RECHECK_MS, 2 * HOLDER_RECHECK_MS }) |expected| {
        const began = codex_launch.nowMs();
        var client = try Client.init(std.testing.allocator, .{});
        defer client.deinit();
        const took = codex_launch.nowMs() - began;
        try std.testing.expect(took >= expected and took < expected + 1_500);
        // It works, but nothing of one chat may be handed to it.
        try std.testing.expect(client.owned_server_generation != null);
        try std.testing.expect(!client.socketIsLocked());
    }
    codex_peer.test_holder = null;
    var client = try Client.init(std.testing.allocator, .{});
    defer client.deinit();
    try std.testing.expect(client.socketIsLocked());

    // The same server all along, with the first chat still connected to it.
    try std.testing.expectEqual(pid, shared_server_state.child.?.processId());
    try std.testing.expectEqual(generation, shared_server_state.generation);
    try std.testing.expect(busy.socketIsLocked());
    try std.testing.expectEqual(@as(usize, 4), server.accepted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.refused.load(.acquire));

    // Not when another process certainly has the port.
    var real = try platform_process.spawn(std.testing.allocator, std.testing.io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer real.kill(std.testing.io);
    shared_server_state.server_process = codex_peer.identify(real.processId().?).?;
    codex_peer.test_holder = .unknown;
    try std.testing.expectError(error.NotConnected, Client.init(std.testing.allocator, .{ .launch_on_connect = false }));
    try std.testing.expectEqual(@as(usize, 4), server.accepted.load(.acquire));
}

/// A Codex on whatever port the start without a password chooses.
const UnlockedStart = struct {
    codex: *FakeCodexCli,
    server: FakeAppServer,
    listening: bool = false,

    fn run(self: *@This()) void {
        for (0..1_000) |_| {
            sleepMs(10);
            const launches = self.codex.read("launches") catch continue;
            defer std.testing.allocator.free(launches);
            const url = std.mem.trimEnd(u8, launches, "\n");
            const colon = std.mem.lastIndexOfScalar(u8, url, ':') orelse continue;
            const port = std.fmt.parseInt(u16, url[colon + 1 ..], 10) catch continue;
            if (port == 0) continue;
            self.server.startOn(port) catch return;
            self.listening = true;
            return;
        }
    }
};

test "a chat gets a new Codex when the running one no longer has its port" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer shutdownOwnedServer();
    defer codex_peer.test_holder = null;
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();
    var locked: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = null };
    try locked.start();
    defer locked.stop();
    const token = try newSocketToken();
    try adoptOwnedServerForTest(locked.url, &token);
    try codex.tellPort(locked.listener.socket.address.getPort());

    var unlocked: UnlockedStart = .{ .codex = &codex, .server = .{ .threaded = .init(std.testing.allocator, .{}), .token = null } };
    defer if (unlocked.listening) unlocked.server.stop() else unlocked.server.threaded.deinit();
    codex_peer.test_holder = .other;
    codex_peer.test_listener_pid = ownProcessForTest().pid;
    defer codex_peer.test_listener_pid = null;
    const thread = try std.Thread.spawn(.{}, UnlockedStart.run, .{&unlocked});
    defer thread.join();
    var client = try Client.init(std.testing.allocator, .{ .executable = codex.executable });
    defer client.deinit();
    try std.testing.expect(!client.socketIsLocked());
    try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
    try std.testing.expectEqual(@as(usize, 1), unlocked.server.accepted.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), locked.accepted.load(.acquire) + locked.refused.load(.acquire));
}

test "a chat gets a Codex without a password when a new one locks but lets nobody in" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();
    const another = try newSocketToken();
    var locked: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &another };
    try locked.start();
    defer locked.stop();
    try codex.tellPort(locked.listener.socket.address.getPort());

    var unlocked: UnlockedStart = .{ .codex = &codex, .server = .{ .threaded = .init(std.testing.allocator, .{}), .token = null } };
    defer if (unlocked.listening) unlocked.server.stop() else unlocked.server.threaded.deinit();
    codex_peer.test_listener_pid = ownProcessForTest().pid;
    defer codex_peer.test_listener_pid = null;
    const thread = try std.Thread.spawn(.{}, UnlockedStart.run, .{&unlocked});
    defer thread.join();
    var client = try Client.init(std.testing.allocator, .{ .executable = codex.executable });
    defer client.deinit();
    try std.testing.expect(!client.socketIsLocked());
    try std.testing.expect(locked.refused.load(.acquire) > 0);
    try std.testing.expectEqual(@as(usize, 1), unlocked.server.accepted.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), shared_server_state.lock_retry.failures);
    std.testing.allocator.free(try codex.expectLaunches(2));
}

test "starting Codex is given up at once when Verde stops it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    // Never says where it listens.
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();
    const Chat = struct {
        fn run(executable: []const u8, result: *?anyerror) void {
            var client = Client.init(std.testing.allocator, .{ .executable = executable }) catch |err| {
                result.* = err;
                return;
            };
            client.deinit();
        }
    };
    var result: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Chat.run, .{ codex.executable, &result });
    var waited: usize = 0;
    while (waited < 5_000) : (waited += 10) {
        if (codex.read("launches")) |launches| {
            std.testing.allocator.free(launches);
            break;
        } else |_| sleepMs(10);
    }
    const began = codex_launch.nowMs();
    shutdownOwnedServer();
    thread.join();
    try std.testing.expect(codex_launch.nowMs() - began < 1_500);
    try std.testing.expectEqual(@as(?anyerror, error.NotConnected), result);
    try std.testing.expect(shared_server_state.child == null);
    // That was not Codex's fault, and nothing else was tried.
    try std.testing.expectEqual(@as(u32, 0), shared_server_state.lock_retry.failures);
    std.testing.allocator.free(try codex.expectLaunches(1));

    refuseStarts(true);
    defer refuseStarts(false);
    try std.testing.expectError(error.NotConnected, Client.init(std.testing.allocator, .{ .executable = codex.executable }));
    std.testing.allocator.free(try codex.expectLaunches(1));
}

test "a Codex that accepts connections but never answers holds nobody up for long" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var silent = try address.listen(std.testing.io, .{});
    defer silent.deinit(std.testing.io);
    var client: Client = .{ .allocator = std.testing.allocator, .config = .{}, .loaded_threads = .init(std.testing.allocator) };
    defer client.deinit();
    const port = silent.socket.address.getPort();
    var url_buffer: [OWNED_URL_CAPACITY]u8 = undefined;
    const uri = try std.Uri.parse(try std.fmt.bufPrint(&url_buffer, "ws://127.0.0.1:{d}", .{port}));
    const began = codex_launch.nowMs();
    try std.testing.expect(try client.waitForWebSocket(uri, "127.0.0.1", port, .after(300)) == null);
    const took = codex_launch.nowMs() - began;
    try std.testing.expect(took >= 300 and took < 2_000);
}

test "a new Codex app-server is reached with its password at the port it names" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    defer shutdownOwnedServer();
    var codex = try FakeCodexCli.init("--ws-token-sha256 <HEX>");
    defer codex.deinit();
    var server: FakeAppServer = .{ .threaded = .init(std.testing.allocator, .{}), .token = &shared_server_state.socket_token };
    try server.start();
    defer server.stop();
    try codex.tellPort(server.listener.socket.address.getPort());
    const args = try codex.launch(.private);
    defer std.testing.allocator.free(args);
    var client = try Client.init(std.testing.allocator, .{ .executable = codex.executable });
    defer client.deinit();
    try std.testing.expect(client.socketIsLocked());
    try std.testing.expectEqual(@as(usize, 1), server.accepted.load(.acquire));
    std.testing.allocator.free(try codex.expectLaunches(1));
}

test "writeReviewTarget keeps commit title when sha is a prefix of commit" {
    const allocator = std.testing.allocator;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeReviewTarget(&stringify, "commit co Fix crash on startup");
    try std.testing.expectEqualStrings(
        "{\"type\":\"commit\",\"sha\":\"co\",\"title\":\"Fix crash on startup\"}",
        writer.written(),
    );
}
