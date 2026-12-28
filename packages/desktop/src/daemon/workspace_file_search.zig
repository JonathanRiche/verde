//! Repository-relative file search for detached clients. A bounded daemon-owned
//! fff index cache shares the desktop search engine without GUI state or history.
//! Cold/unavailable indexes fall back to the bounded git listing/directory walk.

const std = @import("std");

const git_changes = @import("git_changes.zig");

pub const MAX_QUERY_BYTES: usize = 256;
pub const DEFAULT_LIMIT: usize = 20;
pub const MAX_LIMIT: usize = 100;
/// Hard cap on candidates considered by the fallback listing.
const MAX_CANDIDATES: usize = 200_000;
/// Walk budget (directory entries visited) for non-git roots.
const MAX_WALK_ENTRIES: usize = 60_000;
const MAX_WALK_DEPTH: usize = 16;
const GIT_TIMEOUT_MS: i64 = 3000;

const SKIPPED_DIRECTORIES = [_][]const u8{
    ".git",    ".hg",    ".svn", "node_modules", ".zig-cache",  "zig-cache",     "zig-out",
    "zig-pkg", "target", "dist", "build",        ".next",       ".nuxt",         ".turbo",
    ".cache",  ".venv",  "venv", "__pycache__",  ".mypy_cache", ".pytest_cache", ".gradle",
    ".idea",   "vendor", "Pods", ".direnv",      "coverage",
};

pub const Source = enum { git, walk, fff };

pub const Match = struct {
    /// Slash-separated path relative to the search root.
    path: []const u8,
    file_name: []const u8,
};

pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    files: []Match,
    total_files: usize,
    truncated: bool,
    source: Source,

    pub fn deinit(self: *Results) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const SearchError = error{ SearchUnavailable, OutOfMemory };

/// Owned by one daemon; callers serialize access independently of its main lock.
/// Entries are keyed by the resolved repository cwd, never by a client path.
/// No disk cache or query history is written, and eviction stops index watchers.
pub const IndexCache = struct {
    entries: [4]?Entry = @splat(null),
    next: usize = 0,
    const Finder = @import("../workspace/file_search.zig").Finder;
    const Entry = struct { root: []u8, finder: Finder };

    pub fn deinit(self: *IndexCache, allocator: std.mem.Allocator) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            entry.finder.deinit();
            allocator.free(entry.root);
            slot.* = null;
        };
    }

    /// Null means the caller should run the fallback after releasing its cache lock.
    pub fn searchIndexed(self: *IndexCache, allocator: std.mem.Allocator, root: []const u8, query: []const u8, limit: usize) error{OutOfMemory}!?Results {
        const finder = self.get(allocator, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (finder.isScanning()) return null;
        var indexed = finder.search(allocator, query, @max(1, @min(limit, MAX_LIMIT))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer indexed.deinit(allocator);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var files: std.ArrayList(Match) = .empty;
        for (indexed.items) |item| {
            const path = try arena.dupe(u8, item.relative_path);
            if (!normalizeIndexedPath(path, std.fs.path.sep)) continue;
            try files.append(arena, .{
                .path = path,
                .file_name = try arena.dupe(u8, item.file_name),
            });
        }
        return .{ .arena = arena_state, .files = try files.toOwnedSlice(arena), .total_files = indexed.total_files, .truncated = false, .source = .fff };
    }

    fn get(self: *IndexCache, allocator: std.mem.Allocator, root: []const u8) !*Finder {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (std.mem.eql(u8, entry.root, root)) return &entry.finder;
        };
        const path = try allocator.dupe(u8, root);
        errdefer allocator.free(path);
        var finder = try Finder.initEphemeral(allocator, root);
        errdefer finder.deinit();
        const slot = &self.entries[self.next];
        if (slot.*) |*entry| {
            entry.finder.deinit();
            allocator.free(entry.root);
        }
        slot.* = .{ .root = path, .finder = finder };
        self.next = (self.next + 1) % self.entries.len;
        return &slot.*.?.finder;
    }
};

/// Search `root` (an absolute directory already resolved from a trusted
/// repository binding) for files matching `query`. Returned paths are always
/// relative to `root`, never absolute and never contain `..` segments.
pub fn search(
    allocator: std.mem.Allocator,
    root: []const u8,
    query: []const u8,
    limit: usize,
) SearchError!Results {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var candidates: std.ArrayList([]const u8) = .empty;
    var truncated = false;
    var source: Source = .git;
    const listed = gitListFiles(arena, root, &candidates, &truncated) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    if (!listed) {
        source = .walk;
        candidates.clearRetainingCapacity();
        truncated = false;
        walkListFiles(arena, root, &candidates, &truncated) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SearchUnavailable,
        };
    }

    const bounded_limit = @max(@as(usize, 1), @min(limit, MAX_LIMIT));
    const files = try rank(arena, candidates.items, query, bounded_limit);
    return .{
        .arena = arena_state,
        .files = files,
        .total_files = candidates.items.len,
        .truncated = truncated,
        .source = source,
    };
}

/// Returns false when `root` is not inside a usable git work tree.
fn gitListFiles(
    arena: std.mem.Allocator,
    root: []const u8,
    out: *std.ArrayList([]const u8),
    truncated: *bool,
) !bool {
    var git = git_changes.Git.init(arena) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    defer git.deinit();
    // The list would name the files of whatever folder the repository's settings
    // call its checkout.
    if (try git_changes.repoToplevel(&git, root) == null) return false;
    // Running inside `root` scopes output to that subtree with paths relative to
    // it, which is exactly the mention namespace.
    const result = git.run(root, &.{ "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--deduplicate" }, .{ .timeout_ms = GIT_TIMEOUT_MS }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    if (!result.ok()) return false;
    var entries = std.mem.splitScalar(u8, result.stdout, 0);
    while (entries.next()) |entry| {
        if (!safeRelativePath(entry)) continue;
        if (out.items.len >= MAX_CANDIDATES) {
            truncated.* = true;
            break;
        }
        try out.append(arena, entry);
    }
    // An empty listing usually means `root` sits in an ignored directory of
    // an enclosing repository (or is an empty repo); walk it instead.
    return out.items.len != 0;
}

fn walkListFiles(
    arena: std.mem.Allocator,
    root: []const u8,
    out: *std.ArrayList([]const u8),
    truncated: *bool,
) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var visited: usize = 0;
    while (walker.next(io) catch null) |entry| {
        visited += 1;
        if (visited > MAX_WALK_ENTRIES or out.items.len >= MAX_CANDIDATES) {
            truncated.* = true;
            break;
        }
        switch (entry.kind) {
            .directory => if (entry.depth() >= MAX_WALK_DEPTH or skippedDirectory(entry.basename)) walker.leave(io),
            .file => {
                const path = std.mem.sliceTo(entry.path, 0);
                const owned = try arena.dupe(u8, path);
                if (!normalizeIndexedPath(owned, std.fs.path.sep)) continue;
                try out.append(arena, owned);
            },
            else => {},
        }
    }
}

fn skippedDirectory(name: []const u8) bool {
    for (SKIPPED_DIRECTORIES) |skipped| if (std.mem.eql(u8, name, skipped)) return true;
    return false;
}

// fff emits native path separators; the RPC namespace is always slash-separated.
fn normalizeIndexedPath(path: []u8, separator: u8) bool {
    if (separator == '\\') {
        if (path.len >= 2 and path[1] == ':') return false;
        for (path) |*byte| if (byte.* == '\\') {
            byte.* = '/';
        };
    }
    return safeRelativePath(path);
}

/// Defense in depth: only emit plain relative slash paths.
fn safeRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path.len > 4096) return false;
    for (path) |byte| if (byte < 0x20 or byte == '\\' or byte == 0x7f) return false;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, "..") or std.mem.eql(u8, segment, ".")) return false;
    }
    return true;
}

const Scored = struct { path: []const u8, score: i32 };

fn rank(arena: std.mem.Allocator, candidates: []const []const u8, query: []const u8, limit: usize) ![]Match {
    var scored: std.ArrayList(Scored) = .empty;
    for (candidates) |path| {
        const value = score(path, query) orelse continue;
        try scored.append(arena, .{ .path = path, .score = value });
    }
    std.mem.sort(Scored, scored.items, {}, struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            if (a.path.len != b.path.len) return a.path.len < b.path.len;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    const count = @min(limit, scored.items.len);
    const matches = try arena.alloc(Match, count);
    for (scored.items[0..count], matches) |item, *match| {
        match.* = .{ .path = item.path, .file_name = std.fs.path.basenamePosix(item.path) };
    }
    return matches;
}

fn isBoundary(path: []const u8, index: usize) bool {
    if (index == 0) return true;
    const previous = path[index - 1];
    if (previous == '/' or previous == '_' or previous == '-' or previous == '.' or previous == ' ') return true;
    return std.ascii.isLower(previous) and std.ascii.isUpper(path[index]);
}

/// Case-insensitive subsequence score favoring basename, prefix, contiguous
/// and word-boundary matches; null when `query` is not a subsequence.
pub fn score(path: []const u8, query: []const u8) ?i32 {
    const name_start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    const name = path[name_start..];
    // Shorter, shallower paths win ties naturally.
    var total: i32 = -@as(i32, @intCast(@min(path.len, 200)));
    if (query.len == 0) return total;

    if (std.ascii.eqlIgnoreCase(name, query)) total += 1000;
    if (std.ascii.startsWithIgnoreCase(name, query)) total += 400;
    if (std.ascii.findIgnoreCase(name, query) != null) total += 250;
    if (std.ascii.findIgnoreCase(path, query) != null) total += 120;

    // Prefer matching entirely inside the basename when the query has no '/'.
    const has_slash = std.mem.indexOfScalar(u8, query, '/') != null;
    const in_name = if (!has_slash) subsequenceScore(path, name_start, query) else null;
    if (in_name) |value| return total + value + 80;
    const anywhere = subsequenceScore(path, 0, query) orelse return null;
    return total + anywhere;
}

fn subsequenceScore(path: []const u8, start: usize, query: []const u8) ?i32 {
    var total: i32 = 0;
    var qi: usize = 0;
    var run: i32 = 0;
    var last: ?usize = null;
    var index = start;
    while (index < path.len and qi < query.len) : (index += 1) {
        if (std.ascii.toLower(path[index]) != std.ascii.toLower(query[qi])) {
            continue;
        }
        total += 16;
        if (last) |previous| {
            if (previous + 1 == index) {
                run += 1;
                total += 8 * run;
            } else {
                run = 0;
                total -= @intCast(@min(index - previous - 1, 12));
            }
        }
        if (isBoundary(path, index)) total += 12;
        last = index;
        qi += 1;
    }
    return if (qi == query.len) total else null;
}

test "unsafe relative paths are never emitted" {
    for ([_][]const u8{ "", "/etc/passwd", "../x", "a/../b", "a//b", "a\\b", "a\nb", "./a" }) |path| {
        try std.testing.expect(!safeRelativePath(path));
    }
    try std.testing.expect(safeRelativePath("dir/my file.ts"));
}

test "indexed paths normalize Windows separators without accepting absolute or parent paths" {
    var windows = "src\\main.zig".*;
    try std.testing.expect(normalizeIndexedPath(&windows, '\\'));
    try std.testing.expectEqualStrings("src/main.zig", &windows);
    var linux = "src\\main.zig".*;
    try std.testing.expect(!normalizeIndexedPath(&linux, '/'));
    var drive = "C:\\private.txt".*;
    try std.testing.expect(!normalizeIndexedPath(&drive, '\\'));
    var parent = "..\\private.txt".*;
    try std.testing.expect(!normalizeIndexedPath(&parent, '\\'));
    var unc = "\\\\server\\private.txt".*;
    try std.testing.expect(!normalizeIndexedPath(&unc, '\\'));
}

test "walkListFiles lists nested files with normalized slash paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "nested/dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/dir/hello.txt", .data = "hi" });

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var out: std.ArrayList([]const u8) = .empty;
    var truncated = false;
    try walkListFiles(arena, root, &out, &truncated);
    try std.testing.expect(!truncated);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("nested/dir/hello.txt", out.items[0]);
}
