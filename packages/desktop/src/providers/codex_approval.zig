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
    return .{ .agent = AGENT, .kind = .permissions, .input = object(params, "permissions"), .says = string(params, "reason"), .notes = notes.items };
}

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
