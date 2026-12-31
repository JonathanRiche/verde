//! Native chat views. Byte counts and local/stream cursors are decimal strings.
const h = @import("host.zig");
const p = @import("projection.zig");
/// `index` is the image's position within its stored message (for `attachment_fetch`); null for drafts.
pub const Attachment = struct { local_id: []const u8, name: []const u8, mime: []const u8, byte_size: []const u8, attachment_id: ?[]const u8 = null, reference: ?[]const u8 = null, uploaded_bytes: []const u8 = "0", status: []const u8 = "local", @"error": ?h.LocalError = null, index: ?u32 = null };
/// Display fields parsed from the row body (desktop tool-row parity); `row.body` stays the raw text.
/// `title`: the "Tool:" section's first line without backticks, else the row author; a trailing copy
/// of the summary is dropped ("Edit `src/x.ts`" → "Edit"), and a title that was only the summary
/// becomes the author ("Ran command"). `summary`: one plain line (≤240 bytes) naming what the call
/// acts on (execute: command; read/edit/delete/move: path; search: pattern; fetch: url; mcp: tool
/// name; else a telling input field or the first input line); never raw JSON, never equal to the
/// title. `input`/`output`/`error`: the trimmed "Input:"/"Output:"/"Error:" sections. Null when absent.
/// `status`: pending, in_progress, completed, failed, cancelled (stopped), denied (somebody said no
/// when asked, so it didn't run; the title then ends in "denied") or unknown.
pub const Tool = struct { id: []const u8, kind: []const u8, status: []const u8, title: ?[]const u8 = null, summary: ?[]const u8 = null, input: ?[]const u8 = null, output: ?[]const u8 = null, @"error": ?[]const u8 = null };
/// A provider background task (desktop's background-command rows), one per task. `label`: the
/// command's first line. `status`: running, completed, failed or stopped (the latest event; a
/// Codex snapshot that drops the task completes it). `task_id`: the Verde task ID, else the
/// Codex item ID or process ID. Times are the start and end rows' `created_at_ms` when known.
pub const Background = struct { label: []const u8, status: []const u8, task_id: ?[]const u8 = null, started_at_ms: ?i64 = null, finished_at_ms: ?i64 = null };
/// A running background task for the bar above the composer; `row_id` is its transcript row.
pub const BackgroundTask = struct { row_id: []const u8, task_id: ?[]const u8 = null, label: []const u8, status: []const u8, started_at_ms: ?i64 = null };
/// `message_id` is the stored message's ID (null for optimistic rows or legacy rows without one).
/// `updated_at_ms` is the stored message's last update (null for live turn rows).
/// `kind` "background_task" rows carry `background`; their `body` is the command alone.
/// Who sent a user-side row when it was not the human (R6): `kind` is `companion` (or newer);
/// `name` is the name stored when it was sent (prefer the roster's current name for `companion_id`).
/// Kind `routine` (daemon-proven scheduled routine run): `schedule_id` names the schedule and `name`
/// is its current name, "" once deleted (label it "Routine"). Render such a row as a compact routine
/// event ("⏰ Routine · name · time"), not a user bubble; its `body` is already the routine's prompt
/// without the `<verde_schedule>` envelope.
pub const Sender = struct { kind: []const u8, companion_id: []const u8 = "", name: []const u8 = "", schedule_id: []const u8 = "" };
/// Who reacted (R8): `kind` is `user` (you, on any device) or `companion` (with its id and name).
pub const Reactor = struct { kind: []const u8, companion_id: ?[]const u8 = null, name: ?[]const u8 = null };
/// One emoji's chip under a message; `mine` is true when you reacted with it.
pub const Reaction = struct { emoji: []const u8, count: u32 = 0, mine: bool = false, reactors: []const Reactor = &.{} };
/// `sender`: null for the human's own rows and for assistant/tool/system rows.
/// `reactions`: emoji chips (R8), live-updated by `reaction` tail events and `chat_react`.
/// `reply_to`: the quoted passage this user row replies to, else null.
/// A passage a user message replies to (`chat.reply_to.v1`): `quote` from `message_id` in
/// `workspace_id`/`thread_id`, written by `author`. `host_id` is the host's runtime ID (null on
/// optimistic rows). The row's `body` is the user's own text only.
pub const ReplyTo = struct { host_id: ?[]const u8 = null, workspace_id: []const u8 = "", thread_id: []const u8 = "", message_id: []const u8, quote: []const u8, author: []const u8 = "" };
/// A skill this tool row opened (`chat.skill_uses.v1`), for a "🧩 Using skill: <name>" chip; show it
/// even while the tool rows are folded. Tapping depends on `open`: `companion` opens that skill in
/// the Skills tab of `companion_id` (`companion_skill_open {id: companion_id, name}`); `file` sends
/// `skill_open` with the row's `tool.id` and this `name`; `none` (or anything newer) is a plain
/// label. `path` is the host path for display, "" when unknown.
pub const SkillUse = struct { name: []const u8, path: []const u8 = "", companion_id: []const u8 = "", open: []const u8 = "none" };
/// An exchange with another chat (a crew or another companion) in a companion's chat that the human
/// was not part of. `id` is the same on every row of one exchange; `name` is the other chat's title
/// or companion name, "" when unknown ("another chat"); `thread_id` is "" when unknown.
pub const CrewExchange = struct { id: []const u8, name: []const u8 = "", thread_id: []const u8 = "" };
/// What a row Verde itself wrote stands for. `kind` is `delegation` (or newer): the user left the
/// decision `decision_id` to a companion. `state` is `delegated` (it still decides), `decided`,
/// `returned` (it waits for the user again), `closed`, or newer. `topic` is null for a private
/// chat's question. An older host says no state: then it is `delegated` and `companion_name` may be "".
pub const SystemEvent = struct { kind: []const u8 = "", decision_id: []const u8 = "", companion_id: []const u8 = "", companion_name: []const u8 = "", topic: ?[]const u8 = null, state: []const u8 = "" };
/// `system_event`: set on `role` "system" rows that are such an event; draw one muted line, no bubble
/// and no edit, resend or reply. `body` is already safe text ("Delegated to Moss: Map size"), never
/// the instruction the companion got.
/// `skill_uses`: one entry per skill, on the row that first opened it in its turn.
/// `crew_exchange`: set by the host on rows to fold together by its `id` into one line; null rows show
/// normally. On live rows it goes away as soon as the human writes in that turn.
pub const Row = struct { id: []const u8, role: []const u8, kind: []const u8 = "message", author: []const u8 = "", body: []const u8, created_at_ms: ?i64 = null, delivery: []const u8 = "committed", attachments: []const Attachment = &.{}, tool: ?Tool = null, message_id: ?[]const u8 = null, background: ?Background = null, updated_at_ms: ?i64 = null, sender: ?Sender = null, reactions: []const Reaction = &.{}, reply_to: ?ReplyTo = null, skill_uses: []const SkillUse = &.{}, crew_exchange: ?CrewExchange = null, system_event: ?SystemEvent = null };
/// `crew`: the turn is only an exchange with another chat, with nothing in it for the human (yet).
/// `not_asking`: true while covered actions run without asking for the rest of this turn.
pub const Turn = struct { turn_id: []const u8, status: []const u8, after_seq: []const u8 = "0", started_at_ms: ?i64 = null, elapsed_ms: i64 = 0, stop_pending: bool = false, crew: bool = false, not_asking: bool = false };
/// Host offer for the "Allow the rest of this turn" button on this approval card.
pub const ApprovalRest = struct { label: []const u8, text: []const u8, offer: []const u8 };
/// What an approval asks, in the parts the daemon makes once for every app
/// (`daemon/approval_request.zig`): `text` first, then `warnings` and `notes`, then `says` under
/// `speaker`'s name. `exact` is false when `text` is marked or cut, so Copy needs `approval_text`.
pub const ApprovalRequest = struct { kind: []const u8, text: []const u8, exact: bool = false, whole: bool = false, speaker: []const u8 = "", says: ?[]const u8 = null, notes: []const []const u8 = &.{}, warnings: []const []const u8 = &.{}, rest: ?ApprovalRest = null };
/// `request` is null from an older host: then `body` is all there is. `real` is the request's real
/// text once `approval_text` got it.
pub const Approval = struct { turn_id: []const u8, call_id: []const u8, title: []const u8, body: []const u8, resolution: []const u8 = "idle", @"error": ?h.LocalError = null, request: ?ApprovalRequest = null, real: ?[]const u8 = null };
pub const Followup = struct { id: []const u8, kind: []const u8, state: []const u8 = "pending", delivery: []const u8 = "unsent", turn_id: []const u8, steer_id: []const u8, next_turn_id: []const u8, text: []const u8, attachments: []const Attachment = &.{}, voice: bool = false, paused: bool = false, can_retry: bool = false, can_pull_back: bool = true, can_dismiss: bool = false, can_send_again: bool = false, checking: bool = false, @"error": ?h.LocalError = null };
pub const Selection = struct { provider: ?[]const u8 = null, model: ?[]const u8 = null, effort: ?[]const u8 = null, access: ?[]const u8 = null, speed: ?[]const u8 = null };
pub const Choice = struct { id: []const u8, label: []const u8, enabled: bool = true, reason: ?[]const u8 = null, favorite: bool = false };
/// `unusable`: the agents this phone can't use, with the reason, for the picker; empty otherwise.
/// `default_model_label`: the concrete model behind the provider's `default` model choice (e.g.
/// "Opus 5.6"), from the host's model list or the provider's built-in default; null when the
/// catalog has no `default` choice or the provider resolves it from its own config.
/// `default_effort_label`: the same for the `""` effort choice; null while hosts do not report the
/// provider's per-model default effort (the CLI applies it), which is true of every provider today.
pub const Catalogs = struct { models: []const Choice = &.{}, efforts: []const Choice = &.{}, access: []const Choice = &.{}, speeds: []const Choice = &.{}, slash: []const Choice = &.{}, unusable: []const Choice = &.{}, default_model_label: ?[]const u8 = null, default_effort_label: ?[]const u8 = null };
pub const Draft = struct { revision: []const u8, text: []const u8, attachments: []const Attachment, persisted: bool };
pub const Mention = struct { path: []const u8, label: []const u8 };
pub const ShellConfirmation = struct { id: []const u8, command: []const u8, cwd: []const u8 };
pub const UsageLimit = struct { label: []const u8, percent_left: u8, reset: []const u8 };
pub const UsageStat = struct { label: []const u8, value: []const u8 };
pub const Usage = struct { provider: []const u8, limits: []const UsageLimit = &.{}, stats: []const UsageStat = &.{}, recent: []const UsageStat = &.{} };
pub const Page = struct { has_older: bool, cursor: ?[]const u8, loading: bool, has_newer: bool = false, newer_cursor: ?[]const u8 = null, detached_from_tail: bool = false };
pub const FindMatch = struct { message_id: []const u8, match_count: u32 };
/// Occurrence indices are one-based; zero means the query has no matches.
pub const Find = struct {
    active: bool,
    query: []const u8,
    case_sensitive: bool,
    include_tools: bool,
    loading: bool,
    loaded_only: bool,
    capped: bool,
    total_occurrences: u32,
    active_occurrence_index: u32,
    active_message_id: ?[]const u8,
    active_match_in_message: u32,
    matches: []const FindMatch,
};
/// `background_tasks`: the thread's running background tasks, oldest first, for the bar above the composer.
/// `host`: the machine the child runs on; null when it is this host.
pub const LinkedAgent = struct { link_id: []const u8 = "", workspace_id: []const u8 = "", local_thread_id: []const u8 = "", title: []const u8 = "", provider: []const u8 = "", model: []const u8 = "", status: []const u8 = "idle", status_label: []const u8 = "Idle", summary: []const u8 = "", updated_at_ms: i64 = 0, hidden: bool = false, needs_you: bool = false, host: ?@import("companion.zig").LinkHost = null };
/// A provider subagent (e.g. a child of Claude's Agent tool) in the thread's transcript, as desktop's
/// Agents panel lists them. `row_id`: its transcript row. `tool_call_id`: null for older saved rows
/// stored without one. `status`: running, completed, failed, aborted or unknown. `updated_at_ms`:
/// the stored row's last update, else its creation; null for live turn rows.
pub const Subagent = struct { row_id: []const u8 = "", tool_call_id: ?[]const u8 = null, title: []const u8 = "Subagent", status: []const u8 = "unknown", status_label: []const u8 = "Unknown", updated_at_ms: ?i64 = null };
/// Read-only transcript view of a provider subagent (`subagent:<encoded [ws, thread, ...refs]>`).
pub const SubagentView = struct { title: []const u8 = "Subagent", status: []const u8 = "unknown", status_label: []const u8 = "Unknown", running: bool = false, rows: []const Row = &.{}, found: bool = false };
/// `links`: linked child chats from the host (`chat.links.list`). `subagents`: provider subagents
/// from the transcript, newest first; filled only in the thread view, where running ones count as
/// waiting (and working) while the turn is active.
pub const Orchestration = struct { links: []const LinkedAgent = &.{}, loaded: bool = false, loading: bool = false, @"error": ?h.LocalError = null, waiting_count: u32 = 0, working_count: u32 = 0, approval_count: u32 = 0, input_count: u32 = 0, needs_you: bool = false, title: []const u8 = "", summary: []const u8 = "", subagents: []const Subagent = &.{} };
pub const ThreadView = struct { thread: p.ThreadSummary, rows: []const Row, page: Page, turn: ?Turn, approval: ?Approval, usage: ?Usage, stale: bool, @"error": ?h.LocalError, background_tasks: []const BackgroundTask = &.{}, orchestration: ?Orchestration = null, find: ?Find = null };
/// The composer's pending reply (`composer_reply`), shown above the input with a cancel; saved with the draft.
pub const Reply = struct { message_id: []const u8, quote: []const u8, author: []const u8 = "" };
/// `reply`: the pending reply the next send carries, else null. `can_reply`: the host accepts
/// replies (`chat.reply_to.v1`); hide Reply when false.
pub const ComposerView = struct { draft: Draft, selection: Selection, catalogs: Catalogs, mentions: []const Mention, provider_ready: bool, can_send: bool, can_stop: bool, send_operation: ?h.Operation, followup: ?Followup, shell_confirmation: ?ShellConfirmation, @"error": ?h.LocalError, reply: ?Reply = null, can_reply: bool = false, can_ask: bool = false };
