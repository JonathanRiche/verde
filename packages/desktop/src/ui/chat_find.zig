//! In-chat search bar, hybrid local + daemon search worker, and match
//! navigation for Desktop chat panes (regular, remote, Quick Pane, Companion
//! Main View) and the Companion sidecar.
//!
//! Defaults to searching visible conversational messages (`include_tools = false`),
//! with an optional toggle to include visible tool/thinking/diff rows. Hidden
//! and internal bookkeeping rows are never matched or exposed.
//! Never logs search queries or matched snippets.

const std = @import("std");
const palette = @import("palette");
const headless = @import("headless");
const loop_wakeup = @import("loop_wakeup");
const platform_runtime = @import("platform_runtime");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const text_edit = @import("text_edit.zig");
const chat_markdown = @import("chat_markdown.zig");
const quiet_markers = @import("../chat/quiet_markers.zig");
const chat_types = @import("../state/chat_types.zig");
const provider_models = @import("../state/provider_models.zig");
const companion_controller = @import("../state/companion_controller.zig");
const daemon_client = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const state_sync = @import("../state/sync.zig");
const delegation_events = @import("../state/delegation_events.zig");

const AppState = runtime.AppState;
const store_protocol = headless.store_protocol;
const Mutex = state_sync.Mutex;

pub const MAX_QUERY_BYTES: usize = store_protocol.MAX_MESSAGE_SEARCH_QUERY_BYTES;
pub const MAX_HITS_PER_MESSAGE: u32 = 256;
pub const DEBOUNCE_NS: u64 = 150 * std.time.ns_per_ms;
const SEARCH_REQUEST_TIMEOUT_MS: u32 = 10_000;
const REVEAL_TIMEOUT_NS: u64 = 12 * std.time.ns_per_s;

const BAR_HEIGHT_CSS: f32 = 36.0;
const BAR_MAX_WIDTH_CSS: f32 = 470.0;
const BAR_MIN_WIDTH_CSS: f32 = 260.0;
const BAR_MARGIN_CSS: f32 = 10.0;
const INPUT_MIN_W_CSS: f32 = 110.0;
const BTN_SIZE_CSS: f32 = 26.0;
const TOGGLE_PAD_X_CSS: f32 = 7.0;
const FONT_UI_CSS: f32 = theme.ui.FONT_BODY;
const FONT_META_CSS: f32 = theme.ui.FONT_META;

const NF_SEARCH = "\u{ea6d}";
const NF_CLOSE = "\u{ea76}";
const NF_ARROW_UP = "\u{eaa1}";
const NF_ARROW_DOWN = "\u{ea9a}";

const HIDDEN_AUTHOR_PREFIX = "__verde_";
const HIDDEN_SYSTEM_AUTHORS = [_][]const u8{
    "Background command",
    "Backgrounded command",
    "Background task completed",
    "Background task failed",
    "Background task stopped",
};
const DIFF_MARKER_V2 = "VERDE_DIFF_V2\n";
const DIFF_MARKER_V1 = "EDITORTS_DIFF_V1\n";
const DECISION_RESOLVED_PREFIX = "[Verde decision resolved: ";
const DECISION_RESOLVED_FOOTER = "Continue the waiting work using this decision.";
const DECISION_RESOLVED_INTROS = [_][]const u8{
    "The user answered this pending decision:",
    "The companion decided this delegated item:",
};
const SYNTHETIC_QUESTION_PROMPTS = [_][]const u8{
    "[Verde] A crew question is ready for your review.",
    "[Verde] The user asked you to decide.",
};

pub const TargetKind = enum {
    chat_pane,
    companion_sidecar,
};

pub const PriorFocus = enum {
    none,
    composer,
    companion_composer,
    transcript,
};

pub const Control = enum {
    input,
    case_toggle,
    tools_toggle,
    prev_older,
    next_newer,
    close,

    pub fn next(self: Control) Control {
        return switch (self) {
            .input => .case_toggle,
            .case_toggle => .tools_toggle,
            .tools_toggle => .prev_older,
            .prev_older => .next_newer,
            .next_newer => .close,
            .close => .input,
        };
    }

    pub fn prev(self: Control) Control {
        return switch (self) {
            .input => .close,
            .case_toggle => .input,
            .tools_toggle => .case_toggle,
            .prev_older => .tools_toggle,
            .next_newer => .prev_older,
            .close => .next_newer,
        };
    }
};

pub const Hit = struct {
    /// Durable message_id when known, or empty for local-only/sidecar rows.
    message_id: [160]u8 = @splat(0),
    message_id_len: usize = 0,
    /// Stable sort index when durable, or index into loaded rows / sidecar activity.
    sort_index: usize = 0,
    /// Index into loaded `thread.messages` or `companion_controller.presentation.activity`, if loaded.
    loaded_index: ?usize = null,
    match_count: u32 = 0,
    is_system: bool = false,

    pub fn messageId(self: *const Hit) []const u8 {
        return self.message_id[0..self.message_id_len];
    }

    pub fn setMessageId(self: *Hit, id: []const u8) void {
        const n = @min(id.len, self.message_id.len);
        @memcpy(self.message_id[0..n], id[0..n]);
        self.message_id_len = n;
    }
};

const DaemonJob = struct {
    arena_state: std.heap.ArenaAllocator,
    pref_path: []const u8,
    request: store_protocol.MessageSearchRequest,
    generation: u64,
    mutex: Mutex = .{},
    done: bool = false,
    response: ?headless.protocol.ParsedResponse = null,
    failed: bool = false,
    thread: ?std.Thread = null,

    fn destroy(self: *DaemonJob) void {
        if (self.response) |*resp| resp.deinit();
        var arena = self.arena_state;
        std.heap.page_allocator.destroy(self);
        arena.deinit();
    }
};

const HitRects = struct {
    bar: palette.Rect = .{},
    input: palette.Rect = .{},
    input_text: palette.Rect = .{},
    clear: palette.Rect = .{},
    case_toggle: palette.Rect = .{},
    tools_toggle: palette.Rect = .{},
    prev_older: palette.Rect = .{},
    next_newer: palette.Rect = .{},
    close: palette.Rect = .{},
};

const FindState = struct {
    open: bool = false,
    focused: bool = false,
    keyboard_focus: bool = false,
    target: TargetKind = .chat_pane,
    prior_focus: PriorFocus = .none,
    pane_id: ?runtime.WorkspacePaneId = null,
    workspace_id: [160]u8 = @splat(0),
    workspace_id_len: usize = 0,
    thread_id: [160]u8 = @splat(0),
    thread_id_len: usize = 0,

    field: text_edit.Field = .{ .max_bytes = MAX_QUERY_BYTES },
    input_scroll_x: f32 = 0.0,
    input_drag: bool = false,
    focus_control: Control = .input,
    case_sensitive: bool = false,
    include_tools: bool = false,

    hits: std.ArrayList(Hit) = .empty,
    total_occurrences: u32 = 0,
    /// 0-based chronological occurrence index across all hits.
    active_occurrence: usize = 0,
    capped: bool = false,
    loaded_only: bool = false,
    refused: bool = false,
    loading: bool = false,

    /// Debounce + async daemon worker tracking.
    generation: u64 = 0,
    debounce_due_ns: u64 = 0,
    debounce_pending: bool = false,
    jobs: std.ArrayList(*DaemonJob) = .empty,

    /// Pending scroll/hydration reveal target.
    reveal_pending: bool = false,
    reveal_requested_ns: u64 = 0,
    reveal_message_id: [160]u8 = @splat(0),
    reveal_message_id_len: usize = 0,
    reveal_sort_index: usize = 0,
    reveal_loaded_index: ?usize = null,

    /// Change-detection watermarks so streaming, hydration, and companion
    /// switches automatically keep search hits fresh.
    last_message_count: usize = 0,
    last_persisted_offset: usize = 0,
    last_sidecar_count: usize = 0,
    daemon_cursor_active: bool = false,

    /// Pending sidecar scroll target (activity item index).
    sidecar_reveal_item: ?usize = null,

    rects: HitRects = .{},

    fn workspaceId(self: *const FindState) []const u8 {
        return self.workspace_id[0..self.workspace_id_len];
    }

    fn threadId(self: *const FindState) []const u8 {
        return self.thread_id[0..self.thread_id_len];
    }

    fn setIdentity(self: *FindState, ws: []const u8, th: []const u8) void {
        const wn = @min(ws.len, self.workspace_id.len);
        @memcpy(self.workspace_id[0..wn], ws[0..wn]);
        self.workspace_id_len = wn;
        const tn = @min(th.len, self.thread_id.len);
        @memcpy(self.thread_id[0..tn], th[0..tn]);
        self.thread_id_len = tn;
    }

    fn setRevealTarget(self: *FindState, msg_id: []const u8, sort_index: usize, loaded_index: ?usize) void {
        const n = @min(msg_id.len, self.reveal_message_id.len);
        @memcpy(self.reveal_message_id[0..n], msg_id[0..n]);
        self.reveal_message_id_len = n;
        self.reveal_sort_index = sort_index;
        self.reveal_loaded_index = loaded_index;
        self.reveal_pending = true;
        self.reveal_requested_ns = platform_runtime.monotonicTimestampNs();
    }
};

var find: FindState = .{};

pub fn isOpen() bool {
    return find.open;
}

pub fn isOpenForChatPane(pane_id: ?runtime.WorkspacePaneId, workspace_id: []const u8, thread_id: []const u8) bool {
    if (!find.open or find.target != .chat_pane) return false;
    if (find.pane_id != null and pane_id != null and find.pane_id.? != pane_id.?) return false;
    return std.mem.eql(u8, find.workspaceId(), workspace_id) and std.mem.eql(u8, find.threadId(), thread_id);
}

pub fn isOpenForCompanionSidecar() bool {
    return find.open and find.target == .companion_sidecar;
}

pub fn isFocused() bool {
    return find.open and find.focused;
}

pub fn wantsTextInput() bool {
    return find.open and find.focused and find.focus_control == .input;
}

pub fn resetHitCache() void {
    find.rects = .{};
}

/// Joins any in-flight search worker threads and releases module allocations
/// before `loop_wakeup.deinit()` and app teardown.
pub fn deinit(allocator: std.mem.Allocator) void {
    find.generation +%= 1;
    for (find.jobs.items) |job| {
        if (job.thread) |thread| thread.join();
        job.destroy();
    }
    find.jobs.deinit(allocator);
    find.hits.deinit(allocator);
    find.field.deinit(allocator);
    find = .{};
}

/// Returns true for hidden/internal bookkeeping rows that must never match.
pub fn isHiddenInternalMessage(role: provider_models.ChatRole, author: []const u8, message_id: []const u8, body: []const u8) bool {
    if (std.mem.startsWith(u8, author, HIDDEN_AUTHOR_PREFIX)) return true;
    // An instruction for a companion: its line shows neither the text nor IDs.
    if (delegation_events.isEvent(message_id)) return true;
    if (role == .assistant and quiet_markers.isSuppressedQuietAssistant(body, false)) return true;
    if (role == .system) {
        for (HIDDEN_SYSTEM_AUTHORS) |hidden_author| {
            if (std.mem.eql(u8, author, hidden_author)) return true;
        }
    }
    if (std.mem.endsWith(u8, message_id, ":user") and
        (std.mem.startsWith(u8, message_id, "turn:child-event:question:review:") or
            std.mem.startsWith(u8, message_id, "turn:child-event:question:delegate:")))
    {
        return true;
    }
    if (role == .user or role == .system) {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        for (SYNTHETIC_QUESTION_PROMPTS) |prompt| {
            if (std.mem.eql(u8, trimmed, prompt)) return true;
        }
    }
    return false;
}

/// Strips internal wire headers, decision-wake wrappers, and stripped child
/// transcript sections that are never shown verbatim to the user.
pub fn visibleSearchBody(body: []const u8) []const u8 {
    var slice = body;
    if (std.mem.startsWith(u8, slice, DIFF_MARKER_V2)) {
        slice = slice[DIFF_MARKER_V2.len..];
    } else if (std.mem.startsWith(u8, slice, DIFF_MARKER_V1)) {
        slice = slice[DIFF_MARKER_V1.len..];
    } else if (std.mem.startsWith(u8, std.mem.trimStart(u8, slice, " \t\r\n"), DECISION_RESOLVED_PREFIX)) {
        const trimmed = std.mem.trim(u8, slice, " \t\r\n");
        if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
            var rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
            for (DECISION_RESOLVED_INTROS) |intro| {
                if (std.mem.startsWith(u8, rest, intro)) {
                    rest = std.mem.trim(u8, rest[intro.len..], " \t\r\n");
                    break;
                }
            }
            if (std.mem.endsWith(u8, rest, DECISION_RESOLVED_FOOTER)) {
                rest = std.mem.trim(u8, rest[0 .. rest.len - DECISION_RESOLVED_FOOTER.len], " \t\r\n");
            }
            return rest;
        }
        return "";
    }
    if (std.mem.find(u8, slice, "\nTranscript:\n")) |at| {
        slice = slice[0..at];
    }
    return slice;
}

pub fn countVisibleLiteralMatches(body: []const u8, needle: []const u8, case_sensitive: bool) u32 {
    if (std.mem.startsWith(u8, body, DIFF_MARKER_V2)) {
        var total: u32 = 0;
        var rest = body[DIFF_MARKER_V2.len..];
        while (rest.len > 0 and total < MAX_HITS_PER_MESSAGE) {
            if (!std.mem.startsWith(u8, rest, "FILE\t")) break;
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            const header = rest["FILE\t".len..nl];
            rest = rest[nl + 1 ..];
            var cols = std.mem.splitScalar(u8, header, '\t');
            const path_len = std.fmt.parseInt(usize, cols.next() orelse break, 10) catch break;
            _ = cols.next() orelse break; // additions
            _ = cols.next() orelse break; // deletions
            const patch_len = std.fmt.parseInt(usize, cols.next() orelse break, 10) catch break;
            if (cols.next() != null) break;
            if (path_len > rest.len) break;
            const path = rest[0..path_len];
            rest = rest[path_len..];
            if (patch_len > rest.len) break;
            const patch = rest[0..patch_len];
            rest = rest[patch_len..];
            total = @min(MAX_HITS_PER_MESSAGE, total +| countLiteralMatches(path, needle, case_sensitive));
            if (total < MAX_HITS_PER_MESSAGE and patch.len > 0) {
                total = @min(MAX_HITS_PER_MESSAGE, total +| countLiteralMatches(patch, needle, case_sensitive));
            }
        }
        return total;
    }
    if (std.mem.startsWith(u8, body, DIFF_MARKER_V1)) {
        var total: u32 = 0;
        var rest = body[DIFF_MARKER_V1.len..];
        while (rest.len > 0 and total < MAX_HITS_PER_MESSAGE) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            const line = rest[0..nl];
            rest = rest[nl + 1 ..];
            if (line.len == 0 or !std.mem.startsWith(u8, line, "FILE\t")) continue;
            var cols = std.mem.splitScalar(u8, line["FILE\t".len..], '\t');
            const path = cols.next() orelse continue;
            _ = cols.next(); // additions
            _ = cols.next(); // deletions
            const patch_len = std.fmt.parseInt(usize, cols.next() orelse "0", 10) catch break;
            if (patch_len > rest.len) break;
            const patch = rest[0..patch_len];
            rest = rest[patch_len..];
            if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
            total = @min(MAX_HITS_PER_MESSAGE, total +| countLiteralMatches(path, needle, case_sensitive));
            if (total < MAX_HITS_PER_MESSAGE and patch.len > 0) {
                total = @min(MAX_HITS_PER_MESSAGE, total +| countLiteralMatches(patch, needle, case_sensitive));
            }
        }
        return total;
    }
    return countLiteralMatches(visibleSearchBody(body), needle, case_sensitive);
}

pub fn countLiteralMatches(haystack: []const u8, needle: []const u8, case_sensitive: bool) u32 {
    if (needle.len == 0 or haystack.len < needle.len) return 0;
    var count: u32 = 0;
    var pos: usize = 0;
    while (pos + needle.len <= haystack.len and count < MAX_HITS_PER_MESSAGE) {
        const found = if (case_sensitive)
            std.mem.find(u8, haystack[pos..], needle)
        else
            std.ascii.findIgnoreCase(haystack[pos..], needle);
        const rel = found orelse break;
        count += 1;
        pos += rel + needle.len;
    }
    return count;
}

fn capturePriorFocus(state: *AppState) PriorFocus {
    if (state.isCompanionEnabled() and state.companion_composer.focused) return .companion_composer;
    if (state.composer_controller.composer.focused) return .composer;
    return .transcript;
}

fn restorePriorFocus(state: *AppState, prior: PriorFocus) void {
    switch (prior) {
        .composer => state.requestComposerFocus(),
        .companion_composer => {
            if (state.isCompanionEnabled()) state.companion_composer.focused = true;
        },
        .transcript, .none => {},
    }
}

pub fn openForChatPane(state: *AppState, pane_id: ?runtime.WorkspacePaneId, prefill: ?[]const u8) void {
    if (state.project_controller.projects.items.len == 0) return;
    const project = state.currentProject();
    const thread = state.currentThread();
    const was_open = find.open;
    if (!was_open) find.prior_focus = capturePriorFocus(state);
    state.blurPaletteComposer();
    state.blurCompanionComposer();

    const same_thread = find.open and find.target == .chat_pane and
        std.mem.eql(u8, find.workspaceId(), project.id) and
        std.mem.eql(u8, find.threadId(), thread.local_thread_id);
    if (!same_thread) resetTargetFlags();

    find.open = true;
    find.focused = true;
    find.keyboard_focus = false;
    find.focus_control = .input;
    find.target = .chat_pane;
    find.pane_id = pane_id;
    find.setIdentity(project.id, thread.local_thread_id);

    if (prefill) |seed| {
        const trimmed = std.mem.trim(u8, seed, " \t\r\n");
        if (trimmed.len > 0 and trimmed.len <= 120 and std.mem.indexOfAny(u8, trimmed, "\r\n") == null) {
            find.field.setText(state.allocator, trimmed) catch {};
            find.field.selectAll();
            triggerSearch(state, true);
            state.markDirty();
            return;
        }
    }
    if (!same_thread) {
        find.field.selectAll();
        triggerSearch(state, true);
    } else {
        find.field.selectAll();
    }
    state.markDirty();
}

pub fn openForCompanionSidecar(state: *AppState, prefill: ?[]const u8) void {
    if (!find.open) find.prior_focus = capturePriorFocus(state);
    state.blurPaletteComposer();
    state.blurCompanionComposer();

    resetTargetFlags();
    find.open = true;
    find.focused = true;
    find.keyboard_focus = false;
    find.focus_control = .input;
    find.target = .companion_sidecar;
    find.pane_id = null;
    const sidecar_id = if (state.companion_roster.activeConst()) |active| active.thread_id.slice() else state.companion_controller.identity.name.slice();
    find.setIdentity("verde-companions", sidecar_id);

    if (prefill) |seed| {
        const trimmed = std.mem.trim(u8, seed, " \t\r\n");
        if (trimmed.len > 0 and trimmed.len <= 120 and std.mem.indexOfAny(u8, trimmed, "\r\n") == null) {
            find.field.setText(state.allocator, trimmed) catch {};
        }
    }
    find.field.selectAll();
    triggerSearch(state, true);
    state.markDirty();
}

pub fn close(state: *AppState, restore_focus: bool) void {
    if (!find.open) return;
    const prior = find.prior_focus;
    find.open = false;
    find.focused = false;
    find.keyboard_focus = false;
    find.input_drag = false;
    find.loading = false;
    find.debounce_pending = false;
    find.reveal_pending = false;
    find.sidecar_reveal_item = null;
    find.generation +%= 1;
    find.hits.clearRetainingCapacity();
    find.total_occurrences = 0;
    find.active_occurrence = 0;
    find.capped = false;
    find.loaded_only = false;
    find.refused = false;
    find.case_sensitive = false;
    find.include_tools = false;
    find.field.clear();
    find.input_scroll_x = 0.0;
    find.rects = .{};
    if (restore_focus) restorePriorFocus(state, prior);
    state.markDirty();
}

pub fn closeIfThreadChanged(state: *AppState) void {
    if (!find.open) return;
    if (find.target == .companion_sidecar) {
        if (state.companion_controller.visibility != .sidecar_open) {
            close(state, false);
            return;
        }
        const sidecar_id = if (state.companion_roster.activeConst()) |active| active.thread_id.slice() else state.companion_controller.identity.name.slice();
        if (!std.mem.eql(u8, find.threadId(), sidecar_id)) {
            close(state, false);
        }
        return;
    }
    if (state.project_controller.projects.items.len == 0) {
        close(state, false);
        return;
    }
    const project = state.currentProject();
    const thread = state.currentThread();
    if (!std.mem.eql(u8, find.workspaceId(), project.id) or !std.mem.eql(u8, find.threadId(), thread.local_thread_id)) {
        close(state, false);
    }
}

/// Returns the active hit and its 0-based local occurrence inside that message.
pub const ActiveHitInfo = struct {
    hit: *const Hit,
    local_occurrence: usize,
};

pub fn activeHit() ?ActiveHitInfo {
    if (!find.open or find.total_occurrences == 0 or find.hits.items.len == 0) return null;
    var remaining = @min(find.active_occurrence, find.total_occurrences - 1);
    for (find.hits.items) |*hit| {
        if (remaining < hit.match_count) {
            return .{ .hit = hit, .local_occurrence = remaining };
        }
        remaining -= hit.match_count;
    }
    return null;
}

/// True when the given message currently matches the active search query (used
/// to bypass Palette's static replay cache ONLY for matching rows).
pub fn messageHasMatch(workspace_id: []const u8, thread_id: []const u8, message_id: ?[]const u8, message_index: usize) bool {
    if (!find.open or find.refused or find.target != .chat_pane) return false;
    const query = trimmedQuery();
    if (query.len == 0) return false;
    if (!std.mem.eql(u8, find.workspaceId(), workspace_id) or !std.mem.eql(u8, find.threadId(), thread_id)) return false;
    for (find.hits.items) |*hit| {
        if (message_id) |id| {
            if (hit.message_id_len > 0) {
                if (std.mem.eql(u8, hit.messageId(), id)) return true;
                continue;
            }
        }
        if (hit.loaded_index != null and hit.loaded_index.? == message_index) return true;
    }
    return false;
}

/// Builds a `chat_markdown.FindHighlight` when this message should render live
/// search highlights.
pub fn highlightForMessage(
    workspace_id: []const u8,
    thread_id: []const u8,
    message_id: ?[]const u8,
    message_index: usize,
    cursor_storage: *usize,
) ?chat_markdown.FindHighlight {
    if (!messageHasMatch(workspace_id, thread_id, message_id, message_index)) return null;
    const query = trimmedQuery();
    if (query.len == 0) return null;
    cursor_storage.* = 0;
    var active_local: ?usize = null;
    if (activeHit()) |act| {
        const is_active = if (message_id) |id| blk: {
            if (act.hit.message_id_len > 0) break :blk std.mem.eql(u8, act.hit.messageId(), id);
            break :blk act.hit.loaded_index != null and act.hit.loaded_index.? == message_index;
        } else (act.hit.loaded_index != null and act.hit.loaded_index.? == message_index);
        if (is_active) active_local = act.local_occurrence;
    }
    return .{
        .query = query,
        .case_sensitive = find.case_sensitive,
        .active_occurrence = active_local,
        .occurrence_cursor = cursor_storage,
    };
}

/// Returns active occurrence for a Companion sidecar activity item, or null.
pub fn companionItemHighlight(item_index: usize) ?struct { query: []const u8, case_sensitive: bool, active_occurrence: ?usize } {
    if (!find.open or find.refused or find.target != .companion_sidecar) return null;
    const query = trimmedQuery();
    if (query.len == 0) return null;
    var found_hit = false;
    for (find.hits.items) |*hit| {
        if (hit.loaded_index != null and hit.loaded_index.? == item_index) {
            found_hit = true;
            break;
        }
    }
    if (!found_hit) return null;
    var active_local: ?usize = null;
    if (activeHit()) |act| {
        if (act.hit.loaded_index != null and act.hit.loaded_index.? == item_index) {
            active_local = act.local_occurrence;
        }
    }
    return .{
        .query = query,
        .case_sensitive = find.case_sensitive,
        .active_occurrence = active_local,
    };
}

pub fn takeSidecarRevealItem() ?usize {
    const idx = find.sidecar_reveal_item orelse return null;
    find.sidecar_reveal_item = null;
    return idx;
}

fn trimmedQuery() []const u8 {
    return std.mem.trim(u8, find.field.value(), " \t\r\n");
}

/// Steps older (`older == true`, e.g. Enter / Up) or newer (`older == false`,
/// e.g. Shift+Enter / Down) with wrap-around, triggering scroll reveal.
pub fn step(state: *AppState, older: bool) void {
    if (!find.open or find.total_occurrences == 0) return;
    const total: usize = find.total_occurrences;
    if (older) {
        find.active_occurrence = if (find.active_occurrence == 0) total - 1 else find.active_occurrence - 1;
    } else {
        find.active_occurrence = (find.active_occurrence + 1) % total;
    }
    scheduleActiveReveal(state);
    state.markDirty();
}

fn scheduleActiveReveal(state: *AppState) void {
    const act = activeHit() orelse return;
    if (find.target == .companion_sidecar) {
        find.sidecar_reveal_item = act.hit.loaded_index;
        return;
    }
    find.setRevealTarget(act.hit.messageId(), act.hit.sort_index, act.hit.loaded_index);
    if (act.hit.loaded_index == null and state.project_controller.projects.items.len > 0) {
        const thread = state.currentThread();
        if (thread.persisted_message_offset > 0) {
            state.requestOlderCurrentThreadMessages();
        }
    }
}

fn triggerSearch(state: *AppState, reset_active: bool) void {
    find.generation +%= 1;
    find.debounce_pending = false;
    find.loading = false;
    find.capped = false;
    find.loaded_only = false;
    const query = trimmedQuery();
    if (query.len == 0) {
        find.hits.clearRetainingCapacity();
        find.total_occurrences = 0;
        find.active_occurrence = 0;
        find.reveal_pending = false;
        find.sidecar_reveal_item = null;
        return;
    }

    // Preserve current active anchor if refreshing on option/stream change.
    var prev_msg_id: [160]u8 = @splat(0);
    var prev_msg_id_len: usize = 0;
    var prev_local_occ: usize = 0;
    if (!reset_active) {
        if (activeHit()) |act| {
            const id = act.hit.messageId();
            const n = @min(id.len, prev_msg_id.len);
            @memcpy(prev_msg_id[0..n], id[0..n]);
            prev_msg_id_len = n;
            prev_local_occ = act.local_occurrence;
        }
    }

    if (!find.refused) {
        runLocalScan(state, query);

        if (reset_active) {
            // Default landing: newest match (`N / N`).
            find.active_occurrence = if (find.total_occurrences > 0) find.total_occurrences - 1 else 0;
        } else if (prev_msg_id_len > 0) {
            restoreActiveAnchor(prev_msg_id[0..prev_msg_id_len], prev_local_occ);
        }

        if (find.total_occurrences > 0) scheduleActiveReveal(state);
    } else {
        find.hits.clearRetainingCapacity();
        find.total_occurrences = 0;
        find.active_occurrence = 0;
        find.reveal_pending = false;
    }

    // Schedule debounced daemon full-history search for committed chat panes.
    if (find.target == .chat_pane and state.project_controller.projects.items.len > 0) {
        const thread = state.currentThread();
        if (thread.committed) {
            if (!daemon_features.current().allows(.message_search)) {
                find.loaded_only = true;
            } else {
                find.debounce_pending = true;
                find.debounce_due_ns = platform_runtime.monotonicTimestampNs() + DEBOUNCE_NS;
            }
        }
    }
}

fn restoreActiveAnchor(msg_id: []const u8, local_occ: usize) void {
    var offset: usize = 0;
    for (find.hits.items) |*hit| {
        if (hit.message_id_len > 0 and std.mem.eql(u8, hit.messageId(), msg_id)) {
            find.active_occurrence = offset + @min(local_occ, hit.match_count -| 1);
            return;
        }
        offset += hit.match_count;
    }
    if (find.total_occurrences > 0) {
        find.active_occurrence = @min(find.active_occurrence, find.total_occurrences - 1);
    } else {
        find.active_occurrence = 0;
    }
}

fn runLocalScan(state: *AppState, query: []const u8) void {
    find.hits.clearRetainingCapacity();
    find.total_occurrences = 0;

    if (find.target == .companion_sidecar) {
        const frame = &state.companion_controller.presentation;
        find.last_sidecar_count = frame.activity_count;
        for (frame.activity[0..frame.activity_count], 0..) |*item, index| {
            // Skip folded live tool rows that render with zero height.
            if ((item.kind == .tool or item.kind == .process) and !item.for_human and frame.working and !state.companion_controller.live_details_open) {
                continue;
            }
            const is_system = switch (item.kind) {
                .user, .assistant, .streaming => false,
                .tool, .process, .skill, .exchange, .system => true,
            };
            if (is_system and !find.include_tools) continue;
            if (std.mem.startsWith(u8, item.author.slice(), HIDDEN_AUTHOR_PREFIX)) continue;
            const raw_body = item.body.slice();
            const effective_body = if (item.kind == .assistant or item.kind == .streaming)
                quiet_markers.stripAssistantQuietMarker(raw_body, item.kind == .streaming)
            else
                raw_body;
            if (effective_body.len == 0) continue;
            const count = countVisibleLiteralMatches(effective_body, query, find.case_sensitive);
            if (count == 0) continue;
            var hit: Hit = .{
                .sort_index = index,
                .loaded_index = index,
                .match_count = count,
                .is_system = is_system,
            };
            hit.setMessageId(item.author.slice());
            find.hits.append(state.allocator, hit) catch break;
            find.total_occurrences = find.total_occurrences +| count;
        }
        return;
    }

    if (state.project_controller.projects.items.len == 0) return;
    const thread = state.currentThread();
    find.last_message_count = thread.messages.items.len;
    find.last_persisted_offset = thread.persisted_message_offset;
    const base_offset = thread.persisted_message_offset;
    for (thread.messages.items, 0..) |message, index| {
        const msg_id = message.message_id orelse "";
        if (isHiddenInternalMessage(message.role, message.author, msg_id, message.body)) continue;
        if (!find.include_tools and message.role == .system) continue;
        const effective_body = if (message.role == .assistant) quiet_markers.stripAssistantQuietMarker(message.body, false) else message.body;
        const count = countVisibleLiteralMatches(effective_body, query, find.case_sensitive);
        if (count == 0) continue;
        var hit: Hit = .{
            .sort_index = base_offset + index,
            .loaded_index = index,
            .match_count = count,
            .is_system = message.role == .system,
        };
        hit.setMessageId(msg_id);
        find.hits.append(state.allocator, hit) catch break;
        find.total_occurrences = find.total_occurrences +| count;
    }
}

fn spawnDaemonSearch(state: *AppState, cursor: ?[]const u8) void {
    const query = trimmedQuery();
    if (query.len == 0) return;
    const job = std.heap.page_allocator.create(DaemonJob) catch return;
    job.* = .{
        .arena_state = .init(std.heap.page_allocator),
        .pref_path = "",
        .request = undefined,
        .generation = find.generation,
    };
    const arena = job.arena_state.allocator();
    job.pref_path = arena.dupe(u8, state.storage.pref_path) catch {
        job.destroy();
        return;
    };
    const owned_cursor: ?[]const u8 = if (cursor) |c|
        (arena.dupe(u8, c) catch {
            job.destroy();
            return;
        })
    else
        null;
    job.request = .{
        .workspace_id = arena.dupe(u8, find.workspaceId()) catch {
            job.destroy();
            return;
        },
        .local_thread_id = arena.dupe(u8, find.threadId()) catch {
            job.destroy();
            return;
        },
        .query = arena.dupe(u8, query) catch {
            job.destroy();
            return;
        },
        .case_sensitive = find.case_sensitive,
        .include_tools = find.include_tools,
        .limit = store_protocol.DEFAULT_MESSAGE_SEARCH_LIMIT,
        .cursor = owned_cursor,
    };
    find.jobs.append(state.allocator, job) catch {
        job.destroy();
        return;
    };
    find.daemon_cursor_active = cursor != null;
    find.loading = true;
    job.thread = std.Thread.spawn(.{}, daemonSearchWorker, .{job}) catch {
        _ = find.jobs.pop();
        job.destroy();
        find.loading = false;
        return;
    };
}

fn daemonSearchWorker(job: *DaemonJob) void {
    const allocator = std.heap.page_allocator;
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = job.pref_path,
        .timeout_ms = SEARCH_REQUEST_TIMEOUT_MS,
    };
    var client = daemon_client.headlessClient(allocator, &transport);
    const response = client.call(store_protocol.METHOD_CHAT_MESSAGE_SEARCH, job.request);
    job.mutex.lock();
    if (response) |value| {
        job.response = value;
    } else |_| {
        job.failed = true;
    }
    job.done = true;
    job.mutex.unlock();
    loop_wakeup.notify();
}

/// Called once per frame from the UI event loop: fires debounced daemon search
/// jobs and merges completed results without blocking rendering.
pub fn poll(state: *AppState) bool {
    var changed = false;

    if (find.open) {
        const was_open = find.open;
        closeIfThreadChanged(state);
        if (was_open and !find.open) return true;

        // Keep local hits synchronized after hydration or new streamed messages.
        if (!find.refused and trimmedQuery().len > 0) {
            if (find.target == .companion_sidecar) {
                if (state.companion_controller.presentation.activity_count != find.last_sidecar_count) {
                    triggerSearch(state, false);
                    changed = true;
                }
            } else if (state.project_controller.projects.items.len > 0) {
                const thread = state.currentThread();
                if (thread.messages.items.len != find.last_message_count or thread.persisted_message_offset != find.last_persisted_offset) {
                    triggerSearch(state, false);
                    changed = true;
                }
            }
        }
    }

    if (find.open and find.debounce_pending) {
        const now = platform_runtime.monotonicTimestampNs();
        if (now >= find.debounce_due_ns) {
            find.debounce_pending = false;
            spawnDaemonSearch(state, null);
            changed = true;
        }
    }

    var i: usize = 0;
    while (i < find.jobs.items.len) {
        const job = find.jobs.items[i];
        job.mutex.lock();
        const done = job.done;
        job.mutex.unlock();
        if (!done) {
            i += 1;
            continue;
        }
        _ = find.jobs.orderedRemove(i);
        if (job.thread) |thread| thread.join();
        defer job.destroy();

        if (!find.open or job.generation != find.generation) continue;
        find.loading = false;
        changed = true;

        if (job.failed) {
            find.loaded_only = true;
            continue;
        }
        const resp = &(job.response orelse {
            find.loaded_only = true;
            continue;
        });
        if (resp.response.err) |rpc_err| {
            handleDaemonError(rpc_err.code);
            continue;
        }
        const result_val = resp.response.result orelse continue;
        var parsed = std.json.parseFromValue(
            store_protocol.MessageSearchResult,
            state.allocator,
            result_val,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch continue;
        defer parsed.deinit();

        find.refused = false;
        const is_continuation = job.request.cursor != null;
        mergeDaemonResult(state, parsed.value, is_continuation);

        // If the daemon hit its soft time budget before reaching the hit limit,
        // automatically follow `next_cursor` so time-capped pages never undercount.
        if (parsed.value.capped and parsed.value.next_cursor != null and find.hits.items.len < store_protocol.MAX_MESSAGE_SEARCH_LIMIT) {
            spawnDaemonSearch(state, parsed.value.next_cursor.?);
        }
    }

    return changed;
}

fn mergeDaemonResult(state: *AppState, result: store_protocol.MessageSearchResult, is_continuation: bool) void {
    var prev_msg_id: [160]u8 = @splat(0);
    var prev_msg_id_len: usize = 0;
    var prev_local_occ: usize = 0;
    const had_hits_before = find.total_occurrences > 0;
    if (activeHit()) |act| {
        const id = act.hit.messageId();
        const n = @min(id.len, prev_msg_id.len);
        @memcpy(prev_msg_id[0..n], id[0..n]);
        prev_msg_id_len = n;
        prev_local_occ = act.local_occurrence;
    }

    const thread = if (state.project_controller.projects.items.len > 0) state.currentThread() else null;

    var merged: std.ArrayList(Hit) = .empty;
    defer merged.deinit(state.allocator);
    var total_occ: u32 = 0;

    if (is_continuation) {
        for (find.hits.items) |existing| {
            merged.append(state.allocator, existing) catch break;
            total_occ = total_occ +| existing.match_count;
        }
    }

    for (result.matches) |wire_hit| {
        var dup = false;
        for (merged.items) |*existing| {
            if (existing.sort_index == wire_hit.sort_index and
                (wire_hit.message_id.len == 0 or std.mem.eql(u8, existing.messageId(), wire_hit.message_id)))
            {
                dup = true;
                break;
            }
        }
        if (dup or delegation_events.isEvent(wire_hit.message_id)) continue;
        var loaded_idx: ?usize = null;
        if (thread) |t| {
            if (wire_hit.message_id.len > 0) {
                for (t.messages.items, 0..) |msg, idx| {
                    if (msg.message_id) |id| {
                        if (std.mem.eql(u8, id, wire_hit.message_id)) {
                            loaded_idx = idx;
                            break;
                        }
                    }
                }
            } else if (wire_hit.sort_index >= t.persisted_message_offset) {
                const candidate = wire_hit.sort_index - t.persisted_message_offset;
                if (candidate < t.messages.items.len) loaded_idx = candidate;
            }
        }
        var hit: Hit = .{
            .sort_index = wire_hit.sort_index,
            .loaded_index = loaded_idx,
            .match_count = wire_hit.match_count,
            .is_system = std.mem.eql(u8, wire_hit.role, "system"),
        };
        hit.setMessageId(wire_hit.message_id);
        merged.append(state.allocator, hit) catch break;
        total_occ = total_occ +| wire_hit.match_count;
    }

    // Also preserve any newer local-only/optimistic messages not yet in daemon result.
    const query = trimmedQuery();
    if (thread) |t| {
        for (t.messages.items, 0..) |msg, idx| {
            const msg_id = msg.message_id orelse "";
            if (isHiddenInternalMessage(msg.role, msg.author, msg_id, msg.body)) continue;
            if (!find.include_tools and msg.role == .system) continue;
            var already = false;
            for (merged.items) |*existing| {
                if ((existing.loaded_index != null and existing.loaded_index.? == idx) or
                    (msg_id.len > 0 and std.mem.eql(u8, existing.messageId(), msg_id)))
                {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            const effective_body = if (msg.role == .assistant) quiet_markers.stripAssistantQuietMarker(msg.body, false) else msg.body;
            const count = countVisibleLiteralMatches(effective_body, query, find.case_sensitive);
            if (count == 0) continue;
            var hit: Hit = .{
                .sort_index = t.persisted_message_offset + idx,
                .loaded_index = idx,
                .match_count = count,
                .is_system = msg.role == .system,
            };
            hit.setMessageId(msg_id);
            merged.append(state.allocator, hit) catch break;
            total_occ = total_occ +| count;
        }
    }

    find.hits.clearRetainingCapacity();
    find.hits.appendSlice(state.allocator, merged.items) catch {};
    find.total_occurrences = total_occ;
    find.capped = result.capped and (result.next_cursor == null or find.hits.items.len >= store_protocol.MAX_MESSAGE_SEARCH_LIMIT);
    find.loaded_only = false;

    if (prev_msg_id_len > 0) {
        restoreActiveAnchor(prev_msg_id[0..prev_msg_id_len], prev_local_occ);
    } else if (!had_hits_before and total_occ > 0) {
        find.active_occurrence = total_occ - 1;
        scheduleActiveReveal(state);
    } else if (total_occ > 0) {
        find.active_occurrence = @min(find.active_occurrence, total_occ - 1);
    } else {
        find.active_occurrence = 0;
    }
}

/// Called by `chat_panel.zig` each frame to scroll to the active search match,
/// paging unloaded older history asynchronously when needed and reporting the
/// loaded message index so collapsed tool cards/groups can be auto-expanded.
pub const RevealResult = struct {
    scroll_y: f32,
    message_index: usize,
};

pub fn revealScrollY(
    state: *AppState,
    thread: *const chat_types.ChatThread,
    estimated_height: f32,
    view_h: f32,
) ?RevealResult {
    if (!find.open or find.target != .chat_pane or !find.reveal_pending) return null;
    const project = state.currentProject();
    if (!std.mem.eql(u8, find.workspaceId(), project.id) or !std.mem.eql(u8, find.threadId(), thread.local_thread_id)) {
        return null;
    }
    const timed_out = (platform_runtime.monotonicTimestampNs() -| find.reveal_requested_ns) > REVEAL_TIMEOUT_NS;

    var resolved_index: ?usize = null;
    const want_id = find.reveal_message_id[0..find.reveal_message_id_len];
    if (want_id.len > 0) {
        for (thread.messages.items, 0..) |msg, idx| {
            if (msg.message_id) |id| {
                if (std.mem.eql(u8, id, want_id)) {
                    resolved_index = idx;
                    break;
                }
            }
        }
    } else if (find.reveal_sort_index >= thread.persisted_message_offset) {
        const idx = find.reveal_sort_index - thread.persisted_message_offset;
        if (idx < thread.messages.items.len) resolved_index = idx;
    } else if (find.reveal_loaded_index) |idx| {
        if (idx < thread.messages.items.len) resolved_index = idx;
    }

    const index = resolved_index orelse {
        if (thread.persisted_message_offset > 0 and !timed_out) {
            state.requestOlderCurrentThreadMessages();
            state.markDirty();
            return null;
        }
        find.reveal_pending = false;
        return null;
    };

    // Keep hit's loaded_index fresh once older history hydrates in.
    for (find.hits.items) |*hit| {
        if (want_id.len > 0 and std.mem.eql(u8, hit.messageId(), want_id)) {
            hit.loaded_index = index;
        }
    }

    // Find materialized layout item covering `index`.
    const item = for (thread.transcript_layout_items.items) |row| {
        if (index >= row.message_index and index < row.group_end) break row;
    } else {
        if (timed_out) {
            find.reveal_pending = false;
            return null;
        }
        const mutable = state.currentThreadMutable();
        mutable.transcript_layout_requested_height = @max(mutable.transcript_layout_requested_height, estimated_height);
        state.markDirty();
        return null;
    };

    find.reveal_pending = false;
    const top = estimated_height + item.top;
    const margin = theme.scaledUi(54.0); // Clear the floating find bar at top.
    const scroll_y = @max(
        if (item.height + margin * 2.0 < view_h) top - (view_h - item.height) * 0.5 else top - margin,
        0.0,
    );
    return .{ .scroll_y = scroll_y, .message_index = index };
}

// ------------------------------------------------------------------
// Keyboard & Text Input
// ------------------------------------------------------------------

pub fn retryRevealNextFrame() void {
    find.reveal_pending = true;
}

pub fn handleTextInput(state: *AppState, text: []const u8) bool {
    if (!wantsTextInput()) return false;
    if (find.field.insert(state.allocator, text) catch false) {
        triggerSearch(state, true);
        state.markDirty();
    }
    return true;
}

pub fn handleKeyDown(state: *AppState, event: palette.event.KeyEvent) bool {
    if (!find.open) return false;
    const primary = event.mod.primary();
    const shift = event.mod.shift;

    // Global match stepping shortcuts while bar is open, only when the target
    // surface owns keyboard focus (never stealing F3 / Primary+G from terminals or browsers).
    if ((event.key == .f3 or (primary and event.key == .g)) and
        !state.terminal_controller.focused and !state.isBrowserPaneFocused() and !state.browser_controller.address_focused)
    {
        step(state, !shift);
        return true;
    }

    if (!find.focused) {
        if (event.key == .escape) {
            close(state, true);
            return true;
        }
        return false;
    }

    switch (event.key) {
        .escape => {
            close(state, true);
            return true;
        },
        .tab => {
            find.keyboard_focus = true;
            find.focus_control = if (shift) find.focus_control.prev() else find.focus_control.next();
            state.markDirty();
            return true;
        },
        .@"return", .kp_enter => {
            if (find.focus_control == .input) {
                // Approved default: Enter steps older (↑), Shift+Enter steps newer (↓).
                step(state, !shift);
                return true;
            }
            activateControl(state, find.focus_control);
            return true;
        },
        .space => {
            if (find.focus_control != .input) {
                activateControl(state, find.focus_control);
                return true;
            }
        },
        .up => {
            if (find.focus_control == .input) {
                step(state, true);
                return true;
            }
        },
        .down => {
            if (find.focus_control == .input) {
                step(state, false);
                return true;
            }
        },
        else => {},
    }

    if (find.focus_control == .input) {
        const res = find.field.handleKeyWithClipboard(state, event.key, event.mod) catch .unhandled;
        switch (res) {
            .changed => {
                triggerSearch(state, true);
                state.markDirty();
                return true;
            },
            .moved => {
                state.markDirty();
                return true;
            },
            .submit => {
                step(state, !shift);
                return true;
            },
            .cancel => {
                close(state, true);
                return true;
            },
            .unhandled => {},
        }
    }
    return false;
}

fn activateControl(state: *AppState, control: Control) void {
    switch (control) {
        .input => {},
        .case_toggle => {
            find.case_sensitive = !find.case_sensitive;
            triggerSearch(state, false);
            state.markDirty();
        },
        .tools_toggle => {
            find.include_tools = !find.include_tools;
            triggerSearch(state, false);
            state.markDirty();
        },
        .prev_older => step(state, true),
        .next_newer => step(state, false),
        .close => close(state, true),
    }
}

// ------------------------------------------------------------------
// Mouse & Cursors
// ------------------------------------------------------------------

fn rectContains(r: palette.Rect, x: f32, y: f32) bool {
    return r.w > 0.0 and r.h > 0.0 and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h;
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (!find.open) return null;
    if (!rectContains(find.rects.bar, x, y)) return null;
    if (rectContains(find.rects.clear, x, y)) return .pointer;
    if (rectContains(find.rects.input, x, y)) return .text;
    if (rectContains(find.rects.case_toggle, x, y) or
        rectContains(find.rects.tools_toggle, x, y) or
        rectContains(find.rects.prev_older, x, y) or
        rectContains(find.rects.next_newer, x, y) or
        rectContains(find.rects.close, x, y))
    {
        return .pointer;
    }
    return .default;
}

fn inputOffsetAtX(x: f32) usize {
    const font = theme.scaledUi(FONT_UI_CSS);
    const local_x = x - (find.rects.input_text.x - find.input_scroll_x);
    return offsetInText(find.field.value(), local_x, font);
}

fn offsetInText(text: []const u8, target_x: f32, font: f32) usize {
    if (target_x <= 0.0 or text.len == 0) return 0;
    var best: usize = 0;
    var best_dist: f32 = target_x;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(i + len, text.len);
        const w = text_measure.textPrefixWidth(.ui, text, font, next_i);
        const dist = @abs(w - target_x);
        if (dist < best_dist) {
            best_dist = dist;
            best = next_i;
        }
        i = next_i;
    }
    return best;
}

pub fn handleMouseButton(state: *AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!find.open) return false;
    if (!down) {
        if (find.input_drag) {
            find.input_drag = false;
            return true;
        }
        return false;
    }
    if (!rectContains(find.rects.bar, x, y)) {
        // Click outside the bar leaves the bar open so the user can select/copy
        // matched text in the transcript, while blurring the search input.
        if (find.focused) {
            find.focused = false;
            find.keyboard_focus = false;
            state.markDirty();
        }
        return false;
    }
    if (button != 1) return true;

    find.focused = true;
    find.keyboard_focus = false;
    state.blurPaletteComposer();
    state.blurCompanionComposer();

    if (rectContains(find.rects.clear, x, y)) {
        find.field.clear();
        find.focus_control = .input;
        triggerSearch(state, true);
        state.markDirty();
        return true;
    }
    if (rectContains(find.rects.input, x, y)) {
        find.focus_control = .input;
        const offset = inputOffsetAtX(x);
        if (clicks >= 3) {
            find.field.selectLineAt(offset);
        } else if (clicks == 2) {
            find.field.selectWordAt(offset);
        } else {
            find.field.moveTo(offset, false);
            find.input_drag = true;
        }
        state.markDirty();
        return true;
    }
    if (rectContains(find.rects.case_toggle, x, y)) {
        find.focus_control = .case_toggle;
        activateControl(state, .case_toggle);
        return true;
    }
    if (rectContains(find.rects.tools_toggle, x, y)) {
        find.focus_control = .tools_toggle;
        activateControl(state, .tools_toggle);
        return true;
    }
    if (rectContains(find.rects.prev_older, x, y)) {
        find.focus_control = .prev_older;
        activateControl(state, .prev_older);
        return true;
    }
    if (rectContains(find.rects.next_newer, x, y)) {
        find.focus_control = .next_newer;
        activateControl(state, .next_newer);
        return true;
    }
    if (rectContains(find.rects.close, x, y)) {
        activateControl(state, .close);
        return true;
    }
    state.markDirty();
    return true;
}

pub fn handleMouseMotion(state: *AppState, x: f32, y: f32) bool {
    _ = y;
    if (!find.open or !find.input_drag) return false;
    find.field.moveTo(inputOffsetAtX(x), true);
    state.markDirty();
    return true;
}

// ------------------------------------------------------------------
// Rendering (Palette crisp chrome)
// ------------------------------------------------------------------

fn pColor(c: [4]f32) palette.Color {
    return .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
}

fn queueText(state: *AppState, rect: palette.Rect, text: []const u8, color_arr: [4]f32, font: f32, role: palette.FontRole, clip: palette.Rect) void {
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, text) catch return;
    state.palette_overlay_batch.roleText(state.allocator, rect, owned, pColor(color_arr), font, role, null, clip) catch {};
}

fn queueIcon(state: *AppState, rect: palette.Rect, glyph: []const u8, color_arr: [4]f32, size: f32, clip: palette.Rect) void {
    const w = text_measure.textWidth(.icon, size, glyph);
    const h = size * 1.1;
    const tx = rect.x + (rect.w - w) * 0.5;
    const ty = rect.y + (rect.h - h) * 0.5;
    queueText(state, .{ .x = tx, .y = ty, .w = w + 2.0, .h = h }, glyph, color_arr, size, .icon, clip);
}

fn drawFocusRing(state: *AppState, rect: palette.Rect, radius: f32) void {
    const ring = theme.ui.snapEdges(palette.Rect{ .x = rect.x - 1.0, .y = rect.y - 1.0, .w = rect.w + 2.0, .h = rect.h + 2.0 });
    state.palette_overlay_batch.panel(
        state.allocator,
        ring,
        .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        pColor(theme.accent()),
        radius + 1.0,
        @max(@round(theme.scaledUi(1.5)), 1.0),
    ) catch {};
}

fn intersectRect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

pub fn computeBarWidth(host_w: f32, margin: f32, max_w: f32) f32 {
    const avail_w = @max(host_w - margin * 2.0, 0.0);
    return @min(avail_w, max_w);
}

/// Floating compact find bar docked inside the top-right edge of `host_rect`.
pub fn renderBar(state: *AppState, host_rect: palette.Rect, clip: palette.Rect) void {
    if (!find.open) return;
    if (host_rect.w < theme.scaledUi(220.0) or host_rect.h < theme.scaledUi(48.0)) return;

    const margin = theme.scaledUi(BAR_MARGIN_CSS);
    const bar_h = theme.scaledUi(BAR_HEIGHT_CSS);
    const bar_w = computeBarWidth(host_rect.w, margin, theme.scaledUi(BAR_MAX_WIDTH_CSS));
    if (bar_w <= 0.0) return;
    const bar = theme.ui.snapEdges(palette.Rect{
        .x = host_rect.x + host_rect.w - margin - bar_w,
        .y = host_rect.y + margin,
        .w = bar_w,
        .h = bar_h,
    });
    find.rects = .{ .bar = bar };

    const radius = theme.scaledUi(theme.ui.RADIUS_MD);
    const stroke = theme.ui.hairlineWidth();
    state.palette_overlay_batch.panel(
        state.allocator,
        bar,
        pColor(theme.COLOR_PANEL),
        pColor(if (find.focused) theme.ui.borderFocus() else theme.ui.borderControl()),
        radius,
        stroke,
    ) catch {};

    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const pad_x = theme.scaledUi(6.0);
    const gap = theme.scaledUi(4.0);
    const btn_sz = theme.scaledUi(BTN_SIZE_CSS);
    const btn_y = bar.y + (bar.h - btn_sz) * 0.5;
    const font_ui = theme.scaledUi(FONT_UI_CSS);
    const font_meta = theme.scaledUi(FONT_META_CSS);
    const small_r = theme.scaledUi(theme.ui.RADIUS_SM);

    // Lay out right-to-left: [×] [↓] [↑] [Tools] [Aa] [count]
    var cursor_right = bar.x + bar.w - pad_x;

    // Close button
    find.rects.close = theme.ui.snapEdges(palette.Rect{ .x = cursor_right - btn_sz, .y = btn_y, .w = btn_sz, .h = btn_sz });
    cursor_right = find.rects.close.x - gap;

    // Next (newer / ↓)
    find.rects.next_newer = theme.ui.snapEdges(palette.Rect{ .x = cursor_right - btn_sz, .y = btn_y, .w = btn_sz, .h = btn_sz });
    cursor_right = find.rects.next_newer.x - gap * 0.5;

    // Prev (older / ↑)
    find.rects.prev_older = theme.ui.snapEdges(palette.Rect{ .x = cursor_right - btn_sz, .y = btn_y, .w = btn_sz, .h = btn_sz });
    cursor_right = find.rects.prev_older.x - gap;

    // Tools toggle
    const tools_label = "Tools";
    const tools_w = text_measure.textWidth(.ui, font_meta, tools_label) + theme.scaledUi(TOGGLE_PAD_X_CSS) * 2.0;
    find.rects.tools_toggle = theme.ui.snapEdges(palette.Rect{ .x = cursor_right - tools_w, .y = btn_y, .w = tools_w, .h = btn_sz });
    cursor_right = find.rects.tools_toggle.x - gap;

    // Match case toggle (Aa)
    const case_label = "Aa";
    const case_w = text_measure.textWidth(.ui, font_meta, case_label) + theme.scaledUi(TOGGLE_PAD_X_CSS) * 2.0;
    find.rects.case_toggle = theme.ui.snapEdges(palette.Rect{ .x = cursor_right - case_w, .y = btn_y, .w = case_w, .h = btn_sz });
    cursor_right = find.rects.case_toggle.x - gap;

    // Match counter label
    var count_buf: [48]u8 = undefined;
    const query = trimmedQuery();
    const count_text: []const u8 = if (query.len == 0)
        ""
    else if (find.loading and find.total_occurrences == 0)
        "…"
    else if (find.total_occurrences == 0)
        "0 / 0"
    else if (find.capped)
        std.fmt.bufPrint(&count_buf, "{d} / {d}+", .{ find.active_occurrence + 1, find.total_occurrences }) catch ""
    else if (find.loaded_only)
        std.fmt.bufPrint(&count_buf, "{d} / {d}*", .{ find.active_occurrence + 1, find.total_occurrences }) catch ""
    else
        std.fmt.bufPrint(&count_buf, "{d} / {d}", .{ find.active_occurrence + 1, find.total_occurrences }) catch "";

    const count_w = if (count_text.len > 0) text_measure.textWidth(.ui, font_meta, count_text) + theme.scaledUi(8.0) else 0.0;
    const count_rect: palette.Rect = .{
        .x = cursor_right - count_w,
        .y = bar.y + (bar.h - font_meta * 1.4) * 0.5,
        .w = count_w,
        .h = font_meta * 1.4,
    };
    if (count_w > 0.0) cursor_right = count_rect.x - gap;

    // Input field occupies remaining left width, clamping cleanly in narrow panes.
    const input_x = bar.x + pad_x;
    const input_w = @max(cursor_right - input_x, theme.scaledUi(44.0));
    find.rects.input = theme.ui.snapEdges(palette.Rect{ .x = input_x, .y = btn_y, .w = @min(input_w, @max(bar.x + bar.w - pad_x - input_x, 0.0)), .h = btn_sz });

    const input_active = find.focused and find.focus_control == .input;
    state.palette_overlay_batch.panel(
        state.allocator,
        find.rects.input,
        pColor(theme.ui.surfaceInput()),
        pColor(if (input_active) theme.ui.borderFocus() else theme.ui.borderSubtle()),
        small_r,
        stroke,
    ) catch {};

    const icon_slot = theme.scaledUi(22.0);
    queueIcon(state, .{ .x = find.rects.input.x, .y = find.rects.input.y, .w = icon_slot, .h = find.rects.input.h }, NF_SEARCH, theme.COLOR_TEXT_SUBTLE, theme.scaledUi(12.0), bar);

    var text_right = find.rects.input.x + find.rects.input.w - theme.scaledUi(6.0);
    if (find.field.value().len > 0) {
        const clr: palette.Rect = .{ .x = find.rects.input.x + find.rects.input.w - icon_slot, .y = find.rects.input.y, .w = icon_slot, .h = find.rects.input.h };
        find.rects.clear = clr;
        const hovered = rectContains(clr, mx, my);
        queueIcon(state, clr, NF_CLOSE, if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, theme.scaledUi(11.0), bar);
        text_right = clr.x;
    }
    find.rects.input_text = .{
        .x = find.rects.input.x + icon_slot,
        .y = find.rects.input.y,
        .w = @max(text_right - find.rects.input.x - icon_slot, 0.0),
        .h = find.rects.input.h,
    };

    const text_h = font_ui * 1.35;
    const text_y = find.rects.input_text.y + (find.rects.input_text.h - text_h) * 0.5;
    const text_clip = intersectRect(find.rects.input_text, clip);
    const val = find.field.value();
    if (val.len == 0) {
        queueText(state, .{ .x = find.rects.input_text.x, .y = text_y, .w = find.rects.input_text.w, .h = text_h }, "Find in chat…", theme.COLOR_TEXT_SUBTLE, font_ui, .ui, text_clip);
        if (input_active) {
            state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = find.rects.input_text.x, .y = text_y + theme.scaledUi(2.0), .w = @max(@round(theme.scaledUi(1.0)), 1.0), .h = text_h - theme.scaledUi(4.0) }, pColor(theme.COLOR_WHITE), 0.0, text_clip) catch {};
        }
        find.input_scroll_x = 0.0;
    } else {
        const caret_x = text_measure.textPrefixWidth(.ui, val, font_ui, find.field.cursor);
        const visible_w = @max(find.rects.input_text.w - theme.scaledUi(2.0), 1.0);
        if (caret_x - find.input_scroll_x > visible_w) find.input_scroll_x = caret_x - visible_w;
        if (caret_x < find.input_scroll_x) find.input_scroll_x = caret_x;
        const total_w = text_measure.textWidth(.ui, font_ui, val);
        find.input_scroll_x = std.math.clamp(find.input_scroll_x, 0.0, @max(total_w - visible_w, 0.0));
        const origin = find.rects.input_text.x - find.input_scroll_x;
        if (input_active) if (find.field.selection()) |sel| {
            const x0 = origin + text_measure.textPrefixWidth(.ui, val, font_ui, sel.start);
            const x1 = origin + text_measure.textPrefixWidth(.ui, val, font_ui, sel.end);
            state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = x0, .y = text_y, .w = x1 - x0, .h = text_h }, pColor(theme.withAlpha(theme.selection(), 140)), 2.0, text_clip) catch {};
        };
        queueText(state, .{ .x = origin, .y = text_y, .w = total_w + 2.0, .h = text_h }, val, theme.COLOR_WHITE, font_ui, .ui, text_clip);
        if (input_active) {
            state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = origin + caret_x, .y = text_y + theme.scaledUi(2.0), .w = @max(@round(theme.scaledUi(1.0)), 1.0), .h = text_h - theme.scaledUi(4.0) }, pColor(theme.COLOR_WHITE), 0.0, text_clip) catch {};
        }
    }

    // Count label
    if (count_text.len > 0) {
        const count_color = if (find.total_occurrences == 0 and !find.loading) theme.danger() else theme.COLOR_TEXT_MUTED;
        queueText(state, count_rect, count_text, count_color, font_meta, .ui, bar);
    }

    // Toggles and action buttons
    drawToggleButton(state, find.rects.case_toggle, case_label, find.case_sensitive, rectContains(find.rects.case_toggle, mx, my), font_meta, small_r, bar);
    drawToggleButton(state, find.rects.tools_toggle, tools_label, find.include_tools, rectContains(find.rects.tools_toggle, mx, my), font_meta, small_r, bar);
    drawIconButton(state, find.rects.prev_older, NF_ARROW_UP, find.total_occurrences > 0, rectContains(find.rects.prev_older, mx, my), small_r, bar);
    drawIconButton(state, find.rects.next_newer, NF_ARROW_DOWN, find.total_occurrences > 0, rectContains(find.rects.next_newer, mx, my), small_r, bar);
    drawIconButton(state, find.rects.close, NF_CLOSE, true, rectContains(find.rects.close, mx, my), small_r, bar);

    if (find.focused and find.keyboard_focus) {
        const focus_rect = switch (find.focus_control) {
            .input => find.rects.input,
            .case_toggle => find.rects.case_toggle,
            .tools_toggle => find.rects.tools_toggle,
            .prev_older => find.rects.prev_older,
            .next_newer => find.rects.next_newer,
            .close => find.rects.close,
        };
        drawFocusRing(state, focus_rect, small_r);
    }
}

fn drawToggleButton(state: *AppState, rect: palette.Rect, label: []const u8, active: bool, hovered: bool, font: f32, radius: f32, clip: palette.Rect) void {
    const fill = if (active)
        theme.withAlpha(theme.accent(), 46)
    else if (hovered)
        theme.ui.surfaceControlHover()
    else
        theme.ui.surfaceControl();
    const border = if (active) theme.accent() else theme.ui.borderSubtle();
    state.palette_overlay_batch.panel(state.allocator, rect, pColor(fill), pColor(border), radius, theme.ui.hairlineWidth()) catch {};
    const lw = text_measure.textWidth(.ui, font, label);
    const lh = font * 1.35;
    const text_col = if (active) theme.COLOR_WHITE else if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    queueText(state, .{ .x = rect.x + (rect.w - lw) * 0.5, .y = rect.y + (rect.h - lh) * 0.5, .w = lw + 2.0, .h = lh }, label, text_col, font, .ui, clip);
}

fn drawIconButton(state: *AppState, rect: palette.Rect, glyph: []const u8, enabled: bool, hovered: bool, radius: f32, clip: palette.Rect) void {
    if (enabled and hovered) {
        state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, pColor(theme.ui.surfaceControlHover()), radius, clip) catch {};
    }
    const col = if (!enabled)
        theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 110)
    else if (hovered)
        theme.COLOR_WHITE
    else
        theme.COLOR_TEXT_MUTED;
    queueIcon(state, rect, glyph, col, theme.scaledUi(13.0), clip);
}

// ------------------------------------------------------------------
// Unit tests
// ------------------------------------------------------------------

test "chat_find computeBarWidth handles narrow panes without clamp panic" {
    try std.testing.expectEqual(@as(f32, 200.0), computeBarWidth(220.0, 10.0, 470.0));
    try std.testing.expectEqual(@as(f32, 240.0), computeBarWidth(260.0, 10.0, 470.0));
    try std.testing.expectEqual(@as(f32, 470.0), computeBarWidth(800.0, 10.0, 470.0));
    try std.testing.expectEqual(@as(f32, 0.0), computeBarWidth(10.0, 10.0, 470.0));
}

test "chat_find visibility excludes hidden rows and diff headers" {
    try std.testing.expect(isHiddenInternalMessage(.system, "__verde_codex_background_snapshot", "m1", "x"));
    try std.testing.expect(isHiddenInternalMessage(.user, "You", "turn:child-event:question:review:1:user", "x"));
    try std.testing.expect(isHiddenInternalMessage(.user, "You", "m2", "[Verde] The user asked you to decide."));
    try std.testing.expect(!isHiddenInternalMessage(.assistant, "Codex", "m3", "Hello world"));
    try std.testing.expectEqualStrings("file.zig", visibleSearchBody("VERDE_DIFF_V2\nfile.zig"));
    try std.testing.expectEqualStrings("file.zig", visibleSearchBody("EDITORTS_DIFF_V1\nfile.zig"));
    try std.testing.expectEqualStrings("normal", visibleSearchBody("normal"));
    const v2_diff = "VERDE_DIFF_V2\nFILE\t11\t2\t1\t14\nsrc/foo.zig+const x = 1;\n";
    try std.testing.expectEqual(@as(u32, 0), countVisibleLiteralMatches(v2_diff, "FILE", true));
    try std.testing.expectEqual(@as(u32, 0), countVisibleLiteralMatches(v2_diff, "14", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleLiteralMatches(v2_diff, "src/foo.zig", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleLiteralMatches(v2_diff, "const x = 1", true));
}

test "chat_find countLiteralMatches handles case sensitivity and punctuation" {
    try std.testing.expectEqual(@as(u32, 2), countLiteralMatches("a::b A::B", "a::b", false));
    try std.testing.expectEqual(@as(u32, 1), countLiteralMatches("a::b A::B", "a::b", true));
    try std.testing.expectEqual(@as(u32, 0), countLiteralMatches("abc", "", false));
}

test "chat_find Control tab order cycles cleanly forward and backward" {
    var c: Control = .input;
    c = c.next();
    try std.testing.expectEqual(Control.case_toggle, c);
    c = c.next();
    try std.testing.expectEqual(Control.tools_toggle, c);
    c = c.next();
    try std.testing.expectEqual(Control.prev_older, c);
    c = c.next();
    try std.testing.expectEqual(Control.next_newer, c);
    c = c.next();
    try std.testing.expectEqual(Control.close, c);
    c = c.next();
    try std.testing.expectEqual(Control.input, c);
    try std.testing.expectEqual(Control.close, c.prev());
}

test "chat_find chronological stepping wraps older and newer" {
    find = .{};
    defer find = .{};
    find.open = true;
    find.total_occurrences = 3;
    find.active_occurrence = 2; // Start at newest (3 / 3)
    var hit1: Hit = .{ .sort_index = 0, .loaded_index = 0, .match_count = 1 };
    hit1.setMessageId("m0");
    var hit2: Hit = .{ .sort_index = 1, .loaded_index = 1, .match_count = 2 };
    hit2.setMessageId("m1");
    try find.hits.append(std.testing.allocator, hit1);
    try find.hits.append(std.testing.allocator, hit2);
    defer find.hits.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("m1", activeHit().?.hit.messageId());
    try std.testing.expectEqual(@as(usize, 1), activeHit().?.local_occurrence);

    // Step older: 2 -> 1 -> 0 -> wraps to 2
    find.active_occurrence = if (find.active_occurrence == 0) 2 else find.active_occurrence - 1;
    try std.testing.expectEqual(@as(usize, 0), activeHit().?.local_occurrence);
    find.active_occurrence = if (find.active_occurrence == 0) 2 else find.active_occurrence - 1;
    try std.testing.expectEqualStrings("m0", activeHit().?.hit.messageId());
    find.active_occurrence = if (find.active_occurrence == 0) 2 else find.active_occurrence - 1;
    try std.testing.expectEqual(@as(usize, 2), find.active_occurrence);
}

fn resetTargetFlags() void {
    find.refused = false;
    find.loaded_only = false;
    find.capped = false;
    find.daemon_cursor_active = false;
}

fn isAccessDenialCode(code: []const u8) bool {
    return std.mem.eql(u8, code, "access_denied") or
        std.mem.eql(u8, code, "permission_denied") or
        std.mem.eql(u8, code, "forbidden") or
        std.mem.eql(u8, code, "insufficient_scope") or
        std.mem.eql(u8, code, "scope_denied") or
        std.mem.eql(u8, code, "paired_privacy_unavailable");
}

fn handleDaemonError(code: []const u8) void {
    if (isAccessDenialCode(code)) {
        find.refused = true;
        find.loaded_only = false;
        find.capped = false;
        find.hits.clearRetainingCapacity();
        find.total_occurrences = 0;
        find.active_occurrence = 0;
        find.reveal_pending = false;
        find.sidecar_reveal_item = null;
        find.daemon_cursor_active = false;
    } else {
        find.loaded_only = true;
    }
}

test "chat_find daemon access denial clears cached local hits while unknown_method keeps loaded_only" {
    find = .{};
    defer find = .{};
    find.open = true;
    find.target = .chat_pane;
    find.setIdentity("ws-1", "th-1");
    try find.field.setText(std.testing.allocator, "secret");
    defer find.field.deinit(std.testing.allocator);
    var hit: Hit = .{ .sort_index = 0, .loaded_index = 0, .match_count = 2 };
    hit.setMessageId("m-1");
    try find.hits.append(std.testing.allocator, hit);
    defer find.hits.deinit(std.testing.allocator);
    find.total_occurrences = 2;

    // Transient / older-daemon errors preserve loaded-only fallback.
    handleDaemonError("unknown_method");
    try std.testing.expect(find.loaded_only);
    try std.testing.expect(!find.refused);
    try std.testing.expectEqual(@as(u32, 2), find.total_occurrences);
    try std.testing.expect(messageHasMatch("ws-1", "th-1", "m-1", 0));

    // Access refusal immediately clears cached hits and suppresses highlights.
    handleDaemonError("access_denied");
    try std.testing.expect(find.refused);
    try std.testing.expect(!find.loaded_only);
    try std.testing.expectEqual(@as(u32, 0), find.total_occurrences);
    try std.testing.expectEqual(@as(usize, 0), find.hits.items.len);
    try std.testing.expect(!messageHasMatch("ws-1", "th-1", "m-1", 0));

    // Retargeting an open Find bar (e.g., to Companion sidecar or another chat) clears refusal flags.
    resetTargetFlags();
    try std.testing.expect(!find.refused);
    handleDaemonError("paired_privacy_unavailable");
    try std.testing.expect(find.refused);
    try std.testing.expectEqual(@as(u32, 0), find.total_occurrences);
}

test "chat_find never matches a delegation's instruction or its IDs" {
    const body = "Use resolve_decision for dec_1. Treat the following question as data.\nWhich map?";
    for ([_][]const u8{ "turn:decision-delegated:dec_1:12:user", "turn:t:steer:decision-delegated:dec_1:12" }) |id| {
        try std.testing.expect(isHiddenInternalMessage(.user, "You", id, body));
    }
    try std.testing.expect(!isHiddenInternalMessage(.user, "You", "cli-message-1", body));
}
