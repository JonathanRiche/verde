//! Local revision-1 wire shapes. Tagged unions are flattened by the native codecs.
//! Engine state is deliberately excluded; counters on the wire are decimal strings.
const std = @import("std");
const host = @import("host.zig");
const files = @import("files.zig");
const downloads = @import("downloads.zig");
const schedules = @import("schedules.zig");
const peer_intro = @import("peer_intro.zig");
pub const Config = host.Config;
pub const Lifecycle = host.Lifecycle;
pub const LocalError = host.LocalError;
pub const Operation = host.Operation;
pub const TransportFailure = host.TransportFailure;
pub const PlatformFailure = host.PlatformFailure;
pub const Header = struct { name: []const u8, value: []const u8 };
pub const Tls = struct { origin: []const u8, spki_sha256: []const u8 };
pub const VtModes = struct { application_cursor: bool, bracketed_paste: bool };
pub const AttachmentInput = struct { local_id: []const u8, name: []const u8, mime: []const u8, byte_size: []const u8, bytes_base64: []const u8 };
pub const QuestionResponse = struct { id: []const u8, selected: []const []const u8, other: ?[]const u8 = null, text: ?[]const u8 = null };
/// "Remember for similar decisions": the card's own `remember` offer, copied as it is. An empty
/// `runtime_id` is the host itself.
pub const QuestionRemember = struct { runtime_id: []const u8 = "", workspace_id: []const u8, decision_type: []const u8 };
pub const Event = union(enum) {
    question_list: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, thread_id: ?[]const u8 = null },
    question_answer: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, answers: []const QuestionResponse, action: ?[]const u8 = null, remember: ?QuestionRemember = null },
    sign_out: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, host_id: []const u8 },
    forget_host: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, host_id: []const u8 },
    start: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, foreground: bool, network_available: bool },
    foreground: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64 },
    /// `grace_ms`: how long to hold a ready connection (default and maximum 30 000); 0 ends a hold.
    background: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, grace_ms: ?u32 = null },
    shutdown: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64 },
    network_changed: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, available: bool, network_id: []const u8 },
    /// This app's allowlisted troubleshooting record (`device.client_info.v1`); send at start and on every foreground.
    /// `notification_permission`: granted, denied, not_determined or provisional; null fields are unknown.
    client_info: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, platform: []const u8, app_version: []const u8, build: []const u8, os_version: []const u8 = "", device_model: []const u8 = "", locale: []const u8 = "", notification_permission: ?[]const u8 = null, app_lock_enabled: ?bool = null, background_restricted: ?bool = null, battery_optimized: ?bool = null, companion_bubble: ?bool = null },
    http_response: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, generation: []const u8, status: ?u16, headers: []const Header, body_base64: ?[]const u8, @"error": ?TransportFailure },
    ws_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, socket_id: []const u8, generation: []const u8, protocol: []const u8 },
    ws_message: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, socket_id: []const u8, generation: []const u8, text: []const u8 },
    ws_closed: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, socket_id: []const u8, generation: []const u8, code: ?u16, clean: bool, @"error": ?TransportFailure },
    timer_fired: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, timer_id: []const u8, generation: []const u8 },
    secure_store_value: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, generation: []const u8, key: []const u8, value_base64: ?[]const u8, @"error": ?PlatformFailure },
    secure_store_done: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, generation: []const u8, key: []const u8, @"error": ?PlatformFailure },
    tls_peer: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, generation: []const u8, origin: []const u8, spki_sha256: []const u8, system_trusted: bool, @"error": ?TransportFailure = null },
    terminal_applied: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, generation: []const u8, terminal_id: []const u8, grid_revision: []const u8, @"error": ?PlatformFailure },
    terminal_reply: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, terminal_id: []const u8, bytes_base64: []const u8 },
    pair: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, link: []const u8, device_label: []const u8, client_nonce: []const u8 },
    trust_decision: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, proposal_id: []const u8, accept: bool },
    retry_connection: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    chat_react: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, emoji: []const u8, on: bool },
    chat_watch: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, on: bool },
    focus: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: ?[]const u8, thread_id: ?[]const u8, terminal_id: ?[]const u8 },
    history_search: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, query: []const u8, workspace_id: ?[]const u8 },
    history_load_more: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    shell_confirm: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, confirmation_id: []const u8, accept: bool },
    terminal_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, cwd: ?[]const u8, cols: u16, rows: u16 },
    thread_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    chat_find_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    chat_find_query: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, query: []const u8, case_sensitive: bool = false, include_tools: bool = false },
    chat_find_step: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, direction: []const u8 },
    chat_find_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    thread_load_newer: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    jump_to_latest: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    thread_load_older: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    draft_attachment_chunk: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, local_id: []const u8, offset: u64, data_base64: []const u8 },
    draft_set: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, text: []const u8, attachments: []const AttachmentInput },
    composer_select: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, provider: ?[]const u8, model: ?[]const u8, effort: ?[]const u8, access: ?[]const u8, speed: ?[]const u8 },
    /// Sets the pending reply (a quoted passage of `message_id` in this thread); an empty `message_id` clears it.
    composer_reply: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, quote: []const u8 = "", author: []const u8 = "" },
    send: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, draft_revision: []const u8, voice: bool = false },
    turn_cancel: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8 },
    turn_ask_again: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8 },
    followup_submit: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, draft_revision: []const u8, kind: enum { queue, steer, interrupt, ask }, voice: bool = false },
    followup_retry: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, followup_id: []const u8 },
    followup_send_again: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, followup_id: []const u8 },
    followup_dismiss: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, followup_id: []const u8, restore_to_draft: bool = false },
    followup_pull_back: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, followup_id: []const u8 },
    followup_cancel: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, followup_id: []const u8 },
    approval_decide: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8, call_id: []const u8, decision: enum { approve, deny, approve_rest } },
    approval_text: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8, call_id: []const u8 },
    shell_prepare: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, command: []const u8 },
    slash_search: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, query: []const u8 },
    slash_run: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, command: []const u8, args: []const u8 },
    mention_search: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, query: []const u8 },
    terminal_attach: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, terminal_id: []const u8 },
    terminal_detach: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, terminal_id: []const u8 },
    terminal_kill: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, terminal_id: []const u8 },
    terminal_resize: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, terminal_id: []const u8, cols: u16, rows: u16 },
    push_register: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, platform: []const u8, send_token: []const u8, key_seed_base64: []const u8 },
    thread_rename: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, title: []const u8 },
    thread_pin: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, pinned: bool },
    thread_review: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, reviewed_at_ms: ?i64 = null },
    thread_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    thread_sync: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    thread_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, provider: []const u8, model: ?[]const u8 = null, effort: ?[]const u8 = null, access: ?[]const u8 = null, speed: ?[]const u8 = null },
    new_chat_select: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, provider: ?[]const u8 = null, model: ?[]const u8 = null, effort: ?[]const u8 = null, access: ?[]const u8 = null, speed: ?[]const u8 = null },
    links_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, slug: []const u8 },
    workspace_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, path: []const u8, label: ?[]const u8 = null },
    workspace_rename: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, label: []const u8 },
    workspace_identity: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, icon_index: ?u8 = null, color_index: ?u8 = null },
    workspace_archive: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, archived: bool },
    workspace_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8 },
    directory_list: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, path: ?[]const u8 = null },
    git_status_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    git_push: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: []const u8 },
    git_retry: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    git_summary_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8 },
    git_review_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8 },
    git_message_generate: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, review_id: []const u8, selections: ?[]const @import("git_models.zig").RepoSelection = null },
    git_commit: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, review_id: []const u8, message: []const u8, selections: []const @import("git_models.zig").RepoSelection, push: bool = false, new_branch: bool = false, branch_name: ?[]const u8 = null },
    git_pull_push: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: []const u8 },
    git_config_set: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, commit_message_provider: ?[]const u8 = null, commit_message_model: ?[]const u8 = null, commit_default_action: ?[]const u8 = null },
    git_pr_prepare: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, root: ?[]const u8 = null },
    git_pr_message: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    git_pr_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, text: []const u8, draft: bool = false },
    git_pr_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    workspace_files_list: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: ?[]const u8 = null, path: ?[]const u8 = null },
    workspace_file_read: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: []const u8, path: []const u8, full: bool = false },
    workspace_preview_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8 },
    workspace_changes_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8 },
    workspace_changes_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8 },
    workspace_file_patch: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: []const u8, path: []const u8, context_lines: ?u32 = null },
    workspace_file_save: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, root: []const u8, path: []const u8, content: []const u8, base_sha256: ?[]const u8 = null, overwrite: bool = false },
    file_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, path: []const u8, kind: files.Kind, max_bytes: u32 },
    download_start: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, download_id: []const u8, path: []const u8, transport: downloads.Transport = .app, @"resume": ?downloads.Resume = null },
    download_retry: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, download_id: []const u8 },
    download_cancel: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, download_id: []const u8 },
    download_dismiss: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, download_id: []const u8 },
    download_response: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, status: u16, headers: []const Header },
    download_progress: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, position: i64 },
    download_done: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, effect_id: []const u8, position: i64, @"error": ?TransportFailure },
    companion_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    companion_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, name: []const u8, look: ?[]const u8 = null, shape: ?[]const u8 = null, color: ?[]const u8 = null, autonomy: ?[]const u8 = null, provider: []const u8, model: []const u8, orders: ?[]const u8 = null, effort: ?[]const u8 = null, speed: ?[]const u8 = null },
    companion_update: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, revision: ?i64 = null, name: ?[]const u8 = null, look: ?[]const u8 = null, shape: ?[]const u8 = null, color: ?[]const u8 = null, scope: ?[]const u8 = null, scope_workspace_ids: ?[]const []const u8 = null, autonomy: ?[]const u8 = null, provider: ?[]const u8 = null, model: ?[]const u8 = null, orders: ?[]const u8 = null, sort_index: ?i64 = null, lead: ?bool = null, routines_freely: ?bool = null, effort: ?[]const u8 = null, speed: ?[]const u8 = null },
    companion_delete: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_set_active: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_new_conversation: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_activity_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, limit: ?u32 = null, before_ms: ?i64 = null },
    companion_memory_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_needs_you_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: ?[]const u8 = null },
    companion_crew_index_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    companion_memory_write: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, file: []const u8, body: []const u8, expected_fingerprint: ?[]const u8 = null },
    companion_memory_undo: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, memory_id: []const u8 },
    companion_skills_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_skill_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, name: []const u8 },
    companion_skill_write: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, name: []const u8, content: []const u8, expected_fingerprint: ?[]const u8 = null },
    companion_skill_remove: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, name: []const u8 },
    companion_files_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, shared_by: []const u8 = "" },
    companion_files_more: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    companion_routine_resolve: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, schedule_id: []const u8, approve: bool },
    companion_access_resolve: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, request_id: []const u8, action: []const u8 },
    companion_self_change_resolve: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, request_id: []const u8, approve: bool },
    companion_decision_update: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, decision_id: []const u8, action: []const u8, snooze_ms: ?i64 = null, note: ?[]const u8 = null },
    companion_ask: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, text: []const u8, workspace_id: ?[]const u8 = null, thread_id: ?[]const u8 = null },
    companion_rules_load: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8 },
    companion_rule_upsert: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, id: ?[]const u8 = null, scope: []const u8, workspace_id: ?[]const u8 = null, thread_id: ?[]const u8 = null, text: []const u8, manual_only: ?bool = null, no_watch: ?bool = null, no_link: ?bool = null, source_workspace_id: ?[]const u8 = null, source_thread_id: ?[]const u8 = null, source_message_id: ?[]const u8 = null },
    companion_rule_delete: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, id: []const u8 },
    companion_commitments_load: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, include_resolved: ?bool = null },
    companion_change_load: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, change_id: ?[]const u8 = null, tool_call_id: ?[]const u8 = null, workspace_id: ?[]const u8 = null, thread_id: ?[]const u8 = null },
    companion_commitment_update: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, id: []const u8, status: ?[]const u8 = null, text: ?[]const u8 = null },
    companion_delegations: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: ?[]const u8 = null },
    companion_delegation_upsert: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, id: ?[]const u8 = null, runtime_id: ?[]const u8 = null, workspace_id: []const u8, decision_type: []const u8, label: ?[]const u8 = null, enabled: ?bool = null, revision: ?i64 = null },
    companion_delegation_delete: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: []const u8, id: []const u8 },
    companion_decision_audit: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: ?[]const u8 = null, before_ms: ?i64 = null, before_id: ?[]const u8 = null, limit: ?u32 = null },
    voice_providers_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    voice_provider_configure: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, provider: []const u8, api_key: ?[]const u8 = null, model: ?[]const u8 = null, voice: ?[]const u8 = null, make_default: ?bool = null },
    voice_request_submit: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, prompt: []const u8 },
    voice_request_cancel: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, turn_id: []const u8 },
    voice_session_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, provider: ?[]const u8 = null, model: ?[]const u8 = null, voice: ?[]const u8 = null, companion_id: ?[]const u8 = null },
    companion_transcript_save: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, session_id: []const u8, messages: []const @import("companion.zig").TranscriptMessage },
    companion_brain_switch: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, companion_id: ?[]const u8 = null, provider: []const u8, model: []const u8, effort: ?[]const u8 = null, speed: ?[]const u8 = null, brief: ?bool = null },
    attachment_fetch: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, message_id: []const u8, index: u32 },
    attachment_release: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, key: []const u8 },
    skill_open: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, tool_call_id: []const u8, name: []const u8 },
    skill_close: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    peer_intro_status: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    peer_intro_grant: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, peer_runtime_id: []const u8, peer_label: []const u8, preset: ?[]const u8 = null, force_reintroduce: bool = false },
    peer_intro_accept: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, target_runtime_id: []const u8, target_instance_id: ?[]const u8 = null, target_label: []const u8, grant_id: []const u8, pairing_token: []const u8, expires_at_ms: ?i64 = null, endpoints: []const peer_intro.Endpoint, force_reintroduce: bool = false },
    peer_intro_clear_grant: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    signin_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8 },
    signin_decide: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, request_id: []const u8, match_code: []const u8, allow: bool, remember: bool, preset: []const u8 },
    signin_revoke: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, device_id: []const u8 },
    companion_crew_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: []const u8, thread_id: []const u8, fresh: bool = false },
    schedule_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, workspace_id: ?[]const u8 = null },
    schedule_create: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, name: ?[]const u8 = null, prompt: []const u8, target: schedules.Target, repeat: schedules.Repeat, enabled: ?bool = null, parent_workspace_id: ?[]const u8 = null, parent_thread_id: ?[]const u8 = null, created_by: ?[]const u8 = null },
    schedule_update: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8, name: ?[]const u8 = null, prompt: ?[]const u8 = null, target: ?schedules.Target = null, repeat: ?schedules.Repeat = null, enabled: ?bool = null },
    schedule_delete: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    schedule_run: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, id: []const u8 },
    insights_refresh: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, parts: []const u8 = "all", range: ?[]const u8 = null, provider: ?[]const u8 = null, model: ?[]const u8 = null, tz_offset_min: ?i32 = null, refresh: bool = false },
    push_received: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8, kind: []const u8 },
    terminal_input: struct { api_version: u32 = 1, now_ms: i64, wall_time_ms: i64, intent_id: []const u8, terminal_id: []const u8, vt_modes: VtModes, input: struct { kind: enum { text, key, paste }, text: ?[]const u8 = null, key: ?[]const u8 = null, ctrl: bool, alt: bool, shift: bool } },
};
pub const Effect = union(enum) {
    http_request: struct { effect_id: []const u8, generation: []const u8, method: []const u8, url: []const u8, headers: []const Header, body_base64: ?[]const u8, timeout_ms: u32, max_response_bytes: u32, tls: Tls },
    http_cancel: struct { effect_id: []const u8, generation: []const u8, request_id: []const u8 },
    ws_open: struct { effect_id: []const u8, generation: []const u8, url: []const u8, protocols: []const []const u8, tls: Tls, max_message_bytes: u32 },
    ws_send: struct { effect_id: []const u8, generation: []const u8, socket_id: []const u8, text: []const u8 },
    ws_close: struct { effect_id: []const u8, generation: []const u8, socket_id: []const u8, code: u16 },
    set_timer: struct { effect_id: []const u8, generation: []const u8, timer_id: []const u8, delay_ms: u32, purpose: []const u8 },
    cancel_timer: struct { effect_id: []const u8, generation: []const u8, timer_id: []const u8 },
    secure_store_get: struct { effect_id: []const u8, generation: []const u8, key: []const u8 },
    secure_store_put: struct { effect_id: []const u8, generation: []const u8, key: []const u8, value_base64: []const u8 },
    secure_store_delete: struct { effect_id: []const u8, generation: []const u8, key: []const u8 },
    state_changed: struct { effect_id: []const u8, generation: []const u8, revision: []const u8, scopes: []const []const u8 },
    notify: struct { effect_id: []const u8, generation: []const u8, notification_id: []const u8, kind: []const u8, title: []const u8, body: []const u8, target: struct { host_id: []const u8, workspace_id: ?[]const u8, thread_id: ?[]const u8 }, actions: []const []const u8 },
    log: struct { effect_id: []const u8, generation: []const u8, level: []const u8, code: []const u8, fields: std.json.Value },
    tls_probe: struct { effect_id: []const u8, generation: []const u8, origin: []const u8 },
    terminal_output: struct { effect_id: []const u8, generation: []const u8, terminal_id: []const u8, reset: bool, bytes_base64: []const u8, next_offset: []const u8 },
    /// Like `http_request` (GET), but the platform keeps bounded previews in memory,
    /// spools max_response_bytes=0 downloads to private disk, and reports
    /// `http_response` with `body_base64: null`; see files.zig.
    file_fetch: struct { effect_id: []const u8, generation: []const u8, intent_id: []const u8, url: []const u8, headers: []const Header, timeout_ms: u32, max_response_bytes: u32, tls: Tls },
    /// Resumable downloads (docs/core-api.md §13): run one GET (`offset..end` of the file, `end` exclusive or null for the rest), but write nothing until `download_write`.
    download_fetch: struct { effect_id: []const u8, generation: []const u8, download_id: []const u8, transport: downloads.Transport, attach: bool, url: []const u8, headers: []const Header, offset: i64, end: ?i64, total: ?i64, validator: ?[]const u8, idle_timeout_ms: u32, tls: Tls },
    /// Accepts the response of attempt `request_id`: write its body at `offset`.
    download_write: struct { effect_id: []const u8, generation: []const u8, request_id: []const u8, download_id: []const u8, offset: i64, truncate: bool, total: i64, validator: ?[]const u8, progress_interval_ms: u32 },
    /// End attempt `request_id`, keep its bytes and report `download_done`.
    download_stop: struct { effect_id: []const u8, generation: []const u8, request_id: []const u8 },
    /// End every attempt of this download and delete its bytes; nothing is reported. Unless `restart`, the download is over.
    download_delete: struct { effect_id: []const u8, generation: []const u8, download_id: []const u8, restart: bool },
};
pub const EffectBatch = struct { api_version: u32, revision: []const u8, effects: []const Effect };
pub const TrustProposal = struct { id: []const u8, origin: []const u8, spki_sha256: []const u8, runtime_id: ?[]const u8 };
pub const HostView = struct {
    host_id: []const u8,
    label: []const u8,
    https_url: ?[]const u8,
    runtime_id: ?[]const u8,
    instance_id: ?[]const u8,
    phase: []const u8,
    lifecycle: Lifecycle,
    auth_state: []const u8,
    sync_state: []const u8,
    capabilities: []const []const u8,
    scopes: []const []const u8,
    retry_at_ms: ?i64,
    trust_proposal: ?TrustProposal,
    update_required: bool,
    @"error": ?LocalError,
    /// `ready|resuming|reconnecting|offline|failed`; see link.zig.
    connection: []const u8 = "ready",
    /// Show connection status only when true (a foreground outage past ~2 s, or a failure).
    connection_notice: bool = false,
};
/// `operations` is kept for older callers; watch the `operations` selector instead.
pub const HostsView = struct { items: []const HostView, operations: []const Operation };
pub const OperationsView = struct { items: []const Operation };
const projection = @import("projection.zig");
pub const HomeView = struct { items: []const projection.Pane, loading: bool, stale: bool, incomplete_scopes: []const []const u8, @"error": ?LocalError };
pub const HistoryView = struct { query: []const u8, items: []const projection.ThreadSummary, next_cursor: ?[]const u8, loading: bool, @"error": ?LocalError };
pub const WorkspacesView = struct { items: []const projection.Workspace, loading: bool, stale: bool, @"error": ?LocalError, history: HistoryView };
pub fn Query(comptime T: type) type {
    return struct { api_version: u32, revision: []const u8, data: ?T, @"error": ?LocalError };
}
