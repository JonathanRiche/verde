//! What a paired device limited to supervised work may reach. Such a device
//! works in the folders of the workspaces open on this computer and can't
//! bring in another one: which folder a supervised agent runs in decides what
//! it may change without asking.
const std = @import("std");
const zqlite = @import("zqlite");

pub const UNKNOWN_WORKSPACE = "This workspace isn't open on this computer, and this device can't open new ones.";
pub const OUTSIDE_FOLDER = "This device can only work in the folders of a workspace that's open on this computer.";

/// What the store has for the workspace and chat a request names.
pub const Saved = struct {
    /// The workspace's own folder and those of its repositories here. Those of
    /// every workspace when the request names none.
    roots: []const []const u8 = &.{},
    chat_exists: bool = false,
    /// The folder saved with the chat itself.
    chat_folder: ?[]const u8 = null,
};

const Named = struct { workspace_id: ?[]const u8, chat_id: ?[]const u8 };

pub fn load(arena: std.mem.Allocator, conn: zqlite.Conn, runtime_id: []const u8, params: std.json.Value) !Saved {
    const named = namedIn(params);
    var saved: Saved = .{};
    var roots: std.ArrayList([]const u8) = .empty;
    var rows = try conn.rows(
        \\select path from workspaces where ?1 is null or workspace_id = ?1
        \\union select binding.root_path from workspace_repository_bindings binding
        \\ join workspace_repositories repository on repository.id = binding.repository_row_id
        \\ join workspaces workspace on workspace.id = repository.workspace_id
        \\ where (?1 is null or workspace.workspace_id = ?1) and binding.runtime_id = ?2
    , .{ named.workspace_id, runtime_id });
    defer rows.deinit();
    while (rows.next()) |row| try roots.append(arena, try arena.dupe(u8, row.text(0)));
    if (rows.err) |err| return err;
    saved.roots = roots.items;
    const workspace_id = named.workspace_id orelse return saved;
    const row = (try conn.row(
        "select t.cwd from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2",
        .{ workspace_id, named.chat_id orelse return saved },
    )) orelse return saved;
    defer row.deinit();
    saved.chat_exists = true;
    if (row.nullableText(0)) |folder| if (folder.len > 0) {
        saved.chat_folder = try arena.dupe(u8, folder);
    };
    return saved;
}

/// Why the request can't go on for the folder it works in; null when it can.
/// The folder of a chat that exists stays as saved, so it is put back into
/// `params` when the request saves the chat.
pub fn folderRefusal(arena: std.mem.Allocator, io: std.Io, method: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    if (params.* != .object) return null;
    const starts = std.mem.eql(u8, method, "chat.turn.start");
    const saves = std.mem.eql(u8, method, "chat.thread.upsert");
    // Kept apart from a folder outside, which a person may solve differently.
    if ((starts or saves) and (namedIn(params.*).workspace_id == null or saved.roots.len == 0)) return UNKNOWN_WORKSPACE;
    if (saves) {
        const thread = params.object.getPtr("thread") orelse return null;
        if (thread.* != .object) return null;
        if (saved.chat_exists) {
            if (saved.chat_folder == null and !thread.object.contains("cwd")) return null;
            try thread.object.put(arena, "cwd", if (saved.chat_folder) |folder| .{ .string = folder } else .null);
            return null;
        }
        return try fieldRefusal(io, thread.object, "cwd", saved);
    }
    for ([_][]const u8{ "project_path", "workspace_path", "cwd" }) |field| {
        if (starts) if (params.object.get(field)) |value| if (value == .string and value.string.len == 0) {
            // The daemon fills it in from what is saved.
            if (saved.chat_folder) |folder| if (!try inside(io, saved.roots, folder)) return OUTSIDE_FOLDER;
            continue;
        };
        if (try fieldRefusal(io, params.object, field, saved)) |refusal| return refusal;
    }
    return null;
}

fn fieldRefusal(io: std.Io, object: std.json.ObjectMap, field: []const u8, saved: Saved) !?[]const u8 {
    const value = object.get(field) orelse return null;
    if (value == .null) return null;
    if (value != .string or !try inside(io, saved.roots, value.string)) return OUTSIDE_FOLDER;
    return null;
}

fn namedIn(params: std.json.Value) Named {
    if (params != .object) return .{ .workspace_id = null, .chat_id = null };
    const thread = params.object.get("thread") orelse .null;
    return .{
        .workspace_id = stringOf(params.object.get("workspace_id")),
        .chat_id = stringOf(params.object.get("local_thread_id")) orelse
            if (thread == .object) stringOf(thread.object.get("local_thread_id")) else null,
    };
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const found = value orelse return null;
    return if (found == .string) found.string else null;
}

/// By where the folder really is, so a link inside a workspace can't lead out
/// of it. A folder that isn't there is in none.
pub fn inside(io: std.Io, roots: []const []const u8, folder: []const u8) !bool {
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = realFolder(io, folder, &folder_buffer) orelse return false;
    for (roots) |root| {
        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const real_root = realFolder(io, root, &root_buffer) orelse continue;
        if (!std.mem.startsWith(u8, real, real_root)) continue;
        if (real.len == real_root.len or std.fs.path.isSep(real_root[real_root.len - 1]) or std.fs.path.isSep(real[real_root.len])) return true;
    }
    return false;
}

fn realFolder(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return null;
    defer dir.close(io);
    const len = dir.realPath(io, buffer) catch return null;
    return if (len == 0) null else buffer[0..len];
}

test "a limited device works only in folders that are saved here" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "project/sub", "project-other", "repo", "outside" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.symLink(io, "../outside", "project/link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "project", "alias", .{ .is_directory = true });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    const at = struct {
        fn path(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ root, name });
        }
    }.path;
    const saved: Saved = .{ .roots = &.{ try at(arena, base, "alias"), try at(arena, base, "repo") } };
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "project", true },        .{ "alias/sub", true },            .{ "project/sub/..", true }, .{ "repo", true },
        .{ "project-other", false }, .{ "outside", false },             .{ "project/link", false },  .{ "project/..", false },
        .{ "missing", false },       .{ "project/sub/missing", false },
    }) |case| {
        const folder = try at(arena, base, case[0]);
        errdefer std.debug.print("folder: {s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], try inside(io, saved.roots, folder));
        for ([_][]const u8{ "project_path", "cwd" }) |field| for ([_][]const u8{ "chat.turn.start", "provider.models.list", "provider.slash.run" }) |method| {
            var params: std.json.Value = .{ .object = .empty };
            try params.object.put(arena, "workspace_id", .{ .string = "ws" });
            try params.object.put(arena, field, .{ .string = folder });
            const refused = try folderRefusal(arena, io, method, &params, saved);
            try std.testing.expectEqual(case[1], refused == null);
        };
    }
    for ([_][]const u8{ "", ".", "project" }) |relative| try std.testing.expect(!try inside(io, saved.roots, relative));

    // A folder left out is the saved one, and that has to be inside too.
    const Parsed = struct {
        fn of(a: std.mem.Allocator, raw: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        }
    };
    var start = try Parsed.of(arena, "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"project_path\":\"\"}");
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.turn.start", &start, saved));
    var strayed = saved;
    strayed.chat_exists = true;
    strayed.chat_folder = try at(arena, base, "outside");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "chat.turn.start", &start, strayed)).?);
    try std.testing.expectEqualStrings(UNKNOWN_WORKSPACE, (try folderRefusal(arena, io, "chat.turn.start", &start, .{})).?);
    // The lists have nothing saved to fall back on.
    var list = try Parsed.of(arena, "{\"provider\":\"codex\",\"project_path\":\"\"}");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "provider.models.list", &list, saved)).?);

    // Saving a chat: a new one by the same rule, one that exists keeps its folder.
    var upsert = try Parsed.of(arena, "{\"workspace_id\":\"ws\",\"thread\":{\"local_thread_id\":\"c\",\"cwd\":\"/\"}}");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "chat.thread.upsert", &upsert, saved)).?);
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.thread.upsert", &upsert, strayed));
    try std.testing.expectEqualStrings(strayed.chat_folder.?, upsert.object.get("thread").?.object.get("cwd").?.string);
    strayed.chat_folder = null;
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.thread.upsert", &upsert, strayed));
    try std.testing.expectEqual(std.json.Value.null, upsert.object.get("thread").?.object.get("cwd").?);
}
