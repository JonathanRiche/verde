//! Generic Agent Client Protocol (ACP) client machinery shared by ACP-backed
//! provider harnesses (Cursor, FX, ...). Transport framing, JSON-RPC request
//! builders, capability/session parsing, permission plumbing, and session
//! update mapping live here; binary discovery, argv construction, model
//! catalogs, and payload heuristics stay in the per-provider modules.
//!
//! Errors raised here are provider-neutral (`error.AcpFailed`,
//! `error.AcpSignedOut`, `error.AcpMessageTooLarge`,
//! `error.AcpAttachmentsUnsupported`). Providers map them to their existing
//! provider-specific error names at their public API boundary so user-facing
//! error messaging remains unchanged.

const std = @import("std");
const builtin = @import("builtin");
const headless_provider_types = @import("headless").provider_types;
const provider_diagnostics = @import("diagnostics.zig");
const platform_process = @import("../platform/process.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const platform_runtime = @import("platform_runtime");
const provider_types = @import("types.zig");
const image_type = @import("../chat/image_type.zig");
const cursor_extensions = @import("cursor_extensions.zig");
const tool_json = @import("tool_json.zig");
const acp_approval = @import("acp_approval.zig");

pub const MAX_LINE_BYTES = 16 * 1024 * 1024;
pub const MCP_TOOL_NAME_FIELD = "_verdeMcpTool";

/// Per-provider knobs threaded through the generic line handlers so shared
/// code can log, label, and title output without provider branches.
pub const Harness = struct {
    cursor_extensions_enabled: bool = false,
    /// Diagnostics category for content-safe JSON-RPC error logging.
    diagnostics_category: provider_diagnostics.ErrorCategory,
    /// Author label for assistant messages reconstructed from history replay.
    assistant_author: []const u8,
    /// Title used when a permission request omits its own.
    permission_default_title: []const u8,
    /// Some agents (fx) stream startup diagnostics as the first
    /// agent_message_chunk. Chunks starting with this prefix, arriving before
    /// any reply text, become a system event instead of assistant prose.
    diagnostic_chunk_prefix: ?[]const u8 = null,
    diagnostic_event_title: []const u8 = "Agent warning",
    /// Replaces a provider-specific error emitted as assistant prose with a
    /// user-facing explanation. Returning null preserves ordinary text.
    agent_error_message: ?*const fn ([]const u8) ?[]const u8 = null,
    /// When true, `agent_thought_chunk` text is streamed as `.output` on the
    /// `.think` tool row instead of emitting only a content-less liveness pulse.
    stream_thought_text: bool = false,
    /// Verified semantics of ACP `session/prompt` result `usage` for this
    /// harness. Stays `.none` until a captured fixture and unit test verify
    /// whether the agent reports per-turn or session-cumulative counts.
    /// `usage_update.used` is context occupancy and is NEVER fed to `on_usage`.
    usage_semantics: UsageSemantics = .none,
};

pub const UsageSemantics = enum {
    none,
    per_turn,
    session_cumulative,
};

const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *Mutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

/// Tracks the provider's currently active ACP child so interrupts and
/// shutdown can target it. Each provider module owns one instance.
pub const ActiveProcessState = struct {
    mutex: Mutex = .{},
    child: ?*platform_process.OwnedChild = null,
    stdin: ?std.Io.File = null,
    session_id: ?[]const u8 = null,

    pub fn lock(self: *ActiveProcessState) void {
        self.mutex.lock();
    }

    pub fn unlock(self: *ActiveProcessState) void {
        self.mutex.unlock();
    }

    pub fn register(
        self: *ActiveProcessState,
        child: *platform_process.OwnedChild,
        stdin: ?std.Io.File,
        session_id: []const u8,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child = child;
        self.stdin = stdin;
        self.session_id = session_id;
    }

    pub fn unregister(self: *ActiveProcessState, child: *platform_process.OwnedChild) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.child == child) {
            self.child = null;
            self.stdin = null;
            self.session_id = null;
        }
    }
};

/// A slash command an agent advertised at runtime (`available_commands_update`
/// after session setup, or grok's initialize `_meta.availableCommands`).
pub const LiveCommand = struct {
    name: []u8,
    description: []u8,
    hint: []u8,
};

const LiveCommandSlot = struct { commands: []LiveCommand = &.{} };
const LIVE_COMMAND_SLOTS = @typeInfo(provider_diagnostics.ErrorCategory).@"enum".field_names.len;
/// Latest advertised list per harness (keyed by diagnostics category), kept
/// for the daemon's lifetime so `provider.slash.list` can merge it with the
/// static catalog. Refilled by the next session setup after a restart.
var live_commands: [LIVE_COMMAND_SLOTS]LiveCommandSlot = @splat(.{});
var live_commands_mutex: Mutex = .{};
/// Picker summaries stay short; Cursor skill descriptions run to paragraphs.
const LIVE_COMMAND_SUMMARY_BYTES = 200;

/// Replaces the remembered list for `category` with the `availableCommands`
/// array (`[{name, description?, input?: {hint}}]`). Non-arrays are ignored.
pub fn rememberAvailableCommands(category: provider_diagnostics.ErrorCategory, commands: std.json.Value) void {
    if (commands != .array) return;
    const allocator = std.heap.page_allocator;
    const owned = liveCommandsAlloc(allocator, commands.array.items) catch return;
    live_commands_mutex.lock();
    defer live_commands_mutex.unlock();
    const slot = &live_commands[@backingInt(category)];
    freeLiveCommands(allocator, slot.commands);
    slot.commands = owned;
}

/// The usable commands in `entries`; the ones without memory are left out.
fn liveCommandsAlloc(allocator: std.mem.Allocator, entries: []const std.json.Value) ![]LiveCommand {
    var list: std.ArrayList(LiveCommand) = .empty;
    for (entries) |entry| {
        const raw_name = std.mem.trim(u8, getOptionalObjectString(entry, "name") orelse continue, " \t\r\n/");
        if (raw_name.len == 0 or raw_name.len > 64 or std.mem.indexOfAny(u8, raw_name, " \t\r\n") != null) continue;
        const raw_description = std.mem.trim(u8, getOptionalObjectString(entry, "description") orelse "", " \t\r\n");
        const raw_hint = if (getObjectField(entry, "input")) |input| std.mem.trim(u8, getOptionalObjectString(input, "hint") orelse "", " \t\r\n") else "";
        const name = allocator.dupe(u8, raw_name) catch continue;
        const description = allocator.dupe(u8, truncateUtf8(raw_description, LIVE_COMMAND_SUMMARY_BYTES)) catch {
            allocator.free(name);
            continue;
        };
        const hint = allocator.dupe(u8, truncateUtf8(raw_hint, 120)) catch {
            allocator.free(name);
            allocator.free(description);
            continue;
        };
        list.append(allocator, .{ .name = name, .description = description, .hint = hint }) catch {
            allocator.free(name);
            allocator.free(description);
            allocator.free(hint);
            continue;
        };
    }
    return list.toOwnedSlice(allocator) catch |err| {
        for (list.items) |command| {
            allocator.free(command.name);
            allocator.free(command.description);
            allocator.free(command.hint);
        }
        list.deinit(allocator);
        return err;
    };
}

/// grok lists its commands in the initialize response (`result._meta.availableCommands`).
pub fn rememberAvailableCommandsFromInitialize(category: provider_diagnostics.ErrorCategory, value: std.json.Value) void {
    const result = getObjectField(value, "result") orelse return;
    const meta = getObjectField(result, "_meta") orelse return;
    rememberAvailableCommands(category, getObjectField(meta, "availableCommands") orelse return);
}

fn freeLiveCommands(allocator: std.mem.Allocator, commands: []LiveCommand) void {
    for (commands) |command| {
        allocator.free(command.name);
        allocator.free(command.description);
        allocator.free(command.hint);
    }
    if (commands.len > 0) allocator.free(commands);
}

fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// The static catalog followed by live commands it does not already list,
/// every string owned by `allocator` (free with freeSlashCommandList).
pub fn slashCommandsWithLiveAlloc(
    allocator: std.mem.Allocator,
    category: ?provider_diagnostics.ErrorCategory,
    static: []const provider_types.ProviderSlashCommand,
) ![]provider_types.ProviderSlashCommand {
    var out: std.ArrayList(provider_types.ProviderSlashCommand) = .empty;
    errdefer {
        freeSlashCommandStrings(allocator, out.items);
        out.deinit(allocator);
    }
    for (static) |command| {
        var copy = command;
        copy.name = try allocator.dupe(u8, command.name);
        errdefer allocator.free(copy.name);
        copy.summary = try allocator.dupe(u8, command.summary);
        errdefer allocator.free(copy.summary);
        copy.usage = try allocator.dupe(u8, command.usage);
        errdefer allocator.free(copy.usage);
        try out.append(allocator, copy);
    }
    const slot_index = @backingInt(category orelse return out.toOwnedSlice(allocator));
    live_commands_mutex.lock();
    defer live_commands_mutex.unlock();
    for (live_commands[slot_index].commands) |live| {
        var known = false;
        for (static) |command| {
            if (command.name.len == live.name.len + 1 and command.name[0] == '/' and std.mem.eql(u8, command.name[1..], live.name)) known = true;
        }
        if (known) continue;
        const name = try std.fmt.allocPrint(allocator, "/{s}", .{live.name});
        errdefer allocator.free(name);
        const summary = try allocator.dupe(u8, if (live.description.len > 0) live.description else "Agent slash command.");
        errdefer allocator.free(summary);
        const usage = if (live.hint.len > 0)
            try std.fmt.allocPrint(allocator, "/{s} {s}", .{ live.name, live.hint })
        else
            try std.fmt.allocPrint(allocator, "/{s}", .{live.name});
        errdefer allocator.free(usage);
        try out.append(allocator, .{
            .id = .custom,
            .name = name,
            .summary = summary,
            .usage = usage,
            .requires_thread = false,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn freeSlashCommandStrings(allocator: std.mem.Allocator, commands: []const provider_types.ProviderSlashCommand) void {
    for (commands) |command| {
        allocator.free(command.name);
        allocator.free(command.summary);
        allocator.free(command.usage);
    }
}

pub fn freeSlashCommandList(allocator: std.mem.Allocator, commands: []const provider_types.ProviderSlashCommand) void {
    freeSlashCommandStrings(allocator, commands);
    allocator.free(commands);
}

/// `/name` of a slash prompt (`/review --pr 7` -> `/review`); null for
/// ordinary text or a bare `/`.
pub fn slashCommandRoot(raw_text: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw_text, " \t\r\n");
    if (!std.mem.startsWith(u8, text, "/")) return null;
    const root_end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
    if (root_end <= 1) return null;
    return text[0..root_end];
}

/// What an agent wanted to do in a slash command and needed approval for.
const SlashRefusals = struct {
    agent: []const u8,
    names: std.ArrayList(u8) = .empty,
    count: usize = 0,

    const SHOWN = 5;
    const NAME_LIMIT = 200;

    /// A command has nobody to ask.
    fn refuse(context: ?*anyopaque, asked: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
        const self: *SlashRefusals = @ptrCast(@alignCast(context.?));
        self.add(asked.details orelse .{ .agent = self.agent, .kind = .tool, .name = asked.title }) catch {};
        return .deny;
    }

    fn add(self: *SlashRefusals, asked: provider_types.ApprovalDetails) !void {
        const what: struct { verb: []const u8 = "", text: []const u8 = "", unnamed: []const u8 } = switch (asked.kind) {
            .command => .{ .text = asked.command orelse "", .unnamed = "run a command" },
            .file_change => .{ .verb = "change ", .text = if (asked.files.len > 0) asked.files[0].path else "", .unnamed = "change files" },
            .tool => .{ .text = asked.name, .unnamed = "use a tool" },
            .permissions => .{ .unnamed = "get more access" },
            .question => .{ .verb = "ask ", .text = asked.says orelse "", .unnamed = "ask a question" },
        };
        const line = std.mem.trim(u8, what.text, " \t\r\n");
        const end = std.mem.indexOfAny(u8, line, "\r\n") orelse line.len;
        const shown = truncateUtf8(line[0..end], NAME_LIMIT);
        // A question comes once for each choice.
        if (asked.kind == .question and shown.len > 0 and std.mem.indexOf(u8, self.names.items, shown) != null) return;
        self.count += 1;
        if (self.count > SHOWN) return;
        const allocator = std.heap.smp_allocator;
        if (self.names.items.len != 0) try self.names.appendSlice(allocator, ", ");
        if (shown.len == 0) {
            try self.names.appendSlice(allocator, what.unnamed);
        } else {
            try self.names.appendSlice(allocator, what.verb);
            const start = self.names.items.len + 1;
            try self.names.print(allocator, "`{s}{s}`", .{ shown, if (asked.kind != .question and shown.len < line.len) "…" else "" });
            std.mem.replaceScalar(u8, self.names.items[start..][0..shown.len], '`', '\'');
        }
        if (asked.from == .other_session) try self.names.appendSlice(allocator, " (from another session)");
    }

    fn deinit(self: *SlashRefusals) void {
        self.names.deinit(std.heap.smp_allocator);
    }
};

/// Runs an agent's own slash command as a prompt, with the access of its chat.
/// What needs approval is refused, and the result says so. `client` is the
/// provider's, `agent` its name.
pub fn runSlashPrompt(
    client: anytype,
    allocator: std.mem.Allocator,
    request: provider_types.RunSlashCommandRequest,
    agent: []const u8,
    prompt: []const u8,
    fallback: []const u8,
) !provider_types.RunSlashCommandResult {
    const command_name = slashCommandRoot(request.raw_text) orelse return error.UnsupportedOperation;
    var refusals: SlashRefusals = .{ .agent = agent };
    defer refusals.deinit();
    const reply: ?provider_types.SendPromptResult = client.sendPrompt(allocator, .{
        .thread_id = request.thread_id,
        .prompt = prompt,
        .cwd = request.cwd,
        .approval_policy = if (request.supervised) .on_request else .never,
        .sandbox_mode = if (request.supervised) .workspace_write else .danger_full_access,
        .stream_context = &refusals,
        .on_approval_request = SlashRefusals.refuse,
    }) catch |err| blk: {
        // Some agents end their turn after a refusal, which is what helps.
        if (refusals.count == 0) return err;
        break :blk null;
    };
    errdefer if (reply) |value| allocator.free(value.thread_id);
    defer if (reply) |value| allocator.free(value.reply_text);

    const text = std.mem.trim(u8, if (reply) |value| value.reply_text else "", " \t\r\n");
    const more = refusals.count -| SlashRefusals.SHOWN;
    const transcript_body = if (refusals.count == 0)
        try allocator.dupe(u8, if (text.len == 0) fallback else text)
    else if (more == 0)
        try std.fmt.allocPrint(allocator, "{s} couldn't do this: {s}." ++ SLASH_REFUSED ++ "{s}{s}", .{ agent, refusals.names.items, if (text.len == 0) "" else "\n\n", text })
    else
        try std.fmt.allocPrint(allocator, "{s} couldn't do this: {s} and {d} more." ++ SLASH_REFUSED ++ "{s}{s}", .{ agent, refusals.names.items, more, if (text.len == 0) "" else "\n\n", text });
    errdefer allocator.free(transcript_body);
    const transcript_title = try allocator.dupe(u8, command_name);
    errdefer allocator.free(transcript_title);
    const notice = try std.fmt.allocPrint(allocator, "{s} {s} {s}.", .{ agent, if (refusals.count == 0) "ran" else "couldn't do everything in", command_name });
    errdefer allocator.free(notice);

    return .{
        .handled = true,
        .thread_id = if (reply) |value| value.thread_id else if (request.thread_id) |id| try allocator.dupe(u8, id) else null,
        .notice = notice,
        .transcript_title = transcript_title,
        .transcript_body = transcript_body,
    };
}

const SLASH_REFUSED = " It needs your approval, and a slash command can't ask you. Ask for it in a normal message in this chat.";

/// A spawned ACP server child plus the resources needed to speak
/// newline-delimited JSON-RPC with it. Providers construct this from their
/// own argv/env logic; the transport methods are shared.
pub const Process = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    process: platform_process.OwnedChild,
    env_map: std.process.Environ.Map,
    executable: []u8,
    /// When set, deinit unregisters this child from the provider's active
    /// process tracking.
    active_state: ?*ActiveProcessState = null,
    finished: bool = false,

    pub fn writeLine(self: *Process, line: []u8) !void {
        defer self.allocator.free(line);
        const stdin = self.process.child.stdin orelse return error.ConnectionClosed;
        try writeJsonLineToFile(self.allocator, stdin, line);
    }

    pub fn closeStdin(self: *Process) !void {
        if (self.process.child.stdin) |stdin| {
            stdin.close(self.threaded.io());
            self.process.child.stdin = null;
        }
    }

    pub fn stop(self: *Process) void {
        if (self.finished or self.process.child.id == null) return;
        self.process.kill(self.threaded.io());
        self.finished = true;
        self.process.child.stdin = null;
        self.process.child.stdout = null;
    }

    pub fn deinit(self: *Process) void {
        if (self.active_state) |state| state.unregister(&self.process);
        if (!self.finished and self.process.child.id != null) {
            self.process.kill(self.threaded.io());
        }
        if (self.process.child.stdin) |stdin| stdin.close(self.threaded.io());
        self.env_map.deinit();
        self.allocator.free(self.executable);
        self.threaded.deinit();
    }
};

/// Kills a short-lived ACP child (auth probes) once `deadline_ms` passes, so a
/// wedged handshake ends in EOF instead of blocking its reader forever.
/// Declare `defer deadline.finish()` after the process's own deinit defer so
/// the watchdog stops before the child is reaped.
pub const ProcessDeadline = struct {
    child: *platform_process.OwnedChild,
    deadline_ms: u64,
    finished: std.atomic.Value(bool) = .init(false),
    expired: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const POLL_MS: u64 = 20;

    pub fn start(self: *ProcessDeadline) !void {
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    pub fn finish(self: *ProcessDeadline) void {
        self.finished.store(true, .release);
        if (self.thread) |thread| {
            self.thread = null;
            thread.join();
        }
    }

    fn watch(self: *ProcessDeadline) void {
        var waited_ms: u64 = 0;
        while (!self.finished.load(.acquire)) {
            if (waited_ms >= self.deadline_ms) {
                self.expired.store(true, .release);
                // Probes keep no state worth a graceful exit; KILL guarantees EOF.
                self.child.forceTerminateTree();
                return;
            }
            platform_runtime.sleepMillis(POLL_MS);
            waited_ms += POLL_MS;
        }
    }
};

/// The error for a turn whose agent closed its output before it answered the
/// prompt: it crashed or was killed, so the text so far is not a whole reply.
pub fn agentExitError(state: *const SendPromptState) error{ AcpFailed, AcpAgentExited } {
    return if (state.session_id == null) error.AcpFailed else error.AcpAgentExited;
}

/// Reads one newline-delimited JSON-RPC message, returning null at EOF.
pub fn takeLineAlloc(allocator: std.mem.Allocator, reader: anytype) !?[]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();

    _ = reader.interface.streamDelimiterLimit(&writer.writer, '\n', .limited(MAX_LINE_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => return error.AcpMessageTooLarge,
        else => return err,
    };
    const has_bytes = writer.written().len > 0;
    _ = reader.interface.discardDelimiterInclusive('\n') catch |err| switch (err) {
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

pub const Capabilities = struct {
    image: bool = false,
    /// `promptCapabilities.embeddedContext`: agent accepts `resource` blocks in `session/prompt`.
    embedded_context: bool = false,
    load_session: bool = false,
    list_sessions: bool = false,
    /// `sessionCapabilities.resume`: restore a session without replaying its
    /// history, which `session/load` streams back on every turn.
    resume_session: bool = false,
    /// `sessionCapabilities.close`: agent accepts `session/close` to release
    /// in-memory session resources without deleting persisted history.
    close_session: bool = false,
    /// `sessionCapabilities.fork`: agent accepts `session/fork` to branch an
    /// existing session into a new active session without replaying history.
    fork_session: bool = false,
    /// `sessionCapabilities.additionalDirectories`: agent accepts
    /// `additionalDirectories` in `session/new`, `session/load`, and `session/resume`.
    additional_directories: bool = false,
    /// `sessionCapabilities.systemPrompt`: agent accepts standard ACP
    /// `systemPrompt` + `systemPromptMode: "append"` on `session/new`.
    session_system_prompt: bool = false,
    /// `agentCapabilities.auth.logout`: agent accepts `auth/logout`.
    logout: bool = false,
    /// `agentCapabilities._meta.antigravity.systemPrompt.append`: agent accepts
    /// `_meta.antigravity.systemPrompt.append` on session setup requests.
    system_prompt_append: bool = false,
    /// `mcpCapabilities.http`: clients may only pass HTTP MCP servers to
    /// agents that advertise it.
    mcp_http: bool = false,
};

pub const ListThreadsState = struct {
    saw_initialize: bool = false,
    threads: std.ArrayList(provider_types.ChatThreadSummary) = .empty,

    pub fn deinit(self: *ListThreadsState, allocator: std.mem.Allocator) void {
        for (self.threads.items) |thread| {
            allocator.free(thread.id);
            allocator.free(thread.title);
        }
        self.threads.deinit(allocator);
    }
};

pub const ReadThreadState = struct {
    saw_initialize: bool = false,
    messages: std.ArrayList(provider_types.ChatMessage) = .empty,
    title: ?[]u8 = null,

    pub fn deinit(self: *ReadThreadState, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| {
            allocator.free(message.author);
            allocator.free(message.body);
        }
        self.messages.deinit(allocator);
        if (self.title) |title| allocator.free(title);
    }
};

pub const SendPromptState = struct {
    cursor: cursor_extensions.State = .{},
    capabilities: Capabilities = .{},
    session_id: ?[]u8 = null,
    prompt_submitted: bool = false,
    reply: std.ArrayList(u8) = .empty,
    agent_error_emitted: bool = false,
    /// True while `agent_thought_chunk` updates are streaming and no visible
    /// reply text or tool call has followed them yet.
    thinking: bool = false,
    /// Count of thought segments seen this turn; keys the transient row ids.
    thought_segments: u32 = 0,
    thought_text: std.ArrayList(u8) = .empty,
    /// Hash of the last plan published this turn. Agents resend the whole
    /// plan on every change, so identical resends are not repeated as cards.
    last_plan_hash: ?u64 = null,
    /// True while a live `_meta.fx.modelResponseRecovery` retry row is open.
    recovery_active: bool = false,
    /// Call ids marked `_meta.fx.toolCall.internal: true` so their follow-up
    /// `tool_call_update` frames stay hidden alongside the initial call.
    internal_tool_call_ids: std.ArrayList([]u8) = .empty,
    /// Edits announced before they happened, by owned call id. They show as changed files once the
    /// call completes, for the person may still refuse it; null marks a call that did complete.
    announced_diffs: std.StringHashMapUnmanaged(?AnnouncedDiff) = .empty,

    const AnnouncedDiff = struct { path: []u8, patch: []u8, additions: i64, deletions: i64 };

    fn setAnnouncedDiff(self: *SendPromptState, allocator: std.mem.Allocator, call_id: []const u8, diff: ?AnnouncedDiff) void {
        self.dropAnnouncedDiff(allocator, call_id);
        const owned = allocator.dupe(u8, call_id) catch return freeAnnouncedDiff(allocator, diff);
        self.announced_diffs.put(allocator, owned, diff) catch {
            allocator.free(owned);
            freeAnnouncedDiff(allocator, diff);
        };
    }

    fn dropAnnouncedDiff(self: *SendPromptState, allocator: std.mem.Allocator, call_id: []const u8) void {
        const entry = self.announced_diffs.fetchRemove(call_id) orelse return;
        allocator.free(entry.key);
        freeAnnouncedDiff(allocator, entry.value);
    }

    fn freeAnnouncedDiff(allocator: std.mem.Allocator, diff: ?AnnouncedDiff) void {
        const value = diff orelse return;
        allocator.free(value.path);
        allocator.free(value.patch);
    }

    pub fn deinit(self: *SendPromptState, allocator: std.mem.Allocator) void {
        if (self.session_id) |session_id| allocator.free(session_id);
        self.reply.deinit(allocator);
        self.thought_text.deinit(allocator);
        for (self.internal_tool_call_ids.items) |call_id| allocator.free(call_id);
        self.internal_tool_call_ids.deinit(allocator);
        var announced = self.announced_diffs.iterator();
        while (announced.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            freeAnnouncedDiff(allocator, entry.value_ptr.*);
        }
        self.announced_diffs.deinit(allocator);
        self.cursor.deinit(allocator);
    }
};

pub const SendLineAction = enum {
    continue_reading,
    /// The initialize response arrived and `state.capabilities` is set; the
    /// caller now sends session/new, session/load, or session/resume.
    initialized,
    session_ready,
    prompt_done,
};

/// Handles one line of a listThreads exchange; returns true when done.
/// Expects request id 1 = initialize and id 2 = session/list.
pub fn handleListThreadsLine(
    allocator: std.mem.Allocator,
    harness: Harness,
    line: []const u8,
    state: *ListThreadsState,
) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    try failIfJsonRpcError(harness, parsed.value);
    if (responseId(parsed.value)) |id| {
        if (id == 1) {
            const capabilities = parseCapabilities(parsed.value);
            if (!capabilities.list_sessions) return error.UnsupportedOperation;
            state.saw_initialize = true;
            return false;
        }
        if (id == 2) {
            try parseSessionListResponse(allocator, parsed.value, &state.threads);
            return true;
        }
    }
    return false;
}

/// Handles one line of a readThread exchange; returns true when done.
/// Expects request id 1 = initialize and id 2 = session/load.
pub fn handleReadThreadLine(
    allocator: std.mem.Allocator,
    harness: Harness,
    line: []const u8,
    thread_id: []const u8,
    state: *ReadThreadState,
) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    try failIfJsonRpcError(harness, parsed.value);
    if (responseId(parsed.value)) |id| {
        if (id == 1) {
            const capabilities = parseCapabilities(parsed.value);
            if (!capabilities.load_session) return error.UnsupportedOperation;
            state.saw_initialize = true;
            return false;
        }
        if (id == 2) {
            if (state.title == null) state.title = try allocator.dupe(u8, thread_id);
            return true;
        }
    }
    if (isMethod(parsed.value, "session/update")) {
        try handleReadSessionUpdate(allocator, harness, parsed.value, state);
    }
    return false;
}

/// Handles one line of a sendPrompt exchange. Expects request id 1 =
/// initialize, id 2 = session/new, session/load, or session/resume, id 3 =
/// session/prompt.
pub fn handleSendPromptLine(
    allocator: std.mem.Allocator,
    harness: Harness,
    line: []const u8,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
    stdin: ?std.Io.File,
) !SendLineAction {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    failIfJsonRpcError(harness, parsed.value) catch |err| {
        finishThinking(request, state);
        finishRecovery(request, state);
        reportJsonRpcFailure(request, parsed.value);
        return err;
    };

    // ACP server requests have their own JSON-RPC id sequence. Handle them
    // before matching response ids so a permission request cannot collide
    // with one of Verde's initialize/session/prompt request ids.
    if (isMethod(parsed.value, "session/request_permission")) {
        try handlePermissionRequest(allocator, harness, parsed.value, request, state.session_id, stdin);
        return .continue_reading;
    }
    if (isMethod(parsed.value, "elicitation/create") and serverRequestId(parsed.value) != null) {
        finishThinking(request, state);
        try handleElicitationRequest(allocator, harness, parsed.value, request, state.session_id, stdin);
        return .continue_reading;
    }

    if (harness.cursor_extensions_enabled) {
        const method = getOptionalObjectString(parsed.value, "method") orelse "";
        if (std.mem.startsWith(u8, method, "cursor/")) {
            finishThinking(request, state);
            _ = try cursor_extensions.handle(allocator, parsed.value, request, &state.cursor, stdin);
            return .continue_reading;
        }
    }

    // Any other agent-to-client request (fs/terminal/elicitation, vendor
    // extensions) is unsupported; answer it so the agent does not wait on a
    // reply that never comes.
    if (serverRequestId(parsed.value)) |server_id| {
        if (stdin) |file| {
            const response = try makeMethodNotFoundResponseAlloc(allocator, server_id);
            defer allocator.free(response);
            try writeJsonLineToFile(allocator, file, response);
        }
        return .continue_reading;
    }

    if (responseId(parsed.value)) |id| {
        if (id == 1) {
            state.capabilities = parseCapabilities(parsed.value);
            return .initialized;
        }
        if (id == 2) {
            if (state.prompt_submitted) return .continue_reading;
            if (state.session_id == null) {
                const session_id = parseSessionId(parsed.value) orelse request.thread_id orelse return error.AcpFailed;
                state.session_id = try allocator.dupe(u8, session_id);
            }
            return .session_ready;
        }
        if (id == 3) {
            finishThinking(request, state);
            finishRecovery(request, state);
            // ACP reports agent-side turn failures (unknown model for the
            // active provider, gateway HTTP errors, content filter blocks) as
            // a successful response with stopReason "refusal" (ACP v1) or
            // "refused" (older agents); fail the turn instead of committing
            // any diagnostic text as an ordinary reply.
            if (getObjectField(parsed.value, "result")) |result| {
                emitInputTokensFromPromptResult(result, request);
                if (getOptionalObjectString(result, "stopReason")) |stop_reason| {
                    if (std.mem.eql(u8, stop_reason, "refused") or std.mem.eql(u8, stop_reason, "refusal")) {
                        provider_diagnostics.logError(
                            harness.diagnostics_category,
                            null,
                            "prompt refused by agent; streamed reply text carries the reason",
                        );
                        return error.AcpRefused;
                    }
                    if (std.mem.eql(u8, stop_reason, "max_tokens") or std.mem.eql(u8, stop_reason, "max_output_tokens")) {
                        if (request.on_stream_event) |on_stream_event| {
                            on_stream_event(request.stream_context, .{ .message = .{
                                .title = "Stopped",
                                .body = "Reached the model output token limit.",
                            } });
                        }
                    } else if (std.mem.eql(u8, stop_reason, "max_turn_requests") or std.mem.eql(u8, stop_reason, "max_model_turns")) {
                        if (request.on_stream_event) |on_stream_event| {
                            on_stream_event(request.stream_context, .{ .message = .{
                                .title = "Stopped",
                                .body = "Reached the turn step limit.",
                            } });
                        }
                    }
                }
            }
            return .prompt_done;
        }
    }

    if (isMethod(parsed.value, "session/update")) {
        // Command lists arrive right after session setup, before the prompt,
        // so they are kept regardless of replay state.
        if (sessionUpdateObject(parsed.value)) |update| {
            if (getOptionalObjectString(update, "sessionUpdate")) |kind| {
                if (std.mem.eql(u8, kind, "available_commands_update")) {
                    rememberAvailableCommands(harness.diagnostics_category, getObjectField(update, "availableCommands") orelse .null);
                    return .continue_reading;
                }
            }
        }
        // ACP servers replay session history while loading an existing
        // session. Only updates emitted after this turn's prompt was
        // submitted are live.
        if (!state.prompt_submitted) return .continue_reading;
        try handleLiveSessionUpdate(allocator, harness, parsed.value, request, state);
        return .continue_reading;
    }
    return .continue_reading;
}

pub fn makeInitializeRequestAlloc(allocator: std.mem.Allocator, id: i64) ![]u8 {
    return makeInitializeRequestWithMetaAlloc(allocator, id, null);
}

pub fn makeInitializeRequestWithMetaAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    client_caps_meta: ?SessionMetaWriter,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, "initialize");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("protocolVersion");
    try stringify.write(1);
    try stringify.objectField("clientCapabilities");
    try stringify.beginObject();
    try stringify.objectField("fs");
    try stringify.beginObject();
    try stringify.objectField("readTextFile");
    try stringify.write(false);
    try stringify.objectField("writeTextFile");
    try stringify.write(false);
    try stringify.endObject();
    try stringify.objectField("terminal");
    try stringify.write(false);
    try stringify.objectField("session");
    try stringify.beginObject();
    try stringify.objectField("notices");
    try stringify.beginObject();
    try stringify.endObject();
    try stringify.endObject();
    try stringify.objectField("elicitation");
    try stringify.beginObject();
    try stringify.objectField("form");
    try stringify.beginObject();
    try stringify.endObject();
    try stringify.objectField("url");
    try stringify.beginObject();
    try stringify.endObject();
    try stringify.endObject();
    if (client_caps_meta) |write_meta| {
        try stringify.objectField("_meta");
        try write_meta(&stringify);
    }
    try stringify.endObject();
    try stringify.objectField("clientInfo");
    try stringify.beginObject();
    try stringify.objectField("name");
    try stringify.write("verde");
    try stringify.objectField("version");
    try stringify.write("0.1.0");
    try stringify.endObject();
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

pub fn makeSessionListRequestAlloc(allocator: std.mem.Allocator, id: i64, cwd_owned: []u8) ![]u8 {
    defer allocator.free(cwd_owned);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, "session/list");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("cwd");
    try stringify.write(cwd_owned);
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

pub const McpHttpServer = struct {
    url: []const u8,
    authorization: []const u8,
    client_name: []const u8,
    /// The running turn's proof of which chat calls (daemon/chat_keys.zig).
    /// Set it only when the session is about to run that turn.
    chat_key: ?[]const u8 = null,
};

const McpServer = union(enum) {
    stdio: []const u8,
    http: McpHttpServer,
};

pub fn makeSessionNewRequestAlloc(allocator: std.mem.Allocator, id: i64, cwd: []const u8, mcp_executable: ?[]const u8) ![]u8 {
    const server: ?McpServer = if (mcp_executable) |executable| .{ .stdio = executable } else null;
    return makeSessionSetupRequestAlloc(allocator, id, "session/new", null, cwd, &.{}, null, server, null, null, null);
}

pub fn makeSessionLoadRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8, cwd: []const u8, mcp_executable: ?[]const u8) ![]u8 {
    const server: ?McpServer = if (mcp_executable) |executable| .{ .stdio = executable } else null;
    return makeSessionSetupRequestAlloc(allocator, id, "session/load", session_id, cwd, &.{}, null, server, null, null, null);
}

pub fn makeSessionNewRequestWithHttpMcpAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    cwd: []const u8,
    server: ?McpHttpServer,
) ![]u8 {
    return makeSessionSetupRequestAlloc(allocator, id, "session/new", null, cwd, &.{}, null, if (server) |value| .{ .http = value } else null, null, null, null);
}

pub fn makeSessionLoadRequestWithHttpMcpAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    cwd: []const u8,
    server: ?McpHttpServer,
) ![]u8 {
    return makeSessionSetupRequestAlloc(allocator, id, "session/load", session_id, cwd, &.{}, null, if (server) |value| .{ .http = value } else null, null, null, null);
}

/// Writes the value of a session request's `_meta` field (an object).
pub const SessionMetaWriter = *const fn (*std.json.Stringify) std.json.Stringify.Error!void;
/// Writes the value of a session request's `_meta` field with caller context.
pub const SessionMetaContextWriter = *const fn (?*const anyopaque, *std.json.Stringify) std.json.Stringify.Error!void;

pub const SessionSetup = struct {
    cwd: []const u8,
    /// Extra workspace roots; dropped unless `sessionCapabilities.additionalDirectories` is advertised.
    additional_directories: []const []const u8 = &.{},
    /// Standard ACP append-mode system prompt on `session/new`; dropped unless
    /// `sessionCapabilities.systemPrompt` is advertised.
    system_prompt: ?[]const u8 = null,
    /// Continue this session; null starts a new one.
    session_id: ?[]const u8 = null,
    /// Dropped unless the agent advertised `mcpCapabilities.http`.
    mcp_http: ?McpHttpServer = null,
    meta: ?SessionMetaWriter = null,
    meta_context: ?*const anyopaque = null,
    meta_with_context: ?SessionMetaContextWriter = null,
};

/// Builds the session request for a prompt turn once the initialize response
/// is known: session/new without a session id, otherwise session/resume when
/// advertised (no history replay) and session/load as the fallback.
pub fn makeTurnSessionRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    capabilities: Capabilities,
    setup: SessionSetup,
) ![]u8 {
    const server: ?McpServer = if (capabilities.mcp_http) (if (setup.mcp_http) |value| McpServer{ .http = value } else null) else null;
    if (server == null or server.?.http.chat_key == null) @import("mcp.zig").noteKeyWithheld();
    const extra_dirs = if (capabilities.additional_directories) setup.additional_directories else &.{};
    const method = if (setup.session_id == null)
        "session/new"
    else if (capabilities.resume_session)
        "session/resume"
    else
        "session/load";
    const system_prompt = if (setup.session_id == null and capabilities.session_system_prompt)
        setup.system_prompt
    else
        null;
    return makeSessionSetupRequestAlloc(allocator, id, method, setup.session_id, setup.cwd, extra_dirs, system_prompt, server, setup.meta, setup.meta_context, setup.meta_with_context);
}

pub fn makePromptRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    request: provider_types.SendPromptRequest,
    image_supported: bool,
) ![]u8 {
    return makePromptRequestWithCapabilitiesAlloc(allocator, id, session_id, request, .{ .image = image_supported });
}

pub fn makePromptRequestWithCapabilitiesAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    request: provider_types.SendPromptRequest,
    capabilities: Capabilities,
) ![]u8 {
    const images = try collectImageAttachments(allocator, request);
    defer allocator.free(images);
    if (images.len > 0 and !capabilities.image) return error.AcpAttachmentsUnsupported;

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, "session/prompt");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("sessionId");
    try stringify.write(session_id);
    try stringify.objectField("prompt");
    try stringify.beginArray();
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("text");
    try stringify.objectField("text");
    try stringify.write(request.prompt);
    try stringify.endObject();
    for (images) |image| {
        try writeImageContentBlock(allocator, &stringify, image);
    }
    if (capabilities.embedded_context) {
        for (request.resources) |resource| {
            try stringify.beginObject();
            try stringify.objectField("type");
            try stringify.write("resource");
            try stringify.objectField("resource");
            try stringify.beginObject();
            try stringify.objectField("uri");
            try stringify.write(resource.uri);
            if (resource.mime_type) |mime| {
                try stringify.objectField("mimeType");
                try stringify.write(mime);
            }
            try stringify.objectField("text");
            try stringify.write(resource.text);
            try stringify.endObject();
            try stringify.endObject();
        }
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

pub fn makeCancelNotificationAlloc(allocator: std.mem.Allocator, session_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("method");
    try stringify.write("session/cancel");
    try stringify.objectField("params");
    try stringify.beginObject();
    try stringify.objectField("sessionId");
    try stringify.write(session_id);
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

pub fn makePermissionResponseAlloc(allocator: std.mem.Allocator, id: std.json.Value, option_id: ?[]const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("result");
    try stringify.beginObject();
    try stringify.objectField("outcome");
    try stringify.beginObject();
    try stringify.objectField("outcome");
    try stringify.write(if (option_id != null) "selected" else "cancelled");
    if (option_id) |selected| {
        try stringify.objectField("optionId");
        try stringify.write(selected);
    }
    try stringify.endObject();
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

/// Standard ACP `session/set_model`; agents accept only ids from their own
/// catalog (`models.availableModels` in the session response).
pub fn makeSetModelRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8, model_id: []const u8) ![]u8 {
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
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

/// Standard ACP `session/set_config_option` for one select option
/// (`model`, `effort`, `fast`, ...) advertised in the session's `configOptions`.
pub fn makeSetConfigOptionRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    config_id: []const u8,
    value: []const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/set_config_option",
        .params = .{ .sessionId = session_id, .configId = config_id, .value = value },
    });
    return writer.toOwnedSlice();
}

/// Standard ACP `session/close` to release an open session cleanly.
pub fn makeSessionCloseRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/close",
        .params = .{ .sessionId = session_id },
    });
    return writer.toOwnedSlice();
}

/// Standard ACP `session/fork` to branch an existing conversation into a new
/// active session without replaying inherited history.
pub fn makeSessionForkRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    session_id: []const u8,
    cwd: []const u8,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "session/fork",
        .params = .{ .sessionId = session_id, .cwd = cwd },
    });
    return writer.toOwnedSlice();
}

/// Standard ACP `authenticate` with one of the agent's advertised `authMethods`.
pub fn makeAuthenticateRequestAlloc(allocator: std.mem.Allocator, id: i64, method_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "authenticate",
        .params = .{ .methodId = method_id },
    });
    return writer.toOwnedSlice();
}

/// Standard ACP `auth/logout` when the agent advertises `agentCapabilities.auth.logout`.
pub fn makeLogoutRequestAlloc(allocator: std.mem.Allocator, id: i64) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.write(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = "auth/logout",
        .params = .{},
    });
    return writer.toOwnedSlice();
}

/// JSON-RPC -32601 reply for an agent request Verde does not implement.
pub fn makeMethodNotFoundResponseAlloc(allocator: std.mem.Allocator, id: std.json.Value) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("error");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.write(-32601);
    try stringify.objectField("message");
    try stringify.write("Method not supported by Verde");
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

pub fn writeJsonLineToFile(allocator: std.mem.Allocator, file: std.Io.File, line: []const u8) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var write_buffer: [16 * 1024]u8 = undefined;
    var writer = file.writerStreaming(threaded.io(), &write_buffer);
    try writer.interface.writeAll(line);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

/// Server request IDs are independent of our numeric response sequence.
pub fn serverRequestId(value: std.json.Value) ?std.json.Value {
    if (getOptionalObjectString(value, "method") == null) return null;
    const id = getObjectField(value, "id") orelse return null;
    return switch (id) {
        .integer, .string => id,
        else => null,
    };
}

pub fn responseId(value: std.json.Value) ?i64 {
    // ACP server requests use their own id sequence, which can collide with
    // Verde's request ids. Only JSON-RPC responses are eligible here.
    if (getObjectField(value, "method") != null) return null;
    return getOptionalObjectInteger(value, "id");
}

pub fn isMethod(value: std.json.Value, method: []const u8) bool {
    const actual = getOptionalObjectString(value, "method") orelse return false;
    return std.mem.eql(u8, actual, method);
}

pub fn failIfJsonRpcError(harness: Harness, value: std.json.Value) !void {
    const error_value = getObjectField(value, "error") orelse return;
    const message = getOptionalObjectString(error_value, "message") orelse "";
    if (isAuthError(message)) return error.AcpSignedOut;
    provider_diagnostics.logError(
        harness.diagnostics_category,
        getOptionalObjectInteger(error_value, "code"),
        message,
    );
    return error.AcpFailed;
}

pub fn parseCapabilities(value: std.json.Value) Capabilities {
    const result = getObjectField(value, "result") orelse return .{};
    const agent = getObjectField(result, "agentCapabilities") orelse return .{};
    const prompt = getObjectField(agent, "promptCapabilities");
    const sessions = getObjectField(agent, "sessionCapabilities");
    const mcp = getObjectField(agent, "mcpCapabilities");
    const auth = getObjectField(agent, "auth");
    const meta_agy = if (getObjectField(agent, "_meta")) |m| getObjectField(m, "antigravity") else null;
    const sys_prompt = if (meta_agy) |a| getObjectField(a, "systemPrompt") else null;
    return .{
        .image = if (prompt) |p| getOptionalObjectBool(p, "image") orelse false else false,
        .embedded_context = if (prompt) |p| getOptionalObjectBool(p, "embeddedContext") orelse false else false,
        .load_session = getOptionalObjectBool(agent, "loadSession") orelse false,
        .list_sessions = if (sessions) |s| sessionCapabilityPresent(s, "list") else false,
        .resume_session = if (sessions) |s| sessionCapabilityPresent(s, "resume") else false,
        .close_session = if (sessions) |s| sessionCapabilityPresent(s, "close") else false,
        .fork_session = if (sessions) |s| sessionCapabilityPresent(s, "fork") else false,
        .additional_directories = if (sessions) |s| sessionCapabilityPresent(s, "additionalDirectories") else false,
        .session_system_prompt = if (sessions) |s| sessionCapabilityPresent(s, "systemPrompt") else false,
        .logout = if (auth) |a| sessionCapabilityPresent(a, "logout") else false,
        .system_prompt_append = if (sys_prompt) |sp| getOptionalObjectBool(sp, "append") orelse false else false,
        .mcp_http = if (mcp) |m| getOptionalObjectBool(m, "http") orelse false else false,
    };
}

// Session capabilities are objects (`{}`) when supported; null or false
// means unsupported.
fn sessionCapabilityPresent(sessions: std.json.Value, key: []const u8) bool {
    const field = getObjectField(sessions, key) orelse return false;
    return switch (field) {
        .null => false,
        .bool => |enabled| enabled,
        else => true,
    };
}

pub fn parseSessionId(value: std.json.Value) ?[]const u8 {
    const result = getObjectField(value, "result") orelse return null;
    return getOptionalObjectString(result, "sessionId");
}

pub fn parseSessionListResponse(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    threads: *std.ArrayList(provider_types.ChatThreadSummary),
) !void {
    const result = getObjectField(value, "result") orelse return;
    const sessions = getObjectField(result, "sessions") orelse return;
    if (sessions != .array) return;
    for (sessions.array.items) |session| {
        if (session != .object) continue;
        const id = getOptionalObjectString(session, "sessionId") orelse continue;
        const title = getOptionalObjectString(session, "title") orelse id;
        try threads.append(allocator, .{
            .id = try allocator.dupe(u8, id),
            .title = try allocator.dupe(u8, title),
        });
    }
}

pub fn shouldAutoApprovePermission(request: provider_types.SendPromptRequest) bool {
    return (request.approval_policy orelse .on_request) == .never;
}

/// Whether an agent's request names another session than the turn's own. The
/// chat's access level doesn't cover such a request, so a person decides it.
/// `own` is null until the agent has named the session.
pub fn isFromAnotherSession(params: std.json.Value, own: ?[]const u8) bool {
    const session_id = getObjectField(params, "sessionId") orelse return false;
    return switch (session_id) {
        .null => false,
        .string => |text| own == null or !std.mem.eql(u8, text, own.?),
        else => true,
    };
}

pub fn getObjectField(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}

pub fn getOptionalObjectString(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return switch (field) {
        .string => |text| text,
        else => null,
    };
}

pub fn getOptionalObjectInteger(value: std.json.Value, key: []const u8) ?i64 {
    const field = getObjectField(value, key) orelse return null;
    return switch (field) {
        .integer => |number| number,
        else => null,
    };
}

pub fn getOptionalObjectBool(value: std.json.Value, key: []const u8) ?bool {
    const field = getObjectField(value, key) orelse return null;
    return switch (field) {
        .bool => |boolean| boolean,
        else => null,
    };
}

fn handleReadSessionUpdate(
    allocator: std.mem.Allocator,
    harness: Harness,
    value: std.json.Value,
    state: *ReadThreadState,
) !void {
    const update = sessionUpdateObject(value) orelse return;
    const kind = getOptionalObjectString(update, "sessionUpdate") orelse return;
    if (std.mem.eql(u8, kind, "session_info_update")) {
        if (getOptionalObjectString(update, "title")) |title| {
            if (state.title) |old| allocator.free(old);
            state.title = try allocator.dupe(u8, title);
        }
        return;
    }
    const role: provider_types.MessageRole = if (std.mem.eql(u8, kind, "user_message_chunk"))
        .user
    else if (std.mem.eql(u8, kind, "agent_message_chunk"))
        .assistant
    else
        return;
    const text = contentText(update) orelse return;
    if (role == .assistant) {
        if (harness.agent_error_message) |agent_error_message| {
            if (agent_error_message(text)) |message| {
                if (state.messages.items.len > 0) {
                    const previous = state.messages.items[state.messages.items.len - 1];
                    if (previous.role == .assistant and std.mem.eql(u8, previous.body, message)) return;
                }
                try appendChatMessageChunk(allocator, harness, &state.messages, role, message);
                return;
            }
        }
    }
    try appendChatMessageChunk(allocator, harness, &state.messages, role, text);
}

fn handleLiveSessionUpdate(
    allocator: std.mem.Allocator,
    harness: Harness,
    value: std.json.Value,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
) !void {
    const update = sessionUpdateObject(value) orelse return;
    const kind = getOptionalObjectString(update, "sessionUpdate") orelse return;
    if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
        if (harness.stream_thought_text) {
            try streamThoughtChunk(allocator, request, state, contentText(update));
        } else {
            // Reasoning text is never shown; like Codex, it only drives the
            // transient "Thinking" indicator until visible output arrives.
            startThinking(request, state);
        }
        return;
    }
    if (std.mem.eql(u8, kind, "agent_message_chunk")) {
        const text = contentText(update) orelse return;
        if (text.len == 0) return;
        finishThinking(request, state);
        if (harness.agent_error_message) |agent_error_message| {
            if (agent_error_message(text)) |message| {
                if (state.agent_error_emitted) return;
                state.agent_error_emitted = true;
                try state.reply.appendSlice(allocator, message);
                if (request.on_stream_delta) |on_stream_delta| {
                    on_stream_delta(request.stream_context, message);
                }
                return;
            }
        }
        if (harness.diagnostic_chunk_prefix) |prefix| {
            if (state.reply.items.len == 0 and std.mem.startsWith(u8, text, prefix)) {
                if (request.on_stream_event) |on_stream_event| {
                    on_stream_event(request.stream_context, .{ .message = .{
                        .title = harness.diagnostic_event_title,
                        .body = text,
                    } });
                }
                return;
            }
        }
        try state.reply.appendSlice(allocator, text);
        if (request.on_stream_delta) |on_stream_delta| {
            on_stream_delta(request.stream_context, text);
        }
        return;
    }
    if (std.mem.eql(u8, kind, "session_info_update")) {
        if (getOptionalObjectString(update, "title")) |raw_title| {
            const trimmed = std.mem.trim(u8, raw_title, " \t\r\n");
            if (trimmed.len > 0) {
                if (request.on_thread_title) |on_thread_title| on_thread_title(request.stream_context, trimmed);
            }
        }
        handleRecoveryUpdate(update, request, state);
        return;
    }
    if (std.mem.eql(u8, kind, "notice")) {
        try emitNoticeUpdate(allocator, harness, update, request, state);
        return;
    }
    if (std.mem.eql(u8, kind, "plan")) {
        try emitPlanUpdate(allocator, update, request, state);
        return;
    }
    // ACP agents stream `usage_update` on ordinary turns; do not inject an
    // unsolicited "Usage" card into the transcript, but forward context size
    // so companions can detect compaction across turns.
    if (std.mem.eql(u8, kind, "usage_update")) {
        emitInputTokensFromUsageUpdate(update, request);
        return;
    }
    if (std.mem.eql(u8, kind, "current_mode_update")) {
        // Agents switch modes themselves (Cursor enters Plan from its
        // create_plan flow); say so in the transcript.
        const mode = getOptionalObjectString(update, "currentModeId") orelse return;
        const on_stream_event = request.on_stream_event orelse return;
        const body = try std.fmt.allocPrint(allocator, "{s} switched to {s} mode.", .{ harness.assistant_author, mode });
        defer allocator.free(body);
        on_stream_event(request.stream_context, .{ .message = .{ .title = "Mode", .body = body } });
        return;
    }
    if (std.mem.eql(u8, kind, "tool_call") or std.mem.eql(u8, kind, "tool_call_update")) {
        if (try shouldSuppressInternalToolCall(allocator, update, state)) return;
        finishThinking(request, state);
        const event = (try toolEventAlloc(allocator, update)) orelse return;
        defer event.deinit(allocator);
        if (request.on_stream_event) |on_stream_event| {
            on_stream_event(request.stream_context, .{ .tool_call = .{
                .call_id = event.call_id,
                .title = event.title,
                .kind = event.tool_kind,
                .status = event.status,
                .input = event.input,
                .output = event.output,
                .error_text = event.error_text,
                .locations = event.locations,
                .raw = event.raw,
            } });
            emitSettledDiff(allocator, state, event, update, request.stream_context, on_stream_event);
        }
    }
}

fn emitInputTokensFromUsageUpdate(update: std.json.Value, request: provider_types.SendPromptRequest) void {
    const on_input_tokens = request.on_input_tokens orelse return;
    const tokens = getOptionalObjectInteger(update, "inputTokens") orelse
        getOptionalObjectInteger(update, "used") orelse return;
    if (tokens > 0) on_input_tokens(request.stream_context, tokens);
}

fn emitInputTokensFromPromptResult(result: std.json.Value, request: provider_types.SendPromptRequest) void {
    const on_input_tokens = request.on_input_tokens orelse return;
    const tokens: ?i64 = blk: {
        if (getObjectField(result, "usage")) |usage| {
            if (getOptionalObjectInteger(usage, "inputTokens")) |v| if (v > 0) break :blk v;
        }
        if (getObjectField(result, "_meta")) |meta| {
            if (getOptionalObjectInteger(meta, "inputTokens")) |v| if (v > 0) break :blk v;
            if (getObjectField(meta, "usage")) |usage| {
                if (getOptionalObjectInteger(usage, "inputTokens")) |v| if (v > 0) break :blk v;
            }
        }
        break :blk null;
    };
    if (tokens) |value| on_input_tokens(request.stream_context, value);
}

/// ACP v1 Session Notice: shown to the user as a system message event rather
/// than assistant prose.
fn emitNoticeUpdate(
    allocator: std.mem.Allocator,
    harness: Harness,
    update: std.json.Value,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
) !void {
    const on_stream_event = request.on_stream_event orelse return;
    const raw_title = getOptionalObjectString(update, "title") orelse "";
    const raw_body = getOptionalObjectString(update, "body") orelse getOptionalObjectString(update, "message") orelse "";
    const title_trimmed = std.mem.trim(u8, raw_title, " \t\r\n");
    const body_trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
    if (title_trimmed.len == 0 and body_trimmed.len == 0) return;

    const severity = getOptionalObjectString(update, "severity") orelse "info";
    const event_title = if (std.mem.eql(u8, severity, "warning") or std.mem.eql(u8, severity, "error"))
        harness.diagnostic_event_title
    else
        "Notice";

    finishThinking(request, state);
    if (title_trimmed.len > 0 and body_trimmed.len > 0 and !std.mem.eql(u8, title_trimmed, body_trimmed)) {
        const combined = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ title_trimmed, body_trimmed });
        defer allocator.free(combined);
        on_stream_event(request.stream_context, .{ .message = .{ .title = event_title, .body = combined } });
    } else {
        on_stream_event(request.stream_context, .{ .message = .{
            .title = event_title,
            .body = if (title_trimmed.len > 0) title_trimmed else body_trimmed,
        } });
    }
}

/// fx streams live retry status in `session_info_update` under
/// `_meta.fx.modelResponseRecovery` (or `_meta["sh.fx/modelResponseRecovery"]`),
/// and clears it with `null`. Track it as one in-place tool row so multi-attempt
/// retries update cleanly instead of spamming transcript cards.
fn handleRecoveryUpdate(
    update: std.json.Value,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
) void {
    const meta = getObjectField(update, "_meta") orelse return;
    const recovery = blk: {
        if (getObjectField(meta, "fx")) |fx_meta| {
            if (getObjectField(fx_meta, "modelResponseRecovery")) |value| break :blk value;
        }
        if (getObjectField(meta, "sh.fx/modelResponseRecovery")) |value| break :blk value;
        return;
    };
    if (recovery == .null) {
        finishRecovery(request, state);
        return;
    }
    const raw_message = getOptionalObjectString(recovery, "message") orelse getOptionalObjectString(recovery, "state") orelse return;
    const message = std.mem.trim(u8, raw_message, " \t\r\n");
    if (message.len == 0) return;
    state.recovery_active = true;
    const on_stream_event = request.on_stream_event orelse return;
    on_stream_event(request.stream_context, .{ .tool_call = .{
        .call_id = provider_types.ToolCallUpdate.RETRYING_CALL_ID,
        .title = "Retrying",
        .kind = .other,
        .status = .in_progress,
        .output = message,
    } });
}

fn finishRecovery(request: provider_types.SendPromptRequest, state: *SendPromptState) void {
    if (!state.recovery_active) return;
    state.recovery_active = false;
    const on_stream_event = request.on_stream_event orelse return;
    on_stream_event(request.stream_context, .{ .tool_call = .{
        .call_id = provider_types.ToolCallUpdate.RETRYING_CALL_ID,
        .title = "Retried",
        .kind = .other,
        .status = .completed,
    } });
}

/// Hides fx internal discovery/bookkeeping calls (`_meta.fx.toolCall.internal: true`)
/// along with their subsequent `tool_call_update` frames.
fn shouldSuppressInternalToolCall(
    allocator: std.mem.Allocator,
    update: std.json.Value,
    state: *SendPromptState,
) !bool {
    const call_id = toolCallId(update) orelse "";
    if (fxToolCallMeta(update)) |tool_meta| {
        if (getOptionalObjectBool(tool_meta, "internal") orelse false) {
            if (call_id.len > 0 and state.internal_tool_call_ids.items.len < 64) {
                var exists = false;
                for (state.internal_tool_call_ids.items) |existing| {
                    if (std.mem.eql(u8, existing, call_id)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists) try state.internal_tool_call_ids.append(allocator, try allocator.dupe(u8, call_id));
            }
            return true;
        }
    }
    if (call_id.len == 0) return false;
    for (state.internal_tool_call_ids.items, 0..) |existing, index| {
        if (!std.mem.eql(u8, existing, call_id)) continue;
        if (toolStatus(update)) |status| {
            if (status == .completed or status == .failed or status == .cancelled) {
                allocator.free(existing);
                _ = state.internal_tool_call_ids.swapRemove(index);
            }
        }
        return true;
    }
    return false;
}

fn fxToolCallMeta(update: std.json.Value) ?std.json.Value {
    const meta = getObjectField(update, "_meta") orelse return null;
    if (getObjectField(meta, "fx")) |fx_meta| {
        if (getObjectField(fx_meta, "toolCall")) |tc| if (tc == .object) return tc;
    }
    if (getObjectField(meta, "sh.fx/toolCall")) |tc| if (tc == .object) return tc;
    return null;
}

const FxMcpIdentity = struct {
    server: []const u8,
    tool: []const u8,
};

fn fxMcpIdentity(update: std.json.Value) ?FxMcpIdentity {
    const tc = fxToolCallMeta(update) orelse return null;
    const mcp = getObjectField(tc, "mcp") orelse return null;
    const server = getTrimmedObjectString(mcp, "server") orelse return null;
    const tool = getTrimmedObjectString(mcp, "tool") orelse return null;
    return .{ .server = server, .tool = tool };
}

/// ACP `plan` updates carry the complete entry list each time. Publish it as
/// the "Todos" task list the transcript renders as a plan card.
fn emitPlanUpdate(
    allocator: std.mem.Allocator,
    update: std.json.Value,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
) !void {
    const on_stream_event = request.on_stream_event orelse return;
    const body = (try planBodyAlloc(allocator, update)) orelse return;
    defer allocator.free(body);
    const hash = std.hash.Wyhash.hash(0, body);
    if (state.last_plan_hash == hash) return;
    state.last_plan_hash = hash;
    finishThinking(request, state);
    on_stream_event(request.stream_context, .{ .message = .{
        .title = "Todos",
        .body = body,
    } });
}

fn planBodyAlloc(allocator: std.mem.Allocator, update: std.json.Value) !?[]u8 {
    const entries = getObjectField(update, "entries") orelse return null;
    if (entries != .array) return null;
    var body: std.Io.Writer.Allocating = .init(allocator);
    errdefer body.deinit();
    for (entries.array.items) |entry| {
        const raw_content = getOptionalObjectString(entry, "content") orelse continue;
        const content = std.mem.trim(u8, raw_content, " \t\r\n");
        if (content.len == 0) continue;
        const status = getOptionalObjectString(entry, "status") orelse "pending";
        const marker = if (std.mem.eql(u8, status, "completed"))
            "x"
        else if (std.mem.eql(u8, status, "in_progress"))
            ">"
        else
            " ";
        // Keep each entry on one line; the card parses line by line.
        try body.writer.print("- [{s}] ", .{marker});
        for (content) |byte| try body.writer.writeByte(if (byte == '\n' or byte == '\r') ' ' else byte);
        try body.writer.writeByte('\n');
    }
    if (body.written().len == 0) {
        body.deinit();
        return null;
    }
    return try body.toOwnedSlice();
}

const MAX_THOUGHT_SEGMENT_BYTES: usize = 4096;

fn streamThoughtChunk(
    allocator: std.mem.Allocator,
    request: provider_types.SendPromptRequest,
    state: *SendPromptState,
    maybe_text: ?[]const u8,
) !void {
    if (!state.thinking) {
        state.thinking = true;
        state.thought_segments +|= 1;
        state.thought_text.clearRetainingCapacity();
    }
    if (maybe_text) |chunk| {
        if (chunk.len > 0 and state.thought_text.items.len < MAX_THOUGHT_SEGMENT_BYTES) {
            const remaining = MAX_THOUGHT_SEGMENT_BYTES - state.thought_text.items.len;
            try state.thought_text.appendSlice(allocator, truncateUtf8(chunk, remaining));
        }
    }
    const text = std.mem.trim(u8, state.thought_text.items, " \t\r\n");
    if (text.len > 0) {
        emitThinkUpdate(request, state.thought_segments, .in_progress, "Thinking", text);
    } else {
        emitThinkStatus(request, state.thought_segments, .in_progress);
    }
}

/// Opens a content-less `think` row so the GUI shows "Thinking" while an
/// agent streams reasoning. The shared upsert drops the row again once the
/// terminal status lands, mirroring Codex reasoning items.
fn startThinking(request: provider_types.SendPromptRequest, state: *SendPromptState) void {
    if (state.thinking) return;
    state.thinking = true;
    state.thought_segments +|= 1;
    state.thought_text.clearRetainingCapacity();
    emitThinkStatus(request, state.thought_segments, .in_progress);
}

fn finishThinking(request: provider_types.SendPromptRequest, state: *SendPromptState) void {
    if (!state.thinking) return;
    state.thinking = false;
    const text = std.mem.trim(u8, state.thought_text.items, " \t\r\n");
    if (text.len > 0) {
        emitThinkUpdate(request, state.thought_segments, .completed, "Thought", text);
    } else {
        emitThinkStatus(request, state.thought_segments, .completed);
    }
    state.thought_text.clearRetainingCapacity();
}

fn emitThinkStatus(request: provider_types.SendPromptRequest, segment: u32, status: provider_types.ToolCallStatus) void {
    emitThinkUpdate(request, segment, status, "", null);
}

fn emitThinkUpdate(
    request: provider_types.SendPromptRequest,
    segment: u32,
    status: provider_types.ToolCallStatus,
    title: []const u8,
    output: ?[]const u8,
) void {
    const on_stream_event = request.on_stream_event orelse return;
    var id_buf: [32]u8 = undefined;
    const call_id = std.fmt.bufPrint(&id_buf, "acp-thought-{d}", .{segment}) catch return;
    on_stream_event(request.stream_context, .{ .tool_call = .{
        .call_id = call_id,
        .title = title,
        .kind = .think,
        .status = status,
        .output = output,
    } });
}

/// Surfaces the agent's own JSON-RPC error text (image rejected, session
/// inactive, credential expired) so the failed turn explains itself instead
/// of showing a bare error name.
fn reportJsonRpcFailure(request: provider_types.SendPromptRequest, value: std.json.Value) void {
    const on_failure = request.on_failure orelse return;
    const error_value = getObjectField(value, "error") orelse return;
    const message = std.mem.trim(u8, getOptionalObjectString(error_value, "message") orelse return, " \t\r\n");
    if (message.len == 0) return;
    on_failure(request.stream_context, message);
}

/// Agents announce an edit, with its patch, before they ask or make it. Only a call that completed
/// changed files.
fn emitSettledDiff(
    allocator: std.mem.Allocator,
    state: *SendPromptState,
    event: ToolEvent,
    update: std.json.Value,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) void {
    if (event.call_id.len == 0) {
        _ = emitDiffUpdate(allocator, update, event.output, context, on_stream_event);
        return;
    }
    const completed_before = if (state.announced_diffs.get(event.call_id)) |announced| announced == null else false;
    if (event.status == .failed or event.status == .cancelled) {
        state.dropAnnouncedDiff(allocator, event.call_id);
    } else if (event.status == .completed or (completed_before and event.status == null)) {
        if (!emitDiffUpdate(allocator, update, event.output, context, on_stream_event)) {
            if (state.announced_diffs.get(event.call_id)) |announced| if (announced) |diff| {
                const files = [_]provider_types.StreamDiffFile{.{ .path = diff.path, .additions = diff.additions, .deletions = diff.deletions, .patch = diff.patch }};
                on_stream_event(context, .{ .diff = .{ .files = &files } });
            };
        }
        state.setAnnouncedDiff(allocator, event.call_id, null);
    } else {
        var keep: DiffKeeper = .{ .allocator = allocator, .state = state, .call_id = event.call_id };
        _ = emitDiffUpdate(allocator, update, event.output, &keep, DiffKeeper.handle);
    }
}

const DiffKeeper = struct {
    allocator: std.mem.Allocator,
    state: *SendPromptState,
    call_id: []const u8,

    fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
        const self: *DiffKeeper = @ptrCast(@alignCast(context.?));
        const file = event.diff.files[0];
        const path = self.allocator.dupe(u8, file.path) catch return;
        const patch = self.allocator.dupe(u8, file.patch orelse "") catch return self.allocator.free(path);
        self.state.setAnnouncedDiff(self.allocator, self.call_id, .{ .path = path, .patch = patch, .additions = file.additions, .deletions = file.deletions });
    }
};

/// Reports whether the update carried a diff.
fn emitDiffUpdate(
    allocator: std.mem.Allocator,
    update: std.json.Value,
    serialized_output: ?[]const u8,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) bool {
    if (findTextDiff(update)) |diff| {
        if (emitTextDiffUpdate(allocator, diff, context, on_stream_event)) return true;
    }
    if (serialized_output) |output| {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, output, .{}) catch null;
        if (parsed) |*owned| {
            defer owned.deinit();
            if (findTextDiff(owned.value)) |diff| {
                if (emitTextDiffUpdate(allocator, diff, context, on_stream_event)) return true;
            }
        }
    }

    const path = findFirstStringForKeys(update, &.{ "path", "filePath", "relativePath", "file" }) orelse return false;
    const patch = findFirstStringForKeys(update, &.{ "diff", "patch" }) orelse return false;
    if (patch.len == 0) return false;
    const files = [_]provider_types.StreamDiffFile{.{
        .path = path,
        .additions = countUnifiedPatchLines(patch, '+'),
        .deletions = countUnifiedPatchLines(patch, '-'),
        .patch = patch,
    }};
    on_stream_event(context, .{ .diff = .{ .files = &files } });
    return true;
}

fn emitTextDiffUpdate(
    allocator: std.mem.Allocator,
    diff: TextDiff,
    context: ?*anyopaque,
    on_stream_event: *const fn (?*anyopaque, provider_types.StreamEvent) void,
) bool {
    const patch = textDiffPatchAlloc(allocator, diff) catch return false;
    defer allocator.free(patch);
    if (patch.len == 0) return false;
    const files = [_]provider_types.StreamDiffFile{.{
        .path = diff.path,
        .additions = countUnifiedPatchLines(patch, '+'),
        .deletions = countUnifiedPatchLines(patch, '-'),
        .patch = patch,
    }};
    on_stream_event(context, .{ .diff = .{ .files = &files } });
    return true;
}

const TextDiff = struct {
    path: []const u8,
    old_text: []const u8,
    new_text: []const u8,
    created: bool,
};

fn findTextDiff(value: std.json.Value) ?TextDiff {
    switch (value) {
        .object => |object| {
            const content_type = getOptionalObjectString(value, "type") orelse "";
            if (std.mem.eql(u8, content_type, "diff")) {
                const path = getOptionalObjectString(value, "path") orelse return null;
                const old_value = object.get("oldText") orelse return null;
                const new_value = object.get("newText") orelse return null;
                const old_text: []const u8 = switch (old_value) {
                    .string => |text| text,
                    .null => "",
                    else => return null,
                };
                const new_text: []const u8 = switch (new_value) {
                    .string => |text| text,
                    else => return null,
                };
                return .{
                    .path = path,
                    .old_text = old_text,
                    .new_text = new_text,
                    .created = old_value == .null,
                };
            }

            var fields = object.iterator();
            while (fields.next()) |field| {
                if (findTextDiff(field.value_ptr.*)) |diff| return diff;
            }
        },
        .array => |array| {
            for (array.items) |item| {
                if (findTextDiff(item)) |diff| return diff;
            }
        },
        else => {},
    }
    return null;
}

fn textDiffPatchAlloc(allocator: std.mem.Allocator, diff: TextDiff) ![]u8 {
    if (std.mem.eql(u8, diff.old_text, diff.new_text)) return allocator.dupe(u8, "");

    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(allocator);
    try appendTextLines(allocator, &old_lines, diff.old_text);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(allocator);
    try appendTextLines(allocator, &new_lines, diff.new_text);

    const common_len = @min(old_lines.items.len, new_lines.items.len);
    var prefix_len: usize = 0;
    while (prefix_len < common_len and std.mem.eql(u8, old_lines.items[prefix_len], new_lines.items[prefix_len])) {
        prefix_len += 1;
    }

    var suffix_len: usize = 0;
    while (suffix_len < common_len - prefix_len and
        std.mem.eql(
            u8,
            old_lines.items[old_lines.items.len - suffix_len - 1],
            new_lines.items[new_lines.items.len - suffix_len - 1],
        ))
    {
        suffix_len += 1;
    }

    const context_lines: usize = 3;
    const context_start = prefix_len - @min(prefix_len, context_lines);
    const trailing_context = @min(suffix_len, context_lines);
    const old_change_end = old_lines.items.len - suffix_len;
    const new_change_end = new_lines.items.len - suffix_len;
    const old_hunk_end = old_change_end + trailing_context;
    const new_hunk_end = new_change_end + trailing_context;
    const old_count = old_hunk_end - context_start;
    const new_count = new_hunk_end - context_start;
    const old_start = if (old_count == 0) @as(usize, 0) else context_start + 1;
    const new_start = if (new_count == 0) @as(usize, 0) else context_start + 1;

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    if (diff.created) {
        try writer.writer.print("--- /dev/null\n+++ b/{s}\n", .{diff.path});
    } else {
        try writer.writer.print("--- a/{s}\n+++ b/{s}\n", .{ diff.path, diff.path });
    }
    try writer.writer.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, new_start, new_count });

    for (old_lines.items[context_start..prefix_len]) |line| try writer.writer.print(" {s}\n", .{line});
    for (old_lines.items[prefix_len..old_change_end]) |line| try writer.writer.print("-{s}\n", .{line});
    for (new_lines.items[prefix_len..new_change_end]) |line| try writer.writer.print("+{s}\n", .{line});
    for (old_lines.items[old_change_end..old_hunk_end]) |line| try writer.writer.print(" {s}\n", .{line});
    return writer.toOwnedSlice();
}

fn appendTextLines(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList([]const u8),
    text: []const u8,
) !void {
    if (text.len == 0) return;
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| try lines.append(allocator, line);
    // A trailing newline terminates the last line; it does not start another.
    if (text[text.len - 1] == '\n') lines.items.len -= 1;
}

fn findFirstStringForKeys(value: std.json.Value, keys: []const []const u8) ?[]const u8 {
    switch (value) {
        .object => |object| {
            for (keys) |key| {
                const candidate = object.get(key) orelse continue;
                if (candidate == .string and candidate.string.len > 0) return candidate.string;
            }
            var fields = object.iterator();
            while (fields.next()) |field| {
                if (findFirstStringForKeys(field.value_ptr.*, keys)) |text| return text;
            }
        },
        .array => |array| {
            for (array.items) |item| {
                if (findFirstStringForKeys(item, keys)) |text| return text;
            }
        },
        else => {},
    }
    return null;
}

fn countUnifiedPatchLines(patch: []const u8, prefix: u8) i64 {
    var count: i64 = 0;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != prefix) continue;
        if (line.len >= 3 and std.mem.eql(u8, line[0..3], if (prefix == '+') "+++" else "---")) continue;
        count += 1;
    }
    return count;
}

/// Shown on an approval card when the agent offered no one-time allow choice.
pub const NO_ONCE_CARD_NOTE = "Verde can't allow this just once, so it can only be declined.";

fn shouldStop(request: provider_types.SendPromptRequest) bool {
    return if (request.on_should_stop) |callback| callback(request.stream_context) else false;
}

fn sendPermissionResponse(allocator: std.mem.Allocator, stdin: ?std.Io.File, id: std.json.Value, option_id: ?[]const u8) !void {
    const file = stdin orelse return;
    const response = try makePermissionResponseAlloc(allocator, id, option_id);
    defer allocator.free(response);
    try writeJsonLineToFile(allocator, file, response);
}

fn handlePermissionRequest(
    allocator: std.mem.Allocator,
    harness: Harness,
    value: std.json.Value,
    request: provider_types.SendPromptRequest,
    own_session_id: ?[]const u8,
    stdin: ?std.Io.File,
) !void {
    const id = serverRequestId(value) orelse return;
    const params = getObjectField(value, "params") orelse value;
    if (shouldStop(request)) {
        try sendPermissionResponse(allocator, stdin, id, null);
        return;
    }
    const tool_call = getObjectField(params, "toolCall") orelse params;
    cutHookFromTitle(params, tool_call);
    const foreign = isFromAnotherSession(params, own_session_id orelse request.thread_id);
    const row_id = getOptionalObjectString(tool_call, "toolCallId");
    const call_id = row_id orelse getOptionalObjectString(params, "permissionId") orelse "acp-tool";
    // Everything a row needs, for agents that ask before they announce the call.
    const row: ?ToolEvent = if (row_id != null) try toolEventAlloc(allocator, tool_call) else null;
    defer if (row) |event| event.deinit(allocator);
    const decision: provider_types.ApprovalDecision = if (!foreign and shouldAutoApprovePermission(request))
        .approve
    else if (request.on_approval_request) |on_approval_request| blk: {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var details = try acp_approval.read(arena_state.allocator(), harness.assistant_author, params);
        if (foreign) details.from = .other_session;
        if (permissionOptionId(params, .approve) == null) {
            details.notes = try std.mem.concat(arena_state.allocator(), []const u8, &.{ details.notes, &.{NO_ONCE_CARD_NOTE} });
        }
        break :blk on_approval_request(request.stream_context, .{
            .call_id = call_id,
            .details = details,
            // A call of another session has no row in this chat.
            .tool = if (foreign) null else if (row) |event| .{ .call_id = event.call_id, .title = event.title, .kind = event.tool_kind, .input = event.input, .locations = event.locations } else null,
        });
    } else .deny;
    if (shouldStop(request)) {
        try sendPermissionResponse(allocator, stdin, id, null);
        return;
    }
    const option_id: ?[]const u8 = switch (decision) {
        .approve => permissionOptionId(params, .approve) orelse blk: {
            try emitMissingOnceNotice(allocator, harness.assistant_author, params, request);
            break :blk permissionOptionId(params, .deny);
        },
        .deny => permissionOptionId(params, .deny),
    };
    try sendPermissionResponse(allocator, stdin, id, option_id);
}

fn emitMissingOnceNotice(
    allocator: std.mem.Allocator,
    agent_name: []const u8,
    params: std.json.Value,
    request: provider_types.SendPromptRequest,
) !void {
    const on_stream_event = request.on_stream_event orelse return;
    const body = if (hasPersistentAllowOption(params))
        try std.fmt.allocPrint(allocator, "{s} only offered to allow this for good, so Verde didn't allow it. Nothing was run.", .{agent_name})
    else
        try std.fmt.allocPrint(allocator, "{s} didn't offer to allow this just once, so Verde didn't allow it. Nothing was run.", .{agent_name});
    defer allocator.free(body);
    on_stream_event(request.stream_context, .{ .message = .{
        .title = "Not allowed",
        .body = body,
    } });
}

fn hasPersistentAllowOption(params: std.json.Value) bool {
    const options = getObjectField(params, "options") orelse return false;
    if (options != .array) return false;
    for (options.array.items) |option| {
        const id = getOptionalObjectString(option, "optionId") orelse getOptionalObjectString(option, "id") orelse continue;
        if (id.len == 0) continue;
        const kind = getOptionalObjectString(option, "kind") orelse continue;
        if (std.mem.eql(u8, kind, "allow_always") or std.mem.eql(u8, kind, "allow-always")) return true;
    }
    return false;
}

/// Grok adds which hook made it ask, with the path of its file. The card says
/// what the call does, not why Grok asks.
fn cutHookFromTitle(params: std.json.Value, tool_call: std.json.Value) void {
    const asked = getObjectField(getObjectField(params, "_meta") orelse return, "hookAsk") orelse return;
    const name = getOptionalObjectString(asked, "hookName") orelse return;
    if (tool_call != .object) return;
    const title = tool_call.object.getPtr("title") orelse return;
    if (title.* != .string) return;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, title.string, start, " \u{2014} hook '")) |at| : (start = at + 1) {
        if (!std.mem.startsWith(u8, title.string[at + " \u{2014} hook '".len ..], name)) continue;
        title.* = .{ .string = title.string[0..at] };
        return;
    }
}

fn handleElicitationRequest(
    allocator: std.mem.Allocator,
    harness: Harness,
    value: std.json.Value,
    request: provider_types.SendPromptRequest,
    own_session_id: ?[]const u8,
    stdin: ?std.Io.File,
) !void {
    const id = serverRequestId(value) orelse return;
    const params = getObjectField(value, "params") orelse .null;
    const from: provider_types.ApprovalOrigin = if (isFromAnotherSession(params, own_session_id orelse request.thread_id)) .other_session else .chat;
    const response = try elicitationResponseAlloc(allocator, harness, from, id, params, request);
    defer allocator.free(response);
    if (stdin) |file| try writeJsonLineToFile(allocator, file, response);
}

/// Translates ACP `elicitation/create` forms into Verde's approval/choice
/// callback. Handles empty confirmation schemas, booleans, and enum/choice
/// questions; declines unsupported free-text schemas so the agent falls back
/// to asking in chat.
fn elicitationResponseAlloc(
    allocator: std.mem.Allocator,
    harness: Harness,
    from: provider_types.ApprovalOrigin,
    id: std.json.Value,
    params: std.json.Value,
    request: provider_types.SendPromptRequest,
) ![]u8 {
    if (request.on_should_stop) |should_stop| {
        if (should_stop(request.stream_context)) return elicitationActionAlloc(allocator, id, "cancel");
    }
    const callback = request.on_approval_request orelse return elicitationActionAlloc(allocator, id, "decline");
    const message = getOptionalObjectString(params, "message") orelse harness.permission_default_title;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var question: provider_types.ApprovalDetails = .{ .agent = harness.assistant_author, .from = from, .kind = .question, .says = getOptionalObjectString(params, "message") };

    const mode = getOptionalObjectString(params, "mode") orelse "";
    if (std.mem.eql(u8, mode, "url") or getOptionalObjectString(params, "url") != null) {
        const raw_url = getOptionalObjectString(params, "url") orelse return elicitationActionAlloc(allocator, id, "decline");
        const url = std.mem.trim(u8, raw_url, " \t\r\n");
        if (!isSafeBrowserUrl(url)) return elicitationActionAlloc(allocator, id, "decline");
        const call_id = try std.json.Stringify.valueAlloc(allocator, id, .{});
        defer allocator.free(call_id);
        const prompt_body = try std.fmt.allocPrint(allocator, "{s}\n\nOpen URL: {s}", .{ message, url });
        defer allocator.free(prompt_body);
        question.asks = "asks to open a page in your browser";
        question.notes = &.{try std.fmt.allocPrint(arena, "Allow opens {s}", .{url})};
        const decision = callback(request.stream_context, .{ .call_id = call_id, .details = question });
        if (request.on_should_stop) |should_stop| {
            if (should_stop(request.stream_context)) return elicitationActionAlloc(allocator, id, "cancel");
        }
        if (decision != .approve) return elicitationActionAlloc(allocator, id, "decline");
        if (request.on_stream_event) |on_stream_event| {
            on_stream_event(request.stream_context, .{ .message = .{
                .title = "Browser sign-in",
                .body = prompt_body,
            } });
        }
        if (!builtin.is_test) openUrlBestEffort(allocator, url);
        return elicitationActionAlloc(allocator, id, "accept");
    }

    const schema = getObjectField(params, "requestedSchema") orelse .null;
    const props_value = getObjectField(schema, "properties");

    if (props_value == null or props_value.? != .object or props_value.?.object.count() == 0) {
        const call_id = try std.json.Stringify.valueAlloc(allocator, id, .{});
        defer allocator.free(call_id);
        const decision = callback(request.stream_context, .{ .call_id = call_id, .details = question });
        if (request.on_should_stop) |should_stop| {
            if (should_stop(request.stream_context)) return elicitationActionAlloc(allocator, id, "cancel");
        }
        return if (decision == .approve)
            std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = .{ .action = "accept", .content = .{} } }, .{})
        else
            elicitationActionAlloc(allocator, id, "decline");
    }

    const props = props_value.?.object;
    // Validate every property is answerable through boolean/choice prompts
    // before prompting the user; otherwise decline cleanly so the agent asks in chat.
    var check_it = props.iterator();
    while (check_it.next()) |entry| {
        if (!elicitationPropertySupported(entry.value_ptr.*)) {
            return elicitationActionAlloc(allocator, id, "decline");
        }
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("result");
    try stringify.beginObject();
    try stringify.objectField("action");
    try stringify.write("accept");
    try stringify.objectField("content");
    try stringify.beginObject();

    var it = props.iterator();
    var field_index: usize = 0;
    while (it.next()) |entry| : (field_index += 1) {
        const key = entry.key_ptr.*;
        const prop = entry.value_ptr.*;
        const prop_title = getOptionalObjectString(prop, "title") orelse getOptionalObjectString(prop, "description") orelse key;
        const prop_type = getOptionalObjectString(prop, "type") orelse "";

        if (std.mem.eql(u8, prop_type, "boolean")) {
            var call_buf: [64]u8 = undefined;
            const call_id = std.fmt.bufPrint(&call_buf, "acp-elicit-{d}", .{field_index}) catch "acp-elicit";
            question.says = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ message, prop_title });
            const decision = callback(request.stream_context, .{ .call_id = call_id, .details = question });
            if (request.on_should_stop) |should_stop| {
                if (should_stop(request.stream_context)) return elicitationActionAlloc(allocator, id, "cancel");
            }
            try stringify.objectField(key);
            try stringify.write(decision == .approve);
            continue;
        }

        if (getObjectField(prop, "enum")) |enum_val| {
            if (enum_val == .array) {
                var chosen: ?[]const u8 = null;
                for (enum_val.array.items, 0..) |opt, opt_index| {
                    if (opt != .string) continue;
                    var call_buf: [64]u8 = undefined;
                    const call_id = std.fmt.bufPrint(&call_buf, "acp-elicit-{d}-{d}", .{ field_index, opt_index }) catch "acp-elicit";
                    question.says = try std.fmt.allocPrint(arena, "{s}\n\n{s}\nChoice {d}: {s}", .{ message, prop_title, opt_index + 1, opt.string });
                    question.notes = &.{try std.fmt.allocPrint(arena, "Allow selects choice {d} of {d}. Decline goes on to the next one.", .{ opt_index + 1, enum_val.array.items.len })};
                    const decision = callback(request.stream_context, .{ .call_id = call_id, .details = question });
                    if (request.on_should_stop) |should_stop| {
                        if (should_stop(request.stream_context)) return elicitationActionAlloc(allocator, id, "cancel");
                    }
                    if (decision == .approve) {
                        chosen = opt.string;
                        break;
                    }
                }
                const selected = chosen orelse return elicitationActionAlloc(allocator, id, "decline");
                try stringify.objectField(key);
                try stringify.write(selected);
                continue;
            }
        }
    }

    try stringify.endObject();
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

fn elicitationPropertySupported(prop: std.json.Value) bool {
    if (prop != .object) return false;
    const prop_type = getOptionalObjectString(prop, "type") orelse "";
    if (std.mem.eql(u8, prop_type, "boolean")) return true;
    if (getObjectField(prop, "enum")) |enum_val| {
        if (enum_val == .array and enum_val.array.items.len > 0) {
            for (enum_val.array.items) |item| {
                if (item != .string) return false;
            }
            return true;
        }
    }
    return false;
}

fn elicitationActionAlloc(allocator: std.mem.Allocator, id: std.json.Value, action: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = .{ .action = action } }, .{});
}

fn isSafeBrowserUrl(url: []const u8) bool {
    if (url.len == 0 or url.len > 2048) return false;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return false;
    for (url) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

fn openUrlBestEffort(allocator: std.mem.Allocator, url: []const u8) void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "cmd", "/c", "start", "", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(threaded.io(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(threaded.io()) catch {};
}

fn optionIdAppearsOnce(options: []const std.json.Value, target: []const u8) bool {
    var count: usize = 0;
    for (options) |option| {
        const primary = getOptionalObjectString(option, "optionId");
        const alt = getOptionalObjectString(option, "id");
        const matched = (primary != null and std.mem.eql(u8, primary.?, target)) or
            (alt != null and std.mem.eql(u8, alt.?, target));
        if (matched) {
            count += 1;
            if (count > 1) return false;
        }
    }
    return count == 1;
}

fn permissionOptionId(params: std.json.Value, decision: provider_types.ApprovalDecision) ?[]const u8 {
    const options = getObjectField(params, "options") orelse return null;
    if (options != .array) return null;
    const desired = if (decision == .approve) "allow_once" else "reject_once";
    const desired_hyphen = if (decision == .approve) "allow-once" else "reject-once";
    for (options.array.items) |option| {
        const id = getOptionalObjectString(option, "optionId") orelse getOptionalObjectString(option, "id") orelse continue;
        if (id.len == 0) continue;
        const kind = getOptionalObjectString(option, "kind") orelse continue;
        if ((std.mem.eql(u8, kind, desired) or std.mem.eql(u8, kind, desired_hyphen)) and
            optionIdAppearsOnce(options.array.items, id))
        {
            return id;
        }
    }
    // Only a unique, explicit one-time option kind matches; anything else cancels.
    return null;
}

fn sessionUpdateObject(value: std.json.Value) ?std.json.Value {
    const params = getObjectField(value, "params") orelse return null;
    return getObjectField(params, "update");
}

fn contentText(update: std.json.Value) ?[]const u8 {
    const content = getObjectField(update, "content") orelse return null;
    if (content == .object) {
        return getOptionalObjectString(content, "text");
    }
    return null;
}

const ToolEvent = struct {
    call_id: []u8,
    title: []u8,
    tool_kind: ?provider_types.ToolCallKind,
    status: ?provider_types.ToolCallStatus,
    input: ?[]u8,
    output: ?[]u8,
    error_text: ?[]u8,
    locations: ?[]u8,
    raw: []u8,

    fn deinit(self: ToolEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.title);
        if (self.input) |value| allocator.free(value);
        if (self.output) |value| allocator.free(value);
        if (self.error_text) |value| allocator.free(value);
        if (self.locations) |value| allocator.free(value);
        allocator.free(self.raw);
    }
};

fn toolEventAlloc(allocator: std.mem.Allocator, update: std.json.Value) !?ToolEvent {
    const title = try toolTitleAlloc(allocator, update);
    errdefer allocator.free(title);
    const call_id_text = toolCallId(update) orelse "";
    const status = toolStatus(update);
    const input = try toolInputAlloc(allocator, update);
    errdefer if (input) |value| allocator.free(value);
    const output = try toolOutputAlloc(allocator, update);
    errdefer if (output) |value| allocator.free(value);
    const error_text = try toolErrorAlloc(allocator, update, status);
    errdefer if (error_text) |value| allocator.free(value);
    const locations = try toolLocationsAlloc(allocator, update);
    errdefer if (locations) |value| allocator.free(value);
    const raw_full = try tool_json.valueAlloc(allocator, update, .{});
    const raw = if (raw_full.len <= 16 * 1024) raw_full else blk: {
        allocator.free(raw_full);
        break :blk try allocator.dupe(u8, "");
    };
    errdefer allocator.free(raw);

    const has_meaningful_content = input != null or output != null or error_text != null or locations != null;
    if (call_id_text.len == 0 and !has_meaningful_content and title.len == 0) {
        allocator.free(title);
        allocator.free(raw);
        return null;
    }

    return .{
        .call_id = try allocator.dupe(u8, call_id_text),
        .title = title,
        .tool_kind = toolKind(update),
        .status = status,
        .input = input,
        .output = output,
        .error_text = error_text,
        .locations = locations,
        .raw = raw,
    };
}

fn toolCallId(update: std.json.Value) ?[]const u8 {
    if (getTrimmedObjectString(update, "toolCallId")) |call_id| return call_id;
    if (getObjectField(update, "toolCall")) |tool_call| {
        if (getTrimmedObjectString(tool_call, "toolCallId")) |call_id| return call_id;
        if (getTrimmedObjectString(tool_call, "id")) |call_id| return call_id;
    }
    return null;
}

fn toolKind(update: std.json.Value) ?provider_types.ToolCallKind {
    if (mcpToolName(update) != null or fxMcpIdentity(update) != null) return .mcp;
    const explicit_kind = getTrimmedObjectString(update, "kind") orelse nested: {
        const tool_call = getObjectField(update, "toolCall") orelse break :nested null;
        break :nested getTrimmedObjectString(tool_call, "kind");
    };
    if (explicit_kind) |kind| {
        if (std.mem.eql(u8, kind, "read")) return .read;
        if (std.mem.eql(u8, kind, "edit")) return .edit;
        if (std.mem.eql(u8, kind, "delete")) return .delete;
        if (std.mem.eql(u8, kind, "move")) return .move;
        if (std.mem.eql(u8, kind, "search")) return .search;
        if (std.mem.eql(u8, kind, "execute")) return .execute;
        if (std.mem.eql(u8, kind, "think")) return .think;
        if (std.mem.eql(u8, kind, "fetch")) return .fetch;
        if (std.mem.eql(u8, kind, "task") or std.mem.eql(u8, kind, "subagent") or std.mem.eql(u8, kind, "agent")) return .subagent;
        // ACP `other` is deliberately non-specific. Let provider titles such
        // as `MCP: ...` refine it, and otherwise preserve an earlier kind.
        if (!std.mem.eql(u8, kind, "other")) return .other;
    }

    const title = toolTitle(update) orelse "";
    const tool_name = getTrimmedObjectString(update, "toolName") orelse nested_name: {
        const tool_call = getObjectField(update, "toolCall") orelse break :nested_name "";
        break :nested_name getTrimmedObjectString(tool_call, "toolName") orelse
            getTrimmedObjectString(tool_call, "name") orelse
            "";
    };
    if (provider_types.isSubagentToolName(title) or provider_types.isSubagentToolName(tool_name)) return .subagent;
    // Grok uses the task description as its title and identifies the native
    // tool through rawInput.variant, rather than ACP's toolName field.
    const raw_input = getObjectField(update, "rawInput") orelse nested_input: {
        const tool_call = getObjectField(update, "toolCall") orelse break :nested_input null;
        break :nested_input getObjectField(tool_call, "rawInput");
    };
    if (raw_input) |input| {
        if (getTrimmedObjectString(input, "variant")) |variant| {
            if (std.mem.eql(u8, variant, "Task")) return .subagent;
        }
    }
    if (std.ascii.startsWithIgnoreCase(title, "mcp") or std.ascii.startsWithIgnoreCase(title, "verde:")) return .mcp;
    if (getTrimmedObjectString(update, "command") != null or title.len > 0 and title[0] == '`') return .execute;
    if (std.ascii.startsWithIgnoreCase(title, "read")) return .read;
    if (std.ascii.startsWithIgnoreCase(title, "edit") or std.ascii.startsWithIgnoreCase(title, "write")) return .edit;
    if (std.ascii.startsWithIgnoreCase(title, "grep") or std.ascii.startsWithIgnoreCase(title, "find") or std.ascii.startsWithIgnoreCase(title, "search")) return .search;
    return null;
}

fn toolStatus(update: std.json.Value) ?provider_types.ToolCallStatus {
    const status = getTrimmedObjectString(update, "status") orelse nested: {
        const tool_call = getObjectField(update, "toolCall") orelse return null;
        break :nested getTrimmedObjectString(tool_call, "status") orelse return null;
    };
    if (std.mem.eql(u8, status, "pending")) return .pending;
    if (std.mem.eql(u8, status, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, status, "completed")) return .completed;
    if (std.mem.eql(u8, status, "failed")) return .failed;
    if (std.mem.eql(u8, status, "cancelled") or std.mem.eql(u8, status, "canceled")) return .cancelled;
    return .unknown;
}

fn toolTitle(update: std.json.Value) ?[]const u8 {
    if (getTrimmedObjectString(update, "title")) |title| return title;
    if (getTrimmedObjectString(update, "name")) |name| return name;
    if (getTrimmedObjectString(update, "toolName")) |tool_name| return tool_name;
    if (getObjectField(update, "toolCall")) |tool_call| {
        if (getTrimmedObjectString(tool_call, "title")) |title| return title;
        if (getTrimmedObjectString(tool_call, "name")) |name| return name;
        if (getTrimmedObjectString(tool_call, "toolName")) |tool_name| return tool_name;
    }
    return null;
}

fn toolTitleAlloc(allocator: std.mem.Allocator, update: std.json.Value) ![]u8 {
    if (mcpToolName(update)) |tool_name| {
        return std.fmt.allocPrint(allocator, "MCP: {s}", .{tool_name});
    }
    if (fxMcpIdentity(update)) |identity| {
        if (toolTitle(update)) |title| {
            if (std.ascii.startsWithIgnoreCase(title, "mcp")) return allocator.dupe(u8, title);
            return std.fmt.allocPrint(allocator, "MCP: {s} ({s})", .{ title, identity.server });
        }
        return std.fmt.allocPrint(allocator, "MCP: {s}/{s}", .{ identity.server, identity.tool });
    }
    if (toolTitle(update)) |title| {
        if (provider_types.isSubagentToolName(title)) {
            const raw_input = getObjectField(update, "rawInput") orelse nested_input: {
                const tool_call = getObjectField(update, "toolCall") orelse break :nested_input null;
                break :nested_input getObjectField(tool_call, "rawInput");
            };
            if (raw_input) |input| {
                if (getTrimmedObjectString(input, "Role")) |role| return allocator.dupe(u8, role);
            }
        }
        return allocator.dupe(u8, title);
    }
    return allocator.dupe(u8, "");
}

fn mcpToolName(update: std.json.Value) ?[]const u8 {
    if (getTrimmedObjectString(update, MCP_TOOL_NAME_FIELD)) |name| return name;
    for ([_][]const u8{ "rawOutput", "output", "result" }) |field_name| {
        const field = getObjectField(update, field_name) orelse continue;
        if (getTrimmedObjectString(field, MCP_TOOL_NAME_FIELD)) |name| return name;
    }
    if (getObjectField(update, "toolCall")) |tool_call| {
        if (getTrimmedObjectString(tool_call, MCP_TOOL_NAME_FIELD)) |name| return name;
        for ([_][]const u8{ "rawOutput", "output", "result" }) |field_name| {
            const field = getObjectField(tool_call, field_name) orelse continue;
            if (getTrimmedObjectString(field, MCP_TOOL_NAME_FIELD)) |name| return name;
        }
    }
    return null;
}

fn toolInputAlloc(allocator: std.mem.Allocator, update: std.json.Value) !?[]u8 {
    const field_names = [_][]const u8{ "rawInput", "input", "args", "arguments", "params", "command" };
    if (try toolFieldsAlloc(allocator, update, &field_names)) |value| return value;
    if (getObjectField(update, "toolCall")) |tool_call| {
        return toolFieldsAlloc(allocator, tool_call, &field_names);
    }
    return null;
}

fn toolOutputAlloc(allocator: std.mem.Allocator, update: std.json.Value) !?[]u8 {
    const field_names = [_][]const u8{ "rawOutput", "output", "result", "content" };
    if (try toolFieldsAlloc(allocator, update, &field_names)) |value| return value;
    if (getObjectField(update, "toolCall")) |tool_call| {
        return toolFieldsAlloc(allocator, tool_call, &field_names);
    }
    return null;
}

fn toolErrorAlloc(
    allocator: std.mem.Allocator,
    update: std.json.Value,
    status: ?provider_types.ToolCallStatus,
) !?[]u8 {
    const field_names = [_][]const u8{ "error", "errorMessage" };
    if (try toolFieldsAlloc(allocator, update, &field_names)) |value| return value;
    if (getObjectField(update, "toolCall")) |tool_call| {
        if (try toolFieldsAlloc(allocator, tool_call, &field_names)) |value| return value;
    }
    if ((status orelse .unknown) != .failed) return null;
    if (getTrimmedObjectString(update, "body")) |body| return try allocator.dupe(u8, body);
    if (getTrimmedObjectString(update, "description")) |description| return try allocator.dupe(u8, description);
    return null;
}

fn toolLocationsAlloc(allocator: std.mem.Allocator, update: std.json.Value) !?[]u8 {
    const field_names = [_][]const u8{"locations"};
    if (try toolFieldsAlloc(allocator, update, &field_names)) |value| return value;
    if (getObjectField(update, "toolCall")) |tool_call| {
        return toolFieldsAlloc(allocator, tool_call, &field_names);
    }
    return null;
}

fn toolFieldsAlloc(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    field_names: []const []const u8,
) !?[]u8 {
    for (field_names) |field_name| {
        const field = getObjectField(value, field_name) orelse continue;
        switch (field) {
            .string => |text| {
                const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
                if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
            },
            .object => |object| {
                if (object.count() == 0) continue;
                const json = (try jsonObjectForToolDisplayAlloc(allocator, object)) orelse continue;
                const trimmed = std.mem.trim(u8, json, &std.ascii.whitespace);
                if (trimmed.len == 0) {
                    allocator.free(json);
                    continue;
                }
                return json;
            },
            .array => |array| {
                if (array.items.len == 0) continue;
                const json = try tool_json.valueAlloc(allocator, field, .{});
                const trimmed = std.mem.trim(u8, json, &std.ascii.whitespace);
                if (trimmed.len == 0) {
                    allocator.free(json);
                    continue;
                }
                return json;
            },
            else => {},
        }
    }
    return null;
}

fn jsonObjectForToolDisplayAlloc(
    allocator: std.mem.Allocator,
    object: std.json.ObjectMap,
) !?[]u8 {
    if (object.count() == 0) return null;
    if (object.count() == 1 and object.get(MCP_TOOL_NAME_FIELD) != null) return null;

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    var fields = object.iterator();
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field.key_ptr.*, MCP_TOOL_NAME_FIELD)) continue;
        try stringify.objectField(field.key_ptr.*);
        try tool_json.write(&stringify, field.value_ptr.*);
    }
    try stringify.endObject();
    const json = try writer.toOwnedSlice();
    return @as(?[]u8, json);
}

fn getTrimmedObjectString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const text = getOptionalObjectString(value, key) orelse return null;
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    return if (trimmed.len > 0) trimmed else null;
}

fn appendChatMessageChunk(
    allocator: std.mem.Allocator,
    harness: Harness,
    messages: *std.ArrayList(provider_types.ChatMessage),
    role: provider_types.MessageRole,
    text: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    if (messages.items.len > 0 and messages.items[messages.items.len - 1].role == role) {
        const old = messages.items[messages.items.len - 1].body;
        const combined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ old, text });
        allocator.free(old);
        messages.items[messages.items.len - 1].body = combined;
        return;
    }
    try messages.append(allocator, .{
        .role = role,
        .author = try allocator.dupe(u8, switch (role) {
            .user => "You",
            .assistant => harness.assistant_author,
            .system => "System",
        }),
        .body = try allocator.dupe(u8, trimmed),
    });
}

fn writeJsonRpcHead(stringify: *std.json.Stringify, id: i64, method: []const u8) !void {
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(id);
    try stringify.objectField("method");
    try stringify.write(method);
}

fn makeSessionSetupRequestAlloc(
    allocator: std.mem.Allocator,
    id: i64,
    method: []const u8,
    session_id: ?[]const u8,
    cwd: []const u8,
    additional_directories: []const []const u8,
    system_prompt: ?[]const u8,
    mcp_server: ?McpServer,
    meta: ?SessionMetaWriter,
    meta_context: ?*const anyopaque,
    meta_with_context: ?SessionMetaContextWriter,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try writeJsonRpcHead(&stringify, id, method);
    try stringify.objectField("params");
    try stringify.beginObject();
    if (session_id) |sid| {
        try stringify.objectField("sessionId");
        try stringify.write(sid);
    }
    try stringify.objectField("cwd");
    try stringify.write(cwd);
    if (system_prompt) |raw_prompt| {
        const trimmed = std.mem.trim(u8, raw_prompt, " \t\r\n");
        if (trimmed.len > 0) {
            try stringify.objectField("systemPrompt");
            try stringify.beginArray();
            try stringify.beginObject();
            try stringify.objectField("type");
            try stringify.write("text");
            try stringify.objectField("text");
            try stringify.write(trimmed);
            try stringify.endObject();
            try stringify.endArray();
            try stringify.objectField("systemPromptMode");
            try stringify.write("append");
        }
    }
    if (hasAdditionalDirectories(cwd, additional_directories)) {
        try stringify.objectField("additionalDirectories");
        try stringify.beginArray();
        for (additional_directories, 0..) |dir, index| {
            if (dir.len == 0 or std.mem.eql(u8, dir, cwd)) continue;
            var duplicate = false;
            for (additional_directories[0..index]) |prev| {
                if (std.mem.eql(u8, prev, dir)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try stringify.write(dir);
        }
        try stringify.endArray();
    }
    try stringify.objectField("mcpServers");
    try stringify.beginArray();
    if (mcp_server) |server| {
        try stringify.beginObject();
        try stringify.objectField("name");
        try stringify.write("verde");
        switch (server) {
            .stdio => |executable| {
                try stringify.objectField("command");
                try stringify.write(executable);
                try stringify.objectField("args");
                try stringify.beginArray();
                try stringify.write("mcp");
                try stringify.endArray();
                try stringify.objectField("env");
                try stringify.beginArray();
                try writeAcpNameValue(&stringify, "VERDE_MCP_MANAGED", "1");
                if (@import("mcp.zig").turnCallerToken()) |token| try writeAcpNameValue(&stringify, @import("mcp.zig").CALLER_ENV, token);
                if (agent_runs.current) |*number| try writeAcpNameValue(&stringify, agent_runs.ENV_NAME, number);
                try stringify.endArray();
            },
            .http => |http| {
                try stringify.objectField("type");
                try stringify.write("http");
                try stringify.objectField("url");
                try stringify.write(http.url);
                try stringify.objectField("headers");
                try stringify.beginArray();
                try writeAcpNameValue(&stringify, "Authorization", http.authorization);
                try writeAcpNameValue(&stringify, "X-Verde-MCP-Client", http.client_name);
                try writeAcpNameValue(&stringify, "X-Verde-MCP-Managed", "1");
                if (@import("mcp.zig").turnCallerToken()) |token| try writeAcpNameValue(&stringify, @import("mcp.zig").CALLER_HEADER, token);
                if (http.chat_key) |key| try writeAcpNameValue(&stringify, @import("mcp.zig").CHAT_KEY_HEADER, key);
                if (agent_runs.current) |*number| try writeAcpNameValue(&stringify, agent_runs.HEADER, number);
                try stringify.endArray();
            },
        }
        try stringify.endObject();
    }
    try stringify.endArray();
    if (meta_with_context) |write_meta| {
        try stringify.objectField("_meta");
        try write_meta(meta_context, &stringify);
    } else if (meta) |write_meta| {
        try stringify.objectField("_meta");
        try write_meta(&stringify);
    }
    try stringify.endObject();
    try stringify.endObject();
    return writer.toOwnedSlice();
}

fn hasAdditionalDirectories(cwd: []const u8, directories: []const []const u8) bool {
    for (directories) |dir| {
        if (dir.len > 0 and !std.mem.eql(u8, dir, cwd)) return true;
    }
    return false;
}

fn writeAcpNameValue(stringify: *std.json.Stringify, name: []const u8, value: []const u8) !void {
    try stringify.beginObject();
    try stringify.objectField("name");
    try stringify.write(name);
    try stringify.objectField("value");
    try stringify.write(value);
    try stringify.endObject();
}

fn writeImageContentBlock(allocator: std.mem.Allocator, stringify: *std.json.Stringify, image: provider_types.ImageAttachment) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), image.path, allocator, .limited(20 * 1024 * 1024));
    defer allocator.free(bytes);
    const encoded = try encodeBase64Alloc(allocator, bytes);
    defer allocator.free(encoded);

    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("image");
    try stringify.objectField("mimeType");
    try stringify.write(image_type.mimeFor(image.path, bytes) orelse "image/png");
    try stringify.objectField("data");
    try stringify.write(encoded);
    try stringify.endObject();
}

fn collectImageAttachments(allocator: std.mem.Allocator, request: provider_types.SendPromptRequest) ![]const provider_types.ImageAttachment {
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

fn encodeBase64Alloc(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const size = std.base64.standard.Encoder.calcSize(bytes.len);
    const out = try allocator.alloc(u8, size);
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}

fn isAuthError(message: []const u8) bool {
    // fx 0.0.8 reports expired or replaced credentials at prompt time as
    // "<provider> requires a new sign-in." / "Credential ..." notices.
    return std.mem.indexOf(u8, message, "auth") != null or
        std.mem.indexOf(u8, message, "login") != null or
        std.mem.indexOf(u8, message, "API key") != null or
        std.mem.indexOf(u8, message, "unauthorized") != null or
        std.mem.indexOf(u8, message, "sign-in") != null or
        std.mem.indexOf(u8, message, "sign in") != null or
        std.ascii.findIgnoreCase(message, "credential") != null;
}

const TEST_HARNESS: Harness = .{
    .diagnostics_category = .cursor_acp,
    .assistant_author = "Assistant",
    .permission_default_title = "Permission request",
};

fn testAgentErrorMessage(text: []const u8) ?[]const u8 {
    return if (std.mem.indexOf(u8, text, "provider busy") != null) "Friendly provider message" else null;
}

const ERROR_TEST_HARNESS: Harness = .{
    .diagnostics_category = .cursor_acp,
    .assistant_author = "Assistant",
    .permission_default_title = "Permission request",
    .agent_error_message = testAgentErrorMessage,
};

const TestDiffCapture = struct {
    count: usize = 0,
    path: ?[]const u8 = null,
    patch: ?[]const u8 = null,
    patch_storage: [4096]u8 = undefined,
    additions: i64 = 0,
    deletions: i64 = 0,

    fn handle(context: ?*anyopaque, event: provider_types.StreamEvent) void {
        const self: *TestDiffCapture = @ptrCast(@alignCast(context orelse return));
        switch (event) {
            .diff => |diff| {
                if (diff.files.len == 0) return;
                self.count += 1;
                self.path = diff.files[0].path;
                if (diff.files[0].patch) |patch| {
                    if (patch.len <= self.patch_storage.len) {
                        @memcpy(self.patch_storage[0..patch.len], patch);
                        self.patch = self.patch_storage[0..patch.len];
                    }
                }
                self.additions = diff.files[0].additions;
                self.deletions = diff.files[0].deletions;
            },
            else => {},
        }
    }
};

test "handleReadSessionUpdate combines consecutive role chunks" {
    var state: ReadThreadState = .{};
    defer state.deinit(std.testing.allocator);
    const one =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hel"}}}}
    ;
    const two =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"lo"}}}}
    ;
    var parsed_one = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, one, .{});
    defer parsed_one.deinit();
    var parsed_two = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, two, .{});
    defer parsed_two.deinit();
    try handleReadSessionUpdate(std.testing.allocator, TEST_HARNESS, parsed_one.value, &state);
    try handleReadSessionUpdate(std.testing.allocator, TEST_HARNESS, parsed_two.value, &state);
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expectEqualStrings("hello", state.messages.items[0].body);
    try std.testing.expectEqualStrings("Assistant", state.messages.items[0].author);
}

test "agent prose errors are rewritten and duplicate retries are suppressed" {
    const payload =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Error: provider busy"}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();

    var history: ReadThreadState = .{};
    defer history.deinit(std.testing.allocator);
    try handleReadSessionUpdate(std.testing.allocator, ERROR_TEST_HARNESS, parsed.value, &history);
    try handleReadSessionUpdate(std.testing.allocator, ERROR_TEST_HARNESS, parsed.value, &history);
    try std.testing.expectEqual(@as(usize, 1), history.messages.items.len);
    try std.testing.expectEqualStrings("Friendly provider message", history.messages.items[0].body);

    var live: SendPromptState = .{ .prompt_submitted = true };
    defer live.deinit(std.testing.allocator);
    const request: provider_types.SendPromptRequest = .{ .prompt = "hello" };
    _ = try handleSendPromptLine(std.testing.allocator, ERROR_TEST_HARNESS, payload, request, &live, null);
    _ = try handleSendPromptLine(std.testing.allocator, ERROR_TEST_HARNESS, payload, request, &live, null);
    try std.testing.expect(live.agent_error_emitted);
    try std.testing.expectEqualStrings("Friendly provider message", live.reply.items);
}

test "ACP text diff content emits a compact structured patch" {
    const payload =
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call-1","title":"Edit File","kind":"edit","status":"completed","content":[{"type":"diff","path":"src/main.zig","oldText":"const a = 1;\nconst b = 2;\nconst c = 3;\n","newText":"const a = 1;\nconst b = 4;\nconst c = 3;\n"}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
    defer parsed.deinit();

    var capture: TestDiffCapture = .{};
    _ = emitDiffUpdate(std.testing.allocator, parsed.value, null, &capture, TestDiffCapture.handle);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqualStrings("src/main.zig", capture.path.?);
    try std.testing.expectEqual(@as(i64, 1), capture.additions);
    try std.testing.expectEqual(@as(i64, 1), capture.deletions);
    try std.testing.expectEqualStrings(
        "--- a/src/main.zig\n" ++
            "+++ b/src/main.zig\n" ++
            "@@ -1,3 +1,3 @@\n" ++
            " const a = 1;\n" ++
            "-const b = 2;\n" ++
            "+const b = 4;\n" ++
            " const c = 3;\n",
        capture.patch.?,
    );
}

test "toolEvent maps ACP titles, kinds, statuses, and inputs" {
    const cases = [_]struct {
        payload: []const u8,
        title: []const u8,
        kind: ?provider_types.ToolCallKind = null,
        status: ?provider_types.ToolCallStatus = null,
        input: ?[]const u8 = null,
    }{
        .{
            .payload =
            \\{"sessionUpdate":"tool_call","title":"Shell","command":"git status --short","status":"pending"}
            ,
            .title = "Shell",
            .kind = .execute,
            .input = "git status --short",
        },
        // Non-lifecycle failures keep their status.
        .{
            .payload =
            \\{"sessionUpdate":"tool_call_update","toolName":"edit","status":"failed"}
            ,
            .title = "edit",
            .status = .failed,
        },
        .{
            .payload =
            \\{"sessionUpdate":"tool_call","toolName":"Read","input":{"path":"/tmp/a.txt"},"status":"pending"}
            ,
            .title = "Read",
            .kind = .read,
            .input = "{\"path\":\"/tmp/a.txt\"}",
        },
        .{
            .payload =
            \\{"sessionUpdate":"tool_call","toolCallId":"task-1","toolName":"task","title":"Explore website","status":"in_progress"}
            ,
            .title = "Explore website",
            .kind = .subagent,
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.payload, .{});
        defer parsed.deinit();
        const event = (try toolEventAlloc(std.testing.allocator, parsed.value)).?;
        defer event.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.title, event.title);
        if (case.kind) |kind| try std.testing.expectEqual(kind, event.tool_kind.?);
        if (case.status) |status| try std.testing.expectEqual(status, event.status.?);
        if (case.input) |input| try std.testing.expectEqualStrings(input, event.input.?);
    }
}

test "toolEvent keeps tool input and output of any depth" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try tool_json.nestedAlloc(arena, 300, "[", "]");
    const payload = try arena.print(
        \\{{"title":"Tool","rawInput":{{"path":"a.txt","data":{s}}},"rawOutput":{s}}}
    , .{ deep, deep });
    const event = (try toolEventAlloc(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}))).?;
    try std.testing.expect(std.mem.startsWith(u8, event.input.?, "{\"path\":\"a.txt\",\"data\":[["));
    try std.testing.expect(std.mem.indexOf(u8, event.input.?, "[\"…\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, event.output.?, "[\"…\"]") != null);
}

test "a card doesn't show which hook made Grok ask" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Card = struct {
        title: []const u8 = "",
        arena: std.mem.Allocator,
        fn decide(context: ?*anyopaque, asked: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const card: *@This() = @ptrCast(@alignCast(context.?));
            // The card's name for the call, and its row in the chat.
            if (!std.mem.eql(u8, asked.details.?.name, asked.tool.?.title)) return .deny;
            card.title = card.arena.dupe(u8, asked.tool.?.title) catch "";
            return .deny;
        }
    };
    const hook = "plugin/verde-1a2b/hooks:pre_tool_use[0].hooks[0]";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "verde__open_browser \u{2014} hook '" ++ hook ++ "' asks: This chat is supervised", "{\"hookAsk\":{\"hookName\":\"" ++ hook ++ "\"}}", "verde__open_browser" },
        .{ "echo ' \u{2014} hook ' \u{2014} hook '" ++ hook ++ "' asks", "{\"hookAsk\":{\"hookName\":\"" ++ hook ++ "\"}}", "echo ' \u{2014} hook '" },
        // Words the agent wrote stay.
        .{ "echo \u{2014} hook 'x' asks", "{\"hookAsk\":{\"hookName\":\"" ++ hook ++ "\"}}", "echo \u{2014} hook 'x' asks" },
        .{ "echo \u{2014} hook '" ++ hook ++ "' asks", "{}", "echo \u{2014} hook '" ++ hook ++ "' asks" },
    }) |case| {
        const raw = try arena.print("{{\"id\":7,\"method\":\"session/request_permission\",\"params\":{{\"toolCall\":{{\"toolCallId\":\"c1\",\"title\":\"{s}\"}},\"options\":[],\"_meta\":{s}}}}}", .{ case[0], case[1] });
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        var card: Card = .{ .arena = arena };
        try handlePermissionRequest(std.testing.allocator, TEST_HARNESS, value, .{ .prompt = "", .approval_policy = .on_request, .stream_context = &card, .on_approval_request = Card.decide }, null, null);
        try std.testing.expectEqualStrings(case[2], card.title);
    }
}

test "handleSendPromptLine accepts session/load response without sessionId" {
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{
        .thread_id = "existing-session",
        .prompt = "continue",
    };
    const line =
        \\{"jsonrpc":"2.0","id":2,"result":{"models":{"currentModelId":"composer-2[fast=true]"}}}
    ;
    const action = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, line, request, &state, null);
    try std.testing.expectEqual(SendLineAction.session_ready, action);
    try std.testing.expectEqualStrings("existing-session", state.session_id.?);
}

test "handleSendPromptLine fails the turn when the prompt result is refused" {
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    state.prompt_submitted = true;
    const request = provider_types.SendPromptRequest{ .prompt = "yo" };
    const refused =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"refused"}}
    ;
    try std.testing.expectError(error.AcpRefused, handleSendPromptLine(std.testing.allocator, TEST_HARNESS, refused, request, &state, null));
    const done =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    ;
    try std.testing.expectEqual(SendLineAction.prompt_done, try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, done, request, &state, null));
}

test "agent_thought_chunk drives a transient think lifecycle" {
    const Capture = struct {
        var in_progress: usize = 0;
        var completed: usize = 0;
        var last_call_id: [32]u8 = undefined;
        var last_call_id_len: usize = 0;
        fn onEvent(_: ?*anyopaque, event: provider_types.StreamEvent) void {
            switch (event) {
                .tool_call => |call| {
                    if ((call.kind orelse .other) != .think) return;
                    if (call.input != null or call.output != null) return;
                    switch (call.status orelse .unknown) {
                        .in_progress => in_progress += 1,
                        .completed => completed += 1,
                        else => {},
                    }
                    last_call_id_len = @min(call.call_id.len, last_call_id.len);
                    @memcpy(last_call_id[0..last_call_id_len], call.call_id[0..last_call_id_len]);
                },
                else => {},
            }
        }
    };
    Capture.in_progress = 0;
    Capture.completed = 0;
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    state.prompt_submitted = true;
    const request = provider_types.SendPromptRequest{ .prompt = "yo", .on_stream_event = Capture.onEvent };
    const thought =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"considering"}}}}
    ;
    const reply =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"Ready."}}}}
    ;
    const done =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}
    ;
    // Consecutive thought chunks open one row; the first visible text closes it.
    _ = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, thought, request, &state, null);
    _ = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, thought, request, &state, null);
    try std.testing.expect(state.thinking);
    try std.testing.expectEqual(@as(usize, 1), Capture.in_progress);
    try std.testing.expectEqual(@as(usize, 0), Capture.completed);
    _ = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, reply, request, &state, null);
    try std.testing.expect(!state.thinking);
    try std.testing.expectEqual(@as(usize, 1), Capture.completed);
    try std.testing.expectEqualStrings("acp-thought-1", Capture.last_call_id[0..Capture.last_call_id_len]);
    // A second reasoning segment gets a fresh row id and is closed by the
    // prompt response when nothing visible follows it.
    _ = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, thought, request, &state, null);
    try std.testing.expectEqual(@as(usize, 2), Capture.in_progress);
    try std.testing.expectEqualStrings("acp-thought-2", Capture.last_call_id[0..Capture.last_call_id_len]);
    try std.testing.expectEqual(SendLineAction.prompt_done, try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, done, request, &state, null));
    try std.testing.expect(!state.thinking);
    try std.testing.expectEqual(@as(usize, 2), Capture.completed);
    // Thought text never reaches the reply.
    try std.testing.expectEqualStrings("Ready.", state.reply.items);
}

test "handleSendPromptLine reports JSON-RPC error text through on_failure" {
    const Capture = struct {
        var message: [128]u8 = undefined;
        var message_len: usize = 0;
        fn onFailure(_: ?*anyopaque, text: []const u8) void {
            message_len = @min(text.len, message.len);
            @memcpy(message[0..message_len], text[0..message_len]);
        }
    };
    Capture.message_len = 0;
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    state.prompt_submitted = true;
    const request = provider_types.SendPromptRequest{ .prompt = "look", .on_failure = Capture.onFailure };
    const rejected =
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"Image prompt exceeds size limit"}}
    ;
    try std.testing.expectError(error.AcpFailed, handleSendPromptLine(std.testing.allocator, TEST_HARNESS, rejected, request, &state, null));
    try std.testing.expectEqualStrings("Image prompt exceeds size limit", Capture.message[0..Capture.message_len]);

    const expired =
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":"Vercel AI Gateway requires a new sign-in."}}
    ;
    try std.testing.expectError(error.AcpSignedOut, handleSendPromptLine(std.testing.allocator, TEST_HARNESS, expired, request, &state, null));
    try std.testing.expectEqualStrings("Vercel AI Gateway requires a new sign-in.", Capture.message[0..Capture.message_len]);
}

test "handleSendPromptLine ignores session history replay before prompt submission" {
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{
        .thread_id = "existing-session",
        .prompt = "continue",
    };
    const line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"existing-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"replayed history"}}}}
    ;

    try std.testing.expectEqual(
        SendLineAction.continue_reading,
        try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, line, request, &state, null),
    );
    try std.testing.expectEqual(@as(usize, 0), state.reply.items.len);

    state.prompt_submitted = true;
    try std.testing.expectEqual(
        SendLineAction.continue_reading,
        try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, line, request, &state, null),
    );
    try std.testing.expectEqualStrings("replayed history", state.reply.items);
}

test "handleSendPromptLine ignores non-permission ACP server request id collisions" {
    var state: SendPromptState = .{
        .capabilities = .{ .image = true },
        .prompt_submitted = true,
    };
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{
        .thread_id = "existing-session",
        .prompt = "continue",
    };
    const initialize_collision =
        \\{"jsonrpc":"2.0","id":1,"method":"fs/read_text_file","params":{"path":"/tmp/example"}}
    ;
    const session_collision =
        \\{"jsonrpc":"2.0","id":2,"method":"terminal/wait_for_exit","params":{"terminalId":"terminal-1"}}
    ;

    try std.testing.expectEqual(
        SendLineAction.continue_reading,
        try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, initialize_collision, request, &state, null),
    );
    try std.testing.expect(state.capabilities.image);
    try std.testing.expectEqual(
        SendLineAction.continue_reading,
        try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, session_collision, request, &state, null),
    );
    try std.testing.expect(state.session_id == null);
}

test "ACP permission decisions use kinds and never approve an unrecognized rejection" {
    var params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"options":[{"optionId":"opaque-always","kind":"allow_always"},{"optionId":"opaque-once","kind":"allow_once"},{"optionId":"opaque-reject","kind":"reject_once"}]}
    , .{});
    defer params.deinit();
    try std.testing.expectEqualStrings("opaque-once", permissionOptionId(params.value, .approve).?);
    try std.testing.expectEqualStrings("opaque-reject", permissionOptionId(params.value, .deny).?);
    var only_allow = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"options":[{"optionId":"allow-once"}]}
    , .{});
    defer only_allow.deinit();
    try std.testing.expect(permissionOptionId(only_allow.value, .deny) == null);
    const response = try makePermissionResponseAlloc(std.testing.allocator, .{ .integer = 3 }, null);
    defer std.testing.allocator.free(response);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"result":{"outcome":{"outcome":"cancelled"}}}
    , response);
}

test "ACP requests from another session are never approved automatically" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Person = struct {
        asked: usize = 0,
        from: provider_types.ApprovalOrigin = .chat,
        fn approve(context: ?*anyopaque, approval: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.asked += 1;
            self.from = approval.details.?.from;
            return .approve;
        }
    };
    const Case = struct {
        session: []const u8,
        /// The session the agent has named, null while it is being set up.
        own: ?[]const u8 = "own",
        thread_id: ?[]const u8 = null,
        policy: provider_types.ApprovalPolicy = .never,
        person: bool = true,
        /// Where the card says it comes from, null when nobody is asked.
        card: ?provider_types.ApprovalOrigin,
        approved: bool = true,
    };
    for ([_]Case{
        .{ .session = "\"sessionId\":\"own\",", .card = null },
        .{ .session = "\"sessionId\":\"own\",", .policy = .on_request, .card = .chat },
        .{ .session = "", .card = null },
        .{ .session = "\"sessionId\":null,", .card = null },
        .{ .session = "\"sessionId\":\"other\",", .card = .other_session },
        .{ .session = "\"sessionId\":\"other\",", .policy = .on_request, .card = .other_session },
        .{ .session = "\"sessionId\":7,", .card = .other_session },
        .{ .session = "\"sessionId\":\"other\",", .person = false, .card = null, .approved = false },
        .{ .session = "\"sessionId\":\"own\",", .own = null, .thread_id = "own", .card = null },
        .{ .session = "\"sessionId\":\"own\",", .own = null, .card = .other_session },
    }) |case| {
        errdefer std.debug.print("session={s} own={?s} policy={t} person={}\n", .{ case.session, case.own, case.policy, case.person });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var person: Person = .{};
        var state: SendPromptState = .{ .session_id = if (case.own) |own| try allocator.dupe(u8, own) else null };
        defer state.deinit(allocator);
        const line = try std.fmt.allocPrint(allocator,
            \\{{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{{{s}"toolCall":{{"toolCallId":"c1","title":"Run a command"}},"options":[{{"optionId":"yes","kind":"allow_once"}},{{"optionId":"no","kind":"reject_once"}}]}}}}
        , .{case.session});
        defer allocator.free(line);
        {
            const sent = try tmp.dir.createFile(std.testing.io, "sent", .{});
            defer sent.close(std.testing.io);
            try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(allocator, TEST_HARNESS, line, .{
                .prompt = "",
                .thread_id = case.thread_id,
                .approval_policy = case.policy,
                .stream_context = &person,
                .on_approval_request = if (case.person) Person.approve else null,
            }, &state, sent));
        }
        const answer = try tmp.dir.readFileAlloc(std.testing.io, "sent", allocator, .limited(4096));
        defer allocator.free(answer);
        try std.testing.expect(std.mem.indexOf(u8, answer, if (case.approved) "\"yes\"" else "\"no\"") != null);
        try std.testing.expectEqual(@as(usize, if (case.card == null) 0 else 1), person.asked);
        if (case.card) |from| try std.testing.expectEqual(from, person.from);
    }

    // A question always reaches the person; the card says where it comes from.
    for ([_]struct { []const u8, provider_types.ApprovalOrigin }{ .{ "own", .chat }, .{ "other", .other_session } }) |case| {
        var person: Person = .{};
        var state: SendPromptState = .{ .session_id = try allocator.dupe(u8, "own") };
        defer state.deinit(allocator);
        const line = try std.fmt.allocPrint(allocator,
            \\{{"jsonrpc":"2.0","id":9,"method":"elicitation/create","params":{{"sessionId":"{s}","message":"Proceed?"}}}}
        , .{case[0]});
        defer allocator.free(line);
        _ = try handleSendPromptLine(allocator, TEST_HARNESS, line, .{
            .prompt = "",
            .approval_policy = .never,
            .stream_context = &person,
            .on_approval_request = Person.approve,
        }, &state, null);
        try std.testing.expectEqual(1, person.asked);
        try std.testing.expectEqual(case[1], person.from);
    }
}

test "a slash command has the chat's access and says what it couldn't do" {
    const Agent = struct {
        asks: []const provider_types.ApprovalDetails = &.{},
        reply: anyerror![]const u8 = "All good.",
        full_access: bool = false,

        fn sendPrompt(self: *@This(), allocator: std.mem.Allocator, request: provider_types.SendPromptRequest) !provider_types.SendPromptResult {
            try std.testing.expectEqualStrings("/tidy now", request.prompt);
            self.full_access = shouldAutoApprovePermission(request);
            try std.testing.expectEqual(if (self.full_access) provider_types.SandboxMode.danger_full_access else .workspace_write, request.sandbox_mode.?);
            if (!self.full_access) for (self.asks) |details| {
                try std.testing.expectEqual(provider_types.ApprovalDecision.deny, request.on_approval_request.?(request.stream_context, .{ .call_id = "c", .details = details }));
            };
            const reply_text = try allocator.dupe(u8, try self.reply);
            errdefer allocator.free(reply_text);
            return .{ .thread_id = try allocator.dupe(u8, "s-1"), .reply_text = reply_text };
        }

        fn run(self: *@This(), supervised: bool) !provider_types.RunSlashCommandResult {
            return runSlashPrompt(self, std.testing.allocator, .{ .thread_id = "s-1", .command = .compact, .raw_text = "/tidy now", .args = "now", .supervised = supervised }, "Fake", "/tidy now", "Done.");
        }
    };
    const asked = " It needs your approval, and a slash command can't ask you. Ask for it in a normal message in this chat.";
    const F = struct {
        fn command(text: []const u8) provider_types.ApprovalDetails {
            return .{ .agent = "Fake", .kind = .command, .command = text };
        }
    };
    const question: provider_types.ApprovalDetails = .{ .agent = "Fake", .kind = .question, .says = "Which one?\n\nOption: a" };
    const file: provider_types.ApprovalDetails = .{ .agent = "Fake", .kind = .file_change, .files = &.{.{ .path = "c`d" }} };
    const foreign: provider_types.ApprovalDetails = .{ .agent = "Fake", .kind = .tool, .name = "files__run", .from = .other_session };
    const cases = [_]struct { agent: Agent, supervised: bool, notice: []const u8, body: []const u8 }{
        .{ .agent = .{ .asks = &.{F.command("touch a")} }, .supervised = false, .notice = "Fake ran /tidy.", .body = "All good." },
        .{ .agent = .{ .reply = " \n" }, .supervised = true, .notice = "Fake ran /tidy.", .body = "Done." },
        .{ .agent = .{ .asks = &.{ F.command("touch a\ntouch b"), file, foreign } }, .supervised = true, .notice = "Fake couldn't do everything in /tidy.", .body = "Fake couldn't do this: `touch a…`, change `c'd`, `files__run` (from another session)." ++ asked ++ "\n\nAll good." },
        .{ .agent = .{ .asks = &.{ question, question, .{ .agent = "Fake", .kind = .permissions } } }, .supervised = true, .notice = "Fake couldn't do everything in /tidy.", .body = "Fake couldn't do this: ask `Which one?`, get more access." ++ asked ++ "\n\nAll good." },
        .{ .agent = .{ .asks = &.{ F.command("1"), F.command("2"), F.command("3"), F.command("4"), F.command("5"), F.command("6"), F.command("7") }, .reply = error.AcpFailed }, .supervised = true, .notice = "Fake couldn't do everything in /tidy.", .body = "Fake couldn't do this: `1`, `2`, `3`, `4`, `5` and 2 more." ++ asked },
    };
    for (cases) |case| {
        var agent = case.agent;
        var result = try agent.run(case.supervised);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(!case.supervised, agent.full_access);
        try std.testing.expectEqualStrings("s-1", result.thread_id.?);
        try std.testing.expectEqualStrings("/tidy", result.transcript_title.?);
        try std.testing.expectEqualStrings(case.notice, result.notice.?);
        try std.testing.expectEqualStrings(case.body, result.transcript_body.?);
    }
    var failing: Agent = .{ .reply = error.AcpFailed };
    try std.testing.expectError(error.AcpFailed, failing.run(true));
}

test "ACP prompts preserve multiple images and reject unsupported attachments" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.png", .data = "first-image" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.png", .data = "second-image" });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const first = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "a.png" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "b.png" });
    defer allocator.free(second);
    const request: provider_types.SendPromptRequest = .{ .prompt = "Compare", .images = &.{ .{ .path = first }, .{ .path = second } } };
    const json = try makePromptRequestAlloc(allocator, 3, "session", request, true);
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const blocks = getObjectField(getObjectField(parsed.value, "params").?, "prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqualStrings("Zmlyc3QtaW1hZ2U=", getOptionalObjectString(blocks[1], "data").?);
    try std.testing.expectEqualStrings("c2Vjb25kLWltYWdl", getOptionalObjectString(blocks[2], "data").?);
    try std.testing.expectError(error.AcpAttachmentsUnsupported, makePromptRequestAlloc(allocator, 3, "session", request, false));

    // Text-only prompts never need image capability.
    const text_only = try makePromptRequestAlloc(allocator, 4, "session", .{ .prompt = "hello" }, false);
    defer allocator.free(text_only);
    var parsed_text = try std.json.parseFromSlice(std.json.Value, allocator, text_only, .{});
    defer parsed_text.deinit();
    const text_blocks = getObjectField(getObjectField(parsed_text.value, "params").?, "prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), text_blocks.len);
    try std.testing.expectEqualStrings("text", getOptionalObjectString(text_blocks[0], "type").?);
}

fn testWriteMeta(stringify: *std.json.Stringify) std.json.Stringify.Error!void {
    try stringify.write(.{ .fx = .{ .profileMcpServers = true } });
}

test "makeTurnSessionRequestAlloc picks new, resume, or load and gates HTTP MCP" {
    const allocator = std.testing.allocator;
    const mcp: McpHttpServer = .{ .url = "http://127.0.0.1:9/mcp", .authorization = "Bearer t", .client_name = "test" };

    const fresh = try makeTurnSessionRequestAlloc(allocator, 2, .{ .mcp_http = true }, .{ .cwd = "/w", .mcp_http = mcp, .meta = testWriteMeta });
    defer allocator.free(fresh);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "\"method\":\"session/new\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "\"sessionId\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "\"type\":\"http\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "\"_meta\":{\"fx\":{\"profileMcpServers\":true}}") != null);

    const resumed = try makeTurnSessionRequestAlloc(allocator, 2, .{ .resume_session = true }, .{ .cwd = "/w", .session_id = "s-1", .mcp_http = mcp });
    defer allocator.free(resumed);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "\"method\":\"session/resume\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "\"sessionId\":\"s-1\"") != null);
    // No mcpCapabilities.http: the server must not be sent.
    try std.testing.expect(std.mem.indexOf(u8, resumed, "\"mcpServers\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "_meta") == null);

    const loaded = try makeTurnSessionRequestAlloc(allocator, 2, .{}, .{ .cwd = "/w", .session_id = "s-1" });
    defer allocator.free(loaded);
    try std.testing.expect(std.mem.indexOf(u8, loaded, "\"method\":\"session/load\"") != null);
}

test "available_commands_update feeds the live slash catalog merged with static rows" {
    var state: SendPromptState = .{};
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{ .prompt = "hi" };
    const update =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"available_commands_update","availableCommands":[
        \\{"name":"compact","description":"Compress history"},
        \\{"name":"simplify","description":"Find low-info comments. (global)"},
        \\{"name":"deep-research","description":"Research","input":{"hint":"<query>"}},
        \\{"name":"bad name","description":"rejected"},{"description":"no name"}]}}}
    ;
    // Before the prompt is submitted the update is still recorded.
    try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(std.testing.allocator, .{
        .diagnostics_category = .fx_acp,
        .assistant_author = "FX",
        .permission_default_title = "Permission",
    }, update, request, &state, null));

    const static_rows = [_]provider_types.ProviderSlashCommand{.{
        .id = .compact,
        .name = "/compact",
        .summary = "Static compact.",
        .usage = "/compact",
        .requires_thread = true,
    }};
    const merged = try slashCommandsWithLiveAlloc(std.testing.allocator, .fx_acp, static_rows[0..]);
    defer freeSlashCommandList(std.testing.allocator, merged);
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqualStrings("/compact", merged[0].name);
    try std.testing.expectEqualStrings("Static compact.", merged[0].summary);
    try std.testing.expectEqualStrings("/simplify", merged[1].name);
    try std.testing.expectEqual(provider_types.ProviderSlashCommandId.custom, merged[1].id);
    try std.testing.expectEqualStrings("Find low-info comments. (global)", merged[1].summary);
    try std.testing.expectEqualStrings("/simplify", merged[1].usage);
    try std.testing.expectEqualStrings("/deep-research <query>", merged[2].usage);

    // Other harnesses are unaffected; providers without a live list keep
    // their static rows.
    const other = try slashCommandsWithLiveAlloc(std.testing.allocator, .custom_acp, static_rows[0..]);
    defer freeSlashCommandList(std.testing.allocator, other);
    try std.testing.expectEqual(@as(usize, 1), other.len);
    const plain = try slashCommandsWithLiveAlloc(std.testing.allocator, null, static_rows[0..]);
    defer freeSlashCommandList(std.testing.allocator, plain);
    try std.testing.expectEqual(@as(usize, 1), plain.len);

    // A later update replaces the list.
    var replaced = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"name":"loop","description":"Run on an interval"}]
    , .{});
    defer replaced.deinit();
    rememberAvailableCommands(.fx_acp, replaced.value);
    const latest = try slashCommandsWithLiveAlloc(std.testing.allocator, .fx_acp, &.{});
    defer freeSlashCommandList(std.testing.allocator, latest);
    try std.testing.expectEqual(@as(usize, 1), latest.len);
    try std.testing.expectEqualStrings("/loop", latest[0].name);
    var cleared = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "[]", .{});
    defer cleared.deinit();
    rememberAvailableCommands(.fx_acp, cleared.value);
}

test "live commands that run out of memory are freed once" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"name":"compact","description":"Shorten"},{"name":"loop","input":{"hint":"every"}}]
    , .{});
    defer parsed.deinit();
    var complete = false;
    var fail_index: usize = 0;
    while (!complete) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const commands = liveCommandsAlloc(failing.allocator(), parsed.value.array.items) catch continue;
        defer freeLiveCommands(failing.allocator(), commands);
        complete = !failing.has_induced_failure;
        if (complete) try std.testing.expectEqual(@as(usize, 2), commands.len);
    }
}

test "usage_update and prompt token counts do not emit a Usage transcript row" {
    const Capture = struct {
        count: usize = 0,
        fn onEvent(context: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            switch (event) {
                .message => self.count += 1,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{
        .prompt = "hi",
        .stream_context = &capture,
        .on_stream_event = Capture.onEvent,
    };
    const usage_update =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":11202,"size":1048576,"cost":{"amount":0.01,"currency":"USD"}}}}
    ;
    const done =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":11151,"outputTokens":51}}}
    ;
    try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, usage_update, request, &state, null));
    try std.testing.expectEqual(SendLineAction.prompt_done, try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, done, request, &state, null));
    try std.testing.expectEqual(@as(usize, 0), capture.count);
}

test "ACP usage_update.used never calls on_usage and unverified harnesses stay on usage_semantics .none" {
    try std.testing.expectEqual(UsageSemantics.none, TEST_HARNESS.usage_semantics);

    const UsageCapture = struct {
        usage_calls: usize = 0,
        input_tokens: i64 = 0,
        fn onUsage(context: ?*anyopaque, _: headless_provider_types.TurnUsage) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.usage_calls += 1;
        }
        fn onInputTokens(context: ?*anyopaque, tokens: i64) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.input_tokens = tokens;
        }
    };
    var capture: UsageCapture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(std.testing.allocator);
    const request = provider_types.SendPromptRequest{
        .prompt = "hi",
        .stream_context = &capture,
        .on_input_tokens = UsageCapture.onInputTokens,
        .on_usage = UsageCapture.onUsage,
    };

    const usage_update =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":11202,"size":1048576,"cost":{"amount":0.01,"currency":"USD"}}}}
    ;
    const done =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":11151,"outputTokens":51}}}
    ;
    // Even if a harness later opts into per_turn, `usage_update.used` is context occupancy and must NEVER call `on_usage`.
    var per_turn_harness = TEST_HARNESS;
    per_turn_harness.usage_semantics = .per_turn;
    try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(std.testing.allocator, per_turn_harness, usage_update, request, &state, null));
    try std.testing.expectEqual(@as(i64, 11202), capture.input_tokens);
    try std.testing.expectEqual(@as(usize, 0), capture.usage_calls);

    // Default `.none` harness never emits `on_usage` on prompt completion either.
    try std.testing.expectEqual(SendLineAction.prompt_done, try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, done, request, &state, null));
    try std.testing.expectEqual(@as(usize, 0), capture.usage_calls);
}

test "parseCapabilities and session setup gate additionalDirectories, close, and logout" {
    const allocator = std.testing.allocator;
    const init_json =
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true},"sessionCapabilities":{"resume":{},"close":{},"list":{},"additionalDirectories":{}},"auth":{"logout":{}}}}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, init_json, .{});
    defer parsed.deinit();
    const caps = parseCapabilities(parsed.value);
    try std.testing.expect(caps.image);
    try std.testing.expect(caps.resume_session);
    try std.testing.expect(caps.close_session);
    try std.testing.expect(caps.additional_directories);
    try std.testing.expect(caps.logout);

    const roots = [_][]const u8{ "/w", "/w/a", "/w/b", "/w/a", "" };
    const with_dirs = try makeTurnSessionRequestAlloc(allocator, 2, caps, .{
        .cwd = "/w",
        .session_id = "s-1",
        .additional_directories = &roots,
    });
    defer allocator.free(with_dirs);
    try std.testing.expect(std.mem.indexOf(u8, with_dirs, "\"additionalDirectories\":[\"/w/a\",\"/w/b\"]") != null);

    const without_cap = try makeTurnSessionRequestAlloc(allocator, 2, .{ .resume_session = true }, .{
        .cwd = "/w",
        .session_id = "s-1",
        .additional_directories = &roots,
    });
    defer allocator.free(without_cap);
    try std.testing.expect(std.mem.indexOf(u8, without_cap, "additionalDirectories") == null);

    const close_req = try makeSessionCloseRequestAlloc(allocator, 9, "s-1");
    defer allocator.free(close_req);
    try std.testing.expect(std.mem.indexOf(u8, close_req, "\"method\":\"session/close\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, close_req, "\"sessionId\":\"s-1\"") != null);

    const logout_req = try makeLogoutRequestAlloc(allocator, 10);
    defer allocator.free(logout_req);
    try std.testing.expect(std.mem.indexOf(u8, logout_req, "\"method\":\"auth/logout\"") != null);

    const auth_req = try makeAuthenticateRequestAlloc(allocator, 11, "oauth-personal");
    defer allocator.free(auth_req);
    try std.testing.expect(std.mem.indexOf(u8, auth_req, "\"method\":\"authenticate\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, auth_req, "\"methodId\":\"oauth-personal\"") != null);
}

test "live session_info_update, embedded resources, and elicitation forms" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        title: [64]u8 = undefined,
        title_len: usize = 0,
        fn onTitle(ctx: ?*anyopaque, title: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.title_len = @min(title.len, self.title.len);
            @memcpy(self.title[0..self.title_len], title[0..self.title_len]);
        }
        fn approve(_: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            return .approve;
        }
    };
    var capture: Capture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(allocator);
    const req = provider_types.SendPromptRequest{
        .prompt = "hi",
        .resources = &.{.{ .uri = "file:///w/a.zig", .mime_type = "text/plain", .text = "const x = 1;" }},
        .stream_context = &capture,
        .on_thread_title = Capture.onTitle,
        .on_approval_request = Capture.approve,
    };

    const title_line =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","title":"Refactored ACP"}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, title_line, req, &state, null);
    try std.testing.expectEqualStrings("Refactored ACP", capture.title[0..capture.title_len]);

    const prompt_with_res = try makePromptRequestWithCapabilitiesAlloc(allocator, 3, "s", req, .{ .embedded_context = true });
    defer allocator.free(prompt_with_res);
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_res, "\"type\":\"resource\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_with_res, "\"uri\":\"file:///w/a.zig\"") != null);

    var confirm_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"message":"Proceed?","requestedSchema":{"type":"object","properties":{}}}
    , .{});
    defer confirm_params.deinit();
    const confirm_resp = try elicitationResponseAlloc(allocator, TEST_HARNESS, .chat, .{ .integer = 40 }, confirm_params.value, req);
    defer allocator.free(confirm_resp);
    try std.testing.expect(std.mem.indexOf(u8, confirm_resp, "\"action\":\"accept\"") != null);

    var enum_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"message":"Pick mode","requestedSchema":{"type":"object","properties":{"mode":{"type":"string","enum":["fast","safe"]}}}}
    , .{});
    defer enum_params.deinit();
    const enum_resp = try elicitationResponseAlloc(allocator, TEST_HARNESS, .chat, .{ .integer = 41 }, enum_params.value, req);
    defer allocator.free(enum_resp);
    try std.testing.expect(std.mem.indexOf(u8, enum_resp, "\"mode\":\"fast\"") != null);

    var text_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"message":"Enter token","requestedSchema":{"type":"object","properties":{"token":{"type":"string"}}}}
    , .{});
    defer text_params.deinit();
    const text_resp = try elicitationResponseAlloc(allocator, TEST_HARNESS, .chat, .{ .integer = 42 }, text_params.value, req);
    defer allocator.free(text_resp);
    try std.testing.expect(std.mem.indexOf(u8, text_resp, "\"action\":\"decline\"") != null);
}

test "invoke_subagent maps to subagent kind with Role title and stream_thought_text emits thought output" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        kind: ?provider_types.ToolCallKind = null,
        title: [64]u8 = undefined,
        title_len: usize = 0,
        output: [128]u8 = undefined,
        output_len: usize = 0,
        fn onEvent(ctx: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .tool_call => |call| {
                    self.kind = call.kind;
                    self.title_len = @min(call.title.len, self.title.len);
                    @memcpy(self.title[0..self.title_len], call.title[0..self.title_len]);
                    if (call.output) |out| {
                        self.output_len = @min(out.len, self.output.len);
                        @memcpy(self.output[0..self.output_len], out[0..self.output_len]);
                    }
                },
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(allocator);
    const req = provider_types.SendPromptRequest{
        .prompt = "hi",
        .stream_context = &capture,
        .on_stream_event = Capture.onEvent,
    };
    const agy_harness: Harness = .{
        .diagnostics_category = .antigravity_acp,
        .assistant_author = "Antigravity",
        .permission_default_title = "Permission",
        .stream_thought_text = true,
    };

    const thought =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Checking ACP handlers..."}}}}
    ;
    _ = try handleSendPromptLine(allocator, agy_harness, thought, req, &state, null);
    try std.testing.expectEqual(provider_types.ToolCallKind.think, capture.kind.?);
    try std.testing.expectEqualStrings("Checking ACP handlers...", capture.output[0..capture.output_len]);

    const subagent =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"tc-1","title":"Run invoke_subagent","kind":"other","status":"in_progress","rawInput":{"Role":"Codebase Researcher","TypeName":"research"}}}}
    ;
    _ = try handleSendPromptLine(allocator, agy_harness, subagent, req, &state, null);
    try std.testing.expectEqual(provider_types.ToolCallKind.subagent, capture.kind.?);
    try std.testing.expectEqualStrings("Codebase Researcher", capture.title[0..capture.title_len]);
}

test "ACP v1 stop reasons, notices, recovery, fx toolCall meta, systemPrompt, and URL elicitation" {
    const allocator = std.testing.allocator;

    const init_line = try makeInitializeRequestAlloc(allocator, 1);
    defer allocator.free(init_line);
    try std.testing.expect(std.mem.indexOf(u8, init_line, "\"session\":{\"notices\":{}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_line, "\"elicitation\":{\"form\":{},\"url\":{}}") != null);

    const caps_json =
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{},"close":{},"systemPrompt":{}}}}}
    ;
    var parsed_caps = try std.json.parseFromSlice(std.json.Value, allocator, caps_json, .{});
    defer parsed_caps.deinit();
    const caps = parseCapabilities(parsed_caps.value);
    try std.testing.expect(caps.session_system_prompt);

    const new_with_sys = try makeTurnSessionRequestAlloc(allocator, 2, caps, .{
        .cwd = "/w",
        .system_prompt = "Workspace context",
    });
    defer allocator.free(new_with_sys);
    try std.testing.expect(std.mem.indexOf(u8, new_with_sys, "\"systemPrompt\":[{\"type\":\"text\",\"text\":\"Workspace context\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, new_with_sys, "\"systemPromptMode\":\"append\"") != null);

    // Resuming an existing session omits systemPrompt.
    const resume_no_sys = try makeTurnSessionRequestAlloc(allocator, 2, caps, .{
        .cwd = "/w",
        .session_id = "s-1",
        .system_prompt = "Workspace context",
    });
    defer allocator.free(resume_no_sys);
    try std.testing.expect(std.mem.indexOf(u8, resume_no_sys, "systemPrompt") == null);

    const Capture = struct {
        msg_count: usize = 0,
        last_title: [64]u8 = undefined,
        last_title_len: usize = 0,
        last_body: [256]u8 = undefined,
        last_body_len: usize = 0,
        tool_count: usize = 0,
        last_tool_kind: ?provider_types.ToolCallKind = null,
        last_tool_status: ?provider_types.ToolCallStatus = null,
        last_tool_title: [128]u8 = undefined,
        last_tool_title_len: usize = 0,

        fn onEvent(ctx: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .message => |msg| {
                    self.msg_count += 1;
                    self.last_title_len = @min(msg.title.len, self.last_title.len);
                    @memcpy(self.last_title[0..self.last_title_len], msg.title[0..self.last_title_len]);
                    self.last_body_len = @min(msg.body.len, self.last_body.len);
                    @memcpy(self.last_body[0..self.last_body_len], msg.body[0..self.last_body_len]);
                },
                .tool_call => |call| {
                    self.tool_count += 1;
                    self.last_tool_kind = call.kind;
                    self.last_tool_status = call.status;
                    self.last_tool_title_len = @min(call.title.len, self.last_tool_title.len);
                    @memcpy(self.last_tool_title[0..self.last_tool_title_len], call.title[0..self.last_tool_title_len]);
                },
                else => {},
            }
        }
        fn approve(_: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            return .approve;
        }
    };
    var capture: Capture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(allocator);
    const req = provider_types.SendPromptRequest{
        .prompt = "hi",
        .stream_context = &capture,
        .on_stream_event = Capture.onEvent,
        .on_approval_request = Capture.approve,
    };

    // ACP v1 notice update
    const notice =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"notice","severity":"warning","title":"Context compacted."}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, notice, req, &state, null);
    try std.testing.expectEqual(@as(usize, 1), capture.msg_count);
    try std.testing.expectEqualStrings("Agent warning", capture.last_title[0..capture.last_title_len]);
    try std.testing.expectEqualStrings("Context compacted.", capture.last_body[0..capture.last_body_len]);

    // Live modelResponseRecovery opens and closes an in-place row
    const retrying =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","_meta":{"fx":{"modelResponseRecovery":{"state":"waiting","attempt":2,"message":"Rate limited · retrying in 4s"}}}}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, retrying, req, &state, null);
    try std.testing.expect(state.recovery_active);
    try std.testing.expectEqual(provider_types.ToolCallStatus.in_progress, capture.last_tool_status.?);

    const recovered =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","_meta":{"fx":{"modelResponseRecovery":null}}}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, recovered, req, &state, null);
    try std.testing.expect(!state.recovery_active);
    try std.testing.expectEqual(provider_types.ToolCallStatus.completed, capture.last_tool_status.?);

    // Internal fx tool calls and their follow-up updates are suppressed
    const tools_before = capture.tool_count;
    const internal_start =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"tb-1","title":"Searching skills","kind":"other","status":"pending","_meta":{"fx":{"toolCall":{"internal":true}}}}}}
    ;
    const internal_done =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"tb-1","status":"completed"}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, internal_start, req, &state, null);
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, internal_done, req, &state, null);
    try std.testing.expectEqual(tools_before, capture.tool_count);
    try std.testing.expectEqual(@as(usize, 0), state.internal_tool_call_ids.items.len);

    // External MCP tool call metadata sets .mcp kind and clean title
    const mcp_call =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"m-1","title":"Search docs","kind":"other","status":"pending","_meta":{"fx":{"toolCall":{"internal":false,"mcp":{"server":"linear","tool":"search"}}}}}}}
    ;
    _ = try handleSendPromptLine(allocator, TEST_HARNESS, mcp_call, req, &state, null);
    try std.testing.expectEqual(provider_types.ToolCallKind.mcp, capture.last_tool_kind.?);
    try std.testing.expectEqualStrings("MCP: Search docs (linear)", capture.last_tool_title[0..capture.last_tool_title_len]);

    // ACP v1 "refusal" fails with AcpRefused; "max_tokens" emits a Stopped notice
    const refusal =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"refusal"}}
    ;
    try std.testing.expectError(error.AcpRefused, handleSendPromptLine(allocator, TEST_HARNESS, refusal, req, &state, null));

    const max_tokens =
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"max_tokens"}}
    ;
    try std.testing.expectEqual(SendLineAction.prompt_done, try handleSendPromptLine(allocator, TEST_HARNESS, max_tokens, req, &state, null));
    try std.testing.expectEqualStrings("Stopped", capture.last_title[0..capture.last_title_len]);

    // URL elicitation accepts safe https URLs and declines non-http(s) schemes
    var safe_url = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"mode":"url","message":"Sign in to Linear","url":"https://linear.app/oauth/authorize"}
    , .{});
    defer safe_url.deinit();
    const safe_resp = try elicitationResponseAlloc(allocator, TEST_HARNESS, .chat, .{ .integer = 50 }, safe_url.value, req);
    defer allocator.free(safe_resp);
    try std.testing.expect(std.mem.indexOf(u8, safe_resp, "\"action\":\"accept\"") != null);

    var bad_url = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"mode":"url","message":"Bad link","url":"javascript:alert(1)"}
    , .{});
    defer bad_url.deinit();
    const bad_resp = try elicitationResponseAlloc(allocator, TEST_HARNESS, .chat, .{ .integer = 51 }, bad_url.value, req);
    defer allocator.free(bad_resp);
    try std.testing.expect(std.mem.indexOf(u8, bad_resp, "\"action\":\"decline\"") != null);
}

test "ACP parses fork capability, builds session/fork, and reports inputTokens" {
    const allocator = std.testing.allocator;
    var init_parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"sessionCapabilities":{"resume":{},"close":{},"fork":{}}}}}
    , .{});
    defer init_parsed.deinit();
    const caps = parseCapabilities(init_parsed.value);
    try std.testing.expect(caps.fork_session);

    const fork_req = try makeSessionForkRequestAlloc(allocator, 2, "sess-1", "/tmp/work");
    defer allocator.free(fork_req);
    try std.testing.expect(std.mem.indexOf(u8, fork_req, "\"method\":\"session/fork\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fork_req, "\"sessionId\":\"sess-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fork_req, "\"cwd\":\"/tmp/work\"") != null);

    const Capture = struct {
        tokens: [4]i64 = @splat(0),
        len: usize = 0,
        fn onTokens(ctx: ?*anyopaque, count: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.len < self.tokens.len) {
                self.tokens[self.len] = count;
                self.len += 1;
            }
        }
    };
    var capture: Capture = .{};
    var state: SendPromptState = .{ .prompt_submitted = true };
    defer state.deinit(allocator);
    const req = provider_types.SendPromptRequest{
        .prompt = "hi",
        .stream_context = &capture,
        .on_input_tokens = Capture.onTokens,
    };

    // Zero used is ignored; positive used from agy usage_update is reported.
    _ = try handleSendPromptLine(allocator, TEST_HARNESS,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":0,"size":1048576}}}
    , req, &state, null);
    _ = try handleSendPromptLine(allocator, TEST_HARNESS,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":11674,"size":1048576}}}
    , req, &state, null);
    // agy session/prompt result.usage.inputTokens
    _ = try handleSendPromptLine(allocator, TEST_HARNESS,
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":11650,"outputTokens":24}}}
    , req, &state, null);
    // grok session/prompt result._meta.inputTokens
    _ = try handleSendPromptLine(allocator, TEST_HARNESS,
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","_meta":{"inputTokens":19244}}}
    , req, &state, null);

    try std.testing.expectEqual(@as(usize, 3), capture.len);
    try std.testing.expectEqual(@as(i64, 11674), capture.tokens[0]);
    try std.testing.expectEqual(@as(i64, 11650), capture.tokens[1]);
    try std.testing.expectEqual(@as(i64, 19244), capture.tokens[2]);
}

/// Test agent that streams "partial" for each prompt and then runs `ending`.
pub fn writeTestAgentAlloc(allocator: std.mem.Allocator, dir: std.Io.Dir, comptime ending: []const u8) ![]u8 {
    const script =
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed 's/.*"id":\([0-9]*\).*/\1/')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[{"id":"cached_token","name":"x"}]}}\n' "$id" ;;
        \\    *'"method":"session/new"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-1"}}\n' "$id" ;;
        \\    *'"method":"session/prompt"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"partial"}}}}'
        \\      
    ++ ending ++
        \\ ;;
        \\    *'"id":'*) printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    ;
    return writeTestScriptAlloc(allocator, dir, script);
}

/// Writes `script` as an executable test agent and returns its path.
pub fn writeTestScriptAlloc(allocator: std.mem.Allocator, dir: std.Io.Dir, script: []const u8) ![]u8 {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "test-agent", .data = script });
    const dir_path = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir_path);
    const path = try std.fs.path.joinZ(allocator, &.{ dir_path, "test-agent" });
    defer allocator.free(path);
    if (std.c.chmod(path, 0o755) != 0) return error.ChmodFailed;
    return try allocator.dupe(u8, path);
}

/// A killed agent fails the turn; one that answers the prompt completes it.
/// `Send.run` sends one prompt through the provider under test.
pub fn expectAgentExitFailsTurn(comptime Send: type) !void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    inline for (.{ "kill -9 $$", "printf '{\"jsonrpc\":\"2.0\",\"id\":%s,\"result\":{\"stopReason\":\"end_turn\"}}\\n' \"$id\"" }, .{ false, true }) |ending, completes| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const executable = try writeTestAgentAlloc(allocator, tmp.dir, ending);
        defer allocator.free(executable);
        const result = Send.run(allocator, executable, std.fs.path.dirname(executable).?);
        if (completes) {
            const reply = try result;
            defer allocator.free(reply.thread_id);
            defer allocator.free(reply.reply_text);
            try std.testing.expectEqualStrings("partial", reply.reply_text);
        } else {
            try std.testing.expectError(error.AcpAgentExited, result);
        }
    }
}

/// Runs permission-choice cases through a provider's real `sendPrompt` path
/// (`Send.run`) and verifies Allow/Decline only use explicit one-time choices.
pub fn expectPermissionChoicesOnceOnly(comptime Send: type, agent_name: []const u8) !void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Capture = struct {
        decision: provider_types.ApprovalDecision,
        asked: usize = 0,
        saw_no_once_note: bool = false,
        last_title: [64]u8 = undefined,
        last_title_len: usize = 0,
        last_body: [512]u8 = undefined,
        last_body_len: usize = 0,
        messages: usize = 0,

        fn onApproval(context: ?*anyopaque, approval: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.asked += 1;
            if (approval.details) |details| {
                for (details.notes) |note| {
                    if (std.mem.eql(u8, note, NO_ONCE_CARD_NOTE)) self.saw_no_once_note = true;
                }
            }
            return self.decision;
        }

        fn onEvent(context: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event != .message) return;
            self.messages += 1;
            self.last_title_len = @min(event.message.title.len, self.last_title.len);
            @memcpy(self.last_title[0..self.last_title_len], event.message.title[0..self.last_title_len]);
            self.last_body_len = @min(event.message.body.len, self.last_body.len);
            @memcpy(self.last_body[0..self.last_body_len], event.message.body[0..self.last_body_len]);
        }
    };
    const Case = struct {
        name: []const u8,
        options: []const u8,
        decision: provider_types.ApprovalDecision,
        policy: provider_types.ApprovalPolicy = .on_request,
        expected_outcome: []const u8,
        expected_option: ?[]const u8 = null,
        expect_notice_contains: ?[]const u8 = null,
        expect_card_note: bool = false,
    };
    const for_good_notice = try std.fmt.allocPrint(allocator, "{s} only offered to allow this for good, so Verde didn't allow it. Nothing was run.", .{agent_name});
    defer allocator.free(for_good_notice);
    const no_once_notice = try std.fmt.allocPrint(allocator, "{s} didn't offer to allow this just once, so Verde didn't allow it. Nothing was run.", .{agent_name});
    defer allocator.free(no_once_notice);

    const cases = [_]Case{
        .{
            .name = "once_and_always_allow",
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"once\",\"kind\":\"allow_once\"},{\"optionId\":\"no_once\",\"kind\":\"reject_once\"}]",
            .decision = .approve,
            .expected_outcome = "selected",
            .expected_option = "once",
        },
        .{
            .name = "once_and_always_deny",
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"once\",\"kind\":\"allow_once\"},{\"optionId\":\"no_always\",\"kind\":\"reject_always\"},{\"optionId\":\"no_once\",\"kind\":\"reject_once\"}]",
            .decision = .deny,
            .expected_outcome = "selected",
            .expected_option = "no_once",
        },
        .{
            .name = "only_always_with_reject_once",
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"no_once\",\"kind\":\"reject_once\"}]",
            .decision = .approve,
            .expected_outcome = "selected",
            .expected_option = "no_once",
            .expect_notice_contains = for_good_notice,
            .expect_card_note = true,
        },
        .{
            .name = "only_always_alone",
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"}]",
            .decision = .approve,
            .expected_outcome = "cancelled",
            .expect_notice_contains = for_good_notice,
            .expect_card_note = true,
        },
        .{
            .name = "only_reject_always",
            .options = "[{\"optionId\":\"once\",\"kind\":\"allow_once\"},{\"optionId\":\"no_always\",\"kind\":\"reject_always\"}]",
            .decision = .deny,
            .expected_outcome = "cancelled",
        },
        .{
            .name = "empty_options_allow",
            .options = "[]",
            .decision = .approve,
            .expected_outcome = "cancelled",
            .expect_notice_contains = no_once_notice,
            .expect_card_note = true,
        },
        .{
            .name = "unknown_kinds_and_missing_kind",
            .options = "[{\"optionId\":\"allow_once\"},{\"optionId\":\"sess\",\"kind\":\"allow_session\"},{\"optionId\":\"reject_once\"}]",
            .decision = .approve,
            .expected_outcome = "cancelled",
            .expect_notice_contains = no_once_notice,
            .expect_card_note = true,
        },
        .{
            .name = "id_and_label_say_once_kind_says_always",
            .options = "[{\"optionId\":\"allow_once\",\"name\":\"Allow once\",\"label\":\"once\",\"kind\":\"allow_always\"},{\"optionId\":\"reject_once\",\"name\":\"Reject once\",\"label\":\"once\",\"kind\":\"reject_always\"}]",
            .decision = .approve,
            .expected_outcome = "cancelled",
            .expect_notice_contains = for_good_notice,
            .expect_card_note = true,
        },
        .{
            .name = "deny_id_and_label_say_once_kind_says_reject_always",
            .options = "[{\"optionId\":\"reject_once\",\"name\":\"Reject once\",\"label\":\"once\",\"kind\":\"reject_always\"}]",
            .decision = .deny,
            .expected_outcome = "cancelled",
            .expect_card_note = true,
        },
    };

    const script =
        \\#!/bin/sh
        \\options=$(cat "$0.options")
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed 's/.*"id":\([0-9]*\).*/\1/')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[{"id":"cached_token","name":"x"}]}}\n' "$id" ;;
        \\    *'"method":"session/new"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-1"}}\n' "$id" ;;
        \\    *'"method":"session/prompt"'*)
        \\      printf '{"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{"sessionId":"sess-1","toolCall":{"toolCallId":"c1","title":"Run ls","kind":"execute","rawInput":{"command":"ls"}},"options":%s}}\n' "$options"
        \\      IFS= read -r answer || exit 0
        \\      printf '%s\n' "$answer" > "$0.answer"
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id" ;;
        \\    *'"id":'*) printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id" ;;
        \\  esac
        \\done
        \\
    ;

    for (cases) |case| {
        errdefer std.debug.print("provider={s} case={s}\n", .{ agent_name, case.name });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const executable = try writeTestScriptAlloc(allocator, tmp.dir, script);
        defer allocator.free(executable);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "test-agent.options", .data = case.options });
        var capture: Capture = .{ .decision = case.decision };
        const reply = try Send.run(allocator, executable, std.fs.path.dirname(executable).?, .{
            .prompt = "hi",
            .approval_policy = case.policy,
            .stream_context = &capture,
            .on_approval_request = Capture.onApproval,
            .on_stream_event = Capture.onEvent,
        });
        defer allocator.free(reply.thread_id);
        defer allocator.free(reply.reply_text);
        const answer_text = try tmp.dir.readFileAlloc(std.testing.io, "test-agent.answer", allocator, .limited(4096));
        defer allocator.free(answer_text);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, answer_text, " \t\r\n"), .{});
        defer parsed.deinit();
        const result = getObjectField(parsed.value, "result") orelse return error.TestUnexpectedResult;
        const outcome = getObjectField(result, "outcome") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.expected_outcome, getOptionalObjectString(outcome, "outcome") orelse "");
        if (case.expected_option) |expected_id| {
            try std.testing.expectEqualStrings(expected_id, getOptionalObjectString(outcome, "optionId") orelse "");
        } else {
            try std.testing.expect(getOptionalObjectString(outcome, "optionId") == null);
        }
        if (case.expect_notice_contains) |expected_notice| {
            try std.testing.expectEqual(@as(usize, 1), capture.messages);
            try std.testing.expectEqualStrings(expected_notice, capture.last_body[0..capture.last_body_len]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), capture.messages);
        }
        try std.testing.expectEqual(case.expect_card_note, capture.saw_no_once_note);
    }
}

test "ACP permissionOptionId accepts only explicit once kinds" {
    const Case = struct {
        json: []const u8,
        approve: ?[]const u8,
        deny: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .json = "{\"options\":[{\"optionId\":\"a-always\",\"kind\":\"allow_always\"},{\"optionId\":\"a-once\",\"kind\":\"allow_once\"},{\"optionId\":\"r-always\",\"kind\":\"reject_always\"},{\"optionId\":\"r-once\",\"kind\":\"reject_once\"}]}",
            .approve = "a-once",
            .deny = "r-once",
        },
        .{
            .json = "{\"options\":[{\"optionId\":\"a-always\",\"kind\":\"allow_always\"}]}",
            .approve = null,
            .deny = null,
        },
        .{
            .json = "{\"options\":[{\"optionId\":\"r-always\",\"kind\":\"reject_always\"}]}",
            .approve = null,
            .deny = null,
        },
        .{
            .json = "{\"options\":[]}",
            .approve = null,
            .deny = null,
        },
        .{
            .json = "{\"options\":[{\"optionId\":\"allow_once\"},{\"optionId\":\"allow-once\"},{\"optionId\":\"reject_once\"},{\"optionId\":\"reject-once\"}]}",
            .approve = null,
            .deny = null,
        },
        .{
            .json = "{\"options\":[{\"optionId\":\"s\",\"kind\":\"allow_session\"},{\"optionId\":\"u\",\"kind\":\"custom\"},{\"optionId\":\"d\",\"kind\":\"reject_session\"},{\"optionId\":\"e\",\"kind\":\"\"}]}",
            .approve = null,
            .deny = null,
        },
        .{
            .json = "{\"options\":[{\"optionId\":\"allow_once\",\"id\":\"allow_once\",\"name\":\"Allow once\",\"label\":\"once\",\"kind\":\"allow_always\"},{\"optionId\":\"reject_once\",\"id\":\"reject_once\",\"name\":\"Reject once\",\"label\":\"once\",\"kind\":\"reject_always\"}]}",
            .approve = null,
            .deny = null,
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        if (case.approve) |expected| {
            try std.testing.expectEqualStrings(expected, permissionOptionId(parsed.value, .approve).?);
        } else {
            try std.testing.expect(permissionOptionId(parsed.value, .approve) == null);
        }
        if (case.deny) |expected| {
            try std.testing.expectEqualStrings(expected, permissionOptionId(parsed.value, .deny).?);
        } else {
            try std.testing.expect(permissionOptionId(parsed.value, .deny) == null);
        }
    }
}

test "ACP permission refusal explains why, protects full access, and honors stopped turns" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Context = struct {
        decision: provider_types.ApprovalDecision = .approve,
        stop_before: bool = false,
        stop_during: bool = false,
        stopped: bool = false,
        asked: usize = 0,
        messages: usize = 0,
        last_body: [512]u8 = undefined,
        last_body_len: usize = 0,

        fn onApproval(ctx: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.asked += 1;
            if (self.stop_during) {
                self.stopped = true;
                return .deny;
            }
            return self.decision;
        }

        fn onShouldStop(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.stop_before or self.stopped;
        }

        fn onEvent(ctx: ?*anyopaque, event: provider_types.StreamEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event != .message) return;
            self.messages += 1;
            self.last_body_len = @min(event.message.body.len, self.last_body.len);
            @memcpy(self.last_body[0..self.last_body_len], event.message.body[0..self.last_body_len]);
        }
    };
    const harness: Harness = .{
        .diagnostics_category = .cursor_acp,
        .assistant_author = "Cursor",
        .permission_default_title = "Cursor permission request",
    };

    // Full access with allow_once still approves once; without allow_once it refuses and explains why.
    const full_cases = [_]struct {
        options: []const u8,
        expected_answer: []const u8,
        expected_notice: ?[]const u8,
    }{
        .{
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"once\",\"kind\":\"allow_once\"}]",
            .expected_answer = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"once\"}}}\n",
            .expected_notice = null,
        },
        .{
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"},{\"optionId\":\"no\",\"kind\":\"reject_once\"}]",
            .expected_answer = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"no\"}}}\n",
            .expected_notice = "Cursor only offered to allow this for good, so Verde didn't allow it. Nothing was run.",
        },
        .{
            .options = "[{\"optionId\":\"always\",\"kind\":\"allow_always\"}]",
            .expected_answer = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n",
            .expected_notice = "Cursor only offered to allow this for good, so Verde didn't allow it. Nothing was run.",
        },
    };
    for (full_cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var ctx: Context = .{};
        var state: SendPromptState = .{ .session_id = try allocator.dupe(u8, "own") };
        defer state.deinit(allocator);
        const line = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":\"own\",\"toolCall\":{{\"toolCallId\":\"c1\",\"title\":\"Run ls\"}},\"options\":{s}}}}}", .{case.options});
        defer allocator.free(line);
        {
            const sent = try tmp.dir.createFile(std.testing.io, "sent", .{});
            defer sent.close(std.testing.io);
            try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(allocator, harness, line, .{
                .prompt = "",
                .approval_policy = .never,
                .stream_context = &ctx,
                .on_stream_event = Context.onEvent,
                .on_should_stop = Context.onShouldStop,
            }, &state, sent));
        }
        const answer = try tmp.dir.readFileAlloc(std.testing.io, "sent", allocator, .limited(4096));
        defer allocator.free(answer);
        try std.testing.expectEqualStrings(case.expected_answer, answer);
        try std.testing.expectEqual(@as(usize, 0), ctx.asked);
        if (case.expected_notice) |expected| {
            try std.testing.expectEqual(@as(usize, 1), ctx.messages);
            try std.testing.expectEqualStrings(expected, ctx.last_body[0..ctx.last_body_len]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), ctx.messages);
        }
    }

    // Stopped turns cancel without approving, asking (when already stopped), or storing a rejection.
    const stop_cases = [_]struct {
        policy: provider_types.ApprovalPolicy,
        stop_before: bool,
        stop_during: bool,
        expected_asked: usize,
    }{
        .{ .policy = .never, .stop_before = true, .stop_during = false, .expected_asked = 0 },
        .{ .policy = .on_request, .stop_before = true, .stop_during = false, .expected_asked = 0 },
        .{ .policy = .on_request, .stop_before = false, .stop_during = true, .expected_asked = 1 },
    };
    for (stop_cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var ctx: Context = .{ .stop_before = case.stop_before, .stop_during = case.stop_during };
        var state: SendPromptState = .{ .session_id = try allocator.dupe(u8, "own") };
        defer state.deinit(allocator);
        const line = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"own\",\"toolCall\":{\"toolCallId\":\"c1\",\"title\":\"Run ls\"},\"options\":[{\"optionId\":\"yes\",\"kind\":\"allow_once\"},{\"optionId\":\"no\",\"kind\":\"reject_once\"}]}}";
        {
            const sent = try tmp.dir.createFile(std.testing.io, "sent", .{});
            defer sent.close(std.testing.io);
            try std.testing.expectEqual(SendLineAction.continue_reading, try handleSendPromptLine(allocator, harness, line, .{
                .prompt = "",
                .approval_policy = case.policy,
                .stream_context = &ctx,
                .on_approval_request = Context.onApproval,
                .on_stream_event = Context.onEvent,
                .on_should_stop = Context.onShouldStop,
            }, &state, sent));
        }
        const answer = try tmp.dir.readFileAlloc(std.testing.io, "sent", allocator, .limited(4096));
        defer allocator.free(answer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", answer);
        try std.testing.expectEqual(case.expected_asked, ctx.asked);
        try std.testing.expectEqual(@as(usize, 0), ctx.messages);
    }
}

test "the running turn's key is one more header, only where the provider set it" {
    const allocator = std.testing.allocator;
    const provider_mcp = @import("mcp.zig");
    const key: @import("../daemon/chat_keys.zig").Key = @splat('k');
    const server: McpHttpServer = .{ .url = "http://127.0.0.1:1/mcp", .authorization = "Bearer x", .client_name = "grok" };
    var keyed = server;
    keyed.chat_key = &key;
    // Set for the turn, yet a session the provider opens for anything else
    // must not carry it.
    provider_mcp.setTurnChatKey(&key);
    defer provider_mcp.setTurnChatKey(null);
    const with = ",{\"name\":\"X-Verde-Chat-Key\",\"value\":\"" ++ comptime @as([key.len]u8, @splat('k')) ++ "\"}";
    const plain = [_][]u8{
        try makeSessionNewRequestWithHttpMcpAlloc(allocator, 1, "/tmp", server),
        try makeSessionLoadRequestWithHttpMcpAlloc(allocator, 1, "s", "/tmp", server),
    };
    defer for (plain) |raw| allocator.free(raw);
    const proven = [_][]u8{
        try makeSessionNewRequestWithHttpMcpAlloc(allocator, 1, "/tmp", keyed),
        try makeSessionLoadRequestWithHttpMcpAlloc(allocator, 1, "s", "/tmp", keyed),
    };
    defer for (proven) |raw| allocator.free(raw);
    for (plain, proven) |before, after| {
        try std.testing.expect(std.mem.indexOf(u8, before, "Chat-Key") == null);
        const at = std.mem.indexOf(u8, after, with) orelse return error.TestExpectedKey;
        const without = try std.mem.concat(allocator, u8, &.{ after[0..at], after[at + with.len ..] });
        defer allocator.free(without);
        try std.testing.expectEqualStrings(before, without);
    }
    // The number of the run is there without a key too.
    const number: agent_runs.Number = (agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef").*;
    agent_runs.current = number;
    defer agent_runs.current = null;
    const numbered = try makeSessionNewRequestWithHttpMcpAlloc(allocator, 1, "/tmp", server);
    defer allocator.free(numbered);
    try std.testing.expect(std.mem.indexOf(u8, numbered, "{\"name\":\"X-Verde-Agent-Run\",\"value\":\"" ++ agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef\"}") != null);
}

test "an announced edit counts as a change only once its call completed" {
    const Case = struct { updates: []const []const u8, diffs: usize };
    const announced = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"e\",\"title\":\"Edit a.txt\",\"kind\":\"edit\",\"status\":\"pending\",\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\",\"oldText\":\"a\\n\",\"newText\":\"b\\n\"}]}";
    const completed = "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"e\",\"status\":\"completed\"}";
    const failed = "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"e\",\"status\":\"failed\"}";
    const late = "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"e\",\"content\":[{\"type\":\"diff\",\"path\":\"a.txt\",\"oldText\":\"a\\n\",\"newText\":\"b\\n\"}]}";
    for ([_]Case{
        .{ .updates = &.{announced}, .diffs = 0 },
        .{ .updates = &.{ announced, failed }, .diffs = 0 },
        .{ .updates = &.{ announced, failed, completed }, .diffs = 0 },
        .{ .updates = &.{ announced, completed }, .diffs = 1 },
        .{ .updates = &.{ late, completed }, .diffs = 1 },
        .{ .updates = &.{ completed, late }, .diffs = 1 },
    }) |case| {
        var capture: TestDiffCapture = .{};
        var state: SendPromptState = .{ .prompt_submitted = true };
        defer state.deinit(std.testing.allocator);
        const request: provider_types.SendPromptRequest = .{ .prompt = "hi", .stream_context = &capture, .on_stream_event = TestDiffCapture.handle };
        for (case.updates) |update| {
            const line = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"s\",\"update\":{s}}}}}", .{update});
            defer std.testing.allocator.free(line);
            _ = try handleSendPromptLine(std.testing.allocator, TEST_HARNESS, line, request, &state, null);
        }
        try std.testing.expectEqual(case.diffs, capture.count);
    }
}

test "an ACP approval names the call it decides about" {
    const Person = struct {
        id: [16]u8 = undefined,
        len: usize = 0,
        kind: ?provider_types.ToolCallKind = null,
        asked: usize = 0,
        fn decide(context: ?*anyopaque, asked: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.asked += 1;
            const tool = asked.tool orelse return .deny;
            self.len = tool.call_id.len;
            @memcpy(self.id[0..self.len], tool.call_id);
            self.kind = tool.kind;
            return .deny;
        }
    };
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"id":7,"method":"session/request_permission","params":{"toolCall":{"toolCallId":"call-9","title":"rm a","kind":"execute","rawInput":{"command":"rm a"}},"options":[]}}
    , .{});
    defer parsed.deinit();
    var person: Person = .{};
    try handlePermissionRequest(std.testing.allocator, TEST_HARNESS, parsed.value, .{ .prompt = "hi", .approval_policy = .on_request, .stream_context = &person, .on_approval_request = Person.decide }, null, null);
    try std.testing.expectEqualStrings("call-9", person.id[0..person.len]);
    try std.testing.expectEqual(provider_types.ToolCallKind.execute, person.kind.?);
    // One from another session asks the person, but isn't a call of this chat.
    var other = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"id":8,"method":"session/request_permission","params":{"sessionId":"other","toolCall":{"toolCallId":"call-9","title":"rm a","kind":"execute","rawInput":{"command":"rm a"}},"options":[]}}
    , .{});
    defer other.deinit();
    var outside: Person = .{};
    try handlePermissionRequest(std.testing.allocator, TEST_HARNESS, other.value, .{ .prompt = "hi", .approval_policy = .on_request, .stream_context = &outside, .on_approval_request = Person.decide }, "own", null);
    try std.testing.expect(outside.asked == 1 and outside.kind == null);
}

test "elicitationResponseAlloc frees buffer on cancel and enum decline" {
    const State = struct {
        stop_after_prompt: bool = false,
        stopped: bool = false,

        fn decide(context: ?*anyopaque, _: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.stop_after_prompt) self.stopped = true;
            return .deny;
        }

        fn shouldStop(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.stopped;
        }
    };

    const allocator = std.testing.allocator;
    var enum_parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"message":"Pick one","requestedSchema":{"properties":{"choice":{"type":"string","enum":["a","b"]}}}}
    , .{});
    defer enum_parsed.deinit();

    var decline_state: State = .{};
    const declined = try elicitationResponseAlloc(
        allocator,
        TEST_HARNESS,
        .chat,
        .{ .integer = 11 },
        enum_parsed.value,
        .{
            .prompt = "hi",
            .approval_policy = .on_request,
            .stream_context = &decline_state,
            .on_approval_request = State.decide,
            .on_should_stop = State.shouldStop,
        },
    );
    defer allocator.free(declined);
    try std.testing.expect(std.mem.indexOf(u8, declined, "\"action\":\"decline\"") != null);

    var cancel_state: State = .{ .stop_after_prompt = true };
    const cancelled = try elicitationResponseAlloc(
        allocator,
        TEST_HARNESS,
        .chat,
        .{ .integer = 12 },
        enum_parsed.value,
        .{
            .prompt = "hi",
            .approval_policy = .on_request,
            .stream_context = &cancel_state,
            .on_approval_request = State.decide,
            .on_should_stop = State.shouldStop,
        },
    );
    defer allocator.free(cancelled);
    try std.testing.expect(std.mem.indexOf(u8, cancelled, "\"action\":\"cancel\"") != null);
}

const PermissionTestPerson = struct {
    decision: provider_types.ApprovalDecision,
    asked: usize = 0,
    noted: usize = 0,

    fn decide(context: ?*anyopaque, asked: provider_types.ApprovalRequest) provider_types.ApprovalDecision {
        const self: *PermissionTestPerson = @ptrCast(@alignCast(context.?));
        self.asked += 1;
        if (asked.details) |details| for (details.notes) |item| {
            if (std.mem.eql(u8, item, NO_ONCE_CARD_NOTE)) self.noted += 1;
        };
        return self.decision;
    }
};

fn permissionTestAnswersAlloc(lines: []const []const u8, policy: provider_types.ApprovalPolicy, person: *PermissionTestPerson) ![]u8 {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: SendPromptState = .{ .session_id = try allocator.dupe(u8, "own") };
    defer state.deinit(allocator);
    {
        const sent = try tmp.dir.createFile(std.testing.io, "sent", .{});
        defer sent.close(std.testing.io);
        for (lines) |line| _ = handleSendPromptLine(allocator, TEST_HARNESS, line, .{
            .prompt = "",
            .approval_policy = policy,
            .stream_context = person,
            .on_approval_request = PermissionTestPerson.decide,
        }, &state, sent) catch {};
    }
    return tmp.dir.readFileAlloc(std.testing.io, "sent", allocator, .limited(16 * 1024));
}

fn permissionTestLine(comptime id: []const u8, comptime options: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"own\",\"toolCall\":{\"toolCallId\":\"c1\",\"title\":\"Run ls\"},\"options\":" ++ options ++ "}}";
}

test "ACP duplicate option ids are rejected for allow, decline, and full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Case = struct {
        options: []const u8,
        decision: provider_types.ApprovalDecision,
        policy: provider_types.ApprovalPolicy,
        expected_noted: usize,
    };
    inline for ([_]Case{
        .{ .options = "[{\"optionId\":\"x\",\"kind\":\"allow_once\"},{\"optionId\":\"x\",\"kind\":\"allow_always\"}]", .decision = .approve, .policy = .on_request, .expected_noted = 1 },
        .{ .options = "[{\"optionId\":\"x\",\"kind\":\"allow_always\"},{\"optionId\":\"x\",\"kind\":\"allow_once\"}]", .decision = .approve, .policy = .never, .expected_noted = 0 },
        .{ .options = "[{\"optionId\":\"x\",\"kind\":\"allow_always\"},{\"optionId\":\"x\",\"kind\":\"reject_once\"}]", .decision = .deny, .policy = .on_request, .expected_noted = 1 },
        .{ .options = "[{\"optionId\":\"x\",\"kind\":\"allow_once\"},{\"id\":\"x\",\"kind\":\"allow_always\"}]", .decision = .approve, .policy = .on_request, .expected_noted = 1 },
    }) |case| {
        var person: PermissionTestPerson = .{ .decision = case.decision };
        const sent = try permissionTestAnswersAlloc(&.{permissionTestLine("9", case.options)}, case.policy, &person);
        defer std.testing.allocator.free(sent);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", sent);
        try std.testing.expectEqual(case.expected_noted, person.noted);
    }
}

test "ACP permission options reject non-array shapes, wrong field types, and duplicate keys" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    inline for (.{
        "null",
        "\"allow_once\"",
        "{\"optionId\":\"x\",\"kind\":\"allow_once\"}",
        "[5,null,\"allow_once\",[],{\"optionId\":7,\"kind\":\"allow_once\"},{\"optionId\":\"x\",\"kind\":[\"allow_once\"]},{\"optionId\":\"\",\"kind\":\"allow_once\"},{\"optionId\":\"x\",\"kind\":\"ALLOW_ONCE\"},{\"optionId\":\"x\",\"kind\":\"allow_once \"}]",
        "[{\"optionId\":\"x\",\"kind\":\"allow_always\",\"kind\":\"allow_once\"}]",
    }) |options| {
        inline for (.{ provider_types.ApprovalPolicy.on_request, provider_types.ApprovalPolicy.never }) |policy| {
            var person: PermissionTestPerson = .{ .decision = .approve };
            const sent = try permissionTestAnswersAlloc(&.{permissionTestLine("9", options)}, policy, &person);
            defer std.testing.allocator.free(sent);
            try std.testing.expect(std.mem.indexOf(u8, sent, "\"selected\"") == null);
        }
    }
}

test "ACP back-to-back permission requests each use their own options" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var person: PermissionTestPerson = .{ .decision = .approve };
    const sent = try permissionTestAnswersAlloc(&.{
        permissionTestLine("9", "[{\"optionId\":\"always\",\"kind\":\"allow_always\"}]"),
        permissionTestLine("10", "[{\"optionId\":\"once\",\"kind\":\"allow_once\"}]"),
    }, .on_request, &person);
    defer std.testing.allocator.free(sent);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"once\"}}}\n",
        sent,
    );
    try std.testing.expectEqual(@as(usize, 2), person.asked);
    try std.testing.expectEqual(@as(usize, 1), person.noted);
}

test "ACP permission options match the shapes sent by Cursor, FX, Antigravity, and Grok" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Row = struct { []const u8, []const u8, []const u8 };
    inline for ([_]Row{
        // Cursor 2026.12.15
        .{ "[{\"optionId\":\"allow-once\",\"name\":\"Allow once\",\"kind\":\"allow_once\"},{\"optionId\":\"allow-always\",\"name\":\"Allow always\",\"kind\":\"allow_always\"},{\"optionId\":\"reject-once\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]", "allow-once", "reject-once" },
        // FX 0.0.20
        .{ "[{\"optionId\":\"allow_once\",\"name\":\"Allow once\",\"kind\":\"allow_once\"},{\"optionId\":\"allow_always\",\"name\":\"Allow for this session\",\"kind\":\"allow_always\"},{\"optionId\":\"reject_once\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]", "allow_once", "reject_once" },
        // Antigravity
        .{ "[{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"deny\",\"name\":\"Deny\",\"kind\":\"reject_once\"}]", "allow", "deny" },
        // Grok
        .{ "[{\"optionId\":\"always-allow\",\"name\":\"Always\",\"kind\":\"allow_always\"},{\"optionId\":\"allow-once\",\"name\":\"Yes\",\"kind\":\"allow_once\"},{\"optionId\":\"reject-once\",\"name\":\"No\",\"kind\":\"reject_once\"},{\"optionId\":\"reject-always\",\"name\":\"Never\",\"kind\":\"reject_always\"}]", "allow-once", "reject-once" },
    }) |row| {
        inline for (.{ provider_types.ApprovalDecision.approve, provider_types.ApprovalDecision.deny }) |decision| {
            var person: PermissionTestPerson = .{ .decision = decision };
            const sent = try permissionTestAnswersAlloc(&.{permissionTestLine("9", row[0])}, .on_request, &person);
            defer std.testing.allocator.free(sent);
            const expected_id = if (decision == .approve) row[1] else row[2];
            try std.testing.expect(std.mem.indexOf(u8, sent, expected_id) != null);
            try std.testing.expect(std.mem.indexOf(u8, sent, "\"selected\"") != null);
            try std.testing.expectEqual(@as(usize, 0), person.noted);
        }
    }
}
