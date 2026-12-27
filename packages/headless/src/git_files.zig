//! What git keeps for itself. Its settings name commands that git runs and its
//! remotes can hold sign-ins, so neither the daemon's file methods nor the
//! gateway's file links show it, and no supervised agent works in there.
const std = @import("std");

/// Whether the real `path` is git's own: anything named `.git`, which is a file
/// in a linked worktree, or a folder git keeps its data in, whatever its name.
/// The path must come from what was opened, so links and other spellings of the
/// name lead here too. A checkout is the person's, also one that lies in such a
/// folder: some people keep all worktrees of a repository there.
pub fn belongsToGit(io: std.Io, path: []const u8) bool {
    var folder: ?[]const u8 = path;
    while (folder) |name| : (folder = std.fs.path.dirname(name)) {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(name), ".git") or isGitFolder(io, name)) return true;
        if (isCheckout(io, name)) return false;
    }
    return false;
}

fn isCheckout(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    defer dir.close(io);
    _ = dir.statFile(io, ".git", .{}) catch return false;
    return true;
}

/// How git tells one: a repository's own folder, or that of a linked worktree.
fn isGitFolder(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    defer dir.close(io);
    const has = struct {
        fn has(inner: std.Io.Dir, inner_io: std.Io, name: []const u8) bool {
            _ = inner.statFile(inner_io, name, .{}) catch return false;
            return true;
        }
    }.has;
    return has(dir, io, "HEAD") and (has(dir, io, "commondir") or (has(dir, io, "objects") and has(dir, io, "refs")));
}

test "git's own folders are known by their name and by what is in them" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "sub/.GIT", "shared/objects", "shared/refs", "tree", "notes/refs", ".github", "shared/main/src", "shared/hooks", "sub/.git/trees/own" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "shared/HEAD", "tree/HEAD", "tree/commondir", "notes/HEAD", "shared/main/.git", "sub/.git/.git", "sub/.git/trees/own/.git" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    for ([_]struct { []const u8, bool }{
        .{ "sub/.GIT", true },               .{ "sub/.GIT/config", true },  .{ "sub/.git", true },     .{ "shared", true },        .{ "shared/objects/ab", true },
        .{ "tree/index", true },             .{ "sub", false },             .{ "notes", false },       .{ ".github", false },
        // A worktree in a bare repository, and one in git's folder.
             .{ "shared/main", false },
        .{ "shared/main/src/a.zig", false }, .{ "shared/main/.git", true }, .{ "shared/hooks", true }, .{ "shared/config", true }, .{ "sub/.git/trees/own", false },
        .{ "sub/.git/trees", true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], belongsToGit(io, try std.fs.path.join(arena, &.{ base, case[0] })));
    }
}
