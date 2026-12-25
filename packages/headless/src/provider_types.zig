//! Shared provider-neutral types for AI provider protocols.

const std = @import("std");

pub const Provider = enum(u8) {
    opencode,
    codex,
    claude,
    cursor,
    pi,
    fx,
    grok,
    muse,
    /// User-defined ACP agent; the thread model ref names which one.
    custom_acp,
    antigravity,
};

pub const ProviderSlashCommandId = enum(u8) {
    compact,
    goal,
    usage,
    review,
    shell,
    /// Provider-native slash command selected by its raw `/name` text.
    custom,
};

pub const SlashCommandAvailability = enum(u8) {
    available,
    disabled,
    unsupported,
};

pub const ProviderSlashCommand = struct {
    id: ProviderSlashCommandId,
    name: []const u8,
    summary: []const u8,
    usage: []const u8,
    requires_thread: bool,
    destructive_or_sensitive: bool = false,
    availability: SlashCommandAvailability = .available,
};

pub const HarnessKind = enum(u8) {
    local_cli,
    remote_session,
};

pub const AuthState = enum(u8) {
    unknown,
    signed_out,
    signed_in,
    pending,
};

pub const MessageRole = enum(u8) {
    system,
    user,
    assistant,
};

pub const ChatMessage = struct {
    role: MessageRole,
    author: []const u8,
    body: []const u8,
};

pub const ImageAttachment = struct {
    path: []const u8,
};

pub const EmbeddedResource = struct {
    uri: []const u8,
    mime_type: ?[]const u8 = null,
    text: []const u8,
};

pub const ChatThreadSummary = struct {
    id: []const u8,
    title: []const u8,
};

pub const ModelInfo = struct {
    provider_id: []const u8,
    provider_name: []const u8,
    model_id: []const u8,
    model_name: []const u8,
    /// Catalog blurb shown in pickers; null when the provider omitted one.
    description: ?[]const u8 = null,
    /// From OpenCode model JSON `capabilities.reasoning` (defaults true when absent).
    reasoning_supported: bool = true,
    /// Sorted OpenCode `variants` object keys (API variant names). Null when none are declared.
    reasoning_variant_keys: ?[][:0]const u8 = null,
    cursor_fast_supported: bool = false,
    cursor_reasoning_param_id: ?[]const u8 = null,
    cursor_reasoning_values: ?[][:0]const u8 = null,
    cursor_reasoning_requires_thinking: bool = false,
    claude_effort_values: ?[]const [:0]const u8 = null,
    /// Codex `model/list` `supportedReasoningEfforts` values for this model.
    codex_effort_values: ?[]const [:0]const u8 = null,
    /// grok catalog `_meta.reasoningEfforts` values for this model (e.g. no
    /// `xhigh` on grok-4.5). Null when the catalog lists none.
    grok_effort_values: ?[][:0]const u8 = null,

    pub fn deinit(self: ModelInfo, allocator: anytype) void {
        allocator.free(self.provider_id);
        allocator.free(self.provider_name);
        allocator.free(self.model_id);
        allocator.free(self.model_name);
        if (self.description) |description| allocator.free(description);
        if (self.reasoning_variant_keys) |keys| {
            for (keys) |key| allocator.free(key);
            allocator.free(keys);
        }
        if (self.cursor_reasoning_param_id) |param_id| allocator.free(param_id);
        if (self.cursor_reasoning_values) |values| {
            for (values) |value| allocator.free(value);
            allocator.free(values);
        }
        if (self.claude_effort_values) |values| {
            for (values) |value| allocator.free(value);
            allocator.free(values);
        }
        if (self.codex_effort_values) |values| {
            for (values) |value| allocator.free(value);
            allocator.free(values);
        }
        if (self.grok_effort_values) |values| {
            for (values) |value| allocator.free(value);
            allocator.free(values);
        }
    }
};

pub fn freeModelInfos(allocator: anytype, models: []const ModelInfo) void {
    for (models) |model| model.deinit(allocator);
    allocator.free(models);
}

pub const ReadThreadResult = struct {
    thread_id: []const u8,
    title: []const u8,
    model_id: ?[]const u8 = null,
    updated_at: ?i64 = null,
    messages: []const ChatMessage,

    pub fn deinit(self: ReadThreadResult, allocator: anytype) void {
        allocator.free(self.thread_id);
        allocator.free(self.title);
        if (self.model_id) |model_id| allocator.free(model_id);
        for (self.messages) |message| {
            allocator.free(message.author);
            allocator.free(message.body);
        }
        allocator.free(self.messages);
    }
};

pub const ReasoningEffort = enum(u8) {
    low,
    medium,
    high,
    xhigh,
    max,
    // Append new tiers to preserve persisted enum values.
    minimal,
    ultra,
    persistent,
};

pub const ApprovalPolicy = enum(u8) {
    on_request,
    never,
};

pub const SandboxMode = enum(u8) {
    workspace_write,
    danger_full_access,
};

pub const ServiceTier = enum(u8) {
    standard,
    fast,
    flex,
};

pub const ApprovalDecision = enum(u8) {
    approve,
    deny,
};

pub const ApprovalRequest = struct {
    call_id: []const u8,
    title: []const u8,
    body: []const u8,
    /// The tool call this decides about, by the id its transcript row uses. A "no" marks that row
    /// as denied, or adds it when the provider shows no row of its own.
    tool: ?ToolCallUpdate = null,
};

/// `error_text` of a `cancelled` tool call that somebody refused; other cancelled calls were
/// stopped. Transcripts and apps recognise a denied call by exactly this text.
pub const TOOL_DENIED_TEXT = "This was denied.";

pub const StreamDiffFile = struct {
    path: []const u8,
    additions: i64,
    deletions: i64,
    patch: ?[]const u8 = null,
};

/// Identifies whether a streamed patch is one edit or the current whole-turn state.
pub const StreamDiffScope = enum(u8) {
    incremental,
    turn_snapshot,
};

/// File changes emitted during a provider turn.
pub const StreamDiffUpdate = struct {
    files: []const StreamDiffFile,
    scope: StreamDiffScope = .incremental,
};

pub const ToolCallKind = enum(u8) {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    mcp,
    other,
    /// Appended after `other` so existing SQLite integer codes stay stable.
    subagent,
};

/// Provider tool names that represent child-agent delegation, not a local tool.
pub fn isSubagentToolName(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
    if (trimmed.len == 0) return false;
    const normalized = if (std.ascii.startsWithIgnoreCase(trimmed, "run "))
        std.mem.trimStart(u8, trimmed[4..], &std.ascii.whitespace)
    else
        trimmed;
    return std.ascii.eqlIgnoreCase(normalized, "task") or
        std.ascii.eqlIgnoreCase(normalized, "agent") or
        std.ascii.eqlIgnoreCase(normalized, "subagent") or
        std.ascii.eqlIgnoreCase(normalized, "taskexecute") or
        std.ascii.eqlIgnoreCase(normalized, "spawnagent") or
        std.ascii.eqlIgnoreCase(normalized, "spawn_agent") or
        std.ascii.eqlIgnoreCase(normalized, "invoke_subagent");
}

pub const ToolCallStatus = enum(u8) {
    pending,
    in_progress,
    completed,
    failed,
    cancelled,
    unknown,
};

/// Provider-neutral lifecycle update for one tool invocation.
///
/// All slices are borrowed for the duration of `on_stream_event`. Providers
/// should preserve a stable `call_id`; consumers use it to upsert one visible
/// call as start/update/completion events arrive.
pub const ToolCallUpdate = struct {
    call_id: []const u8,
    title: []const u8,
    kind: ?ToolCallKind = null,
    status: ?ToolCallStatus = null,
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    locations: ?[]const u8 = null,
    raw: ?[]const u8 = null,
    /// Child-agent conversation chunk for `subagent` calls, as JSON lines
    /// (`{"type":"text"|"tool_use"|"tool_result",...}`). Unlike `output`,
    /// consumers append chunks per `call_id` instead of replacing, so a
    /// running child streams into its pane without resending history.
    /// An entry may carry `"parent":"<tool_use id>"`, naming a nested agent
    /// the child itself launched: such entries belong inside that nested
    /// call's card rather than the child's own timeline. Nested agents have
    /// no top-level `call_id` of their own, so every level streams here.
    transcript: ?[]const u8 = null,
    /// Ephemeral partial child text for the block the agent is still writing.
    /// Consumers accumulate it for live display only and drop it once the
    /// block arrives as a `text` entry in `transcript`; it is never persisted.
    transcript_delta: ?[]const u8 = null,

    pub fn denied(self: ToolCallUpdate) bool {
        return self.status == .cancelled and std.mem.eql(u8, self.error_text orelse "", TOOL_DENIED_TEXT);
    }
};

/// What a supervised chat has to know about its agent, for example that it can
/// run commands without asking. At most one for each turn; it goes into the
/// chat only when it differs from the last one there.
pub const SupervisedNotice = struct {
    body: []const u8,
    /// Set when the notice only takes back an earlier one: it is dropped
    /// unless the chat's last notice contains this text.
    only_after: ?[]const u8 = null,
};

pub const StreamEvent = union(enum) {
    message: struct {
        title: []const u8,
        body: []const u8,
    },
    supervised_notice: SupervisedNotice,
    tool_call: ToolCallUpdate,
    diff: StreamDiffUpdate,
};

pub const SendPromptRequest = struct {
    mid_task_reply: bool = false,
    /// Canonical workspace roots, resolved by the execution runtime.
    workspace_roots: []const []const u8 = &.{},
    thread_id: ?[]const u8 = null,
    thread_title: ?[]const u8 = null,
    prompt: []const u8,
    /// Optional out-of-band system prompt appendix (e.g. workspace context)
    /// for providers that support system-prompt append natively.
    system_prompt_append: ?[]const u8 = null,
    /// Verde's id for this turn's prompt (an RFC 4122 uuid). Claude records
    /// it as the user message's uuid so a rewind can fork just before it;
    /// other providers ignore it.
    user_message_uuid: ?[]const u8 = null,
    image: ?ImageAttachment = null,
    images: []const ImageAttachment = &.{},
    /// Optional embedded file/resource blocks for ACP `promptCapabilities.embeddedContext`.
    resources: []const EmbeddedResource = &.{},
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Optional ACP session mode override (e.g. "default", "accept-edits", "plan").
    session_mode: ?[]const u8 = null,
    /// When set (OpenCode), sent as the JSON `variant` string instead of mapping `reasoning_effort`.
    opencode_variant: ?[]const u8 = null,
    cursor_model_params_json: ?[]const u8 = null,
    reasoning_effort: ?ReasoningEffort = null,
    service_tier: ?ServiceTier = null,
    approval_policy: ?ApprovalPolicy = null,
    sandbox_mode: ?SandboxMode = null,
    stream_context: ?*anyopaque = null,
    on_thread_id: ?*const fn (?*anyopaque, []const u8) void = null,
    on_thread_title: ?*const fn (?*anyopaque, []const u8) void = null,
    on_turn_id: ?*const fn (?*anyopaque, []const u8) void = null,
    on_stream_delta: ?*const fn (?*anyopaque, []const u8) void = null,
    on_stream_event: ?*const fn (?*anyopaque, StreamEvent) void = null,
    /// Fired when the visible answer is complete but the provider may still be
    /// draining housekeeping. The daemon can publish GUI completion here.
    on_answer_ready: ?*const fn (?*anyopaque, []const u8) void = null,
    /// Optional provider-reported input token count for this turn, used by
    /// companion prompt tiering to detect silent context compaction.
    on_input_tokens: ?*const fn (?*anyopaque, i64) void = null,
    on_failure: ?*const fn (?*anyopaque, []const u8) void = null,
    on_should_stop: ?*const fn (?*anyopaque) bool = null,
    /// True when `on_should_stop` is a user's Stop, not a turn that is
    /// suspended until the daemon is back.
    on_user_stop: ?*const fn (?*anyopaque) bool = null,
    on_approval_request: ?*const fn (?*anyopaque, ApprovalRequest) ApprovalDecision = null,
};

pub const SendPromptResult = struct {
    thread_id: []const u8,
    reply_text: []const u8,
};

pub const RunSlashCommandRequest = struct {
    thread_id: ?[]const u8,
    cwd: ?[]const u8 = null,
    command: ProviderSlashCommandId,
    raw_text: []const u8,
    args: []const u8,
    /// The chat's access level. True as well when it isn't known.
    /// A command can't ask anybody anything, so in a supervised chat it is
    /// refused what would need an answer.
    supervised: bool = true,
    /// Set for a supervised chat only: gets what the person has to know before
    /// the command runs.
    on_stream_event: ?*const fn (?*anyopaque, StreamEvent) void = null,
    stream_context: ?*anyopaque = null,
};

pub const RunSlashCommandResult = struct {
    handled: bool,
    thread_id: ?[]const u8 = null,
    notice: ?[]const u8 = null,
    transcript_title: ?[]const u8 = null,
    transcript_body: ?[]const u8 = null,

    /// Frees allocator-owned strings returned by provider command execution.
    pub fn deinit(self: RunSlashCommandResult, allocator: anytype) void {
        if (self.thread_id) |value| allocator.free(value);
        if (self.notice) |value| allocator.free(value);
        if (self.transcript_title) |value| allocator.free(value);
        if (self.transcript_body) |value| allocator.free(value);
    }
};

pub const InterruptThreadRequest = struct {
    thread_id: []const u8,
    turn_id: ?[]const u8 = null,
};

pub const SteerThreadRequest = struct {
    /// Claude: ride the next tool result instead of interrupting the running tool.
    next_step: bool = false,
    thread_id: []const u8,
    turn_id: []const u8,
    prompt: []const u8,
    images: []const ImageAttachment = &.{},
};
