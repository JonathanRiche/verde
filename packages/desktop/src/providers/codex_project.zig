//! A project can bring Codex settings of its own in `.codex` folders. In a
//! supervised chat only the person decides, so Verde has Codex leave them out
//! there, for that chat alone, and says so. The person's own Codex files are
//! never changed. Chats with full access use Codex as it is.
//!
//! Codex decides that when it loads a chat and keeps to it. So Verde notes how
//! each chat was loaded, whoever had it loaded, and `decide` goes by that.

const std = @import("std");
const process_env = @import("../platform/env.zig");

/// What counts in a `.codex` folder: it can approve or start something.
const FILES = [_][]const u8{ "config.toml", "hooks.json", "rules", "agents" };

/// The first 0.x version that can leave everything out (0.122 and 0.123 weren't
/// tried).
pub const LEAVES_ALL_OUT = 124;

/// The first 0.x version that says what still runs for a chat.
pub const SAYS_WHAT_RUNS = 140;

/// What a chat's folder brings along. Everything is in `arena`.
pub const Settings = struct {
    arena: std.heap.ArenaAllocator,
    /// As the chat names them: `.codex/config.toml`.
    names: []const []const u8,
    /// The chat's folder and all above it, also without links. Codex takes the
    /// folder that is named most closely, so all of them are.
    folders: []const []const u8,
    /// Whether the project has instruction files Codex would load.
    instructions: bool,
    /// Whether a `.codex` folder has no `config.toml`. Only Codex from
    /// `LEAVES_ALL_OUT` on can leave the rest of such a folder out.
    without_config: bool,

    pub fn deinit(self: *Settings) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Whether leaving these out covers a chat Codex loaded in `folder`.
    pub fn covers(self: *const Settings, folder: []const u8) bool {
        for (self.folders) |known| if (std.mem.eql(u8, known, folder)) return true;
        return false;
    }

    /// Whether Codex named none of the project's instruction files among
    /// those it loaded for the chat. Older versions say nothing and load them.
    fn lacksInstructions(self: *const Settings, loaded: std.json.Value) bool {
        if (!self.instructions or loaded != .object) return false;
        const sources = loaded.object.get("instructionSources") orelse return false;
        if (sources != .array) return false;
        for (sources.array.items) |source| {
            if (source != .string) return false;
            const folder = std.fs.path.dirname(source.string) orelse continue;
            for (self.folders) |known| if (std.mem.eql(u8, known, folder)) return false;
        }
        return true;
    }

    /// The line for the chat. `loaded` is what Codex answered.
    pub fn lineAlloc(self: *const Settings, allocator: std.mem.Allocator, loaded: std.json.Value) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.writeAll("This project has its own Codex settings (");
        for (self.names, 0..) |name, index| try out.writer.print("{s}`{s}`", .{ if (index > 0) ", " else "", name });
        try out.writer.writeAll("). They could approve commands or start programs without asking you, so Verde leaves them out of supervised chats.");
        if (self.lacksInstructions(loaded)) try out.writer.writeAll(" The project's `AGENTS.md` isn't loaded here either.");
        return out.toOwnedSlice();
    }
};

/// Null when the project has none. What can't be read counts as there.
pub fn lookAlloc(allocator: std.mem.Allocator, cwd: []const u8) !?Settings {
    const own = try ownFolderAlloc(allocator);
    defer if (own) |path| allocator.free(path);
    return lookBesideAlloc(allocator, cwd, own);
}

fn lookBesideAlloc(allocator: std.mem.Allocator, cwd: []const u8, own: ?[]const u8) !?Settings {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var names: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    const real_cwd = std.Io.Dir.cwd().realPathFileAlloc(io, cwd, arena) catch cwd;
    for ([_][]const u8{ cwd, real_cwd }) |start| {
        var next: ?[]const u8 = std.mem.trimEnd(u8, start, "/");
        while (next) |folder| : (next = std.fs.path.dirname(folder)) {
            const path = if (folder.len == 0) "/" else folder;
            for (folders.items) |known| {
                if (std.mem.eql(u8, known, path)) break;
            } else try folders.append(arena, try arena.dupe(u8, path));
        }
    }
    var without_config = false;
    folders: for (folders.items) |folder| {
        var has_config = false;
        const dot_codex = try std.fs.path.join(arena, &.{ folder, ".codex" });
        if (own) |path| {
            if (std.mem.eql(u8, std.Io.Dir.cwd().realPathFileAlloc(io, dot_codex, arena) catch dot_codex, path)) continue;
        }
        for (FILES) |file| {
            const found = std.Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ dot_codex, file }), .{});
            const name = if (found) |_| try arena.print(".codex/{s}", .{file}) else |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => ".codex",
            };
            for (names.items) |known| {
                if (std.mem.eql(u8, known, name)) break;
            } else try names.append(arena, name);
            if (found) |_| {} else |_| continue :folders;
            if (std.mem.eql(u8, file, "config.toml")) has_config = true;
            if (!has_config) without_config = true;
        }
    }
    if (names.items.len == 0) {
        arena_state.deinit();
        return null;
    }
    const instructions = try hasInstructions(io, arena, real_cwd);
    return .{ .arena = arena_state, .names = names.items, .folders = folders.items, .instructions = instructions, .without_config = without_config };
}

/// Codex takes instruction files from the project's root down to the chat's
/// folder, and without a root only from that folder.
fn hasInstructions(io: std.Io, arena: std.mem.Allocator, cwd: []const u8) !bool {
    var here: ?bool = null;
    var found = false;
    var next: ?[]const u8 = cwd;
    while (next) |folder| : (next = std.fs.path.dirname(folder)) {
        found = found or try exists(io, arena, folder, "AGENTS.md") or try exists(io, arena, folder, "AGENTS.override.md");
        if (try exists(io, arena, folder, ".git")) return found;
        if (here == null) here = found;
    }
    return here orelse false;
}

fn exists(io: std.Io, arena: std.mem.Allocator, folder: []const u8, name: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ folder, name }), .{}) catch return false;
    return true;
}

/// The person's own Codex folder, which isn't a project's wherever it is.
fn ownFolderAlloc(allocator: std.mem.Allocator) !?[]u8 {
    var env = try process_env.buildAugmentedEnvMap(allocator);
    defer env.deinit();
    const path = if (env.get("CODEX_HOME")) |home|
        try allocator.dupe(u8, home)
    else
        try std.fs.path.join(allocator, &.{ env.get("HOME") orelse env.get("USERPROFILE") orelse return null, ".codex" });
    errdefer allocator.free(path);
    var threaded = std.Io.Threaded.init_single_threaded;
    const real = std.Io.Dir.cwd().realPathFileAlloc(threaded.io(), path, allocator) catch return path;
    defer allocator.free(real);
    const copy = try allocator.dupe(u8, real);
    allocator.free(path);
    return copy;
}

/// How Codex loaded a chat, as noted at that moment.
pub const Loaded = enum {
    /// Verde can't tell, or didn't load the chat itself: Codex loads
    /// sub-agents, and its answer to a new chat can get lost.
    unknown,
    /// With the settings of its project.
    with,
    /// The project had none.
    without,
    left_out,

    /// Whether no project's settings count in the chat.
    pub fn clean(self: Loaded) bool {
        return self == .without or self == .left_out;
    }
};

/// Who wants to use a chat. A command such as /goal is `full` only if its chat is
/// known to have full access.
pub const Access = enum { full, supervised, command };

/// What Codex says still runs for a chat.
pub const Runs = enum { nothing, something, no_answer, cannot_say };

pub const Act = enum {
    /// Go on with the chat as Codex has it.
    as_loaded,
    /// Load it, leaving out what a supervised chat must not have.
    load,
    load_anew,
    /// `decide` needs to know what runs.
    ask_what_runs,
};

/// What the chat is told: `codex_reviewer.refusalText`.
const Refusal = error{ CodexProjectUnanswered, CodexProjectBusy, CodexProjectStays, CodexProjectUnknown };

/// The one place that decides what becomes of a chat before it is used.
///
/// `loaded` is whether Codex says that it has the chat loaded, null without a
/// clear answer; `how` is the note about it. `brings` is whether the folder it
/// is used in has settings now: they count when Codex loads the chat there. In
/// a loaded chat they don't, wherever it goes. `temp_fits` is whether the chat's
/// commands have the temp folder they should have (`chat_temp`): that is worth
/// loading an idle chat anew, but never a refusal.
pub fn decide(access: Access, loaded: ?bool, how: Loaded, brings: bool, temp_fits: bool, runs: ?Runs) Refusal!Act {
    if (loaded == false) return .load;
    const fits = switch (access) {
        .full => how != .left_out,
        .supervised => how.clean(),
        // It doesn't load a chat anew.
        .command => true,
    };
    // Codex may have the chat, or load it now.
    if (loaded == null) return if (access == .full or (fits and !brings)) .as_loaded else error.CodexProjectUnanswered;
    if (fits and (temp_fits or access == .command)) return .as_loaded;
    const what = runs orelse return .ask_what_runs;
    if (what == .nothing) return .load_anew;
    if (access == .full or fits) return .as_loaded;
    if (what == .no_answer) return error.CodexProjectUnanswered;
    if (how != .with) return error.CodexProjectUnknown;
    return if (what == .something) error.CodexProjectBusy else error.CodexProjectStays;
}

/// What the settings a chat was loaded with say.
pub const Limits = struct {
    /// Its commands have a temp folder of their own (`chat_temp`).
    temp: bool = false,
    /// They are a supervised chat's.
    supervised: bool = false,
};

const Note = struct {
    how: Loaded,
    /// Where Codex loaded the chat, and where it was used last.
    loaded_in: []const u8,
    used_in: []const u8,
    limits: Limits = .{},

    fn free(self: Note) void {
        for ([_][]const u8{ self.loaded_in, self.used_in }) |folder| gpa.free(folder);
    }
};

const gpa = std.heap.page_allocator;
var mutex: @import("../platform/fair_mutex.zig").Mutex = .{};
/// The app-server all of this is about.
var known_server: u64 = 0;
var supervises = false;
var notes: std.StringHashMapUnmanaged(Note) = .empty;

/// False for an app-server that was replaced since.
fn switchTo(server: u64) bool {
    if (server < known_server) return false;
    if (known_server != server) forgetAll(server);
    return true;
}

pub fn forgetAll(server: u64) void {
    var entries = notes.iterator();
    while (entries.next()) |entry| {
        entry.value_ptr.free();
        gpa.free(entry.key_ptr.*);
    }
    notes.clearRetainingCapacity();
    known_server = server;
    supervises = false;
}

pub fn howLoaded(server: u64, thread_id: []const u8) Loaded {
    mutex.lock();
    defer mutex.unlock();
    if (!switchTo(server)) return .unknown;
    return if (notes.get(thread_id)) |known| known.how else .unknown;
}

/// Whether the chat was used in `folder` last.
pub fn usedIn(server: u64, thread_id: []const u8, folder: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    if (!switchTo(server)) return false;
    return if (notes.get(thread_id)) |known| std.mem.eql(u8, known.used_in, folder) else false;
}

/// Notes that Codex loaded a chat in `folder`.
pub fn note(server: u64, thread_id: []const u8, how: Loaded, folder: []const u8) !void {
    mutex.lock();
    defer mutex.unlock();
    if (switchTo(server)) try put(thread_id, how, folder, folder);
}

/// The one place that writes a note. If it can't, nothing may be sent.
fn put(thread_id: []const u8, how: Loaded, loaded_in: []const u8, used_in: []const u8) !void {
    errdefer if (notes.getPtr(thread_id)) |known| {
        known.how = .unknown;
    };
    const first = try gpa.dupe(u8, loaded_in);
    errdefer gpa.free(first);
    const second = try gpa.dupe(u8, used_in);
    errdefer gpa.free(second);
    const known = notes.getPtr(thread_id) orelse {
        const name = try gpa.dupe(u8, thread_id);
        errdefer gpa.free(name);
        return notes.put(gpa, name, .{ .how = how, .loaded_in = first, .used_in = second });
    };
    known.free();
    known.* = .{ .how = how, .loaded_in = first, .used_in = second, .limits = known.limits };
}

pub fn limits(server: u64, thread_id: []const u8) Limits {
    mutex.lock();
    defer mutex.unlock();
    if (!switchTo(server)) return .{};
    return if (notes.get(thread_id)) |known| known.limits else .{};
}

/// To be called after `note`.
pub fn noteLimits(server: u64, thread_id: []const u8, now: Limits) void {
    mutex.lock();
    defer mutex.unlock();
    if (switchTo(server)) if (notes.getPtr(thread_id)) |known| {
        known.limits = now;
    };
}

/// To be called before a request that may load a chat in `folder`, `how` it
/// then would. Notes the worse of what may be true from now on, as Codex's
/// answer may never arrive. Returns what was noted before.
pub fn expect(server: u64, thread_id: []const u8, loaded: ?bool, how: Loaded, folder: []const u8) !Loaded {
    mutex.lock();
    defer mutex.unlock();
    if (!switchTo(server)) return .unknown;
    const known = notes.get(thread_id) orelse {
        try put(thread_id, if (loaded == false) how else .unknown, folder, folder);
        return .unknown;
    };
    const before = known.how;
    try put(thread_id, if (loaded == false or (before.clean() and !how.clean())) how else before, if (loaded == false) folder else known.loaded_in, folder);
    return before;
}

/// Codex still had the chat, so what was noted before holds.
pub fn kept(server: u64, thread_id: []const u8, how: Loaded) void {
    mutex.lock();
    defer mutex.unlock();
    if (switchTo(server)) if (notes.getPtr(thread_id)) |known| {
        known.how = how;
    };
}

/// To be called before `howLoaded` for a supervised chat, and before one is
/// loaded.
pub fn supervise(server: u64) void {
    mutex.lock();
    defer mutex.unlock();
    if (switchTo(server)) supervises = true;
}

/// `config/mcpServer/reload` gives every loaded chat the settings on disk, a
/// project's too, even while a turn runs. So it ends with the first supervised
/// chat of an app-server: from then on a chat that is already open notices
/// changed MCP servers when Codex loads it anew. If this says yes,
/// `reloaded` must follow; no supervised chat is loaded in between.
pub fn mayReload(server: u64) bool {
    mutex.lock();
    if (!switchTo(server) or !supervises) return true;
    mutex.unlock();
    return false;
}

/// A project may have got settings since its chats were loaded.
pub fn reloaded() void {
    defer mutex.unlock();
    var known = notes.valueIterator();
    while (known.next()) |chat| if (chat.how == .without) {
        for ([_][]const u8{ chat.loaded_in, chat.used_in }) |folder| {
            var found = lookAlloc(gpa, folder) catch {
                chat.how = .unknown;
                continue;
            } orelse continue;
            found.deinit();
            chat.how = .with;
        }
    };
}

/// A folder for a test that is below nobody's home, whose `.codex` would count
/// as a parent folder's. Not for Windows.
pub const TestFolder = struct {
    dir: std.Io.Dir,
    path: [:0]const u8,

    pub fn init(allocator: std.mem.Allocator) !TestFolder {
        const io = std.testing.io;
        var random: [8]u8 = undefined;
        io.random(&random);
        const path = try allocator.print("/tmp/verde-codex-project-{x}", .{&random});
        defer allocator.free(path);
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
        errdefer dir.close(io);
        return .{ .dir = dir, .path = try dir.realPathFileAlloc(io, ".", allocator) };
    }

    pub fn deinit(self: *TestFolder, allocator: std.mem.Allocator) void {
        self.dir.close(std.testing.io);
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.path) catch {};
        allocator.free(self.path);
    }
};

test "a project's Codex settings are found from the chat's folder up, also through links" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try TestFolder.init(allocator);
    defer tmp.deinit(allocator);
    const root = tmp.path;
    const Case = struct { cwd: []const u8, names: []const []const u8 };
    for ([_][]const u8{ "none/.codex/skills", "file/sub", "file/.codex", "rules/.codex/rules", "elsewhere/rules", "linked", "home/.codex", "home/app", "file/.git" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "file/.codex/config.toml", "file/.codex/hooks.json", "home/.codex/config.toml", "file/AGENTS.md", "AGENTS.md" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    try tmp.dir.symLink(io, "../elsewhere", "linked/.codex", .{});
    try tmp.dir.symLink(io, "file/sub", "through", .{});
    // One that leads nowhere can't be read either.
    try tmp.dir.symLink(io, "loop", "loop", .{});
    const own = try std.fs.path.join(allocator, &.{ root, "home/.codex" });
    defer allocator.free(own);
    for ([_]Case{
        .{ .cwd = "none", .names = &.{} },
        .{ .cwd = "file", .names = &.{ ".codex/config.toml", ".codex/hooks.json" } },
        .{ .cwd = "file/sub", .names = &.{ ".codex/config.toml", ".codex/hooks.json" } },
        .{ .cwd = "through", .names = &.{ ".codex/config.toml", ".codex/hooks.json" } },
        .{ .cwd = "rules", .names = &.{".codex/rules"} },
        .{ .cwd = "linked", .names = &.{".codex/rules"} },
        .{ .cwd = "loop", .names = &.{".codex"} },
        // The person's own folder is not the project's.
        .{ .cwd = "home/app", .names = &.{} },
    }) |case| {
        const cwd = try std.fs.path.join(allocator, &.{ root, case.cwd });
        defer allocator.free(cwd);
        var found = try lookBesideAlloc(allocator, cwd, own) orelse {
            try std.testing.expectEqual(@as(usize, 0), case.names.len);
            continue;
        };
        defer found.deinit();
        try std.testing.expectEqual(case.names.len, found.names.len);
        for (case.names, found.names) |name, other| try std.testing.expectEqualStrings(name, other);
        try std.testing.expectEqualStrings(cwd, found.folders[0]);
        // Without a root above it, only the chat's own folder counts.
        const in_file = std.mem.startsWith(u8, case.cwd, "file") or std.mem.eql(u8, case.cwd, "through");
        if (in_file) try std.testing.expect(found.instructions);
        const only_rules = std.mem.eql(u8, case.cwd, "rules") or std.mem.eql(u8, case.cwd, "linked");
        try std.testing.expectEqual(only_rules, found.without_config);
        var links: usize = 0;
        for (found.folders) |folder| if (std.mem.endsWith(u8, folder, "/file")) {
            links += 1;
        };
        if (std.mem.eql(u8, case.cwd, "through")) try std.testing.expectEqual(@as(usize, 1), links);
    }
}

test "the line says what is left out, and when Codex loads no instructions either" {
    const allocator = std.testing.allocator;
    const settings: Settings = .{ .arena = undefined, .names = &.{ ".codex/config.toml", ".codex/rules" }, .folders = &.{ "/repo", "/" }, .instructions = true, .without_config = false };
    const LINE = "This project has its own Codex settings (`.codex/config.toml`, `.codex/rules`). They could approve commands or start programs without asking you, so Verde leaves them out of supervised chats.";
    for ([_][2][]const u8{
        .{ "{}", LINE },
        .{ "{\"instructionSources\":[\"/home/x/.codex/AGENTS.md\",\"/repo/AGENTS.md\"]}", LINE },
        .{ "{\"instructionSources\":[\"/home/x/.codex/AGENTS.md\"]}", LINE ++ " The project's `AGENTS.md` isn't loaded here either." },
        .{ "{\"instructionSources\":[]}", LINE ++ " The project's `AGENTS.md` isn't loaded here either." },
    }) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, case[0], .{});
        defer parsed.deinit();
        const line = try settings.lineAlloc(allocator, parsed.value);
        defer allocator.free(line);
        try std.testing.expectEqualStrings(case[1], line);
        var bare = settings;
        bare.instructions = false;
        const without = try bare.lineAlloc(allocator, parsed.value);
        defer allocator.free(without);
        try std.testing.expectEqualStrings(LINE, without);
    }
}

test "how a chat was loaded is only known for the app-server that loaded it" {
    forgetAll(0);
    defer forgetAll(0);
    const FOLDER = "/verde-no-such-folder";
    try note(71, "a", .left_out, FOLDER);
    try note(71, "b", .without, FOLDER);
    try std.testing.expectEqual(Loaded.left_out, howLoaded(71, "a"));
    try note(71, "a", .with, FOLDER);
    try std.testing.expectEqual(Loaded.with, howLoaded(71, "a"));
    try std.testing.expect(mayReload(71));
    reloaded();
    try std.testing.expectEqual(Loaded.without, howLoaded(71, "b"));
    supervise(71);
    try std.testing.expect(!mayReload(71));
    try std.testing.expectEqual(Loaded.unknown, howLoaded(72, "b"));
    try std.testing.expect(mayReload(72));
    reloaded();
    // A turn that still belongs to the one before changes nothing.
    try note(72, "b", .without, FOLDER);
    supervise(71);
    try note(71, "b", .with, FOLDER);
    try std.testing.expectEqual(Loaded.unknown, howLoaded(71, "b"));
    try std.testing.expectEqual(Loaded.without, howLoaded(72, "b"));
}

test "a chat Codex didn't answer about counts as the worse of what may be true" {
    const A = "/verde-no-such-folder";
    for ([_]struct { ?Loaded, ?bool, Loaded, Loaded }{
        // Noted before, whether it is loaded, what the request would do.
        .{ null, false, .without, .without },
        .{ .with, false, .left_out, .left_out },
        .{ .left_out, false, .with, .with },
        .{ null, true, .without, .unknown },
        .{ null, null, .without, .unknown },
        .{ .without, true, .without, .without },
        .{ .left_out, null, .without, .left_out },
        .{ .without, true, .with, .with },
        .{ .with, true, .left_out, .with },
        .{ .with, null, .without, .with },
    }) |case| {
        forgetAll(0);
        defer forgetAll(0);
        if (case[0]) |how| try note(73, "a", how, A);
        try std.testing.expectEqual(case[0] orelse .unknown, try expect(73, "a", case[1], case[2], A));
        try std.testing.expectEqual(case[3], howLoaded(73, "a"));
        kept(73, "a", .left_out);
        try std.testing.expectEqual(Loaded.left_out, howLoaded(73, "a"));
    }
}

test "what becomes of a chat before it is used, by all that Verde knows" {
    const RUNS = [_]Runs{ .nothing, .something, .no_answer, .cannot_say };
    const Row = struct {
        access: Access,
        loaded: ?bool,
        how: []const Loaded,
        /// Null: whatever the folder has.
        brings: ?bool = null,
        /// For each of `RUNS`. One: nothing of that is asked.
        acts: []const Refusal!Act,
    };
    const ALL: []const Loaded = &.{ .unknown, .with, .without, .left_out };
    const CLEAN: []const Loaded = &.{ .without, .left_out };
    // Also a chat that was loaded in another folder than it is used in now.
    const rows = [_]Row{
        // Not loaded: Codex loads it as it is asked to.
        .{ .access = .supervised, .loaded = false, .how = ALL, .acts = &.{.load} },
        .{ .access = .full, .loaded = false, .how = ALL, .acts = &.{.load} },
        .{ .access = .command, .loaded = false, .how = ALL, .acts = &.{.load} },
        // A supervised message goes out only to a chat without any settings.
        .{ .access = .supervised, .loaded = true, .how = CLEAN, .acts = &.{.as_loaded} },
        .{ .access = .supervised, .loaded = true, .how = &.{.with}, .acts = &.{ .load_anew, error.CodexProjectBusy, error.CodexProjectUnanswered, error.CodexProjectStays } },
        .{ .access = .supervised, .loaded = true, .how = &.{.unknown}, .acts = &.{ .load_anew, error.CodexProjectUnknown, error.CodexProjectUnanswered, error.CodexProjectUnknown } },
        .{ .access = .supervised, .loaded = null, .how = CLEAN, .brings = false, .acts = &.{.as_loaded} },
        .{ .access = .supervised, .loaded = null, .how = CLEAN, .brings = true, .acts = &.{error.CodexProjectUnanswered} },
        .{ .access = .supervised, .loaded = null, .how = &.{ .unknown, .with }, .acts = &.{error.CodexProjectUnanswered} },
        // Full access is never refused, and gets the settings back.
        .{ .access = .full, .loaded = true, .how = &.{ .unknown, .with, .without }, .acts = &.{.as_loaded} },
        .{ .access = .full, .loaded = true, .how = &.{.left_out}, .acts = &.{ .load_anew, .as_loaded, .as_loaded, .as_loaded } },
        .{ .access = .full, .loaded = null, .how = ALL, .acts = &.{.as_loaded} },
        // A command doesn't load a chat anew.
        .{ .access = .command, .loaded = true, .how = ALL, .acts = &.{.as_loaded} },
        .{ .access = .command, .loaded = null, .how = ALL, .brings = false, .acts = &.{.as_loaded} },
        .{ .access = .command, .loaded = null, .how = ALL, .brings = true, .acts = &.{error.CodexProjectUnanswered} },
    };
    var seen: usize = 0;
    for (rows) |row| for (row.how) |how| for ([_]bool{ false, true }) |brings| {
        if (row.brings) |only| if (only != brings) continue;
        seen += 1;
        errdefer std.debug.print("{s} {?} {s} {}\n", .{ @tagName(row.access), row.loaded, @tagName(how), brings });
        try std.testing.expectEqual(if (row.acts.len == 1) row.acts[0] else @as(Refusal!Act, .ask_what_runs), decide(row.access, row.loaded, how, brings, true, null));
        for (RUNS, 0..) |runs, index| try std.testing.expectEqual(row.acts[if (row.acts.len == 1) 0 else index], decide(row.access, row.loaded, how, brings, true, runs));
    };
    // Every combination, once.
    try std.testing.expectEqual(@as(usize, 3 * 3 * 4 * 2), seen);

    // Without the temp folder it should have, only an idle chat that would go
    // on as it is loaded is loaded anew instead.
    for (std.enums.values(Access)) |access| for ([_]?bool{ false, true, null }) |loaded| for (ALL) |how| for ([_]bool{ false, true }) |brings| for (RUNS) |runs| {
        const fitting = decide(access, loaded, how, brings, true, runs);
        const goes_on = if (fitting) |act| act == .as_loaded else |_| false;
        const anew = goes_on and loaded == true and access != .command and runs == .nothing;
        try std.testing.expectEqual(if (anew) @as(Refusal!Act, .load_anew) else fitting, decide(access, loaded, how, brings, false, runs));
    };
}
