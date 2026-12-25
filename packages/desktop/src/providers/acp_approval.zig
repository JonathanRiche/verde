//! What an ACP agent asks a person to approve, read from
//! `session/request_permission`.
//!
//! The protocol leaves open what a request says. fx 0.0.20, Grok 2.0.25 and
//! Antigravity send the tool's whole input as `rawInput`; Cursor sends none, but
//! the command as the title. The rest is a title only, and the card says so.

const std = @import("std");
const types = @import("types.zig");
const tool_request = @import("tool_request.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Details = types.ApprovalDetails;
const Error = error{OutOfMemory};

/// The results borrow from `params` and are otherwise `arena`'s.
pub fn read(arena: Allocator, agent: []const u8, params: Value) Error!Details {
    const call = field(params, "toolCall") orelse params;
    const title = string(call, "title") orelse string(params, "title") orelse "";
    const kind = string(call, "kind") orelse "";
    const name = string(call, "name") orelse title;
    const content = try readContent(arena, call);
    const words = content.text orelse string(params, "description") orelse string(params, "body");

    const input = field(call, "rawInput") orelse Value.null;
    if (input == .object and input.object.count() > 0) {
        // Grok wraps the tool of a connected server.
        if (string(input, "tool_name")) |tool| if (field(input, "tool_input")) |inner|
            return .{ .agent = agent, .kind = .tool, .name = tool, .input = inner, .says = words };
        // Only the protocol's kind says that `command` means a command here.
        const runs = std.mem.eql(u8, kind, "execute");
        const edits = std.mem.eql(u8, kind, "edit");
        var details = try tool_request.read(arena, .{
            .agent = agent,
            .name = if (runs) "shell" else if (edits) "edit" else name,
            .own = (runs or edits) and !std.mem.startsWith(u8, name, "mcp"),
            .input = input,
        });
        if (details.kind == .tool) details.name = name;
        if (details.says == null) details.says = words;
        return details;
    }

    if (content.files.len > 0) return .{ .agent = agent, .kind = .file_change, .files = content.files, .says = words };
    if (content.input) |arguments| return .{ .agent = agent, .kind = .tool, .name = name, .input = arguments };
    if (std.mem.eql(u8, kind, "execute") and title.len > 0) {
        if (try quotedCommand(arena, title)) |command| return .{ .agent = agent, .kind = .command, .command = command, .says = words };
        if (std.mem.eql(u8, agent, "FX"))
            return .{ .agent = agent, .kind = .command, .command = title, .says = words, .missing = "FX sent only a shortened command." };
    }
    return .{
        .agent = agent,
        .kind = .tool,
        .name = name,
        // An empty input is an answer too, if it was sent.
        .input = if (input == .object) input else null,
        .says = words,
        .missing = if (input == .object or name.len == 0) null else try std.fmt.allocPrint(arena, "{s} sent only this title.", .{agent}),
    };
}

/// Cursor's title for a command: all of it in backticks, those inside escaped.
fn quotedCommand(arena: Allocator, title: []const u8) Error!?[]const u8 {
    if (title.len < 3 or title[0] != '`' or title[title.len - 1] != '`') return null;
    const inner = title[1 .. title.len - 1];
    // Another one in between ends the command: then it is some other title.
    for (inner, 0..) |byte, index| if (byte == '`' and (index == 0 or inner[index - 1] != '\\')) return null;
    if (inner[inner.len - 1] == '\\') return null;
    return try std.mem.replaceOwned(u8, arena, inner, "\\`", "`");
}

const Content = struct {
    text: ?[]const u8 = null,
    input: ?Value = null,
    files: []const types.ApprovalFile = &.{},
};

fn readContent(arena: Allocator, call: Value) Error!Content {
    const list = field(call, "content") orelse return .{};
    if (list != .array) return .{};
    var result: Content = .{};
    var files: std.ArrayList(types.ApprovalFile) = .empty;
    var text: std.ArrayList(u8) = .empty;
    for (list.array.items) |entry| {
        if (std.mem.eql(u8, string(entry, "type") orelse "", "diff")) {
            const path = string(entry, "path") orelse continue;
            const new = textField(entry, "newText") orelse continue;
            const old = textField(entry, "oldText");
            try files.append(arena, .{ .path = path, .kind = if (old == null) .create else .change, .old_text = old, .new_text = new, .whole = true });
            continue;
        }
        const words = string(field(entry, "content") orelse continue, "text") orelse continue;
        if (result.input == null) if (try fencedJson(arena, words)) |value| {
            result.input = value;
            continue;
        };
        if (text.items.len > 0) try text.append(arena, '\n');
        try text.appendSlice(arena, words);
    }
    result.files = files.items;
    if (text.items.len > 0) result.text = text.items;
    return result;
}

/// The arguments of a connected tool, as Cursor writes them.
fn fencedJson(arena: Allocator, text: []const u8) Error!?Value {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (!std.mem.startsWith(u8, trimmed, "```json") or !std.mem.endsWith(u8, trimmed, "```") or trimmed.len < 10) return null;
    return std.json.parseFromSliceLeaky(Value, arena, trimmed[7 .. trimmed.len - 3], .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}

fn textField(value: Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

fn string(value: Value, name: []const u8) ?[]const u8 {
    const found = textField(value, name) orelse return null;
    return if (found.len > 0) found else null;
}

const testing = std.testing;

fn testRead(arena: Allocator, agent: []const u8, json: []const u8) !Details {
    return read(arena, agent, try std.json.parseFromSliceLeaky(Value, arena, json, .{}));
}

test "fx and Grok: the command is the input, not the title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try testRead(arena, "FX", "{\"toolCall\":{\"name\":\"shell\",\"title\":\"shell.run echo one...\",\"kind\":\"execute\",\"rawInput\":{\"action\":\"run\",\"command\":\"echo one\\necho two\"}}}");
    try testing.expectEqualStrings("echo one\necho two", fx.command.?);
    try testing.expect(fx.missing == null and fx.input == null);
    const file = try testRead(arena, "FX", "{\"toolCall\":{\"name\":\"edit_file\",\"title\":\"file_mutation\",\"kind\":\"edit\",\"rawInput\":{\"path\":\"a\",\"file_path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\",\"old_text\":\"x\",\"new_text\":\"y\"}}}");
    try testing.expectEqualStrings("y", file.files[0].new_text.?);
    const grok = try testRead(arena, "Grok", "{\"toolCall\":{\"title\":\"Execute `ls`\",\"kind\":\"execute\",\"rawInput\":{\"variant\":\"Bash\",\"command\":\"ls\",\"description\":\"probe\",\"is_background\":false}}}");
    try testing.expectEqualStrings("ls", grok.command.?);
    try testing.expectEqualStrings("probe", grok.says.?);
    const tool = try testRead(arena, "Grok", "{\"toolCall\":{\"title\":\"files__run\",\"kind\":\"other\",\"rawInput\":{\"variant\":\"MCPTool\",\"tool_name\":\"files__run\",\"tool_input\":{\"command\":\"x\"}}}}");
    try testing.expectEqual(types.ApprovalKind.tool, tool.kind);
    try testing.expectEqualStrings("x", tool.input.?.object.get("command").?.string);
    // `command` of some other tool isn't one.
    const other = try testRead(arena, "FX", "{\"toolCall\":{\"name\":\"mcp_files_run\",\"title\":\"Run\",\"kind\":\"execute\",\"rawInput\":{\"command\":\"x\"}}}");
    try testing.expectEqual(types.ApprovalKind.tool, other.kind);
    try testing.expectEqualStrings("mcp_files_run", other.name);
}

test "Cursor: the command is the title, and the text its words" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = try testRead(arena, "Cursor", "{\"toolCall\":{\"title\":\"`echo \\\\`date\\\\` && ls`\",\"kind\":\"execute\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"Not in the allowlist\"}}]}}");
    try testing.expectEqualStrings("echo `date` && ls", command.command.?);
    try testing.expectEqualStrings("Not in the allowlist", command.says.?);
    try testing.expect(command.missing == null);
    const edit = try testRead(arena, "Cursor", "{\"toolCall\":{\"title\":\"Edit `a`\",\"kind\":\"edit\",\"content\":[{\"type\":\"diff\",\"path\":\"a\",\"oldText\":\"x\\n\",\"newText\":\"y\\n\"},{\"type\":\"diff\",\"path\":\"b\",\"newText\":\"z\"}]}}");
    try testing.expect(edit.files.len == 2 and edit.files[0].whole and edit.files[1].kind == .create);
    const tool = try testRead(arena, "Cursor", "{\"toolCall\":{\"title\":\"files: edit\",\"kind\":\"other\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"```json\\n{\\\"path\\\":\\\"a\\\"}\\n```\"}}]}}");
    try testing.expectEqualStrings("a", tool.input.?.object.get("path").?.string);
    // A title that only quotes something isn't a command.
    const quoting = try testRead(arena, "Cursor", "{\"toolCall\":{\"title\":\"`ls` and `make`\",\"kind\":\"execute\"}}");
    try testing.expectEqual(types.ApprovalKind.tool, quoting.kind);
}

test "an agent that sends a title only: the card says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try testRead(arena, "FX", "{\"toolCall\":{\"title\":\"shell.run make...\",\"kind\":\"execute\"}}");
    try testing.expectEqualStrings("FX sent only a shortened command.", fx.missing.?);
    const other = try testRead(arena, "My agent", "{\"toolCall\":{\"title\":\"Do it\",\"kind\":\"execute\"},\"description\":\"Harmless\"}");
    try testing.expectEqualStrings("Do it", other.name);
    try testing.expectEqualStrings("My agent sent only this title.", other.missing.?);
    try testing.expectEqualStrings("Harmless", other.says.?);
}
