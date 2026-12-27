//! What a supervised chat says when its agent can work without asking.
//!
//! An agent's code looks before every supervised turn and sends at most one
//! notice, as one text. The daemon writes it into the chat only when it differs
//! from the last one there (`noteSupervisedChat` in `terminal/sessionizer.zig`).
//! For another agent: write a function like the ones that use `Look`, and hand
//! it to `lookAndSend` once the agent has started, before the prompt is sent.
//!
//! What Verde can't read counts as something that can approve.

const std = @import("std");
const toml = @import("toml");
const action_gate = @import("../daemon/action_gate.zig");
const provider_types = @import("types.zig");

const log = std.log.scoped(.supervised_notice);

const MAX_FILE_BYTES = 2 * 1024 * 1024;
const MAX_NAMES = 3;

const MAY_RUN = "Commands may run here without asking you.";

/// Whether this turn is one a notice belongs to: supervised, in a chat, and not
/// a quick reply beside a running task, which can't use tools.
pub fn wanted(request: provider_types.SendPromptRequest) bool {
    return request.on_stream_event != null and !request.mid_task_reply and
        (request.approval_policy orelse .on_request) != .never;
}

pub fn send(request: provider_types.SendPromptRequest, body: []const u8) void {
    if (!wanted(request)) return;
    request.on_stream_event.?(request.stream_context, .{ .supervised_notice = .{ .body = body } });
}

/// Calls `find(*Look, args...)` and sends the text it returns, if any.
pub fn lookAndSend(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: provider_types.SendPromptRequest,
    comptime find: anytype,
    args: anytype,
) void {
    if (!wanted(request)) return;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var look: Look = .{ .arena = arena.allocator(), .io = io };
    const body: ?[]const u8 = @call(.auto, find, .{&look} ++ args) catch |err| {
        log.warn("supervised notice failed: {s}", .{@errorName(err)});
        return;
    };
    send(request, body orelse return);
}

pub fn Read(comptime T: type) type {
    return union(enum) { absent, unreadable, found: T };
}

/// One look at the files that decide whether an agent asks, and what it found.
/// Everything it returns lives in `arena`.
pub const Look = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    /// Whole sentences about the person's own settings.
    own: std.ArrayList([]const u8) = .empty,
    /// Names of the project's files that can approve commands.
    project: std.ArrayList([]const u8) = .empty,
    /// Names of the project's files that can't be read.
    unread: std.ArrayList([]const u8) = .empty,

    /// The notice for what was found; null when there is nothing to say.
    pub fn text(look: *Look) error{OutOfMemory}!?[]const u8 {
        const arena = look.arena;
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.appendSlice(arena, look.own.items);
        if (look.project.items.len > 0) try parts.append(arena, try arena.print(
            "This project's {s} can approve commands, and Verde can't turn that off.",
            .{try namesAlloc(arena, look.project.items)},
        ));
        if (look.unread.items.len > 0) try parts.append(arena, try arena.print(
            "{s} can't be read, so Verde treats {s} that can approve.",
            .{ try namesAlloc(arena, look.unread.items), if (look.unread.items.len == 1) "it as one" else "them as ones" },
        ));
        if (parts.items.len == 0) return null;
        try parts.append(arena, MAY_RUN);
        return try std.mem.join(arena, " ", parts.items);
    }

    pub fn add(look: *Look, list: *std.ArrayList([]const u8), item: []const u8) error{OutOfMemory}!void {
        return addOnce(look.arena, list, item);
    }

    pub fn path(look: *Look, parts: []const []const u8) error{OutOfMemory}![]const u8 {
        return std.fs.path.join(look.arena, parts);
    }

    /// A file that doesn't exist or is blank is `absent`. Never waits: a
    /// project can hold a pipe nobody writes to.
    pub fn read(look: *Look, file: []const u8) error{OutOfMemory}!Read([]const u8) {
        const dir = std.Io.Dir.cwd();
        const stat = dir.statFile(look.io, file, .{}) catch |err| return if (isMissing(err)) .absent else .unreadable;
        if (stat.kind != .file) return .unreadable;
        const content = dir.readFileAlloc(look.io, file, look.arena, .limited(MAX_FILE_BYTES)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return if (isMissing(err)) .absent else .unreadable;
        };
        if (std.mem.trim(u8, content, &std.ascii.whitespace).len == 0) return .absent;
        return .{ .found = content };
    }

    pub fn readJson(look: *Look, file: []const u8) error{OutOfMemory}!Read(std.json.Value) {
        const content = switch (try look.read(file)) {
            .absent => return .absent,
            .unreadable => return .unreadable,
            .found => |content| content,
        };
        const value = std.json.parseFromSliceLeaky(std.json.Value, look.arena, content, .{ .duplicate_field_behavior = .use_last }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .unreadable;
        };
        return if (value == .object) .{ .found = value } else .unreadable;
    }

    pub fn readToml(look: *Look, file: []const u8) error{OutOfMemory}!Read(*const toml.Table) {
        const content = switch (try look.read(file)) {
            .absent => return .absent,
            .unreadable => return .unreadable,
            .found => |content| content,
        };
        const table = toml.parseSlice(look.arena, content, null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .unreadable;
        };
        return .{ .found = table };
    }

    pub fn exists(look: *Look, file: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(look.io, file, .{}) catch |err| return !isMissing(err);
        return true;
    }

    /// `file` without links, or as it is when that can't be told.
    pub fn realPath(look: *Look, file: []const u8) error{OutOfMemory}![]const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(look.io, file, look.arena) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return file;
        };
    }

    /// Whether `file` is really in `folder` (a real path) and not brought in by a link.
    pub fn isInside(look: *Look, folder: []const u8, file: []const u8) error{OutOfMemory}!bool {
        const real = try look.realPath(file);
        if (!std.mem.startsWith(u8, real, folder)) return false;
        return std.fs.path.isSep(folder[folder.len - 1]) or (real.len > folder.len and std.fs.path.isSep(real[folder.len]));
    }

    /// The folders whose files can apply to a chat in `cwd`, from there up to
    /// the top of its Git checkout. Outside Git only `cwd`.
    pub fn projectFolders(look: *Look, cwd: []const u8) error{OutOfMemory}![]const []const u8 {
        var folders: std.ArrayList([]const u8) = .empty;
        var folder = try look.realPath(cwd);
        while (true) {
            try folders.append(look.arena, folder);
            if (look.exists(try look.path(&.{ folder, ".git" }))) return folders.items;
            folder = std.fs.path.dirname(folder) orelse return folders.items[0..1];
        }
    }
};

/// The person's own rules that allow everything of a kind. With all file
/// changes an agent can also write what the next command runs. They are the
/// person's choice and count, so the chat only names them.
pub const WideRules = struct {
    /// Which of `action_gate.ASKED_TOOLS`.
    pub const ToolSet = std.bit_set.Static(action_gate.ASKED_TOOLS.len);
    pub const Kind = struct {
        commands: bool = false,
        files: bool = false,
        tools: ToolSet = .empty,

        pub fn with(kind: Kind, other: Kind) Kind {
            return .{ .commands = kind.commands or other.commands, .files = kind.files or other.files, .tools = kind.tools.unionWith(other.tools) };
        }

        pub fn without(kind: Kind, held: Kind) Kind {
            return .{ .commands = kind.commands and !held.commands, .files = kind.files and !held.files, .tools = kind.tools.differenceWith(held.tools) };
        }

        pub fn both(kind: Kind, other: Kind) Kind {
            return kind.without(kind.without(other));
        }

        pub fn isNone(kind: Kind) bool {
            return !kind.commands and !kind.files and kind.tools.count() == 0;
        }
    };
    const Rule = struct { kind: Kind, whose: []const u8, text: []const u8 };

    look: *Look,
    /// The agent that goes by these rules.
    agent: []const u8,
    home: []const u8,
    allowed: std.ArrayList(Rule) = .empty,
    /// What the person also has a rule for that asks or forbids. It wins.
    held: Kind = .{},

    /// Adds `rule` as it is written in `file`, the settings of `whose` program.
    pub fn allow(rules: *WideRules, kind: Kind, rule: []const u8, whose: []const u8, file: []const u8) error{OutOfMemory}!void {
        const arena = rules.look.arena;
        const shown = if (std.mem.cutPrefix(u8, file, rules.home)) |below|
            if (below.len > 0 and std.fs.path.isSep(below[0])) try std.mem.concat(arena, u8, &.{ "~", below }) else file
        else
            file;
        const text_ = try arena.print("`{s}` in `{s}`", .{ std.mem.trim(u8, rule, &std.ascii.whitespace), shown });
        try rules.allowed.append(arena, .{ .kind = kind, .whose = whose, .text = text_ });
    }

    pub fn hold(rules: *WideRules, kind: Kind) void {
        rules.held = rules.held.with(kind);
    }

    /// The sentences for the chat; null when no rule allows everything. They
    /// name every such rule, because each one is enough. Tried with Grok,
    /// Cursor and fx: without these entries they ask again from the next message on.
    pub fn text(rules: *WideRules) error{OutOfMemory}!?[]const u8 {
        const arena = rules.look.arena;
        var all: Kind = .{};
        var whose: std.ArrayList([]const u8) = .empty;
        var entries: std.ArrayList([]const u8) = .empty;
        for (rules.allowed.items) |rule| {
            const kind = rule.kind.without(rules.held);
            if (kind.isNone()) continue;
            all = all.with(kind);
            try addOnce(arena, &whose, rule.whose);
            try addOnce(arena, &entries, rule.text);
        }
        if (entries.items.len == 0) return null;
        var what: std.ArrayList([]const u8) = .empty;
        var does: std.ArrayList([]const u8) = .empty;
        if (all.commands) {
            try what.append(arena, "every command");
            // It still asks before some, such as ones with a redirect.
            try does.append(arena, "runs most commands");
        }
        if (all.files) {
            try what.append(arena, "every file change");
            try does.append(arena, "changes files");
        }
        if (all.tools.count() > 0) {
            try what.append(arena, if (all.tools.count() == ToolSet.bit_length) "Verde's tools" else "some of Verde's tools");
            try does.append(arena, "uses those tools");
        }
        return try arena.print("Your {s} settings allow {s} ({s}), so {s} doesn't ask before it {s} here.{s} Remove {s} to be asked again.", .{
            try listAlloc(arena, whose.items, "and"),
            try listAlloc(arena, what.items, "and"),
            try std.mem.join(arena, ", ", entries.items),
            rules.agent,
            try listAlloc(arena, does.items, "or"),
            if (all.files and !all.commands) " It can use that to run commands without asking, too." else "",
            if (entries.items.len == 1) "that entry" else "those entries",
        });
    }
};

fn addOnce(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), item: []const u8) error{OutOfMemory}!void {
    for (list.items) |known| if (std.mem.eql(u8, known, item)) return;
    try list.append(arena, item);
}

/// "a, b and c".
fn listAlloc(arena: std.mem.Allocator, items: []const []const u8, word: []const u8) error{OutOfMemory}![]const u8 {
    if (items.len < 2) return if (items.len == 1) items[0] else "";
    const last = items.len - 1;
    return arena.print("{s} {s} {s}", .{ try std.mem.join(arena, ", ", items[0..last]), word, items[last] });
}

/// The sentences that are there as one text; null when there is none.
pub fn joinAlloc(arena: std.mem.Allocator, sentences: []const ?[]const u8) error{OutOfMemory}!?[]const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (sentences) |sentence| try found.append(arena, sentence orelse continue);
    return if (found.items.len > 0) try std.mem.join(arena, " ", found.items) else null;
}

pub fn homeFolder(env: *const std.process.Environ.Map) ?[]const u8 {
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return null;
    return if (home.len > 0) home else null;
}

fn isMissing(err: anyerror) bool {
    return err == error.FileNotFound or err == error.NotDir;
}

/// "`a`, `b`, `c` and 2 more". In the same order every time.
pub fn namesAlloc(arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    const sorted = try arena.alloc([]const u8, names.len);
    for (names, sorted) |name, *copy| {
        // A project chooses its folders' names; they stay plain text here.
        const plain = try arena.dupe(u8, name);
        for (plain) |*byte| if (byte.* == '`' or std.ascii.isControl(byte.*)) {
            byte.* = '?';
        };
        copy.* = plain;
    }
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (sorted[0..@min(sorted.len, MAX_NAMES)], 0..) |name, index| {
        out.writer.print("{s}`{s}`", .{ if (index > 0) ", " else "", name }) catch return error.OutOfMemory;
    }
    if (sorted.len > MAX_NAMES) out.writer.print(" and {d} more", .{sorted.len - MAX_NAMES}) catch return error.OutOfMemory;
    return out.written();
}

pub fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

pub fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

/// Whether all of `name` fits `pattern`, with `*` for anything and `?` for one character.
pub fn matches(pattern: []const u8, name: []const u8, letters: enum { same_case, any_case }) bool {
    var at: usize = 0;
    var star: ?usize = null;
    var after_star: usize = 0;
    var index: usize = 0;
    while (index < name.len) {
        if (at < pattern.len and pattern[at] == '*') {
            star = at;
            after_star = index;
            at += 1;
        } else if (at < pattern.len and (pattern[at] == '?' or pattern[at] == name[index] or
            (letters == .any_case and std.ascii.toLower(pattern[at]) == std.ascii.toLower(name[index]))))
        {
            at += 1;
            index += 1;
        } else {
            // The last `*` takes one more character.
            at = (star orelse return false) + 1;
            after_star += 1;
            index = after_star;
        }
    }
    return std.mem.trimStart(u8, pattern[at..], "*").len == 0;
}

/// Whether a rule (`Edit(src/**)`) or a hook's matcher (`Read|Edit`) names only
/// tools that read, search or edit. Everything else can mean commands.
pub fn leavesCommandsAlone(rule: []const u8) bool {
    const names = [_][]const u8{
        "Read",                       "Edit",     "Write",       "MultiEdit",    "NotebookEdit", "Glob",
        "Grep",                       "LS",       "WebFetch",    "WebSearch",    "view_file",    "write_to_file",
        "replace_file_content",       "list_dir", "grep_search", "find_by_name", "search_web",   "read_url_content",
        "multi_replace_file_content",
    };
    const end = std.mem.findScalar(u8, rule, '(') orelse rule.len;
    var parts = std.mem.splitScalar(u8, rule[0..end], '|');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, &std.ascii.whitespace);
        for (names) |known| {
            if (std.ascii.eqlIgnoreCase(known, name)) break;
        } else return false;
    }
    return true;
}

/// Whether a list of rules has one that can stand for commands.
pub fn anyCommandRule(rules: ?std.json.Value) bool {
    const list = rules orelse return false;
    if (list != .array) return false;
    for (list.array.items) |rule| {
        if (rule == .string and !leavesCommandsAlone(rule.string)) return true;
    }
    return false;
}

/// Whether an event's hooks (`[{"matcher": …, "hooks": […]}]`) have one that is
/// called for commands.
pub fn anyCommandHook(event: std.json.Value) bool {
    if (event != .array) return false;
    for (event.array.items) |entry| {
        const hooks = field(entry, "hooks") orelse continue;
        if (hooks != .array or hooks.array.items.len == 0) continue;
        const matcher = stringField(entry, "matcher") orelse return true;
        if (!leavesCommandsAlone(matcher)) return true;
    }
    return false;
}

/// For the agents' tests: a person's folder `home` and a checkout `project`.
pub const TestFolders = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,

    pub fn init() !TestFolders {
        var folders: TestFolders = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}) };
        errdefer folders.deinit();
        try folders.tmp.dir.createDirPath(std.testing.io, "home");
        try folders.tmp.dir.createDirPath(std.testing.io, "project/.git");
        return folders;
    }

    pub fn deinit(folders: *TestFolders) void {
        folders.tmp.cleanup();
        folders.arena.deinit();
    }

    pub fn path(folders: *TestFolders, name: []const u8) ![]const u8 {
        const arena = folders.arena.allocator();
        const root = try folders.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
        return std.fs.path.join(arena, &.{ root, name });
    }

    pub fn put(folders: *TestFolders, name: []const u8, content: []const u8) !void {
        try folders.tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(name).?);
        try folders.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = content });
    }

    pub fn remove(folders: *TestFolders, name: []const u8) !void {
        try folders.tmp.dir.deleteTree(std.testing.io, name);
    }

    /// Checks what `find` says about a chat in the folder `cwd`.
    pub fn expectNotice(folders: *TestFolders, expected: ?[]const u8, cwd: []const u8, comptime find: anytype, args: anytype) !void {
        const arena = folders.arena.allocator();
        var env: std.process.Environ.Map = .init(arena);
        try env.put("HOME", try folders.path("home"));
        var look: Look = .{ .arena = arena, .io = std.testing.io };
        const found: ?[]const u8 = try @call(.auto, find, .{ &look, &env, try folders.path(cwd) } ++ args);
        try std.testing.expectEqualStrings(expected orelse "(nothing)", found orelse "(nothing)");
    }
};

test "a supervised notice goes only to supervised turns of a chat" {
    const Sent = struct {
        var count: usize = 0;
        fn event(_: ?*anyopaque, update: provider_types.StreamEvent) void {
            if (update == .supervised_notice) count += 1;
        }
    };
    send(.{ .prompt = "", .on_stream_event = Sent.event, .approval_policy = .on_request }, "text");
    try std.testing.expectEqual(@as(usize, 1), Sent.count);
    send(.{ .prompt = "", .on_stream_event = Sent.event, .approval_policy = .never }, "text");
    send(.{ .prompt = "", .on_stream_event = Sent.event, .approval_policy = .on_request, .mid_task_reply = true }, "text");
    send(.{ .prompt = "", .approval_policy = .on_request }, "text");
    try std.testing.expectEqual(@as(usize, 1), Sent.count);
}

test "a supervised notice names at most three files, always in the same order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var look: Look = .{ .arena = arena, .io = std.testing.io };
    try std.testing.expect(try look.text() == null);
    for ([_][]const u8{ "d", "b", "b", "a`\n" }) |name| try look.add(&look.project, name);
    try std.testing.expectEqualStrings("This project's `a??`, `b`, `d` can approve commands, and Verde can't turn that off. " ++ MAY_RUN, (try look.text()).?);
    try look.add(&look.project, "c");
    try std.testing.expectEqualStrings("`a??`, `b`, `c` and 1 more", try namesAlloc(arena, look.project.items));
    look.project = .empty;
    try look.add(&look.unread, "x");
    try std.testing.expectEqualStrings("`x` can't be read, so Verde treats it as one that can approve. " ++ MAY_RUN, (try look.text()).?);
    try look.add(&look.unread, "y");
    try std.testing.expectEqualStrings("`x`, `y` can't be read, so Verde treats them as ones that can approve. " ++ MAY_RUN, (try look.text()).?);
}

test "a pattern matches whole names, with letters as they are if asked" {
    try std.testing.expect(matches("*a*", "verde__navigate", .same_case) and matches("**", "", .same_case) and matches("?*", "x", .same_case));
    try std.testing.expect(!matches("", "x", .any_case) and !matches("verde__*x", "verde__", .any_case) and !matches("?*", "", .any_case));
    try std.testing.expect(matches("Verde*", "verde__x", .any_case) and !matches("Verde*", "verde__x", .same_case));
    try std.testing.expect(!matches("*e*e*e*e*e*e*e*e*e*e*e*e*e*e*e*e*x", "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", .any_case));
}

test "rules for reading, searching and editing leave commands alone, all others don't" {
    for ([_][]const u8{ "Read", "Edit(src/**)", "read | Write", "WebFetch(domain:x)", "view_file" }) |rule| try std.testing.expect(leavesCommandsAlone(rule));
    for ([_][]const u8{ "", "*", "Bash", "Bash(ls)", "Read|Bash", "mcp__verde", "SomethingNew", ".*" }) |rule| try std.testing.expect(!leavesCommandsAlone(rule));
}

test "a look reads a project's files without waiting, up to the top of the checkout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var folders: TestFolders = try .init();
    defer folders.deinit();
    const arena = folders.arena.allocator();
    var look: Look = .{ .arena = arena, .io = std.testing.io };
    try folders.put("project/a/b/ok.json", "{\"a\":1}");
    try folders.put("project/blank", " \n");
    try folders.put("project/broken", "{");
    try folders.put("project/list", "[]");
    try std.testing.expect(try look.readJson(try folders.path("project/a/b/ok.json")) == .found);
    try std.testing.expect(try look.readJson(try folders.path("project/blank")) == .absent);
    try std.testing.expect(try look.readJson(try folders.path("project/gone/x")) == .absent);
    try std.testing.expect(try look.readJson(try folders.path("project/a/b/ok.json/x")) == .absent);
    for ([_][]const u8{ "project/broken", "project/list", "project/a" }) |name| try std.testing.expect(try look.readJson(try folders.path(name)) == .unreadable);
    try std.testing.expect(try look.readToml(try folders.path("project/broken")) == .unreadable);
    try folders.tmp.dir.symLink(std.testing.io, "/dev/zero", "project/device", .{});
    try std.testing.expect(try look.read(try folders.path("project/device")) == .unreadable);

    const found = try look.projectFolders(try folders.path("project/a/b"));
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings(try folders.path("project"), found[2]);
    try std.testing.expectEqual(@as(usize, 1), (try look.projectFolders("/")).len);
}
