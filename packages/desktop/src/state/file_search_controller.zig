//! Composer file-mention search state and ownership.

const std = @import("std");
const fff = @import("../workspace/file_search.zig");
const composer_mentions = @import("composer_mentions.zig");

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

pub const State = struct {
    finder: ?fff.WorkspaceFinder = null,
    project_path: ?[]u8 = null,
    config_hash: u64 = 0,
    last_query: ?[]u8 = null,
    token: ?Token = null,
    results: std.ArrayList(Result) = .empty,
    total_matched: usize = 0,
    total_files: usize = 0,
    visible: bool = false,
    /// Spans the companion rows (first) and then the file results.
    selected_index: usize = 0,
    /// Companions offered for the `@` token (R2.2 §5), listed before files.
    companions: [composer_mentions.MAX_CANDIDATES]composer_mentions.Candidate = undefined,
    companion_count: usize = 0,

    pub fn clearResults(self: *State, allocator: std.mem.Allocator) void {
        for (self.results.items) |item| item.deinit(allocator);
        self.results.clearRetainingCapacity();
        self.total_matched = 0;
        self.total_files = 0;
        self.selected_index = 0;
    }

    pub fn setResults(self: *State, allocator: std.mem.Allocator, search_results: *fff.SearchResults) !void {
        self.clearResults(allocator);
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
        self.selected_index = 0;
    }

    pub fn clearQuery(self: *State, allocator: std.mem.Allocator) void {
        if (self.last_query) |query| allocator.free(query);
        self.last_query = null;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.clearResults(allocator);
        self.results.deinit(allocator);
        self.clearQuery(allocator);
        if (self.project_path) |project_path| allocator.free(project_path);
        if (self.finder) |*finder| finder.deinit();
        self.* = .{};
    }
};

pub fn updateFileSearch(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) {
        self.clearFileSearch();
        return;
    }

    const draft = self.currentDraft();
    const token = trailingFileSearchToken(draft) orelse {
        self.clearFileSearch();
        return;
    };

    const project_path = self.currentProject().path;
    // Check hand-edited TOML once per mention interaction, not per keystroke.
    if (!self.file_search_controller.visible) {
        const hash = @import("../workspace/folders.zig").sourceHash(self.allocator, project_path) catch 0;
        if (hash != self.file_search_controller.config_hash) {
            self.file_search_controller.deinit(self.allocator);
            self.file_search_controller.config_hash = hash;
        }
    }
    self.ensureFileSearchFinder(project_path) catch {
        self.clearFileSearch();
        self.setSidebarNotice("Failed to initialize file search.");
        return;
    };

    self.file_search_controller.visible = true;
    self.file_search_controller.token = token;

    const query = draft[token.query_start..token.end];
    // Companions first; recomputed every pass (the roster and crew move).
    self.file_search_controller.companion_count = if (composer_mentions.currentContext(self)) |context|
        composer_mentions.buildCandidates(&self.companion_roster, context, query, &self.file_search_controller.companions)
    else
        0;
    const query_changed = self.file_search_controller.last_query == null or
        !std.mem.eql(u8, self.file_search_controller.last_query.?, query);
    if (!query_changed) return;

    self.file_search_controller.clearQuery(self.allocator);
    self.file_search_controller.last_query = self.allocator.dupe(u8, query) catch {
        self.clearFileSearch();
        return;
    };

    var search_results = self.file_search_controller.finder.?.search(self.allocator, query, 8) catch {
        self.file_search_controller.clearResults(self.allocator);
        self.setSidebarNotice("File search failed.");
        return;
    };
    defer search_results.deinit(self.allocator);

    self.file_search_controller.setResults(self.allocator, &search_results) catch {
        self.file_search_controller.clearResults(self.allocator);
        self.setSidebarNotice("Failed to update file search results.");
    };
}

pub fn hasActiveFileSearch(self: anytype) bool {
    return self.file_search_controller.visible;
}

pub fn fileSearchResults(self: anytype) []const Result {
    return self.file_search_controller.results.items;
}

pub fn fileSearchIsScanning(self: anytype) bool {
    if (self.file_search_controller.finder) |*finder| {
        return finder.isScanning();
    }
    return false;
}

/// Companion rows offered for the current `@` token (before the files).
pub fn fileSearchCompanionRows(self: anytype) []const composer_mentions.Candidate {
    return self.file_search_controller.companions[0..self.file_search_controller.companion_count];
}

/// Companion rows plus file results.
pub fn fileSearchRowCount(self: anytype) usize {
    return self.file_search_controller.companion_count + self.file_search_controller.results.items.len;
}

/// Selected row across companions then files.
pub fn fileSearchSelectedIndex(self: anytype) usize {
    const count = fileSearchRowCount(self);
    if (count == 0) return 0;
    return @min(self.file_search_controller.selected_index, count - 1);
}

pub fn moveFileSearchSelection(self: anytype, delta: i32) bool {
    if (!self.file_search_controller.visible) return false;
    const count = fileSearchRowCount(self);
    if (count == 0) return false;

    const current: i32 = @intCast(self.fileSearchSelectedIndex());
    const max_index: i32 = @intCast(count - 1);
    const next = std.math.clamp(current + delta, 0, max_index);
    if (next == current) return true;
    self.file_search_controller.selected_index = @intCast(next);
    return true;
}

pub fn acceptPrimaryFileSearchResult(self: anytype) bool {
    return self.selectFileSearchResult(self.fileSearchSelectedIndex());
}

/// Accepts row `index`: a companion inserts `@Name ` (out-of-scope ones only
/// dismiss), a file inserts `@path `.
pub fn selectFileSearchResult(self: anytype, index: usize) bool {
    if (!self.file_search_controller.visible) return false;
    const token = self.file_search_controller.token orelse return false;
    const companion_count = self.file_search_controller.companion_count;
    if (index < companion_count) {
        const candidate = self.file_search_controller.companions[index];
        if (candidate.disabled or candidate.index >= self.companion_roster.count) {
            self.clearFileSearch();
            return true;
        }
        const name = self.companion_roster.entries[candidate.index].name.slice();
        const current = self.currentDraft();
        const next = std.fmt.allocPrint(self.allocator, "{s}@{s} {s}", .{ current[0..token.at_start], name, current[token.end..] }) catch return false;
        defer self.allocator.free(next);
        self.setDraft(next);
        self.clearFileSearch();
        return true;
    }
    const file_index = index - companion_count;
    if (file_index >= self.file_search_controller.results.items.len) return false;

    const draft = self.currentDraft();
    const choice = self.file_search_controller.results.items[file_index];
    // The displayed alias is not necessarily a filesystem path: attached
    // folders need no symlinks, and the agent's cwd can be another root.
    const replacement = std.fmt.allocPrint(self.allocator, "@{s} ", .{choice.path}) catch return false;
    defer self.allocator.free(replacement);

    const next_draft = std.fmt.allocPrint(
        self.allocator,
        "{s}{s}{s}",
        .{
            draft[0..token.at_start],
            replacement,
            draft[token.end..],
        },
    ) catch return false;
    defer self.allocator.free(next_draft);

    self.setDraft(next_draft);
    if (self.file_search_controller.last_query) |query| {
        if (self.file_search_controller.finder) |*finder| {
            finder.trackQuery(self.allocator, query, choice.path);
        }
    }
    self.clearFileSearch();
    return true;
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
    self.file_search_controller.companion_count = 0;
    self.file_search_controller.clearQuery(self.allocator);
    self.file_search_controller.clearResults(self.allocator);
}

pub fn trailingFileSearchToken(draft: []const u8) ?Token {
    if (draft.len == 0) return null;
    if (std.ascii.isWhitespace(draft[draft.len - 1])) return null;

    var token_start = draft.len;
    while (token_start > 0 and !std.ascii.isWhitespace(draft[token_start - 1])) {
        token_start -= 1;
    }

    if (draft[token_start] != '@') return null;
    return .{
        .at_start = token_start,
        .query_start = token_start + 1,
        .end = draft.len,
    };
}

test "file mention selection uses the real path rather than the folder display alias" {
    const clear_search = clearFileSearch;
    const Composer = struct {
        allocator: std.mem.Allocator,
        file_search_controller: State = .{},
        companion_roster: @import("companion_roster.zig") = .{},
        draft: []u8,

        pub fn currentDraft(self: *@This()) []const u8 {
            return self.draft;
        }

        pub fn setDraft(self: *@This(), value: []const u8) void {
            const next = self.allocator.dupe(u8, value) catch @panic("out of memory");
            self.allocator.free(self.draft);
            self.draft = next;
        }

        pub fn clearFileSearch(self: *@This()) void {
            clear_search(self);
        }
    };

    const allocator = std.testing.allocator;
    const paths = [_][]const u8{ "/projects/api/src/main.zig", "/projects/docs folder/src/main.zig" };
    for (paths, 0..) |path, index| {
        var composer: Composer = .{ .allocator = allocator, .draft = try allocator.dupe(u8, "Review @main") };
        defer allocator.free(composer.draft);
        defer composer.file_search_controller.deinit(allocator);
        for (paths, 0..) |candidate, result_index| {
            try composer.file_search_controller.results.append(allocator, .{
                .path = try allocator.dupe(u8, candidate),
                .relative_path = try allocator.dupe(u8, if (result_index == 0) "api/src/main.zig" else "docs/src/main.zig"),
                .file_name = try allocator.dupe(u8, "main.zig"),
            });
        }
        composer.file_search_controller.visible = true;
        composer.file_search_controller.token = trailingFileSearchToken(composer.draft);
        try std.testing.expect(selectFileSearchResult(&composer, index));
        const expected = try std.fmt.allocPrint(allocator, "Review @{s} ", .{path});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, composer.draft);
        try std.testing.expect(!composer.file_search_controller.visible);
        try std.testing.expectEqual(@as(usize, 0), composer.file_search_controller.results.items.len);
    }
}

test "@ picker lists companion rows before files and accepts one as @Name" {
    const clear_search = clearFileSearch;
    const Composer = struct {
        allocator: std.mem.Allocator,
        file_search_controller: State = .{},
        companion_roster: @import("companion_roster.zig") = .{},
        draft: []u8,

        pub fn currentDraft(self: *@This()) []const u8 {
            return self.draft;
        }

        pub fn setDraft(self: *@This(), value: []const u8) void {
            const next = self.allocator.dupe(u8, value) catch @panic("out of memory");
            self.allocator.free(self.draft);
            self.draft = next;
        }

        pub fn clearFileSearch(self: *@This()) void {
            clear_search(self);
        }
    };
    const allocator = std.testing.allocator;
    var composer: Composer = .{ .allocator = allocator, .draft = try allocator.dupe(u8, "@O") };
    defer allocator.free(composer.draft);
    defer composer.file_search_controller.deinit(allocator);
    composer.companion_roster.loaded = true;
    composer.companion_roster.count = 2;
    composer.companion_roster.entries[0].id.set("cmp_otto");
    composer.companion_roster.entries[0].name.set("Otto");
    composer.companion_roster.entries[1].id.set("cmp_kai");
    composer.companion_roster.entries[1].name.set("Kai");
    composer.companion_roster.entries[1].scope = .selected;
    composer.file_search_controller.companion_count = composer_mentions.buildCandidates(&composer.companion_roster, .{ .workspace_id = "ws_verde", .thread_id = "thr" }, "", &composer.file_search_controller.companions);
    try composer.file_search_controller.results.append(allocator, .{
        .path = try allocator.dupe(u8, "/p/Otto.md"),
        .relative_path = try allocator.dupe(u8, "Otto.md"),
        .file_name = try allocator.dupe(u8, "Otto.md"),
    });
    composer.file_search_controller.visible = true;
    composer.file_search_controller.token = trailingFileSearchToken(composer.draft);
    try std.testing.expectEqual(@as(usize, 3), fileSearchRowCount(&composer));
    // Row 1 is Kai, out of scope: accepting only dismisses.
    try std.testing.expect(fileSearchCompanionRows(&composer)[1].disabled);
    composer.file_search_controller.selected_index = 9;
    try std.testing.expectEqual(@as(usize, 2), fileSearchSelectedIndex(&composer));
    try std.testing.expect(selectFileSearchResult(&composer, 0));
    try std.testing.expectEqualStrings("@Otto ", composer.draft);
    try std.testing.expect(!composer.file_search_controller.visible);
}
