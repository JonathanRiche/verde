//! Chat transcript, attachment, background-task, and send-state ownership.

const std = @import("std");
const background_tasks = @import("../chat/background_tasks.zig");
const palette = @import("palette");
const provider_types = @import("headless").provider_types;
const chat_threads = @import("../chat/threads.zig");
const chat_markdown = @import("../ui/chat_markdown.zig");
const platform_paths = @import("platform_paths");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");
const runtime_log = @import("../runtime/log.zig");
const thread_binding = @import("../runtime/thread_binding.zig");
const provider_models = @import("provider_models.zig");
const skill_uses = @import("skill_uses.zig");
const state_sync = @import("sync.zig");

const log = std.log.scoped(.native_shell);
const ReasoningEffort = provider_models.ReasoningEffort;
const FastMode = provider_models.FastMode;
pub const AccessMode = provider_models.AccessMode;
const ChatRole = provider_models.ChatRole;
const Provider = provider_models.Provider;
const Harness = provider_models.Harness;
const DEFAULT_CODEX_MODEL = provider_models.DEFAULT_CODEX_MODEL;
const Mutex = state_sync.Mutex;
const Condition = state_sync.Condition;
const ThreadBinding = thread_binding.ThreadBinding;

pub const DRAFT_CAPACITY = 64 * 1024;
pub const LOCAL_RUNTIME_PROFILE_ID: []const u8 = "local";
pub const PRIMARY_REPOSITORY_ID: []const u8 = "primary";

pub const TranscriptBodyKind = enum {
    markdown,
    plain,
    /// Markdown parsed with `parseStreaming` so unclosed emphasis / code at
    /// the buffer tail renders optimistically. Only the in-flight assistant
    /// row uses it; the committed message re-parses as `markdown`.
    markdown_streaming,
};

pub const TranscriptRenderCacheKey = struct {
    width: f32,
    height: f32,
    ui_scale: f32,
    style_hash: u64,
};

pub const TranscriptMarkdownBody = struct {
    owned_body: []u8,
    kind: TranscriptBodyKind,
    view: chat_markdown.BodyView,
    render_cache: palette.RenderBatch,
    render_cache_frame_text: std.ArrayList(u8),
    render_cache_text_arena: std.heap.ArenaAllocator,
    render_cache_key: ?TranscriptRenderCacheKey = null,
    // Copy-button hits recorded while building the cache (origin-relative
    // rects, payload offsets into `render_cache_frame_text`). Replay frames
    // translate and re-register them so fenced-code messages stay
    // replay-cache eligible instead of re-running markdown every frame.
    render_cache_copy_buttons: std.ArrayList(chat_markdown.CodeCopyButtonSink) = .empty,
    /// Origin-relative end of the last prose line in the cached batch, so a
    /// replayed frame can still place the streaming caret.
    render_cache_tail: ?chat_markdown.TextTail = null,

    pub fn deinit(self: *TranscriptMarkdownBody, allocator: std.mem.Allocator) void {
        self.render_cache.deinit(allocator);
        self.render_cache_frame_text.deinit(allocator);
        self.render_cache_text_arena.deinit();
        self.render_cache_copy_buttons.deinit(allocator);
        self.view.deinit(allocator);
        allocator.free(self.owned_body);
        allocator.destroy(self);
    }
};

pub const TranscriptHeightEntry = struct {
    valid: bool = false,
    role: ChatRole = .assistant,
    assistant_plain_layout: bool = false,
    width: f32 = 0.0,
    body_hash: u64 = 0,
    author_hash: u64 = 0,
    image_present: bool = false,
    height: f32 = 0.0,
};

/// A row of a folded exchange shows nothing but the cards placed after it; the
/// first one shows the exchange's line, alone or (open) above itself.
pub const ExchangeRow = enum { none, folded, folded_head, open_head };

pub const TranscriptLayoutItem = struct {
    message_index: usize,
    group_end: usize,
    // Negative offset from the estimated committed tail.
    top: f32,
    height: f32,
    /// Nonzero when the row opens with an orchestration summary: the number
    /// of child notifications folded into it (see chat_panel orchestration runs).
    orchestration_updates: u32 = 0,
    /// The summary row stands in for the whole [message_index, group_end) span.
    orchestration_collapsed: bool = false,
    /// The row itself is not shown; only the skills it opened are.
    row_hidden: bool = false,
    /// How the row shows its companion ↔ crew exchange (see ui/crew_exchange).
    exchange: ExchangeRow = .none,
};

pub const ChatMessage = struct {
    role: ChatRole,
    author: [:0]const u8,
    body: [:0]const u8,
    image: ?ChatImageAttachment = null,
    extra_images: []ChatImageAttachment = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_call_kind: ?provider_types.ToolCallKind = null,
    tool_call_status: ?provider_types.ToolCallStatus = null,
    /// Skills this tool call opened, drawn as chips under the row. Owned.
    skill_uses: []const skill_uses.SkillUse = &.{},
    /// Actual transcript update time; absent for legacy records.
    updated_at_ms: ?i64 = null,
    /// Durable transcript identity (M4-P4): the acceptance-staged client id on
    /// user rows, or the daemon-minted id adopted from `chat.thread.get` at
    /// terminal. Null until an identity is known; persistence carries it
    /// verbatim so flushes never rewrite daemon-committed identities.
    message_id: ?[]const u8 = null,
    /// UI-only entrance timestamp for a card appended by a live stream. It is
    /// intentionally absent from persistence and defaults to fully presented.
    transcript_card_started_ms: i64 = 0,

    pub fn deinit(self: ChatMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.author);
        allocator.free(self.body);
        if (self.tool_call_id) |call_id| allocator.free(call_id);
        if (self.message_id) |message_id| allocator.free(message_id);
        skill_uses.free(allocator, self.skill_uses);
        if (self.image) |image| image.deinit(allocator);
        for (self.extra_images) |image| image.deinit(allocator);
        allocator.free(self.extra_images);
    }
};

pub const ChatImageAttachment = struct {
    path: [:0]const u8,
    file_name: [:0]const u8,
    mime: [:0]const u8,
    byte_size: usize,

    pub fn init(allocator: std.mem.Allocator, path: []const u8, mime: []const u8, byte_size: usize) !ChatImageAttachment {
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned_path);
        const owned_file_name = try allocator.dupeSentinel(u8, std.fs.path.basename(path), 0);
        errdefer allocator.free(owned_file_name);
        return .{
            .path = owned_path,
            .file_name = owned_file_name,
            .mime = try allocator.dupeSentinel(u8, mime, 0),
            .byte_size = byte_size,
        };
    }

    pub fn deinit(self: ChatImageAttachment, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.file_name);
        allocator.free(self.mime);
    }
};

/// Prefix for GUI-local child-agent panes. Encodes the parent local id so
/// sidebar/composer code can recognize a subagent view without a schema bump.
pub const SUBAGENT_LOCAL_ID_PREFIX = "subagent:";

pub fn isSubagentLocalThreadId(local_thread_id: []const u8) bool {
    return std.mem.startsWith(u8, local_thread_id, SUBAGENT_LOCAL_ID_PREFIX);
}

pub fn subagentParentLocalId(local_thread_id: []const u8) ?[]const u8 {
    if (!isSubagentLocalThreadId(local_thread_id)) return null;
    const rest = local_thread_id[SUBAGENT_LOCAL_ID_PREFIX.len..];
    const sep = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return null;
    if (sep == 0) return null;
    return rest[0..sep];
}

pub fn mintSubagentLocalThreadId(
    allocator: std.mem.Allocator,
    parent_local_id: []const u8,
    identity: []const u8,
) ![:0]u8 {
    var hasher = std.hash.Wyhash.init(0x5A6E7A6E7);
    hasher.update(parent_local_id);
    hasher.update("\x00");
    hasher.update(identity);
    return ChatThread.allocPrintZCompat(allocator, "subagent:{s}:{x}", .{ parent_local_id, hasher.final() });
}

pub fn isSubagentAuthorOrKind(author: []const u8, kind: ?provider_types.ToolCallKind) bool {
    if (kind) |value| {
        if (value == .subagent) return true;
    }
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, author, " \n\r\t"), "Subagent");
}

/// True for live `tool_call_kind=subagent` rows and for already-persisted
/// Claude/OpenCode cards that stored the child as a generic tool.
pub fn looksLikeSubagentCard(author: []const u8, kind: ?provider_types.ToolCallKind, body: []const u8) bool {
    if (kind) |structured_kind| {
        if (structured_kind == .subagent) return true;
        // Concrete built-in kinds are authoritative. Generic `.mcp` and
        // `.other` still need the legacy body sniffing used to recover old
        // Claude/OpenCode child rows. Skipping that scan for multi-megabyte
        // read/shell output keeps active Cursor transcripts from getting
        // progressively slower as tool calls accumulate.
        switch (structured_kind) {
            .read, .edit, .delete, .move, .search, .execute, .think, .fetch => return false,
            .mcp, .other => {},
            .subagent => unreachable,
        }
    }
    if (isSubagentAuthorOrKind(author, null)) return true;
    if (provider_types.isSubagentToolName(toolBodyField(body, "Tool") orelse "")) return true;
    const input = toolBodyField(body, "Input") orelse "";
    if (std.mem.indexOf(u8, input, "\"subagent_type\"") != null) return true;
    const output = toolBodyField(body, "Output") orelse "";
    return std.mem.indexOf(u8, output, "<task id=\"") != null;
}

/// Child-agent prompt/title/result parsed from a structured tool-call body.
pub fn parseSubagentConversation(body: []const u8) struct { title: []const u8, title_is_fallback: bool, prompt: []const u8, result: []const u8, session_id: ?[]const u8, transcript: ?[]const u8 } {
    const tool_title = toolBodyField(body, "Tool") orelse "";
    const input = toolBodyField(body, "Input") orelse "";
    const output = toolBodyField(body, "Output");
    const error_text = toolBodyField(body, "Error");
    const description = jsonObjectString(input, "description") orelse "";
    const prompt = jsonObjectString(input, "prompt") orelse
        (if (input.len > 0) input else if (tool_title.len > 0) tool_title else "");
    const title = if (description.len > 0)
        description
    else if (tool_title.len > 0 and !provider_types.isSubagentToolName(tool_title))
        tool_title
    else
        // The streamed child transcript is never a title: a card that holds
        // only `Transcript:` (an agent resumed from an earlier turn) would
        // otherwise be titled by that header.
        firstNonEmptyLine(if (prompt.len > 0) prompt else toolBodyWithoutTranscript(body));
    const raw_result = error_text orelse output orelse "";
    return .{
        .title = if (title.len > 0) title else "Subagent",
        .title_is_fallback = title.len == 0,
        .prompt = if (prompt.len > 0) prompt else "No task prompt was stored.",
        .result = unwrapChildAgentResult(raw_result),
        .session_id = openCodeChildSessionId(output orelse input),
        .transcript = toolBodyField(body, "Transcript"),
    };
}

fn firstNonEmptyLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len > 0) return line;
    }
    return std.mem.trim(u8, text, " \n\r\t");
}

fn unwrapChildAgentResult(text: []const u8) []const u8 {
    const start_tag = "<task_result>";
    const end_tag = "</task_result>";
    const start = std.mem.indexOf(u8, text, start_tag) orelse return std.mem.trim(u8, text, " \n\r\t");
    const from = start + start_tag.len;
    const end = std.mem.indexOf(u8, text[from..], end_tag) orelse return std.mem.trim(u8, text[from..], " \n\r\t");
    return std.mem.trim(u8, text[from .. from + end], " \n\r\t");
}

fn openCodeChildSessionId(text: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{ "<task id=\"", "\"sessionID\":\"", "\"sessionId\":\"" };
    for (prefixes) |prefix| {
        const start = std.mem.indexOf(u8, text, prefix) orelse continue;
        const from = start + prefix.len;
        const rest = text[from..];
        const end = std.mem.indexOfAny(u8, rest, "\"<") orelse continue;
        const id = rest[0..end];
        if (std.mem.startsWith(u8, id, "ses_")) return id;
    }
    return null;
}

fn jsonObjectString(json_text: []const u8, key: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, json_text, " \n\r\t");
    if (trimmed.len < 2 or trimmed[0] != '{') return null;
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{key}) catch return null;
    const key_at = std.mem.indexOf(u8, trimmed, needle) orelse return null;
    var index = key_at + needle.len;
    while (index < trimmed.len and std.ascii.isWhitespace(trimmed[index])) index += 1;
    if (index >= trimmed.len or trimmed[index] != '"') return null;
    index += 1;
    const value_start = index;
    while (index < trimmed.len) : (index += 1) {
        if (trimmed[index] == '\\') {
            index += 1;
            continue;
        }
        if (trimmed[index] == '"') {
            const value = trimmed[value_start..index];
            return if (value.len > 0) value else null;
        }
    }
    return null;
}

/// Returns the `Label:\n...` section from a structured tool-call body.
pub fn toolBodyField(body: []const u8, label: []const u8) ?[]const u8 {
    var needle_buf: [48]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "{s}:\n", .{label}) catch return null;
    const start: usize = if (std.mem.startsWith(u8, body, needle))
        needle.len
    else blk: {
        var wrapped_buf: [50]u8 = undefined;
        const wrapped = std.fmt.bufPrint(&wrapped_buf, "\n\n{s}:\n", .{label}) catch return null;
        const idx = std.mem.indexOf(u8, body, wrapped) orelse return null;
        break :blk idx + wrapped.len;
    };
    if (start >= body.len) return null;
    const rest = body[start..];
    const end = nextToolBodyLabel(rest) orelse rest.len;
    const value = std.mem.trim(u8, rest[0..end], " \n\r\t");
    return if (value.len == 0) null else value;
}

const TOOL_BODY_LABELS = [_][]const u8{ "Tool", "Input", "Output", "Error", "Locations", "Transcript", "Raw event" };

/// Offset of the next `\n\n<Label>:\n` section header in `rest`, so values
/// keep their own blank lines (multi-paragraph reports, JSON lines).
fn nextToolBodyLabel(rest: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, rest, from, "\n\n")) |idx| : (from = idx + 1) {
        const after = rest[idx + 2 ..];
        for (TOOL_BODY_LABELS) |label| {
            if (after.len > label.len + 1 and std.mem.startsWith(u8, after, label) and after[label.len] == ':' and after[label.len + 1] == '\n') return idx;
        }
    }
    return null;
}

/// Body without the trailing child transcript, for parent-card display/copy.
pub fn toolBodyWithoutTranscript(body: []const u8) []const u8 {
    if (std.mem.startsWith(u8, body, "Transcript:\n")) return "";
    const idx = std.mem.indexOf(u8, body, "\n\nTranscript:\n") orelse return body;
    return body[0..idx];
}

pub const BackgroundTaskStatus = background_tasks.BackgroundTaskStatus;
pub const BackgroundTask = background_tasks.BackgroundTask;

pub const ChatThread = struct {
    title: [:0]const u8,
    archived: bool = false,
    committed: bool = false,
    pinned: bool = false,
    pinned_at_ms: ?i64 = null,
    reviewed_at_ms: ?i64 = null,
    reviewed_by: ?[:0]const u8 = null,
    /// Daemon-derived durable origin flag; null on legacy daemons / unsaved local drafts.
    human_initiated: ?bool = null,
    local_thread_id: [:0]const u8,
    last_activity_at: i64 = 0,
    provider_thread_id: ?[:0]const u8 = null,
    model_ref: ?[:0]const u8 = null,
    reasoning_effort: ?ReasoningEffort = null,
    /// OpenCode JSON `variant` when the configured model exposes variant keys.
    opencode_reasoning_variant: ?[:0]const u8 = null,
    /// Working-directory override for provider sessions; null follows the
    /// owning project path so ordinary threads need no extra state.
    cwd: ?[:0]const u8 = null,
    fast_mode: FastMode = .off,
    access_mode: AccessMode = .full_access,
    /// Runtime-only: access mode held before switching to a provider that
    /// cannot ask (Pi or custom ACP), so switching back restores this chat's
    /// own level rather than the global default.
    access_mode_before_unsupervised_provider: ?AccessMode = null,
    provider: Provider = .opencode,
    harness: Harness = .local_cli,
    /// Runtime/repository routing is independently selectable while this is a
    /// draft. `committed` is the durable-action boundary; route APIs lock the
    /// binding before evaluating changes once that bit is set.
    runtime_route: ThreadBinding,
    tui_dock_id: ?u32 = null,
    completion_pending: bool = false,
    completed_at_ms: i64 = 0,
    /// Hash of the approval call id already announced with the waiting chime,
    /// so each approval request notifies once; zero when none is pending.
    approval_notified_key: u64 = 0,
    /// Durable sort-index boundary before materialized messages.
    persisted_message_offset: usize = 0,
    /// Durable transcript end a projection refresh reported past the live
    /// rows. The refresh kept the hydrated rows instead of dropping them;
    /// the render path fetches the missing suffix up to this end. Zero when
    /// no gap is pending.
    transcript_suffix_gap_end: usize = 0,
    /// Last gap end whose suffix fetch found nothing new (sort-index gaps
    /// make the live row count trail the durable extent permanently), so
    /// repeated refreshes do not refetch the same empty suffix.
    transcript_suffix_checked_end: usize = 0,
    /// Earliest absolute message offset where the GUI explicitly removed live
    /// rows (e.g. rejected-send rollback or setup-card cancel). Null means any
    /// `current_end < baseline_end` difference is sparse/lagging history and
    /// must not serialize hydrated rows as a truncation tail.
    local_message_truncation_offset: ?usize = null,
    /// Persistence dirty generation associated with `local_message_truncation_offset`.
    local_message_truncation_generation: u64 = 0,
    messages: std.ArrayList(ChatMessage),
    background_tasks: std.ArrayList(BackgroundTask),
    send_state: *SendState,
    title_generation_state: *TitleGenerationState,
    transcript_markdown_entries: std.ArrayList(?*TranscriptMarkdownBody),
    pending_transcript_body: ?*TranscriptMarkdownBody,
    transcript_height_entries: std.ArrayList(TranscriptHeightEntry),
    transcript_layout_items: std.ArrayList(TranscriptLayoutItem),
    transcript_layout_width: f32 = 0.0,
    transcript_layout_scale: f32 = 0.0,
    transcript_layout_variant_hash: u64 = 0,
    transcript_layout_first_message_index: usize = 0,
    transcript_layout_message_count: usize = 0,
    transcript_layout_committed_height: f32 = 0.0,
    transcript_layout_requested_height: f32 = 0.0,
    transcript_layout_visible_ready: bool = false,
    transcript_layout_valid: bool = false,
    transcript_scroll_valid: bool = false,
    transcript_scroll_y: f32 = 0.0,
    /// Hash of the parent tool-call state a subagent view was last built
    /// from; unchanged sources skip the rebuild.
    subagent_view_signature: u64 = 0,
    draft_image: ?ChatImageAttachment = null,
    draft_extra_images: std.ArrayList(ChatImageAttachment),
    draft_storage: [DRAFT_CAPACITY:0]u8,
    /// UI-only persistence generation of the newest local composer mutation.
    /// Kept until a covering snapshot is acknowledged so delayed projections
    /// cannot resurrect an empty -> text -> empty draft transition.
    draft_mutation_generation: u64 = 0,
    /// Store revision that durably acknowledged `draft_mutation_generation`.
    /// Zero means the mutation has not reached durable state yet.
    draft_mutation_ack_revision: u64 = 0,
    /// Content hash of the persisted record this thread was last built from
    /// (persistence.persistedThreadContentHash); a refresh whose record
    /// hashes the same borrows the live thread instead of rebuilding it.
    projection_content_hash: u64 = 0,
    /// Transient: set on both copies while a refresh stages a borrowed live
    /// thread. The staged copy owns the heap state; teardown skips flagged
    /// entries.
    projection_borrowed: bool = false,

    pub fn init(allocator: std.mem.Allocator, title: []const u8) !ChatThread {
        const send_state = try allocator.create(SendState);
        errdefer allocator.destroy(send_state);
        send_state.* = .{};
        const title_generation_state = try allocator.create(TitleGenerationState);
        errdefer allocator.destroy(title_generation_state);
        title_generation_state.* = .{};
        const local_thread_id = try allocPrintZCompat(allocator, "chat-{d}-{x}", .{ unixTimestampMs(), @intFromPtr(send_state) });
        errdefer allocator.free(local_thread_id);
        var runtime_route = try ThreadBinding.initDraft(allocator, .{
            .profile_id = LOCAL_RUNTIME_PROFILE_ID,
            .repository_id = PRIMARY_REPOSITORY_ID,
        });
        errdefer runtime_route.deinit(allocator);

        return .{
            .title = try allocator.dupeSentinel(u8, title, 0),
            .local_thread_id = local_thread_id,
            .committed = false,
            .last_activity_at = 0,
            .model_ref = try allocator.dupeSentinel(u8, DEFAULT_CODEX_MODEL, 0),
            .reasoning_effort = null,
            .fast_mode = .off,
            .access_mode = .full_access,
            .provider = .codex,
            .harness = .local_cli,
            .runtime_route = runtime_route,
            .tui_dock_id = null,
            .completion_pending = false,
            .completed_at_ms = 0,
            .persisted_message_offset = 0,
            .messages = .empty,
            .background_tasks = .empty,
            .send_state = send_state,
            .title_generation_state = title_generation_state,
            .transcript_markdown_entries = .empty,
            .pending_transcript_body = null,
            .transcript_height_entries = .empty,
            .transcript_layout_items = .empty,
            .transcript_scroll_valid = false,
            .transcript_scroll_y = 0.0,
            .draft_image = null,
            .draft_extra_images = .empty,
            .draft_storage = std.mem.zeroes([DRAFT_CAPACITY:0]u8),
        };
    }

    pub fn currentDraft(self: *const ChatThread) []const u8 {
        const slice = self.draft_storage[0..];
        return std.mem.sliceTo(slice, 0);
    }

    pub fn draftBuffer(self: *ChatThread) [:0]u8 {
        return self.draft_storage[0 .. self.draft_storage.len - 1 :0];
    }

    pub fn setDraft(self: *ChatThread, value: []const u8) void {
        const len = @min(value.len, DRAFT_CAPACITY - 1);
        @memcpy(self.draft_storage[0..len], value[0..len]);
        self.draft_storage[len] = 0;
    }

    pub fn clearDraft(self: *ChatThread) void {
        self.draft_storage[0] = 0;
    }

    pub fn setDraftImage(self: *ChatThread, allocator: std.mem.Allocator, path: []const u8, mime: []const u8, byte_size: usize) !void {
        self.clearDraftImage(allocator);
        self.draft_image = try ChatImageAttachment.init(allocator, path, mime, byte_size);
    }

    pub fn addDraftImage(self: *ChatThread, allocator: std.mem.Allocator, path: []const u8, mime: []const u8, byte_size: usize) !void {
        if (self.draft_image == null) {
            self.draft_image = try ChatImageAttachment.init(allocator, path, mime, byte_size);
            return;
        }
        try self.draft_extra_images.append(allocator, try ChatImageAttachment.init(allocator, path, mime, byte_size));
    }

    pub fn clearDraftImage(self: *ChatThread, allocator: std.mem.Allocator) void {
        if (self.draft_image) |*image| {
            image.deinit(allocator);
            self.draft_image = null;
        }
        for (self.draft_extra_images.items) |*image| {
            image.deinit(allocator);
        }
        self.draft_extra_images.clearRetainingCapacity();
    }

    pub fn clearDraftImageAt(self: *ChatThread, allocator: std.mem.Allocator, index: usize) void {
        if (index == 0) {
            if (self.draft_image) |*image| image.deinit(allocator);
            if (self.draft_extra_images.items.len > 0) {
                self.draft_image = self.draft_extra_images.orderedRemove(0);
            } else {
                self.draft_image = null;
            }
            return;
        }
        const extra_index = index - 1;
        if (extra_index >= self.draft_extra_images.items.len) return;
        var image = self.draft_extra_images.orderedRemove(extra_index);
        image.deinit(allocator);
    }

    /// Apply a route choice. Existing durable threads never mutate in place;
    /// callers receive `new_thread_required` for a different selection.
    pub fn selectRuntimeRoute(
        self: *ChatThread,
        allocator: std.mem.Allocator,
        selection: thread_binding.Selection,
    ) !thread_binding.SelectResult {
        if (self.committed) self.runtime_route.lock();
        return self.runtime_route.select(allocator, selection);
    }

    /// Record the verified stable runtime at the first durable-action
    /// boundary. Repeating the same identity is safe; identity drift fails.
    pub fn pinRuntimeRoute(self: *ChatThread, allocator: std.mem.Allocator, runtime_id: []const u8) !void {
        try self.runtime_route.pin(allocator, runtime_id);
    }

    pub fn selectedRuntimeRoute(self: *const ChatThread) thread_binding.Selection {
        return self.runtime_route.selectedRoute();
    }

    pub fn pinnedRuntimeRoute(self: *const ChatThread) ?thread_binding.Pinned {
        return self.runtime_route.pinnedRoute();
    }

    /// Lock the current route at a durable-action boundary without inventing
    /// a runtime identity for migrated or legacy Local work.
    pub fn lockRuntimeRoute(self: *ChatThread) void {
        self.runtime_route.lock();
    }

    pub fn draftImageCount(self: *const ChatThread) usize {
        return (if (self.draft_image != null) @as(usize, 1) else 0) + self.draft_extra_images.items.len;
    }

    pub fn draftImageAt(self: *const ChatThread, index: usize) ?*const ChatImageAttachment {
        if (index == 0) return if (self.draft_image) |*image| image else null;
        const extra_index = index - 1;
        if (extra_index >= self.draft_extra_images.items.len) return null;
        return &self.draft_extra_images.items[extra_index];
    }

    pub fn commitFromPrompt(self: *ChatThread, allocator: std.mem.Allocator, prompt: []const u8) !void {
        self.committed = true;
        self.touch();
        const next_title = try chat_threads.makeThreadTitle(allocator, prompt);
        allocator.free(self.title);
        self.title = next_title;
    }

    pub fn noteLocalMessageTruncation(self: *ChatThread, offset: usize, generation: u64) void {
        self.local_message_truncation_offset = if (self.local_message_truncation_offset) |existing|
            @min(existing, offset)
        else
            offset;
        self.local_message_truncation_generation = generation;
    }

    pub fn clearLocalMessageTruncationIfCovered(self: *ChatThread, acknowledged_generation: u64) void {
        if (self.local_message_truncation_offset != null and
            self.local_message_truncation_generation <= acknowledged_generation)
        {
            self.local_message_truncation_offset = null;
            self.local_message_truncation_generation = 0;
        }
    }

    pub fn touch(self: *ChatThread) void {
        self.last_activity_at = unixTimestampSeconds();
    }

    pub fn providerSupportsSupervised(provider: Provider) bool {
        return provider != .pi and provider != .custom_acp;
    }

    pub fn isSubagentView(self: *const ChatThread) bool {
        return isSubagentLocalThreadId(self.local_thread_id);
    }

    /// Whether a human initiated this chat. Trusts the daemon's durable flag
    /// when present; falls back on legacy daemons by excluding structurally
    /// automated thread IDs and the companion workspace.
    pub fn isHumanInitiated(self: *const ChatThread, workspace_id: []const u8) bool {
        if (self.human_initiated) |value| return value;
        if (std.mem.eql(u8, workspace_id, "verde-companions")) return false;
        if (std.mem.startsWith(u8, self.local_thread_id, "cli-thread-") or
            std.mem.startsWith(u8, self.local_thread_id, "remote-thread-") or
            std.mem.startsWith(u8, self.local_thread_id, "schedule-thread-") or
            std.mem.startsWith(u8, self.local_thread_id, "daemon-thread-") or
            std.mem.startsWith(u8, self.local_thread_id, "companion-thread-") or
            std.mem.startsWith(u8, self.local_thread_id, "subagent:"))
            return false;
        return true;
    }

    pub fn clearMessages(self: *ChatThread, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| message.deinit(allocator);
        self.messages.clearRetainingCapacity();
        if (self.pending_transcript_body) |entry| entry.deinit(allocator);
        self.pending_transcript_body = null;
        self.clearTranscriptMarkdownEntries(allocator);
        self.clearTranscriptHeightEntries();
        self.transcript_layout_valid = false;
        self.transcript_layout_items.clearRetainingCapacity();
        self.transcript_layout_first_message_index = 0;
        self.transcript_layout_message_count = 0;
        self.transcript_layout_committed_height = 0.0;
        self.transcript_layout_requested_height = 0.0;
        self.transcript_layout_visible_ready = false;
    }

    pub fn setTitleText(self: *ChatThread, allocator: std.mem.Allocator, title: []const u8) !void {
        if (std.mem.eql(u8, self.title, title)) return;
        const owned = try allocator.dupeSentinel(u8, title, 0);
        allocator.free(self.title);
        self.title = owned;
    }

    /// Rebuilds the child-agent pane from prepared rows (intro, task prompt,
    /// streamed child activity, result/status). `signature` identifies the
    /// parent state the rows came from; a matching one skips the rebuild so
    /// live polling does not reset layout every frame.
    pub fn replaceSubagentViewRows(
        self: *ChatThread,
        allocator: std.mem.Allocator,
        task_title: []const u8,
        rows: []const PendingTimelineEvent,
        signature: u64,
    ) !void {
        if (self.subagent_view_signature == signature and self.messages.items.len == rows.len) {
            try self.setTitleText(allocator, task_title);
            return;
        }

        self.clearMessages(allocator);
        errdefer self.clearMessages(allocator);
        for (rows) |row| {
            const author = try allocator.dupeSentinel(u8, row.author, 0);
            errdefer allocator.free(author);
            const body = try allocator.dupeSentinel(u8, row.body, 0);
            errdefer allocator.free(body);
            const call_id = if (row.tool_call_id) |id| try allocator.dupe(u8, id) else null;
            errdefer if (call_id) |id| allocator.free(id);
            const uses = try skill_uses.dupe(allocator, row.skill_uses);
            errdefer skill_uses.free(allocator, uses);
            try self.messages.append(allocator, .{
                .role = row.role,
                .author = author,
                .body = body,
                .tool_call_id = call_id,
                .tool_call_kind = row.tool_call_kind,
                .tool_call_status = row.tool_call_status,
                .skill_uses = uses,
            });
        }
        self.committed = true;
        self.subagent_view_signature = signature;
        try self.setTitleText(allocator, task_title);
        self.touch();
    }

    pub fn isSendPending(self: *const ChatThread) bool {
        self.send_state.mutex.lock();
        defer self.send_state.mutex.unlock();
        return self.send_state.status == .pending;
    }

    /// Messages the person sent that no turn has taken yet, running or not.
    pub fn hasWaitingMessages(self: *const ChatThread) bool {
        self.send_state.mutex.lock();
        defer self.send_state.mutex.unlock();
        return self.send_state.pending_followups.items.len > 0;
    }

    /// True while the async chat.turn.start acceptance receipt is still in
    /// flight for this thread's pending send (7.5). Composer editing,
    /// follow-up queueing, and steer/stop issuance defer on this so rejection
    /// rollback stays lossless and the staged prompt cannot be double-sent.
    pub fn isSendAcceptancePending(self: *const ChatThread) bool {
        self.send_state.mutex.lock();
        defer self.send_state.mutex.unlock();
        return self.send_state.status == .pending and self.send_state.acceptance_pending;
    }

    pub fn isSendPendingForUi(self: *const ChatThread) bool {
        if (!self.send_state.mutex.tryLock()) return true;
        defer self.send_state.mutex.unlock();
        return self.send_state.status == .pending;
    }

    pub fn isNotAskingForUi(self: *const ChatThread) bool {
        if (self.pinnedRuntimeRoute()) |pinned| {
            if (!std.mem.eql(u8, pinned.profile_id, LOCAL_RUNTIME_PROFILE_ID) and pinned.runtime_id != null) {
                return false;
            }
        }
        if (!self.send_state.mutex.tryLock()) return false;
        defer self.send_state.mutex.unlock();
        return self.send_state.status == .pending and self.send_state.not_asking;
    }

    /// Activity state consumed by provider-neutral pane chrome and the ACTIVE
    /// cluster. Pending approvals need user action (`.waiting`), while running
    /// background tasks are passive `.background` work (never amber).
    pub fn activityStatusForUi(self: *const ChatThread) ChatActivityStatus {
        if (!self.send_state.mutex.tryLock()) return .working;
        defer self.send_state.mutex.unlock();
        if (self.send_state.status == .pending) {
            return if (self.send_state.pending_approval != null and self.send_state.approval_decision == null) .waiting else .working;
        }
        for (self.background_tasks.items) |task| {
            if (task.status == .running) return .background;
        }
        if (self.completion_pending) return .done;
        return if (self.send_state.status == .failed or self.send_state.last_turn_failed) .@"error" else .idle;
    }

    /// Unix ms when the in-flight send began, or null when no send is pending
    /// (or the worker holds the lock this frame — callers fall back to a
    /// time-less label rather than blocking the render thread).
    pub fn sendStartedAtMsForUi(self: *const ChatThread) ?i64 {
        if (!self.send_state.mutex.tryLock()) return null;
        defer self.send_state.mutex.unlock();
        if (self.send_state.status != .pending) return null;
        return self.send_state.started_at_ms;
    }

    pub fn finishSendThread(self: *ChatThread) void {
        self.send_state.mutex.lock();
        const maybe_worker = self.send_state.worker;
        self.send_state.worker = null;
        const status = self.send_state.status;
        const provider = self.provider;
        self.send_state.mutex.unlock();

        if (maybe_worker) |worker| {
            runtime_log.diagnostic("shutdown joining send thread provider={s} status={s}", .{ @tagName(provider), @tagName(status) });
            worker.join();
            runtime_log.diagnostic("shutdown joined send thread provider={s}", .{@tagName(provider)});
        }
    }

    pub fn finishTitleGenerationThread(self: *ChatThread) void {
        self.title_generation_state.mutex.lock();
        const maybe_worker = self.title_generation_state.worker;
        self.title_generation_state.worker = null;
        self.title_generation_state.mutex.unlock();
        if (maybe_worker) |worker| worker.join();
    }

    pub fn isTitleGenerationPendingForUi(self: *const ChatThread) bool {
        if (!self.title_generation_state.mutex.tryLock()) return true;
        defer self.title_generation_state.mutex.unlock();
        return self.title_generation_state.status == .pending;
    }

    pub fn discardPendingGeneratedTitle(self: *ChatThread) void {
        self.title_generation_state.mutex.lock();
        defer self.title_generation_state.mutex.unlock();
        self.title_generation_state.automatic_suppressed = true;
        switch (self.title_generation_state.status) {
            .pending, .completed => self.title_generation_state.discard_result = true,
            else => {},
        }
    }

    pub fn ensureTranscriptMarkdownEntries(self: *ChatThread, allocator: std.mem.Allocator) void {
        const message_count = self.messages.items.len;
        if (self.transcript_markdown_entries.items.len > message_count) {
            for (self.transcript_markdown_entries.items[message_count..]) |entry| {
                if (entry) |owned| owned.deinit(allocator);
            }
            self.transcript_markdown_entries.shrinkRetainingCapacity(message_count);
        } else if (self.transcript_markdown_entries.items.len < message_count) {
            self.transcript_markdown_entries.appendNTimes(allocator, null, message_count - self.transcript_markdown_entries.items.len) catch return;
        }
    }

    pub fn clearTranscriptMarkdownEntries(self: *ChatThread, allocator: std.mem.Allocator) void {
        for (self.transcript_markdown_entries.items) |entry| {
            if (entry) |owned| owned.deinit(allocator);
        }
        self.transcript_markdown_entries.clearRetainingCapacity();
    }

    pub fn ensureTranscriptHeightEntries(self: *ChatThread, allocator: std.mem.Allocator) void {
        const message_count = self.messages.items.len;
        if (self.transcript_height_entries.items.len > message_count) {
            self.transcript_height_entries.shrinkRetainingCapacity(message_count);
        } else if (self.transcript_height_entries.items.len < message_count) {
            self.transcript_height_entries.appendNTimes(allocator, .{}, message_count - self.transcript_height_entries.items.len) catch return;
        }
    }

    pub fn clearTranscriptHeightEntries(self: *ChatThread) void {
        self.transcript_height_entries.clearRetainingCapacity();
    }

    pub const backgroundCommandFromEventBody = background_tasks.backgroundCommandFromEventBody;
    pub const isBackgroundCommandEvent = background_tasks.isBackgroundCommandEvent;
    pub const CODEX_BACKGROUND_SNAPSHOT_AUTHOR = background_tasks.CODEX_BACKGROUND_SNAPSHOT_AUTHOR;
    pub const isCodexBackgroundSnapshotEvent = background_tasks.isCodexBackgroundSnapshotEvent;
    pub const codexBackgroundTaskAbsentFromSnapshot = background_tasks.codexBackgroundTaskAbsentFromSnapshot;
    pub const applyCodexBackgroundSnapshot = background_tasks.applyCodexBackgroundSnapshot;
    pub const isBackgroundTaskTerminalEvent = background_tasks.isBackgroundTaskTerminalEvent;
    pub const backgroundCommandBodiesMatch = background_tasks.backgroundCommandBodiesMatch;
    pub const backgroundTaskStatusForEvent = background_tasks.backgroundTaskStatusForEvent;
    pub const backgroundTaskMetadataValue = background_tasks.backgroundTaskMetadataValue;
    pub const allocPrintZCompat = background_tasks.allocPrintZCompat;
    pub const backgroundTaskPidPathForId = background_tasks.backgroundTaskPidPathForId;
    pub const replaceOptionalZ = background_tasks.replaceOptionalZ;
    pub const refreshBackgroundTaskMetadata = background_tasks.refreshBackgroundTaskMetadata;
    pub const noteBackgroundTaskEvent = background_tasks.noteBackgroundTaskEvent;

    pub fn rebuildBackgroundTasksFromMessages(self: *ChatThread, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| {
            if (message.role != .system) continue;
            self.noteBackgroundTaskEvent(allocator, message.author, message.body) catch |err| {
                log.warn("failed to restore background task metadata: {s}", .{@errorName(err)});
            };
            if (std.mem.eql(u8, message.author, "Conversation interrupted")) {
                _ = self.stopUnownedBackgroundTasks();
            }
            // The live reducer synthesizes a completion row from this marker,
            // but that row can be skipped (hydrated turns) or lost with the
            // process. The marker itself is durable, so replay it here or a
            // released terminal comes back as running after every restart.
            if (isCodexBackgroundSnapshotEvent(message.author)) {
                _ = self.applyCodexBackgroundSnapshot(message.body);
            }
        }
    }

    pub const stopUnownedBackgroundTasks = background_tasks.stopUnownedBackgroundTasks;

    pub fn backgroundCommandIsRunning(self: *const ChatThread, body_raw: []const u8) bool {
        const command = backgroundCommandFromEventBody(body_raw);
        if (command.len == 0) return false;
        const task_id = backgroundTaskMetadataValue(body_raw, "Verde task ID:");
        const item_id = backgroundTaskMetadataValue(body_raw, "Codex item ID:");
        const process_id = backgroundTaskMetadataValue(body_raw, "Process ID:");
        for (self.background_tasks.items) |task| {
            if (task.status != .running) continue;
            if (task_id != null and task.task_id != null and std.mem.eql(u8, task_id.?, task.task_id.?)) return true;
            if (item_id != null and task.item_id != null and std.mem.eql(u8, item_id.?, task.item_id.?)) return true;
            if (process_id != null and task.process_id != null and std.mem.eql(u8, process_id.?, task.process_id.?)) return true;
            if (task_id == null and item_id == null and process_id == null and std.mem.eql(u8, task.command, command)) return true;
        }
        return false;
    }

    pub fn deinitSendState(self: *ChatThread, allocator: std.mem.Allocator) void {
        self.finishSendThread();
        if (self.send_state.result) |result| {
            std.heap.page_allocator.free(result.provider_thread_id);
            std.heap.page_allocator.free(result.reply_text);
            self.send_state.result = null;
        }
        if (self.send_state.error_message) |message| {
            std.heap.page_allocator.free(message);
            self.send_state.error_message = null;
        }
        if (self.send_state.control_error_message) |message| {
            std.heap.page_allocator.free(message);
            self.send_state.control_error_message = null;
        }
        if (self.send_state.provisional_provider_thread_id) |thread_id| {
            std.heap.page_allocator.free(thread_id);
            self.send_state.provisional_provider_thread_id = null;
        }
        if (self.send_state.active_turn_id) |turn_id| {
            std.heap.page_allocator.free(turn_id);
            self.send_state.active_turn_id = null;
        }
        if (self.send_state.daemon_turn_id) |turn_id| {
            std.heap.page_allocator.free(turn_id);
            self.send_state.daemon_turn_id = null;
        }
        // Steer/queue followups are captured on the main thread with the app
        // allocator (see storeDraftDuringSend), unlike the worker-owned
        // page_allocator fields around them; freeing them through
        // page_allocator panics on alignment.
        for (self.send_state.pending_followups.items) |*followup| followup.deinit(allocator);
        self.send_state.pending_followups.deinit(allocator);
        self.send_state.partial_text.deinit(std.heap.page_allocator);
        freePendingTimelineEvents(std.heap.page_allocator, &self.send_state.pending_events);
        freePendingDiffFiles(std.heap.page_allocator, &self.send_state.pending_diff_files);
        freePendingApproval(std.heap.page_allocator, &self.send_state.pending_approval);
        if (self.send_state.local_command_text) |value| std.heap.page_allocator.free(value);
        if (self.send_state.local_command_cwd) |value| std.heap.page_allocator.free(value);
        if (self.send_state.local_command_shell) |value| std.heap.page_allocator.free(value);
        allocator.destroy(self.send_state);
    }

    pub fn deinitTitleGenerationState(self: *ChatThread, allocator: std.mem.Allocator) void {
        self.finishTitleGenerationThread();
        if (self.title_generation_state.result) |result| std.heap.page_allocator.free(result);
        if (self.title_generation_state.error_message) |message| std.heap.page_allocator.free(message);
        allocator.destroy(self.title_generation_state);
    }

    pub fn deinit(self: *ChatThread, allocator: std.mem.Allocator) void {
        self.deinitSendState(allocator);
        self.deinitTitleGenerationState(allocator);
        if (self.pending_transcript_body) |entry| entry.deinit(allocator);
        self.pending_transcript_body = null;
        self.clearTranscriptMarkdownEntries(allocator);
        self.transcript_markdown_entries.deinit(allocator);
        self.transcript_height_entries.deinit(allocator);
        self.transcript_layout_items.deinit(allocator);
        allocator.free(self.title);
        allocator.free(self.local_thread_id);
        if (self.provider_thread_id) |thread_id| allocator.free(thread_id);
        if (self.model_ref) |model_ref| allocator.free(model_ref);
        if (self.opencode_reasoning_variant) |variant| allocator.free(variant);
        if (self.reviewed_by) |rb| allocator.free(rb);
        if (self.cwd) |cwd| allocator.free(cwd);
        self.runtime_route.deinit(allocator);
        for (self.messages.items) |message| {
            message.deinit(allocator);
        }
        self.messages.deinit(allocator);
        for (self.background_tasks.items) |task| task.deinit(allocator);
        self.background_tasks.deinit(allocator);
        self.clearDraftImage(allocator);
        self.draft_extra_images.deinit(allocator);
    }
};

pub const SendStatus = enum {
    idle,
    pending,
    completed,
    aborted,
    failed,
};

pub const ChatActivityStatus = enum {
    idle,
    working,
    /// Passive background work (e.g. background tasks); never amber.
    background,
    /// Actionable human input needed (pending approval).
    waiting,
    done,
    @"error",
};
pub const FollowupKind = enum {
    queue,
    steer,
};
pub const FollowupState = enum {
    pending,
    /// The running turn does not take it; it starts as a turn of its own.
    fallback_next_turn,
    /// A steer nobody confirmed. It may have arrived, so it never starts by
    /// itself; the person decides.
    unconfirmed,
};
/// A message the person sent while a turn ran. It keeps its own text and
/// images; level, model and effort are the chat's when it starts.
pub const PendingFollowup = struct {
    /// Names the entry across frames and list changes.
    id: u64,
    kind: FollowupKind,
    state: FollowupState = .pending,
    prompt: []u8,
    images: std.ArrayList(ChatImageAttachment) = .empty,

    pub fn deinit(self: *PendingFollowup, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        for (self.images.items) |*image| image.deinit(allocator);
        self.images.deinit(allocator);
        self.* = undefined;
    }

    var last_id: u64 = 0;

    /// Only the render thread adds entries.
    pub fn nextId() u64 {
        last_id += 1;
        return last_id;
    }
};
/// What a waiting message's card shows.
pub const FollowupCard = struct {
    id: u64,
    kind: FollowupKind,
    state: FollowupState,
    /// First line of the text, cut to a card's worth.
    line: []u8,
};
pub const SendState = struct {
    mutex: Mutex = .{},
    condition: Condition = .{},
    status: SendStatus = .idle,
    /// The worker status returns to idle as soon as the UI consumes a failure.
    last_turn_failed: bool = false,
    /// The finished turn only answered another chat (see state/crew_exchanges).
    quiet: bool = false,
    started_at_ms: i64 = 0,
    result: ?SendResultPayload = null,
    error_message: ?[]u8 = null,
    /// Transient failure to transfer an approval/stop action to its owner.
    /// Kept separate from provider terminal failure state.
    control_error_message: ?[]u8 = null,
    provider: ?Provider = null,
    provisional_provider_thread_id: ?[]u8 = null,
    active_turn_id: ?[]u8 = null,
    daemon_turn_id: ?[]u8 = null,
    daemon_last_seq: u64 = 0,
    daemon_last_poll_ms: i64 = -1,
    /// Extra delay before the next chat.turn.tail poll, derived from the last
    /// round trip's measured cost. The tail RPC blocks the render thread, so
    /// a slow/overloaded daemon must not be re-polled 16ms later — that turns
    /// daemon latency into back-to-back frame stalls. Overwritten after every
    /// poll; 0 while the daemon answers fast.
    daemon_poll_backoff_ms: i64 = 0,
    daemon_owned: bool = false,
    /// True from submit until the async chat.turn.start acceptance receipt
    /// commits (M4-P3 semantics preserved off the event thread). While set:
    /// the draft stays in the composer, tail polling and steer/stop issuance
    /// are deferred, and follow-up queueing of the still-staged draft is
    /// blocked so acceptance cannot double-send the same prompt.
    acceptance_pending: bool = false,
    /// Consecutive chat.turn.tail failures while daemon-owned (Amendment-2 F5).
    /// Resets on a successful apply; thresholds to a visible failed send so the
    /// GUI does not spin forever after a mid-turn daemon crash/restart.
    daemon_tail_fail_count: u8 = 0,
    partial_text: std.ArrayListUnmanaged(u8) = .empty,
    /// Bytes of `partial_text` the pane currently shows. Deltas arrive in
    /// bursts; the reveal advances once per frame at a pace that tracks the
    /// backlog so streamed text flows steadily instead of lumping. Guarded by
    /// `mutex`.
    reveal_len: usize = 0,
    reveal_last_ms: i64 = 0,
    /// Trailing bytes of the revealed prefix kept hidden because they would
    /// reinterpret once more text lands (table header awaiting its delimiter,
    /// partial row, half-typed link, bare block marker). Recomputed with
    /// `reveal_len`; released as the construct resolves or at completion.
    reveal_hold: usize = 0,

    /// Memoized measured height of the in-flight streamed assistant body.
    /// `partial_text` is append-only within a turn, so the paired key (length,
    /// width, variant, turn identity) fully discriminates. Guarded by `mutex`;
    /// avoids an O(stream-length) re-measure on every frame. -1 = unmeasured.
    stream_measured_height: f32 = -1.0,
    stream_measured_key: u64 = 0,
    /// True while the provider reports an active content-less reasoning item.
    /// Surfaced as "Thinking - mm:ss" in the pending stream header rather
    /// than as a transcript tool row.
    thinking: bool = false,
    /// Monotonic ms when `thinking` last dropped to false (0 = never). The
    /// header keeps showing "Thinking" briefly past it so a reasoning burst
    /// that flickers pending/done between deltas does not flip the verb.
    thinking_cleared_at_ms: i64 = 0,
    pending_events: std.ArrayListUnmanaged(PendingTimelineEvent) = .empty,
    pending_diff_files: std.ArrayListUnmanaged(PendingDiffFile) = .empty,
    /// Once present, a cumulative turn snapshot owns the changed-files card;
    /// later per-edit lifecycle deltas must not replace it.
    pending_diff_has_turn_snapshot: bool = false,
    pending_approval: ?PendingApproval = null,
    /// True while the daemon turn has "Allow the rest of this turn" active.
    not_asking: bool = false,
    ui_revision: u64 = 0,
    polled_ui_revision: u64 = 0,
    /// Whole-second elapsed value last reported to the UI poll loop for the
    /// pending "Working - mm:ss" label. Tracked so `pollSend` can request a
    /// repaint exactly when the visible seconds counter would change, even
    /// while the provider has not streamed any tokens. -1 means "no value
    /// reported yet" (so the very first pending poll always renders).
    polled_working_seconds: i64 = -1,
    /// Messages waiting behind the turn, oldest first.
    pending_followups: std.ArrayList(PendingFollowup) = .empty,
    /// Counts changes to `pending_followups`; `ui_revision` restarts with
    /// every turn, so it cannot tell two lists apart.
    pending_followups_revision: u64 = 0,
    approval_decision: ?provider_types.ApprovalDecision = null,
    stop_requested: bool = false,
    /// The stop came from an agent, so the daemon must judge it as one's.
    stop_via_agent: bool = false,
    stop_signal_sent: bool = false,
    worker: ?std.Thread = null,
    /// Published only after the worker has finished all deferred cleanup.
    /// Terminal provider status can become visible before that cleanup ends;
    /// the SDL poll path must not join until this flag is set.
    worker_done: std.atomic.Value(bool) = .init(false),
    /// Local bang commands reuse the chat's single in-flight lane, but never
    /// enter an AI provider or acquire a provider thread id.
    local_command: bool = false,
    local_command_text: ?[]u8 = null,
    local_command_cwd: ?[]u8 = null,
    local_command_shell: ?[]u8 = null,
    active_local_child: ?*platform_process.OwnedChild = null,

    pub fn streamRevealedText(self: *const SendState) []const u8 {
        const total = self.partial_text.items.len;
        const revealed = @min(self.reveal_len, total);
        return self.partial_text.items[0 .. revealed - @min(self.reveal_hold, revealed)];
    }

    pub fn streamRevealPending(self: *const SendState) bool {
        return !self.local_command and self.reveal_len < self.partial_text.items.len;
    }
};
pub const TitleGenerationStatus = enum {
    idle,
    pending,
    completed,
    failed,
};
pub const TitleGenerationState = struct {
    mutex: Mutex = .{},
    status: TitleGenerationStatus = .idle,
    result: ?[:0]const u8 = null,
    error_message: ?[]u8 = null,
    manual: bool = false,
    discard_result: bool = false,
    automatic_suppressed: bool = false,
    worker: ?std.Thread = null,
    /// Set after the title worker's provider teardown and request cleanup.
    worker_done: std.atomic.Value(bool) = .init(false),
};
pub const OpeningExchange = struct {
    user: *const ChatMessage,
    assistant: *const ChatMessage,
    user_message_count: usize,
};
pub const TitleGenerationRequest = struct {
    state: *TitleGenerationState,
    pref_path: []u8,
    project_path: []u8,
    user_text: []u8,
    assistant_text: []u8,
    provider: provider_types.Provider,
    model_ref: []u8,
    /// The chat's own provider/model: the daemon's fallback when `provider`
    /// is not signed in, so the chat is never titled by an unused provider.
    chat_provider: provider_types.Provider,
    chat_model_ref: ?[]u8 = null,
    /// Durable identity so the daemon can store the generated description.
    workspace_id: []u8,
    local_thread_id: []u8,
};
pub const PendingApproval = struct {
    call_id: []u8,
    title: []u8,
    body: []u8,
    /// The request in its parts. Null from an older daemon; then title and
    /// body say what it is.
    request: ?*ApprovalParts = null,

    pub fn clone(self: PendingApproval, allocator: std.mem.Allocator) !PendingApproval {
        const call_id = try allocator.dupe(u8, self.call_id);
        errdefer allocator.free(call_id);
        const title = try allocator.dupe(u8, self.title);
        errdefer allocator.free(title);
        const body = try allocator.dupe(u8, self.body);
        errdefer allocator.free(body);
        return .{ .call_id = call_id, .title = title, .body = body, .request = if (self.request) |request| request.retain() else null };
    }

    pub fn deinit(self: PendingApproval, allocator: std.mem.Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.title);
        allocator.free(self.body);
        if (self.request) |request| request.release();
    }
};

/// `pending_approval.request`. It can be long and never changes, so copies of
/// the approval share it.
pub const ApprovalParts = struct {
    refs: std.atomic.Value(usize) = .init(1),
    parsed: std.json.Parsed(provider_types.ApprovalView),
    rest: ?std.json.Parsed(provider_types.ApprovalRestOffer) = null,

    /// Null when the daemon sent none, or one this version can't read.
    pub fn read(value: ?std.json.Value) ?*ApprovalParts {
        const object = value orelse return null;
        if (object != .object) return null;
        const page = std.heap.page_allocator;
        const parsed = std.json.parseFromValue(provider_types.ApprovalView, page, object, .{ .ignore_unknown_fields = true }) catch return null;
        var rest: ?std.json.Parsed(provider_types.ApprovalRestOffer) = null;
        if (object.object.get("rest")) |rest_val| if (rest_val == .object) {
            if (std.json.parseFromValue(provider_types.ApprovalRestOffer, page, rest_val, .{ .ignore_unknown_fields = true })) |parsed_rest| {
                if (parsed_rest.value.label.len > 0 and parsed_rest.value.text.len > 0 and parsed_rest.value.offer.len > 0) {
                    rest = parsed_rest;
                } else {
                    parsed_rest.deinit();
                }
            } else |_| {}
        };
        const self = page.create(ApprovalParts) catch {
            if (rest) |r| r.deinit();
            parsed.deinit();
            return null;
        };
        self.* = .{ .parsed = parsed, .rest = rest };
        return self;
    }

    pub fn retain(self: *ApprovalParts) *ApprovalParts {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *ApprovalParts) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.rest) |r| r.deinit();
        self.parsed.deinit();
        std.heap.page_allocator.destroy(self);
    }

    pub fn view(self: *const ApprovalParts) *const provider_types.ApprovalView {
        return &self.parsed.value;
    }

    pub fn restOffer(self: *const ApprovalParts) ?provider_types.ApprovalRestOffer {
        return if (self.rest) |r| r.value else null;
    }
};

/// What became of an answer to a request.
pub const ApprovalAnswer = enum {
    sent,
    /// On its way to another machine; its refusal comes back later.
    queued,
    /// That request is no longer the one waiting. Nothing was answered.
    gone,
    /// Pressed within the accidental-click guard window; try again shortly.
    too_early,
    failed,

    /// What the person is told where they answered.
    pub fn failure(self: ApprovalAnswer) ?[]const u8 {
        return switch (self) {
            .sent, .queued => null,
            .gone => provider_types.APPROVAL_GONE,
            .too_early => "Wait a moment before allowing the rest of this turn.",
            .failed => "Failed to send approval decision. Try again.",
        };
    }
};

/// Composer snapshots (queued follow-up pin, approval card) cached across
/// frames keyed on the owning send-state identity plus its ui_revision, so
/// steady-state rendering stops re-duplicating and freeing them every frame.
pub const PendingUiSnapshotCache = struct {
    followup_send_state: usize = 0,
    followup_revision: u64 = 0,
    followup_valid: bool = false,
    followups: std.ArrayList(FollowupCard) = .empty,
    approval_send_state: usize = 0,
    approval_revision: u64 = 0,
    approval_valid: bool = false,
    approval: ?PendingApproval = null,
    /// Names the drawn request (`approvalKeyLocked`); null once it is answered.
    approval_key: ?u64 = null,

    pub fn deinit(self: *PendingUiSnapshotCache, allocator: std.mem.Allocator) void {
        self.clearFollowups(allocator);
        self.followups.deinit(allocator);
        if (self.approval) |approval| approval.deinit(allocator);
        self.* = .{};
    }

    pub fn clearFollowups(self: *PendingUiSnapshotCache, allocator: std.mem.Allocator) void {
        for (self.followups.items) |card| allocator.free(card.line);
        self.followups.clearRetainingCapacity();
    }
};
pub const PendingDiffFile = struct {
    path: []u8,
    additions: i64,
    deletions: i64,
    patch: ?[]u8 = null,
    expanded: bool = false,
};
pub const PendingTimelineEvent = struct {
    role: ChatRole,
    author: []u8,
    body: []u8,
    /// GUI-authored timeline rows, such as an accepted provider steer, retain
    /// the attachments that were submitted alongside their text.
    images: std.ArrayList(ChatImageAttachment) = .empty,
    /// Daemon payload identity when the event carried one (`message` events);
    /// adopted into the projection row so the persistence flush keeps it.
    message_id: ?[]u8 = null,
    tool_call_id: ?[]u8 = null,
    tool_call_kind: ?provider_types.ToolCallKind = null,
    tool_call_status: ?provider_types.ToolCallStatus = null,
    /// Skills this tool call opened, drawn as chips under the row. Owned.
    skill_uses: []const skill_uses.SkillUse = &.{},
    /// Actual transcript update time; absent for legacy records.
    updated_at_ms: ?i64 = null,
    tool_call_title: ?[]u8 = null,
    tool_call_input: ?[]u8 = null,
    tool_call_output: ?[]u8 = null,
    tool_call_error: ?[]u8 = null,
    tool_call_locations: ?[]u8 = null,
    tool_call_raw: ?[]u8 = null,
    /// Accumulated child-agent transcript (JSON lines) for subagent calls.
    tool_call_transcript: ?[]u8 = null,
    /// Live partial text of the child block still being written. Display only:
    /// it never reaches `body` (and so never the durable row), and it is
    /// dropped once the completed block arrives in `tool_call_transcript`.
    tool_call_transcript_partial: ?[]u8 = null,
    /// Carries the card entrance across pending-to-committed promotion.
    transcript_card_started_ms: i64 = 0,
    /// Memoized measured transcript row height (whole-group height when this
    /// event opens a tool-call group), paired with the key that produced it.
    /// Long tool-heavy turns otherwise re-measure every pending body twice per
    /// frame, so frame cost scales with turn size. Guarded by SendState.mutex;
    /// written only by the chat panel's pending-stream walkers. -1 = unmeasured.
    measured_row_height: f32 = -1.0,
    measured_row_key: u64 = 0,

    pub fn deinit(self: *PendingTimelineEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.author);
        allocator.free(self.body);
        for (self.images.items) |*image| image.deinit(allocator);
        self.images.deinit(allocator);
        if (self.message_id) |value| allocator.free(value);
        skill_uses.free(allocator, self.skill_uses);
        if (self.tool_call_id) |value| allocator.free(value);
        if (self.tool_call_title) |value| allocator.free(value);
        if (self.tool_call_input) |value| allocator.free(value);
        if (self.tool_call_output) |value| allocator.free(value);
        if (self.tool_call_error) |value| allocator.free(value);
        if (self.tool_call_locations) |value| allocator.free(value);
        if (self.tool_call_raw) |value| allocator.free(value);
        if (self.tool_call_transcript) |value| allocator.free(value);
        if (self.tool_call_transcript_partial) |value| allocator.free(value);
        self.* = undefined;
    }
};
pub const SendResultPayload = struct {
    provider_thread_id: []const u8,
    reply_text: []const u8,
};

pub fn freePendingApproval(allocator: std.mem.Allocator, approval: *?PendingApproval) void {
    if (approval.*) |pending| {
        pending.deinit(allocator);
        approval.* = null;
    }
}

fn freePendingTimelineEvent(allocator: std.mem.Allocator, event: PendingTimelineEvent) void {
    var owned = event;
    owned.deinit(allocator);
}

fn freePendingTimelineEvents(allocator: std.mem.Allocator, events: *std.ArrayListUnmanaged(PendingTimelineEvent)) void {
    for (events.items) |event| freePendingTimelineEvent(allocator, event);
    events.deinit(allocator);
    events.* = .empty;
}

fn freePendingDiffFiles(allocator: std.mem.Allocator, files: *std.ArrayListUnmanaged(PendingDiffFile)) void {
    for (files.items) |file| {
        allocator.free(file.path);
        if (file.patch) |patch| allocator.free(patch);
    }
    files.deinit(allocator);
    files.* = .empty;
}

fn unixTimestampSeconds() i64 {
    return @divTrunc(unixTimestampMs(), std.time.ms_per_s);
}

fn unixTimestampMs() i64 {
    return platform_runtime.unixTimestampMs();
}

test "transcript rebuild completes Codex terminals a later snapshot no longer lists" {
    const allocator = std.testing.allocator;
    var thread = try ChatThread.init(allocator, "Codex snapshot rebuild");
    defer thread.deinit(allocator);
    const command_body =
        "bun serve.ts\n\nProvider: codex\nCodex item ID: exec-1\nProcess ID: 27749\nProvider thread ID: thread-a\nCWD: /tmp";
    try thread.messages.append(allocator, .{
        .role = .system,
        .author = try allocator.dupeSentinel(u8, "Background command", 0),
        .body = try allocator.dupeSentinel(u8, command_body, 0),
    });
    try thread.messages.append(allocator, .{
        .role = .system,
        .author = try allocator.dupeSentinel(u8, ChatThread.CODEX_BACKGROUND_SNAPSHOT_AUTHOR, 0),
        .body = try allocator.dupeSentinel(u8, "Provider thread ID: thread-a\nCodex item ID: exec-1", 0),
    });

    thread.rebuildBackgroundTasksFromMessages(allocator);
    try std.testing.expectEqual(@as(usize, 1), thread.background_tasks.items.len);
    try std.testing.expectEqual(BackgroundTaskStatus.running, thread.background_tasks.items[0].status);

    // A snapshot for another provider thread says nothing about this task.
    try thread.messages.append(allocator, .{
        .role = .system,
        .author = try allocator.dupeSentinel(u8, ChatThread.CODEX_BACKGROUND_SNAPSHOT_AUTHOR, 0),
        .body = try allocator.dupeSentinel(u8, "Provider thread ID: thread-b", 0),
    });
    for (thread.background_tasks.items) |task| task.deinit(allocator);
    thread.background_tasks.clearRetainingCapacity();
    thread.rebuildBackgroundTasksFromMessages(allocator);
    try std.testing.expectEqual(BackgroundTaskStatus.running, thread.background_tasks.items[0].status);

    try thread.messages.append(allocator, .{
        .role = .system,
        .author = try allocator.dupeSentinel(u8, ChatThread.CODEX_BACKGROUND_SNAPSHOT_AUTHOR, 0),
        .body = try allocator.dupeSentinel(u8, "Provider thread ID: thread-a", 0),
    });
    for (thread.background_tasks.items) |task| task.deinit(allocator);
    thread.background_tasks.clearRetainingCapacity();
    thread.rebuildBackgroundTasksFromMessages(allocator);
    try std.testing.expectEqual(@as(usize, 1), thread.background_tasks.items.len);
    try std.testing.expectEqual(BackgroundTaskStatus.completed, thread.background_tasks.items[0].status);
    try std.testing.expect(!thread.backgroundCommandIsRunning(command_body));
}

test "tool body sections keep blank lines until the next label" {
    const body = "Input:\n{\"prompt\":\"plan\"}\n\nOutput:\nFirst paragraph.\n\nSecond paragraph.\n\nTranscript:\n{\"type\":\"text\",\"text\":\"hi\"}\n{\"type\":\"tool_use\",\"id\":\"c1\"}";
    try std.testing.expectEqualStrings("First paragraph.\n\nSecond paragraph.", toolBodyField(body, "Output").?);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"text\":\"hi\"}\n{\"type\":\"tool_use\",\"id\":\"c1\"}", toolBodyField(body, "Transcript").?);
    const parsed = parseSubagentConversation(body);
    try std.testing.expectEqualStrings("First paragraph.\n\nSecond paragraph.", parsed.result);
    try std.testing.expect(parsed.transcript != null);
    try std.testing.expectEqualStrings("Input:\n{\"prompt\":\"plan\"}\n\nOutput:\nFirst paragraph.\n\nSecond paragraph.", toolBodyWithoutTranscript(body));
    try std.testing.expectEqualStrings("", toolBodyWithoutTranscript("Transcript:\n{}"));
    try std.testing.expectEqualStrings("Input:\nls", toolBodyWithoutTranscript("Input:\nls"));
}

test "a subagent card holding only its transcript is not titled by the section header" {
    const parsed = parseSubagentConversation("Transcript:\n{\"type\":\"text\",\"text\":\"Back at it.\"}\n");
    try std.testing.expectEqualStrings("Subagent", parsed.title);
    try std.testing.expect(parsed.title_is_fallback);
    try std.testing.expect(parsed.transcript != null);
}

test "looksLikeSubagentCard recovers persisted Claude and OpenCode rows" {
    try std.testing.expect(looksLikeSubagentCard("Cursor tool", .other,
        \\Tool:
        \\read_readme
        \\
        \\Input:
        \\{"description":"read_readme","subagent_type":"Explore","prompt":"Read README.md"}
        \\
        \\Output:
        \\Verde
    ));
    try std.testing.expect(looksLikeSubagentCard("MCP tool", .mcp,
        \\Tool:
        \\task
        \\
        \\Input:
        \\{"description":"list_provider_files","prompt":"List files"}
        \\
        \\Output:
        \\<task id="ses_abc123" state="completed"><task_result>acp.zig</task_result></task>
    ));
    try std.testing.expect(!looksLikeSubagentCard("Ran command", .execute, "Input:\nls\n\nOutput:\nok"));

    const parsed = parseSubagentConversation(
        \\Tool:
        \\task
        \\
        \\Input:
        \\{"description":"read_readme","prompt":"Read README.md. Reply in one sentence."}
        \\
        \\Output:
        \\<task id="ses_fab7bd" state="completed"><task_result>
        \\The repo is Verde.
        \\</task_result></task>
    );
    try std.testing.expectEqualStrings("read_readme", parsed.title);
    try std.testing.expectEqualStrings("Read README.md. Reply in one sentence.", parsed.prompt);
    try std.testing.expectEqualStrings("The repo is Verde.", parsed.result);
    try std.testing.expectEqualStrings("ses_fab7bd", parsed.session_id.?);
}
