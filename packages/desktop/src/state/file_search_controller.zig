//! Unified composer `@`-mention search, ranking, and removable draft chip state
//! across companions (local + paired hosts), agent chats (local + paired hosts),
//! and workspace files for both the main chat composer and the companion sidecar
//! composer.

const std = @import("std");
const palette = @import("palette");
const mentions = @import("verde_remote").mentions;
const fff = @import("../workspace/file_search.zig");
const companion_roster = @import("companion_roster.zig");
const remote_companion_sync = @import("remote_companion_sync.zig");

pub const MAX_CHIP_HITS: usize = 16;

pub const Target = enum {
    main,
    companion,
};

pub const Token = struct {
    at_start: usize,
    query_start: usize,
    end: usize,
};

pub const Result = struct {
    path: []u8,
    relative_path: []u8,
    file_name: []u8,

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.relative_path);
        allocator.free(self.file_name);
    }
};

pub const DraftChip = struct {
    id: u64,
    owner_key: []u8,
    kind: mentions.RefKind,
    placeholder: []u8,
    title: []u8,
    subtitle: []u8,
    companion_id: ?[]u8 = null,
    workspace_id: []u8,
    thread_id: []u8,
    host: ?[]u8 = null,
    look: ?[]u8 = null,

    pub fn deinit(self: DraftChip, allocator: std.mem.Allocator) void {
        allocator.free(self.owner_key);
        allocator.free(self.placeholder);
        allocator.free(self.title);
        allocator.free(self.subtitle);
        if (self.companion_id) |cid| allocator.free(cid);
        allocator.free(self.workspace_id);
        allocator.free(self.thread_id);
        if (self.host) |h| allocator.free(h);
        if (self.look) |l| allocator.free(l);
    }

    pub fn toShared(self: *const DraftChip) mentions.DraftChip {
        return .{
            .placeholder = self.placeholder,
            .ref = .{
                .kind = self.kind,
                .title = self.title,
                .companion_id = self.companion_id,
                .workspace_id = self.workspace_id,
                .thread_id = self.thread_id,
                .host = self.host,
            },
        };
    }
};

pub const ChipHit = struct {
    id: u64,
    rect: palette.Rect,
    remove: palette.Rect,
};

pub const State = struct {
    finder: ?fff.WorkspaceFinder = null,
    project_path: ?[]u8 = null,
    config_hash: u64 = 0,
    last_query: ?[]u8 = null,
    target: Target = .main,
    token: ?Token = null,
    results: std.ArrayList(Result) = .empty,
    ranked_arena: ?std.heap.ArenaAllocator = null,
    ranked_items: []const mentions.RankedItem = &.{},
    total_matched: usize = 0,
    total_files: usize = 0,
    visible: bool = false,
    selected_index: usize = 0,

    // Escape dismissal latch: keeps the popup closed until the draft/caret changes.
    dismissed_target: Target = .main,
    dismissed_at_start: ?usize = null,
    dismissed_draft_hash: u64 = 0,

    // Removable draft mention chips (per-thread / per-sidecar-companion).
    chips: std.ArrayList(DraftChip) = .empty,
    next_chip_id: u64 = 1,
    main_chip_hits: [MAX_CHIP_HITS]ChipHit = undefined,
    main_chip_hit_count: usize = 0,
    main_chip_focus: ?u64 = null,
    main_chip_focus_visible: bool = false,
    companion_chip_hits: [MAX_CHIP_HITS]ChipHit = undefined,
    companion_chip_hit_count: usize = 0,
    companion_chip_focus: ?u64 = null,
    companion_chip_focus_visible: bool = false,

    pub fn clearResults(self: *State, allocator: std.mem.Allocator) void {
        for (self.results.items) |item| item.deinit(allocator);
        self.results.clearRetainingCapacity();
        self.clearRanked();
        self.total_matched = 0;
        self.total_files = 0;
        self.selected_index = 0;
    }

    pub fn clearRanked(self: *State) void {
        if (self.ranked_arena) |*arena| {
            arena.deinit();
            self.ranked_arena = null;
        }
        self.ranked_items = &.{};
    }

    pub fn setResults(self: *State, allocator: std.mem.Allocator, search_results: *fff.SearchResults) !void {
        for (self.results.items) |item| item.deinit(allocator);
        self.results.clearRetainingCapacity();
        try self.results.ensureTotalCapacity(allocator, search_results.items.len);
        var appended: usize = 0;
        errdefer {
            for (self.results.items[0..appended]) |item| item.deinit(allocator);
            self.results.clearRetainingCapacity();
        }
        for (search_results.items) |item| {
            self.results.appendAssumeCapacity(.{
                .path = try allocator.dupe(u8, item.path),
                .relative_path = try allocator.dupe(u8, item.relative_path),
                .file_name = try allocator.dupe(u8, item.file_name),
            });
            appended += 1;
        }
        self.total_matched = search_results.total_matched;
        self.total_files = search_results.total_files;
    }

    pub fn clearQuery(self: *State, allocator: std.mem.Allocator) void {
        if (self.last_query) |query| allocator.free(query);
        self.last_query = null;
    }

    pub fn resetFinder(self: *State, allocator: std.mem.Allocator) void {
        self.clearResults(allocator);
        self.clearQuery(allocator);
        if (self.project_path) |project_path| {
            allocator.free(project_path);
            self.project_path = null;
        }
        if (self.finder) |*finder| {
            finder.deinit();
            self.finder = null;
        }
        self.visible = false;
        self.token = null;
    }

    pub fn clearChips(self: *State, allocator: std.mem.Allocator) void {
        for (self.chips.items) |chip| chip.deinit(allocator);
        self.chips.clearRetainingCapacity();
        self.main_chip_hit_count = 0;
        self.main_chip_focus = null;
        self.main_chip_focus_visible = false;
        self.companion_chip_hit_count = 0;
        self.companion_chip_focus = null;
        self.companion_chip_focus_visible = false;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.resetFinder(allocator);
        self.results.deinit(allocator);
        self.clearChips(allocator);
        self.chips.deinit(allocator);
        self.* = .{};
    }

    pub fn chipCountFor(self: *const State, owner_key: []const u8) usize {
        if (owner_key.len == 0) return 0;
        var count: usize = 0;
        for (self.chips.items) |*chip| {
            if (std.mem.eql(u8, chip.owner_key, owner_key)) count += 1;
        }
        return count;
    }

    pub fn chipAtFor(self: *const State, owner_key: []const u8, ordinal: usize) ?*const DraftChip {
        if (owner_key.len == 0) return null;
        var seen: usize = 0;
        for (self.chips.items) |*chip| {
            if (!std.mem.eql(u8, chip.owner_key, owner_key)) continue;
            if (seen == ordinal) return chip;
            seen += 1;
        }
        return null;
    }

    pub fn chipOrdinalFor(self: *const State, owner_key: []const u8, chip_id: u64) ?usize {
        if (owner_key.len == 0) return null;
        var seen: usize = 0;
        for (self.chips.items) |*chip| {
            if (!std.mem.eql(u8, chip.owner_key, owner_key)) continue;
            if (chip.id == chip_id) return seen;
            seen += 1;
        }
        return null;
    }

    pub fn addChipFromRankedItem(
        self: *State,
        allocator: std.mem.Allocator,
        owner_key: []const u8,
        item: mentions.RankedItem,
    ) !u64 {
        const ref_kind: mentions.RefKind = switch (item.kind) {
            .companion => .companion,
            .chat => .chat,
            .file => return error.InvalidKind,
        };
        const owned_owner = try allocator.dupe(u8, owner_key);
        errdefer allocator.free(owned_owner);
        const owned_placeholder = try allocator.dupe(u8, item.placeholder);
        errdefer allocator.free(owned_placeholder);
        const owned_title = try allocator.dupe(u8, item.title);
        errdefer allocator.free(owned_title);
        const owned_subtitle = try allocator.dupe(u8, item.subtitle);
        errdefer allocator.free(owned_subtitle);
        const owned_cid = if (item.companion_id) |cid| try allocator.dupe(u8, cid) else null;
        errdefer if (owned_cid) |cid| allocator.free(cid);
        const ws = item.workspace_id orelse (if (ref_kind == .companion) mentions.COMPANIONS_WORKSPACE_ID else "");
        const owned_ws = try allocator.dupe(u8, ws);
        errdefer allocator.free(owned_ws);
        const owned_tid = try allocator.dupe(u8, item.thread_id orelse "");
        errdefer allocator.free(owned_tid);
        const owned_host = if (item.host) |h| try allocator.dupe(u8, h) else null;
        errdefer if (owned_host) |h| allocator.free(h);
        const owned_look = if (item.look) |l| try allocator.dupe(u8, l) else null;
        errdefer if (owned_look) |l| allocator.free(l);

        const id = self.next_chip_id;
        self.next_chip_id +%= 1;
        try self.chips.append(allocator, .{
            .id = id,
            .owner_key = owned_owner,
            .kind = ref_kind,
            .placeholder = owned_placeholder,
            .title = owned_title,
            .subtitle = owned_subtitle,
            .companion_id = owned_cid,
            .workspace_id = owned_ws,
            .thread_id = owned_tid,
            .host = owned_host,
            .look = owned_look,
        });
        return id;
    }

    pub fn removeChipById(self: *State, allocator: std.mem.Allocator, chip_id: u64) bool {
        for (self.chips.items, 0..) |chip, idx| {
            if (chip.id != chip_id) continue;
            chip.deinit(allocator);
            _ = self.chips.orderedRemove(idx);
            if (self.main_chip_focus == chip_id) self.main_chip_focus = null;
            if (self.companion_chip_focus == chip_id) self.companion_chip_focus = null;
            return true;
        }
        return false;
    }

    pub fn clearChipsFor(self: *State, allocator: std.mem.Allocator, owner_key: []const u8) void {
        if (owner_key.len == 0) return;
        var i: usize = 0;
        while (i < self.chips.items.len) {
            if (std.mem.eql(u8, self.chips.items[i].owner_key, owner_key)) {
                const removed_id = self.chips.items[i].id;
                self.chips.items[i].deinit(allocator);
                _ = self.chips.orderedRemove(i);
                if (self.main_chip_focus == removed_id) self.main_chip_focus = null;
                if (self.companion_chip_focus == removed_id) self.companion_chip_focus = null;
            } else {
                i += 1;
            }
        }
    }

    pub fn expandDraftFor(self: *const State, allocator: std.mem.Allocator, owner_key: []const u8, draft: []const u8) ![]u8 {
        if (owner_key.len == 0) return allocator.dupe(u8, draft);
        var shared: std.ArrayList(mentions.DraftChip) = .empty;
        defer shared.deinit(allocator);
        for (self.chips.items) |*chip| {
            if (!std.mem.eql(u8, chip.owner_key, owner_key)) continue;
            try shared.append(allocator, chip.toShared());
        }
        if (shared.items.len == 0) return allocator.dupe(u8, draft);
        return mentions.expandDraftMentions(allocator, draft, shared.items);
    }
};

/// Main composer wrapper (keeps existing `state.updateFileSearch()` call sites working).
pub fn updateFileSearch(self: anytype) void {
    updateMentionSearch(self, .main);
}

/// Companion sidecar composer wrapper.
pub fn updateCompanionMentionSearch(self: anytype) void {
    updateMentionSearch(self, .companion);
}

pub fn updateMentionSearch(self: anytype, target: Target) void {
    if (target == .companion) {
        if (!self.isCompanionEnabled() or self.companion_controller.visibility != .sidecar_open or
            self.companion_controller.editingSettings() or !self.companion_composer.focused)
        {
            if (self.file_search_controller.target == .companion) clearFileSearch(self);
            return;
        }
    } else {
        if (self.project_controller.projects.items.len == 0) {
            if (self.file_search_controller.target == .main) clearFileSearch(self);
            return;
        }
        // While sidecar composer owns focus, do not clobber its active mention popup.
        if (self.companion_composer.focused and self.companion_controller.visibility == .sidecar_open) return;
    }

    const draft: []const u8 = switch (target) {
        .main => self.currentDraft(),
        .companion => if (comptime @hasField(std.meta.Child(@TypeOf(self)), "companion_composer"))
            self.companion_composer.text()
        else
            self.currentDraft(),
    };
    const caret: usize = switch (target) {
        .main => @min(self.composer_controller.composer.cursor, draft.len),
        .companion => @min(self.companion_composer.cursor, draft.len),
    };

    const trigger = mentions.detectTrigger(draft, caret) orelse {
        if (self.file_search_controller.dismissed_target == target) {
            self.file_search_controller.dismissed_at_start = null;
        }
        if (self.file_search_controller.target == target) {
            clearFileSearch(self);
        }
        return;
    };

    const at_start: usize = @intCast(trigger.at_start);
    const draft_hash = hashDraftCaret(draft, caret);
    if (self.file_search_controller.dismissed_at_start) |dismissed_at| {
        if (self.file_search_controller.dismissed_target == target and
            dismissed_at == at_start and
            self.file_search_controller.dismissed_draft_hash == draft_hash)
        {
            if (self.file_search_controller.target == target) clearFileSearch(self);
            return;
        }
        self.file_search_controller.dismissed_at_start = null;
    }

    const token: Token = .{
        .at_start = at_start,
        .query_start = @intCast(trigger.query_start),
        .end = @intCast(trigger.end),
    };
    const query = trigger.query;
    const target_changed = self.file_search_controller.target != target;
    const query_changed = target_changed or self.file_search_controller.last_query == null or
        !std.mem.eql(u8, self.file_search_controller.last_query.?, query);

    // Search workspace files via fff whenever a real workspace is available.
    const workspace_path: ?[]const u8 = resolveWorkspaceSearchPath(self);
    if (workspace_path) |project_path| {
        if (!self.file_search_controller.visible) {
            const hash = @import("../workspace/folders.zig").sourceHash(self.allocator, project_path) catch 0;
            if (hash != self.file_search_controller.config_hash) {
                self.file_search_controller.resetFinder(self.allocator);
                self.file_search_controller.config_hash = hash;
            }
        }
        if (self.ensureFileSearchFinder(project_path)) |_| {
            if (query_changed) {
                if (self.file_search_controller.finder) |*finder| {
                    if (finder.search(self.allocator, query, 12)) |sr_const| {
                        var sr = sr_const;
                        defer sr.deinit(self.allocator);
                        self.file_search_controller.setResults(self.allocator, &sr) catch {
                            self.file_search_controller.clearResults(self.allocator);
                        };
                    } else |_| {
                        self.file_search_controller.clearResults(self.allocator);
                    }
                }
            }
        } else |_| {
            // File finder unavailable — companions and chats still work.
            self.file_search_controller.clearResults(self.allocator);
        }
    } else if (query_changed) {
        self.file_search_controller.clearResults(self.allocator);
    }

    if (query_changed) {
        self.file_search_controller.clearQuery(self.allocator);
        self.file_search_controller.last_query = self.allocator.dupe(u8, query) catch null;
        self.file_search_controller.selected_index = 0;
    }

    self.file_search_controller.target = target;
    self.file_search_controller.visible = true;
    self.file_search_controller.token = token;

    rebuildRankedItems(self, target, query);
}

fn resolveWorkspaceSearchPath(self: anytype) ?[]const u8 {
    if (self.project_controller.projects.items.len == 0) return null;
    if (self.contextWorkspaceIndex()) |idx| {
        if (idx < self.project_controller.projects.items.len) {
            const path = self.project_controller.projects.items[idx].path;
            if (path.len > 0) return path;
        }
    }
    const cur = self.currentProject();
    if (!std.mem.eql(u8, cur.id, companion_roster.HOME_WORKSPACE_ID) and cur.path.len > 0) {
        return cur.path;
    }
    return null;
}

fn rebuildRankedItems(self: anytype, target: Target, query: []const u8) void {
    self.file_search_controller.clearRanked();
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    const a = arena.allocator();

    // 1. Gather companions (local + remote paired hosts).
    var comp_list: std.ArrayList(mentions.CompanionCandidate) = .empty;
    for (self.companion_roster.items()) |*entry| {
        const last_active = if (entry.isLocal())
            @max(entry.last_active_ms, localCompanionThreadActivityMs(self, entry))
        else
            entry.last_active_ms;
        const ws = if (!entry.home_workspace_id.isEmpty()) entry.home_workspace_id.slice() else mentions.COMPANIONS_WORKSPACE_ID;
        comp_list.append(a, .{
            .id = entry.id.slice(),
            .title = entry.name.slice(),
            .workspace_id = ws,
            .thread_id = entry.thread_id.slice(),
            .host_id = entry.hostIdSlice(),
            .host_runtime_id = if (!entry.canonical_host_id.isEmpty()) entry.canonical_host_id.slice() else null,
            .host_label = entry.hostLabelSlice(),
            .look = @tagName(entry.look),
            .last_active_ms = last_active,
            .online = entry.host_online,
        }) catch break;
    }

    // 2. Gather local agent chats + remote paired hosts' agent chats.
    const local_rt: ?[]const u8 = if (!self.companion_roster.local_runtime_id.isEmpty()) self.companion_roster.local_runtime_id.slice() else null;
    const local_label = if (!self.companion_roster.local_label.isEmpty()) self.companion_roster.local_label.slice() else companion_roster.DEFAULT_LOCAL_LABEL;

    var chat_list: std.ArrayList(mentions.ChatCandidate) = .empty;
    for (self.project_controller.projects.items) |*project| {
        if (project.archived or std.mem.eql(u8, project.id, companion_roster.HOME_WORKSPACE_ID)) continue;
        for (project.threads.items) |*thread| {
            if (thread.archived or !thread.committed or thread.isSubagentView()) continue;
            if (std.mem.startsWith(u8, thread.local_thread_id, "subagent:")) continue;
            chat_list.append(a, .{
                .workspace_id = project.id,
                .workspace_label = if (project.label.len > 0) project.label else project.id,
                .thread_id = thread.local_thread_id,
                .title = thread.title,
                .host_id = companion_roster.LOCAL_HOST_ID,
                .host_runtime_id = local_rt,
                .host_label = local_label,
                .last_active_ms = remote_companion_sync.normalizeTimestampMs(thread.last_activity_at),
                .archived = false,
                .committed = true,
            }) catch break;
        }
    }
    for (self.remote_companion_sync.remoteChats()) |*rc| {
        if (rc.archived or !rc.committed) continue;
        chat_list.append(a, .{
            .workspace_id = rc.workspace_id.slice(),
            .workspace_label = rc.workspace_label.slice(),
            .thread_id = rc.thread_id.slice(),
            .title = rc.title.slice(),
            .host_id = rc.host_id.slice(),
            .host_runtime_id = if (!rc.host_runtime_id.isEmpty()) rc.host_runtime_id.slice() else null,
            .host_label = rc.host_label.slice(),
            .last_active_ms = rc.last_active_ms,
            .archived = rc.archived,
            .committed = rc.committed,
        }) catch break;
    }

    // 3. Gather cached workspace file candidates from fff.
    var file_list: std.ArrayList(mentions.FileCandidate) = .empty;
    for (self.file_search_controller.results.items, 0..) |f, idx| {
        // Preserve fff relevance ordering as a tiebreaker bonus.
        const bonus: i64 = @intCast(@max(@as(isize, 20) - @as(isize, @intCast(idx)), 0));
        file_list.append(a, .{
            .path = f.path,
            .relative_path = f.relative_path,
            .file_name = f.file_name,
            .score = bonus * 64,
        }) catch break;
    }

    // 4. Active host/workspace/thread context (so the active thread is excluded and cross-host tokens include host=).
    var active_host_id: ?[]const u8 = companion_roster.LOCAL_HOST_ID;
    var active_host_rt: ?[]const u8 = local_rt;
    var active_workspace_id: ?[]const u8 = null;
    var active_thread_id: ?[]const u8 = null;

    if (target == .companion) {
        if (self.companion_roster.activeConst()) |cur| {
            active_host_id = cur.hostIdSlice();
            active_host_rt = if (!cur.canonical_host_id.isEmpty()) cur.canonical_host_id.slice() else null;
            active_workspace_id = if (!cur.home_workspace_id.isEmpty()) cur.home_workspace_id.slice() else mentions.COMPANIONS_WORKSPACE_ID;
            active_thread_id = if (!cur.thread_id.isEmpty()) cur.thread_id.slice() else null;
        }
    } else if (self.project_controller.projects.items.len > 0) {
        active_workspace_id = self.currentProject().id;
        active_thread_id = self.currentThread().local_thread_id;
    }

    const show_host_labels = self.companion_roster.multiHost() or self.remote_companion_sync.remoteChats().len > 0;
    const response = mentions.searchAndRank(a, .{
        .query = query,
        .active_host_id = active_host_id,
        .active_host_runtime_id = active_host_rt,
        .active_workspace_id = active_workspace_id,
        .active_thread_id = active_thread_id,
        .show_host_labels = show_host_labels,
        .limit = mentions.DEFAULT_TOTAL_LIMIT,
        .companions = comp_list.items,
        .chats = chat_list.items,
        .files = file_list.items,
    }) catch {
        arena.deinit();
        return;
    };

    self.file_search_controller.ranked_arena = arena;
    self.file_search_controller.ranked_items = response.items;
    if (response.items.len == 0) {
        self.file_search_controller.selected_index = 0;
    } else if (self.file_search_controller.selected_index >= response.items.len) {
        self.file_search_controller.selected_index = response.items.len - 1;
    }
}

fn localCompanionThreadActivityMs(self: anytype, entry: *const companion_roster.Companion) i64 {
    if (entry.thread_id.isEmpty()) return 0;
    const tid = entry.thread_id.slice();
    for (self.project_controller.projects.items) |*project| {
        if (!entry.home_workspace_id.isEmpty() and !std.mem.eql(u8, project.id, entry.home_workspace_id.slice())) continue;
        for (project.threads.items) |*thread| {
            if (std.mem.eql(u8, thread.local_thread_id, tid)) {
                return remote_companion_sync.normalizeTimestampMs(thread.last_activity_at);
            }
        }
    }
    return 0;
}

pub fn hasActiveFileSearch(self: anytype) bool {
    return self.file_search_controller.visible and self.file_search_controller.target == .main;
}

pub fn hasActiveCompanionMentionSearch(self: anytype) bool {
    return self.file_search_controller.visible and self.file_search_controller.target == .companion;
}

pub fn hasActiveMentionSearchFor(self: anytype, target: Target) bool {
    return self.file_search_controller.visible and self.file_search_controller.target == target;
}

pub fn fileSearchResults(self: anytype) []const Result {
    return self.file_search_controller.results.items;
}

pub fn mentionSearchItems(self: anytype) []const mentions.RankedItem {
    return self.file_search_controller.ranked_items;
}

pub fn fileSearchIsScanning(self: anytype) bool {
    if (self.file_search_controller.finder) |*finder| {
        return finder.isScanning();
    }
    return false;
}

pub fn fileSearchRowCount(self: anytype) usize {
    return self.file_search_controller.ranked_items.len;
}

pub fn fileSearchSelectedIndex(self: anytype) usize {
    const count = fileSearchRowCount(self);
    if (count == 0) return 0;
    return @min(self.file_search_controller.selected_index, count - 1);
}

pub fn moveFileSearchSelection(self: anytype, delta: i32) bool {
    if (!self.file_search_controller.visible) return false;
    const count = fileSearchRowCount(self);
    if (count == 0) return false;

    const current: i32 = @intCast(fileSearchSelectedIndex(self));
    const max_index: i32 = @intCast(count - 1);
    const next = std.math.clamp(current + delta, 0, max_index);
    self.file_search_controller.selected_index = @intCast(next);
    return true;
}

pub fn dismissMentionSearch(self: anytype, target: Target) bool {
    if (!self.file_search_controller.visible or self.file_search_controller.target != target) return false;
    const token = self.file_search_controller.token;
    const draft: []const u8 = switch (target) {
        .main => self.currentDraft(),
        .companion => if (comptime @hasField(std.meta.Child(@TypeOf(self)), "companion_composer"))
            self.companion_composer.text()
        else
            self.currentDraft(),
    };
    const caret: usize = switch (target) {
        .main => @min(self.composer_controller.composer.cursor, draft.len),
        .companion => @min(self.companion_composer.cursor, draft.len),
    };
    self.file_search_controller.dismissed_target = target;
    self.file_search_controller.dismissed_at_start = if (token) |t| t.at_start else null;
    self.file_search_controller.dismissed_draft_hash = hashDraftCaret(draft, caret);
    clearFileSearch(self);
    return true;
}

pub fn acceptPrimaryFileSearchResult(self: anytype) bool {
    return selectFileSearchResult(self, fileSearchSelectedIndex(self));
}

pub fn selectFileSearchResult(self: anytype, index: usize) bool {
    if (!self.file_search_controller.visible) return false;
    const token = self.file_search_controller.token orelse return false;
    const items = self.file_search_controller.ranked_items;
    if (index >= items.len) return false;

    const item = items[index];
    const target = self.file_search_controller.target;

    const draft: []const u8 = switch (target) {
        .main => self.currentDraft(),
        .companion => if (comptime @hasField(std.meta.Child(@TypeOf(self)), "companion_composer"))
            self.companion_composer.text()
        else
            self.currentDraft(),
    };
    if (token.at_start > draft.len or token.end > draft.len or token.at_start > token.end) {
        clearFileSearch(self);
        return false;
    }

    const replacement = std.fmt.allocPrint(self.allocator, "{s} ", .{item.placeholder}) catch return false;
    defer self.allocator.free(replacement);

    const next_draft = std.fmt.allocPrint(
        self.allocator,
        "{s}{s}{s}",
        .{ draft[0..token.at_start], replacement, draft[token.end..] },
    ) catch return false;
    defer self.allocator.free(next_draft);

    const next_cursor = token.at_start + replacement.len;

    if (item.kind == .companion or item.kind == .chat) {
        var owner_buf: [192]u8 = undefined;
        const owner_key = ownerKeyForTarget(self, target, &owner_buf);
        if (owner_key.len > 0) {
            _ = self.file_search_controller.addChipFromRankedItem(self.allocator, owner_key, item) catch {};
        }
    } else if (item.kind == .file) {
        if (self.file_search_controller.last_query) |query| {
            if (self.file_search_controller.finder) |*finder| {
                if (item.path) |p| finder.trackQuery(self.allocator, query, p);
            }
        }
    }

    applySelectedDraftToComposer(self, target, next_draft, next_cursor);
    self.file_search_controller.dismissed_at_start = null;
    clearFileSearch(self);
    return true;
}

fn applySelectedDraftToComposer(self: anytype, target: Target, next_draft: []const u8, next_cursor: usize) void {
    switch (target) {
        .main => {
            self.setDraft(next_draft);
            if (comptime @hasField(std.meta.Child(@TypeOf(self)), "composer_controller")) {
                const callbacks = self.composer_controller.composer.callbacks;
                self.composer_controller.composer.setCallbacks(.{});
                self.composer_controller.composer.setText(self.allocator, next_draft) catch {};
                self.composer_controller.composer.setCallbacks(callbacks);
                const clamped = @min(next_cursor, self.composer_controller.composer.text().len);
                self.composer_controller.composer.cursor = clamped;
                self.composer_controller.composer.selection_anchor = null;
                self.composer_controller.composer.selection_focus = null;
            }
        },
        .companion => {
            if (comptime @hasField(std.meta.Child(@TypeOf(self)), "companion_composer")) {
                const callbacks = self.companion_composer.callbacks;
                self.companion_composer.setCallbacks(.{});
                self.companion_composer.setText(self.allocator, next_draft) catch {};
                self.companion_composer.setCallbacks(callbacks);
                const clamped = @min(next_cursor, self.companion_composer.text().len);
                self.companion_composer.cursor = clamped;
                self.companion_composer.selection_anchor = null;
                self.companion_composer.selection_focus = null;
                if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "syncCompanionDraftFromText")) {
                    self.syncCompanionDraftFromText(next_draft);
                }
            }
        },
    }
    if (comptime @hasDecl(std.meta.Child(@TypeOf(self)), "markDirty")) {
        self.markDirty();
    }
}

pub fn ensureFileSearchFinder(self: anytype, project_path: []const u8) !void {
    if (self.file_search_controller.project_path) |active_path| {
        if (std.mem.eql(u8, active_path, project_path)) return;

        self.allocator.free(active_path);
        self.file_search_controller.project_path = null;
    }

    if (self.file_search_controller.finder) |*finder| {
        finder.deinit();
        self.file_search_controller.finder = null;
    }

    self.file_search_controller.finder = try fff.WorkspaceFinder.init(self.allocator, self.storage.pref_path, project_path);
    self.file_search_controller.project_path = try self.allocator.dupe(u8, project_path);
    self.file_search_controller.clearQuery(self.allocator);
}

pub fn clearFileSearch(self: anytype) void {
    self.file_search_controller.visible = false;
    self.file_search_controller.token = null;
    self.file_search_controller.clearQuery(self.allocator);
    self.file_search_controller.clearResults(self.allocator);
}

pub fn trailingFileSearchToken(draft: []const u8) ?Token {
    const trigger = mentions.detectTrigger(draft, draft.len) orelse return null;
    return .{
        .at_start = @intCast(trigger.at_start),
        .query_start = @intCast(trigger.query_start),
        .end = @intCast(trigger.end),
    };
}

// ---- Draft mention chip ownership, hits, mouse & keyboard -------------------

pub fn ownerKeyForTarget(self: anytype, target: Target, buf: *[192]u8) []const u8 {
    switch (target) {
        .main => {
            if (comptime @hasField(std.meta.Child(@TypeOf(self)), "project_controller")) {
                if (self.project_controller.projects.items.len == 0) return "";
                const tid = self.currentThread().local_thread_id;
                const len = @min(tid.len, buf.len);
                @memcpy(buf[0..len], tid[0..len]);
                return buf[0..len];
            }
            return "main";
        },
        .companion => {
            if (comptime @hasField(std.meta.Child(@TypeOf(self)), "companion_roster")) {
                if (self.companion_roster.activeConst()) |cur| return companionOwnerKey(cur, buf);
            }
            return "sidecar:default";
        },
    }
}

/// Owner of the mentions in one companion's box.
pub fn companionOwnerKey(entry: anytype, buf: *[192]u8) []const u8 {
    return std.fmt.bufPrint(buf, "sidecar:{s}:{s}", .{ entry.hostIdSlice(), entry.id.slice() }) catch "sidecar:default";
}

pub fn hasDraftMentionsForTarget(self: anytype, target: Target) bool {
    var buf: [192]u8 = undefined;
    const key = ownerKeyForTarget(self, target, &buf);
    return self.file_search_controller.chipCountFor(key) > 0;
}

pub fn draftMentionCountForTarget(self: anytype, target: Target) usize {
    var buf: [192]u8 = undefined;
    const key = ownerKeyForTarget(self, target, &buf);
    return self.file_search_controller.chipCountFor(key);
}

pub fn draftMentionAtForTarget(self: anytype, target: Target, ordinal: usize) ?*const DraftChip {
    var buf: [192]u8 = undefined;
    const key = ownerKeyForTarget(self, target, &buf);
    return self.file_search_controller.chipAtFor(key, ordinal);
}

pub fn expandDraftMentionsForTarget(self: anytype, target: Target, draft: []const u8) ![]u8 {
    var buf: [192]u8 = undefined;
    const key = ownerKeyForTarget(self, target, &buf);
    return self.file_search_controller.expandDraftFor(self.allocator, key, draft);
}

pub fn clearDraftMentionsForTarget(self: anytype, target: Target) void {
    var buf: [192]u8 = undefined;
    const key = ownerKeyForTarget(self, target, &buf);
    self.file_search_controller.clearChipsFor(self.allocator, key);
}

pub fn beginMentionChipHits(self: anytype, target: Target) void {
    switch (target) {
        .main => self.file_search_controller.main_chip_hit_count = 0,
        .companion => self.file_search_controller.companion_chip_hit_count = 0,
    }
}

pub fn recordMentionChipHit(self: anytype, target: Target, hit: ChipHit) void {
    switch (target) {
        .main => {
            if (self.file_search_controller.main_chip_hit_count >= MAX_CHIP_HITS) return;
            self.file_search_controller.main_chip_hits[self.file_search_controller.main_chip_hit_count] = hit;
            self.file_search_controller.main_chip_hit_count += 1;
        },
        .companion => {
            if (self.file_search_controller.companion_chip_hit_count >= MAX_CHIP_HITS) return;
            self.file_search_controller.companion_chip_hits[self.file_search_controller.companion_chip_hit_count] = hit;
            self.file_search_controller.companion_chip_hit_count += 1;
        },
    }
}

pub fn mentionChipWantsPointerAt(self: anytype, target: Target, x: f32, y: f32) bool {
    const hits = switch (target) {
        .main => self.file_search_controller.main_chip_hits[0..self.file_search_controller.main_chip_hit_count],
        .companion => self.file_search_controller.companion_chip_hits[0..self.file_search_controller.companion_chip_hit_count],
    };
    for (hits) |hit| {
        if (rectContains(hit.rect, x, y)) return true;
    }
    return false;
}

pub fn handleMentionChipMouseButton(self: anytype, target: Target, x: f32, y: f32, down: bool) bool {
    const fc = &self.file_search_controller;
    const hits = switch (target) {
        .main => fc.main_chip_hits[0..fc.main_chip_hit_count],
        .companion => fc.companion_chip_hits[0..fc.companion_chip_hit_count],
    };
    const focus_ptr = switch (target) {
        .main => &fc.main_chip_focus,
        .companion => &fc.companion_chip_focus,
    };
    const vis_ptr = switch (target) {
        .main => &fc.main_chip_focus_visible,
        .companion => &fc.companion_chip_focus_visible,
    };

    var index = hits.len;
    while (index > 0) {
        index -= 1;
        const hit = hits[index];
        if (!rectContains(hit.rect, x, y)) continue;
        if (!down) return true;
        if (rectContains(hit.remove, x, y)) {
            _ = fc.removeChipById(self.allocator, hit.id);
            if (target == .main) {
                self.requestComposerFocus();
            } else {
                self.companion_composer.focused = true;
            }
        } else {
            focus_ptr.* = hit.id;
            vis_ptr.* = false;
            if (target == .main) self.blurPaletteComposer() else self.blurCompanionComposer();
        }
        self.markDirty();
        return true;
    }
    if (down and focus_ptr.* != null) {
        focus_ptr.* = null;
        vis_ptr.* = false;
        self.markDirty();
    }
    return false;
}

const ChipKey = enum { previous, next, remove, leave, release };

fn chipFocusAfter(key: ChipKey, index: usize, count: usize) ?usize {
    return switch (key) {
        .previous => if (index > 0) index - 1 else null,
        .next => if (index + 1 < count) index + 1 else null,
        .remove => if (count <= 1) null else @min(index, count - 2),
        .leave, .release => null,
    };
}

/// Keyboard access for removable draft mention chips:
/// Shift+Tab from a focused composer reaches the last chip; Left/Right/Tab/Shift+Tab
/// move between chips and back to the composer; Backspace/Delete/Enter/Space removes
/// the focused chip; Escape returns focus to the composer.
pub fn handleMentionChipKey(self: anytype, target: Target, event: anytype) bool {
    if (!event.down) return false;
    var buf: [192]u8 = undefined;
    const owner_key = ownerKeyForTarget(self, target, &buf);
    if (owner_key.len == 0) return false;

    const fc = &self.file_search_controller;
    const count = fc.chipCountFor(owner_key);
    const focus_ptr = switch (target) {
        .main => &fc.main_chip_focus,
        .companion => &fc.companion_chip_focus,
    };
    const vis_ptr = switch (target) {
        .main => &fc.main_chip_focus_visible,
        .companion => &fc.companion_chip_focus_visible,
    };
    const composer_focused = switch (target) {
        .main => self.composer_controller.focused,
        .companion => self.companion_composer.focused,
    };

    const focused = focus_ptr.* orelse {
        if (event.key != .tab or !event.mod.shift or count == 0) return false;
        if (!composer_focused or hasActiveMentionSearchFor(self, target)) return false;
        if (event.mod.ctrl or event.mod.alt or event.mod.super) return false;
        const last = fc.chipAtFor(owner_key, count - 1) orelse return false;
        focus_ptr.* = last.id;
        vis_ptr.* = true;
        if (target == .main) self.blurPaletteComposer() else self.blurCompanionComposer();
        self.markDirty();
        return true;
    };

    if (composer_focused) {
        focus_ptr.* = null;
        return false;
    }

    const index = fc.chipOrdinalFor(owner_key, focused) orelse {
        focus_ptr.* = null;
        return false;
    };

    const key: ChipKey = switch (event.key) {
        .tab => if (event.mod.shift) .previous else .next,
        .left => .previous,
        .right => .next,
        .delete, .backspace, .@"return", .kp_enter, .space => .remove,
        .escape => .leave,
        else => .release,
    };

    const next = chipFocusAfter(key, index, count);
    if (key == .remove) _ = fc.removeChipById(self.allocator, focused);
    const remaining = fc.chipCountFor(owner_key);
    if (next) |target_idx| {
        if (target_idx < remaining) {
            if (fc.chipAtFor(owner_key, target_idx)) |chip| focus_ptr.* = chip.id;
        } else {
            focus_ptr.* = null;
        }
        vis_ptr.* = focus_ptr.* != null;
    } else {
        focus_ptr.* = null;
        vis_ptr.* = false;
        if (target == .main) {
            self.requestComposerFocus();
        } else {
            self.companion_composer.focused = true;
        }
    }
    self.markDirty();
    return key != .release;
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

fn hashDraftCaret(draft: []const u8, caret: usize) u64 {
    var hasher = std.hash.Wyhash.init(0x4d45_4e54);
    hasher.update(draft);
    hasher.update(std.mem.asBytes(&caret));
    return hasher.final();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "file mention selection uses the real path rather than the folder display alias" {
    const allocator = std.testing.allocator;
    const MockComposer = struct {
        allocator: std.mem.Allocator,
        file_search_controller: State = .{},
        draft: []u8,

        pub fn currentDraft(self: *@This()) []const u8 {
            return self.draft;
        }

        pub fn setDraft(self: *@This(), value: []const u8) void {
            const next = self.allocator.dupe(u8, value) catch @panic("out of memory");
            self.allocator.free(self.draft);
            self.draft = next;
        }
    };

    const paths = [_][]const u8{ "/projects/api/src/main.zig", "/projects/docs folder/src/main.zig" };
    for (paths, 0..) |path, index| {
        var composer: MockComposer = .{ .allocator = allocator, .draft = try allocator.dupe(u8, "Review @main") };
        defer allocator.free(composer.draft);
        defer composer.file_search_controller.deinit(allocator);

        var arena = std.heap.ArenaAllocator.init(allocator);
        const res = try mentions.searchAndRank(arena.allocator(), .{
            .query = "main",
            .files = &.{
                .{ .path = paths[0], .relative_path = "api/src/main.zig", .file_name = "main.zig", .score = 128 },
                .{ .path = paths[1], .relative_path = "docs/src/main.zig", .file_name = "main.zig", .score = 64 },
            },
        });
        composer.file_search_controller.ranked_arena = arena;
        composer.file_search_controller.ranked_items = res.items;
        composer.file_search_controller.visible = true;
        composer.file_search_controller.target = .main;
        composer.file_search_controller.token = trailingFileSearchToken(composer.draft);

        try std.testing.expect(selectFileSearchResult(&composer, index));
        const expected = try std.fmt.allocPrint(allocator, "Review @{s} ", .{path});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, composer.draft);
        try std.testing.expect(!composer.file_search_controller.visible);
        try std.testing.expectEqual(@as(usize, 0), composer.file_search_controller.chips.items.len);
    }
}

test "@ picker ranks companions, chats, and files, inserts chips, and expands on submit" {
    const allocator = std.testing.allocator;
    const MockComposer = struct {
        allocator: std.mem.Allocator,
        file_search_controller: State = .{},
        draft: []u8,

        pub fn currentDraft(self: *@This()) []const u8 {
            return self.draft;
        }

        pub fn setDraft(self: *@This(), value: []const u8) void {
            const next = self.allocator.dupe(u8, value) catch @panic("out of memory");
            self.allocator.free(self.draft);
            self.draft = next;
        }
    };

    var composer: MockComposer = .{ .allocator = allocator, .draft = try allocator.dupe(u8, "Ask @") };
    defer allocator.free(composer.draft);
    defer composer.file_search_controller.deinit(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    const ranked = try mentions.searchAndRank(arena.allocator(), .{
        .query = "",
        .active_host_id = "local",
        .active_host_runtime_id = "rt_local",
        .active_workspace_id = "ws_1",
        .active_thread_id = "th_active",
        .show_host_labels = true,
        .companions = &.{
            .{ .id = "cmp_old", .title = "Cedar", .thread_id = "ct_old", .host_id = "local", .host_runtime_id = "rt_local", .host_label = "This device", .last_active_ms = 100 },
            .{ .id = "cmp_new", .title = "Moss", .thread_id = "ct_new", .host_id = "prof-mac", .host_runtime_id = "rt_mac", .host_label = "Mac mini", .last_active_ms = 900 },
        },
        .chats = &.{
            .{ .workspace_id = "ws_2", .workspace_label = "infra", .thread_id = "th_remote", .title = "Fix pins", .host_id = "prof-mac", .host_runtime_id = "rt_mac", .host_label = "Mac mini", .last_active_ms = 800 },
        },
        .files = &.{
            .{ .path = "/repo/src/main.zig", .relative_path = "src/main.zig", .file_name = "main.zig" },
        },
    });
    composer.file_search_controller.ranked_arena = arena;
    composer.file_search_controller.ranked_items = ranked.items;
    composer.file_search_controller.visible = true;
    composer.file_search_controller.target = .main;
    composer.file_search_controller.token = trailingFileSearchToken(composer.draft);

    try std.testing.expectEqual(@as(usize, 4), fileSearchRowCount(&composer));
    try std.testing.expectEqual(mentions.Kind.companion, mentionSearchItems(&composer)[0].kind);
    try std.testing.expectEqualStrings("Moss", mentionSearchItems(&composer)[0].title);
    try std.testing.expectEqual(mentions.Kind.chat, mentionSearchItems(&composer)[2].kind);
    try std.testing.expectEqual(mentions.Kind.file, mentionSearchItems(&composer)[3].kind);

    // Move selection down to Moss (0) -> select Moss.
    try std.testing.expect(selectFileSearchResult(&composer, 0));
    try std.testing.expectEqualStrings("Ask @Moss ", composer.draft);
    try std.testing.expectEqual(@as(usize, 1), composer.file_search_controller.chipCountFor("main"));

    // Expand draft mentions for submit -> canonical token with host=rt_mac.
    const expanded = try composer.file_search_controller.expandDraftFor(allocator, "main", "Ask @Moss about this");
    defer allocator.free(expanded);
    try std.testing.expectEqualStrings(
        "Ask @[Moss](companion:cmp_new?workspace_id=verde-companions&local_thread_id=ct_new&host=rt_mac) about this",
        expanded,
    );

    // Removing the chip prevents expansion.
    const chip_id = composer.file_search_controller.chipAtFor("main", 0).?.id;
    try std.testing.expect(composer.file_search_controller.removeChipById(allocator, chip_id));
    try std.testing.expectEqual(@as(usize, 0), composer.file_search_controller.chipCountFor("main"));
    const plain = try composer.file_search_controller.expandDraftFor(allocator, "main", "Ask @Moss about this");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("Ask @Moss about this", plain);
}
