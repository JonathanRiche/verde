//! What Codex asks a person to approve, read from its app-server's requests.
//!
//! A request about a file change names only its item, so the changes of started
//! items are kept until those end. Shapes seen with Codex 0.146.0, 0.179.0 and
//! 0.180.0.

const std = @import("std");
const types = @import("types.zig");
const tool_json = @import("tool_json.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Details = types.ApprovalDetails;
const Error = error{OutOfMemory};

const AGENT: []const u8 = "Codex";

/// The file changes Codex has started and not ended, newest last.
pub const Changes = struct {
    items: std.ArrayList(Item) = .empty,

    const Item = struct { thread_id: []u8, item_id: []u8, changes_json: []u8 };
    /// Codex waits for an answer before it goes on, so few are open at a time.
    const MAX: usize = 32;

    pub fn deinit(self: *Changes, allocator: Allocator) void {
        while (self.items.items.len > 0) self.drop(allocator, 0);
        self.items.deinit(allocator);
    }

    fn drop(self: *Changes, allocator: Allocator, index: usize) void {
        const item = self.items.orderedRemove(index);
        allocator.free(item.thread_id);
        allocator.free(item.item_id);
        allocator.free(item.changes_json);
    }

    /// Takes every message of Codex; most are not about a file change.
    pub fn note(self: *Changes, allocator: Allocator, message: Value) Error!void {
        const method = string(message, "method") orelse return;
        const started = std.mem.eql(u8, method, "item/started");
        if (!started and !std.mem.eql(u8, method, "item/completed")) return;
        const params = field(message, "params") orelse return;
        const item = field(params, "item") orelse return;
        if (!std.mem.eql(u8, string(item, "type") orelse "", "fileChange")) return;
        const thread_id = string(params, "threadId") orelse "";
        const item_id = string(item, "id") orelse return;
        if (self.find(thread_id, item_id)) |index| self.drop(allocator, index);
        if (!started) return;
        const changes = field(item, "changes") orelse return;
        if (self.items.items.len >= MAX) self.drop(allocator, 0);
        try self.items.ensureUnusedCapacity(allocator, 1);
        const thread_copy = try allocator.dupe(u8, thread_id);
        errdefer allocator.free(thread_copy);
        const item_copy = try allocator.dupe(u8, item_id);
        errdefer allocator.free(item_copy);
        self.items.appendAssumeCapacity(.{
            .thread_id = thread_copy,
            .item_id = item_copy,
            .changes_json = try tool_json.valueAlloc(allocator, changes, .{}),
        });
    }

    fn find(self: *const Changes, thread_id: []const u8, item_id: []const u8) ?usize {
        for (self.items.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.item_id, item_id) and std.mem.eql(u8, item.thread_id, thread_id)) return index;
        }
        return null;
    }
};

/// `folder` is the chat's; another one is worth a note. The results borrow from
/// `params` and are otherwise `arena`'s.
pub fn command(arena: Allocator, params: Value, folder: ?[]const u8) Error!Details {
    var notes: std.ArrayList([]const u8) = .empty;
    try noteFolder(arena, &notes, params, folder);
    const network = object(params, "networkApprovalContext");
    if (network) |context| {
        const host = string(context, "host") orelse "an unnamed host";
        try notes.append(arena, if (string(context, "protocol")) |protocol|
            try std.fmt.allocPrint(arena, "Asks for network access to {s} ({s}).", .{ host, protocol })
        else
            try std.fmt.allocPrint(arena, "Asks for network access to {s}.", .{host}));
    }
    if (object(params, "additionalPermissions")) |more|
        try notes.append(arena, try std.fmt.allocPrint(arena, "Asks for more access as well: {s}", .{try tool_json.valueAlloc(arena, more, .{})}));
    const text = string(params, "command");
    // It can ask about the network alone.
    if (text == null) if (network) |context|
        return .{ .agent = AGENT, .kind = .permissions, .asks = "asks for network access", .input = context, .says = string(params, "reason"), .notes = notes.items };
    return .{
        .agent = AGENT,
        .kind = .command,
        .asks = if (std.mem.eql(u8, string(params, "kind") orelse "", "writeStdin")) "wants to type into a running command" else null,
        .command = text,
        .says = string(params, "reason"),
        .notes = notes.items,
        .missing = if (text == null) "Codex didn't say which command." else null,
    };
}

pub fn fileChange(arena: Allocator, params: Value, folder: ?[]const u8, changes: *const Changes) Error!Details {
    var files: std.ArrayList(types.ApprovalFile) = .empty;
    var missing: ?[]const u8 = "Codex didn't say which files.";
    if (changes.find(string(params, "threadId") orelse "", string(params, "itemId") orelse "")) |index| {
        const list = std.json.parseFromSliceLeaky(Value, arena, changes.items.items[index].changes_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Value.null,
        };
        if (list == .array and list.array.items.len > 0) {
            missing = null;
            for (list.array.items) |change| try files.append(arena, readChange(change, folder) orelse {
                missing = "Codex sent only a part of the change.";
                continue;
            });
        }
    }
    var notes: std.ArrayList([]const u8) = .empty;
    if (string(params, "grantRoot")) |root|
        try notes.append(arena, try std.fmt.allocPrint(arena, "Codex may then change everything in {s} without asking, for as long as this session runs.", .{root}));
    return .{ .agent = AGENT, .kind = .file_change, .files = files.items, .says = string(params, "reason"), .notes = notes.items, .missing = missing };
}

fn readChange(change: Value, folder: ?[]const u8) ?types.ApprovalFile {
    const path = inFolder(string(change, "path") orelse return null, folder);
    // Empty for an empty file, and for one that only moves.
    const diff_value = field(change, "diff") orelse return null;
    if (diff_value != .string) return null;
    const diff = diff_value.string;
    const kind = field(change, "kind") orelse return null;
    // An older Codex sent the kind as text.
    const name = if (kind == .string) kind.string else string(kind, "type") orelse return null;
    // For a new and a deleted file it is the content, not a diff.
    if (std.mem.eql(u8, name, "add")) return .{ .path = path, .kind = .create, .new_text = diff };
    if (std.mem.eql(u8, name, "delete")) return .{ .path = path, .kind = .delete, .old_text = diff };
    if (!std.mem.eql(u8, name, "update")) return null;
    return .{ .path = path, .new_path = if (string(kind, "move_path")) |target| inFolder(target, folder) else null, .patch = diff };
}

fn inFolder(path: []const u8, folder: ?[]const u8) []const u8 {
    const root = folder orelse return path;
    if (root.len < 2 or !std.mem.startsWith(u8, path, root) or path.len < root.len + 2 or !std.fs.path.isSep(path[root.len])) return path;
    return path[root.len + 1 ..];
}

pub fn permissions(arena: Allocator, params: Value, folder: ?[]const u8) Error!Details {
    var notes: std.ArrayList([]const u8) = .empty;
    try noteFolder(arena, &notes, params, folder);
    const asked = object(params, "permissions");
    if (asked) |access| try noteAccess(arena, &notes, access);
    return .{ .agent = AGENT, .kind = .permissions, .input = asked, .says = string(params, "reason"), .notes = notes.items };
}

/// The answer to a request for more access. A yes gives what the request named,
/// which is what the person was shown, and a no gives nothing.
pub const Grant = struct {
    permissions: Value = .{ .object = .empty },
    /// Codex could also keep it for as long as the conversation is loaded.
    scope: []const u8 = "turn",
};

pub fn grant(params: Value, decision: types.ApprovalDecision) Grant {
    const asked = object(params, "permissions") orelse return .{};
    // The person can't have seen all of a shortened one.
    if (decision == .deny or tool_json.isShortened(asked)) return .{};
    return .{ .permissions = asked };
}

/// Says in words what the request names, and for how long.
fn noteAccess(arena: Allocator, notes: *std.ArrayList([]const u8), asked: Value) Error!void {
    var access: Access = .{};
    var parts = asked.object.iterator();
    while (parts.next()) |part| {
        const value = part.value_ptr.*;
        if (value == .null) continue;
        if (std.mem.eql(u8, part.key_ptr.*, "network")) {
            const enabled = field(value, "enabled") orelse .null;
            if (enabled == .bool) access.network = enabled.bool else access.unclear = true;
        } else if (std.mem.eql(u8, part.key_ptr.*, "fileSystem") and value == .object) {
            try access.readFiles(arena, value);
        } else access.unclear = true;
    }
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "To change, with everything inside", access.write.items },
        .{ "To read, with everything inside", access.read.items },
        .{ "Not", access.deny.items },
    }) |line| if (line[1].len > 0)
        try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}.", .{ line[0], try std.mem.join(arena, ", ", line[1]) }));
    if (access.network) try notes.append(arena, "To use the network, with any address.");
    if (access.unclear) try notes.append(arena, "Verde can't say all of it in words, so read the request itself.");
    try notes.append(arena, "If allowed, this lasts until its current turn ends. A command still running then keeps it.");
}

const Access = struct {
    write: std.ArrayList([]const u8) = .empty,
    read: std.ArrayList([]const u8) = .empty,
    deny: std.ArrayList([]const u8) = .empty,
    network: bool = false,
    unclear: bool = false,

    /// Newer versions name the same folders twice: in `entries`, and in `read`
    /// and `write` as older ones do.
    fn readFiles(self: *Access, arena: Allocator, files: Value) Error!void {
        var parts = files.object.iterator();
        while (parts.next()) |part| {
            const key = part.key_ptr.*;
            const value = part.value_ptr.*;
            if (value == .null or std.mem.eql(u8, key, "globScanMaxDepth")) continue;
            const entries = std.mem.eql(u8, key, "entries");
            if (value != .array or !(entries or self.list(key) != null)) {
                self.unclear = true;
                continue;
            }
            for (value.array.items) |item| {
                const to = self.list(if (entries) string(item, "access") orelse "" else key);
                const place = try placeAlloc(arena, if (entries) field(item, "path") orelse .null else item);
                if (to == null or place == null) {
                    self.unclear = true;
                    continue;
                }
                for (to.?.items) |known| {
                    if (std.mem.eql(u8, known, place.?)) break;
                } else try to.?.append(arena, place.?);
            }
        }
    }

    fn list(self: *Access, access: []const u8) ?*std.ArrayList([]const u8) {
        if (std.mem.eql(u8, access, "write")) return &self.write;
        if (std.mem.eql(u8, access, "read")) return &self.read;
        // 0.125.0 says `none`.
        if (std.mem.eql(u8, access, "deny") or std.mem.eql(u8, access, "none")) return &self.deny;
        return null;
    }
};

/// A path in quotes, or Verde's words for a place that Codex has a name for.
fn placeAlloc(arena: Allocator, path: Value) Error!?[]const u8 {
    const kind = string(path, "type") orelse "";
    const text = if (path == .string) path.string else string(path, if (std.mem.eql(u8, kind, "glob_pattern")) "pattern" else "path");
    if (text) |own| {
        if (std.mem.eql(u8, own, "/")) return WHOLE_COMPUTER;
        return try std.json.Stringify.valueAlloc(arena, own, .{});
    }
    const value = object(path, "value") orelse return null;
    if (string(value, "subpath") != null) return null;
    const special = string(value, "kind") orelse return null;
    for ([_][2][]const u8{
        .{ "root", WHOLE_COMPUTER },
        .{ "project_roots", "the folders of the project" },
        .{ "current_working_directory", "the folder it works in" },
        .{ "tmpdir", "the folder for temporary files" },
        .{ "slash_tmp", "\"/tmp\"" },
        .{ "minimal", "what programs need of the system" },
    }) |known| if (std.mem.eql(u8, special, known[0])) return known[1];
    return null;
}

const WHOLE_COMPUTER = "the whole computer";

/// A yes or no question of a server Codex is connected to, or of Codex itself
/// before it uses a tool there.
pub fn elicitation(arena: Allocator, params: Value, server: []const u8, message: ?[]const u8) Error!Details {
    const meta = object(params, "_meta") orelse Value.null;
    if (std.mem.eql(u8, string(meta, "codex_approval_kind") orelse "", "mcp_tool_call")) {
        const tool = string(meta, "tool_name");
        return .{
            .agent = AGENT,
            .kind = .tool,
            .name = if (tool) |name| try std.fmt.allocPrint(arena, "{s} / {s}", .{ server, name }) else server,
            .input = field(meta, "tool_params"),
            .says = message,
            .missing = if (tool == null) "Codex didn't say which tool." else null,
        };
    }
    return .{
        .agent = AGENT,
        .kind = .question,
        .asks = "passes on a question",
        .says = message,
        .speaker = try std.fmt.allocPrint(arena, "{s} (MCP server)", .{server}),
    };
}

fn noteFolder(arena: Allocator, notes: *std.ArrayList([]const u8), params: Value, folder: ?[]const u8) Error!void {
    const cwd = string(params, "cwd") orelse return;
    if (folder) |own| if (std.mem.eql(u8, cwd, own)) return;
    try notes.append(arena, try std.fmt.allocPrint(arena, "In the folder {s}.", .{cwd}));
}

fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}

fn object(value: Value, name: []const u8) ?Value {
    const found = field(value, name) orelse return null;
    return if (found == .object) found else null;
}

fn string(value: Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string and found.string.len > 0) found.string else null;
}

const testing = std.testing;

fn testValue(arena: Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{});
}

test "a Codex command keeps its folder, its network and its reason apart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const params = try testValue(arena,
        \\{"kind":"command","threadId":"t","itemId":"i","reason":"Only lists files","command":"/usr/bin/bash -lc 'echo one\necho two'","cwd":"/work","networkApprovalContext":{"host":"example.com","protocol":"https"},"additionalPermissions":null}
    );
    const here = try command(arena, params, "/work");
    try testing.expectEqualStrings("/usr/bin/bash -lc 'echo one\necho two'", here.command.?);
    try testing.expectEqualStrings("Only lists files", here.says.?);
    try testing.expectEqual(@as(usize, 1), here.notes.len);
    try testing.expectEqualStrings("Asks for network access to example.com (https).", here.notes[0]);
    try testing.expect(here.missing == null and here.asks == null);
    const elsewhere = try command(arena, params, "/other");
    try testing.expectEqualStrings("In the folder /work.", elsewhere.notes[0]);
    const typing = try command(arena, try testValue(arena, "{\"kind\":\"writeStdin\",\"command\":\"write_stdin --session-id 1 'y\\n'\"}"), null);
    try testing.expectEqualStrings("wants to type into a running command", typing.asks.?);
    const network = try command(arena, try testValue(arena, "{\"networkApprovalContext\":{\"host\":\"example.com\",\"protocol\":\"https\"}}"), null);
    try testing.expectEqual(types.ApprovalKind.permissions, network.kind);
    try testing.expectEqualStrings("Codex didn't say which command.", (try command(arena, try testValue(arena, "{\"reason\":\"Trust me\"}"), null)).missing.?);
}

test "a Codex file change is found by its item, only while that is open" {
    const a = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var changes: Changes = .{};
    defer changes.deinit(a);
    const started = try testValue(arena,
        \\{"method":"item/started","params":{"threadId":"t","item":{"type":"fileChange","id":"i","changes":[
        \\{"path":"/work/a.txt","kind":{"type":"update","move_path":"/work/b.txt"},"diff":"@@ -1,2 +1,2 @@\n-one\n+ONE\n two\n"},
        \\{"path":"/work/n.txt","kind":{"type":"add"},"diff":""},
        \\{"path":"/etc/o.txt","kind":{"type":"delete"},"diff":"old\n"}]}}}
    );
    const params = try testValue(arena, "{\"threadId\":\"t\",\"itemId\":\"i\",\"reason\":null,\"grantRoot\":null}");
    try testing.expectEqualStrings("Codex didn't say which files.", (try fileChange(arena, params, "/work", &changes)).missing.?);
    try changes.note(a, started);
    try changes.note(a, started);
    try testing.expectEqual(@as(usize, 1), changes.items.items.len);
    const found = try fileChange(arena, params, "/work", &changes);
    try testing.expect(found.missing == null and found.files.len == 3);
    try testing.expectEqualStrings("a.txt", found.files[0].path);
    try testing.expectEqualStrings("b.txt", found.files[0].new_path.?);
    try testing.expectEqualStrings("n.txt", found.files[1].path);
    try testing.expectEqualStrings("", found.files[1].new_text.?);
    try testing.expectEqualStrings("/etc/o.txt", found.files[2].path);
    try testing.expectEqualStrings("old\n", found.files[2].old_text.?);
    // Another chat's item of the same name isn't it.
    try testing.expect((try fileChange(arena, try testValue(arena, "{\"threadId\":\"u\",\"itemId\":\"i\"}"), "/work", &changes)).missing != null);
    try changes.note(a, try testValue(arena, "{\"method\":\"item/completed\",\"params\":{\"threadId\":\"t\",\"item\":{\"type\":\"fileChange\",\"id\":\"i\"}}}"));
    try testing.expectEqual(@as(usize, 0), changes.items.items.len);

    // What it can't read is missing, not silently left out.
    try changes.note(a, try testValue(arena, "{\"method\":\"item/started\",\"params\":{\"threadId\":\"t\",\"item\":{\"type\":\"fileChange\",\"id\":\"i\",\"changes\":[{\"path\":\"a\",\"kind\":{\"type\":\"link\"},\"diff\":\"x\"}]}}}"));
    try testing.expectEqualStrings("Codex sent only a part of the change.", (try fileChange(arena, params, "/work", &changes)).missing.?);
    for (0..Changes.MAX + 5) |index| try changes.note(a, try testValue(arena, try std.fmt.allocPrint(arena, "{{\"method\":\"item/started\",\"params\":{{\"threadId\":\"t\",\"item\":{{\"type\":\"fileChange\",\"id\":\"{d}\",\"changes\":[]}}}}}}", .{index})));
    try testing.expectEqual(Changes.MAX, changes.items.items.len);
}

test "Codex asks for a connected tool with its input, and passes on a server's question under the server's name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = try elicitation(arena, try testValue(arena, "{\"serverName\":\"files\",\"_meta\":{\"codex_approval_kind\":\"mcp_tool_call\",\"tool_name\":\"edit\",\"tool_params\":{\"path\":\"a\"}}}"), "files", "Allow it?");
    try testing.expectEqual(types.ApprovalKind.tool, tool.kind);
    try testing.expectEqualStrings("files / edit", tool.name);
    try testing.expectEqualStrings("a", tool.input.?.object.get("path").?.string);
    const question = try elicitation(arena, .null, "files", "Go on?");
    try testing.expectEqual(types.ApprovalKind.question, question.kind);
    try testing.expectEqualStrings("files (MCP server)", question.speaker.?);
    try testing.expectEqualStrings("Go on?", question.says.?);
}

test "a Codex request for more access is said in words, and a yes gives just that for one turn" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const LASTS = "If allowed, this lasts until its current turn ends. A command still running then keeps it.";
    const UNCLEAR = "Verde can't say all of it in words, so read the request itself.";
    for ([_]struct { asks: []const u8, notes: []const []const u8 }{
        .{
            .asks = "{\"network\":null,\"fileSystem\":{\"read\":null,\"write\":[\"/a\",\"/b, c\"],\"entries\":[{\"path\":{\"type\":\"path\",\"path\":\"/a\"},\"access\":\"write\"},{\"path\":{\"type\":\"path\",\"path\":\"/b, c\"},\"access\":\"write\"}]}}",
            .notes = &.{ "To change, with everything inside: \"/a\", \"/b, c\".", LASTS },
        },
        // As 0.115.0 asks.
        .{ .asks = "{\"network\":{\"enabled\":true},\"fileSystem\":{\"read\":[\"/a\"],\"write\":null},\"macos\":null}", .notes = &.{ "To read, with everything inside: \"/a\".", "To use the network, with any address.", LASTS } },
        .{
            .asks = "{\"fileSystem\":{\"entries\":[{\"path\":{\"type\":\"special\",\"value\":{\"kind\":\"root\"}},\"access\":\"read\"},{\"path\":{\"type\":\"glob_pattern\",\"pattern\":\"/a/*.env\"},\"access\":\"deny\"}],\"write\":[\"/\"]}}",
            .notes = &.{ "To change, with everything inside: the whole computer.", "To read, with everything inside: the whole computer.", "Not: \"/a/*.env\".", LASTS },
        },
        // What Verde doesn't know is never left out silently.
        .{ .asks = "{\"camera\":true}", .notes = &.{ UNCLEAR, LASTS } },
        .{ .asks = "{\"network\":{\"hosts\":[\"a\"]}}", .notes = &.{ UNCLEAR, LASTS } },
        .{ .asks = "{\"fileSystem\":{\"run\":[\"/a\"]}}", .notes = &.{ UNCLEAR, LASTS } },
        .{ .asks = "{\"fileSystem\":{\"entries\":[{\"path\":{\"type\":\"path\",\"path\":\"/a\"},\"access\":\"own\"}]}}", .notes = &.{ UNCLEAR, LASTS } },
        .{ .asks = "{\"fileSystem\":{\"entries\":[{\"path\":{\"type\":\"special\",\"value\":{\"kind\":\"project_roots\",\"subpath\":\"x\"}},\"access\":\"read\"}]}}", .notes = &.{ UNCLEAR, LASTS } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.asks});
        const params = try testValue(arena, try std.fmt.allocPrint(arena, "{{\"cwd\":\"/work\",\"reason\":\"why\",\"permissions\":{s}}}", .{case.asks}));
        const details = try permissions(arena, params, "/work");
        try testing.expectEqual(case.notes.len, details.notes.len);
        for (case.notes, details.notes) |expected, note| try testing.expectEqualStrings(expected, note);
        const shown = try tool_json.valueAlloc(arena, details.input.?, .{});
        try testing.expectEqualStrings(case.asks, shown);
        const yes = grant(params, .approve);
        try testing.expectEqualStrings(shown, try tool_json.valueAlloc(arena, yes.permissions, .{}));
        try testing.expectEqualStrings("turn", yes.scope);
        const no = grant(params, .deny);
        try testing.expectEqualStrings("{}", try tool_json.valueAlloc(arena, no.permissions, .{}));
        try testing.expectEqualStrings("turn", no.scope);
    }
    // Nothing to show, nothing to give.
    const empty = try testValue(arena, "{\"permissions\":\"all\"}");
    try testing.expect((try permissions(arena, empty, null)).input == null);
    try testing.expectEqual(@as(usize, 0), grant(empty, .approve).permissions.object.count());
    // Nor can a person have seen all of one that is cut.
    const deep = try testValue(arena, try tool_json.nestedAlloc(arena, tool_json.MAX_DEPTH + 5, "{\"permissions\":", "}"));
    try testing.expectEqual(@as(usize, 0), grant(deep, .approve).permissions.object.count());
}
