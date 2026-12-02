//! Rewind a chat to before one of its user messages.
//!
//! The daemon keeps per-turn checkpoints of exactly the files each turn
//! changed (before and after copies in a private object store). A rewind cuts
//! the conversation at the chosen user message (Claude: a fork of the
//! provider session that ends before it) and puts back the files this chat
//! changed from that point on, but only files whose current content is still
//! exactly what this chat left. Anything changed since by the user or another
//! chat, or being edited by another chat right now, is never overwritten; it
//! is listed and kept as is. Nothing touches HEAD, the index, or refs.
//!
//! Methods (paired-device scope in brackets):
//! - `chat.rewind.preview` PreviewRequest -> PreviewResult [chat:write + repository:read]
//! - `chat.rewind.apply`   ApplyRequest -> ApplyResult     [owner only in v1]
//! - `chat.rewind.undo`    UndoRequest -> UndoResult       [owner only in v1]
//!
//! Apply and undo write the user's working tree, so v1 keeps them off the
//! paired-device allowlist (desktop owner only); preview is read-only apart
//! from freezing an in-memory plan.
//!
//! Flow: `preview` freezes a plan (at most `MAX_PLANS` per daemon, one hour)
//! and returns `plan_id`. `apply` echoes it with the files to restore
//! (repository root + repository-relative path from the preview, nothing
//! else is accepted) and whether to cut the conversation. Each file is
//! re-checked just before it is written; a file that changed since the
//! preview is skipped with `changed_since_preview`. `undo` reverses a rewind
//! until the chat's next turn starts; it too never overwrites a file changed
//! since the rewind.
//!
//! Errors: `invalid_params`, `resource_not_found` (unknown thread or
//! message; for `undo`, a rewind id this chat never had), `conflict` (the chat is running, another rewind is in progress,
//! or the chat changed since the preview), `plan_expired`,
//! `conversation_unsupported`, `conversation_fork_failed` (nothing was
//! changed), `undo_unavailable` (the next turn already started or the rewind
//! is not undoable), `store_unavailable`.
//!
//! Journal: apply and undo publish `chat_thread` for the thread; clients
//! refetch it. The apply/undo result also carries a bounded transcript tail.
//!
//! The daemon owns what a rewind changed. A client state save
//! (`state.snapshot.replace`, `chat.thread.upsert`) built before it saw a
//! rewind cannot bring rewound rows back (by id, or anything at or after
//! the cut while Undo is offered), move or drop the note, or write the old
//! provider session back; while an apply is in progress a save leaves the
//! transcript alone. After an Undo such a save cannot bring the note back,
//! remove the restored turns' rows, or write the branch session back.

const std = @import("std");
const store_protocol = @import("store_protocol.zig");

pub const METHOD_PREVIEW: []const u8 = "chat.rewind.preview";
pub const METHOD_APPLY: []const u8 = "chat.rewind.apply";
pub const METHOD_UNDO: []const u8 = "chat.rewind.undo";
pub const CAPABILITY: []const u8 = @import("protocol.zig").CHAT_REWIND_CAPABILITY;

/// Files listed in one preview; more are counted in `files_omitted`.
pub const MAX_PREVIEW_FILES: usize = 500;
/// Files one apply request may name.
pub const MAX_APPLY_FILES: usize = MAX_PREVIEW_FILES;
/// Plans kept per daemon (oldest evicted) and their lifetime.
pub const MAX_PLANS: usize = 16;
pub const PLAN_TTL_MS: i64 = 60 * 60 * 1000;
/// "Edit from here" text returned with a preview/apply.
pub const MAX_PROMPT_TEXT_BYTES: usize = 64 * 1024;

pub const ERR_PLAN_EXPIRED: []const u8 = "plan_expired";
pub const ERR_CONVERSATION_UNSUPPORTED: []const u8 = "conversation_unsupported";
pub const ERR_CONVERSATION_FORK_FAILED: []const u8 = "conversation_fork_failed";
pub const ERR_UNDO_UNAVAILABLE: []const u8 = "undo_unavailable";

pub const PreviewRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// `message_id` of the user message to rewind to (it is removed too).
    message_id: []const u8,
};

pub const ConversationMode = enum {
    /// The provider forks its own session at the message (Claude).
    native,
    /// Only files can be rewound for this chat (`conversation_note` says why).
    unsupported,
};

pub const FileStatus = enum {
    /// Current content is exactly what this chat left: restorable.
    restore,
    /// Already back to how it was; nothing to do.
    already,
    /// Changed since by the user, another chat, or between this chat's
    /// turns: kept as is.
    changed_since,
    /// Another chat's running turn is editing it: excluded.
    busy,
    /// Another chat made this change while this chat was working: kept.
    other_chat,
    /// No usable saved copy (too large, a link, a git filter, expired).
    unrestorable,
};

pub const FileAction = enum {
    /// Put back the earlier content.
    write,
    /// Delete a file this chat created.
    delete,
    /// Recreate a file this chat deleted.
    create,
};

pub const Attribution = enum { mine, shared, unclear, theirs };

pub const PreviewFile = struct {
    /// Opaque repository id (absolute root on the daemon host); echo back.
    root: []const u8,
    /// Display name of the repository.
    repo_name: []const u8,
    /// Repository-relative, `/`-separated.
    path: []const u8,
    status: FileStatus,
    action: FileAction,
    attribution: Attribution,
    /// Ticked by default (only clean `restore` files this chat owns).
    default_selected: bool,
    /// Only `restore` files can be selected in v1.
    selectable: bool,
    /// One-line explanation; empty for a plain restore.
    reason: []const u8 = "",
    /// Title of another chat involved (busy / changed since), if known.
    other_chat: ?[]const u8 = null,
    /// The rewound changes were committed since; restoring leaves an
    /// uncommitted revert.
    committed_since: bool = false,
};

pub const PreviewResult = struct {
    plan_id: []const u8,
    /// Transcript rows removed (the message and everything after it).
    removed_messages: u32,
    /// Turns rewound (the message's turn and every later one).
    removed_turns: u32,
    conversation_mode: ConversationMode,
    /// One line about the conversation half ("Claude continues from the
    /// earlier point", or why it is unavailable).
    conversation_note: []const u8,
    /// The message's text, for "Edit from here" (bounded).
    prompt_text: []const u8,
    files: []const PreviewFile = &.{},
    /// `already` files are counted, not listed.
    already_count: u32 = 0,
    files_omitted: u32 = 0,
    /// Rewound turns with no saved file copies (before this feature, expired,
    /// or the copy failed); their file changes cannot be put back.
    turns_without_checkpoint: u32 = 0,
    notes: []const []const u8 = &.{},
};

pub const ApplyFile = struct {
    root: []const u8,
    path: []const u8,
};

pub const ApplyRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    plan_id: []const u8,
    /// Cut the transcript and fork the provider session. False rewinds files
    /// only and keeps the conversation.
    conversation: bool = true,
    files: []const ApplyFile = &.{},
};

pub const SkippedFile = struct {
    root: []const u8,
    path: []const u8,
    /// `changed_since_preview`, `not_restorable`, `unsafe_path`,
    /// `missing_copy`, `write_failed`, `not_in_plan`.
    reason: []const u8,
};

pub const ApplyResult = struct {
    /// Empty when `applied` is false.
    rewind_id: []const u8,
    /// False: a files-only rewind could put back none of the files (all are
    /// in `skipped`); nothing was recorded, the transcript is unchanged and
    /// there is nothing to undo.
    applied: bool = true,
    restored: []const ApplyFile = &.{},
    skipped: []const SkippedFile = &.{},
    /// The rewound message's text, for "Edit from here".
    prompt_text: []const u8 = "",
    store_revision: u64,
    /// Bounded transcript tail after the rewind (`message_offset` set).
    thread: store_protocol.Thread,
};

pub const UndoRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    rewind_id: []const u8,
};

pub const UndoResult = struct {
    rewind_id: []const u8,
    restored: []const ApplyFile = &.{},
    /// Files changed since the rewind; left as they are.
    kept: []const ApplyFile = &.{},
    store_revision: u64,
    thread: store_protocol.Thread,
};

test "rewind protocol round-trips its requests and results" {
    const allocator = std.testing.allocator;
    const request: ApplyRequest = .{
        .workspace_id = "ws",
        .local_thread_id = "t",
        .plan_id = "plan-1",
        .conversation = false,
        .files = &.{.{ .root = "/repo", .path = "a/b.txt" }},
    };
    const json = try std.json.Stringify.valueAlloc(allocator, request, .{});
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(ApplyRequest, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a/b.txt", parsed.value.files[0].path);
    try std.testing.expect(!parsed.value.conversation);

    const preview: PreviewResult = .{
        .plan_id = "p",
        .removed_messages = 6,
        .removed_turns = 3,
        .conversation_mode = .native,
        .conversation_note = "Claude continues from the earlier point",
        .prompt_text = "fix it",
        .files = &.{.{
            .root = "/repo",
            .repo_name = "repo",
            .path = "x.zig",
            .status = .changed_since,
            .action = .write,
            .attribution = .mine,
            .default_selected = false,
            .selectable = false,
            .reason = "changed since this chat's last edit",
        }},
    };
    const preview_json = try std.json.Stringify.valueAlloc(allocator, preview, .{});
    defer allocator.free(preview_json);
    try std.testing.expect(std.mem.indexOf(u8, preview_json, "\"status\":\"changed_since\"") != null);
    const back = try std.json.parseFromSlice(PreviewResult, allocator, preview_json, .{});
    defer back.deinit();
    try std.testing.expectEqual(FileStatus.changed_since, back.value.files[0].status);
    try std.testing.expectEqual(ConversationMode.native, back.value.conversation_mode);
}
