//! Sans-IO chat engine. Owns transcript cursors, frozen sends and durable local follow-ups.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
pub const models = @import("chat_models.zig");
const m = models;
const c = @import("chat_catalogs.zig");
const chat_find = @import("chat_find.zig");
const chat_index = @import("chat_index.zig");
const delegation_event = @import("delegation_event.zig");
const store = @import("headless").store_protocol;
const apply = @import("verde_remote").transcript_apply;
const wire = @import("wire.zig");
const tool_body = @import("tool_body.zig");
const background_rows = @import("background_rows.zig");
const subagent = @import("subagent.zig");
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;
const add = c.append;
const A = std.mem.Allocator;
const Kind = enum { page, window, newer, latest, legacy, tail, followup_tail, followup_page, followup_legacy, register, upsert_read, upsert, create, append, commit, start, cancel, approve, ask_again, steer, ask, approval_text, shell, slash_list, slash_run, access_register, access_read, access_save, model_list, mentions, history, react, question_list, question_answer };
const Request = struct { id: u64, thread: usize, kind: Kind, intent: []const u8 = "", cursor: ?[]const u8 = null, reconcile: bool = false, background_rebase: bool = false, epoch: u64 = 0, turn_id: []const u8 = "", call_id: []const u8 = "" };
/// `orchestration_note` for a `send`/queued follow-up with `voice: true` (exact text is a
/// cross-platform contract; the daemon appends it to the provider prompt only).
pub const VOICE_NOTE = @import("headless").protocol.VOICE_TURN_NOTE;
/// `route`: the manifest route `chat.turn.start` used for a thread without repository metadata.
const Send = struct { intent: []const u8, revision: u64, text: []const u8, inputs: []const wire.AttachmentInput, settings: store.Thread, turn_id: []const u8, message_id: []const u8, attachments: []const m.Attachment = &.{}, index: usize = 0, offset: usize = 0, chunk: usize = 0, sent_bytes: usize = 0, followup: bool = false, voice: bool = false, route: ?ManifestRoute = null, reply: ?m.Reply = null, conflicts: u8 = 0 };
const Saved = struct { version: u32 = 1, revision: u64 = 0, text: []const u8 = "", inputs: []const wire.AttachmentInput = &.{}, selection: m.Selection = .{}, selection_base: ?m.Selection = null, supervise: bool = false, access_revision: u64 = 0, followup: ?m.Followup = null, followup_inputs: []const wire.AttachmentInput = &.{}, followup_settings: ?store.Thread = null, route: []const u8 = "", reply: ?m.Reply = null, followup_reply: ?m.Reply = null };
const ReactionOverride = struct { message_id: []const u8, reactions: []const m.Reaction };
const ReactionPending = struct { intent: []const u8, message_id: []const u8, before: ?[]const m.Reaction };
/// In-flight read-only evidence check for an unconfirmed follow-up (`followup_retry`).
const FollowupCheck = struct {
    followup_id: []const u8,
    turn_id: []const u8,
    steer_id: []const u8,
    is_steer: bool = true,
    after_seq: u64 = 0,
    pages: u16 = 0,
    saw_terminal_event: bool = false,
    incomplete: bool = false,
    user_message_id: ?[]const u8 = null,
    committed_store_revision: ?u64 = null,
};
const SlashRun = struct { intent: []const u8, command: []const u8, args: []const u8 };
/// `turn`: one was running then. `listed_ms`: the first list since.
const AccessConfirmed = struct { access: []const u8, turn: bool, listed_ms: ?i64 = null };
pub const Thread = struct {
    workspace_id: []const u8,
    id: []const u8,
    metadata: store.Thread,
    cwd: []const u8,
    saved: Saved = .{},
    /// Settings a send is writing to the host, until sync lists them (see `reconcileSelection`).
    selection_sent: ?m.Selection = null,
    loaded: bool = false,
    edited: bool = false,
    dirty: bool = false,
    storage_id: ?[]const u8 = null,
    storage_revision: u64 = 0,
    storage_snapshot: ?Saved = null,
    storage_intents: []const []const u8 = &.{},
    rows: []const m.Row = &.{},
    row_sort_indices: []const ?usize = &.{},
    overlay: []const m.Row = &.{},
    events: []const apply.ChatEvent = &.{},
    cursor: ?[]const u8 = null,
    newer_cursor: ?[]const u8 = null,
    oldest_sort_index: ?usize = null,
    detached_from_tail: bool = false,
    saved_live_rows: ?[]const m.Row = null,
    saved_live_sort_indices: ?[]const ?usize = null,
    saved_live_cursor: ?[]const u8 = null,
    saved_live_oldest_sort: ?usize = null,
    return_to_latest: bool = false,
    find: chat_find.State = .{},
    seen_cursors: []const []const u8 = &.{},
    loading: bool = false,
    reconcile: bool = false,
    page_refresh: bool = false,
    turn: ?m.Turn = null,
    approval: ?m.Approval = null,
    after_seq: u64 = 0,
    /// Wall ms of the newest turn activity this device saw (a send, tail progress, an end).
    activity_ms: ?i64 = null,
    focused: bool = false,
    /// `chat_watch`: keep tailing this thread while another has focus (at most one).
    watched: bool = false,
    /// R8: live reaction sets by message id (tail `reaction` events, optimistic `chat_react`),
    /// laid over the rows until the next transcript page brings them in.
    reaction_overrides: []const ReactionOverride = &.{},
    /// In-flight `chat_react` calls and what to restore if one fails.
    reaction_pending: []const ReactionPending = &.{},
    send: ?Send = null,
    send_intent: ?[]const u8 = null,
    followup_intent: []const u8 = "",
    followup_dispatch: bool = false,
    /// The user chose Retry after the turn before it failed or was stopped.
    followup_after_failure: bool = false,
    followup_clear_draft: bool = false,
    followup_check: ?FollowupCheck = null,
    dynamic_models: V = .null,
    slash: V = .null,
    /// A slash command that waits until the host has saved the access picked for it.
    slash_waiting: ?SlashRun = null,
    /// The access being saved on the host right now (`saveAccess`).
    access_saving: ?[]const u8 = null,
    access_attempts: u8 = 0,
    access_conflicts: u8 = 0,
    access_retry_at: i64 = 0,
    /// The access the host has confirmed since the app started (`listedAccess`).
    access_confirmed: ?AccessConfirmed = null,
    /// Supervised was already saved a second time for this pick.
    access_again: bool = false,
    /// The access was picked since the app started, so an older record doesn't count.
    access_picked: bool = false,
    /// Why the access that was picked isn't the one that counts; stays until the next pick or message.
    access_error: ?h.LocalError = null,
    mentions: []const m.Mention = &.{},
    search_epoch: u64 = 0,
    catalog_epoch: u64 = 0,
    confirmation: ?m.ShellConfirmation = null,
    confirmation_route: []const u8 = "",
    retry_at: i64 = 0,
    retry_count: u8 = 0,
    /// Monotonic ms the newest `chat.turn.tail` was sent; paces the next one (`paceTail`).
    tail_sent_ms: i64 = 0,
    @"error": ?h.LocalError = null,
};
pub const QuestionAnswer = struct { id: []const u8, answers: []const wire.QuestionResponse, action: ?[]const u8 = null, remember: ?wire.QuestionRemember = null };
const QuestionResult = struct { intent: []const u8, json: []const u8 };
pub const State = struct { questions: []const QuestionResult = &.{}, orchestration: []const @import("orchestration.zig").Parent = &.{}, threads: []Thread = &.{}, requests: []const Request = &.{}, client_id: ?[]const u8 = null, generation: u64 = 0, instance_id: ?[]const u8 = null, history: wire.HistoryView = .{ .query = "", .items = &.{}, .next_cursor = null, .loading = false, .@"error" = null }, history_epoch: u64 = 0, history_restarts: u8 = 0, history_workspace: []const u8 = "", history_cursors: []const []const u8 = &.{}, held: bool = false, watch_pending: ?PendingWatch = null, focus_pending: ?PendingWatch = null };
/// A `chat_watch` for a thread sync does not list yet (see `attachPendingWatch`).
pub const PendingWatch = struct { workspace_id: []const u8, thread_id: []const u8, intent: []const u8 };
fn value(a: A, item: anytype) E!V {
    return h.parseLimit(a, try h.encode(a, item), h.MAX_HTTP_INPUT);
}
fn decimal(a: A, n: u64) E![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{n});
}
fn err(code: []const u8) h.LocalError {
    return .{ .domain = "lifecycle", .code = code, .message = if (eq(code, "invalid_selection")) "That option isn't available for this model." else "Chat action could not be completed.", .retryable = true };
}
fn operation(tx: *h.Transaction, id: []const u8, state: []const u8, failure: ?h.LocalError) void {
    for (@constCast(tx.state.receipts)) |*receipt| if (eq(receipt.operation.intent_id, id)) {
        receipt.operation.state = state;
        receipt.operation.@"error" = failure;
    };
    tx.changed = true;
}
fn reject(tx: *h.Transaction, id: []const u8, code: []const u8) void {
    operation(tx, id, "failed", err(code));
}
fn online(tx: *h.Transaction) bool {
    return tx.state.lifecycle == .foreground and tx.state.network_available and tx.state.rpc.phase == .ready and tx.state.rpc.bearer != null and tx.state.rpc.spki_sha256 != null;
}
fn scope(tx: *h.Transaction, name: []const u8) bool {
    const credential = tx.state.auth.credential orelse return false;
    for (credential.scopes) |s| if (eq(s, name)) return true;
    return false;
}
pub fn canRead(tx: *h.Transaction) bool {
    return online(tx) and scope(tx, "chat:read");
}
fn terminal(status: []const u8) bool {
    return eq(status, "completed") or eq(status, "failed") or eq(status, "aborted") or eq(status, "interrupted");
}
fn activeStatus(status: []const u8) bool {
    return eq(status, "working") or eq(status, "waiting") or eq(status, "accepted") or eq(status, "running") or eq(status, "waiting_approval");
}
pub fn active(t: *const Thread) bool {
    return if (t.turn) |turn| activeStatus(turn.status) else false;
}
fn exists(tx: *h.Transaction, i: usize, kind: Kind) bool {
    for (tx.state.chat.requests) |r| if (r.thread == i and r.kind == kind) return true;
    return false;
}
fn call(tx: *h.Transaction, i: usize, kind: Kind, method: []const u8, params: anytype, mutation: bool, intent_id: []const u8) E!void {
    const wait: u32 = if (kind == .tail) @min(@as(u32, 25000), tx.state.rpc.limits.max_parked_wait_ms) else 0;
    const id = try rpc.request(tx, method, params, .{ .mutation = mutation, .intent_id = "@chat", .parked_wait_ms = wait, .legacy_snapshot = eq(method, "core.snapshot") });
    const epoch = switch (kind) {
        .question_list, .question_answer => 0,
        .history => tx.state.chat.history_epoch,
        .mentions => tx.state.chat.threads[i].search_epoch,
        .ask => tx.state.chat.threads[i].saved.revision,
        else => tx.state.chat.threads[i].catalog_epoch,
    };
    try add(Request, tx.allocator(), &tx.state.chat.requests, .{ .id = id, .thread = i, .kind = kind, .intent = intent_id, .epoch = epoch });
    if (intent_id.len > 0) operation(tx, intent_id, "pending", null);
}
fn route(a: A, t: *const Thread) E![]const u8 {
    return h.encode(a, .{ t.cwd, t.metadata.repository_id, t.metadata.repository_cwd, t.metadata.runtime_id, t.saved.selection.provider });
}
fn key(tx: *h.Transaction, t: *const Thread) E![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try h.encode(tx.allocator(), .{ t.workspace_id, t.id }), &digest, .{});
    return std.fmt.allocPrint(tx.allocator(), "vc/1/{s}/chat/{s}", .{ tx.state.config.host_id, std.fmt.bytesToHex(digest, .lower) });
}
/// K-17: sign-out and the chat index derive record keys the same way.
pub fn recordKey(tx: *h.Transaction, t: *const Thread) E![]const u8 {
    return key(tx, t);
}
fn ensure(tx: *h.Transaction, ws: []const u8, id: []const u8) E!?usize {
    if (ws.len == 0 or id.len == 0) return null;
    for (tx.state.chat.threads, 0..) |t, i| if (eq(t.workspace_id, ws) and eq(t.id, id)) return i;
    var source: V = .null;
    var path: []const u8 = "";
    for (p.rows(p.get(p.get(tx.state.sync.snapshot, "snapshot"), "workspaces"))) |w| {
        if (!eq(p.s(w, "workspace_id"), ws)) continue;
        path = p.s(w, "path");
        for (p.rows(p.get(w, "threads"))) |t| if (eq(p.s(t, "local_thread_id"), id)) {
            source = t;
        };
    }
    for (tx.state.sync.catalog) |t| if (eq(p.s(t, "workspace_id"), ws) and eq(p.s(t, "local_thread_id"), id)) {
        source = t;
    };
    if (source == .null) return null;
    const meta = std.json.parseFromValueLeaky(store.Thread, tx.allocator(), source, .{ .ignore_unknown_fields = true }) catch |e| return h.mapError(e);
    if (meta.profile_id != null and !eq(meta.profile_id.?, "local")) return null;
    if (meta.runtime_id) |runtime| if (tx.state.rpc.runtime_id != null and !eq(runtime, tx.state.rpc.runtime_id.?)) return null;
    return try insert(tx, ws, id, meta, path);
}
/// `chat_watch` on thread `i`: the one watched thread, alongside whichever has focus (focus
/// changes keep it). Pages the thread in when it has nothing to reconcile streamed rows against.
fn startWatch(tx: *h.Transaction, i: usize, intent_id: []const u8) E!void {
    for (tx.state.chat.threads, 0..) |*other, n| other.watched = n == i;
    const t = &tx.state.chat.threads[i];
    t.retry_at = 0;
    if (!online(tx) or !scope(tx, "chat:read") or t.loading or t.rows.len > 0) {
        operation(tx, intent_id, "succeeded", null);
        return;
    }
    if (!t.loaded and t.storage_id == null) {
        const storage_key = try key(tx, t);
        const effect = try tx.emit("secure_store_get", .{ .key = storage_key });
        try tx.track(.store_get, effect, storage_key);
        t.storage_id = effect;
    }
    // The first page gives the streamed rows something to reconcile against.
    try page(tx, i, false, intent_id);
}
/// Attaches a `chat_watch` that arrived before sync listed its thread, once sync does. Until
/// then the thread has no `thread:` projection; a listing that never names it (removed thread)
/// leaves the watch waiting, which costs nothing.
fn attachPendingWatch(tx: *h.Transaction) E!void {
    const w = tx.state.chat.watch_pending orelse return;
    const found = ensure(tx, w.workspace_id, w.thread_id) catch |e| switch (e) {
        error.OutOfMemory => return e,
        // At the thread cap, or an unreadable listing: never fail every event over it.
        else => {
            tx.state.chat.watch_pending = null;
            reject(tx, w.intent, "thread_unavailable");
            return;
        },
    };
    const i = found orelse return;
    tx.state.chat.watch_pending = null;
    tx.changed = true;
    try startWatch(tx, i, w.intent);
}
/// After a restart, loads the chats whose switch to Supervised still has to reach the host.
fn attachUnsaved(tx: *h.Transaction) E!void {
    for (tx.state.chat_index.unsaved) |item| {
        const found = ensure(tx, item.workspace_id, item.thread_id) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        // Removed on the host.
        if (found == null and tx.state.sync.has_catalog and !tx.state.stale and !tx.state.sync.loading and tx.state.sync.@"error" == null) try chat_index.forget(tx, item);
    }
}
/// Attaches a `focus` / `thread_open` that arrived before sync finished listing its thread.
/// Once sync is ready with a complete catalog and still does not list it, fails `thread_unavailable`.
fn attachPendingFocus(tx: *h.Transaction) E!void {
    const f = tx.state.chat.focus_pending orelse return;
    const found = ensure(tx, f.workspace_id, f.thread_id) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            tx.state.chat.focus_pending = null;
            reject(tx, f.intent, "thread_unavailable");
            return;
        },
    };
    const i = found orelse {
        if (online(tx) and tx.state.sync.has_catalog and !tx.state.sync.loading and tx.state.sync.@"error" == null) {
            tx.state.chat.focus_pending = null;
            reject(tx, f.intent, "thread_unavailable");
        }
        return;
    };
    tx.state.chat.focus_pending = null;
    for (tx.state.chat.threads, 0..) |*other, n| other.focused = n == i;
    const t = &tx.state.chat.threads[i];
    t.retry_at = 0;
    if (!t.loaded and t.storage_id == null) {
        const storage_key = try key(tx, t);
        const effect = try tx.emit("secure_store_get", .{ .key = storage_key });
        try tx.track(.store_get, effect, storage_key);
        t.storage_id = effect;
    }
    tx.changed = true;
    if (!online(tx) or !scope(tx, "chat:read")) {
        if (active(t)) t.page_refresh = true else t.reconcile = true;
        reject(tx, f.intent, "unavailable");
        return;
    }
    try page(tx, i, false, f.intent);
    if (scope(tx, "runtime:read") and c.supportsModelDiscovery(t.saved.selection.provider orelse t.metadata.provider) and !exists(tx, i, .model_list)) try call(tx, i, .model_list, "provider.models.list", .{ .provider = t.saved.selection.provider orelse t.metadata.provider, .project_path = t.cwd }, false, "");
}
/// D-10: a thread this client just created opens before sync lists it.
pub fn adopt(tx: *h.Transaction, ws: []const u8, meta: store.Thread) E!void {
    for (tx.state.chat.threads) |t| if (eq(t.workspace_id, ws) and eq(t.id, meta.local_thread_id)) return;
    // At the cap the created thread still opens once sync lists it.
    if (tx.state.chat.threads.len >= 128) return;
    var path: []const u8 = "";
    for (p.rows(p.get(p.get(tx.state.sync.snapshot, "snapshot"), "workspaces"))) |w| if (eq(p.s(w, "workspace_id"), ws)) {
        path = p.s(w, "path");
    };
    _ = try insert(tx, ws, meta.local_thread_id, meta, path);
}
fn insert(tx: *h.Transaction, ws: []const u8, id: []const u8, meta: store.Thread, path: []const u8) E!usize {
    if (tx.state.chat.threads.len >= 128) return error.ResourceLimit;
    const i = tx.state.chat.threads.len;
    const next = try tx.allocator().alloc(Thread, i + 1);
    @memcpy(next[0..i], tx.state.chat.threads);
    const selection = hostSelection(meta);
    const cwd = if (meta.cwd) |v| (if (v.len > 0) v else path) else path;
    next[i] = .{ .workspace_id = ws, .id = id, .metadata = meta, .cwd = cwd, .saved = .{ .selection = selection, .selection_base = selection } };
    tx.state.chat.threads = next;
    const storage_key = try key(tx, &next[i]);
    const effect = try tx.emit("secure_store_get", .{ .key = storage_key });
    try tx.track(.store_get, effect, storage_key);
    next[i].storage_id = effect;
    return i;
}
fn hostSelection(meta: store.Thread) m.Selection {
    return .{ .provider = meta.provider, .model = c.canonicalModel(meta.provider, meta.model_ref), .effort = meta.reasoning_effort orelse meta.reasoning_variant, .access = meta.access_mode, .speed = meta.fast_mode };
}
fn sameSelection(left: m.Selection, right: m.Selection) bool {
    inline for (@typeInfo(m.Selection).@"struct".field_names) |field_name| {
        const l = @field(left, field_name);
        const r = @field(right, field_name);
        if ((l == null) != (r == null)) return false;
        if (l) |v| if (!eq(v, r.?)) return false;
    }
    return true;
}
/// Merges the host's settings into the composer's one setting at a time: a local pick survives
/// until the host changes that same setting, then the newer host choice wins. Legacy drafts have
/// no baseline and must not override authoritative settings.
fn reconcileSelection(tx: *h.Transaction, i: usize, latest: store.Thread) E!void {
    const t = &tx.state.chat.threads[i];
    const selection = hostSelection(latest);
    if (t.saved.selection_base) |base| if (sameSelection(base, selection)) return;
    lowerSend(t, latest.access_mode);
    var merged = try mergeSelection(tx.allocator(), t, selection);
    // Another device's older choice doesn't undo a switch to Supervised that is still on its way.
    if (t.saved.supervise) merged.access = SUPERVISED;
    t.saved.selection_base = selection;
    t.selection_sent = null;
    if (!sameSelection(t.saved.selection, merged)) {
        if (t.saved.revision == std.math.maxInt(u64)) return error.ResourceLimit;
        t.saved.revision += 1;
        const provider_changed = !eq(t.saved.selection.provider orelse "", merged.provider orelse "");
        t.saved.selection = merged;
        if (provider_changed) {
            t.catalog_epoch += 1;
            t.dynamic_models = .null;
            t.slash = .null;
            if (online(tx) and scope(tx, "runtime:read") and c.supportsModelDiscovery(merged.provider orelse latest.provider)) try call(tx, i, .model_list, "provider.models.list", .{ .provider = merged.provider orelse latest.provider, .project_path = t.cwd }, false, "");
        }
        t.confirmation = null;
    }
    tx.changed = true;
    try persist(tx, i);
}
/// A message still on its way doesn't undo a switch to Supervised made elsewhere since it was sent.
fn lowerSend(t: *Thread, access: ?[]const u8) void {
    const base = t.saved.selection_base orelse return;
    if (t.send) |*send| if (supervised(access) and !supervised(base.access)) {
        send.settings.access_mode = SUPERVISED;
    };
}
fn mergeSelection(a: A, t: *const Thread, latest: m.Selection) E!m.Selection {
    const base = t.saved.selection_base orelse return latest;
    var merged = t.saved.selection;
    inline for (@typeInfo(m.Selection).@"struct".field_names) |name| {
        const now = @field(latest, name);
        // Our own send coming back is not another client's choice: a pick made since then stays.
        const echo = if (t.selection_sent) |sent| optEq(now, @field(sent, name)) else false;
        if (!echo and !optEq(now, @field(base, name))) @field(merged, name) = now;
    }
    if (!optEq(merged.provider, t.saved.selection.provider)) return latest;
    if (!optEq(merged.model, t.saved.selection.model)) {
        // Another client moved the chat to a model that may not offer the local effort or speed.
        const catalogs = try c.catalogs(a, merged, t.dynamic_models, .null);
        if (!c.contains(catalogs.efforts, merged.effort)) merged.effort = latest.effort;
        if (!c.contains(catalogs.speeds, merged.speed)) merged.speed = latest.speed;
    }
    return merged;
}
fn persist(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    t.dirty = true;
    if (!t.loaded or t.storage_id != null) return;
    const storage_key = try key(tx, t);
    var record = t.saved;
    const max_persisted_bytes: usize = 256 * 1024;
    if (try hydrateForPersist(tx, t.saved.inputs, max_persisted_bytes)) |inputs| {
        record.inputs = inputs;
    } else {
        record.inputs = &.{};
    }
    if (try hydrateForPersist(tx, t.saved.followup_inputs, max_persisted_bytes)) |inputs| {
        record.followup_inputs = inputs;
    } else {
        record.followup_inputs = &.{};
    }
    var bytes = try h.encode(tx.allocator(), record);
    if (bytes.len > h.MAX_INPUT / 2) {
        // Phone photos/files outgrow the secure-store record. Keep the text, selection and follow-up;
        // the attachments stay in memory for sending, and a restore after the app closes has none.
        record.inputs = &.{};
        record.followup_inputs = &.{};
        bytes = try h.encode(tx.allocator(), record);
        if (bytes.len > h.MAX_INPUT / 2) return error.ResourceLimit;
    }
    const effect = try tx.emit("secure_store_put", .{ .key = storage_key, .value_base64 = try rpc.encodeBase64(tx.allocator(), bytes) });
    try tx.track(.store_put, effect, storage_key);
    t.storage_id = effect;
    t.storage_snapshot = t.saved;
    t.storage_revision = t.saved.revision;
    t.dirty = false;
}
fn hydrateForPersist(tx: *h.Transaction, inputs: []const wire.AttachmentInput, budget: usize) E!?[]const wire.AttachmentInput {
    if (inputs.len == 0) return &.{};
    var total: usize = 0;
    const out = try tx.allocator().alloc(wire.AttachmentInput, inputs.len);
    for (inputs, 0..) |input, idx| {
        out[idx] = input;
        if (input.bytes_base64.len == 0) {
            const raw = (try tx.blobBytes(try draftBlobKey(tx.allocator(), input.local_id))) orelse return null;
            total +|= raw.len;
            if (total > budget) return null;
            out[idx].bytes_base64 = try rpc.encodeBase64(tx.allocator(), raw);
        } else {
            const size = std.fmt.parseInt(usize, input.byte_size, 10) catch return null;
            total +|= size;
            if (total > budget) return null;
        }
    }
    return out;
}
fn attachments(a: A, inputs: []const wire.AttachmentInput) E![]const m.Attachment {
    var out: []const m.Attachment = &.{};
    for (inputs) |input| try add(m.Attachment, a, &out, .{ .local_id = input.local_id, .name = input.name, .mime = input.mime, .byte_size = input.byte_size });
    return out;
}
fn page(tx: *h.Transaction, i: usize, older: bool, intent_id: []const u8) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.loading) {
        if (intent_id.len > 0) reject(tx, intent_id, "page_pending");
        return;
    }
    if ((older and t.cursor == null) or (!older and t.detached_from_tail)) {
        operation(tx, intent_id, "succeeded", null);
        return;
    }
    const limit = @min(@as(u32, 40), tx.state.rpc.limits.max_page_items);
    try call(tx, i, .page, "chat.message.list", .{ .workspace_id = t.workspace_id, .local_thread_id = t.id, .direction = "backward", .limit = limit, .cursor = if (older) t.cursor else null }, false, intent_id);
    const last = @constCast(&tx.state.chat.requests[tx.state.chat.requests.len - 1]);
    last.cursor = if (older) t.cursor else null;
    last.reconcile = t.reconcile and !older;
    t.loading = true;
    if (!(older and isTurnReliabilityError(t.@"error"))) t.@"error" = null;
}
pub fn cancelFindWindow(tx: *h.Transaction, t: *Thread) E!void {
    const requests = tx.state.chat.requests;
    const i = for (tx.state.chat.threads, 0..) |*thread, index| {
        if (thread == t) break index;
    } else return;
    for (requests, 0..) |request, index| {
        if (request.thread != i or request.kind != .window) continue;
        try tx.cancelRpc(request.id);
        const rest = try tx.allocator().alloc(Request, requests.len - 1);
        @memcpy(rest[0..index], requests[0..index]);
        @memcpy(rest[index..], requests[index + 1 ..]);
        tx.state.chat.requests = rest;
        t.loading = false;
        return;
    }
}

pub fn findOlder(tx: *h.Transaction, i: usize) E!void {
    try page(tx, i, true, "");
}

pub fn findWindow(tx: *h.Transaction, i: usize, index: usize) E!void {
    try windowPage(tx, i, .window, index, null, "");
}

fn isTurnReliabilityError(failure: ?h.LocalError) bool {
    const f = failure orelse return false;
    return eq(f.code, "reply_save_failed") or eq(f.code, "turn_updates_delayed");
}

fn isHistoryBrowseRequest(request: Request) bool {
    return request.kind == .window or request.kind == .newer or request.kind == .latest or
        (request.kind == .page and request.cursor != null);
}

pub fn isAccessDenial(failure: h.LocalError) bool {
    const rpc_code = failure.rpc_code orelse "";
    return eq(rpc_code, "access_denied") or eq(rpc_code, "permission_denied") or
        eq(rpc_code, "forbidden") or eq(rpc_code, "insufficient_scope") or eq(rpc_code, "scope_denied") or
        eq(rpc_code, "paired_privacy_unavailable") or
        eq(failure.code, "access_denied") or eq(failure.code, "permission_denied") or
        eq(failure.code, "forbidden") or eq(failure.code, "insufficient_scope") or eq(failure.code, "scope_denied") or
        eq(failure.code, "paired_privacy_unavailable");
}

fn firstSortIndex(sorts: []const ?usize) ?usize {
    for (sorts) |slot| if (slot) |pos| return pos;
    return null;
}

fn lastSortIndex(sorts: []const ?usize) ?usize {
    var idx = sorts.len;
    while (idx > 0) {
        idx -= 1;
        if (sorts[idx]) |pos| return pos;
    }
    return null;
}

/// Anchors a detached 400-row centered rebase at the boundary of the newly
/// loaded page so ~half the centered window overlaps already-visible rows
/// (preventing a viewport scroll jump) while still advancing at `limit = 1`.
fn rebaseAnchorSortIndex(sorts: []const ?usize, is_newer: bool) ?usize {
    return if (is_newer) firstSortIndex(sorts) else lastSortIndex(sorts);
}

pub fn jumpLatest(tx: *h.Transaction, i: usize, intent_id: []const u8) E!void {
    const t = &tx.state.chat.threads[i];
    try cancelFindWindow(tx, t);
    if (t.saved_live_rows) |saved| {
        t.rows = saved;
        t.row_sort_indices = t.saved_live_sort_indices orelse &.{};
        t.cursor = t.saved_live_cursor;
        t.oldest_sort_index = t.saved_live_oldest_sort;
        t.saved_live_rows = null;
        t.saved_live_sort_indices = null;
        t.saved_live_cursor = null;
        t.saved_live_oldest_sort = null;
        t.newer_cursor = null;
        t.detached_from_tail = false;
        t.return_to_latest = false;
        t.seen_cursors = &.{};
        if (!isTurnReliabilityError(t.@"error")) t.@"error" = null;
        tx.changed = true;
        if (!canRead(tx)) {
            t.page_refresh = true;
            operation(tx, intent_id, "succeeded", null);
            return;
        }
    }
    try windowPage(tx, i, .latest, null, null, intent_id);
}

fn windowPage(tx: *h.Transaction, i: usize, kind: Kind, index: ?usize, cursor: ?[]const u8, intent_id: []const u8) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.loading) {
        if (kind == .latest) t.return_to_latest = true;
        operation(tx, intent_id, "succeeded", null);
        return;
    }
    const limit = @min(@as(u32, 40), tx.state.rpc.limits.max_page_items);
    try call(tx, i, kind, "chat.message.list", store.MessageListRequest{
        .workspace_id = t.workspace_id,
        .local_thread_id = t.id,
        .direction = if (kind == .newer) "forward" else "backward",
        .limit = limit,
        .cursor = cursor,
        .around_sort_index = index,
    }, false, intent_id);
    const request = @constCast(&tx.state.chat.requests[tx.state.chat.requests.len - 1]);
    request.cursor = cursor;
    request.reconcile = kind == .latest and t.reconcile;
    t.loading = true;
    if (!isTurnReliabilityError(t.@"error")) t.@"error" = null;
}
fn tail(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.turn == null or exists(tx, i, .tail)) return;
    try call(tx, i, .tail, "chat.turn.tail", .{ .turn_id = t.turn.?.turn_id, .after_seq = t.after_seq, .wait_ms = @min(@as(u32, 25000), tx.state.rpc.limits.max_parked_wait_ms), .max_bytes = tx.state.rpc.limits.max_response_bytes, .wants_rest = true }, false, "");
    tx.state.chat.threads[i].tail_sent_ms = tx.state.now_ms orelse 0;
}
/// A live tail long-polls: the daemon parks it until the next event. So after a page that
/// brought events, ask again as soon as `TAIL_PACE_MS` has passed since the previous request;
/// over any real link that is at once, and text arrives one round trip at a time (a fixed
/// pause after every page showed the reply in ~200 ms bursts). On a LAN the pace still batches
/// a few deltas per page rather than a request (and a core transaction) per token. A page with nothing new (an expired park, or a daemon that does not park) keeps
/// the idle pause, so an idle turn never spins. `pump` sends the tail once due.
const TAIL_PACE_MS: i64 = 25;
const TAIL_MAX_PACE_MS: i64 = 50;
const TAIL_IDLE_MS: i64 = 160;
/// Every core event deep-copies the loaded transcripts (about 1 ms per MB on a desktop, several
/// on a phone), so long chats space their pages out: 1 ms of pace per 50 KB loaded (20 ms/MB),
/// capped at `TAIL_MAX_PACE_MS` (50 ms) so long threads stay responsive instead of jumping in 100 ms bursts.
const TAIL_PACE_BYTES_PER_MS: usize = 50_000;
fn paceTail(tx: *h.Transaction, i: usize, progressed: bool) void {
    var loaded: usize = 0;
    for (tx.state.chat.threads) |thread| for (thread.rows) |r| {
        loaded += r.body.len;
        if (r.tool) |tool| loaded += (if (tool.input) |v| v.len else 0) + (if (tool.output) |v| v.len else 0);
    };
    const pace = @min(TAIL_MAX_PACE_MS, @max(TAIL_PACE_MS, @as(i64, @intCast(loaded / TAIL_PACE_BYTES_PER_MS))));
    const t = &tx.state.chat.threads[i];
    t.retry_at = if (progressed) t.tail_sent_ms + pace else (tx.state.now_ms orelse 0) + TAIL_IDLE_MS;
}
/// Threads share one `chat_retry` timer: keep it armed for the earliest thread still waiting,
/// so one thread's short pace never replaces (and strands) another thread's later retry.
fn armRetry(tx: *h.Transaction) E!void {
    const now = tx.state.now_ms orelse 0;
    var due: i64 = std.math.maxInt(i64);
    for (tx.state.chat.threads) |t| {
        if (t.retry_at > now and t.retry_at < due) due = t.retry_at;
        if (t.saved.supervise and t.access_retry_at > now and t.access_retry_at < due) due = t.access_retry_at;
    }
    if (due == std.math.maxInt(i64)) return;
    for (tx.state.pending) |pending| if (pending.kind == .timer and eq(pending.purpose, "chat_retry") and pending.deadline <= due) return;
    try tx.setTimer("chat_retry", @intCast(@min(due - now, std.math.maxInt(u32))));
}
fn metadata(t: *const Thread) store.Thread {
    var out = t.metadata;
    out.messages = &.{};
    out.message_offset = 0;
    // Sending makes a draft chat visible to other clients, as the web does.
    out.committed = true;
    const next_provider = t.saved.selection.provider orelse out.provider;
    if (!eq(next_provider, out.provider)) out.provider_thread_id = null;
    out.provider = next_provider;
    out.model_ref = t.saved.selection.model;
    // A picked Default ("") is an unset effort on the host.
    const effort = if (t.saved.selection.effort) |v| (if (v.len > 0) v else null) else null;
    out.reasoning_effort = if (eq(out.provider, "cursor") or eq(out.provider, "opencode")) null else effort;
    out.reasoning_variant = if (eq(out.provider, "cursor") or eq(out.provider, "opencode")) effort else null;
    out.access_mode = t.saved.selection.access;
    out.fast_mode = t.saved.selection.speed;
    return out;
}
fn optEq(a_opt: ?[]const u8, b_opt: ?[]const u8) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    return eq(a_opt.?, b_opt.?);
}
/// Skip the extra `daemon.client.register`, read and `chat.thread.upsert` RTTs when the
/// thread is already committed on the host with unchanged settings:
/// `chat.turn.start` already carries and persists the thread's full metadata.
fn needsUpsert(t: *const Thread, settings: store.Thread) bool {
    if (!t.metadata.committed) return true;
    if (!eq(t.metadata.provider, settings.provider)) return true;
    if (!eq(t.metadata.title, settings.title)) return true;
    if (!optEq(c.canonicalModel(t.metadata.provider, t.metadata.model_ref), settings.model_ref)) return true;
    if (!optEq(t.metadata.reasoning_effort, settings.reasoning_effort)) return true;
    if (!optEq(t.metadata.reasoning_variant, settings.reasoning_variant)) return true;
    if (!optEq(t.metadata.access_mode, settings.access_mode)) return true;
    if (!optEq(t.metadata.fast_mode, settings.fast_mode)) return true;
    return false;
}
fn upsert(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    const send = t.send orelse return;
    if (tx.state.chat.client_id == null) {
        try call(tx, i, .register, "daemon.client.register", .{ .persistent = false }, true, send.intent);
        return;
    }
    try readRow(tx, i, .upsert_read, send.intent);
}
/// Saves the settings of a send. What the computer has typed in the chat, or attached there, stays:
/// the draft that was sent only ever was on this phone.
fn writeSettings(tx: *h.Transaction, request: Request, result: V) E!void {
    const i = request.thread;
    const t = &tx.state.chat.threads[i];
    const found = try foundRow(tx, request, result) orelse return;
    const row = try parseRow(tx, found) orelse return failed(tx, request, err("invalid_thread"), false);
    lowerSend(t, row.access_mode);
    return saveSettings(tx, i, row, if (t.send.?.conflicts >= 3) null else p.uint(p.get(result, "store_revision")));
}
fn saveSettings(tx: *h.Transaction, i: usize, stored: store.Thread, expected: ?u64) E!void {
    const t = &tx.state.chat.threads[i];
    const send = t.send.?;
    var row = stored;
    // Another provider can't continue the session.
    if (!eq(row.provider, send.settings.provider)) row.provider_thread_id = null;
    inline for (.{ "committed", "provider", "model_ref", "reasoning_effort", "reasoning_variant", "fast_mode" }) |name| @field(row, name) = @field(send.settings, name);
    // Left out, the host keeps the level or takes full access, depending on its version.
    row.access_mode = send.settings.access_mode orelse FULL_ACCESS;
    // Every write has its own key: the host refuses a known key whose row changed.
    try call(tx, i, .upsert, "chat.thread.upsert", .{ .workspace_id = t.workspace_id, .thread = row, .mutation = .{ .client_id = tx.state.chat.client_id.?, .request_key = try std.fmt.allocPrint(tx.allocator(), "{s}:{d}", .{ send.turn_id, tx.state.next_id }), .expected_store_revision = expected } }, true, send.intent);
}
/// The host stores whole rows and its lists leave out what another device typed there, so a row is
/// read before it is written back. `chat.thread.get` leaves the draft's images out up to v0.1.137.
fn readRow(tx: *h.Transaction, i: usize, kind: Kind, intent_id: []const u8) E!void {
    try call(tx, i, kind, "core.snapshot", .{ .workspace_id = tx.state.chat.threads[i].workspace_id, .scopes = [_][]const u8{"store"} }, false, intent_id);
}
/// Null while a closed chat, which the snapshot doesn't list, is read by itself.
fn foundRow(tx: *h.Transaction, request: Request, result: V) E!?V {
    const t = &tx.state.chat.threads[request.thread];
    if (p.get(result, "snapshot") != .object) return p.get(result, "thread");
    const found = @import("sync.zig").sourceThread(result, t.workspace_id, t.id);
    if (found != .null) return found;
    try call(tx, request.thread, request.kind, "chat.thread.get", .{ .workspace_id = t.workspace_id, .local_thread_id = t.id, .message_limit = @as(u32, 0) }, false, request.intent);
    return null;
}
fn parseRow(tx: *h.Transaction, found: V) E!?store.Thread {
    if (found != .object) return null;
    var row = std.json.parseFromValueLeaky(store.Thread, tx.allocator(), found, .{ .ignore_unknown_fields = true }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
    row.messages = &.{};
    row.message_offset = 0;
    return row;
}
const SUPERVISED = "supervised";
const FULL_ACCESS = "full_access";
/// What the composer calls Supervised until the host has confirmed it.
pub const SUPERVISED_UNSAVED = "Supervised (not saved yet)";
fn supervised(access: ?[]const u8) bool {
    return eq(access orelse FULL_ACCESS, SUPERVISED);
}
pub const NEVER_ASKS: h.LocalError = .{ .domain = "lifecycle", .code = "agent_not_usable", .message = "This phone is paired with Chat access, so it can't use an agent that never asks before it acts." };
/// Whether the host lets this phone write to the chat's agent.
fn usable(state: *const h.State, t: *const Thread) bool {
    return !h.device.limited(state) or c.asksFirst(t.saved.selection.provider orelse t.metadata.provider);
}
/// Whether a switch to Supervised on this phone hasn't reached the host. Until the chat's
/// record has been read after a restart, the index says so (`chat_index.State.unsaved`), and
/// before that is read, any chat may have one.
pub fn superviseWaits(state: *const h.State, thread_id: []const u8) bool {
    for (state.chat.threads) |t| if (eq(t.id, thread_id) and (t.loaded or t.storage_id == null)) return t.saved.supervise;
    for (state.chat_index.unsaved) |item| if (eq(item.thread_id, thread_id)) return true;
    return !state.chat_index.loaded;
}
/// The index lists the chat, but its record couldn't be read or doesn't say so.
pub fn superviseFromIndex(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.access_picked or t.access_confirmed != null) return;
    t.saved.supervise = true;
    t.saved.selection.access = SUPERVISED;
    try persist(tx, i);
}
/// Why the last switch of this chat's access failed, for what waited for it.
pub fn accessError(state: *const h.State, thread_id: []const u8) ?h.LocalError {
    for (state.chat.threads) |t| if (eq(t.id, thread_id)) return t.access_error;
    return null;
}
/// Saves only the chat's access: nothing else in its row changes.
fn saveAccess(tx: *h.Transaction, i: usize, access: []const u8, intent_id: []const u8) E!void {
    const t = &tx.state.chat.threads[i];
    t.access_saving = access;
    if (tx.state.chat.client_id == null) return call(tx, i, .access_register, "daemon.client.register", .{ .persistent = false }, true, intent_id);
    try readRow(tx, i, .access_read, intent_id);
}
fn writeAccess(tx: *h.Transaction, request: Request, result: V) E!void {
    const i = request.thread;
    const t = &tx.state.chat.threads[i];
    const access = t.access_saving.?;
    // Picked again while the row was read.
    if (supervised(access) != supervised(t.saved.selection.access)) {
        t.access_saving = null;
        return if (t.slash_waiting) |run| runSlash(tx, i, run);
    }
    const found = try foundRow(tx, request, result) orelse return;
    var row = try parseRow(tx, found) orelse return accessFailed(tx, request, err("invalid_thread"));
    const revision = p.uint(p.get(result, "store_revision"));
    if (supervised(access) == supervised(row.access_mode)) return accessSaved(tx, i, revision);
    row.access_mode = access;
    // Another write since the read makes this one a conflict, and the row is read again. On a host
    // where that keeps happening the switch counts more than the rest of the row. Each write has its
    // own key: the host refuses a known key whose row changed, and one it already applied shows in
    // the row that is read first.
    const expected = if (supervised(access) and t.access_conflicts >= 3) null else revision;
    try call(tx, i, .access_save, "chat.thread.upsert", .{ .workspace_id = t.workspace_id, .thread = row, .mutation = .{ .client_id = tx.state.chat.client_id.?, .request_key = try std.fmt.allocPrint(tx.allocator(), "mobile-access:{s}:{d}", .{ tx.state.config.session_nonce, tx.state.next_id }), .expected_store_revision = expected } }, true, request.intent);
}
fn accessSaved(tx: *h.Transaction, i: usize, revision: ?u64) E!void {
    const t = &tx.state.chat.threads[i];
    const access = t.access_saving.?;
    t.access_saving = null;
    t.access_attempts = 0;
    t.access_conflicts = 0;
    if (supervised(access)) t.saved.supervise = false;
    try hostHas(tx, i, access, revision orelse 0);
    if (t.slash_waiting) |run| try runSlash(tx, i, run);
}
/// Takes the access the host has for the chat as what its list will say.
fn hostHas(tx: *h.Transaction, i: usize, access: []const u8, revision: u64) E!void {
    const t = &tx.state.chat.threads[i];
    t.metadata.access_mode = access;
    if (t.saved.selection_base) |*base| base.access = access;
    if (t.selection_sent) |*sent| sent.access = access;
    t.saved.access_revision = revision;
    t.access_confirmed = .{ .access = access, .turn = active(t) or running(tx, t) };
    try persist(tx, i);
}
fn running(tx: *h.Transaction, t: *const Thread) bool {
    for (p.rows(p.get(tx.state.sync.snapshot, "turns"))) |turn| if (eq(p.s(turn, "workspace_id"), t.workspace_id) and eq(p.s(turn, "local_thread_id"), t.id) and activeStatus(p.s(turn, "status"))) return true;
    return false;
}
/// Hosts up to v0.1.137 can write back the full access of a message they had just accepted when
/// Supervised was saved. That takes a moment; later it is somebody's choice.
const ACCESS_AGAIN_MS = 30_000;
/// The chat's access as the host lists it, unless the list is older than what the host confirmed.
fn listedAccess(tx: *h.Transaction, i: usize, listed: ?[]const u8) E!?[]const u8 {
    const t = &tx.state.chat.threads[i];
    if ((tx.state.sync.catalog_revision orelse 0) < t.saved.access_revision) if (t.saved.selection_base) |base| return base.access;
    const confirmed = if (t.access_confirmed) |*latest| latest else return listed;
    const now = tx.state.now_ms orelse 0;
    if (confirmed.listed_ms == null) confirmed.listed_ms = now;
    if (confirmed.turn and supervised(confirmed.access) and !supervised(listed) and supervised(t.saved.selection.access) and !t.access_again and now - confirmed.listed_ms.? < ACCESS_AGAIN_MS) {
        t.access_again = true;
        t.saved.supervise = true;
        try persist(tx, i);
    }
    return listed;
}
/// The host answered and won't save it, as opposed to not reaching it, it being busy or restarting.
fn refused(failure: h.LocalError) bool {
    if (failure.retryable or failure.retry_after_ms != null or !eq(failure.domain, "rpc")) return false;
    inline for (.{ "conflict", "runtime_identity_mismatch", "invalid_state" }) |code| if (eq(failure.rpc_code orelse "", code)) return false;
    return true;
}
fn accessDenied(failure: h.LocalError) bool {
    return eq(failure.rpc_code orelse "", "access_denied");
}
fn accessFailed(tx: *h.Transaction, request: Request, failure: h.LocalError) E!void {
    const t = &tx.state.chat.threads[request.thread];
    const access = t.access_saving.?;
    t.access_saving = null;
    if (eq(failure.rpc_code orelse "", "conflict") and t.access_conflicts < 3) {
        t.access_conflicts += 1;
        return saveAccess(tx, request.thread, access, request.intent);
    }
    t.access_conflicts = 0;
    if (!supervised(access) and accessDenied(failure)) {
        try raiseRefused(tx, request.thread);
        // The host runs it supervised anyway.
        return if (t.slash_waiting) |run| runSlash(tx, request.thread, run);
    }
    if (t.slash_waiting) |run| {
        // The command never goes out with a level the host didn't confirm.
        t.slash_waiting = null;
        operation(tx, run.intent, "failed", failure);
        t.@"error" = failure;
    }
    if (!t.saved.supervise) return;
    if (!refused(failure)) {
        // Kept until the host has it. A lost connection goes on as soon as it is back.
        t.access_attempts +|= 1;
        const delay = failure.retry_after_ms orelse @as(u32, 500) << @intCast(@min(t.access_attempts, 6));
        t.access_retry_at = if (rpc.cancelled(failure) or eq(failure.rpc_code orelse "", "runtime_identity_mismatch")) 0 else (tx.state.now_ms orelse 0) + delay;
        return;
    }
    t.saved.supervise = false;
    t.access_attempts = 0;
    t.@"error" = null;
    t.saved.selection.access = t.metadata.access_mode;
    t.saved.revision += 1;
    if (!supervised(t.metadata.access_mode)) {
        t.access_error = .{ .domain = "lifecycle", .code = "access_not_saved", .message = "Couldn't switch to Supervised, so this chat still has Full access." };
        // It waited for the switch, so it doesn't go out at the old level by itself.
        if (t.saved.followup) |*f| if (eq(f.delivery, "unsent")) {
            f.paused = true;
            f.@"error" = t.access_error;
        };
    }
    try persist(tx, request.thread);
}
/// A phone paired with Chat access can't raise a chat's level: show the level that counts.
fn raiseRefused(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    // Nothing was saved, so any list read from now on is right.
    try hostHas(tx, i, SUPERVISED, (tx.state.sync.catalog_revision orelse 0) + 1);
    t.access_again = true;
    if (supervised(t.saved.selection.access)) return;
    t.saved.selection.access = SUPERVISED;
    t.saved.revision += 1;
    t.@"error" = null;
    t.access_error = .{ .domain = "lifecycle", .code = "access_not_raised", .message = "This phone is paired with Chat access, so this chat stays Supervised." };
    try persist(tx, i);
}
/// The host runs a slash command with the access it has saved for the chat, at most, and an older
/// host with exactly that one, so a level it doesn't have yet is saved first.
fn runSlash(tx: *h.Transaction, i: usize, run: SlashRun) E!void {
    const t = &tx.state.chat.threads[i];
    const a = tx.allocator();
    // No level is full access, here and on the host.
    const access = t.saved.selection.access orelse FULL_ACCESS;
    if (t.saved.supervise or supervised(access) != supervised(t.metadata.access_mode)) {
        t.slash_waiting = run;
        if (t.access_saving == null) return saveAccess(tx, i, access, run.intent);
        return operation(tx, run.intent, "pending", null);
    }
    t.slash_waiting = null;
    try call(tx, i, .slash_run, "provider.slash.run", .{ .provider = t.saved.selection.provider orelse t.metadata.provider, .project_path = t.cwd, .thread_id = t.metadata.provider_thread_id, .command = run.command, .args = run.args, .raw_text = try std.fmt.allocPrint(a, "/{s} {s}", .{ run.command, run.args }), .workspace_id = t.workspace_id, .local_thread_id = t.id, .access_mode = access }, true, run.intent);
}
fn beginSend(tx: *h.Transaction, i: usize, intent_id: []const u8, followup: bool, voice: bool) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.detached_from_tail) {
        t.find.reveal = false;
        try jumpLatest(tx, i, "");
    }
    const a = tx.allocator();
    const turn_id = if (followup) t.saved.followup.?.next_turn_id else try std.fmt.allocPrint(a, "mobile:{s}:{d}", .{ tx.state.config.session_nonce, tx.state.next_id });
    const message_id = try std.fmt.allocPrint(a, "{s}:user", .{turn_id});
    t.send = .{ .intent = intent_id, .revision = t.saved.revision, .text = if (followup) t.saved.followup.?.text else if (std.mem.startsWith(u8, t.saved.text, "!!")) t.saved.text[1..] else t.saved.text, .inputs = if (followup) t.saved.followup_inputs else t.saved.inputs, .settings = if (followup) t.saved.followup_settings.? else metadata(t), .turn_id = turn_id, .message_id = message_id, .followup = followup, .voice = voice, .reply = if (followup) t.saved.followup_reply else t.saved.reply };
    // A follow-up waited with the settings of the moment it was written. If the
    // access was lowered since, here or on another device, that counts.
    if (followup and eq(t.saved.selection.access orelse "", "supervised")) t.send.?.settings.access_mode = "supervised";
    t.send_intent = intent_id;
    t.access_error = null;
    const sending = hostSelection(t.send.?.settings);
    if (t.saved.selection_base) |base| t.selection_sent = if (sameSelection(base, sending)) null else sending;
    t.overlay = &.{};
    try add(m.Row, a, &t.overlay, .{ .id = message_id, .role = "user", .body = t.send.?.text, .delivery = "optimistic", .created_at_ms = tx.state.wall_time_ms, .attachments = try attachments(a, t.send.?.inputs), .reply_to = if (t.send.?.reply) |reply| replyRow(t, reply) else null });
    if (needsUpsert(t, t.send.?.settings)) try upsert(tx, i) else try uploadNext(tx, i);
}
/// Largest attached file (25 MiB). Bytes live in `Host.blobs` outside the cloned
/// state, staged either inline in `draft_set` or streamed via `draft_attachment_chunk`.
pub const MAX_FILE_BYTES: usize = 25 * 1024 * 1024;
/// Largest aggregate staged draft attachments across all open drafts.
pub const MAX_DRAFT_ATTACHMENT_BYTES: usize = 100 * 1024 * 1024;
/// Largest decoded chunk accepted in one `draft_attachment_chunk` call.
const MAX_DRAFT_CHUNK_BYTES: usize = 4 * 1024 * 1024;
const DRAFT_BLOB_PREFIX = "draft:";
fn draftBlobKey(a: A, local_id: []const u8) E![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ DRAFT_BLOB_PREFIX, local_id });
}
fn isDraftBlobReferenced(state: *const h.State, local_id: []const u8) bool {
    for (state.chat.threads) |t| {
        for (t.saved.inputs) |item| if (eq(item.local_id, local_id)) return true;
        for (t.saved.followup_inputs) |item| if (eq(item.local_id, local_id)) return true;
        if (t.send) |s| for (s.inputs) |item| if (eq(item.local_id, local_id)) return true;
    }
    return false;
}
fn dropUnusedDraftBlobs(tx: *h.Transaction, candidates: []const wire.AttachmentInput) E!void {
    for (candidates) |item| {
        if (!isDraftBlobReferenced(&tx.state, item.local_id)) {
            try tx.blob(.{ .drop = try draftBlobKey(tx.allocator(), item.local_id) });
        }
    }
}
/// Stages raw bytes for a draft attachment into `Host.blobs` in chunks so files
/// up to 25 MiB never cross FFI as a single giant JSON string or live in cloned state.
/// Passing `offset == 0` and empty `data_base64` drops any staged bytes for `local_id`.
pub fn stageAttachmentChunk(tx: *h.Transaction, event: V) E!void {
    const local_id = try h.string(event, "local_id");
    if (local_id.len == 0 or local_id.len > 256) return error.InvalidArgument;
    const offset_raw = try h.integer(event, "offset");
    if (offset_raw < 0) return error.InvalidArgument;
    const offset = std.math.cast(usize, offset_raw) orelse return error.InvalidArgument;
    const data_b64 = try h.string(event, "data_base64");
    const blob_key = try draftBlobKey(tx.allocator(), local_id);
    if (offset == 0 and data_b64.len == 0) {
        try tx.blob(.{ .drop = blob_key });
        return;
    }
    const bytes = try @import("auth.zig").decode64Limit(tx.allocator(), data_b64, MAX_DRAFT_CHUNK_BYTES);
    if (bytes.len == 0) return error.InvalidArgument;
    const max_one = @min(tx.state.rpc.limits.max_attachment_bytes, MAX_FILE_BYTES);
    if (offset == 0) {
        if (bytes.len > max_one) return error.ResourceLimit;
        const existing_len = if (try tx.blobBytes(blob_key)) |b| b.len else 0;
        const total_without = tx.blobPrefixTotalBytes(DRAFT_BLOB_PREFIX) -| existing_len;
        if (total_without +| bytes.len > MAX_DRAFT_ATTACHMENT_BYTES) return error.ResourceLimit;
        try tx.blob(.{ .drop = blob_key });
        try tx.blob(.{ .append = .{ .key = blob_key, .bytes = bytes } });
    } else {
        const existing = (try tx.blobBytes(blob_key)) orelse return error.InvalidArgument;
        if (existing.len != offset) return error.InvalidArgument;
        if (offset +| bytes.len > max_one) return error.ResourceLimit;
        if (tx.blobPrefixTotalBytes(DRAFT_BLOB_PREFIX) +| bytes.len > MAX_DRAFT_ATTACHMENT_BYTES) return error.ResourceLimit;
        try tx.blob(.{ .append = .{ .key = blob_key, .bytes = bytes } });
    }
}
fn isImage(mime: []const u8) bool {
    return std.mem.startsWith(u8, mime, "image/");
}
/// Whether the host stages files that are not images (`chat.attachments.files.v1`).
fn filesSupported(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (eq(name, "chat.attachments.files.v1")) return true;
    return false;
}
fn uploadNext(tx: *h.Transaction, i: usize) E!void {
    const t = &tx.state.chat.threads[i];
    const send = &t.send.?;
    if (send.index < send.inputs.len) {
        const input = send.inputs[send.index];
        const size = std.fmt.parseInt(u64, input.byte_size, 10) catch return error.InvalidArgument;
        // A file that is not an image is staged under its name; the host hands its path to the agent.
        if (isImage(input.mime))
            try call(tx, i, .create, "chat.attachment.create", .{ .mime = input.mime, .byte_size = size }, true, send.intent)
        else
            try call(tx, i, .create, "chat.attachment.create", .{ .mime = input.mime, .byte_size = size, .name = input.name }, true, send.intent);
    } else {
        var ids: []const []const u8 = &.{};
        for (send.attachments) |item| try add([]const u8, tx.allocator(), &ids, item.attachment_id.?);
        const meta = send.settings;
        var params = try value(tx.allocator(), .{ .turn_id = send.turn_id, .workspace_id = t.workspace_id, .local_thread_id = t.id, .message_id = send.message_id, .prompt = send.text, .thread_title = meta.title, .provider = meta.provider, .harness = meta.harness, .provider_thread_id = meta.provider_thread_id, .model_ref = meta.model_ref, .reasoning_effort = meta.reasoning_effort, .opencode_reasoning_variant = meta.reasoning_variant, .fast_mode = eq(meta.fast_mode orelse "off", "on"), .access_mode = meta.access_mode, .attachments = ids });
        send.route = try addRoute(tx.allocator(), &tx.state, t, &params, ids.len > 0);
        // Spoken turns ask the agent for a short, speakable reply; the daemon hides the note.
        if (send.voice) try params.object.put(tx.allocator(), "orchestration_note", .{ .string = VOICE_NOTE });
        // A reply quotes a passage; the daemon stores it beside the message and shows it to the agent.
        if (send.reply) |reply| try params.object.put(tx.allocator(), "reply_to", try replyParams(tx.allocator(), t, reply));
        try call(tx, i, .start, "chat.turn.start", params, true, send.intent);
    }
}
fn workspacePath(state: *const h.State, workspace_id: []const u8) []const u8 {
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| {
        if (eq(p.s(w, "workspace_id"), workspace_id)) return p.s(w, "path");
    }
    return "";
}
/// Turn and shell routes. Like the web client, a remote turn runs on a repository route: the host
/// stages uploaded attachments only there. A thread without repository metadata (legacy or
/// desktop-created) takes the workspace manifest repository that holds its cwd.
/// Returns the manifest route it chose, which the host records on the thread once a turn starts.
fn addRoute(a: A, state: *const h.State, t: *const Thread, params: *V, staged: bool) E!?ManifestRoute {
    if (t.metadata.repository_id != null or t.metadata.repository_cwd != null) {
        try params.object.put(a, "repository_id", .{ .string = t.metadata.repository_id orelse "primary" });
        try params.object.put(a, "relative_cwd", if (t.metadata.repository_cwd) |v| .{ .string = v } else .null);
    } else if (manifestRoute(state, t, staged)) |found| {
        try params.object.put(a, "repository_id", .{ .string = found.repository_id });
        try params.object.put(a, "relative_cwd", if (found.relative_cwd) |v| .{ .string = v } else .null);
        return found;
    } else {
        const fallback_path = if (t.cwd.len > 0) t.cwd else workspacePath(state, t.workspace_id);
        if (fallback_path.len > 0) {
            try params.object.put(a, "project_path", .{ .string = fallback_path });
        } else {
            // Never send an empty `project_path`: the daemon rejects empty workspace paths
            // during acceptance staging. Route through the workspace's `primary` repository.
            const fallback: ManifestRoute = .{ .repository_id = store.PRIMARY_REPOSITORY_ID, .relative_cwd = null };
            try params.object.put(a, "repository_id", .{ .string = fallback.repository_id });
            try params.object.put(a, "relative_cwd", .null);
            return fallback;
        }
    }
    return null;
}
pub const ManifestRoute = struct { repository_id: []const u8, relative_cwd: ?[]const u8 };
/// The listed repository whose checkout on this runtime holds the thread's cwd (the deepest one;
/// the workspace default on a tie or without a cwd), with the cwd relative to its root. Null when
/// the cwd lies outside every checkout, or sync lists no manifest and nothing is `staged`: the
/// project path then stays. An empty manifest is a legacy one-path workspace whose stable
/// `primary` repository is its path; staged uploads need that route even on such a listing.
pub fn manifestRoute(state: *const h.State, t: *const Thread, staged: bool) ?ManifestRoute {
    return manifestRouteFor(state, t.workspace_id, t.metadata.runtime_id, t.cwd, staged);
}
pub fn manifestRouteFor(state: *const h.State, workspace_id: []const u8, runtime_id: ?[]const u8, thread_cwd: []const u8, staged: bool) ?ManifestRoute {
    var ws: V = .null;
    for (p.rows(p.get(p.get(state.sync.snapshot, "snapshot"), "workspaces"))) |w| if (eq(p.s(w, "workspace_id"), workspace_id)) {
        ws = w;
    };
    if (ws == .null) return null;
    const listed = p.rows(p.get(ws, "repositories"));
    if (listed.len == 0 and !staged) return null;
    const legacy = [_]V{V{ .object = .empty }};
    const repositories = if (listed.len > 0) listed else &legacy;
    const default_id = if (p.s(ws, "default_repository_id").len > 0) p.s(ws, "default_repository_id") else store.PRIMARY_REPOSITORY_ID;
    const runtime = runtime_id orelse state.rpc.runtime_id orelse "";
    const cwd = std.mem.trimEnd(u8, thread_cwd, "/");
    var best: ?ManifestRoute = null;
    var best_len: usize = 0;
    for (repositories) |repo| {
        const id = if (listed.len > 0) p.s(repo, "repository_id") else store.PRIMARY_REPOSITORY_ID;
        if (id.len == 0) continue;
        const bindings = p.rows(p.get(repo, "bindings"));
        var root: ?[]const u8 = if (listed.len > 0) null else std.mem.trimEnd(u8, p.s(ws, "path"), "/");
        // Only this runtime's checkout routes here; a lone binding counts when the runtime is unknown.
        for (bindings) |b| if (eq(p.s(b, "runtime_id"), runtime) or (runtime.len == 0 and bindings.len == 1)) {
            root = std.mem.trimEnd(u8, p.s(b, "root_path"), "/");
        };
        const is_default = eq(id, default_id);
        if (cwd.len == 0) {
            if (is_default) return .{ .repository_id = id, .relative_cwd = null };
            continue;
        }
        const r = root orelse continue;
        if (r.len == 0) continue;
        const relative: ?[]const u8 = if (eq(cwd, r)) null else if (std.mem.startsWith(u8, cwd, r) and cwd.len > r.len and cwd[r.len] == '/') cwd[r.len + 1 ..] else continue;
        if (best == null or r.len > best_len or (r.len == best_len and is_default)) {
            best = .{ .repository_id = id, .relative_cwd = relative };
            best_len = r.len;
        }
    }
    return best;
}
fn uploadChunk(tx: *h.Transaction, i: usize) E!void {
    const send = &tx.state.chat.threads[i].send.?;
    const input = send.inputs[send.index];
    const bytes: []const u8 = if (try tx.blobBytes(try draftBlobKey(tx.allocator(), input.local_id))) |raw|
        raw
    else
        try @import("auth.zig").decode64Limit(tx.allocator(), input.bytes_base64, tx.state.rpc.limits.max_attachment_bytes);
    const item = send.attachments[send.index];
    if (send.offset == bytes.len) {
        try call(tx, i, .commit, "chat.attachment.commit", .{ .attachment_id = item.attachment_id.? }, true, send.intent);
    } else {
        const end = @min(bytes.len, send.offset + send.chunk);
        send.sent_bytes = end - send.offset;
        try call(tx, i, .append, "chat.attachment.append", .{ .attachment_id = item.attachment_id.?, .offset = send.offset, .data = try rpc.encodeBase64(tx.allocator(), bytes[send.offset..end]) }, true, send.intent);
    }
}
// These requests can originate from Needs you without an open chat.
fn questionIntent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    const id = p.s(event, "intent_id");
    const list = eq(tag, "question_list");
    if (!online(tx)) return reject(tx, id, "offline");
    if (!scope(tx, if (list) "chat:read" else "chat:write")) return reject(tx, id, "insufficient_scope");
    for (tx.state.rpc.runtime_capabilities) |cap| {
        if (eq(cap, @import("headless").protocol.CHAT_QUESTIONS_CAPABILITY)) break;
    } else return reject(tx, id, "unsupported");
    if (list) {
        const thread = p.get(event, "thread_id");
        if (thread == .null) return call(tx, 0, .question_list, "chat.question.list", .{}, false, id);
        if (thread.string.len == 0) return reject(tx, id, "invalid_params");
        return call(tx, 0, .question_list, "chat.question.list", .{ .thread_id = thread.string }, false, id);
    }
    const params = try h.decode(QuestionAnswer, tx.allocator(), event);
    if (params.action) |action| {
        if (params.answers.len != 0 or !(eq(action, "snooze") or eq(action, "dismiss") or eq(action, "delegate"))) return reject(tx, id, "invalid_params");
    }
    if (params.remember) |offer| {
        if (!eq(params.action orelse "", "delegate") or offer.workspace_id.len == 0 or offer.decision_type.len == 0) return reject(tx, id, "invalid_params");
        // An older host would drop the field and remember nothing.
        for (tx.state.rpc.runtime_capabilities) |cap| {
            if (eq(cap, @import("headless").protocol.COMPANION_DELEGATION_CAPABILITY)) break;
        } else return reject(tx, id, "unsupported");
    }
    const bytes = std.json.Stringify.valueAlloc(tx.allocator(), params, .{ .emit_null_optional_fields = false }) catch |e| return h.mapError(e);
    try call(tx, 0, .question_answer, "chat.question.answer", try h.parse(tx.allocator(), bytes), true, id);
}

fn questionResult(tx: *h.Transaction, request: Request, result: rpc.Result) E!void {
    if (result.@"error") |failure| {
        const uncertain = request.kind == .question_answer and eq(failure.delivery orelse "", "uncertain");
        var shown = failure;
        // Nothing was answered: the card stays open with a different offer, or none.
        if (eq(failure.rpc_code orelse "", "scope_changed")) {
            shown.code = "scope_changed";
            shown.message = "What Verde would remember has changed. Check the question again.";
        }
        return operation(tx, request.intent, if (uncertain) "uncertain" else "failed", shown);
    }
    const data = result.value orelse .null;
    if (request.kind == .question_list) {
        if (p.get(data, "items") != .array) return reject(tx, request.intent, "invalid_response");
    } else if (p.s(data, "id").len == 0 or p.get(data, "questions") != .array) return reject(tx, request.intent, "invalid_response");

    // Bound in-memory replies while allowing concurrent thread and inbox reads.
    const replies = &tx.state.chat.questions;
    if (replies.len >= 8) replies.* = replies.*[1..];
    try add(QuestionResult, tx.allocator(), replies, .{ .intent = request.intent, .json = try h.encode(tx.allocator(), data) });
    operation(tx, request.intent, "succeeded", null);
}

/// Chat intents use the host's rolling receipt deduplication before entering here.
pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!bool {
    if (eq(tag, "question_list") or eq(tag, "question_answer")) {
        try questionIntent(tx, tag, event);
        return true;
    }
    var owned = false;
    inline for (.{ "chat_react", "chat_watch", "focus", "thread_open", "thread_load_older", "history_search", "history_load_more", "draft_set", "composer_select", "composer_reply", "send", "turn_cancel", "turn_ask_again", "followup_submit", "followup_retry", "followup_send_again", "followup_dismiss", "followup_pull_back", "followup_cancel", "approval_decide", "approval_text", "shell_prepare", "shell_confirm", "slash_search", "slash_run", "mention_search" }) |name| {
        if (eq(tag, name)) owned = true;
    }
    if (!owned and !chat_find.action(tag) and !eq(tag, "thread_load_newer") and !eq(tag, "jump_to_latest")) return false;
    const id = p.s(event, "intent_id");
    if (eq(tag, "history_search") or eq(tag, "history_load_more")) {
        if (!online(tx) or !scope(tx, "chat:read")) {
            reject(tx, id, "unavailable");
            return true;
        }
        if (eq(tag, "history_search")) {
            tx.state.chat.history_epoch += 1;
            tx.state.chat.history_restarts = 0;
            tx.state.chat.history = .{ .query = p.s(event, "query"), .items = &.{}, .next_cursor = null, .loading = false, .@"error" = null };
            tx.state.chat.history_workspace = p.s(event, "workspace_id");
            tx.state.chat.history_cursors = &.{};
        } else if (tx.state.chat.history.loading or tx.state.chat.history.next_cursor == null) {
            reject(tx, id, "no_more_history");
            return true;
        }
        try historyPage(tx, id);
        return true;
    }
    if (eq(tag, "shell_confirm")) {
        for (tx.state.chat.threads, 0..) |*t, i| {
            const confirmation = t.confirmation orelse continue;
            if (!eq(confirmation.id, p.s(event, "confirmation_id"))) continue;
            t.confirmation = null;
            if (!p.yes(p.get(event, "accept"))) {
                operation(tx, id, "succeeded", null);
                return true;
            }
            if (!online(tx) or !scope(tx, "chat:write") or !scope(tx, "terminal:write") or !eq(t.confirmation_route, try route(tx.allocator(), t))) {
                reject(tx, id, "stale_confirmation");
                return true;
            }
            var params = try value(tx.allocator(), .{ .workspace_id = t.workspace_id, .local_thread_id = t.id, .command = confirmation.command, .confirmed = true });
            _ = try addRoute(tx.allocator(), &tx.state, t, &params, false);
            try call(tx, i, .shell, "chat.shell.run", params, true, id);
            return true;
        }
        reject(tx, id, "stale_confirmation");
        return true;
    }
    if (eq(tag, "chat_watch") and !p.yes(p.get(event, "on"))) {
        // Stopping never needs the host; an unknown thread is already unwatched.
        for (tx.state.chat.threads) |*t| if (eq(t.workspace_id, p.s(event, "workspace_id")) and eq(t.id, p.s(event, "thread_id"))) {
            t.watched = false;
        };
        if (tx.state.chat.watch_pending) |w| if (eq(w.workspace_id, p.s(event, "workspace_id")) and eq(w.thread_id, p.s(event, "thread_id"))) {
            operation(tx, w.intent, "succeeded", null);
            tx.state.chat.watch_pending = null;
        };
        operation(tx, id, "succeeded", null);
        return true;
    }
    if (eq(tag, "focus")) {
        const next_ws = p.s(event, "workspace_id");
        const next_th = if (p.get(event, "thread_id") == .string) p.s(event, "thread_id") else "";
        for (tx.state.chat.threads) |*t| {
            const switching_away = t.focused and (next_th.len == 0 or !eq(t.workspace_id, next_ws) or !eq(t.id, next_th));
            t.focused = false;
            if (switching_away) try chat_find.close(tx, t);
        }
        if (tx.state.chat.focus_pending) |pending| {
            operation(tx, pending.intent, "succeeded", null);
            tx.state.chat.focus_pending = null;
        }
    }
    if (eq(tag, "focus") and p.get(event, "thread_id") == .null) {
        operation(tx, id, "succeeded", null);
        return false;
    }
    const watch = eq(tag, "chat_watch");
    const opening_focus = eq(tag, "focus") or eq(tag, "thread_open");
    if (watch) {
        // A newer watch replaces one still waiting for sync.
        if (tx.state.chat.watch_pending) |w| operation(tx, w.intent, "succeeded", null);
        tx.state.chat.watch_pending = null;
    }
    const i = (try ensure(tx, p.s(event, "workspace_id"), p.s(event, "thread_id"))) orelse {
        if (watch and p.s(event, "workspace_id").len > 0 and p.s(event, "thread_id").len > 0) {
            // The companion list can name its thread before sync lists it: a cold start reads
            // the short list before the snapshot and catalog land, and a new companion's thread
            // reaches sync later still. Refusing here left the companion "Waking…" for good
            // (the app sends one watch per thread), so keep it and attach once sync lists it.
            for (tx.state.chat.threads) |*other| other.watched = false;
            tx.state.chat.watch_pending = .{ .workspace_id = p.s(event, "workspace_id"), .thread_id = p.s(event, "thread_id"), .intent = id };
            operation(tx, id, "pending", null);
            return true;
        }
        if (opening_focus and p.s(event, "workspace_id").len > 0 and p.s(event, "thread_id").len > 0 and (!online(tx) or !tx.state.sync.has_catalog or tx.state.sync.loading)) {
            // Opening a cached remote thread while its host is still connecting or paging its
            // thread catalog must wait for sync instead of permanently stranding the thread.
            tx.state.chat.focus_pending = .{ .workspace_id = p.s(event, "workspace_id"), .thread_id = p.s(event, "thread_id"), .intent = id };
            operation(tx, id, "pending", null);
            return true;
        }
        reject(tx, id, "thread_unavailable");
        return true;
    };
    if (watch) {
        try startWatch(tx, i, id);
        return true;
    }
    const t = &tx.state.chat.threads[i];
    if (chat_find.action(tag)) {
        try chat_find.change(tx, t, tag, event);
        operation(tx, id, "succeeded", null);
        return true;
    }
    if (eq(tag, "chat_react")) {
        const message_id = p.s(event, "message_id");
        const emoji = p.s(event, "emoji");
        if (message_id.len == 0 or message_id.len > 256 or !isReactionEmoji(emoji)) {
            reject(tx, id, "invalid_reaction");
            return true;
        }
        if (!online(tx) or !scope(tx, "chat:write")) {
            reject(tx, id, "unavailable");
            return true;
        }
        const on = p.yes(p.get(event, "on"));
        const a = tx.allocator();
        const before = overrideOf(t, message_id);
        const current = before orelse rowReactions(t, message_id);
        try setOverride(a, t, message_id, try toggled(a, current, emoji, .{ .kind = "user" }, on));
        try add(ReactionPending, a, &t.reaction_pending, .{ .intent = id, .message_id = message_id, .before = before });
        try call(tx, i, .react, "chat.message.react", .{ .workspace_id = t.workspace_id, .thread_id = t.id, .message_id = message_id, .emoji = emoji, .on = on }, true, id);
        return true;
    }
    if (eq(tag, "draft_set")) {
        const inputs = try tx.allocator().dupe(wire.AttachmentInput, try h.decode([]const wire.AttachmentInput, tx.allocator(), p.get(event, "attachments")));
        if (inputs.len > 16) return error.ResourceLimit;
        var draft_bytes: usize = 0;
        var has_file = false;
        const max_one = @min(tx.state.rpc.limits.max_attachment_bytes, MAX_FILE_BYTES);
        for (inputs, 0..) |*input, n| {
            const size = std.fmt.parseInt(u64, input.byte_size, 10) catch return error.InvalidArgument;
            if (size == 0 or size > max_one or input.local_id.len == 0 or std.mem.indexOfScalar(u8, input.mime, '/') == null) return error.InvalidArgument;
            for (inputs[0..n]) |previous| if (eq(previous.local_id, input.local_id)) return error.InvalidArgument;
            const blob_key = try draftBlobKey(tx.allocator(), input.local_id);
            if (input.bytes_base64.len > 0) {
                const bytes = try @import("auth.zig").decode64Limit(tx.allocator(), input.bytes_base64, max_one);
                if (size != bytes.len) return error.InvalidArgument;
                try tx.blob(.{ .drop = blob_key });
                try tx.blob(.{ .append = .{ .key = blob_key, .bytes = bytes } });
                // Keep small inline attachments (<= 256 KiB) in `t.saved.inputs` so persisted
                // drafts survive restart; larger attachments live in `Host.blobs` only.
                if (bytes.len > 256 * 1024) input.bytes_base64 = "";
            } else if (try tx.blobBytes(blob_key)) |existing_blob| {
                if (size != existing_blob.len) return error.InvalidArgument;
            } else {
                // Restored small drafts may still hold inline base64 in `t.saved.inputs`.
                var matched = false;
                for (t.saved.inputs) |old| {
                    if (eq(old.local_id, input.local_id) and eq(old.byte_size, input.byte_size) and old.bytes_base64.len > 0) {
                        const bytes = try @import("auth.zig").decode64Limit(tx.allocator(), old.bytes_base64, max_one);
                        if (size != bytes.len) return error.InvalidArgument;
                        try tx.blob(.{ .drop = blob_key });
                        try tx.blob(.{ .append = .{ .key = blob_key, .bytes = bytes } });
                        input.* = old;
                        input.bytes_base64 = "";
                        matched = true;
                        break;
                    }
                }
                if (!matched) return error.InvalidArgument;
            }
            draft_bytes += @intCast(size);
            if (!isImage(input.mime)) has_file = true;
        }
        if (draft_bytes > MAX_DRAFT_ATTACHMENT_BYTES) return error.ResourceLimit;
        if (has_file and !filesSupported(&tx.state)) {
            // An older host stages images only and would refuse the upload at send.
            operation(tx, id, "failed", .{ .code = "unsupported", .message = "Update verde on the computer to attach files that aren't images." });
            return true;
        }
        if (t.saved.revision == std.math.maxInt(u64)) return error.ResourceLimit;
        const previous_inputs = t.saved.inputs;
        t.saved.revision += 1;
        t.saved.text = p.s(event, "text");
        t.saved.inputs = inputs;
        t.edited = true;
        try dropUnusedDraftBlobs(tx, previous_inputs);
        try add([]const u8, tx.allocator(), &t.storage_intents, id);
        operation(tx, id, "pending", null);
        try persist(tx, i);
        return true;
    }
    if (eq(tag, "composer_select")) {
        var selection = try h.decode(m.Selection, tx.allocator(), event);
        if (selection.provider == null) selection.provider = t.saved.selection.provider;
        const picked = selection.model;
        selection.model = c.canonicalModel(selection.provider, picked);
        const current = t.saved.selection;
        const same_provider = eq(selection.provider orelse "", current.provider orelse "");
        // Only what changes must be on offer. Hosts retire models, so a chat can already run one
        // that is no longer listed; that must not block its other settings.
        const same_model = same_provider and optEq(selection.model, current.model);
        const catalogs = try c.catalogs(tx.allocator(), selection, if (same_provider) t.dynamic_models else .null, .null);
        // "" is a picked Default, kept apart from null (nobody picked) only where Default is on offer.
        if (eq(selection.effort orelse "", "") and !c.contains(catalogs.efforts, "")) selection.effort = null;
        if (catalogs.models.len == 0 or !(same_model or c.contains(catalogs.models, selection.model) or c.contains(catalogs.models, picked)) or
            !(c.contains(catalogs.efforts, selection.effort) or (same_model and optEq(selection.effort, current.effort))) or
            !(c.contains(catalogs.access, selection.access) or optEq(selection.access, current.access)) or
            !(c.contains(catalogs.speeds, selection.speed) or (same_model and optEq(selection.speed, current.speed))))
        {
            reject(tx, id, "invalid_selection");
            return true;
        }
        // A switch to Supervised is saved at once (`pump`), any other level goes with the next message.
        const lowered = supervised(selection.access) and !supervised(current.access);
        t.saved.supervise = supervised(selection.access) and (t.saved.supervise or lowered);
        if (supervised(selection.access) != supervised(current.access)) {
            t.access_again = false;
            t.access_picked = true;
            t.access_attempts = 0;
            t.access_conflicts = 0;
            t.access_retry_at = 0;
            t.access_error = null;
        }
        // A message that is still being uploaded runs with it too.
        if (lowered and !exists(tx, i, .start)) if (t.send) |*sending| {
            sending.settings.access_mode = SUPERVISED;
        };
        t.saved.selection = selection;
        t.saved.revision += 1;
        t.edited = true;
        t.catalog_epoch += 1;
        t.slash = .null;
        t.confirmation = null;
        if (!same_provider) t.dynamic_models = .null;
        try add([]const u8, tx.allocator(), &t.storage_intents, id);
        operation(tx, id, "pending", null);
        try persist(tx, i);
        return true;
    }
    if (eq(tag, "composer_reply")) {
        // Saved with the draft (like its text) so the pending reply survives a restart.
        const message_id = p.s(event, "message_id");
        const reply: ?m.Reply = if (message_id.len == 0) null else boundedReply(tx.allocator(), message_id, p.s(event, "quote"), p.s(event, "author")) catch |e| switch (e) {
            error.InvalidArgument => {
                reject(tx, id, "invalid_reply");
                return true;
            },
            else => return e,
        };
        if (t.saved.revision == std.math.maxInt(u64)) return error.ResourceLimit;
        t.saved.reply = reply;
        t.saved.revision += 1;
        t.edited = true;
        try add([]const u8, tx.allocator(), &t.storage_intents, id);
        operation(tx, id, "pending", null);
        try persist(tx, i);
        return true;
    }
    if (eq(tag, "followup_dismiss") or eq(tag, "followup_pull_back") or eq(tag, "followup_cancel")) {
        const f = if (t.saved.followup) |*f| f else {
            reject(tx, id, "followup_unavailable");
            return true;
        };
        if (!eq(f.id, p.s(event, "followup_id"))) {
            reject(tx, id, "stale_followup");
            return true;
        }
        if (eq(tag, "followup_dismiss")) {
            if (eq(f.delivery, "sending")) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            if (p.yes(p.get(event, "restore_to_draft"))) {
                t.saved.text = if (t.saved.text.len == 0) f.text else try std.fmt.allocPrint(tx.allocator(), "{s}\n\n{s}", .{ t.saved.text, f.text });
                for (t.saved.followup_inputs) |input| try add(wire.AttachmentInput, tx.allocator(), &t.saved.inputs, input);
                if (t.saved.reply == null) t.saved.reply = t.saved.followup_reply;
                t.saved.revision += 1;
            }
        } else {
            if (!eq(f.delivery, "unsent")) {
                reject(tx, id, "delivery_unconfirmed");
                return true;
            }
            if (hasInFlightSend(&tx.state, i, t)) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            if (eq(tag, "followup_pull_back")) {
                t.saved.text = if (t.saved.text.len == 0) f.text else try std.fmt.allocPrint(tx.allocator(), "{s}\n\n{s}", .{ t.saved.text, f.text });
                for (t.saved.followup_inputs) |input| try add(wire.AttachmentInput, tx.allocator(), &t.saved.inputs, input);
                if (t.saved.reply == null) t.saved.reply = t.saved.followup_reply;
                t.saved.revision += 1;
            }
        }
        const previous_followup_inputs = t.saved.followup_inputs;
        t.saved.followup = null;
        t.saved.followup_inputs = &.{};
        t.saved.followup_settings = null;
        t.saved.followup_reply = null;
        t.followup_dispatch = false;
        t.followup_clear_draft = false;
        t.followup_check = null;
        try dropUnusedDraftBlobs(tx, previous_followup_inputs);
        try add([]const u8, tx.allocator(), &t.storage_intents, id);
        operation(tx, id, "pending", null);
        try persist(tx, i);
        tx.changed = true;
        return true;
    }
    if (eq(tag, "jump_to_latest")) {
        t.find.reveal = false;
        if (t.saved_live_rows == null and (!online(tx) or !scope(tx, "chat:read"))) {
            reject(tx, id, "unavailable");
            return true;
        }
        try jumpLatest(tx, i, id);
        return true;
    }
    if (!online(tx) or !scope(tx, "chat:read")) {
        if (eq(tag, "thread_open") or eq(tag, "focus")) {
            // Keep focus and schedule reconciliation so the transcript and composer recover
            // automatically once the host reconnects, and load the local draft immediately.
            t.focused = true;
            @import("orchestration.zig").again(tx, t.workspace_id, t.id, false);
            if (active(t)) t.page_refresh = true else t.reconcile = true;
            t.retry_at = 0;
            if (!t.loaded and t.storage_id == null) {
                const storage_key = try key(tx, t);
                const effect = try tx.emit("secure_store_get", .{ .key = storage_key });
                try tx.track(.store_get, effect, storage_key);
                t.storage_id = effect;
            }
        }
        reject(tx, id, "unavailable");
        return true;
    }
    if (eq(tag, "thread_open") or eq(tag, "focus")) {
        t.focused = true;
        @import("orchestration.zig").again(tx, t.workspace_id, t.id, true);
        t.retry_at = 0;
        t.retry_count = 0;
        if (!t.loaded and t.storage_id == null) {
            const storage_key = try key(tx, t);
            const effect = try tx.emit("secure_store_get", .{ .key = storage_key });
            try tx.track(.store_get, effect, storage_key);
            t.storage_id = effect;
        }
        if (t.loading) {
            // A page load for this thread is already in flight; coalesce instead of failing focus.
            if (id.len > 0) operation(tx, id, "succeeded", null);
        } else {
            try page(tx, i, false, id);
        }
        if (t.dynamic_models == .null and scope(tx, "runtime:read") and c.supportsModelDiscovery(t.saved.selection.provider orelse t.metadata.provider) and !exists(tx, i, .model_list)) try call(tx, i, .model_list, "provider.models.list", .{ .provider = t.saved.selection.provider orelse t.metadata.provider, .project_path = t.cwd }, false, "");
        return true;
    }
    if (eq(tag, "thread_load_newer")) {
        if (t.newer_cursor) |cursor| {
            try windowPage(tx, i, .newer, null, cursor, id);
        } else operation(tx, id, "succeeded", null);
        return true;
    }
    if (eq(tag, "thread_load_older")) {
        try page(tx, i, true, id);
        return true;
    }
    if (eq(tag, "slash_search")) {
        if (!scope(tx, "runtime:read")) {
            reject(tx, id, "insufficient_scope");
            return true;
        }
        try call(tx, i, .slash_list, "provider.slash.list", .{ .provider = t.saved.selection.provider orelse t.metadata.provider, .project_path = t.cwd }, false, id);
        return true;
    }
    if (eq(tag, "mention_search")) {
        if (!scope(tx, "repository:read")) {
            reject(tx, id, "insufficient_scope");
            return true;
        }
        t.search_epoch += 1;
        try call(tx, i, .mentions, "workspace.files.search", .{ .workspace_id = t.workspace_id, .repository_id = t.metadata.repository_id orelse "primary", .relative_cwd = t.metadata.repository_cwd, .query = p.s(event, "query"), .limit = @min(@as(u32, 20), tx.state.rpc.limits.max_page_items) }, false, id);
        return true;
    }
    if (eq(tag, "followup_retry")) {
        if (t.saved.followup) |*f| if (eq(f.id, p.s(event, "followup_id")) and eq(f.delivery, "uncertain")) {
            if (t.followup_check != null or exists(tx, i, .followup_tail) or exists(tx, i, .followup_page) or exists(tx, i, .followup_legacy)) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            const is_steer = eq(f.kind, "steer") and eq(f.state, "pending");
            const target_turn_id = if (is_steer) f.turn_id else f.next_turn_id;
            t.followup_intent = id;
            t.followup_check = .{ .followup_id = f.id, .turn_id = target_turn_id, .steer_id = f.steer_id, .is_steer = is_steer };
            // Recovery reads evidence only, including after daemon restart; never mutates or resends.
            try call(tx, i, .followup_tail, "chat.turn.tail", .{ .turn_id = target_turn_id, .after_seq = @as(u64, 0), .wait_ms = @as(u32, 0), .max_bytes = tx.state.rpc.limits.max_response_bytes }, false, id);
            tx.changed = true;
            return true;
        };
    }
    if (!scope(tx, "chat:write")) {
        reject(tx, id, "insufficient_scope");
        return true;
    }
    if ((eq(tag, "send") or eq(tag, "followup_submit") or eq(tag, "slash_run")) and !usable(&tx.state, t)) {
        operation(tx, id, "failed", NEVER_ASKS);
        return true;
    }
    if (eq(tag, "send") or eq(tag, "followup_submit")) {
        const revision = std.fmt.parseInt(u64, p.s(event, "draft_revision"), 10) catch return error.InvalidArgument;
        if (revision != t.saved.revision or !t.loaded or t.send != null or (t.saved.text.len == 0 and t.saved.inputs.len == 0)) {
            reject(tx, id, "draft_unavailable");
            return true;
        }
        if (eq(tag, "send")) {
            if (std.mem.startsWith(u8, t.saved.text, "!") and !std.mem.startsWith(u8, t.saved.text, "!!")) {
                if (!scope(tx, "terminal:write")) {
                    reject(tx, id, "insufficient_scope");
                    return true;
                }
                const command = std.mem.trim(u8, t.saved.text[1..], " \r\n\t");
                if (command.len == 0) {
                    reject(tx, id, "empty_command");
                    return true;
                }
                t.confirmation = .{ .id = try std.fmt.allocPrint(tx.allocator(), "confirm:{s}:{s}", .{ tx.state.config.session_nonce, id }), .command = command, .cwd = t.cwd };
                t.confirmation_route = try route(tx.allocator(), t);
                operation(tx, id, "succeeded", null);
                return true;
            }
            if (active(t)) {
                reject(tx, id, "turn_active");
                return true;
            }
            try beginSend(tx, i, id, false, p.yes(p.get(event, "voice")));
        } else if (eq(p.s(event, "kind"), "ask")) {
            // An inline question owns no next turn. Keep any queue intact, and keep
            // the draft until the host accepts the request. Never replay on failure.
            if (!canAsk(&tx.state, t) or exists(tx, i, .ask)) {
                operation(tx, id, "failed", .{ .code = "ask_unavailable", .message = "Mid-task replies are unavailable. Your draft is kept." });
                return true;
            }
            if (t.detached_from_tail) {
                t.find.reveal = false;
                try jumpLatest(tx, i, "");
            }
            const fid = try std.fmt.allocPrint(tx.allocator(), "mobile-ask:{s}:{d}", .{ tx.state.config.session_nonce, tx.state.next_id });
            try call(tx, i, .ask, "chat.turn.mid_task_reply", .{ .turn_id = t.turn.?.turn_id, .steer_id = fid, .prompt = t.saved.text }, true, id);
            t.send_intent = id;
        } else {
            // An accepted inline steer is only a receipt; the next follow-up may replace it.
            if (!active(t) or (t.saved.followup != null and !steerDelivered(t.saved.followup.?))) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            const fid = try std.fmt.allocPrint(tx.allocator(), "mobile-followup:{s}:{d}", .{ tx.state.config.session_nonce, tx.state.next_id });
            // Images can't ride a native steer; interrupt carries them into the next turn.
            const requested = p.s(event, "kind");
            t.saved.followup = .{ .id = fid, .kind = if (t.saved.inputs.len > 0 and eq(requested, "steer")) "queue" else requested, .turn_id = t.turn.?.turn_id, .steer_id = fid, .next_turn_id = try std.fmt.allocPrint(tx.allocator(), "{s}:next", .{fid}), .text = t.saved.text, .attachments = try attachments(tx.allocator(), t.saved.inputs), .voice = p.yes(p.get(event, "voice")) };
            t.saved.followup_inputs = t.saved.inputs;
            t.saved.followup_reply = t.saved.reply;
            t.saved.followup_settings = metadata(t);
            t.saved.route = try route(tx.allocator(), t);
            t.followup_intent = id;
            t.followup_dispatch = eq(t.saved.followup.?.kind, "steer");
            if (t.detached_from_tail and t.followup_dispatch) {
                t.find.reveal = false;
                try jumpLatest(tx, i, "");
            }
            t.followup_clear_draft = true;
            t.followup_check = null;
            // Receipt owns the draft; actual clearing waits for its durable acknowledgement.
            try persist(tx, i);
            operation(tx, id, "pending", null);
            // Interrupt: stop the running turn now (a stop with a pending follow-up is not a user
            // stop); the follow-up starts the next turn as soon as this one is terminal.
            if (eq(t.saved.followup.?.kind, "interrupt") and !t.turn.?.stop_pending) {
                t.turn.?.stop_pending = true;
                try call(tx, i, .cancel, "chat.turn.cancel", .{ .turn_id = t.turn.?.turn_id, .followup_pending = true }, true, "");
            }
        }
    } else if (eq(tag, "turn_cancel")) {
        if (!active(t) or !eq(t.turn.?.turn_id, p.s(event, "turn_id")) or t.turn.?.stop_pending) {
            reject(tx, id, "stale_turn");
            return true;
        }
        t.turn.?.stop_pending = true;
        try call(tx, i, .cancel, "chat.turn.cancel", .{ .turn_id = t.turn.?.turn_id }, true, id);
    } else if (eq(tag, "turn_ask_again")) {
        if (!active(t) or !eq(t.turn.?.turn_id, p.s(event, "turn_id"))) {
            reject(tx, id, "stale_turn");
            return true;
        }
        const turn_id = t.turn.?.turn_id;
        try call(tx, i, .ask_again, "chat.turn.ask_again", .{ .turn_id = turn_id }, true, id);
        aboutApproval(tx, turn_id, "");
    } else if (eq(tag, "approval_decide")) {
        const turn_id = p.s(event, "turn_id");
        const call_id = p.s(event, "call_id");
        const decision = p.s(event, "decision");
        const shown = approvalIs(t, turn_id, call_id);
        // Only an open chat is followed. A companion's card can answer another one, whose
        // requests only the daemon knows: it refuses the answer when that one is gone.
        const stale = if (eq(decision, "approve_rest"))
            !active(t) or !shown or t.approval.?.request == null or t.approval.?.request.?.rest == null
        else if (t.focused or t.watched)
            !active(t) or !shown
        else
            turn_id.len == 0 or call_id.len == 0;
        if (stale or (shown and eq(t.approval.?.resolution, "pending"))) {
            reject(tx, id, "stale_approval");
            return true;
        }
        if (shown) t.approval.?.resolution = "pending";
        if (eq(decision, "approve_rest")) {
            const rest = t.approval.?.request.?.rest.?;
            try call(tx, i, .approve, "chat.turn.allow_rest", .{ .turn_id = turn_id, .call_id = call_id, .offer = rest.offer }, true, id);
        } else {
            try call(tx, i, .approve, "chat.turn.approve", .{ .turn_id = turn_id, .call_id = call_id, .decision = decision }, true, id);
        }
        aboutApproval(tx, turn_id, call_id);
    } else if (eq(tag, "approval_text")) {
        const turn_id = p.s(event, "turn_id");
        const call_id = p.s(event, "call_id");
        if (!approvalIs(t, turn_id, call_id)) {
            reject(tx, id, "stale_approval");
            return true;
        }
        if (t.approval.?.real != null) {
            operation(tx, id, "succeeded", null);
            return true;
        }
        try call(tx, i, .approval_text, "chat.turn.tail", .{ .turn_id = turn_id, .approval_text = call_id }, false, id);
        aboutApproval(tx, turn_id, call_id);
    } else if (eq(tag, "shell_prepare")) {
        if (!scope(tx, "terminal:write")) {
            reject(tx, id, "insufficient_scope");
            return true;
        }
        const command = std.mem.trim(u8, p.s(event, "command"), " \r\n\t");
        if (command.len == 0) {
            reject(tx, id, "empty_command");
            return true;
        }
        t.confirmation = .{ .id = try std.fmt.allocPrint(tx.allocator(), "confirm:{s}:{s}", .{ tx.state.config.session_nonce, id }), .command = command, .cwd = t.cwd };
        t.confirmation_route = try route(tx.allocator(), t);
        operation(tx, id, "succeeded", null);
    } else if (eq(tag, "slash_run")) {
        const command = p.s(event, "command");
        const catalogs = try c.catalogs(tx.allocator(), t.saved.selection, t.dynamic_models, t.slash);
        if (!c.contains(catalogs.slash, command)) {
            reject(tx, id, "unknown_command");
            return true;
        }
        for (p.rows(p.get(t.slash, "commands"))) |row| if (eq(p.s(row, "id"), command) and p.yes(p.get(row, "requires_thread")) and t.metadata.provider_thread_id == null) {
            reject(tx, id, "provider_thread_required");
            return true;
        };
        if (t.slash_waiting != null) {
            reject(tx, id, "slash_command_waiting");
            return true;
        }
        try runSlash(tx, i, .{ .intent = id, .command = command, .args = p.s(event, "args") });
    } else if (std.mem.startsWith(u8, tag, "followup_")) {
        const f = if (t.saved.followup) |*f| f else {
            reject(tx, id, "followup_unavailable");
            return true;
        };
        if (!eq(f.id, p.s(event, "followup_id"))) {
            reject(tx, id, "stale_followup");
            return true;
        }
        if (eq(tag, "followup_retry")) {
            if (eq(f.delivery, "sending") or eq(f.delivery, "accepted") or eq(f.state, "not_delivered") or hasInFlightSend(&tx.state, i, t) or !eq(t.saved.route, try route(tx.allocator(), t))) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            t.followup_intent = id;
            t.followup_clear_draft = false;
            f.paused = false;
            t.followup_dispatch = true;
            t.followup_after_failure = t.turn != null and terminal(t.turn.?.status);
            try persist(tx, i);
            operation(tx, id, "pending", null);
        } else if (eq(tag, "followup_send_again")) {
            if (!eq(f.delivery, "unsent") or !eq(f.state, "not_delivered") or hasInFlightSend(&tx.state, i, t) or t.followup_check != null) {
                reject(tx, id, "followup_unavailable");
                return true;
            }
            const fid = try nextFollowupId(tx, f.id, f.steer_id);
            const next_turn_id = try std.fmt.allocPrint(tx.allocator(), "{s}:next", .{fid});
            t.followup_intent = id;
            t.followup_clear_draft = false;
            t.followup_check = null;
            t.saved.followup_settings = metadata(t);
            t.saved.route = try route(tx.allocator(), t);
            if (active(t)) {
                // Behaves as a fresh queued follow-up on the currently active turn.
                t.saved.followup = .{ .id = fid, .kind = "queue", .state = "pending", .delivery = "unsent", .turn_id = t.turn.?.turn_id, .steer_id = fid, .next_turn_id = next_turn_id, .text = f.text, .attachments = f.attachments, .voice = f.voice, .paused = false, .can_pull_back = true, .can_retry = true, .can_dismiss = true, .can_send_again = false };
                t.followup_dispatch = false;
            } else {
                // Behaves as a fresh normal send with a new follow-up id, steer id, and turn id.
                t.saved.followup = .{ .id = fid, .kind = "queue", .state = "pending", .delivery = "sending", .turn_id = f.turn_id, .steer_id = fid, .next_turn_id = next_turn_id, .text = f.text, .attachments = f.attachments, .voice = f.voice, .paused = false, .can_pull_back = false, .can_retry = false, .can_dismiss = false, .can_send_again = false };
                t.followup_dispatch = true;
            }
            try persist(tx, i);
            operation(tx, id, "pending", null);
        } else return false;
    } else return false;
    tx.changed = true;
    return true;
}
fn historyPage(tx: *h.Transaction, id: []const u8) E!void {
    const s = &tx.state.chat;
    // History does not use the thread index.
    const rpc_id = try rpc.request(tx, "chat.thread.list", .{ .workspace_id = s.history_workspace, .query = s.history.query, .recent_first = true, .limit = @min(@as(u32, 40), tx.state.rpc.limits.max_page_items), .cursor = s.history.next_cursor }, .{ .mutation = false, .intent_id = "@chat" });
    try add(Request, tx.allocator(), &s.requests, .{ .id = rpc_id, .thread = 0, .kind = .history, .intent = id, .epoch = s.history_epoch });
    s.history.loading = true;
    operation(tx, id, "pending", null);
}
/// Storage and retry timer completions are correlated by the host first.
pub fn complete(tx: *h.Transaction, pending: h.Pending, event: V) E!bool {
    if (pending.kind == .timer and try chat_find.timer(tx, pending)) return true;
    if (pending.kind == .timer and (eq(pending.purpose, "chat_retry") or eq(pending.purpose, "agents_refresh"))) return true;
    if (pending.kind != .store_get and pending.kind != .store_put) return false;
    for (tx.state.chat.threads, 0..) |*t, i| {
        if (t.storage_id == null or !eq(t.storage_id.?, pending.id)) continue;
        t.storage_id = null;
        tx.changed = true;
        const unsaved = pending.kind == .store_get and chat_index.lists(&tx.state, t.workspace_id, t.id);
        if (unsaved) try superviseFromIndex(tx, i);
        if (p.get(event, "error") != .null) {
            t.@"error" = .{ .domain = "storage", .code = "chat_storage_failed", .message = "Draft or follow-up could not be saved.", .retryable = true };
            t.dirty = true;
            for (t.storage_intents) |id| operation(tx, id, "failed", t.@"error");
            operation(tx, t.followup_intent, "failed", t.@"error");
            t.followup_dispatch = false;
            if (t.saved.followup) |*f| f.paused = true;
            return true;
        }
        if (pending.kind == .store_get) {
            const encoded = p.get(event, "value_base64");
            if (encoded == .string) {
                const bytes = try @import("auth.zig").decode64Limit(tx.allocator(), encoded.string, h.MAX_INPUT / 2);
                const saved = std.json.parseFromSliceLeaky(Saved, tx.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    t.@"error" = err("invalid_saved_chat");
                    return true;
                };
                if (saved.version != 1 or (saved.followup != null and (!validFollowup(saved.followup.?) or saved.followup_settings == null))) {
                    t.@"error" = err("invalid_saved_chat");
                    return true;
                }
                if (!t.edited) {
                    t.saved = saved;
                    // Picked in an app that only sent it with the next message.
                    if (saved.selection_base) |base| if (supervised(saved.selection.access) and !supervised(base.access)) {
                        t.saved.supervise = true;
                    };
                } else {
                    t.saved.followup = saved.followup;
                    t.saved.followup_inputs = saved.followup_inputs;
                    t.saved.followup_settings = saved.followup_settings;
                    t.saved.followup_reply = saved.followup_reply;
                    t.saved.route = saved.route;
                    if (saved.selection_base) |base| if (t.access_confirmed == null and (tx.state.sync.catalog_revision orelse 0) < saved.access_revision) {
                        t.saved.access_revision = saved.access_revision;
                        if (t.saved.selection_base) |*current| current.access = base.access;
                        if (!t.access_picked) t.saved.selection.access = base.access;
                    };
                    if (saved.supervise) try superviseFromIndex(tx, i);
                }
                if (unsaved) try superviseFromIndex(tx, i);
                if (t.saved.followup) |*f| {
                    f.paused = true;
                    if (eq(f.delivery, "sending")) f.delivery = "uncertain";
                    f.checking = false;
                    f.can_pull_back = eq(f.delivery, "unsent");
                    f.can_dismiss = !eq(f.delivery, "sending") and !eq(f.delivery, "accepted");
                    f.can_send_again = eq(f.delivery, "unsent") and eq(f.state, "not_delivered");
                    f.can_retry = eq(f.delivery, "uncertain") or (eq(f.delivery, "unsent") and !eq(f.state, "not_delivered"));
                }
            }
            // Drafts saved before `default` became `opus` compare equal to the host's settings.
            t.saved.selection.model = c.canonicalModel(t.saved.selection.provider, t.saved.selection.model);
            if (t.saved.selection_base) |*base| base.model = c.canonicalModel(base.provider, base.model);
            t.metadata.access_mode = try listedAccess(tx, i, t.metadata.access_mode);
            try reconcileSelection(tx, i, t.metadata);
            // A stored Default the chat already runs is no new pick: it must not undo what a companion saved since.
            if (hostSelection(t.metadata).effort == null and eq(t.saved.selection.effort orelse "", "")) t.saved.selection.effort = null;
            t.loaded = true;
            if (t.dirty) try persist(tx, i);
        } else {
            const written = t.storage_snapshot.?;
            t.storage_snapshot = null;
            if (!t.dirty) {
                for (t.storage_intents) |id| operation(tx, id, "succeeded", null);
                t.storage_intents = &.{};
            }
            if (written.followup) |f| {
                if (t.saved.followup != null and eq(t.saved.followup.?.id, f.id)) {
                    if (t.followup_intent.len > 0 and eq(f.delivery, "unsent")) {
                        if (t.followup_clear_draft and t.saved.revision == written.revision and eq(t.saved.text, f.text)) {
                            t.saved.text = "";
                            t.saved.inputs = &.{};
                            t.saved.reply = null;
                            t.saved.revision += 1;
                            t.dirty = true;
                        }
                        t.followup_clear_draft = false;
                        operation(tx, t.followup_intent, "succeeded", null);
                    }
                    // Only a durable sending receipt authorizes the mutation.
                    if (eq(f.delivery, "sending") and t.followup_dispatch and online(tx)) {
                        t.followup_dispatch = false;
                        if (eq(f.kind, "steer") and eq(f.state, "pending")) {
                            var params = try value(tx.allocator(), .{ .turn_id = f.turn_id, .steer_id = f.steer_id, .prompt = f.text, .image_paths = [_][]const u8{}, .access_mode = t.saved.selection.access });
                            if (t.saved.followup_reply) |reply| try params.object.put(tx.allocator(), "reply_to", try replyParams(tx.allocator(), t, reply));
                            try call(tx, i, .steer, "chat.turn.steer", params, true, t.followup_intent);
                        } else try beginSend(tx, i, t.followup_intent, true, t.saved.followup.?.voice);
                    }
                }
            }
            if (t.dirty) try persist(tx, i);
        }
        return true;
    }
    return false;
}
/// Newest turn activity this device knows for a loaded thread: its observations and its turn's start.
pub fn activityMs(t: *const Thread) ?i64 {
    var at = t.activity_ms;
    if (t.turn) |turn| if (turn.started_at_ms) |started| {
        at = @max(at orelse started, started);
    };
    return at;
}
fn summary(a: A, t: *const Thread, wall: i64) E!p.ThreadSummary {
    const host = if (store.threadActivitySeconds(t.metadata.last_activity_at)) |n| std.math.mul(i64, n, 1000) catch null else null;
    const seen = activityMs(t);
    const timestamp = if (host) |ms| @max(ms, seen orelse ms) else seen;
    const age = @as(i128, wall) - @as(i128, timestamp orelse 0);
    return .{ .workspace_id = try a.dupe(u8, t.workspace_id), .thread_id = t.id, .title = t.metadata.title, .provider = t.saved.selection.provider orelse t.metadata.provider, .model = t.saved.selection.model orelse t.metadata.model_ref, .cwd = t.cwd, .open = true, .archived = t.metadata.archived, .pinned = t.metadata.pinned orelse false, .pinned_at_ms = t.metadata.pinned_at_ms, .reviewed_at_ms = t.metadata.reviewed_at_ms, .reviewed_by = t.metadata.reviewed_by, .human_initiated = p.isHumanInitiated(t.workspace_id, t.id, t.metadata.human_initiated), .last_activity_at_ms = timestamp, .status = if (t.turn) |turn| turn.status else "idle", .history_bucket = if (age < 86400000) "Today" else if (age < 604800000) "This week" else "Older" };
}
fn messageRow(a: A, message: store.Message, fallback: []const u8, delivery: []const u8) E!m.Row {
    var items: []const m.Attachment = &.{};
    // `index` follows the daemon's order for `chat.attachment.read`: image_path first, then the extra images.
    for (message.images, 0..) |image, index| try add(m.Attachment, a, &items, .{ .local_id = image.path, .name = baseName(image.path), .mime = image.mime, .byte_size = try decimal(a, image.byte_size), .reference = image.path, .status = "committed", .index = @intCast(index) });
    if (message.image) |image| if (items.len == 0) {
        try add(m.Attachment, a, &items, .{ .local_id = image.path, .name = baseName(image.path), .mime = image.mime, .byte_size = try decimal(a, image.byte_size), .reference = image.path, .status = "committed", .index = 0 });
    };
    // Non-image files persisted in `message_files` render as file chips without image read indices.
    for (message.files) |file| try add(m.Attachment, a, &items, .{ .local_id = file.path, .name = if (file.name.len > 0) file.name else baseName(file.path), .mime = file.mime, .byte_size = try decimal(a, file.byte_size), .reference = file.path, .status = "committed", .index = null });
    var uses: []const m.SkillUse = &.{};
    for (message.skill_uses) |use| try add(m.SkillUse, a, &uses, .{ .name = use.name, .path = use.path, .companion_id = use.companion_id, .open = use.open });
    var row: m.Row = .{ .skill_uses = uses, .message_id = if (message.message_id.len > 0) message.message_id else null, .id = if (message.message_id.len > 0) message.message_id else fallback, .role = message.role, .author = message.author, .body = message.body, .delivery = delivery, .created_at_ms = message.created_at_ms, .updated_at_ms = message.updated_at_ms, .attachments = items, .kind = if (message.tool_call_id != null) "tool" else "message", .tool = if (message.tool_call_id) |id| try toolView(a, id, message) else null, .sender = if (message.sender) |s| senderFrom(s.kind, s.companion_id, s.name, s.schedule_id) else null, .crew_exchange = if (message.crew_exchange) |x| crewExchangeFrom(x.id, x.name, x.thread_id) else null };
    try delegation_event.normalize(a, &row, message.system_event, delegation_event.parse(message.message_id));
    return row;
}
/// R6 `sender` (`{kind, companion_id, name}`) on a stored message, steer event or the tail's
/// `user_sender`; null when absent (a human row).
// ---- R8 reactions ----

/// Allowed set plus any single emoji: 1..32 bytes of valid UTF-8, no ASCII letters/digits/
/// whitespace/control, and the first code point an emoji-range symbol.
const REACTION_SET = [_][]const u8{ "\u{1F44D}", "\u{2764}\u{FE0F}", "\u{1F602}", "\u{1F389}", "\u{1F440}", "\u{2705}", "\u{1F64F}", "\u{1F525}" };
pub fn isReactionEmoji(emoji: []const u8) bool {
    for (REACTION_SET) |allowed| if (eq(emoji, allowed)) return true;
    if (emoji.len == 0 or emoji.len > 32 or !std.unicode.utf8ValidateSlice(emoji)) return false;
    for (emoji) |b| if (b < 0x80 and !(b == '#' or b == '*')) return false;
    var it = std.unicode.Utf8View.initUnchecked(emoji).iterator();
    const first = it.nextCodepoint() orelse return false;
    if (!(first >= 0x1F000 or (first >= 0x2190 and first <= 0x2BFF) or first == 0x00A9 or first == 0x00AE or (first >= 0x2000 and first <= 0x206F and first != 0x2028 and first != 0x2029))) return false;
    // A single emoji: at most one base symbol, joined only by ZWJ, variation selectors,
    // skin tones, keycaps and tag characters.
    var bases: usize = 1;
    var joined = false;
    while (it.nextCodepoint()) |cp| {
        if (cp == 0x200D) {
            joined = true;
        } else if (cp == 0xFE0F or cp == 0xFE0E or cp == 0x20E3 or (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F)) {
            continue;
        } else if (cp >= 0x1F1E6 and cp <= 0x1F1FF and first >= 0x1F1E6 and first <= 0x1F1FF and bases == 1) {
            bases += 1; // a flag is two regional indicators
            continue;
        } else if (joined) {
            joined = false;
        } else {
            bases += 1;
            if (bases > 1) return false;
        }
    }
    return true;
}

fn reactionsOf(a: A, v: V) E![]const m.Reaction {
    var out: []const m.Reaction = &.{};
    for (p.rows(v)) |row| {
        const emoji = p.s(row, "emoji");
        if (emoji.len == 0 or out.len >= 64) continue;
        var reactors: []const m.Reactor = &.{};
        for (p.rows(p.get(row, "reactors"))) |who| {
            const kind = p.s(who, "kind");
            if (kind.len == 0) continue;
            const cid = p.s(who, "companion_id");
            const name = p.s(who, "name");
            try add(m.Reactor, a, &reactors, .{ .kind = kind, .companion_id = if (cid.len > 0) cid else null, .name = if (name.len > 0) name else null });
        }
        const count = p.uint(p.get(row, "count")) orelse reactors.len;
        if (count == 0) continue;
        try add(m.Reaction, a, &out, .{ .emoji = emoji, .count = std.math.cast(u32, count) orelse std.math.maxInt(u32), .mine = p.yes(p.get(row, "mine")), .reactors = reactors });
    }
    return out;
}

fn sameReactor(x: m.Reactor, y: m.Reactor) bool {
    if (!eq(x.kind, y.kind)) return false;
    return eq(x.companion_id orelse "", y.companion_id orelse "");
}

/// One reactor adding (`on`) or removing an emoji; idempotent either way.
fn toggled(a: A, current: []const m.Reaction, emoji: []const u8, who: m.Reactor, on: bool) E![]const m.Reaction {
    var out: []const m.Reaction = &.{};
    var found = false;
    for (current) |r| {
        if (!eq(r.emoji, emoji)) {
            try add(m.Reaction, a, &out, r);
            continue;
        }
        found = true;
        var reactors: []const m.Reactor = &.{};
        var had = if (eq(who.kind, "user")) r.mine else false;
        for (r.reactors) |x| {
            if (sameReactor(x, who)) {
                had = true;
                continue;
            }
            try add(m.Reactor, a, &reactors, x);
        }
        if (on) try add(m.Reactor, a, &reactors, who);
        var next = r;
        next.reactors = reactors;
        if (on and !had) next.count += 1;
        if (!on and had) next.count -|= 1;
        if (eq(who.kind, "user")) next.mine = on;
        if (next.count > 0) try add(m.Reaction, a, &out, next);
    }
    if (!found and on) try add(m.Reaction, a, &out, .{ .emoji = emoji, .count = 1, .mine = eq(who.kind, "user"), .reactors = try a.dupe(m.Reactor, &.{who}) });
    return out;
}

/// A tail `reaction` event: the message's full `reactions` when sent, else one change
/// (`emoji`, `on`, `reactor`).
fn applyReactionEvent(a: A, t: *Thread, v: V) E!void {
    const message_id = p.s(v, "message_id");
    if (message_id.len == 0) return;
    if (p.get(v, "reactions") == .array) return setOverride(a, t, message_id, try reactionsOf(a, p.get(v, "reactions")));
    const emoji = p.s(v, "emoji");
    if (emoji.len == 0) return;
    const reactor = p.get(v, "reactor");
    const kind = if (p.s(reactor, "kind").len > 0) p.s(reactor, "kind") else "user";
    const cid = p.s(reactor, "companion_id");
    const name = p.s(reactor, "name");
    const who: m.Reactor = .{ .kind = kind, .companion_id = if (cid.len > 0) cid else null, .name = if (name.len > 0) name else null };
    const on = p.get(v, "on") != .bool or p.get(v, "on").bool;
    const current = overrideOf(t, message_id) orelse rowReactions(t, message_id);
    try setOverride(a, t, message_id, try toggled(a, current, emoji, who, on));
}

fn overrideOf(t: *const Thread, message_id: []const u8) ?[]const m.Reaction {
    for (t.reaction_overrides) |o| if (eq(o.message_id, message_id)) return o.reactions;
    return null;
}

fn rowReactions(t: *const Thread, message_id: []const u8) []const m.Reaction {
    for (t.overlay) |r| if (eq(r.message_id orelse r.id, message_id)) return r.reactions;
    for (t.rows) |r| if (eq(r.message_id orelse r.id, message_id)) return r.reactions;
    return &.{};
}

fn setOverride(a: A, t: *Thread, message_id: []const u8, reactions: []const m.Reaction) E!void {
    var out: []const ReactionOverride = &.{};
    for (t.reaction_overrides) |o| if (!eq(o.message_id, message_id)) try add(ReactionOverride, a, &out, o);
    try add(ReactionOverride, a, &out, .{ .message_id = message_id, .reactions = reactions });
    t.reaction_overrides = out;
}

fn dropOverride(a: A, t: *Thread, message_id: []const u8) void {
    var out: []const ReactionOverride = &.{};
    for (t.reaction_overrides) |o| if (!eq(o.message_id, message_id)) add(ReactionOverride, a, &out, o) catch return;
    t.reaction_overrides = out;
}

/// Removes and returns the pending react for `intent_id`.
fn settleReaction(a: A, t: *Thread, intent_id: []const u8) E!?ReactionPending {
    var found: ?ReactionPending = null;
    var rest: []const ReactionPending = &.{};
    for (t.reaction_pending) |pending| {
        if (found == null and eq(pending.intent, intent_id)) found = pending else try add(ReactionPending, a, &rest, pending);
    }
    t.reaction_pending = rest;
    return found;
}

const SentBy = struct { message_id: []const u8, sender: m.Sender };
// ---- replies (`chat.reply_to.v1`) ----

/// Host capability for `reply_to` on `chat.turn.start`/`chat.turn.steer`; clients hide Reply without it.
pub const REPLY_CAPABILITY = "chat.reply_to.v1";
/// The daemon's bounds for `reply_to` (it applies them again): a longer quote is cut at a UTF-8
/// boundary and ends with "…" within `MAX_REPLY_QUOTE_BYTES`; the author is cut without one.
pub const MAX_REPLY_QUOTE_BYTES: usize = 2000;
pub const MAX_REPLY_AUTHOR_BYTES: usize = 128;
pub const MAX_REPLY_ID_BYTES: usize = 256;
const RepliedBy = struct { message_id: []const u8, reply_to: m.ReplyTo };
fn replySupported(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (eq(name, REPLY_CAPABILITY)) return true;
    return false;
}
fn canAsk(state: *const h.State, t: *const Thread) bool {
    // It can't carry a level, so it waits for a switch to Supervised to be saved.
    if (!active(t) or t.turn.?.stop_pending or t.saved.inputs.len != 0 or t.saved.reply != null or t.saved.supervise) return false;
    if (!eq(t.metadata.harness, "local_cli")) return false;
    const enabled = p.get(p.get(p.get(state.sync.snapshot, "config"), "chat"), "mid_task_replies");
    if (enabled == .bool and !enabled.bool) return false;
    for (state.rpc.runtime_capabilities) |name| if (eq(name, @import("headless").protocol.CHAT_MID_TASK_REPLY_CAPABILITY)) return true;
    return false;
}
/// The longest prefix of `text` within `max` bytes that ends on a UTF-8 boundary.
fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}
/// A pending reply from `composer_reply`, trimmed and bounded. InvalidArgument for an empty
/// quote, an over-long message ID or text that is not UTF-8.
pub fn boundedReply(a: A, message_id: []const u8, quote_raw: []const u8, author_raw: []const u8) E!m.Reply {
    const ellipsis = "\u{2026}";
    const quote = std.mem.trim(u8, quote_raw, " \t\r\n");
    const author = std.mem.trim(u8, author_raw, " \t\r\n");
    if (message_id.len > MAX_REPLY_ID_BYTES or quote.len == 0 or !std.unicode.utf8ValidateSlice(quote) or !std.unicode.utf8ValidateSlice(author)) return error.InvalidArgument;
    const bounded_quote = if (quote.len <= MAX_REPLY_QUOTE_BYTES) quote else try std.fmt.allocPrint(a, "{s}" ++ ellipsis, .{std.mem.trimEnd(u8, utf8Prefix(quote, MAX_REPLY_QUOTE_BYTES - ellipsis.len), " \t\r\n")});
    return .{ .message_id = message_id, .quote = bounded_quote, .author = utf8Prefix(author, MAX_REPLY_AUTHOR_BYTES) };
}
/// `reply_to` params: the quoted message lives in this thread; the host fills its own `host_id`.
fn replyParams(a: A, t: *const Thread, reply: m.Reply) E!V {
    return value(a, .{ .workspace_id = t.workspace_id, .thread_id = t.id, .message_id = reply.message_id, .quote = reply.quote, .author = reply.author });
}
fn replyRow(t: *const Thread, reply: m.Reply) m.ReplyTo {
    return .{ .workspace_id = t.workspace_id, .thread_id = t.id, .message_id = reply.message_id, .quote = reply.quote, .author = reply.author };
}
/// `reply_to` on a stored message, the tail's `user_reply_to` or a steer event; null when absent
/// or without a message ID and quote.
fn replyToOf(v: V) ?m.ReplyTo {
    if (v != .object) return null;
    const message_id = p.s(v, "message_id");
    const quote = p.s(v, "quote");
    if (message_id.len == 0 or quote.len == 0) return null;
    return .{ .host_id = if (p.get(v, "host_id") == .string) p.s(v, "host_id") else null, .workspace_id = p.s(v, "workspace_id"), .thread_id = p.s(v, "thread_id"), .message_id = message_id, .quote = quote, .author = p.s(v, "author") };
}
/// The live turn's first row: the user's prompt, or the event that stands for Verde's own.
fn startsTurn(row: m.Row) bool {
    return row.message_id == null and (eq(row.role, "user") or row.system_event != null);
}
/// The live row of a turn Verde started because the user left a decision to a companion. Older
/// hosts send its instruction as `user_prompt`; it never becomes a row. Null for any other turn.
fn delegationRow(a: A, turn_id: []const u8, result: V) E!?m.Row {
    const sent = delegation_event.fromTail(p.get(result, "system_event"));
    // An older host sends the prompt with the first page only; the row then stays.
    if (sent == null and p.get(result, "user_prompt") != .string) return null;
    const user_id = p.s(result, "user_message_id");
    var row: m.Row = .{ .id = if (user_id.len > 0) user_id else try std.fmt.allocPrint(a, "turn:{s}:user", .{turn_id}), .role = "user", .body = p.s(result, "user_prompt") };
    try delegation_event.normalize(a, &row, sent, delegation_event.parse(user_id) orelse delegation_event.parseTurn(turn_id));
    return if (row.system_event != null) row else null;
}
/// Live rows that fold with their exchange, as the host marks stored ones: the prompt, the answer and
/// plain tools. Steered updates, background tasks, questions and notices stay visible.
fn foldsLive(row: m.Row) bool {
    if (eq(row.role, "user")) return row.message_id == null;
    return eq(row.role, "assistant") or store.foldsAsTool(row.author, row.body, row.tool != null);
}
/// `crew_exchange` on a stored message or the tail; null when absent or without an ID to group by.
fn crewExchangeOf(v: V) ?m.CrewExchange {
    if (v != .object) return null;
    return crewExchangeFrom(p.s(v, "id"), p.s(v, "name"), p.s(v, "thread_id"));
}
fn crewExchangeFrom(id: []const u8, name: []const u8, thread_id: []const u8) ?m.CrewExchange {
    if (id.len == 0) return null;
    return .{ .id = id, .name = name, .thread_id = thread_id };
}
fn senderOf(v: V) ?m.Sender {
    if (v != .object) return null;
    return senderFrom(p.s(v, "kind"), p.s(v, "companion_id"), p.s(v, "name"), p.s(v, "schedule_id"));
}
/// As the daemon's `store.MessageSender`: `kind` defaults to `companion`; a sender naming
/// no companion (no id and no name) is treated as absent. A `routine` sender (the daemon's
/// proof that a scheduled routine delivered the row) keeps an empty name: its schedule was deleted.
fn senderFrom(kind: []const u8, companion_id: []const u8, name: []const u8, schedule_id: []const u8) ?m.Sender {
    if (eq(kind, "routine")) return .{ .kind = "routine", .schedule_id = schedule_id, .name = name };
    if (companion_id.len == 0 and name.len == 0) return null;
    return .{ .kind = if (kind.len > 0) kind else "companion", .companion_id = companion_id, .name = name };
}
/// The task prompt of a routine run's stored prompt: the text after the scheduler's
/// `<verde_schedule …>…</verde_schedule>` envelope (daemon `schedules.runPromptAlloc`). Only
/// applied to rows whose sender proves a routine, so a user's message quoting the markup stays
/// verbatim. A body without the envelope is returned as is.
pub fn routinePrompt(body: []const u8) []const u8 {
    const close = "</verde_schedule>";
    if (!std.mem.startsWith(u8, body, "<verde_schedule ")) return body;
    const end = std.mem.indexOf(u8, body, close) orelse return body;
    return std.mem.trimStart(u8, body[end + close.len ..], " \t\r\n");
}
/// The file name of a host path (POSIX or Windows separators); the full path stays in `reference`.
fn baseName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const cut = std.mem.lastIndexOfAny(u8, trimmed, "/\\") orelse return if (trimmed.len > 0) trimmed else path;
    return if (cut + 1 < trimmed.len) trimmed[cut + 1 ..] else path;
}
fn toolView(a: A, id: []const u8, message: store.Message) E!m.Tool {
    const kind = message.tool_call_kind orelse "unknown";
    const fields = try tool_body.parse(a, kind, message.author, message.body);
    const status = message.tool_call_status orelse "unknown";
    const denied = apply.toolDenied(status, fields.@"error");
    // The row says so in its title, whatever name the provider gave the call.
    const title = if (!denied) fields.title else if (std.mem.endsWith(u8, message.author, " denied")) message.author else try std.fmt.allocPrint(a, "{s} denied", .{fields.title orelse "Tool"});
    return .{ .id = id, .kind = kind, .status = if (denied) "denied" else status, .title = title, .summary = fields.summary, .input = fields.input, .output = fields.output, .@"error" = fields.@"error" };
}
fn receivePage(tx: *h.Transaction, request: Request, result: V) E!void {
    const t = &tx.state.chat.threads[request.thread];
    const source = if (request.kind == .legacy) p.get(result, "thread") else result;
    if (p.get(source, "messages") != .array) {
        if (!request.background_rebase) t.@"error" = err("invalid_transcript");
        return;
    }
    const raw_messages = p.rows(p.get(source, "messages"));
    var next_list: std.ArrayList(m.Row) = .empty;
    var next_sorts: std.ArrayList(?usize) = .empty;
    try next_list.ensureTotalCapacity(tx.allocator(), raw_messages.len + t.rows.len);
    try next_sorts.ensureTotalCapacity(tx.allocator(), raw_messages.len + t.rows.len);
    for (raw_messages, 0..) |item, index| {
        const message = std.json.parseFromValueLeaky(store.Message, tx.allocator(), item, .{ .ignore_unknown_fields = true }) catch |e| return h.mapError(e);
        const has_sort = p.get(item, "sort_index") != .null;
        const sort_index: ?usize = if (has_sort) std.math.cast(usize, p.num(p.get(item, "sort_index")) orelse -1) else null;
        const id = try chat_find.legacyId(tx.allocator(), t.id, if (has_sort) message.sort_index else index);
        var converted = try messageRow(tx.allocator(), message, id, "committed");
        converted.reactions = try reactionsOf(tx.allocator(), p.get(item, "reactions"));
        converted.reply_to = replyToOf(p.get(item, "reply_to"));
        var duplicate = false;
        for (next_list.items) |r| if (eq(r.id, converted.id)) {
            duplicate = true;
            break;
        };
        if (!duplicate) {
            next_list.appendAssumeCapacity(converted);
            next_sorts.appendAssumeCapacity(sort_index);
        }
    }
    const raw_first_sort = firstSortIndex(next_sorts.items);
    const edge_anchor = rebaseAnchorSortIndex(next_sorts.items, request.kind == .newer);
    // Fresh server rows replace matching IDs without reversing older history.
    var unmatched_list: std.ArrayList(m.Row) = .empty;
    var unmatched_sorts: std.ArrayList(?usize) = .empty;
    try unmatched_list.ensureTotalCapacity(tx.allocator(), t.rows.len + next_list.items.len);
    try unmatched_sorts.ensureTotalCapacity(tx.allocator(), t.rows.len + next_list.items.len);
    for (t.rows, 0..) |old, old_idx| {
        var duplicate = false;
        for (next_list.items) |r| if (eq(r.id, old.id)) {
            duplicate = true;
            break;
        };
        if (!duplicate) {
            unmatched_list.appendAssumeCapacity(old);
            unmatched_sorts.appendAssumeCapacity(if (old_idx < t.row_sort_indices.len) t.row_sort_indices[old_idx] else null);
        }
    }
    const replacing = request.kind == .window or request.kind == .latest;
    var next: []const m.Row = undefined;
    var merged_sorts: []const ?usize = undefined;
    if (replacing) {
        next = next_list.items;
        merged_sorts = next_sorts.items;
    } else if (request.kind != .newer and request.cursor != null) {
        next_list.appendSliceAssumeCapacity(unmatched_list.items);
        next_sorts.appendSliceAssumeCapacity(unmatched_sorts.items);
        next = next_list.items;
        merged_sorts = next_sorts.items;
    } else {
        unmatched_list.appendSliceAssumeCapacity(next_list.items);
        unmatched_sorts.appendSliceAssumeCapacity(next_sorts.items);
        next = unmatched_list.items;
        merged_sorts = unmatched_sorts.items;
    }
    const cursor = if (request.kind == .window) p.get(result, "older_cursor") else p.get(result, "next_cursor");
    const newer = if (request.kind == .window) p.get(result, "newer_cursor") else if (request.kind == .newer) cursor else .null;
    if (newer != .null and (newer != .string or newer.string.len == 0 or (request.cursor != null and eq(newer.string, request.cursor.?)))) {
        if (!request.background_rebase) t.@"error" = err("invalid_cursor");
        return;
    }
    if (cursor != .null) {
        if (cursor != .string or cursor.string.len == 0) {
            if (!request.background_rebase) t.@"error" = err("invalid_cursor");
            return;
        }
        if (request.cursor != null and !replacing) for (t.seen_cursors) |seen| if (eq(seen, cursor.string)) {
            t.find.reveal = false;
            t.@"error" = err("repeated_cursor");
            return;
        };
        if (request.cursor == null or replacing) t.seen_cursors = &.{};
        try add([]const u8, tx.allocator(), &t.seen_cursors, cursor.string);
    } else if (replacing) {
        t.seen_cursors = &.{};
    }
    const prev_oldest_sort_index = t.oldest_sort_index;
    const MAX_DETACHED_ROWS: usize = 400;
    const will_detach = if (replacing or request.kind == .newer) newer == .string else t.detached_from_tail;
    if (request.kind == .window and !t.detached_from_tail and will_detach and t.rows.len > 0) {
        t.saved_live_rows = t.rows;
        t.saved_live_sort_indices = t.row_sort_indices;
        t.saved_live_cursor = t.cursor;
        t.saved_live_oldest_sort = prev_oldest_sort_index;
    }
    if (!will_detach) {
        t.saved_live_rows = null;
        t.saved_live_sort_indices = null;
        t.saved_live_cursor = null;
        t.saved_live_oldest_sort = null;
    }
    if (raw_first_sort) |position| {
        t.oldest_sort_index = if (replacing) position else @min(t.oldest_sort_index orelse position, position);
    } else if (replacing) {
        t.oldest_sort_index = null;
    }
    t.rows = next;
    t.row_sort_indices = merged_sorts;
    t.retry_count = 0;
    // The page is the host's current reaction state; keep only overrides a pending react still owns.
    var kept: []const ReactionOverride = &.{};
    for (t.reaction_overrides) |o| for (t.reaction_pending) |pending| if (eq(pending.message_id, o.message_id)) {
        try add(ReactionOverride, tx.allocator(), &kept, o);
        break;
    };
    t.reaction_overrides = kept;
    if (request.kind != .newer) t.cursor = if (cursor == .string) cursor.string else null;
    if (replacing or request.kind == .newer) {
        t.newer_cursor = if (newer == .string) newer.string else null;
        t.detached_from_tail = t.newer_cursor != null;
    }
    // Keep server-supplied cursors strictly opaque: when detached paging grows past
    // MAX_DETACHED_ROWS, request a bounded centered window around the newly loaded edge
    // so the host issues fresh opaque older/newer cursors without skipping rows.
    const rebase_anchor: ?usize = if (will_detach and request.kind != .window and next.len > MAX_DETACHED_ROWS and !t.return_to_latest and canRead(tx))
        edge_anchor
    else
        null;
    if (request.cursor == null) t.page_refresh = false;
    if (request.reconcile) {
        try chat_find.refresh(tx, t);
        // Terminal publication is durable-first. Only clear live overlay/events once the turn
        // is no longer active; clearing during an active turn drops streamed cards while
        // `after_seq` stays ahead.
        if (!active(t)) {
            t.overlay = &.{};
            t.events = &.{};
        }
        t.reconcile = false;
    }
    if (t.retry_at != std.math.maxInt(i64) and !(isHistoryBrowseRequest(request) and isTurnReliabilityError(t.@"error"))) t.@"error" = null;
    if (t.saved.followup) |f| if (eq(f.delivery, "uncertain") and eq(f.kind, "steer")) {
        for (t.rows) |row| if (isSteerRowFor(row, f.steer_id)) {
            try confirmSteerAccepted(tx, request.thread, t.followup_intent);
            break;
        };
    };
    if (rebase_anchor) |anchor| {
        try windowPage(tx, request.thread, .window, anchor, null, "");
        if (tx.state.chat.requests.len > 0) {
            const last_req = @constCast(&tx.state.chat.requests[tx.state.chat.requests.len - 1]);
            if (last_req.thread == request.thread and last_req.kind == .window) last_req.background_rebase = true;
        }
    }
}
fn approvalIs(t: *const Thread, turn_id: []const u8, call_id: []const u8) bool {
    const approval = t.approval orelse return false;
    return eq(approval.turn_id, turn_id) and eq(approval.call_id, call_id);
}
/// Notes which request the call just made is about: another may be open when its reply comes.
fn aboutApproval(tx: *h.Transaction, turn_id: []const u8, call_id: []const u8) void {
    const request = @constCast(&tx.state.chat.requests[tx.state.chat.requests.len - 1]);
    request.turn_id = turn_id;
    request.call_id = call_id;
}
/// Null from an older host, and in a form this version doesn't know: title and body say it then.
fn approvalRequest(a: A, value_: V) E!?m.ApprovalRequest {
    if (p.get(value_, "text") != .string or p.s(value_, "speaker").len == 0) return null;
    const kind = p.s(value_, "kind");
    for ([_][]const u8{ "command", "file_change", "tool", "permissions", "question" }) |known| {
        if (eq(kind, known)) break;
    } else return null;
    var rest: ?m.ApprovalRest = null;
    const rest_val = p.get(value_, "rest");
    if (rest_val == .object) {
        const label = p.s(rest_val, "label");
        const text = p.s(rest_val, "text");
        const offer = p.s(rest_val, "offer");
        if (label.len > 0 and text.len > 0 and offer.len > 0) {
            rest = .{ .label = label, .text = text, .offer = offer };
        }
    }
    return .{
        .kind = kind,
        .text = p.s(value_, "text"),
        .exact = p.yes(p.get(value_, "exact")),
        .whole = p.yes(p.get(value_, "whole")),
        .speaker = p.s(value_, "speaker"),
        .says = if (p.s(value_, "says").len > 0) p.s(value_, "says") else null,
        .notes = try sentences(a, p.get(value_, "notes")),
        .warnings = try sentences(a, p.get(value_, "warnings")),
        .rest = rest,
    };
}
fn sentences(a: A, value_: V) E![]const []const u8 {
    var out: []const []const u8 = &.{};
    for (p.rows(value_)) |item| if (item == .string) try add([]const u8, a, &out, item.string);
    return out;
}
fn approvalFromTurn(tx: *h.Transaction, t: *Thread, value_: V, from_tail: bool) E!void {
    const approval = p.get(value_, "pending_approval");
    if (!active(t) or p.s(approval, "call_id").len == 0 or p.get(approval, "title") != .string or p.get(approval, "body") != .string) {
        t.approval = null;
        return;
    }
    const old = t.approval;
    t.approval = .{ .turn_id = t.turn.?.turn_id, .call_id = p.s(approval, "call_id"), .title = p.s(approval, "title"), .body = p.s(approval, "body"), .request = try approvalRequest(tx.allocator(), p.get(approval, "request")) };
    if (old) |previous| if (eq(previous.turn_id, t.approval.?.turn_id) and eq(previous.call_id, t.approval.?.call_id)) {
        t.approval.?.real = previous.real;
        t.approval.?.resolution = previous.resolution;
        t.approval.?.@"error" = previous.@"error";
        if (!from_tail) {
            if (t.approval.?.request) |*req| {
                if (req.rest == null) {
                    if (previous.request) |prev_req| req.rest = prev_req.rest;
                }
            }
        }
    };
}
fn receiveTail(tx: *h.Transaction, i: usize, result: V) E!void {
    const t = &tx.state.chat.threads[i];
    const status = p.s(result, "status");
    if ((!activeStatus(status) and !terminal(status)) or p.get(result, "events") != .array or t.turn == null) {
        t.@"error" = err("invalid_tail");
        t.retry_at = std.math.maxInt(i64);
        return;
    }
    const applied_from = t.after_seq;
    if (p.uint(p.get(result, "events_compacted_before_seq"))) |before| if (before > t.after_seq) {
        t.events = &.{};
        t.overlay = &.{};
        t.after_seq = before;
        t.reconcile = true;
        if (!t.loading) try page(tx, i, false, "");
        return;
    };
    const prev_status = t.turn.?.status;
    const incoming_events = p.rows(p.get(result, "events"));
    var events_list: std.ArrayList(apply.ChatEvent) = .empty;
    try events_list.ensureTotalCapacity(tx.allocator(), t.events.len + incoming_events.len + 1);
    events_list.appendSliceAssumeCapacity(t.events);
    var events_mutated = false;
    var pending_delta: std.ArrayList(u8) = .empty;
    var has_pending_delta = false;
    for (incoming_events) |event| {
        const seq = p.uint(p.get(event, "seq")) orelse {
            t.@"error" = err("invalid_tail_sequence");
            return;
        };
        if (seq <= t.after_seq) continue;
        if (seq != t.after_seq + 1) {
            t.@"error" = err("tail_sequence_gap");
            t.retry_at = std.math.maxInt(i64);
            return;
        }
        const kind = p.s(event, "kind");
        // Lifecycle marker only: the approval card comes from the turn itself
        // (approvalFromTurn), so never show it as a raw transcript row.
        if (eq(kind, "approval_requested")) {
            t.after_seq = seq;
            continue;
        }
        // R8: a reaction changes a message's chips, never adds a row.
        if (eq(kind, "reaction")) {
            if (h.parse(tx.allocator(), p.s(event, "payload_json"))) |reaction| {
                try applyReactionEvent(tx.allocator(), t, reaction);
            } else |e| if (e == error.OutOfMemory) return e;
            t.after_seq = seq;
            continue;
        }
        const payload = p.s(event, "payload_json");
        const decoded = h.parse(tx.allocator(), payload) catch |e| {
            if (e == error.OutOfMemory) return e;
            t.@"error" = err("invalid_tail_event");
            return;
        };
        if (eq(kind, "steer")) if (t.saved.followup) |*f| if (eq(f.steer_id, p.s(decoded, "steer_id"))) {
            f.state = "sent_inline";
            f.delivery = "accepted";
            f.can_pull_back = false;
            f.can_retry = false;
            operation(tx, t.followup_intent, "succeeded", null);
            try persist(tx, i);
        };
        // Metadata-only events and contentless transient think ticks produce no rows in
        // `transcript_apply.apply`; dropping them after validation avoids cloning and re-parsing
        // hundreds of no-op JSON entries on every live streaming poll.
        if (isNoopTailEvent(kind) or (eq(kind, "tool_call") and isTransientThinkEvent(decoded))) {
            t.after_seq = seq;
            continue;
        }
        // Coalesce consecutive `assistant_delta` chunks into one event so long streaming turns
        // stay O(bursts) instead of O(tokens) across `state_clone` and `transcript_apply`.
        // Cap coalesced chunks well below `h.MAX_HTTP_INPUT` so large replies never drop prior text.
        if (eq(kind, "assistant_delta")) {
            if (p.get(decoded, "text") == .string) {
                const chunk = decoded.object.get("text").?.string;
                const max_coalesced_bytes: usize = 3 * 1024 * 1024;
                if (chunk.len > 0) {
                    if (!has_pending_delta and events_list.items.len > 0 and eq(events_list.items[events_list.items.len - 1].kind, "assistant_delta")) {
                        const prev = events_list.items[events_list.items.len - 1];
                        if (prev.payload_json.len <= h.MAX_HTTP_INPUT and prev.payload_json.len +| chunk.len <= max_coalesced_bytes) {
                            if (h.parseLimit(tx.allocator(), prev.payload_json, h.MAX_HTTP_INPUT)) |prev_decoded| {
                                if (p.get(prev_decoded, "text") == .string) {
                                    _ = events_list.pop();
                                    try pending_delta.appendSlice(tx.allocator(), prev_decoded.object.get("text").?.string);
                                }
                            } else |e| if (e == error.OutOfMemory) return e;
                        }
                    }
                    if (has_pending_delta and pending_delta.items.len +| chunk.len > max_coalesced_bytes) {
                        try events_list.append(tx.allocator(), .{ .kind = "assistant_delta", .payload_json = try h.encode(tx.allocator(), .{ .text = pending_delta.items }) });
                        pending_delta.clearRetainingCapacity();
                        has_pending_delta = false;
                    }
                    try pending_delta.appendSlice(tx.allocator(), chunk);
                    has_pending_delta = true;
                    events_mutated = true;
                }
            }
            t.after_seq = seq;
            continue;
        }
        if (has_pending_delta) {
            try events_list.append(tx.allocator(), .{ .kind = "assistant_delta", .payload_json = try h.encode(tx.allocator(), .{ .text = pending_delta.items }) });
            pending_delta.clearRetainingCapacity();
            has_pending_delta = false;
        }
        // Keep unknown provider events readable rather than silently dropping them.
        const known = eq(kind, "message") or eq(kind, "steer") or eq(kind, "tool_call") or eq(kind, "diff");
        try events_list.append(tx.allocator(), .{ .kind = if (known) kind else "message", .payload_json = if (known) payload else try h.encode(tx.allocator(), .{ .title = kind, .body = if (p.s(decoded, "text").len > 0) p.s(decoded, "text") else payload }) });
        events_mutated = true;
        t.after_seq = seq;
    }
    if (has_pending_delta) {
        try events_list.append(tx.allocator(), .{ .kind = "assistant_delta", .payload_json = try h.encode(tx.allocator(), .{ .text = pending_delta.items }) });
    }
    t.events = events_list.items;
    t.retry_count = 0;
    // New events or a status change are activity the host may not stamp on the thread.
    if (t.after_seq != applied_from or !eq(prev_status, status)) t.activity_ms = tx.state.wall_time_ms;
    t.turn.?.status = status;
    t.turn.?.after_seq = try decimal(tx.allocator(), t.after_seq);
    t.turn.?.started_at_ms = p.num(p.get(result, "started_at_ms"));
    t.turn.?.crew = if (eq(status, "completed")) p.yes(p.get(result, "quiet")) else p.get(result, "crew_exchange") == .object;
    t.turn.?.not_asking = !terminal(status) and p.yes(p.get(result, "not_asking"));
    if (p.get(result, "provider_thread_id") == .string) t.metadata.provider_thread_id = p.s(result, "provider_thread_id");
    try approvalFromTurn(tx, t, result, true);
    const user_sender = senderOf(p.get(result, "user_sender"));
    const user_reply_to = replyToOf(p.get(result, "user_reply_to"));
    // The host drops this from the live turn as soon as the human writes in it.
    const crew_exchange = crewExchangeOf(p.get(result, "crew_exchange"));
    var was_marked = false;
    for (t.overlay) |r| was_marked = was_marked or r.crew_exchange != null;
    const crew_changed = was_marked != (crew_exchange != null);
    var has_user_row = false;
    // Only the initiating prompt has no message_id. Mid-task user rows have
    // their own event IDs and will be replayed in order with the agent's reply.
    for (t.overlay) |r| if (startsTurn(r)) {
        has_user_row = true;
        break;
    };
    // Verde's own prompt (the user left a decision to the companion) is an event, not a user row.
    const delegation = try delegationRow(tx.allocator(), t.turn.?.turn_id, result);
    const delegation_changed = if (delegation) |row| for (t.overlay) |r| {
        if (startsTurn(r)) break !@import("state_clone.zig").equal(?m.SystemEvent, r.system_event, row.system_event);
    } else true else false;
    const needs_replay = delegation_changed or events_mutated or !eq(prev_status, status) or terminal(status) or t.overlay.len == 0 or
        (!has_user_row and p.get(result, "user_prompt") == .string) or user_sender != null or user_reply_to != null or crew_changed or
        p.s(result, "result_reply_text").len > 0 or p.get(result, "error_message") == .string;
    if (needs_replay) {
        var overlay_list: std.ArrayList(m.Row) = .empty;
        if (delegation) |row| {
            try overlay_list.append(tx.allocator(), row);
        } else for (t.overlay) |r| if (startsTurn(r)) {
            try overlay_list.append(tx.allocator(), r);
        };
        if (overlay_list.items.len == 0 and p.get(result, "user_prompt") == .string) {
            try overlay_list.append(tx.allocator(), .{ .id = p.s(result, "user_message_id"), .role = "user", .body = p.s(result, "user_prompt"), .delivery = "streaming", .sender = user_sender, .reply_to = user_reply_to });
        } else if (user_sender != null or user_reply_to != null) for (overlay_list.items) |*r| if (r.system_event == null and eq(r.id, p.s(result, "user_message_id"))) {
            if (user_sender != null) r.sender = user_sender;
            // The host's copy confirms the optimistic row's quote.
            if (user_reply_to != null) r.reply_to = user_reply_to;
        };
        const output = apply.apply(tx.allocator(), t.events, .{ .streaming = !terminal(status), .status = if (eq(status, "failed")) .failed else if (eq(status, "aborted") or eq(status, "interrupted")) .aborted else .completed, .provider = t.saved.selection.provider orelse t.metadata.provider, .reply_text = p.s(result, "result_reply_text"), .failure_message = if (p.get(result, "error_message") == .string) p.s(result, "error_message") else null }) catch |e| return h.mapError(e);
        // Steer (and message) events carry their sender; the applied rows keep the event's message_id.
        var senders: std.ArrayList(SentBy) = .empty;
        // Steer events also carry the passage they reply to.
        var replies: std.ArrayList(RepliedBy) = .empty;
        for (t.events) |event| if (eq(event.kind, "steer") or eq(event.kind, "message")) {
            const decoded = h.parse(tx.allocator(), event.payload_json) catch continue;
            const message_id = p.s(decoded, "message_id");
            if (message_id.len == 0) continue;
            if (replyToOf(p.get(decoded, "reply_to"))) |reply_to| try replies.append(tx.allocator(), .{ .message_id = message_id, .reply_to = reply_to });
            const sender = senderOf(p.get(decoded, "sender")) orelse continue;
            try senders.append(tx.allocator(), .{ .message_id = message_id, .sender = sender });
        };
        try overlay_list.ensureUnusedCapacity(tx.allocator(), output.len);
        for (output, 0..) |message, index| {
            const id = try std.fmt.allocPrint(tx.allocator(), "turn:{s}:msg:{d}", .{ t.turn.?.turn_id, index + 1 });
            // Mid-task messages are complete on arrival. Only the main reply
            // is assembled from deltas and still needs the streaming label.
            const answered = message.message_id.len > 0 and (eq(message.role, "user") or eq(message.role, "assistant"));
            var row = try messageRow(tx.allocator(), message, id, if (answered) "committed" else "streaming");
            for (senders.items) |s| if (eq(s.message_id, message.message_id)) {
                row.sender = s.sender;
            };
            for (replies.items) |r| if (eq(r.message_id, message.message_id)) {
                row.reply_to = r.reply_to;
            };
            overlay_list.appendAssumeCapacity(row);
        }
        for (overlay_list.items) |*r| r.crew_exchange = if (foldsLive(r.*)) crew_exchange else null;
        t.overlay = overlay_list.items;
    }
    t.@"error" = if (p.s(result, "durability_error").len != 0) .{
        .domain = "chat",
        .code = "reply_save_failed",
        .message = "Verde couldn’t save the latest reply. Check the conversation before sending again.",
    } else null;
    if (t.saved.followup) |*f| if (eq(f.next_turn_id, t.turn.?.turn_id)) {
        f.delivery = "accepted";
        f.can_pull_back = false;
        f.can_retry = false;
        operation(tx, t.followup_intent, "succeeded", null);
        try persist(tx, i);
    };
    if (terminal(status)) {
        t.turn.?.stop_pending = false;
        t.reconcile = true;
        if (t.detached_from_tail) {
            try chat_find.refresh(tx, t);
        } else if (!t.loading) try page(tx, i, false, "");
        if (t.saved.followup) |*f| if (eq(f.turn_id, t.turn.?.turn_id)) {
            if (eq(f.delivery, "accepted")) {
                t.saved.followup = null;
                t.saved.followup_inputs = &.{};
                try persist(tx, i);
            } else if (eq(f.kind, "interrupt") and !f.paused and eq(f.delivery, "unsent")) {
                // Interrupted (or finished first): continue with the follow-up exactly like a queue.
                t.followup_dispatch = true;
                try persist(tx, i);
            } else if (!eq(status, "completed")) {
                f.paused = true;
                try persist(tx, i);
            } else if (!f.paused and eq(f.delivery, "unsent") and (eq(f.kind, "queue") or eq(f.state, "fallback_next_turn"))) {
                t.followup_dispatch = true;
                try persist(tx, i);
            }
        };
    } else if (p.yes(p.get(result, "has_more_events"))) try tail(tx, i) else paceTail(tx, i, t.after_seq != applied_from);
}
fn failed(tx: *h.Transaction, request: Request, failure: h.LocalError, fallback: bool) E!void {
    const t = &tx.state.chat.threads[request.thread];
    if (request.kind == .window or request.kind == .newer or request.kind == .latest) {
        t.loading = false;
        const denied = !rpc.cancelled(failure) and isAccessDenial(failure);
        if (denied) try chat_find.refuse(tx, t);
        const failure_err = if (rpc.cancelled(failure) or (request.background_rebase and !denied))
            null
        else if (denied)
            failure
        else
            err("could_not_load_history");
        if (failure_err != null and (denied or !isTurnReliabilityError(t.@"error"))) t.@"error" = failure_err;
        operation(tx, request.intent, "failed", failure_err);
        return;
    }
    if (request.kind == .react) {
        // Roll the optimistic chip back; a failed reaction is not a broken chat.
        if (try settleReaction(tx.allocator(), t, request.intent)) |pending| {
            if (pending.before) |before| try setOverride(tx.allocator(), t, pending.message_id, before) else dropOverride(tx.allocator(), t, pending.message_id);
        }
        operation(tx, request.intent, if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "failed", failure);
        return;
    }
    if (request.kind == .ask_again) {
        t.retry_at = 0;
        operation(tx, request.intent, if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "failed", failure);
        return;
    }
    if (request.kind == .approve or request.kind == .approval_text) {
        // About one request, which its card or the receipt says; the chat itself is fine.
        if (request.kind == .approve) {
            if (approvalIs(t, request.turn_id, request.call_id)) {
                t.approval.?.resolution = "failed";
                t.approval.?.@"error" = failure;
            }
            t.retry_at = 0;
        }
        operation(tx, request.intent, if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "failed", failure);
        return;
    }
    const rpc_code = failure.rpc_code orelse "";
    if (request.kind == .access_register or request.kind == .access_read or request.kind == .access_save) return accessFailed(tx, request, failure);
    if (t.send) |*send| {
        // Another write since the read: the row is read again (see `writeAccess`).
        if (request.kind == .upsert and eq(rpc_code, "conflict") and send.conflicts < 3) {
            send.conflicts += 1;
            return upsert(tx, request.thread);
        }
        // The host doesn't have the chat yet.
        if (request.kind == .upsert_read and (eq(rpc_code, "resource_not_found") or eq(rpc_code, "not_found"))) return saveSettings(tx, request.thread, send.settings, null);
    }
    if (request.kind == .ask and eq(rpc_code, "rate_limited")) {
        var limited = failure;
        limited.message = "Wait for the current reply or try again shortly. Your draft is kept.";
        t.@"error" = limited;
        operation(tx, request.intent, "failed", limited);
        return;
    }
    if (request.kind == .page and request.cursor == null and (eq(rpc_code, "unknown_method") or eq(rpc_code, "method_not_found"))) {
        // Capability fallback is still the same load, not a failed chat. Keep its
        // receipt pending and expose an error only if the legacy read also fails.
        t.@"error" = null;
        t.loading = true;
        try call(tx, request.thread, .legacy, "chat.thread.get", .{ .workspace_id = t.workspace_id, .local_thread_id = t.id }, false, request.intent);
        @constCast(&tx.state.chat.requests[tx.state.chat.requests.len - 1]).reconcile = request.reconcile;
        return;
    }
    if (request.kind == .followup_page and (eq(rpc_code, "unknown_method") or eq(rpc_code, "method_not_found"))) {
        try call(tx, request.thread, .followup_legacy, "chat.thread.get", .{ .workspace_id = t.workspace_id, .local_thread_id = t.id }, false, request.intent);
        return;
    }
    if (request.kind == .followup_tail or request.kind == .followup_page or request.kind == .followup_legacy) {
        // Read-only delivery check failed: keep the card uncertain and never overwrite transcript errors.
        t.followup_check = null;
        operation(tx, request.intent, if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "failed", failure);
        return;
    }
    // Model discovery is a best-effort catalog refresh: a host without that
    // provider's CLI or bridge still has a readable chat, and the composer
    // keeps its static model list. Never surface it as a failed chat.
    if (request.kind == .model_list) return;
    // A read cut off by our own transport invalidation is not a broken chat:
    // keep the transcript without an error banner and read again once
    // connected (tails retry below; a cancelled page fails its focus receipt,
    // which the platform re-sends on the next ready edge).
    const quiet = rpc.cancelled(failure) and (request.kind == .page or request.kind == .legacy or request.kind == .tail);
    const denied_page = !rpc.cancelled(failure) and (request.kind == .page or request.kind == .legacy) and isAccessDenial(failure);
    if (!quiet) {
        var notice = failure;
        if (request.kind == .tail and failure.retryable) {
            notice.code = "turn_updates_delayed";
            notice.message = "Updates are delayed. Verde is checking this turn. Check the conversation before sending again.";
        }
        if (denied_page or !(isHistoryBrowseRequest(request) and isTurnReliabilityError(t.@"error"))) t.@"error" = notice;
    }
    operation(tx, request.intent, if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "failed", failure);
    if (request.kind == .page or request.kind == .legacy) {
        if (denied_page) try chat_find.refuse(tx, t);
        if (request.cursor != null) t.find.reveal = false;
        t.loading = false;
        const backoff_ms: u32 = if (t.retry_count == 0) 150 else 1000;
        const auto_retry = (failure.retryable or rpc.cancelled(failure)) and request.cursor == null and (t.focused or t.watched);
        if (auto_retry) {
            // Cancelled or transient initial/reconcile page loads must keep retrying so
            // `chat_retry` or reconnect automatically re-fetches instead of stranding blank.
            // While a turn is active, refresh committed history without wiping live overlay/events.
            if (request.reconcile or !active(t)) t.reconcile = true else t.page_refresh = true;
            t.retry_count +|= 1;
            t.retry_at = (tx.state.now_ms orelse 0) + backoff_ms;
            if (online(tx)) try tx.setTimer("chat_retry", backoff_ms);
        } else {
            if (failure.retryable) t.retry_count +|= 1;
            t.retry_at = if (failure.retryable) (tx.state.now_ms orelse 0) + backoff_ms else std.math.maxInt(i64);
            if (failure.retryable and online(tx)) try tx.setTimer("chat_retry", backoff_ms);
        }
        const code = failure.rpc_code orelse "";
        if (eq(code, "revision_expired")) {
            t.cursor = null;
            t.seen_cursors = &.{};
            if (request.reconcile or !active(t)) t.reconcile = true else t.page_refresh = true;
            t.retry_at = (tx.state.now_ms orelse 0) + 1000;
            try tx.setTimer("chat_retry", 1000);
        }
    } else if (request.kind == .tail) {
        if (failure.retryable or rpc.cancelled(failure)) {
            const backoff_ms: u32 = if (t.retry_count == 0) 150 else 1000;
            t.retry_count +|= 1;
            t.retry_at = (tx.state.now_ms orelse 0) + backoff_ms;
            if (online(tx)) try tx.setTimer("chat_retry", backoff_ms);
        } else {
            t.retry_at = std.math.maxInt(i64);
            if (!active(t)) t.reconcile = true else t.page_refresh = true;
            if (online(tx) and !t.loading) try page(tx, request.thread, false, "");
        }
        if (t.saved.followup) |f| if (eq(f.delivery, "uncertain")) operation(tx, t.followup_intent, "uncertain", failure);
    } else if (request.kind == .cancel) {
        // Uncertain cancellation remains pending until tail confirms terminal state.
        if (!eq(failure.delivery orelse "", "uncertain") and t.turn != null) {
            t.turn.?.stop_pending = false;
            // An interrupt that couldn't stop the turn waits for it instead (queue semantics).
            if (t.saved.followup) |*f| if (eq(f.kind, "interrupt") and eq(f.delivery, "unsent")) {
                f.kind = "queue";
                t.@"error" = null;
                try persist(tx, request.thread);
            };
        }
    } else if (request.kind == .steer) {
        if (t.saved.followup) |*f| {
            if (fallback and !f.paused) {
                f.state = "fallback_next_turn";
                f.delivery = "unsent";
            } else {
                const code = failure.rpc_code orelse "";
                f.delivery = if (eq(code, "access_denied") or eq(code, "forbidden") or eq(code, "insufficient_scope") or eq(code, "invalid_params") or eq(code, "not_found")) "unsent" else "uncertain";
            }
            f.@"error" = failure;
            f.can_pull_back = eq(f.delivery, "unsent");
            f.can_dismiss = true;
            f.can_send_again = false;
            f.can_retry = true;
            try persist(tx, request.thread);
        }
    } else if (t.send != null and (request.kind == .register or request.kind == .upsert_read or request.kind == .upsert or request.kind == .create or request.kind == .append or request.kind == .commit or request.kind == .start)) {
        if (t.send.?.followup) if (t.saved.followup) |*f| {
            f.delivery = if (eq(failure.delivery orelse "", "uncertain")) "uncertain" else "unsent";
            f.paused = true;
            f.can_pull_back = eq(f.delivery, "unsent");
            f.can_dismiss = true;
            f.can_send_again = false;
            f.can_retry = true;
            f.@"error" = failure;
            try persist(tx, request.thread);
        };
        for (t.overlay) |*r| @constCast(r).delivery = "failed";
        const raised = !supervised(t.send.?.settings.access_mode);
        t.send = null;
        // The text stays, for the user to send. Other calls are denied for other reasons.
        if (raised and request.kind == .upsert and accessDenied(failure)) try raiseRefused(tx, request.thread);
    }
}
fn receiveResult(tx: *h.Transaction, request: Request, result: V) E!void {
    const i = request.thread;
    const t = &tx.state.chat.threads[i];
    // Saving the access in the background or browsing search history says nothing about an active turn's reliability error.
    const keep_reliability_error = isHistoryBrowseRequest(request) and isTurnReliabilityError(t.@"error");
    if (request.kind != .access_register and request.kind != .access_read and request.kind != .access_save and !keep_reliability_error) t.@"error" = null;
    switch (request.kind) {
        .page, .legacy, .window, .newer, .latest => {
            t.loading = false;
            try receivePage(tx, request, result);
        },
        .tail => try receiveTail(tx, i, result),
        .followup_tail => {
            try receiveFollowupTail(tx, i, request, result);
            return;
        },
        .followup_page, .followup_legacy => {
            try receiveFollowupPage(tx, i, request, result);
            return;
        },
        .register => {
            const id = p.s(result, "client_id");
            if (id.len == 0) return failed(tx, request, err("invalid_client"), false);
            tx.state.chat.client_id = id;
            try upsert(tx, i);
            return;
        },
        .upsert_read => return writeSettings(tx, request, result),
        .upsert => {
            // A raise counts from here on, so that a list which says Supervised again is a new switch.
            if (t.send) |send| if (!supervised(send.settings.access_mode) and supervised((t.saved.selection_base orelse m.Selection{}).access)) if (p.uint(p.get(result, "store_revision"))) |revision| try hostHas(tx, i, FULL_ACCESS, revision);
            try uploadNext(tx, i);
            return;
        },
        .create => {
            const send = &t.send.?;
            const id = p.s(result, "attachment_id");
            const chunk = p.uint(p.get(result, "max_chunk_bytes")) orelse 0;
            if (id.len == 0 or chunk == 0) return failed(tx, request, err("invalid_upload"), false);
            const input = send.inputs[send.index];
            try add(m.Attachment, tx.allocator(), &send.attachments, .{ .local_id = input.local_id, .name = input.name, .mime = input.mime, .byte_size = input.byte_size, .attachment_id = id, .status = "uploading" });
            send.offset = 0;
            send.chunk = @min(@as(usize, @intCast(chunk)), @min(@as(usize, 512 * 1024), (tx.state.rpc.limits.max_request_bytes -| 4096) / 4 * 3));
            if (send.chunk == 0) return error.ResourceLimit;
            if (t.overlay.len > 0) @constCast(&t.overlay[0]).attachments = try sendAttachments(tx.allocator(), send.*);
            try uploadChunk(tx, i);
            return;
        },
        .append => {
            const send = &t.send.?;
            const received = p.uint(p.get(result, "received_bytes")) orelse return failed(tx, request, err("invalid_upload_offset"), false);
            if (received != send.offset + send.sent_bytes) return failed(tx, request, err("invalid_upload_offset"), false);
            send.offset = @intCast(received);
            @constCast(&send.attachments[send.index]).uploaded_bytes = try decimal(tx.allocator(), received);
            if (t.overlay.len > 0) @constCast(&t.overlay[0]).attachments = try sendAttachments(tx.allocator(), send.*);
            try uploadChunk(tx, i);
            return;
        },
        .commit => {
            const send = &t.send.?;
            @constCast(&send.attachments[send.index]).status = "uploaded";
            if (t.overlay.len > 0) @constCast(&t.overlay[0]).attachments = try sendAttachments(tx.allocator(), send.*);
            send.index += 1;
            try uploadNext(tx, i);
            return;
        },
        .start => {
            const send = t.send.?;
            if (!eq(p.s(result, "turn_id"), send.turn_id)) return failed(tx, request, rpc.failure(.protocol, "unconfirmed_turn", true), false);
            t.turn = .{ .turn_id = send.turn_id, .status = "running", .started_at_ms = tx.state.wall_time_ms };
            t.activity_ms = tx.state.wall_time_ms;
            // Acceptance commits the route on the host thread, which then refuses an upsert that
            // clears it; adopt it now rather than wait for sync to list it.
            if (send.route) |used| {
                t.metadata.profile_id = t.metadata.profile_id orelse "local";
                t.metadata.runtime_id = t.metadata.runtime_id orelse tx.state.rpc.runtime_id;
                t.metadata.repository_id = used.repository_id;
                t.metadata.repository_cwd = used.relative_cwd;
            }
            t.events = &.{};
            t.after_seq = 0;
            t.retry_at = 0;
            t.reconcile = false;
            if (send.followup) {
                t.saved.followup = null;
                t.saved.followup_inputs = &.{};
                t.saved.followup_settings = null;
                t.saved.followup_reply = null;
            } else if (t.saved.revision == send.revision) {
                t.saved.text = "";
                t.saved.inputs = &.{};
                t.saved.reply = null;
                t.saved.revision += 1;
            }
            t.send = null;
            try dropUnusedDraftBlobs(tx, send.inputs);
            try persist(tx, i);
            try tail(tx, i);
            if (!t.loading) try page(tx, i, false, "");
        },
        .ask => {
            if (!p.yes(p.get(result, "accepted"))) return failed(tx, request, rpc.failure(.protocol, "unconfirmed_ask", true), false);
            if (t.saved.revision == request.epoch) {
                if (t.saved.revision == std.math.maxInt(u64)) return error.ResourceLimit;
                t.saved.text = "";
                t.saved.revision += 1;
                try persist(tx, i);
            }
        },
        .steer => {
            if (!p.yes(p.get(result, "accepted"))) return failed(tx, request, rpc.failure(.protocol, "unconfirmed_steer", true), false);
            if (t.saved.followup) |*f| {
                f.delivery = "accepted";
                f.state = "sent_inline";
                f.can_retry = false;
                f.can_pull_back = false;
                try persist(tx, i);
            }
        },
        .cancel, .approve => {
            t.retry_at = 0;
        },
        .ask_again => {
            if (t.turn != null and eq(t.turn.?.turn_id, request.turn_id)) t.turn.?.not_asking = false;
            t.retry_at = 0;
        },
        .approval_text => {
            if (p.get(result, "approval_text") != .string) return failed(tx, request, err("invalid_approval_text"), false);
            if (approvalIs(t, request.turn_id, request.call_id)) t.approval.?.real = p.s(result, "approval_text");
        },
        .shell => {
            t.reconcile = true;
            if (!t.loading) try page(tx, i, false, "");
        },
        .slash_list => {
            if (request.epoch == t.catalog_epoch) t.slash = result;
        },
        .model_list => {
            if (request.epoch == t.catalog_epoch) t.dynamic_models = result;
        },
        .access_register => {
            const id = p.s(result, "client_id");
            if (id.len == 0) return failed(tx, request, err("invalid_client"), false);
            tx.state.chat.client_id = id;
            return saveAccess(tx, i, t.access_saving.?, request.intent);
        },
        .access_read => return writeAccess(tx, request, result),
        .access_save => return accessSaved(tx, i, p.uint(p.get(result, "store_revision"))),
        .slash_run => {
            const body = if (p.get(result, "result") == .object) p.get(result, "result") else result;
            if (p.get(body, "handled") != .bool) return failed(tx, request, err("invalid_slash_result"), false);
            if (p.s(body, "transcript_body").len > 0) {
                try add(m.Row, tx.allocator(), &t.rows, .{ .id = request.intent, .role = "system", .author = p.s(body, "transcript_title"), .body = p.s(body, "transcript_body") });
                try add(?usize, tx.allocator(), &t.row_sort_indices, null);
            }
            if (p.s(body, "notice").len > 0) {
                try add(m.Row, tx.allocator(), &t.rows, .{ .id = try std.fmt.allocPrint(tx.allocator(), "{s}:notice", .{request.intent}), .role = "system", .author = "Notice", .body = p.s(body, "notice") });
                try add(?usize, tx.allocator(), &t.row_sort_indices, null);
            }
        },
        .mentions => {
            if (request.epoch == t.search_epoch) {
                t.mentions = &.{};
                for (p.rows(p.get(result, "files"))) |file| {
                    const path = if (file == .string) file.string else p.s(file, "path");
                    if (validMention(path)) try add(m.Mention, tx.allocator(), &t.mentions, .{ .path = path, .label = if (p.s(file, "file_name").len > 0) p.s(file, "file_name") else path });
                }
            }
        },
        .history, .question_list, .question_answer => unreachable,
        .react => {
            const pending = try settleReaction(tx.allocator(), t, request.intent);
            // The host's answer, when it sends the message's reactions, replaces the optimistic set.
            if (pending) |done| if (p.get(result, "reactions") == .array) try setOverride(tx.allocator(), t, done.message_id, try reactionsOf(tx.allocator(), p.get(result, "reactions")));
        },
    }
    if (request.intent.len > 0) operation(tx, request.intent, if (t.@"error" == null) "succeeded" else "failed", t.@"error");
}
/// Drain only owned RPC outcomes, then schedule eligible reads and durable follow-ups.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.chat;
    const reconnected = s.generation != tx.state.generation;
    if (reconnected) {
        s.generation = tx.state.generation;
        s.client_id = null;
        for (s.threads) |*t| {
            t.confirmation = null;
            if (t.find.debouncing) {
                t.find.debouncing = false;
                t.find.needs_search = true;
            }
            t.retry_at = 0;
            if (t.saved.followup) |*f| {
                f.paused = true;
                if (eq(f.delivery, "sending")) f.delivery = "uncertain";
                f.checking = false;
                f.can_pull_back = eq(f.delivery, "unsent");
                f.can_dismiss = !eq(f.delivery, "sending") and !eq(f.delivery, "accepted");
                f.can_send_again = eq(f.delivery, "unsent") and eq(f.state, "not_delivered");
                f.can_retry = eq(f.delivery, "uncertain") or (eq(f.delivery, "unsent") and !eq(f.state, "not_delivered"));
            }
            t.followup_dispatch = false;
            t.followup_check = null;
        }
    }
    // A reply can start and commit entirely while the phone is away (socket closed, or held
    // while the app was frozen), so sync never shows a running turn to tail and the screen
    // keeps its focus, sending no new `focus`. After a reconnect or the end of a background
    // hold, re-read the newest page of each chat on screen that is not mid-turn; a running
    // turn resumes by tail at its cursor instead. The page merges by message id (no duplicates).
    const held = h.link.holding(&tx.state);
    const resumed = s.held and !held;
    s.held = held;
    if (reconnected or resumed) for (s.threads) |*t| {
        if (!(t.focused or t.watched) or t.send != null) continue;
        if (active(t)) {
            if (t.rows.len == 0) {
                t.page_refresh = true;
                t.retry_at = 0;
            }
            continue;
        }
        t.reconcile = true;
        t.retry_at = 0;
    };
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (try chat_find.receive(tx, result)) continue;
        var owned: ?Request = null;
        for (s.requests, 0..) |request, index| if (request.id == result.id) {
            owned = request;
            const next = try tx.allocator().alloc(Request, s.requests.len - 1);
            @memcpy(next[0..index], s.requests[0..index]);
            @memcpy(next[index..], s.requests[index + 1 ..]);
            s.requests = next;
            break;
        };
        const request = owned orelse {
            try add(rpc.Result, tx.allocator(), &tx.state.rpc.results, result);
            continue;
        };
        tx.changed = true;
        if (request.kind == .question_list or request.kind == .question_answer) {
            try questionResult(tx, request, result);
            continue;
        }
        if (request.kind == .history) {
            if (request.epoch != s.history_epoch) {
                operation(tx, request.intent, "succeeded", null);
                continue;
            }
            s.history.loading = false;
            if (result.@"error") |failure| {
                if (eq(failure.rpc_code orelse "", "revision_expired") and s.history_restarts < 3 and online(tx)) {
                    s.history_restarts += 1;
                    s.history.items = &.{};
                    s.history.next_cursor = null;
                    s.history_cursors = &.{};
                    try historyPage(tx, request.intent);
                    continue;
                }
                s.history.@"error" = failure;
                operation(tx, request.intent, "failed", failure);
                continue;
            }
            const v = result.value orelse .null;
            if (p.get(v, "threads") != .array) {
                s.history.@"error" = err("invalid_history");
                operation(tx, request.intent, "failed", s.history.@"error");
                continue;
            }
            for (p.rows(p.get(v, "threads"))) |item| {
                const meta = std.json.parseFromValueLeaky(store.Thread, tx.allocator(), item, .{ .ignore_unknown_fields = true }) catch |e| return h.mapError(e);
                const temp: Thread = .{ .workspace_id = p.s(item, "workspace_id"), .id = meta.local_thread_id, .metadata = meta, .cwd = meta.cwd orelse "" };
                var duplicate = false;
                for (s.history.items) |old| if (eq(old.workspace_id, temp.workspace_id) and eq(old.thread_id, temp.id)) {
                    duplicate = true;
                };
                if (!duplicate) {
                    var item_summary = try summary(tx.allocator(), &temp, tx.state.wall_time_ms);
                    item_summary.open = !(p.get(item, "open") == .bool and !p.yes(p.get(item, "open")));
                    try add(p.ThreadSummary, tx.allocator(), &s.history.items, item_summary);
                }
            }
            const cursor = p.get(v, "next_cursor");
            if (cursor != .null and (cursor != .string or cursor.string.len == 0)) {
                s.history.@"error" = err("invalid_cursor");
                operation(tx, request.intent, "failed", s.history.@"error");
                continue;
            }
            var repeated = false;
            if (cursor == .string) for (s.history_cursors) |seen| if (eq(seen, cursor.string)) {
                repeated = true;
            };
            if (repeated) {
                s.history.@"error" = err("repeated_cursor");
                s.history.next_cursor = null;
            } else {
                s.history.next_cursor = if (cursor == .string) cursor.string else null;
                if (s.history.next_cursor) |next| try add([]const u8, tx.allocator(), &s.history_cursors, next);
            }
            operation(tx, request.intent, if (s.history.@"error" == null) "succeeded" else "failed", s.history.@"error");
            continue;
        }
        if (result.@"error") |failure| try failed(tx, request, failure, result.steer_can_fallback) else try receiveResult(tx, request, result.value orelse .null);
    }
    try @import("orchestration.zig").pump(tx);
    try attachPendingWatch(tx);
    try attachPendingFocus(tx);
    if (!online(tx)) return;
    try attachUnsaved(tx);
    if (tx.state.rpc.instance_id) |instance| {
        if (s.instance_id != null and !eq(s.instance_id.?, instance)) {
            for (s.threads) |*t| {
                t.events = &.{};
                t.overlay = &.{};
                t.after_seq = 0;
                if (t.turn) |*turn| turn.after_seq = "0";
                t.reconcile = true;
                t.retry_at = 0;
            }
        }
        s.instance_id = instance;
    }
    for (s.threads, 0..) |*t, i| {
        for (tx.state.sync.catalog) |item| {
            if (!eq(p.s(item, "workspace_id"), t.workspace_id) or !eq(p.s(item, "local_thread_id"), t.id)) continue;
            var latest = std.json.parseFromValueLeaky(store.Thread, tx.allocator(), item, .{ .ignore_unknown_fields = true }) catch |e| return h.mapError(e);
            latest.access_mode = try listedAccess(tx, i, latest.access_mode);
            // A listing from before our accepted turn still lacks its committed route; keep it.
            if (latest.profile_id == null and latest.runtime_id == null and latest.repository_id == null and latest.repository_cwd == null) {
                latest.profile_id = t.metadata.profile_id;
                latest.runtime_id = t.metadata.runtime_id;
                latest.repository_id = t.metadata.repository_id;
                latest.repository_cwd = t.metadata.repository_cwd;
            }
            // The host learns a stable runtime identity when the first turn starts.
            // Retain it on subsequent upserts: committed routes cannot be cleared.
            if (!eq(latest.profile_id orelse "", t.metadata.profile_id orelse "") or !eq(latest.runtime_id orelse "", t.metadata.runtime_id orelse "") or !eq(latest.cwd orelse "", t.metadata.cwd orelse "") or !eq(latest.repository_id orelse "", t.metadata.repository_id orelse "") or !eq(latest.repository_cwd orelse "", t.metadata.repository_cwd orelse "")) {
                t.confirmation = null;
                if (t.saved.followup) |*f| f.paused = true;
                t.metadata = latest;
                if (latest.cwd) |v| if (v.len > 0) {
                    t.cwd = v;
                };
            }
            if (t.cwd.len == 0) {
                const ws_path = workspacePath(&tx.state, t.workspace_id);
                if (ws_path.len > 0) t.cwd = ws_path;
            }
            // A generated/renamed title and activity can change without a route
            // change. Do not write the initial "New Chat" metadata back on send.
            t.metadata.title = latest.title;
            t.metadata.last_activity_at = latest.last_activity_at;
            const provider_changed = !eq(t.metadata.provider, latest.provider);
            try reconcileSelection(tx, i, latest);
            inline for (.{ "provider", "harness", "archived", "pinned", "pinned_at_ms", "reviewed_at_ms", "reviewed_by", "human_initiated", "model_ref", "reasoning_effort", "reasoning_variant", "access_mode", "fast_mode" }) |field| {
                @field(t.metadata, field) = @field(latest, field);
            }
            if (provider_changed or latest.provider_thread_id != null or (!active(t) and t.send == null and !t.reconcile)) {
                t.metadata.provider_thread_id = latest.provider_thread_id;
            }
        }
        if (t.saved.supervise and (t.loaded or t.storage_id == null) and t.send == null and t.access_saving == null and t.access_retry_at <= (tx.state.now_ms orelse 0) and
            tx.state.rpc.calls.len + tx.state.rpc.results.len + 8 < h.MAX_PENDING) try saveAccess(tx, i, SUPERVISED, "");
        // A different client can start another turn after the one we tailed.
        // Finish durable reconciliation first, and never revive that same turn
        // from a snapshot which still reports it running after its final tail.
        if (!active(t) and (!t.reconcile or t.detached_from_tail) and !exists(tx, i, .tail)) {
            var next: V = .null;
            for (p.rows(p.get(tx.state.sync.snapshot, "turns"))) |turn| {
                if (!eq(p.s(turn, "workspace_id"), t.workspace_id) or !eq(p.s(turn, "local_thread_id"), t.id) or !activeStatus(p.s(turn, "status")) or p.s(turn, "turn_id").len == 0) continue;
                if (t.turn) |previous| {
                    if (eq(previous.turn_id, p.s(turn, "turn_id")) or (p.num(p.get(turn, "started_at_ms")) orelse 0) < (previous.started_at_ms orelse 0)) continue;
                }
                if (next == .null or (p.num(p.get(turn, "started_at_ms")) orelse 0) >= (p.num(p.get(next, "started_at_ms")) orelse 0)) next = turn;
            }
            if (next != .null) {
                t.turn = .{ .turn_id = p.s(next, "turn_id"), .status = p.s(next, "status"), .started_at_ms = p.num(p.get(next, "started_at_ms")), .crew = p.get(next, "crew_exchange") == .object, .not_asking = p.yes(p.get(next, "not_asking")) };
                t.events = &.{};
                t.overlay = &.{};
                t.after_seq = 0;
                t.retry_at = 0;
                t.@"error" = null;
                try approvalFromTurn(tx, t, next, false);
            }
        }
        if (t.followup_dispatch and t.storage_id == null and t.loaded and t.saved.followup != null) {
            const f = &t.saved.followup.?;
            // A switch to Supervised goes first.
            const turn_settled = if (t.turn) |turn|
                eq(turn.status, "completed") or ((eq(f.kind, "interrupt") or t.followup_after_failure) and terminal(turn.status))
            else
                tx.state.sync.snapshot == .object and !tx.state.stale and !t.reconcile and !running(tx, t) and !(eq(f.kind, "steer") and eq(f.state, "pending"));
            const eligible = !t.saved.supervise and ((eq(f.kind, "steer") and eq(f.state, "pending") and active(t)) or
                (!active(t) and turn_settled));
            if (eligible and !f.paused and eq(f.delivery, "unsent") and !eq(f.state, "not_delivered") and eq(t.saved.route, try route(tx.allocator(), t))) {
                f.delivery = "sending";
                t.followup_after_failure = false;
                f.can_pull_back = false;
                f.can_retry = false;
                f.can_send_again = false;
                f.can_dismiss = false;
                try persist(tx, i);
            }
        }
        if (t.retry_at > (tx.state.now_ms orelse 0)) continue;
        const wanted = t.focused or t.saved.followup != null or t.send_intent != null or
            // A watched thread's tail is the extra one; never let it crowd out the RPC queue.
            (t.watched and tx.state.rpc.calls.len + tx.state.rpc.results.len + 8 < h.MAX_PENDING);
        if (t.return_to_latest and !t.loading) {
            t.return_to_latest = false;
            try jumpLatest(tx, i, "");
        }
        if ((t.reconcile or t.page_refresh) and !t.loading and !t.detached_from_tail) try page(tx, i, false, "");
        if (active(t) and wanted and (!t.reconcile or t.detached_from_tail)) try tail(tx, i);
        try chat_find.arm(tx, t);
        try chat_find.reveal(tx, i);
    }
    try armRetry(tx);
}
/// Receipts chat will still update (queued follow-up, send, unacked storage or
/// open requests) must survive host receipt eviction even while shown settled.
pub fn holdsIntent(state: *const State, id: []const u8) bool {
    if (state.watch_pending) |w| if (eq(w.intent, id)) return true;
    if (state.focus_pending) |f| if (eq(f.intent, id)) return true;
    for (state.requests) |request| if (eq(request.intent, id)) return true;
    for (state.threads) |t| {
        if (t.saved.followup != null and eq(t.followup_intent, id)) return true;
        if (t.send_intent) |intent_id| if (eq(intent_id, id)) return true;
        if (t.send) |send| if (eq(send.intent, id)) return true;
        if (t.slash_waiting) |run| if (eq(run.intent, id)) return true;
        for (t.storage_intents) |intent_id| if (eq(intent_id, id)) return true;
    }
    return false;
}
/// Single-pass JSON projection for chat selectors, including recent question replies.
/// Avoids encoding to JSON, re-parsing into `std.json.Value`, and encoding a second time.
pub fn queryJson(a: A, state: *const h.State, selector: []const u8) E!?[]u8 {
    if (std.mem.startsWith(u8, selector, "questions:")) {
        for (state.chat.questions) |reply| if (eq(reply.intent, selector["questions:".len..])) return try a.dupe(u8, reply.json);
        return null;
    }
    const composer = std.mem.startsWith(u8, selector, "composer:");
    // `thread_live:` is `thread:` for a client that already holds the transcript: see `liveView`.
    const live = std.mem.startsWith(u8, selector, "thread_live:");
    const is_subagent = std.mem.startsWith(u8, selector, "subagent:");
    const suffix = if (composer) selector[9..] else if (live) selector[12..] else if (is_subagent) selector[9..] else if (std.mem.startsWith(u8, selector, "thread:")) selector[7..] else return null;
    const decoded = std.Uri.percentDecodeInPlace(try a.dupe(u8, suffix));
    const identity = h.parse(a, decoded) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    const min_len: usize = if (is_subagent) 3 else 2;
    if (identity != .array or identity.array.items.len < min_len or (!is_subagent and identity.array.items.len != 2)) return null;
    for (identity.array.items) |item| if (item != .string) return null;
    var selected: ?*const Thread = null;
    var selected_index: usize = 0;
    for (state.chat.threads, 0..) |*t, idx| {
        if (eq(identity.array.items[0].string, t.workspace_id) and eq(identity.array.items[1].string, t.id)) {
            selected = t;
            selected_index = idx;
        }
    }
    const t = selected orelse return null;
    if (composer) {
        var op: ?h.Operation = null;
        if (t.send_intent) |intent_id| for (state.receipts) |receipt| if (eq(receipt.operation.intent_id, intent_id)) {
            op = receipt.operation;
        };
        var followup = t.saved.followup;
        if (followup) |*f| {
            const in_flight = hasInFlightSend(state, selected_index, t);
            const checking = t.followup_check != null and eq(t.followup_check.?.followup_id, f.id);
            f.checking = checking;
            f.can_pull_back = eq(f.delivery, "unsent") and !in_flight;
            f.can_dismiss = !eq(f.delivery, "sending") and !eq(f.delivery, "accepted");
            f.can_send_again = eq(f.delivery, "unsent") and eq(f.state, "not_delivered") and !in_flight and !checking;
            f.can_retry = if (eq(f.delivery, "uncertain")) !checking else (eq(f.delivery, "unsent") and !eq(f.state, "not_delivered") and !in_flight);
        }
        var can_write = false;
        if (state.auth.credential) |credential| for (credential.scopes) |s| if (eq(s, "chat:write")) {
            can_write = true;
        };
        var catalogs = try c.favorites(a, try c.catalogs(a, t.saved.selection, t.dynamic_models, t.slash), t.saved.selection.provider orelse t.metadata.provider, p.get(state.sync.snapshot, "config"));
        const can_use = usable(state, t);
        if (h.device.limited(state)) catalogs = try c.limit(a, catalogs, t.saved.selection.provider orelse t.metadata.provider);
        if (t.saved.supervise) {
            const levels = try a.dupe(m.Choice, catalogs.access);
            for (levels) |*level| if (eq(level.id, SUPERVISED)) {
                level.label = SUPERVISED_UNSAVED;
            };
            catalogs.access = levels;
        }
        return try h.encode(a, m.ComposerView{ .draft = .{ .revision = try decimal(a, t.saved.revision), .text = t.saved.text, .attachments = if (t.send != null and t.send.?.revision == t.saved.revision) try sendAttachments(a, t.send.?) else try attachments(a, t.saved.inputs), .persisted = t.loaded and !t.dirty and t.storage_id == null }, .selection = t.saved.selection, .catalogs = catalogs, .mentions = t.mentions, .provider_ready = state.rpc.phase == .ready, .can_send = can_write and can_use and state.rpc.bearer != null and state.rpc.phase == .ready and state.lifecycle == .foreground and t.loaded and t.send == null and !active(t), .can_stop = can_write and active(t) and !t.turn.?.stop_pending, .send_operation = op, .followup = followup, .shell_confirmation = t.confirmation, .@"error" = t.@"error" orelse t.access_error orelse if (can_use) null else NEVER_ASKS, .reply = t.saved.reply, .can_reply = replySupported(state), .can_ask = can_write and canAsk(state, t) });
    }
    var rows_list: std.ArrayList(m.Row) = .empty;
    try rows_list.ensureTotalCapacity(a, t.rows.len + t.overlay.len);
    rows_list.appendSliceAssumeCapacity(t.rows);
    for (if (t.detached_from_tail) &.{} else t.overlay) |overlay| {
        var duplicate = false;
        for (rows_list.items) |r| if (eq(r.id, overlay.id)) {
            duplicate = true;
            break;
        };
        if (!duplicate) rows_list.appendAssumeCapacity(overlay);
    }
    // Rows this session has held since before the host said what they are leave as events too.
    var rows = try delegation_event.project(a, rows_list.items, state.companion.view.companions, t.id);
    // Routine runs show their prompt, never the scheduler's envelope.
    for (rows, 0..) |r, index| if (r.sender) |sender| if (eq(sender.kind, "routine")) {
        const copy = try a.dupe(m.Row, rows);
        for (copy[index..]) |*row| if (row.sender) |s| if (eq(s.kind, "routine")) {
            row.body = routinePrompt(row.body);
        };
        rows = copy;
        break;
    };
    if (t.reaction_overrides.len > 0) {
        const copy = try a.dupe(m.Row, rows);
        for (copy) |*r| if (overrideOf(t, r.message_id orelse r.id)) |reactions| {
            r.reactions = reactions;
        };
        rows = copy;
    }
    if (is_subagent) {
        const refs = try a.alloc([]const u8, identity.array.items.len - 2);
        for (identity.array.items[2..], refs) |item, *ref| ref.* = item.string;
        return try h.encode(a, try subagent.project(a, rows, t.events, active(t), refs));
    }
    var usage_: ?m.Usage = null;
    for (rows) |r| if (eq(r.role, "system")) {
        if (try c.usage(a, r.author, r.body)) |u| usage_ = u;
    };
    var turn = t.turn;
    if (turn) |*v| if (v.started_at_ms) |start| {
        v.elapsed_ms = @intCast(@max(0, @min(std.math.maxInt(i64), @as(i128, state.wall_time_ms) - start)));
    };
    const background = try background_rows.project(a, rows);
    // Saved rows and live turn rows meet only here, so transcript subagents join the host's links here.
    var agents = @import("orchestration.zig").view(state, t.workspace_id, t.id);
    agents.subagents = try subagents(a, background.rows);
    // Saved rows can keep a stale running status after a turn ends; only the live turn waits on them.
    if (active(t)) try @import("orchestration.zig").countRunningSubagents(a, &agents);
    const from = if (live) liveFrom(t, background.rows) else 0;
    const thread_summary = try summary(a, t, state.wall_time_ms);
    const page_view: m.Page = .{ .has_older = t.cursor != null, .cursor = t.cursor, .has_newer = t.newer_cursor != null, .newer_cursor = t.newer_cursor, .detached_from_tail = t.detached_from_tail, .loading = t.loading or ((t.reconcile or t.page_refresh) and t.rows.len == 0 and t.@"error" == null and state.lifecycle == .foreground and state.network_available and state.rpc.phase == .ready) };
    const find_view = try chat_find.view(a, t);
    if (!live) {
        return try h.encode(a, m.ThreadView{ .find = find_view, .orchestration = agents, .thread = thread_summary, .rows = background.rows[from..], .page = page_view, .turn = turn, .approval = t.approval, .usage = usage_, .stale = state.stale, .@"error" = t.@"error", .background_tasks = background.running });
    }
    var hasher = std.hash.Wyhash.init(0);
    hashRows(&hasher, background.rows[0..from]);
    const digest = try std.fmt.allocPrint(a, "{x:0>16}", .{hasher.final()});
    const LiveThreadView = struct {
        thread: p.ThreadSummary,
        rows: []const m.Row,
        page: m.Page,
        turn: ?m.Turn,
        approval: ?m.Approval,
        usage: ?m.Usage,
        stale: bool,
        @"error": ?h.LocalError,
        background_tasks: []const m.BackgroundTask = &.{},
        orchestration: ?m.Orchestration = null,
        find: ?m.Find,
        live_from: usize,
        prefix_digest: []const u8,
    };
    return try h.encode(a, LiveThreadView{ .find = find_view, .orchestration = agents, .thread = thread_summary, .rows = background.rows[from..], .page = page_view, .turn = turn, .approval = t.approval, .usage = usage_, .stale = state.stale, .@"error" = t.@"error", .background_tasks = background.running, .live_from = from, .prefix_digest = digest });
}
/// Pure query using the revision-1 workspace-qualified identity.
pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    const raw = (try queryJson(a, state, selector)) orelse return null;
    return try h.parseLimit(a, raw, h.MAX_HTTP_INPUT);
}
/// Every field of a row value, strings fed whole (byte-wise hashing costs ~10 ms on 5 MB).
fn hashRows(hasher: *std.hash.Wyhash, item: anytype) void {
    const T = @TypeOf(item);
    switch (@typeInfo(T)) {
        .pointer => |info| {
            hasher.update(std.mem.asBytes(&item.len));
            if (info.child == u8) hasher.update(item) else for (item) |v| hashRows(hasher, v);
        },
        .optional => if (item) |v| {
            hasher.update(&.{1});
            hashRows(hasher, v);
        } else hasher.update(&.{0}),
        .@"struct" => |info| inline for (info.field_names) |field_name| hashRows(hasher, @field(item, field_name)),
        .int, .bool => hasher.update(std.mem.asBytes(&item)),
        else => @compileError("unsupported row field: " ++ @typeName(T)),
    }
}
fn isNoopTailEvent(kind: []const u8) bool {
    return eq(kind, "completed") or eq(kind, "failed") or eq(kind, "aborted") or
        eq(kind, "thread_id") or eq(kind, "turn_id") or eq(kind, "approval") or eq(kind, "thread_title");
}
/// Matches `transcript_apply.ToolUpdate.isTransientThink`: contentless in-progress think ticks
/// produce no transcript rows, so retaining them in `t.events` only bloats clones and replays.
fn isTransientThinkEvent(decoded: V) bool {
    if (decoded != .object) return false;
    if (!eq(p.s(decoded, "kind"), "think")) return false;
    const status = p.s(decoded, "status");
    if (!eq(status, "pending") and !eq(status, "in_progress")) return false;
    inline for (.{ "input", "output", "error_text", "locations", "raw", "transcript" }) |field| {
        if (std.mem.trim(u8, p.s(decoded, field), " \t\r\n").len > 0) return false;
    }
    return true;
}
/// Start of the trailing rows that come from the live turn's overlay. Any split is exact (the
/// digest covers everything before it); for long multi-tool turns, settled non-subagent tool rows
/// join the hashed prefix so each streaming delta only transfers the active trailing rows.
fn liveFrom(t: *const Thread, rows: []const m.Row) usize {
    const trim_settled_tools = t.overlay.len > 4;
    var from = rows.len;
    while (from > 0) : (from -= 1) {
        const row = rows[from - 1];
        const overlay = for (t.overlay) |r| {
            if (eq(r.id, row.id)) break true;
        } else false;
        if (!overlay) break;
        if (trim_settled_tools) if (row.tool) |tool| {
            if (!eq(tool.kind, "subagent") and (eq(tool.status, "completed") or eq(tool.status, "failed") or eq(tool.status, "cancelled"))) break;
        };
    }
    return from;
}
/// Provider subagents in the transcript, as desktop's Agents panel collects them
/// (`linkedChatsLayoutFor`): one per tool call (or OpenCode child session) where the latest row
/// wins, newest first. Live turn rows carry no timestamp and sort as the newest.
fn subagents(a: A, rows: []const m.Row) E![]const m.Subagent {
    const Entry = struct { item: m.Subagent, identity: ?[]const u8, at: i64, index: usize };
    var out: std.ArrayList(Entry) = .empty;
    next: for (rows, 0..) |row, index| {
        if (!subagent.isSubagentRow(row)) continue;
        const status = subagent.normalizeStatus(if (row.tool) |tool| tool.status else "unknown");
        const updated = row.updated_at_ms orelse row.created_at_ms;
        const entry: Entry = .{
            .item = .{ .row_id = row.id, .tool_call_id = if (row.tool) |tool| tool.id else null, .title = try subagentTitle(a, row.body), .status = status, .status_label = @import("orchestration.zig").label(status), .updated_at_ms = updated },
            .identity = if (row.tool) |tool| tool.id else subagent.childSessionId(tool_body.section(row.body, "Output:\n") orelse tool_body.section(row.body, "Input:\n") orelse ""),
            .at = updated orelse if (eq(row.delivery, "streaming")) std.math.maxInt(i64) else 0,
            .index = index,
        };
        if (entry.identity) |id| for (out.items) |*existing| if (existing.identity != null and eq(existing.identity.?, id)) {
            // A resumed agent's newer card can lack the launch input; keep the
            // title its earlier card already resolved.
            const title = if (eq(entry.item.title, untitled_subagent)) existing.item.title else entry.item.title;
            existing.* = entry;
            existing.item.title = title;
            continue :next;
        };
        try out.append(a, entry);
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn newer(_: void, l: Entry, r: Entry) bool {
            return if (l.at != r.at) l.at > r.at else l.index > r.index;
        }
    }.newer);
    const items = try a.alloc(m.Subagent, out.items.len);
    for (out.items, items) |entry, *item| item.* = entry.item;
    return items;
}
const untitled_subagent = "Subagent";
/// Desktop `parseSubagentConversation` title: the input's description, else a tool title that is
/// not just the tool's name, else the prompt's (or body's) first line.
fn subagentTitle(a: A, body: []const u8) E![]const u8 {
    const tool = tool_body.section(body, "Tool:\n") orelse "";
    const input = tool_body.section(body, "Input:\n") orelse "";
    var prompt: []const u8 = if (input.len > 0) input else tool;
    var title: []const u8 = "";
    if (std.mem.startsWith(u8, input, "{")) {
        const parsed = std.json.parseFromSliceLeaky(V, a, input, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => V.null,
        };
        if (p.get(parsed, "prompt") == .string and p.s(parsed, "prompt").len > 0) prompt = p.s(parsed, "prompt");
        title = p.s(parsed, "description");
    }
    if (title.len == 0 and tool.len > 0 and !@import("headless").provider_types.isSubagentToolName(tool)) title = tool;
    // The streamed child transcript is never a title: a card holding only
    // `Transcript:` (an agent resumed from an earlier turn) would get its header.
    if (title.len == 0) title = firstLine(if (prompt.len > 0) prompt else withoutTranscript(body));
    title = firstLine(title);
    if (title.len == 0) return untitled_subagent;
    // One line for a list row; cut on a UTF-8 boundary.
    var end = @min(title.len, 200);
    while (end < title.len and end > 0 and (title[end] & 0xC0) == 0x80) end -= 1;
    return title[0..end];
}
/// Desktop `toolBodyWithoutTranscript`: the body before its trailing `Transcript:` section.
fn withoutTranscript(body: []const u8) []const u8 {
    if (std.mem.startsWith(u8, body, "Transcript:\n")) return "";
    const end = std.mem.indexOf(u8, body, "\n\nTranscript:\n") orelse return body;
    return body[0..end];
}
fn firstLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len > 0) return line;
    }
    return "";
}
fn sameTurnView(a: ?m.Turn, b: ?m.Turn) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    const x = a.?;
    const y = b.?;
    return eq(x.turn_id, y.turn_id) and eq(x.status, y.status) and x.started_at_ms == y.started_at_ms and x.stop_pending == y.stop_pending and x.crew == y.crew and x.not_asking == y.not_asking;
}

fn sameThreadView(a: Thread, b: Thread) bool {
    const equal = @import("state_clone.zig").equal;
    return eq(a.workspace_id, b.workspace_id) and eq(a.id, b.id) and eq(a.cwd, b.cwd) and
        optEq(a.saved.selection.provider, b.saved.selection.provider) and
        optEq(a.saved.selection.model, b.saved.selection.model) and
        equal(store.Thread, a.metadata, b.metadata) and
        equal([]const m.Row, a.rows, b.rows) and
        equal([]const m.Row, a.overlay, b.overlay) and
        a.events.len == b.events.len and
        optEq(a.cursor, b.cursor) and optEq(a.newer_cursor, b.newer_cursor) and
        a.detached_from_tail == b.detached_from_tail and
        equal(chat_find.State, a.find, b.find) and
        a.loading == b.loading and a.reconcile == b.reconcile and a.page_refresh == b.page_refresh and
        sameTurnView(a.turn, b.turn) and
        equal(?m.Approval, a.approval, b.approval) and
        a.activity_ms == b.activity_ms and
        equal([]const ReactionOverride, a.reaction_overrides, b.reaction_overrides) and
        equal(?h.LocalError, a.@"error", b.@"error");
}

fn sameComposerView(a: Thread, b: Thread, before: *const h.State, before_idx: usize, after: *const h.State, after_idx: usize) bool {
    const equal = @import("state_clone.zig").equal;
    const a_stop = if (a.turn) |turn| turn.stop_pending else false;
    const b_stop = if (b.turn) |turn| turn.stop_pending else false;
    return equal(Saved, a.saved, b.saved) and
        a.loaded == b.loaded and a.dirty == b.dirty and optEq(a.storage_id, b.storage_id) and
        equal(?Send, a.send, b.send) and optEq(a.send_intent, b.send_intent) and
        equal(?FollowupCheck, a.followup_check, b.followup_check) and
        equal(V, a.dynamic_models, b.dynamic_models) and equal(V, a.slash, b.slash) and
        equal([]const m.Mention, a.mentions, b.mentions) and
        equal(?m.ShellConfirmation, a.confirmation, b.confirmation) and
        equal(?h.LocalError, a.@"error", b.@"error") and equal(?h.LocalError, a.access_error, b.access_error) and
        eq(a.metadata.provider, b.metadata.provider) and
        active(&a) == active(&b) and a_stop == b_stop and
        hasInFlightSend(before, before_idx, &a) == hasInFlightSend(after, after_idx, &b);
}

/// Include precise chat selectors in the coalesced host notification.
/// Tail bookkeeping (`tail_sent_ms`, `retry_at`, `retry_count`, `after_seq`) never triggers
/// re-reads, and streaming deltas announce `thread:` without churning `composer:`.
pub fn scopes(tx: *h.Transaction, before: *const h.State, host_changed: bool) E![]const []const u8 {
    const equal = @import("state_clone.zig").equal;
    const after = &tx.state;
    const thread_context_changed = host_changed or before.stale != after.stale or
        before.lifecycle != after.lifecycle or before.network_available != after.network_available or before.rpc.phase != after.rpc.phase;
    const composer_context_changed = host_changed or h.device.limited(before) != h.device.limited(after) or before.lifecycle != after.lifecycle or before.rpc.phase != after.rpc.phase or
        (before.rpc.bearer == null) != (after.rpc.bearer == null) or
        !equal(V, p.get(before.sync.snapshot, "config"), p.get(after.sync.snapshot, "config")) or
        !equal([]const []const u8, before.rpc.runtime_capabilities, after.rpc.runtime_capabilities);
    var out: []const []const u8 = &.{};
    for (after.chat.threads, 0..) |t, after_idx| {
        var previous: ?Thread = null;
        var before_idx: usize = 0;
        for (before.chat.threads, 0..) |old, idx| if (eq(old.workspace_id, t.workspace_id) and eq(old.id, t.id)) {
            previous = old;
            before_idx = idx;
            break;
        };
        const wall_elapsed_changed = t.focused and active(&t) and @divFloor(before.wall_time_ms, 1000) != @divFloor(after.wall_time_ms, 1000);
        const thread_changed = thread_context_changed or previous == null or @import("orchestration.zig").changed(before, after, t.workspace_id, t.id) or wall_elapsed_changed or !sameThreadView(previous.?, t);
        const receipt_changed = if (t.send_intent) |id| !equal(?h.Operation, sendReceipt(before, id), sendReceipt(after, id)) else false;
        const composer_changed = composer_context_changed or previous == null or receipt_changed or !sameComposerView(previous.?, t, before, before_idx, after, after_idx);
        if (thread_changed) try add([]const u8, tx.allocator(), &out, try selectorFor(tx.allocator(), "thread", t.workspace_id, t.id));
        if (composer_changed) try add([]const u8, tx.allocator(), &out, try selectorFor(tx.allocator(), "composer", t.workspace_id, t.id));
    }
    return out;
}
fn sendReceipt(state: *const h.State, id: []const u8) ?h.Operation {
    for (state.receipts) |receipt| if (eq(receipt.operation.intent_id, id)) return receipt.operation;
    return null;
}

/// Encode the revision-1 workspace-qualified thread identity exactly once.
pub fn selectorFor(a: A, prefix: []const u8, workspace: []const u8, thread: []const u8) E![]const u8 {
    const json = try h.encode(a, .{ workspace, thread });
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    try out.append(a, ':');
    const hex = "0123456789ABCDEF";
    for (json) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') try out.append(a, byte) else try out.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
    }
    return out.toOwnedSlice(a);
}

fn sendAttachments(a: A, send: Send) E![]const m.Attachment {
    const out = @constCast(try attachments(a, send.inputs));
    for (send.attachments, 0..) |item, i| out[i] = item;
    return out;
}

fn validMention(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfAny(u8, path, "\r\n\x00\\") != null or (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':')) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or eq(part, "..")) return false;
    return true;
}

fn steerDelivered(f: m.Followup) bool {
    return eq(f.state, "sent_inline") and eq(f.delivery, "accepted");
}

fn validFollowup(f: m.Followup) bool {
    return f.id.len > 0 and f.turn_id.len > 0 and f.steer_id.len > 0 and f.next_turn_id.len > 0 and
        (eq(f.kind, "queue") or eq(f.kind, "steer") or eq(f.kind, "interrupt")) and
        (eq(f.state, "pending") or eq(f.state, "sent_inline") or eq(f.state, "fallback_next_turn") or eq(f.state, "not_delivered")) and
        (eq(f.delivery, "unsent") or eq(f.delivery, "sending") or eq(f.delivery, "uncertain") or eq(f.delivery, "accepted"));
}

fn hasInFlightSend(state: *const h.State, i: usize, t: *const Thread) bool {
    if (t.send != null or t.followup_dispatch) return true;
    if (t.saved.followup) |f| if (eq(f.delivery, "sending")) return true;
    for (state.chat.requests) |r| if (r.thread == i and (r.kind == .steer or r.kind == .start or r.kind == .upsert_read or r.kind == .upsert or r.kind == .register or r.kind == .create or r.kind == .append or r.kind == .commit)) return true;
    return false;
}

fn nextFollowupId(tx: *h.Transaction, previous_id: []const u8, previous_steer_id: []const u8) E![]const u8 {
    while (true) {
        if (tx.state.next_id == std.math.maxInt(u64)) return error.ResourceLimit;
        tx.state.next_id += 1;
        const candidate = try std.fmt.allocPrint(tx.allocator(), "mobile-followup:{s}:{d}", .{ tx.state.config.session_nonce, tx.state.next_id });
        if (!eq(candidate, previous_id) and !eq(candidate, previous_steer_id)) return candidate;
    }
}

fn confirmSteerAccepted(tx: *h.Transaction, i: usize, intent_id: []const u8) E!void {
    const t = &tx.state.chat.threads[i];
    if (t.saved.followup) |*f| {
        f.state = "sent_inline";
        f.delivery = "accepted";
        f.checking = false;
        f.can_pull_back = false;
        f.can_retry = false;
        f.can_send_again = false;
        f.can_dismiss = false;
        f.@"error" = null;
        t.followup_check = null;
        if (intent_id.len > 0) operation(tx, intent_id, "succeeded", null);
        try persist(tx, i);
    }
}

fn isSteerRowFor(row: m.Row, steer_id: []const u8) bool {
    if (steer_id.len == 0) return false;
    if (!eq(row.role, "system") or !eq(row.author, "Steering current turn")) return false;
    const mid = row.message_id orelse return false;
    return std.mem.indexOf(u8, mid, steer_id) != null;
}

/// True when the contiguous committed transcript suffix `rows` covers the entire span of `turn_id`
/// (its start boundary is present and not truncated off the oldest edge).
fn rowsCoverTurn(a: A, rows: []const m.Row, turn_id: []const u8, user_message_id: ?[]const u8) E!bool {
    if (rows.len == 0) return false;
    const turn_prefix = try std.fmt.allocPrint(a, "turn:{s}:", .{turn_id});
    const turn_user_id = try std.fmt.allocPrint(a, "turn:{s}:user", .{turn_id});
    const mobile_user_id = try std.fmt.allocPrint(a, "{s}:user", .{turn_id});
    const first_id = rows[0].message_id orelse rows[0].id;
    const first_is_turn_output = std.mem.startsWith(u8, first_id, turn_prefix) and !eq(first_id, turn_user_id);
    for (rows, 0..) |row, idx| {
        const mid = row.message_id orelse row.id;
        if (user_message_id) |uid| if (uid.len > 0 and eq(mid, uid)) return true;
        if (eq(mid, turn_user_id) or eq(mid, mobile_user_id)) return true;
        if (idx > 0 and !first_is_turn_output and std.mem.startsWith(u8, mid, turn_prefix)) return true;
    }
    return false;
}

/// Read-only evidence check for an unconfirmed follow-up. Never resends or mutates the host.
fn receiveFollowupTail(tx: *h.Transaction, i: usize, request: Request, result: V) E!void {
    const t = &tx.state.chat.threads[i];
    const check = if (t.followup_check) |*ck| ck else {
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    };
    const f = if (t.saved.followup) |*fl| fl else {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    };
    if (!eq(f.id, check.followup_id) or !eq(f.delivery, "uncertain")) {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    const status = p.s(result, "status");
    if ((!activeStatus(status) and !terminal(status)) or p.get(result, "events") != .array) {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "uncertain", err("invalid_tail"));
        return;
    }
    if (!check.is_steer) {
        // Next-turn follow-up exists on the host: confirm accepted.
        f.delivery = "accepted";
        f.checking = false;
        f.can_pull_back = false;
        f.can_retry = false;
        f.can_send_again = false;
        f.can_dismiss = false;
        f.@"error" = null;
        t.followup_check = null;
        if (terminal(status)) {
            t.saved.followup = null;
            t.saved.followup_inputs = &.{};
            t.saved.followup_settings = null;
            t.reconcile = true;
            if (!t.loading) try page(tx, i, false, "");
        }
        try persist(tx, i);
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    if (p.s(result, "user_message_id").len > 0) check.user_message_id = p.s(result, "user_message_id");
    if (p.uint(p.get(result, "committed_store_revision"))) |rev| check.committed_store_revision = rev;
    if (p.uint(p.get(result, "events_compacted_before_seq"))) |before| if (before > 0) {
        check.incomplete = true;
    };
    const before_seq = check.after_seq;
    for (p.rows(p.get(result, "events"))) |event| {
        const seq = p.uint(p.get(event, "seq")) orelse {
            check.incomplete = true;
            break;
        };
        if (seq <= check.after_seq) continue;
        if (seq != check.after_seq + 1) {
            check.incomplete = true;
        } else {
            check.after_seq = seq;
        }
        const kind = p.s(event, "kind");
        if (eq(kind, "steer")) {
            const decoded = h.parse(tx.allocator(), p.s(event, "payload_json")) catch |e| {
                if (e == error.OutOfMemory) return e;
                check.incomplete = true;
                continue;
            };
            if (eq(f.steer_id, p.s(decoded, "steer_id"))) {
                try confirmSteerAccepted(tx, i, request.intent);
                return;
            }
        } else if (eq(kind, "completed") or eq(kind, "failed") or eq(kind, "aborted") or eq(kind, "interrupted")) {
            if (!check.incomplete) check.saw_terminal_event = true;
        }
    }
    if (p.yes(p.get(result, "has_more_events"))) {
        if (!check.incomplete and check.after_seq > before_seq and check.pages < 100) {
            check.pages += 1;
            try call(tx, i, .followup_tail, "chat.turn.tail", .{ .turn_id = check.turn_id, .after_seq = check.after_seq, .wait_ms = @as(u32, 0), .max_bytes = tx.state.rpc.limits.max_response_bytes }, false, request.intent);
            return;
        }
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    if (!terminal(status)) {
        // Running or waiting turns stay uncertain.
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    if (p.yes(p.get(result, "durability_pending"))) check.incomplete = true;
    if (p.uint(p.get(result, "next_seq"))) |ns| if (ns > 0 and check.after_seq + 1 < ns) {
        check.incomplete = true;
    };
    if (p.uint(p.get(result, "page_last_seq"))) |pls| if (pls > check.after_seq) {
        check.incomplete = true;
    };
    if (check.incomplete or !check.saw_terminal_event) {
        // Incomplete or compacted tail (or durable fallback with no events): never infer non-delivery.
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    // Tail reached its terminal event from seq 0 without gaps or truncation; confirm absence in the committed transcript.
    const limit = @min(@as(u32, 40), tx.state.rpc.limits.max_page_items);
    try call(tx, i, .followup_page, "chat.message.list", .{ .workspace_id = t.workspace_id, .local_thread_id = t.id, .direction = "backward", .limit = limit, .cursor = @as(?[]const u8, null) }, false, request.intent);
}

fn receiveFollowupPage(tx: *h.Transaction, i: usize, request: Request, result: V) E!void {
    const t = &tx.state.chat.threads[i];
    const check = t.followup_check orelse {
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    };
    const f = if (t.saved.followup) |*fl| fl else {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    };
    if (!eq(f.id, check.followup_id) or !eq(f.delivery, "uncertain")) {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
        return;
    }
    const source = if (request.kind == .followup_legacy) p.get(result, "thread") else result;
    if (p.get(source, "messages") != .array) {
        t.followup_check = null;
        if (request.intent.len > 0) operation(tx, request.intent, "uncertain", err("invalid_transcript"));
        return;
    }
    if (check.committed_store_revision) |committed_rev| {
        if (p.uint(p.get(result, "store_revision"))) |page_rev| if (page_rev < committed_rev) {
            t.followup_check = null;
            if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
            return;
        };
    }
    var page_rows: []const m.Row = &.{};
    for (p.rows(p.get(source, "messages")), 0..) |item, index| {
        const message = std.json.parseFromValueLeaky(store.Message, tx.allocator(), item, .{ .ignore_unknown_fields = true }) catch |e| return h.mapError(e);
        const fallback_id = try std.fmt.allocPrint(tx.allocator(), "legacy:{s}:{d}", .{ t.id, message.sort_index + index });
        const converted = try messageRow(tx.allocator(), message, fallback_id, "committed");
        try add(m.Row, tx.allocator(), &page_rows, converted);
    }
    for (page_rows) |row| if (isSteerRowFor(row, f.steer_id)) {
        try confirmSteerAccepted(tx, i, request.intent);
        return;
    };
    for (t.rows) |row| if (isSteerRowFor(row, f.steer_id)) {
        try confirmSteerAccepted(tx, i, request.intent);
        return;
    };
    const has_older = request.kind != .followup_legacy and p.get(result, "next_cursor") != .null;
    var covered = !has_older;
    if (!covered) {
        covered = try rowsCoverTurn(tx.allocator(), page_rows, check.turn_id, check.user_message_id);
    }
    if (!covered and t.rows.len > 0 and page_rows.len > 0) {
        // If previously loaded pages are contiguous with this fresh page (share a committed row),
        // their combined suffix also covers earlier turns loaded by the user.
        var overlaps = false;
        for (page_rows) |fresh| {
            for (t.rows) |old| if (eq(old.id, fresh.id)) {
                overlaps = true;
                break;
            };
            if (overlaps) break;
        }
        if (overlaps) {
            if (t.cursor == null) {
                covered = true;
            } else {
                var combined: []const m.Row = &.{};
                for (t.rows) |old| {
                    var dup = false;
                    for (page_rows) |fresh| if (eq(old.id, fresh.id)) {
                        dup = true;
                        break;
                    };
                    if (!dup) try add(m.Row, tx.allocator(), &combined, old);
                }
                for (page_rows) |fresh| try add(m.Row, tx.allocator(), &combined, fresh);
                covered = try rowsCoverTurn(tx.allocator(), combined, check.turn_id, check.user_message_id);
            }
        }
    }
    t.followup_check = null;
    if (covered) {
        f.delivery = "unsent";
        f.state = "not_delivered";
        f.paused = true;
        f.checking = false;
        f.can_pull_back = true;
        f.can_retry = false;
        f.can_send_again = true;
        f.can_dismiss = true;
        f.@"error" = null;
        try persist(tx, i);
    }
    if (request.intent.len > 0) operation(tx, request.intent, "succeeded", null);
}
