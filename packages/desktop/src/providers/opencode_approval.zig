//! What OpenCode asks a person to approve.
//!
//! Its request names what a tool touches, for a command only the parts it was
//! split into. What really runs is the input of the tool call behind it, which
//! the client reads from the message. Shapes seen with OpenCode 2.6.4.

const std = @import("std");
const types = @import("types.zig");
const tool_request = @import("tool_request.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Details = types.ApprovalDetails;
const Error = error{OutOfMemory};

const AGENT: []const u8 = "OpenCode";

/// The tool call a request is about.
pub const Source = struct { message_id: []const u8, call_id: []const u8 };

pub fn source(permission: Value) ?Source {
    const from = field(permission, "source") orelse return null;
    return .{
        .message_id = string(from, "messageID") orelse return null,
        .call_id = string(from, "id") orelse string(from, "callID") orelse return null,
    };
}

pub const Call = struct { name: []const u8, input: Value };

/// `message` is OpenCode's answer to `GET /session/{id}/message/{id}`.
pub fn findCall(message: Value, call_id: []const u8) ?Call {
    const content = field(field(message, "data") orelse return null, "content") orelse return null;
    if (content != .array) return null;
    for (content.array.items) |part| {
        if (!std.mem.eql(u8, string(part, "type") orelse "", "tool")) continue;
        if (!std.mem.eql(u8, string(part, "id") orelse "", call_id)) continue;
        const input = field(field(part, "state") orelse return null, "input") orelse return null;
        if (input != .object) return null;
        return .{ .name = string(part, "name") orelse return null, .input = input };
    }
    return null;
}

/// The results borrow from `permission` and `call`, and are otherwise `arena`'s.
pub fn read(arena: Allocator, permission: Value, call: ?Call) Error!Details {
    const action = string(permission, "action") orelse "";
    const shell = isShell(action) or (call != null and isShell(call.?.name));
    var details: Details = if (call) |tool|
        try tool_request.read(arena, .{ .agent = AGENT, .name = tool.name, .own = shell or isFileTool(tool.name), .input = tool.input })
    else if (shell)
        .{ .agent = AGENT, .kind = .command, .command = try joinResources(arena, permission, "\n"), .missing = "OpenCode sent only parts of the command." }
    else
        .{
            .agent = AGENT,
            .kind = .tool,
            .name = action,
            .input = field(field(permission, "metadata") orelse .null, "input") orelse field(permission, "metadata") orelse field(permission, "resources"),
        };

    // The diff OpenCode made of its edit is easier to judge than its input.
    if (std.mem.eql(u8, action, "edit")) if (try readFiles(arena, permission)) |files| {
        details = .{ .agent = AGENT, .kind = .file_change, .files = files, .says = details.says, .notes = details.notes };
    };

    var notes: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, action, "external_directory"))
        try notes.append(arena, try std.fmt.allocPrint(arena, "Reaches outside the chat's folders: {s}", .{try joinResources(arena, permission, ", ")}));
    try notes.appendSlice(arena, details.notes);
    details.notes = notes.items;
    if (details.says == null) details.says = string(permission, "message");
    return details;
}

fn isShell(name: []const u8) bool {
    return std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash");
}

fn isFileTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit");
}

/// Null unless every file comes with its diff.
fn readFiles(arena: Allocator, permission: Value) Error!?[]const types.ApprovalFile {
    const list = field(field(permission, "metadata") orelse return null, "files") orelse return null;
    if (list != .array or list.array.items.len == 0) return null;
    const files = try arena.alloc(types.ApprovalFile, list.array.items.len);
    for (files, list.array.items) |*file, item| {
        const status = string(item, "status") orelse "";
        file.* = .{
            .path = string(item, "file") orelse return null,
            .patch = hunks(string(item, "patch") orelse return null),
            .kind = if (std.mem.eql(u8, status, "added")) .create else if (std.mem.eql(u8, status, "deleted")) .delete else .change,
        };
    }
    return files;
}

/// Without the lines before the first hunk, which only repeat the name.
fn hunks(patch: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, patch, "Index: ")) return patch;
    const at = std.mem.indexOf(u8, patch, "\n@@ ") orelse return patch;
    return patch[at + 1 ..];
}

fn joinResources(arena: Allocator, permission: Value, separator: []const u8) Error![]const u8 {
    const list = field(permission, "resources") orelse return "";
    if (list != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (list.array.items) |item| {
        if (item != .string) continue;
        if (out.items.len > 0) try out.appendSlice(arena, separator);
        try out.appendSlice(arena, item.string);
    }
    return out.items;
}

fn field(value: Value, name: []const u8) ?Value {
    const found = if (value == .object) value.object.get(name) orelse return null else return null;
    return if (found == .null) null else found;
}

fn string(value: Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string and found.string.len > 0) found.string else null;
}

const testing = std.testing;

fn testValue(arena: Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{});
}

test "an OpenCode command is the input of its tool call, not the parts in the request" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const permission = try testValue(arena, "{\"id\":\"p\",\"action\":\"shell\",\"resources\":[\"echo one\",\"git status\"],\"source\":{\"type\":\"tool\",\"messageID\":\"m\",\"id\":\"c\"}}");
    const from = source(permission).?;
    try testing.expectEqualStrings("m", from.message_id);
    const message = try testValue(arena, "{\"data\":{\"content\":[{\"type\":\"text\",\"text\":\"x\"},{\"type\":\"tool\",\"id\":\"b\",\"name\":\"shell\",\"state\":{\"input\":{\"command\":\"no\"}}},{\"type\":\"tool\",\"id\":\"c\",\"name\":\"shell\",\"state\":{\"input\":{\"command\":\"echo one || git status\",\"description\":\"Look\"}}}]}}");
    const whole = try read(arena, permission, findCall(message, from.call_id).?);
    try testing.expectEqualStrings("echo one || git status", whole.command.?);
    try testing.expectEqualStrings("Look", whole.says.?);
    try testing.expect(whole.missing == null);
    try testing.expect(findCall(message, "d") == null);

    const parts = try read(arena, permission, null);
    try testing.expectEqualStrings("echo one\ngit status", parts.command.?);
    try testing.expectEqualStrings("OpenCode sent only parts of the command.", parts.missing.?);
}

test "OpenCode's edits, connected tools and folders outside the chat" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const edit = try read(arena, try testValue(arena, "{\"action\":\"edit\",\"resources\":[\"n.txt\"],\"metadata\":{\"files\":[{\"file\":\"n.txt\",\"patch\":\"Index: n.txt\\n====\\n--- n.txt\\n+++ n.txt\\n@@ -0,0 +1,1 @@\\n+new\\n\",\"status\":\"added\"}]}}"), null);
    try testing.expectEqual(types.ApprovalKind.file_change, edit.kind);
    try testing.expectEqualStrings("@@ -0,0 +1,1 @@\n+new\n", edit.files[0].patch.?);
    try testing.expect(edit.files[0].kind == .create and edit.missing == null);
    const tool = try read(arena, try testValue(arena, "{\"action\":\"files_edit\",\"resources\":[\"*\"],\"metadata\":{\"input\":{\"note\":\"x\"}}}"), null);
    try testing.expectEqualStrings("files_edit", tool.name);
    try testing.expect(tool.input.?.object.contains("note"));
    const call: Call = .{ .name = "shell", .input = try testValue(arena, "{\"command\":\"cat /etc/hosts\"}") };
    const outside = try read(arena, try testValue(arena, "{\"action\":\"external_directory\",\"resources\":[\"/etc/*\"]}"), call);
    try testing.expectEqualStrings("cat /etc/hosts", outside.command.?);
    try testing.expectEqualStrings("Reaches outside the chat's folders: /etc/*", outside.notes[0]);
}
