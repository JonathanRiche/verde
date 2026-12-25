//! What an agent's own tool is called with, read as a command or a file change
//! for a request for approval. Whatever isn't clearly one of them stays the
//! tool with its whole input: that is less easy to read, but never wrong.

const std = @import("std");
const types = @import("types.zig");
const tool_json = @import("tool_json.zig");

const Value = std.json.Value;
const Details = types.ApprovalDetails;
const Error = error{OutOfMemory};

/// More than this besides a command or a file change belongs into the text.
const REST_MAX: usize = 2048;

pub const Tool = struct {
    agent: []const u8,
    name: []const u8,
    /// Made by the agent, not by a server it is connected to: only then its
    /// fields have a known meaning.
    own: bool,
    input: Value,
};

/// Everything new in the result is `arena`'s; the rest is borrowed.
pub fn read(arena: std.mem.Allocator, tool: Tool) Error!Details {
    const whole: Details = .{ .agent = tool.agent, .kind = .tool, .name = tool.name, .input = tool.input };
    if (!tool.own or tool.input != .object) return whole;
    var rest = try tool.input.object.clone(arena);
    var details: Details = .{ .agent = tool.agent, .kind = .command, .name = tool.name };
    var notes: std.ArrayList([]const u8) = .empty;

    // Antigravity's name for it.
    const command_key = if (rest.contains("CommandLine")) "CommandLine" else "command";
    if (string(rest, command_key)) |command| {
        _ = rest.orderedRemove(command_key);
        if (rest.contains("command")) return whole;
        details.command = command;
        // A command in the hands of another tool can mean something else.
        if (tool.name.len > 0 and !namesOneOf(tool.name, &.{ "shell", "bash", "exec", "command", "terminal", "run", "cmd" }))
            try notes.append(arena, try std.fmt.allocPrint(arena, "The tool is {s}.", .{tool.name}));
    } else if (namesOneOf(tool.name, &.{ "write", "edit", "create", "replace", "patch" })) {
        details.kind = .file_change;
        details.files = try takeFiles(arena, &rest) orelse return whole;
    } else return whole;

    if (string(rest, "description")) |words| {
        _ = rest.orderedRemove("description");
        details.says = words;
    }
    for ([_][]const u8{ "run_in_background", "is_background" }) |key| {
        if (isTrue(rest, key)) {
            if (notes.items.len == 0 or !std.mem.eql(u8, notes.getLast(), BACKGROUND)) try notes.append(arena, BACKGROUND);
        } else if (!isFalse(rest, key)) continue;
        _ = rest.orderedRemove(key);
    }
    if (details.kind == .file_change) {
        const all = isTrue(rest, "replace_all");
        if (all) try notes.append(arena, "Replaces every match in the file.");
        if (all or isFalse(rest, "replace_all")) _ = rest.orderedRemove("replace_all");
    }
    // Names of the call itself, not of what it does.
    if (string(rest, "action")) |value| if (std.mem.eql(u8, value, "run")) {
        _ = rest.orderedRemove("action");
    };
    if (string(rest, "variant") != null) _ = rest.orderedRemove("variant");

    details.notes = notes.items;
    if (rest.count() == 0) return details;
    const left: Value = .{ .object = rest };
    if ((try tool_json.valueAlloc(arena, left, .{})).len > REST_MAX) return whole;
    details.input = left;
    return details;
}

pub const BACKGROUND: []const u8 = "Runs in the background.";

/// Takes the change out of `rest`. Null when there is none, or when two names
/// for the same thing disagree.
fn takeFiles(arena: std.mem.Allocator, rest: *std.json.ObjectMap) Error!?[]const types.ApprovalFile {
    const path = (takeString(rest, &.{ "file_path", "path", "filePath", "notebook_path", "target_file" }) catch return null) orelse return null;
    const content = takeString(rest, &.{ "content", "contents", "file_text" }) catch return null;
    var files: std.ArrayList(types.ApprovalFile) = .empty;
    if (takePassage(path, rest) catch return null) |file| try files.append(arena, file);
    if (rest.get("edits")) |edits| {
        if (edits != .array) return null;
        for (edits.array.items) |edit| {
            if (edit != .object) return null;
            var fields = try edit.object.clone(arena);
            const file = (takePassage(path, &fields) catch return null) orelse return null;
            if (isTrue(fields, "replace_all") or !(fields.count() == 0 or (fields.count() == 1 and isFalse(fields, "replace_all")))) return null;
            try files.append(arena, file);
        }
        _ = rest.orderedRemove("edits");
    }
    if (content) |text| {
        if (files.items.len > 0) return null;
        try files.append(arena, .{ .path = path, .kind = .write, .new_text = text });
    }
    return if (files.items.len > 0) files.items else null;
}

fn takePassage(path: []const u8, fields: *std.json.ObjectMap) error{Unclear}!?types.ApprovalFile {
    const old = try takeString(fields, &.{ "old_string", "old_text", "old_str", "oldString", "oldText", "find" });
    const new = try takeString(fields, &.{ "new_string", "new_text", "new_str", "newString", "newText", "new_source", "replace" });
    if (old == null and new == null) return null;
    return .{ .path = path, .old_text = old, .new_text = new };
}

/// The one text under any of `names`, all of which are taken.
fn takeString(fields: *std.json.ObjectMap, names: []const []const u8) error{Unclear}!?[]const u8 {
    var found: ?[]const u8 = null;
    for (names) |name| {
        const value = fields.get(name) orelse continue;
        if (value != .string) return error.Unclear;
        if (found) |text| if (!std.mem.eql(u8, text, value.string)) return error.Unclear;
        found = value.string;
        _ = fields.orderedRemove(name);
    }
    return found;
}

fn string(fields: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = fields.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn isTrue(fields: std.json.ObjectMap, name: []const u8) bool {
    const value = fields.get(name) orelse return false;
    return value == .bool and value.bool;
}

fn isFalse(fields: std.json.ObjectMap, name: []const u8) bool {
    const value = fields.get(name) orelse return false;
    return value == .bool and !value.bool;
}

fn namesOneOf(name: []const u8, words: []const []const u8) bool {
    for (words) |word| if (std.ascii.findIgnoreCase(name, word) != null) return true;
    return false;
}

const testing = std.testing;

fn testRead(arena: std.mem.Allocator, name: []const u8, own: bool, json: []const u8) !Details {
    return read(arena, .{ .agent = "Claude", .name = name, .own = own, .input = try std.json.parseFromSliceLeaky(Value, arena, json, .{}) });
}

test "an agent's own shell tool is a command, and nothing it was called with is lost" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try testRead(arena, "Bash", true, "{\"command\":\"make all\",\"description\":\"Build\",\"run_in_background\":true,\"timeout\":5}");
    try testing.expectEqual(types.ApprovalKind.command, plain.kind);
    try testing.expectEqualStrings("make all", plain.command.?);
    try testing.expectEqualStrings("Build", plain.says.?);
    try testing.expectEqual(@as(usize, 1), plain.notes.len);
    try testing.expectEqualStrings(BACKGROUND, plain.notes[0]);
    try testing.expectEqual(@as(usize, 1), plain.input.?.object.count());
    try testing.expect(plain.input.?.object.contains("timeout"));
    // Grok's and fx's names for the call itself.
    for ([_][]const u8{ "{\"variant\":\"Bash\",\"command\":\"ls\",\"is_background\":false}", "{\"action\":\"run\",\"command\":\"ls\"}", "{\"CommandLine\":\"ls\"}" }) |json| {
        const details = try testRead(arena, "shell", true, json);
        try testing.expectEqualStrings("ls", details.command.?);
        try testing.expect(details.input == null and details.notes.len == 0);
    }
    try testing.expectEqualStrings("The tool is Monitor.", (try testRead(arena, "Monitor", true, "{\"command\":\"make watch\"}")).notes[0]);
}

test "whatever isn't clearly a command or a file change stays the tool with its input" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = try std.fmt.allocPrint(arena, "{{\"command\":\"ls\",\"note\":\"{s}\"}}", .{&@as([REST_MAX]u8, @splat('x'))});
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "mcp__files__run", false, "{\"command\":\"ls\"}" },
        .{ "Bash", true, "{\"command\":[\"ls\"]}" },
        .{ "Bash", true, "{\"command\":\"ls\",\"CommandLine\":\"rm\"}" },
        .{ "Bash", true, long },
        .{ "Read", true, "{\"file_path\":\"a\"}" },
        .{ "Upload", true, "{\"path\":\"a\",\"content\":\"b\"}" },
        .{ "Edit", true, "{\"file_path\":\"a\",\"path\":\"b\",\"content\":\"c\"}" },
        .{ "Edit", true, "{\"file_path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\",\"content\":\"c\"}" },
        .{ "Edit", true, "{\"file_path\":\"a\",\"edits\":[{\"old_string\":\"x\",\"new_string\":\"y\",\"line\":3}]}" },
        .{ "Edit", true, "{\"file_path\":\"a\",\"edits\":[\"x\"]}" },
        .{ "Edit", true, "[]" },
    }) |case| {
        const details = try testRead(arena, case[0], case[1], case[2]);
        try testing.expectEqual(types.ApprovalKind.tool, details.kind);
        try testing.expectEqualStrings(case[0], details.name);
        const input = try std.json.parseFromSliceLeaky(Value, arena, case[2], .{});
        try testing.expectEqualStrings(try tool_json.valueAlloc(arena, input, .{}), try tool_json.valueAlloc(arena, details.input.?, .{}));
    }
}

test "an agent's own file tools are file changes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // fx sends each thing under two names.
    const written = try testRead(arena, "write_file", true, "{\"path\":\"n.txt\",\"file_path\":\"n.txt\",\"content\":\"new\\n\",\"contents\":\"new\\n\"}");
    try testing.expectEqual(types.ApprovalKind.file_change, written.kind);
    try testing.expectEqualStrings("n.txt", written.files[0].path);
    try testing.expectEqualStrings("new\n", written.files[0].new_text.?);
    try testing.expect(written.input == null);
    const edited = try testRead(arena, "Edit", true, "{\"file_path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\",\"replace_all\":true}");
    try testing.expectEqualStrings("x", edited.files[0].old_text.?);
    try testing.expectEqualStrings("Replaces every match in the file.", edited.notes[0]);
    const several = try testRead(arena, "MultiEdit", true, "{\"file_path\":\"a\",\"edits\":[{\"old_string\":\"x\",\"new_string\":\"y\"},{\"old_string\":\"v\",\"new_string\":\"w\",\"replace_all\":false}]}");
    try testing.expectEqual(@as(usize, 2), several.files.len);
    const notebook = try testRead(arena, "NotebookEdit", true, "{\"notebook_path\":\"n.ipynb\",\"new_source\":\"one\",\"cell_id\":\"3\"}");
    try testing.expectEqualStrings("one", notebook.files[0].new_text.?);
    try testing.expect(notebook.input.?.object.contains("cell_id"));
}
