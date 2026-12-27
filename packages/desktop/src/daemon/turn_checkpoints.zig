//! Turn checkpoints: per-file before/after copies of exactly what one chat
//! turn changed, and the file half of a rewind (plan, restore, revert).
//!
//! Capture rides on the attribution snapshots in `git_changes`: the start and
//! end snapshots copy every dirty file into the private object store
//! (`checkpoint_store`) while hashing it. At the end of a turn `build` turns
//! the two snapshots into one record per changed path:
//! - changed = dirty paths whose hash changed, dirty-at-start paths that are
//!   clean now, and paths changed by commits the turn made (HEAD moved);
//! - before = the start copy, or for a path clean at start its HEAD content
//!   with checkout filters applied (`git cat-file --filters`), or absent when
//!   git confirms HEAD doesn't have it (a failed lookup is unrestorable) and
//!   it wasn't ignored; `new_file` says whether that is certain;
//! - after = the end copy, or the current bytes for a path clean now;
//! - attribution = the ledger's decision (mine / shared / unclear / theirs).
//!
//! A rewind never writes a file whose current content is not exactly what
//! this chat left (`planFile` → `restore`), never follows a symbolic link,
//! writes each file atomically (temp file in the same directory, fsync,
//! rename) and records an undo copy of every file before touching it. It never
//! deletes a path that is, or may be, the same file as another name that has
//! to stay (`otherSpelling`): `foo.txt` and `Foo.txt` on many disks.
//!
//! Runs git with no locks held; owns no locks.

const std = @import("std");

const checkpoint_store = @import("checkpoint_store.zig");
const git_changes = @import("git_changes.zig");

const log = std.log.scoped(.turn_checkpoints);

pub const Image = checkpoint_store.Image;
pub const Oid = checkpoint_store.Oid;
pub const Attribution = git_changes.Attribution;

/// Paths recorded per repository per turn; beyond it paths are recorded as
/// unrestorable so the preview still lists them.
pub const MAX_FILES_PER_REPO: usize = 1000;
/// `git cat-file --filters` processes one checkpoint may run for files that
/// were clean when the turn started.
pub const MAX_HEAD_READS: usize = 300;
const PATHSPEC_CHUNK: usize = 100;

pub const FileRecord = struct {
    root: []const u8,
    path: []const u8,
    base_head: ?[]const u8,
    before: Image,
    after: Image,
    attribution: Attribution,
    /// `before` is absent and the start snapshot proves it: git listed neither
    /// the file nor a folder around it that it had not looked into.
    new_file: bool = false,
};

pub const BuildOptions = struct {
    /// Wall-clock budget for HEAD reads (ms).
    time_budget_ms: i64 = 10_000,
};

/// Changed paths per repository: hash changed between the snapshots, dirty
/// at start but clean now, or changed by commits made during the turn.
/// `committed` are the `changedBetween(start.head, end.head)` lists.
pub fn changedPaths(
    arena: std.mem.Allocator,
    start: *const git_changes.TurnSnapshot,
    end: *const git_changes.TurnSnapshot,
    committed: []const git_changes.RepoPaths,
) ![]git_changes.RepoPaths {
    var out: std.ArrayList(git_changes.RepoPaths) = .empty;
    for (end.repos) |*end_repo| {
        if (!end_repo.complete) continue;
        const start_repo = start.find(end_repo.root) orelse continue;
        if (!start_repo.complete) continue;
        var set: std.StringArrayHashMapUnmanaged(void) = .empty;
        var end_it = end_repo.files.iterator();
        while (end_it.next()) |entry| {
            const before = start_repo.files.get(entry.key_ptr.*);
            if (before != null and before.? == entry.value_ptr.*) continue;
            try set.put(arena, entry.key_ptr.*, {});
        }
        var start_it = start_repo.files.iterator();
        while (start_it.next()) |entry| {
            if (!end_repo.files.contains(entry.key_ptr.*)) try set.put(arena, entry.key_ptr.*, {});
        }
        for (committed) |item| {
            // Without a known start commit the list is every file in HEAD.
            if (start_repo.head_unknown) break;
            if (!std.mem.eql(u8, item.root, end_repo.root)) continue;
            for (item.paths) |path| try set.put(arena, path, {});
        }
        if (set.count() == 0) continue;
        // Owned by `arena`: the snapshots are freed before the records are.
        const paths = try arena.alloc([]const u8, set.count());
        for (set.keys(), paths) |path, *slot| slot.* = try arena.dupe(u8, path);
        std.mem.sort([]const u8, paths, {}, lessThanString);
        try out.append(arena, .{ .root = try arena.dupe(u8, end_repo.root), .paths = paths });
    }
    return out.items;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Build the checkpoint records for one ended turn. Both snapshots must have
/// been captured with the store (`captureSnapshotWith`). Runs git; call with
/// no locks held.
pub fn build(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    store: checkpoint_store.Store,
    start: *const git_changes.TurnSnapshot,
    end: *const git_changes.TurnSnapshot,
    changed: []const git_changes.RepoPaths,
    decisions: *const git_changes.Decisions,
    options: BuildOptions,
) ![]FileRecord {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var git = try git_changes.Git.init(arena);
    defer git.deinit();
    git.runs_filters = false;
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, options.time_budget_ms) * std.time.ns_per_ms;
    var head_reads: usize = 0;

    var records: std.ArrayList(FileRecord) = .empty;
    for (changed) |repo_paths| {
        const start_repo = start.find(repo_paths.root) orelse continue;
        const end_repo = end.find(repo_paths.root) orelse continue;
        const root = repo_paths.root;
        const base_head: ?[]const u8 = if (start_repo.head) |head| try arena.dupe(u8, head) else null;

        // HEAD content for paths that were clean at start.
        var clean_paths: std.ArrayList([]const u8) = .empty;
        for (repo_paths.paths, 0..) |path, index| {
            if (index >= MAX_FILES_PER_REPO) break;
            if (!start_repo.images.contains(path)) try clean_paths.append(arena, path);
        }
        var in_head: TreeLookup = .{};
        var filtered: std.StringHashMapUnmanaged(void) = .empty;
        if (base_head) |head| if (clean_paths.items.len != 0) {
            in_head = try treeEntries(arena, &git, root, head, clean_paths.items);
            filtered = try filteredPaths(arena, &git, root, clean_paths.items);
        };

        for (repo_paths.paths, 0..) |path, index| {
            const attribution = decisions.find(root, path) orelse .mine;
            if (index >= MAX_FILES_PER_REPO) {
                try records.append(arena, .{
                    .root = root,
                    .path = path,
                    .base_head = base_head,
                    .before = .unrestorable("too many files changed"),
                    .after = .unrestorable("too many files changed"),
                    .attribution = attribution,
                });
                continue;
            }
            const after: Image = end_repo.images.get(path) orelse currentImage(gpa, io, store, root, path);
            var new_file = false;
            const before: Image = start_repo.images.get(path) orelse blk: {
                if (start_repo.head_unknown) break :blk Image.unrestorable("git could not read the last commit");
                if (in_head.failed.contains(path)) break :blk Image.unrestorable("git could not look it up");
                const entry = in_head.entries.get(path) orelse {
                    // Ignored files are not in the snapshot, but they were there.
                    if (start_repo.hidden.paths.contains(path)) break :blk Image.unrestorable("ignored by git before, so no copy was saved");
                    // Not tracked then, so only this snapshot knows the old name.
                    const spelled = if (spellingMatters(io, root, path)) renamedByCase(io, start_repo, path) else StartNames{};
                    if (spelled.file != .none) break :blk Image.unrestorable(SAME_FILE_REASON);
                    new_file = spelled.folder == .none and !maybeUnlisted(start_repo, &in_head, path);
                    break :blk Image.absent;
                };
                switch (entry.kind) {
                    .symlink => break :blk Image.unrestorable("symbolic link"),
                    .submodule => break :blk Image.unrestorable("submodule"),
                    .blob => {},
                }
                if (filtered.contains(path)) break :blk Image.unrestorable("uses a git filter (LFS)");
                if (head_reads >= MAX_HEAD_READS) break :blk Image.unrestorable("too many files changed");
                if (std.Io.Clock.awake.now(io).nanoseconds > deadline) break :blk Image.unrestorable("copy timed out");
                head_reads += 1;
                break :blk headImage(&git, gpa, io, store, root, path, entry);
            };
            if (Image.sameContent(before, after)) continue;
            try records.append(arena, .{
                .root = root,
                .path = path,
                .base_head = base_head,
                .before = before,
                .after = after,
                .attribution = attribution,
                .new_file = new_file,
            });
        }
    }
    return records.items;
}

/// Whether `path` could have been there at the start without git listing it:
/// inside an ignored folder, another repository or a submodule. A submodule
/// whose files git lists now was itself changed, so `in_head` has it.
fn maybeUnlisted(start_repo: *const git_changes.RepoSnapshot, in_head: *const TreeLookup, path: []const u8) bool {
    if (start_repo.hidden.unknown) return true;
    var folder = path;
    while (std.mem.lastIndexOfScalar(u8, folder, '/')) |slash| {
        folder = path[0..slash];
        if (start_repo.hidden.paths.contains(folder)) return true;
        if (start_repo.images.get(folder)) |image| if (image.kind == .unrestorable) return true;
        if (in_head.entries.get(folder)) |entry| if (entry.kind == .submodule) return true;
    }
    return false;
}

const StartNames = struct { file: Spelling = .none, folder: Spelling = .none };

/// Whether the snapshot has `path`, or an ignored folder around it, under a
/// name that differs only by letter case and is the same on disk.
fn renamedByCase(io: std.Io, start_repo: *const git_changes.RepoSnapshot, path: []const u8) StartNames {
    const root = start_repo.root;
    var file = sameAsAny(io, root, path, start_repo.images.keys());
    var folder: Spelling = .none;
    var hidden = start_repo.hidden.paths.keyIterator();
    while (hidden.next()) |name| {
        if (file == .none) file = sameAsAny(io, root, path, name[0..1]);
        var end = path.len;
        while (folder == .none) {
            end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse break;
            folder = sameAsAny(io, root, path[0..end], name[0..1]);
        }
    }
    return .{ .file = file, .folder = folder };
}

const TreeEntry = struct {
    kind: enum { blob, symlink, submodule },
    oid: []const u8,
    executable: bool,
};

pub const TreeLookup = struct {
    entries: std.StringHashMapUnmanaged(TreeEntry) = .empty,
    /// Paths git did not answer for. A path in neither map is not in the tree.
    failed: std.StringHashMapUnmanaged(void) = .empty,
    /// Git timed out or could not run; asking again would wait as long.
    gave_up: bool = false,

    fn fail(self: *TreeLookup, arena: std.mem.Allocator, paths: []const []const u8) !void {
        for (paths) |path| try self.failed.put(arena, path, {});
    }
};

/// `ls-tree` entries for `paths` at `head` (literal pathspecs).
pub fn treeEntries(arena: std.mem.Allocator, git: *git_changes.Git, root: []const u8, head: []const u8, paths: []const []const u8) !TreeLookup {
    var out: TreeLookup = .{};
    var start: usize = 0;
    while (start < paths.len) : (start += PATHSPEC_CHUNK) {
        const chunk = paths[start..@min(paths.len, start + PATHSPEC_CHUNK)];
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "ls-tree", "-r", "-z", "--full-tree", head, "--" });
        try args.appendSlice(arena, chunk);
        const result = git.run(root, args.items, .{}) catch {
            try out.fail(arena, paths[start..]);
            out.gave_up = true;
            break;
        };
        // Every record ends in NUL; anything else is a cut-off answer.
        if (!result.ok() or (result.stdout.len != 0 and result.stdout[result.stdout.len - 1] != 0)) {
            try out.fail(arena, chunk);
            continue;
        }
        var it = std.mem.splitScalar(u8, result.stdout, 0);
        while (it.next()) |record| {
            // "<mode> SP <type> SP <oid> TAB <path>"
            const tab = std.mem.indexOfScalar(u8, record, '\t') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, record[0..tab], ' ');
            const mode = fields.next() orelse continue;
            _ = fields.next() orelse continue;
            const oid = fields.next() orelse continue;
            const kind: @FieldType(TreeEntry, "kind") = if (std.mem.eql(u8, mode, "120000"))
                .symlink
            else if (std.mem.eql(u8, mode, "160000"))
                .submodule
            else
                .blob;
            try out.entries.put(arena, record[tab + 1 ..], .{ .kind = kind, .oid = oid, .executable = std.mem.eql(u8, mode, "100755") });
        }
    }
    return out;
}

/// Paths with a `filter` attribute (LFS and similar): unrestorable in v1.
fn filteredPaths(arena: std.mem.Allocator, git: *git_changes.Git, root: []const u8, paths: []const []const u8) !std.StringHashMapUnmanaged(void) {
    var out: std.StringHashMapUnmanaged(void) = .empty;
    var start: usize = 0;
    while (start < paths.len) : (start += PATHSPEC_CHUNK) {
        const chunk = paths[start..@min(paths.len, start + PATHSPEC_CHUNK)];
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "check-attr", "-z", "filter", "--" });
        try args.appendSlice(arena, chunk);
        const result = git.run(root, args.items, .{}) catch {
            // Unknown: treat every path as filtered rather than risk a wrong copy.
            for (chunk) |path| try out.put(arena, path, {});
            continue;
        };
        if (!result.ok()) {
            for (chunk) |path| try out.put(arena, path, {});
            continue;
        }
        // "<path> NUL filter NUL <value> NUL"
        var it = std.mem.splitScalar(u8, result.stdout, 0);
        while (it.next()) |path| {
            if (path.len == 0) break;
            _ = it.next() orelse break;
            const value = it.next() orelse break;
            if (!std.mem.eql(u8, value, "unspecified") and !std.mem.eql(u8, value, "unset")) try out.put(arena, path, {});
        }
    }
    return out;
}

/// HEAD content of a path as checkout would write it.
fn headImage(git: *git_changes.Git, gpa: std.mem.Allocator, io: std.Io, store: checkpoint_store.Store, root: []const u8, path: []const u8, entry: TreeEntry) Image {
    const path_arg = std.fmt.allocPrint(git.arena, "--path={s}", .{path}) catch return .unrestorable("out of memory");
    const result = git.run(root, &.{ "cat-file", "--filters", path_arg, entry.oid }, .{}) catch return .unrestorable("git unavailable");
    if (!result.ok()) return .unrestorable("git could not read it");
    if (result.stdout.len > checkpoint_store.MAX_BLOB_BYTES) return .unrestorable("larger than 16 MiB");
    const oid = store.put(gpa, io, result.stdout) catch return .unrestorable("checkpoint store unavailable");
    return .blob(oid, if (entry.executable) 0o755 else 0o644);
}

/// Current bytes of a working-tree path, copied into the store.
pub fn currentImage(gpa: std.mem.Allocator, io: std.Io, store: checkpoint_store.Store, root: []const u8, path: []const u8) Image {
    var current = readCurrent(gpa, io, root, path);
    defer current.deinit(gpa);
    const bytes = current.bytes orelse return current.image;
    _ = store.put(gpa, io, bytes) catch return .unrestorable("checkpoint store unavailable");
    return current.image;
}

pub const Current = struct {
    image: Image,
    bytes: ?[]u8 = null,

    pub fn deinit(self: *Current, gpa: std.mem.Allocator) void {
        if (self.bytes) |bytes| gpa.free(bytes);
        self.bytes = null;
    }
};

/// What `root/path` holds now. Never follows a symbolic link at the path.
pub fn readCurrent(gpa: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) Current {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = joinPath(&buf, root, path) orelse return .{ .image = .unrestorable("path too long") };
    const stat = std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .image = .absent },
        else => return .{ .image = .unrestorable("unreadable") },
    };
    switch (stat.kind) {
        .file => {},
        .sym_link => return .{ .image = .unrestorable("symbolic link") },
        .directory => return .{ .image = .unrestorable("a folder now") },
        else => return .{ .image = .unrestorable("special file") },
    }
    if (stat.size > checkpoint_store.MAX_BLOB_BYTES) return .{ .image = .unrestorable("larger than 16 MiB") };
    var file = std.Io.Dir.cwd().openFile(io, absolute, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .image = .absent },
        else => return .{ .image = .unrestorable("unreadable") },
    };
    defer file.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    const bytes = reader.interface.allocRemaining(gpa, .limited(checkpoint_store.MAX_BLOB_BYTES + 1)) catch return .{ .image = .unrestorable("unreadable") };
    if (bytes.len > checkpoint_store.MAX_BLOB_BYTES) {
        gpa.free(bytes);
        return .{ .image = .unrestorable("larger than 16 MiB") };
    }
    const mode = checkpoint_store.modeFromPermissions(stat.permissions);
    return .{ .image = .blob(checkpoint_store.blobOid(bytes), mode), .bytes = bytes };
}

fn joinPath(buf: []u8, root: []const u8, path: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.trimEnd(u8, root, "/"), path }) catch null;
}

// ---------------------------------------------------------------------------
// Plan

/// One turn's records for one path, oldest turn first.
pub const PathHistory = struct {
    root: []const u8,
    path: []const u8,
    records: []const FileRecord,
};

pub const FileStatus = enum {
    /// Current content is what this chat left; restore it (ticked when the
    /// chat's edit was confidently its own).
    restore,
    /// Already back to how it was before the first rewound turn.
    already,
    /// Changed since by someone else (or between this chat's turns): kept.
    changed_since,
    /// Another chat's running turn reported editing it: excluded.
    busy,
    /// Another chat made this change during the turn: kept.
    other_chat,
    /// No usable copy (too large, link, filter, expired, damaged).
    unrestorable,
};

pub const Planned = struct {
    status: FileStatus,
    /// Before the first rewound turn that touched the path.
    target: Image,
    /// What the path holds at preview time.
    current: Image,
    /// Weakest attribution across the rewound turns.
    attribution: Attribution,
    reason: []const u8 = "",
    default_selected: bool = false,
};

/// Classify one path. `busy_by` is another chat currently editing it.
/// Objects the restore needs are checked with `store.has`.
pub fn planFile(io: std.Io, store: checkpoint_store.Store, history: PathHistory, current: Image, busy_by: ?[]const u8) Planned {
    const records = history.records;
    std.debug.assert(records.len != 0);
    const first = records[0];
    const last = records[records.len - 1];
    var attribution: Attribution = .mine;
    for (records) |record| {
        if (@backingInt(record.attribution) > @backingInt(attribution)) attribution = record.attribution;
    }
    var planned: Planned = .{ .status = .restore, .target = first.before, .current = current, .attribution = attribution };

    if (Image.sameContent(current, first.before)) {
        planned.status = .already;
        planned.reason = "already back to how it was";
        return planned;
    }
    if (busy_by != null) {
        planned.status = .busy;
        planned.reason = "another chat is editing this file right now";
        return planned;
    }
    if (current.kind == .unrestorable) {
        planned.status = .unrestorable;
        planned.reason = current.reason;
        return planned;
    }
    for (records) |record| {
        if (record.before.kind == .unrestorable) {
            planned.status = .unrestorable;
            planned.reason = record.before.reason;
            return planned;
        }
        if (record.after.kind == .unrestorable) {
            planned.status = .unrestorable;
            planned.reason = record.after.reason;
            return planned;
        }
    }
    if (first.before.kind == .blob and !store.has(io, first.before.oid)) {
        planned.status = .unrestorable;
        planned.reason = "the saved copy expired or is damaged";
        return planned;
    }
    if (attribution == .theirs) {
        planned.status = .other_chat;
        planned.reason = "another chat made this change while this chat was working";
        return planned;
    }
    var index: usize = 1;
    while (index < records.len) : (index += 1) {
        if (!Image.sameContent(records[index - 1].after, records[index].before)) {
            planned.status = .changed_since;
            planned.reason = "changed between this chat's turns";
            return planned;
        }
    }
    if (!Image.sameContent(current, last.after)) {
        planned.status = .changed_since;
        planned.reason = "changed since this chat's last edit";
        return planned;
    }
    planned.status = .restore;
    planned.default_selected = attribution == .mine;
    if (attribution == .shared) planned.reason = "another chat also edited this file at the same time";
    if (attribution == .unclear) planned.reason = "changed while another chat was also working; not sure it was this chat";
    if (planned.target.kind == .absent and !first.new_file) doubtDeletion(&planned);
    return planned;
}

/// Offer a deletion without ticking it.
pub fn doubtDeletion(planned: *Planned) void {
    planned.default_selected = false;
    if (planned.reason.len == 0) planned.reason = "not sure this chat created it";
}

// ---------------------------------------------------------------------------
// Restore

pub const WriteOutcome = enum {
    written,
    /// The file no longer holds the expected content; left untouched.
    changed,
    /// A parent folder is a symbolic link or not a folder; left untouched.
    unsafe_path,
    /// The saved copy is missing or damaged; left untouched.
    missing_copy,
    /// Deleting it could take away a file that must stay; left untouched.
    same_file,
    failed,
};

/// Replace `root/path`, which must still hold exactly `expected`, with
/// `target` (write or delete). Atomic per file, never through a link.
pub fn restoreFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: checkpoint_store.Store,
    root: []const u8,
    path: []const u8,
    expected: Image,
    target: Image,
) WriteOutcome {
    return restoreFileHashed(gpa, io, store, root, path, expected, target, &.{}, null);
}

/// `restoreFile`, also reporting the attribution hash of what was written
/// (`git_changes.contentHash`; unchanged for a delete). `others` are paths in
/// `root` that must stay; a delete is refused when `path` is one of them under
/// another spelling.
pub fn restoreFileHashed(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: checkpoint_store.Store,
    root: []const u8,
    path: []const u8,
    expected: Image,
    target: Image,
    others: []const []const u8,
    written_hash: ?*u64,
) WriteOutcome {
    if (!git_changes.validRelativePath(path)) return .unsafe_path;
    if (target.kind == .unrestorable or expected.kind == .unrestorable) return .missing_copy;
    switch (parentChain(io, root, path)) {
        .ok, .missing => {},
        .unsafe => return .unsafe_path,
    }
    // Load the copy first so a damaged object never leaves a half state.
    const bytes: ?[]u8 = if (target.kind == .blob)
        (store.get(gpa, io, target.oid) catch return .missing_copy)
    else
        null;
    defer if (bytes) |value| gpa.free(value);

    var current = readCurrent(gpa, io, root, path);
    defer current.deinit(gpa);
    if (!Image.sameContent(current.image, expected)) return .changed;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = joinPath(&buf, root, path) orelse return .failed;
    const cwd = std.Io.Dir.cwd();
    if (target.kind == .absent) {
        if (otherSpelling(io, root, path, others) != .none) return .same_file;
        cwd.deleteFile(io, absolute) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return .failed,
        };
        return .written;
    }
    const parent = std.fs.path.dirname(absolute) orelse return .failed;
    cwd.createDirPath(io, parent) catch return .failed;
    // Re-check: creating parents must not have raced with a link swap.
    if (parentChain(io, root, path) != .ok) return .unsafe_path;
    if (written_hash) |out| out.* = git_changes.contentHash(bytes.?);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/.verde-rewind-{x}.tmp", .{ parent, std.mem.readInt(u64, &nonce, .little) }) catch return .failed;
    checkpoint_store.writeSynced(io, tmp, bytes.?, target.mode) catch {
        cwd.deleteFile(io, tmp) catch {};
        return .failed;
    };
    // rename replaces a link at the path itself; it never writes through it.
    std.Io.Dir.rename(cwd, tmp, cwd, absolute, io) catch {
        cwd.deleteFile(io, tmp) catch {};
        return .failed;
    };
    return .written;
}

const ChainState = enum { ok, missing, unsafe };

/// Every existing parent folder of `path` below `root` is a real folder.
fn parentChain(io: std.Io, root: []const u8, path: []const u8) ChainState {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var end: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        const prefix = joinPath(&buf, root, path[0..slash]) orelse return .unsafe;
        const stat = std.Io.Dir.cwd().statFile(io, prefix, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            else => return .unsafe,
        };
        if (stat.kind != .directory) return .unsafe;
    }
    return .ok;
}

/// Put back what a rewind replaced: if the path still holds what the rewind
/// wrote (`written`), restore `undo`; if it already holds `undo`, nothing to
/// do; otherwise someone changed it since and it is left alone.
pub fn revertFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: checkpoint_store.Store,
    root: []const u8,
    path: []const u8,
    written: Image,
    undo: Image,
    others: []const []const u8,
) WriteOutcome {
    var current = readCurrent(gpa, io, root, path);
    const holds_undo = Image.sameContent(current.image, undo);
    current.deinit(gpa);
    if (holds_undo) return .written;
    return restoreFileHashed(gpa, io, store, root, path, written, undo, others, null);
}

// ---------------------------------------------------------------------------
// Other spellings
//
// Decided from the files, not the operating system: disks that ignore letter
// case and disks that don't exist on every system, even folder by folder.

pub const SAME_FILE_REASON = "the same file under another spelling was there before, so it is kept";

pub const Spelling = enum {
    /// No other name for it that matters.
    none,
    /// Another name is the same file on disk.
    same,
    /// The disk gave no clear answer.
    unknown,
};

const FileId = union(enum) { missing, unknown, id: std.Io.File.INode };

fn fileId(io: std.Io, root: []const u8, path: []const u8) FileId {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = joinPath(&buf, root, path) orelse return .unknown;
    const stat = std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .missing,
        else => return .unknown,
    };
    // Some network and virtual disks have no file ids.
    return if (stat.inode == 0) .unknown else .{ .id = stat.inode };
}

/// Whether `path` is the same file as another name for it: one of `others`,
/// or one its folders list. A second hard link that differs only by letter
/// case counts too; hard links with other names don't.
pub fn otherSpelling(io: std.Io, root: []const u8, path: []const u8, others: []const []const u8) Spelling {
    if (!spellingMatters(io, root, path)) return .none;
    const known = sameAsAny(io, root, path, others);
    if (known != .none) return known;
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
        const listed = listedOtherwise(io, root, path[0..end], start);
        if (listed != .none or end == path.len) return listed;
        start = end + 1;
    }
}

/// Cheap first look: false when no other spelling can be the same file,
/// because each part of the path in swapped letter case is not there and the
/// file has one name.
pub fn spellingMatters(io: std.Io, root: []const u8, path: []const u8) bool {
    if (!isAscii(path)) return true;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len > buf.len) return true;
    var start: usize = 0;
    while (start < path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
        @memcpy(buf[0..end], path[0..end]);
        for (buf[start..end]) |*c| c.* = if (std.ascii.isUpper(c.*)) std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
        if (!std.mem.eql(u8, buf[start..end], path[start..end]) and fileId(io, root, buf[0..end]) != .missing) return true;
        start = end + 1;
    }
    const absolute = joinPath(&buf, root, path) orelse return true;
    const stat = std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false }) catch return true;
    return stat.nlink != 1;
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isAscii(c)) return false;
    return true;
}

/// Whether a disk could take two paths for the same name. Parts with other
/// than ASCII letters always could; the file ids decide.
pub fn maybeSameName(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (left.next()) |x| {
        const y = right.next() orelse return false;
        if (isAscii(x) and isAscii(y) and !std.ascii.eqlIgnoreCase(x, y)) return false;
    }
    return right.next() == null;
}

fn sameAsAny(io: std.Io, root: []const u8, path: []const u8, others: []const []const u8) Spelling {
    var own: ?FileId = null;
    for (others) |other| {
        if (std.mem.eql(u8, other, path) or !maybeSameName(other, path)) continue;
        if (own == null) own = fileId(io, root, path);
        const result = compareIds(own.?, fileId(io, root, other));
        if (result != .none) return result;
    }
    return .none;
}

fn compareIds(a: FileId, b: FileId) Spelling {
    if (a == .missing or b == .missing) return .none;
    if (a == .unknown or b == .unknown) return .unknown;
    return if (a.id == b.id) .same else .none;
}

/// Whether the folder of `path` (its last part begins at `start`) lists that
/// file under another spelling, or doesn't list the one asked for.
fn listedOtherwise(io: std.Io, root: []const u8, path: []const u8, start: usize) Spelling {
    const name = path[start..];
    const own = fileId(io, root, path);
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    const folder = joinPath(&folder_buf, root, path[0..start]) orelse return .unknown;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return .unknown;
    defer dir.close(io);
    var it = dir.iterate();
    var found = false;
    while (it.next(io) catch return .unknown) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            found = true;
            continue;
        }
        if (!maybeSameName(entry.name, name)) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const other = std.fmt.bufPrint(&buf, "{s}{s}", .{ path[0..start], entry.name }) catch return .unknown;
        const result = compareIds(own, fileId(io, root, other));
        if (result != .none) return result;
    }
    return if (found) .none else .unknown;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

pub const TestRepo = struct {
    tmp: testing.TmpDir,
    root: []u8,
    store_root: []u8,
    store: checkpoint_store.Store,
    arena_state: std.heap.ArenaAllocator,

    pub fn init() !?TestRepo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(base);
        try tmp.dir.createDirPath(testing.io, "repo");
        const root = try std.fs.path.join(testing.allocator, &.{ base, "repo" });
        errdefer testing.allocator.free(root);
        const store_root = try std.fs.path.join(testing.allocator, &.{ base, checkpoint_store.DIR_NAME });
        errdefer testing.allocator.free(store_root);
        const store = try checkpoint_store.Store.open(testing.io, store_root);
        var self: TestRepo = .{ .tmp = tmp, .root = root, .store_root = store_root, .store = store, .arena_state = .init(testing.allocator) };
        for ([_][]const []const u8{
            &.{ "init", "-q", "-b", "main" },
            &.{ "config", "user.email", "test@example.com" },
            &.{ "config", "user.name", "Test" },
            &.{ "config", "commit.gpgsign", "false" },
            &.{ "config", "core.autocrlf", "false" },
        }) |args| {
            _ = self.git(args) catch {
                self.deinit();
                return null;
            };
        }
        return self;
    }

    pub fn deinit(self: *TestRepo) void {
        testing.allocator.free(self.root);
        testing.allocator.free(self.store_root);
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    pub fn git(self: *TestRepo, args: []const []const u8) ![]const u8 {
        var runner = try git_changes.Git.init(self.arena_state.allocator());
        defer runner.deinit();
        const result = try runner.run(self.root, args, .{ .read_only = false });
        if (!result.ok()) return error.TestGitFailed;
        return std.mem.trim(u8, result.stdout, " \t\r\n");
    }

    pub fn write(self: *TestRepo, path: []const u8, data: []const u8) !void {
        const absolute = try std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path });
        if (std.fs.path.dirname(absolute)) |dir| try std.Io.Dir.cwd().createDirPath(testing.io, dir);
        std.Io.Dir.cwd().deleteFile(testing.io, absolute) catch {};
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = absolute, .data = data });
    }

    pub fn read(self: *TestRepo, path: []const u8) ![]const u8 {
        const absolute = try std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, absolute, self.arena_state.allocator(), .limited(64 * 1024 * 1024));
    }

    pub fn exists(self: *TestRepo, path: []const u8) bool {
        const absolute = std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path }) catch return false;
        _ = std.Io.Dir.cwd().statFile(testing.io, absolute, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    pub fn remove(self: *TestRepo, path: []const u8) !void {
        const absolute = try std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path });
        try std.Io.Dir.cwd().deleteFile(testing.io, absolute);
    }

    pub fn chmod(self: *TestRepo, path: []const u8, mode: u32) !void {
        const absolute = try std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path });
        var file = try std.Io.Dir.cwd().openFile(testing.io, absolute, .{});
        defer file.close(testing.io);
        try file.setPermissions(testing.io, checkpoint_store.permissionsFromMode(mode));
    }

    pub fn fileMode(self: *TestRepo, path: []const u8) !u32 {
        const absolute = try std.fs.path.join(self.arena_state.allocator(), &.{ self.root, path });
        const stat = try std.Io.Dir.cwd().statFile(testing.io, absolute, .{ .follow_symlinks = false });
        return checkpoint_store.modeFromPermissions(stat.permissions);
    }

    pub fn commitAll(self: *TestRepo, message: []const u8) !void {
        _ = try self.git(&.{ "add", "-A" });
        _ = try self.git(&.{ "commit", "-q", "-m", message });
    }

    pub fn snapshot(self: *TestRepo) !git_changes.TurnSnapshot {
        return git_changes.captureSnapshotWith(testing.allocator, &.{self.root}, .{ .store = self.store });
    }
};

/// One simulated turn: snapshot, `edit`, snapshot, decide, build.
pub const TestTurn = struct {
    arena_state: std.heap.ArenaAllocator,
    records: []FileRecord,

    pub fn run(repo: *TestRepo, ledger: *git_changes.Ledger, turn_id: []const u8, thread_id: []const u8, edit: anytype) !TestTurn {
        var start = try repo.snapshot();
        defer start.deinit();
        try ledger.beginTurn(turn_id, &start, .{ .workspace_id = "ws", .thread_id = thread_id, .cwd = repo.root });
        try edit.apply(repo);
        return finish(repo, ledger, turn_id, thread_id, &start);
    }

    pub fn finish(repo: *TestRepo, ledger: *git_changes.Ledger, turn_id: []const u8, thread_id: []const u8, start: *git_changes.TurnSnapshot) !TestTurn {
        var end = try repo.snapshot();
        defer end.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var committed: std.ArrayList(git_changes.RepoPaths) = .empty;
        for (end.repos) |end_repo| {
            const start_repo = start.find(end_repo.root) orelse continue;
            const end_head = end_repo.head orelse continue;
            if (start_repo.head != null and std.mem.eql(u8, start_repo.head.?, end_head)) continue;
            var git = try git_changes.Git.init(arena);
            defer git.deinit();
            const paths = try git_changes.changedBetween(&git, end_repo.root, start_repo.head, end_head);
            try committed.append(arena, .{ .root = try arena.dupe(u8, end_repo.root), .paths = try dupePaths(arena, paths) });
        }
        const changed = try changedPaths(arena, start, &end, committed.items);
        var decisions: git_changes.Decisions = .{ .arena = arena };
        _ = try ledger.endTurn(.{
            .turn_id = turn_id,
            .workspace_id = "ws",
            .thread_id = thread_id,
            .cwd = repo.root,
            .hints = &.{},
            .now_ms = 1,
            .extra = changed,
            .decisions = &decisions,
        }, start, &end);
        const records = try build(arena, testing.allocator, repo.store, start, &end, changed, &decisions, .{});
        return .{ .arena_state = arena_state, .records = records };
    }

    pub fn deinit(self: *TestTurn) void {
        self.arena_state.deinit();
    }

    pub fn find(self: *const TestTurn, path: []const u8) ?FileRecord {
        for (self.records) |record| if (std.mem.eql(u8, record.path, path)) return record;
        return null;
    }
};

fn dupePaths(arena: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, paths.len);
    for (paths, out) |path, *slot| slot.* = try arena.dupe(u8, path);
    return out;
}

fn expectBlob(repo: *TestRepo, image: Image, expected: []const u8) !void {
    try testing.expectEqual(checkpoint_store.Kind.blob, image.kind);
    const bytes = try repo.store.get(testing.allocator, testing.io, image.oid);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

test "turn_checkpoints capture covers every file kind a turn can change" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("modified.txt", "one\n");
    try repo.write("deleted.txt", "gone soon\n");
    try repo.write("old-name.txt", "renamed content\n");
    try repo.write("tool.sh", "#!/bin/sh\necho hi\n");
    try repo.write("bin.dat", "\x00\x01\x02\xff");
    try repo.write("committed.txt", "before commit\n");
    try repo.write("dirty-before.txt", "base\n");
    try repo.write(".gitignore", "ignored.log\n");
    try repo.commitAll("base");
    // Dirty before the turn: its pre-turn bytes are not in HEAD.
    try repo.write("dirty-before.txt", "user's uncommitted work\n");

    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const Edit = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("modified.txt", "two\n");
            try r.write("added.txt", "brand new\n");
            try r.remove("deleted.txt");
            try r.remove("old-name.txt");
            try r.write("new-name.txt", "renamed content\n");
            try r.write("bin.dat", "\x00\x01\x02\x03\xfe");
            try r.chmod("tool.sh", 0o755);
            try r.write("dirty-before.txt", "agent edit on top\n");
            try r.write("ignored.log", "never captured\n");
            // The agent commits a file inside its own turn.
            try r.write("committed.txt", "after commit\n");
            _ = try r.git(&.{ "add", "committed.txt" });
            _ = try r.git(&.{ "commit", "-q", "-m", "agent commit" });
        }
    };
    var turn = try TestTurn.run(&repo, &ledger, "t1", "chat-a", Edit{});
    defer turn.deinit();

    const modified = turn.find("modified.txt").?;
    try expectBlob(&repo, modified.before, "one\n");
    try expectBlob(&repo, modified.after, "two\n");
    try testing.expectEqual(Attribution.mine, modified.attribution);

    const added = turn.find("added.txt").?;
    try testing.expectEqual(checkpoint_store.Kind.absent, added.before.kind);
    try expectBlob(&repo, added.after, "brand new\n");

    const deleted = turn.find("deleted.txt").?;
    try expectBlob(&repo, deleted.before, "gone soon\n");
    try testing.expectEqual(checkpoint_store.Kind.absent, deleted.after.kind);

    // Rename: delete + add.
    try expectBlob(&repo, turn.find("old-name.txt").?.before, "renamed content\n");
    try testing.expectEqual(checkpoint_store.Kind.absent, turn.find("old-name.txt").?.after.kind);
    try testing.expectEqual(checkpoint_store.Kind.absent, turn.find("new-name.txt").?.before.kind);

    const binary = turn.find("bin.dat").?;
    try expectBlob(&repo, binary.before, "\x00\x01\x02\xff");
    try expectBlob(&repo, binary.after, "\x00\x01\x02\x03\xfe");

    // Mode change only: same bytes, different executable bit.
    const tool = turn.find("tool.sh").?;
    try testing.expectEqualSlices(u8, &tool.before.oid, &tool.after.oid);
    try testing.expect(!checkpoint_store.executable(tool.before.mode));
    try testing.expect(checkpoint_store.executable(tool.after.mode));

    // Dirty before the turn: the before copy is the user's uncommitted work.
    const dirty = turn.find("dirty-before.txt").?;
    try expectBlob(&repo, dirty.before, "user's uncommitted work\n");
    try expectBlob(&repo, dirty.after, "agent edit on top\n");

    // Committed by the agent mid-turn (clean at the end): still captured.
    const committed = turn.find("committed.txt").?;
    try expectBlob(&repo, committed.before, "before commit\n");
    try expectBlob(&repo, committed.after, "after commit\n");

    try testing.expect(turn.find("ignored.log") == null);
}

test "turn_checkpoints capture marks links, large and filtered files unrestorable" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("lfs.bin", "pointer\n");
    try repo.write(".gitattributes", "lfs.bin filter=lfs-test\n");
    try repo.write("crlf.txt", "a\nb\n");
    try repo.commitAll("base");
    // A filter that is a no-op, so git itself does not fail.
    _ = try repo.git(&.{ "config", "filter.lfs-test.clean", "cat" });
    _ = try repo.git(&.{ "config", "filter.lfs-test.smudge", "cat" });

    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const Edit = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("lfs.bin", "pointer 2\n");
            const big_path = try std.fs.path.join(r.arena_state.allocator(), &.{ r.root, "big.bin" });
            var big_file = try std.Io.Dir.cwd().createFile(testing.io, big_path, .{});
            defer big_file.close(testing.io);
            try big_file.setLength(testing.io, 17 * 1024 * 1024);
            const link = try std.fs.path.join(r.arena_state.allocator(), &.{ r.root, "link" });
            try std.Io.Dir.cwd().symLink(testing.io, "crlf.txt", link, .{});
        }
    };
    var turn = try TestTurn.run(&repo, &ledger, "t1", "chat-a", Edit{});
    defer turn.deinit();
    try testing.expectEqual(checkpoint_store.Kind.unrestorable, turn.find("lfs.bin").?.before.kind);
    try testing.expectEqual(checkpoint_store.Kind.unrestorable, turn.find("big.bin").?.after.kind);
    try testing.expectEqual(checkpoint_store.Kind.unrestorable, turn.find("link").?.after.kind);
}

test "turn_checkpoints autocrlf round-trip restores checkout bytes exactly" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("crlf.txt", "a\r\nb\r\n");
    _ = try repo.git(&.{ "config", "core.autocrlf", "true" });
    try repo.commitAll("base");
    // Checkout bytes for a clean file under autocrlf=true are CRLF.
    const before_bytes = try repo.read("crlf.txt");
    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const Edit = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("crlf.txt", "a\r\nchanged\r\n");
        }
    };
    var turn = try TestTurn.run(&repo, &ledger, "t1", "chat-a", Edit{});
    defer turn.deinit();
    const record = turn.find("crlf.txt").?;
    try expectBlob(&repo, record.before, before_bytes);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "crlf.txt", record.after, record.before));
    try testing.expectEqualStrings(before_bytes, try repo.read("crlf.txt"));
}

fn planFor(repo: *TestRepo, records: []const FileRecord, busy_by: ?[]const u8) Planned {
    var current = readCurrent(testing.allocator, testing.io, repo.root, records[0].path);
    defer current.deinit(testing.allocator);
    return planFile(testing.io, repo.store, .{ .root = repo.root, .path = records[0].path, .records = records }, current.image, busy_by);
}

test "turn_checkpoints restore rules in a shared tree" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("mine.txt", "base mine\n");
    try repo.write("user.txt", "base user\n");
    try repo.write("other.txt", "base other\n");
    try repo.write("busy.txt", "base busy\n");
    try repo.write("exec.sh", "#!/bin/sh\n");
    try repo.write("removed.txt", "keep me\n");
    try repo.commitAll("base");
    try repo.chmod("exec.sh", 0o755);
    try repo.commitAll("exec");

    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const Edit = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("mine.txt", "chat a edit\n");
            try r.write("user.txt", "chat a edit\n");
            try r.write("other.txt", "chat a edit\n");
            try r.write("busy.txt", "chat a edit\n");
            try r.write("exec.sh", "#!/bin/sh\necho a\n");
            try r.chmod("exec.sh", 0o755);
            try r.write("created.txt", "made by chat a\n");
            try r.write("created-then-edited.txt", "made by chat a\n");
            try r.remove("removed.txt");
        }
    };
    var turn = try TestTurn.run(&repo, &ledger, "t1", "chat-a", Edit{});
    defer turn.deinit();

    // After chat A's turn: the user edits one file, a later turn of chat B
    // edits another, and the user edits a file chat A created.
    try repo.write("user.txt", "user typed this later\n");
    try repo.write("created-then-edited.txt", "user kept working here\n");
    const EditB = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("other.txt", "chat b edit later\n");
        }
    };
    var turn_b = try TestTurn.run(&repo, &ledger, "t2", "chat-b", EditB{});
    defer turn_b.deinit();

    // Unchanged since: restored byte-identical including mode.
    const mine = planFor(&repo, &.{turn.find("mine.txt").?}, null);
    try testing.expectEqual(FileStatus.restore, mine.status);
    try testing.expect(mine.default_selected);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "mine.txt", mine.current, mine.target));
    try testing.expectEqualStrings("base mine\n", try repo.read("mine.txt"));

    const exec = planFor(&repo, &.{turn.find("exec.sh").?}, null);
    try testing.expectEqual(FileStatus.restore, exec.status);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "exec.sh", exec.current, exec.target));
    try testing.expectEqualStrings("#!/bin/sh\n", try repo.read("exec.sh"));
    try testing.expect(checkpoint_store.executable(try repo.fileMode("exec.sh")));

    // Changed by the user since: not touched, even if asked.
    const user = planFor(&repo, &.{turn.find("user.txt").?}, null);
    try testing.expectEqual(FileStatus.changed_since, user.status);
    try testing.expect(!user.default_selected);
    try testing.expectEqual(WriteOutcome.changed, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "user.txt", turn.find("user.txt").?.after, user.target));
    try testing.expectEqualStrings("user typed this later\n", try repo.read("user.txt"));

    // Changed by another chat's later turn: not touched.
    const other = planFor(&repo, &.{turn.find("other.txt").?}, null);
    try testing.expectEqual(FileStatus.changed_since, other.status);
    try testing.expectEqualStrings("chat b edit later\n", try repo.read("other.txt"));

    // Another chat's running turn is editing it: excluded.
    const busy = planFor(&repo, &.{turn.find("busy.txt").?}, "chat-c");
    try testing.expectEqual(FileStatus.busy, busy.status);
    try testing.expect(!busy.default_selected);

    // Untracked file created by the turn: removed only while unchanged.
    const created = planFor(&repo, &.{turn.find("created.txt").?}, null);
    try testing.expectEqual(FileStatus.restore, created.status);
    try testing.expectEqual(checkpoint_store.Kind.absent, created.target.kind);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "created.txt", created.current, created.target));
    try testing.expect(!repo.exists("created.txt"));
    const edited = planFor(&repo, &.{turn.find("created-then-edited.txt").?}, null);
    try testing.expectEqual(FileStatus.changed_since, edited.status);
    try testing.expect(repo.exists("created-then-edited.txt"));

    // Deleted file: recreated.
    const removed = planFor(&repo, &.{turn.find("removed.txt").?}, null);
    try testing.expectEqual(FileStatus.restore, removed.status);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "removed.txt", removed.current, removed.target));
    try testing.expectEqualStrings("keep me\n", try repo.read("removed.txt"));

    // Already back.
    const again = planFor(&repo, &.{turn.find("mine.txt").?}, null);
    try testing.expectEqual(FileStatus.already, again.status);
}

test "turn_checkpoints chain across turns, gaps, and other chats' overlap" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("a.txt", "v0\n");
    try repo.write("gap.txt", "v0\n");
    try repo.commitAll("base");
    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const One = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("a.txt", "v1\n");
            try r.write("gap.txt", "v1\n");
        }
    };
    const Two = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("a.txt", "v2\n");
            try r.write("gap.txt", "v3\n");
        }
    };
    var first = try TestTurn.run(&repo, &ledger, "t1", "chat-a", One{});
    defer first.deinit();
    // Someone else edits gap.txt between the chat's turns.
    try repo.write("gap.txt", "v2 from the user\n");
    var second = try TestTurn.run(&repo, &ledger, "t2", "chat-a", Two{});
    defer second.deinit();

    const chain = planFor(&repo, &.{ first.find("a.txt").?, second.find("a.txt").? }, null);
    try testing.expectEqual(FileStatus.restore, chain.status);
    try expectBlob(&repo, chain.target, "v0\n");
    const gap = planFor(&repo, &.{ first.find("gap.txt").?, second.find("gap.txt").? }, null);
    try testing.expectEqual(FileStatus.changed_since, gap.status);

    // Overlap: chat B's running turn reported editing x.txt while chat A's
    // turn ran without evidence: A's record says `theirs`.
    try repo.write("x.txt", "base\n");
    try repo.commitAll("x");
    var start_a = try repo.snapshot();
    defer start_a.deinit();
    try ledger.beginTurn("ta", &start_a, .{ .workspace_id = "ws", .thread_id = "chat-a", .cwd = repo.root });
    var start_b = try repo.snapshot();
    defer start_b.deinit();
    try ledger.beginTurn("tb", &start_b, .{ .workspace_id = "ws", .thread_id = "chat-b", .cwd = repo.root });
    ledger.recordHints("tb", &.{"x.txt"});
    try repo.write("x.txt", "chat b\n");
    var turn_a = try TestTurn.finish(&repo, &ledger, "ta", "chat-a", &start_a);
    defer turn_a.deinit();
    try testing.expectEqual(Attribution.theirs, turn_a.find("x.txt").?.attribution);
    const theirs = planFor(&repo, &.{turn_a.find("x.txt").?}, null);
    try testing.expectEqual(FileStatus.other_chat, theirs.status);
    ledger.abandonTurn("tb");
}

test "turn_checkpoints restore never writes through links and reports damaged copies" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("dir/file.txt", "v0\n");
    try repo.write("outside/secret.txt", "do not touch\n");
    try repo.commitAll("base");
    var ledger = git_changes.Ledger.init(testing.allocator);
    defer ledger.deinit();
    const Edit = struct {
        fn apply(_: @This(), r: *TestRepo) !void {
            try r.write("dir/file.txt", "v1\n");
        }
    };
    var turn = try TestTurn.run(&repo, &ledger, "t1", "chat-a", Edit{});
    defer turn.deinit();
    const record = turn.find("dir/file.txt").?;

    // The folder is swapped for a link to somewhere else after the preview.
    const arena = repo.arena_state.allocator();
    const dir = try std.fs.path.join(arena, &.{ repo.root, "dir" });
    const moved = try std.fs.path.join(arena, &.{ repo.root, "dir-moved" });
    try std.Io.Dir.rename(std.Io.Dir.cwd(), dir, std.Io.Dir.cwd(), moved, testing.io);
    try std.Io.Dir.cwd().symLink(testing.io, "outside", dir, .{});
    try repo.write("outside/file.txt", "v1\n");
    try testing.expectEqual(WriteOutcome.unsafe_path, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "dir/file.txt", record.after, record.before));
    try testing.expectEqualStrings("v1\n", try repo.read("outside/file.txt"));
    try std.Io.Dir.cwd().deleteFile(testing.io, dir);
    try std.Io.Dir.rename(std.Io.Dir.cwd(), moved, std.Io.Dir.cwd(), dir, testing.io);

    // A link at the path itself is never followed.
    try repo.remove("dir/file.txt");
    try std.Io.Dir.cwd().symLink(testing.io, "../outside/secret.txt", try std.fs.path.join(arena, &.{ repo.root, "dir/file.txt" }), .{});
    try testing.expectEqual(WriteOutcome.changed, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "dir/file.txt", record.after, record.before));
    try testing.expectEqualStrings("do not touch\n", try repo.read("outside/secret.txt"));
    try repo.remove("dir/file.txt");
    try repo.write("dir/file.txt", "v1\n");

    // A damaged copy is reported and the file left as is.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const hex = checkpoint_store.hex(record.before.oid);
    const object = try std.fmt.bufPrint(&buf, "{s}/objects/{s}/{s}", .{ repo.store_root, hex[0..2], hex[2..] });
    try std.Io.Dir.cwd().deleteFile(testing.io, object);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = object, .data = "garbage" });
    try testing.expectEqual(WriteOutcome.missing_copy, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "dir/file.txt", record.after, record.before));
    try testing.expectEqualStrings("v1\n", try repo.read("dir/file.txt"));
    // Invalid paths are refused outright.
    try testing.expectEqual(WriteOutcome.unsafe_path, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "../escape.txt", record.after, record.before));
}

test "turn_checkpoints revert puts back exactly what a restore replaced" {
    var repo = (try TestRepo.init()) orelse return error.SkipZigTest;
    defer repo.deinit();
    try repo.write("a.txt", "v0\n");
    try repo.commitAll("base");
    try repo.write("a.txt", "v1\n");
    var current = readCurrent(testing.allocator, testing.io, repo.root, "a.txt");
    defer current.deinit(testing.allocator);
    _ = try repo.store.put(testing.allocator, testing.io, current.bytes.?);
    const target_oid = try repo.store.put(testing.allocator, testing.io, "v0\n");
    const target = Image.blob(target_oid, current.image.mode);
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "a.txt", current.image, target));
    try testing.expectEqualStrings("v0\n", try repo.read("a.txt"));
    // Revert twice: the second is a no-op.
    try testing.expectEqual(WriteOutcome.written, revertFile(testing.allocator, testing.io, repo.store, repo.root, "a.txt", target, current.image, &.{}));
    try testing.expectEqual(WriteOutcome.written, revertFile(testing.allocator, testing.io, repo.store, repo.root, "a.txt", target, current.image, &.{}));
    try testing.expectEqualStrings("v1\n", try repo.read("a.txt"));
    // A later edit is never clobbered by revert.
    try testing.expectEqual(WriteOutcome.written, restoreFile(testing.allocator, testing.io, repo.store, repo.root, "a.txt", current.image, target));
    try repo.write("a.txt", "user edit after rewind\n");
    try testing.expectEqual(WriteOutcome.changed, revertFile(testing.allocator, testing.io, repo.store, repo.root, "a.txt", target, current.image, &.{}));
    try testing.expectEqualStrings("user edit after rewind\n", try repo.read("a.txt"));
}

test "turn_checkpoints other spellings compare part by part and leave doubt to the file id" {
    try testing.expect(maybeSameName("Dir/foo.TXT", "dir/Foo.txt"));
    try testing.expect(!maybeSameName("Dir/foo.txt", "dir/foo2.txt"));
    try testing.expect(!maybeSameName("dir/foo.txt", "foo.txt") and !maybeSameName("foo.txt", "foo.txt/a"));
    try testing.expect(maybeSameName("d/\u{00C4}.txt", "D/\u{00E4}.txt"));
    // The Kelvin sign is a "k" to a disk that ignores letter case.
    try testing.expect(maybeSameName("\u{212A}.txt", "k.txt"));
    try testing.expectEqual(Spelling.none, compareIds(.{ .id = 7 }, .{ .id = 8 }));
    try testing.expectEqual(Spelling.none, compareIds(.{ .id = 7 }, .missing));
    try testing.expectEqual(Spelling.same, compareIds(.{ .id = 7 }, .{ .id = 7 }));
    try testing.expectEqual(Spelling.unknown, compareIds(.{ .id = 7 }, .unknown));
}
