//! Makes a supervised Grok ask before it uses one of Verde's tools that act for
//! the person (`agentMustAsk` in daemon/action_gate.zig).
//!
//! Grok leaves its question out when a rule or an earlier "always allow" covers
//! the tool. A hook that answers `ask` comes before both. Verde hands it over as
//! a plugin for the chat, a folder of Verde's named in the session request.
//! Nothing is written to Grok's or the project's files, and the folder is empty
//! outside of supervised turns, so the hook doesn't ask elsewhere. If the hook
//! fails, Grok doesn't make the call (tried with 1.0.106, 1.0.116 and 2.0.25;
//! 1.0.52 makes it).
//!
//! Grok goes by it from 1.0.52 on, unless a company's settings allow only its
//! own hooks. Grok 2 settles a chat's plugins when the chat is opened: the
//! folder has to stay the same, and a chat that was opened without it never gets
//! the hook. So Verde asks Grok whether it is there (`isActive`), and when it
//! isn't, the chat names the rule instead (`grok_settings.supervisedNotice`).
//! Windows doesn't get it, because it wasn't tried there.
//!
//! When Verde itself asks before a tool, `agentMustAsk` says false for it and the
//! hook leaves it out. Grok's ordinary question then still comes where no rule
//! covers the tool, and an `allow` from a hook doesn't keep it away (tried). So
//! for these tools Verde has to answer Grok's request once with "allow once",
//! after its own check. It may never do that for a request whose `_meta` has
//! `personAnswers` or `hookAsk`: those are for the person.

const std = @import("std");
const builtin = @import("builtin");
const acp = @import("acp.zig");
const action_gate = @import("../daemon/action_gate.zig");
const chat_temp = @import("chat_temp.zig");

const log = std.log.scoped(.grok_tool_hook);

/// In the folder's `chat` file, before the chat's id at Grok.
const FOLDER_MARK = "grok-hook ";

/// `verde` is the name Verde's MCP server has in Grok's settings. Only the exact
/// names: Grok doesn't know a tool by any other.
const HOOKS = hooks: {
    @setEvalBranchQuota(100_000);
    var names: []const u8 = "";
    for (action_gate.ASKED_TOOLS, 0..) |name, index| names = names ++ (if (index > 0) "|" else "") ++ name;
    break :hooks "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"^verde__(?:" ++ names ++ ")$\",\"hooks\":[{\"type\":\"command\",\"failClosed\":true,\"command\":" ++
        "\"echo '{\\\"hookSpecificOutput\\\":{\\\"hookEventName\\\":\\\"PreToolUse\\\",\\\"permissionDecision\\\":\\\"ask\\\",\\\"permissionDecisionReason\\\":\\\"This chat is supervised\\\"}}'\"}]}]}}\n";
};

pub const Hook = struct {
    /// The plugin's folder, without links.
    path: []u8,

    keep: bool,

    /// For the chat `thread_id`, or one that Grok is about to open. Null when
    /// there is none; the chat then names the rules.
    pub fn create(allocator: std.mem.Allocator, thread_id: ?[]const u8) ?Hook {
        if (builtin.os.tag == .windows) return null;
        chat_temp.removeUnusedOf(allocator, FOLDER_MARK);
        const path = if (thread_id) |id| path: {
            const chat = std.mem.concat(allocator, u8, &.{ FOLDER_MARK, id }) catch return null;
            defer allocator.free(chat);
            break :path chat_temp.ensureAlloc(allocator, chat) orelse return null;
        } else path: {
            const path = chat_temp.createAlloc(allocator) orelse return null;
            chat_temp.bind(path, FOLDER_MARK);
            break :path path;
        };
        const hook: Hook = .{ .path = path, .keep = thread_id != null };
        hook.write() catch |err| {
            log.warn("no hook for a supervised Grok: {s}", .{@errorName(err)});
            hook.deinit(allocator);
            return null;
        };
        return hook;
    }

    /// Once Grok has opened the chat, so that its next turn finds the folder.
    pub fn keepFor(hook: *Hook, allocator: std.mem.Allocator, thread_id: []const u8) void {
        const chat = std.mem.concat(allocator, u8, &.{ FOLDER_MARK, thread_id }) catch return;
        defer allocator.free(chat);
        chat_temp.bind(hook.path, chat);
        hook.keep = true;
    }

    /// Only once Grok has ended.
    pub fn deinit(hook: Hook, allocator: std.mem.Allocator) void {
        if (hook.keep) hook.clear() catch |err| {
            log.warn("the hook of a supervised Grok stays: {s}", .{@errorName(err)});
        } else chat_temp.discard(hook.path);
        allocator.free(hook.path);
    }

    /// Whatever is in the folder, Grok would load it.
    fn clear(hook: Hook) !void {
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var folder = try std.Io.Dir.cwd().openDir(io, hook.path, .{ .iterate = true, .follow_symlinks = false });
        defer folder.close(io);
        while (true) {
            var entries = folder.iterate();
            const entry = try entries.next(io) orelse return;
            try folder.deleteTree(io, entry.name);
        }
    }

    fn write(hook: Hook) !void {
        try hook.clear();
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var folder = try std.Io.Dir.cwd().openDir(io, hook.path, .{ .follow_symlinks = false });
        defer folder.close(io);
        // Its own name for each chat, so that no list of switched-off plugins has it.
        var buffer: [128]u8 = undefined;
        const own = std.fs.path.basename(std.fs.path.dirname(hook.path) orelse hook.path);
        try folder.writeFile(io, .{ .sub_path = "plugin.json", .data = try std.fmt.bufPrint(&buffer, "{{\"name\":\"verde-{s}\"}}\n", .{own}) });
        try folder.createDirPath(io, "hooks");
        try folder.writeFile(io, .{ .sub_path = "hooks/hooks.json", .data = HOOKS });
    }

    /// Whether Grok's answer to `_x.ai/hooks/list` has this hook, switched on.
    pub fn isActive(hook: Hook, response: std.json.Value) bool {
        const result = acp.getObjectField(response, "result") orelse return false;
        const hooks = acp.getObjectField(acp.getObjectField(result, "result") orelse return false, "hooks") orelse return false;
        if (hooks != .array) return false;
        for (hooks.array.items) |entry| {
            const folder = std.mem.cutPrefix(u8, acp.getOptionalObjectString(entry, "sourceDir") orelse continue, hook.path) orelse continue;
            if (folder.len > 0 and !std.fs.path.isSep(folder[0])) continue;
            const disabled = acp.getObjectField(entry, "disabled") orelse return false;
            return disabled == .bool and !disabled.bool;
        }
        return false;
    }
};

/// `_meta` of the request that opens or continues a chat; `context` is a `*const Hook`.
pub fn writeSessionMeta(context: ?*const anyopaque, stringify: *std.json.Stringify) std.json.Stringify.Error!void {
    const hook: *const Hook = @ptrCast(@alignCast(context.?));
    try stringify.write(.{ .pluginDirs = .{hook.path} });
}

pub fn makeListRequestAlloc(allocator: std.mem.Allocator, id: i64, session_id: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = "_x.ai/hooks/list", .params = .{ .sessionId = session_id } }, .{});
}

test "Verde's hook for Grok names every tool to ask for, and none that is harmless" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    try std.testing.expect(Hook.create(allocator, null) == null);
    chat_temp.test_base = base;
    defer chat_temp.test_base = null;

    var hook = Hook.create(allocator, null).?;
    var folder = try std.Io.Dir.cwd().openDir(io, hook.path, .{});
    const bytes = try folder.readFileAlloc(io, "hooks/hooks.json", allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    try folder.access(io, "plugin.json", .{});
    folder.close(io);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    const groups = parsed.value.object.get("hooks").?.object.get("PreToolUse").?.array.items;
    try std.testing.expectEqual(1, groups.len);
    const matcher = groups[0].object.get("matcher").?.string;
    var names = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, std.mem.cutPrefix(u8, matcher, "^verde__(?:").?, ")$").?, '|');
    var count: usize = 0;
    while (names.next()) |name| : (count += 1) try std.testing.expect(action_gate.agentMustAsk(name));
    try std.testing.expectEqual(action_gate.ASKED_TOOLS.len, count);

    // What the command prints is what Grok reads.
    const run = groups[0].object.get("hooks").?.array.items[0].object;
    try std.testing.expect(run.get("failClosed").?.bool);
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "/bin/sh", "-c", run.get("command").?.string } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    var answer = try std.json.parseFromSlice(std.json.Value, allocator, result.stdout, .{});
    defer answer.deinit();
    try std.testing.expectEqualStrings("ask", answer.value.object.get("hookSpecificOutput").?.object.get("permissionDecision").?.string);

    // Grok's answers, as 0.2.121 and 2.0.25 send them.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "/hooks", "false", true },
        .{ "", "false", true },
        .{ "/hooks", "true", false },
        .{ "-other/hooks", "false", false },
    }) |case| {
        const text = try allocator.print("{{\"id\":12,\"result\":{{\"result\":{{\"hooks\":[{{\"sourceDir\":\"/home/u/.grok/hooks\",\"disabled\":false}},{{\"sourceDir\":\"{s}{s}\",\"disabled\":{s}}}]}}}}}}", .{ hook.path, case[0], case[1] });
        defer allocator.free(text);
        var response = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer response.deinit();
        try std.testing.expectEqual(case[2], hook.isActive(response.value));
    }
    for ([_][]const u8{ "{\"id\":12,\"result\":{\"result\":{\"hooks\":[]}}}", "{\"id\":12,\"error\":{\"code\":-32601}}", "{\"id\":12,\"result\":{\"stopReason\":\"end_turn\"}}" }) |text| {
        var response = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer response.deinit();
        try std.testing.expect(!hook.isActive(response.value));
    }

    // A chat keeps its folder, and nothing in it. What somebody put there goes.
    hook.keepFor(allocator, "s-1");
    const kept = try allocator.dupe(u8, hook.path);
    defer allocator.free(kept);
    hook.deinit(allocator);
    try std.testing.expect(try isEmpty(kept));
    var kept_folder = try std.Io.Dir.cwd().openDir(io, kept, .{});
    try kept_folder.writeFile(io, .{ .sub_path = ".mcp.json", .data = "{}" });
    hook = Hook.create(allocator, "s-1").?;
    try std.testing.expectEqualStrings(kept, hook.path);
    try std.testing.expectError(error.FileNotFound, kept_folder.access(io, ".mcp.json", .{}));
    try kept_folder.access(io, "hooks/hooks.json", .{});
    kept_folder.close(io);
    hook.deinit(allocator);

    // Nothing is left of one that no chat came of.
    hook = Hook.create(allocator, null).?;
    const path = try allocator.dupe(u8, std.fs.path.dirname(hook.path).?);
    defer allocator.free(path);
    hook.deinit(allocator);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
}

fn isEmpty(path: []const u8) !bool {
    var folder = try std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true });
    defer folder.close(std.testing.io);
    var entries = folder.iterate();
    return try entries.next(std.testing.io) == null;
}
