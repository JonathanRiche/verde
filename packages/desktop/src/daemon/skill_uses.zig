//! Skills a tool call opened (`chat.skill_uses.v1`): folds a call's streamed
//! events, asks the shared detector (skill_use.zig), checks what it found
//! against this host's files, and serves `chat.skill.read`.
//!
//! Recorded uses live in a side table created at store open (no schema version
//! bump), keyed by `(message_id, idx)` and purged with their thread. A client
//! names a recorded use, never a path. One companion's private skill is never
//! served to another companion's chat or to an ordinary chat: ownership is
//! worked out from both the path as given and the file it leads to, when the
//! use is recorded and again on every read.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const skill_use = @import("verde_remote").skill_use;
const companion_skills = @import("companion_skills.zig");

const store_protocol = headless.store;
const FILE_NAME = skill_use.FILE_NAME;
const COMPANIONS_DIR = "companions";

pub const METHOD_READ = "chat.skill.read";
pub const Use = store_protocol.MessageSkillUse;
pub const MAX_FILE_BYTES = companion_skills.MAX_FILE_BYTES;

pub const OPEN_COMPANION = "companion";
pub const OPEN_FILE = "file";
pub const OPEN_NONE = "none";

/// Folder entries looked at for one wildcard.
const MAX_GLOB_ENTRIES: usize = 4096;

/// Whose chat a use belongs to.
pub const Viewer = struct {
    pref_path: []const u8,
    /// Companion that talks through the chat, "" for an ordinary chat.
    companion_id: []const u8 = "",
};

/// A use checked against the host's files.
pub const Opened = struct {
    use: Use,
    /// The file the path leads to, "" when there is none. Never sent.
    real_path: []const u8,
};

/// A use a running turn already showed; strings owned by the turn.
pub const Recorded = struct {
    call_id: []const u8,
    opened: Opened,
};

// ---- events ----------------------------------------------------------------------

/// First bytes of every `tool_call` payload of one call (`call_id` is written
/// first). Null for a call without an id: its events cannot be told apart.
pub fn callPrefixAlloc(allocator: std.mem.Allocator, call_id: []const u8) !?[]const u8 {
    if (call_id.len == 0) return null;
    const encoded = try std.json.Stringify.valueAlloc(allocator, call_id, .{});
    defer allocator.free(encoded);
    return try std.fmt.allocPrint(allocator, "{{\"call_id\":{s}", .{encoded});
}

/// Cheap test on the raw payloads; false for nearly every call.
pub fn mayOpenSkill(payloads: []const []const u8) bool {
    for (payloads) |payload| if (skill_use.mayMatch(rawTitle(payload), &.{payload})) return true;
    return false;
}

/// The title as encoded in a payload, which is enough to compare tool names.
fn rawTitle(payload: []const u8) []const u8 {
    const key = "\"title\":\"";
    const start = (std.mem.indexOf(u8, payload, key) orelse return "") + key.len;
    const end = std.mem.indexOfScalarPos(u8, payload, start, '"') orelse return "";
    return payload[start..end];
}

/// One call from its payloads, oldest first.
pub fn fold(arena: std.mem.Allocator, payloads: []const []const u8) !skill_use.Call {
    var call: skill_use.Call = .{};
    for (payloads) |payload| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (value != .object) continue;
        call.merge(.{
            .kind = text(value, "kind"),
            .status = text(value, "status"),
            .title = text(value, "title") orelse "",
            .input = text(value, "input"),
            .output = text(value, "output"),
            .error_text = text(value, "error_text"),
            .locations = text(value, "locations"),
        });
    }
    return call;
}

fn text(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = value.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

/// `payload` (a JSON object with at least one field) with `skill_uses` added.
pub fn withUsesAlloc(allocator: std.mem.Allocator, payload: []const u8, uses: []const Use) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(allocator, uses, .{});
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "{s},\"skill_uses\":{s}}}", .{ payload[0 .. payload.len - 1], encoded });
}

/// True when the turn already showed this skill.
pub fn isRepeat(recorded: []const Recorded, item: Opened) bool {
    for (recorded) |earlier| if (sameSkill(earlier.opened, item)) return true;
    return false;
}

fn sameSkill(a: Opened, b: Opened) bool {
    if (a.real_path.len > 0 and b.real_path.len > 0) return std.mem.eql(u8, a.real_path, b.real_path);
    return std.mem.eql(u8, a.use.name, b.use.name);
}

pub fn recordedDupe(allocator: std.mem.Allocator, call_id: []const u8, item: Opened) !Recorded {
    const owned_call = try allocator.dupe(u8, call_id);
    errdefer allocator.free(owned_call);
    const real_path = try allocator.dupe(u8, item.real_path);
    errdefer allocator.free(real_path);
    return .{ .call_id = owned_call, .opened = .{ .use = try dupeUse(allocator, item.use), .real_path = real_path } };
}

pub fn freeRecorded(allocator: std.mem.Allocator, item: Recorded) void {
    allocator.free(item.call_id);
    allocator.free(item.opened.real_path);
    freeUse(allocator, item.opened.use);
}

// ---- files -----------------------------------------------------------------------

/// Checks detected uses against the host. A read of a file that is not there
/// is dropped; a skill call keeps its name without a path. One name is listed
/// once per call, because `chat.skill.read` addresses a use by call and name.
pub fn resolve(io: std.Io, arena: std.mem.Allocator, viewer: Viewer, found: []const skill_use.Use) ![]const Opened {
    const roots = try Roots.init(io, arena, viewer.pref_path);
    var out: std.ArrayList(Opened) = .empty;
    for (found) |item| {
        const opened = (try resolveOne(io, arena, viewer, roots, item)) orelse continue;
        for (out.items) |earlier| {
            if (sameSkill(earlier, opened) or std.mem.eql(u8, earlier.use.name, opened.use.name)) break;
        } else try out.append(arena, opened);
    }
    return out.items;
}

fn resolveOne(io: std.Io, arena: std.mem.Allocator, viewer: Viewer, roots: Roots, item: skill_use.Use) !?Opened {
    const path = if (item.glob) (try expandOnly(io, arena, item.path)) orelse return null else item.path;
    if (try realFile(io, arena, path)) |real| {
        const access = try classify(io, arena, viewer, roots, path, real);
        return .{
            .use = .{
                .name = if (item.glob) folderName(path) else item.name,
                .path = path,
                .companion_id = access.companion_id,
                .open = access.open,
            },
            .real_path = real,
        };
    }
    if (item.source == .read) return null;
    return .{ .use = .{ .name = item.name }, .real_path = "" };
}

/// The regular file `path` leads to, or null.
fn realFile(io: std.Io, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) return null;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn folderName(path: []const u8) []const u8 {
    return std.fs.path.basename(std.fs.path.dirname(path) orelse "");
}

/// The companions folder as configured and with symlinks resolved.
const Roots = struct {
    lexical: []const u8,
    real: []const u8,

    fn init(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8) !Roots {
        const lexical = try std.fs.path.join(arena, &.{ pref_path, COMPANIONS_DIR });
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, lexical, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => lexical,
        };
        return .{ .lexical = lexical, .real = real };
    }

    /// Companion whose folder holds `path`, else null.
    fn owner(self: Roots, path: []const u8) ?[]const u8 {
        return ownerUnder(self.lexical, path) orelse ownerUnder(self.real, path);
    }

    fn ownerUnder(root: []const u8, path: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, root)) return null;
        const rest = path[root.len..];
        if (rest.len < 2 or !std.fs.path.isSep(rest[0])) return null;
        const end = std.mem.findAnyPos(u8, rest, 1, std.fs.path.sep_str ++ "/") orelse return null;
        return rest[1..end];
    }
};

const Access = struct { companion_id: []const u8, open: []const u8 };

fn classify(io: std.Io, arena: std.mem.Allocator, viewer: Viewer, roots: Roots, path: []const u8, real: []const u8) !Access {
    var owned = false;
    for ([_][]const u8{ real, path }) |candidate| {
        const id = roots.owner(candidate) orelse continue;
        if (!std.mem.eql(u8, id, viewer.companion_id)) return .{ .companion_id = id, .open = OPEN_NONE };
        owned = true;
    }
    if (!std.mem.eql(u8, std.fs.path.basename(real), FILE_NAME)) return .{ .companion_id = if (owned) viewer.companion_id else "", .open = OPEN_NONE };
    if (!owned) return .{ .companion_id = "", .open = OPEN_FILE };
    return .{
        .companion_id = viewer.companion_id,
        .open = if (try listedInTab(io, arena, viewer, roots, real)) OPEN_COMPANION else OPEN_FILE,
    };
}

/// True when the companion's Skills tab shows exactly this file.
fn listedInTab(io: std.Io, arena: std.mem.Allocator, viewer: Viewer, roots: Roots, real: []const u8) !bool {
    const content = companion_skills.read(io, arena, viewer.pref_path, viewer.companion_id, folderName(real)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Listed too: the tab shows what is wrong with it.
        error.SkillTooLarge, error.SkillInvalidUtf8 => return true,
        else => return false,
    };
    const relative = if (std.mem.startsWith(u8, content.path, roots.lexical)) content.path[roots.lexical.len..] else return false;
    return std.mem.startsWith(u8, real, roots.real) and std.mem.eql(u8, real[roots.real.len..], relative);
}

/// The one file an absolute path with shell wildcards matches, else null.
fn expandOnly(io: std.Io, arena: std.mem.Allocator, pattern: []const u8) !?[]const u8 {
    if (!std.fs.path.isAbsolutePosix(pattern)) return null;
    var found: std.ArrayList([]const u8) = .empty;
    try found.append(arena, "/");
    var budget: usize = MAX_GLOB_ENTRIES;
    var parts = std.mem.tokenizeScalar(u8, pattern, '/');
    while (parts.next()) |part| {
        var next: std.ArrayList([]const u8) = .empty;
        for (found.items) |base| {
            if (std.mem.findAny(u8, part, "*?[") == null) {
                try next.append(arena, try std.fs.path.join(arena, &.{ base, part }));
                continue;
            }
            var dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (budget == 0) return null;
                budget -= 1;
                if (entry.name[0] == '.' and part[0] != '.') continue;
                if (matches(part, entry.name)) try next.append(arena, try std.fs.path.join(arena, &.{ base, entry.name }));
            }
        }
        found = next;
    }
    var only: ?[]const u8 = null;
    for (found.items) |path| {
        if (try realFile(io, arena, path) == null) continue;
        if (only != null) return null;
        only = path;
    }
    return only;
}

/// `*` and `?` as a shell matches them; `[…]` never matches.
fn matches(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_n = n;
            p += 1;
        } else if (p < pattern.len and pattern[p] != '[' and (pattern[p] == '?' or pattern[p] == name[n])) {
            p += 1;
            n += 1;
        } else if (star) |at| {
            star_n += 1;
            n = star_n;
            p = at + 1;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

pub const ReadError = error{ SkillNotFound, SkillTooLarge, SkillUnreadable, SkillForbidden, OutOfMemory };

/// The current text of a recorded path for this viewer.
pub fn read(io: std.Io, arena: std.mem.Allocator, viewer: Viewer, path: []const u8) ReadError![]const u8 {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.SkillNotFound;
    const roots = try Roots.init(io, arena, viewer.pref_path);
    try allowed(viewer, roots, path);
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => error.SkillNotFound,
        else => error.SkillUnreadable,
    };
    try allowed(viewer, roots, real);
    // Before opening: a pipe with this name would block the open.
    const stat = std.Io.Dir.cwd().statFile(io, real, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => error.SkillNotFound,
        else => error.SkillUnreadable,
    };
    if (stat.kind != .file) return error.SkillUnreadable;
    var file = std.Io.Dir.cwd().openFile(io, real, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| return switch (err) {
        error.FileNotFound => error.SkillNotFound,
        else => error.SkillUnreadable,
    };
    defer file.close(io);
    // What was opened decides, in case a folder was swapped since the check.
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const opened = buffer[0 .. file.realPath(io, &buffer) catch return error.SkillUnreadable];
    try allowed(viewer, roots, opened);
    const opened_stat = file.stat(io) catch return error.SkillUnreadable;
    if (opened_stat.kind != .file or !std.mem.eql(u8, std.fs.path.basename(opened), FILE_NAME)) return error.SkillUnreadable;
    var reader = file.reader(io, &.{});
    const content = reader.interface.allocRemaining(arena, .limited(MAX_FILE_BYTES)) catch |err| return switch (err) {
        error.StreamTooLong => error.SkillTooLarge,
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => error.SkillUnreadable,
    };
    if (!std.unicode.utf8ValidateSlice(content)) return error.SkillUnreadable;
    return content;
}

fn allowed(viewer: Viewer, roots: Roots, path: []const u8) error{SkillForbidden}!void {
    const id = roots.owner(path) orelse return;
    if (!std.mem.eql(u8, id, viewer.companion_id)) return error.SkillForbidden;
}

/// Wire code and message for a `read` error.
pub fn describeError(err: ReadError) struct { []const u8, []const u8 } {
    return switch (err) {
        error.SkillNotFound => .{ "not_found", "This skill file is no longer there." },
        error.SkillTooLarge => .{ "skill_too_large", "SKILL.md is larger than 64 KB." },
        error.SkillForbidden => .{ "forbidden", "This skill belongs to a companion and opens only in its own chat." },
        error.SkillUnreadable, error.OutOfMemory => .{ "skill_unreadable", "SKILL.md could not be read as text." },
    };
}

// ---- store -----------------------------------------------------------------------

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists message_skill_uses (
    \\ message_id text not null,
    \\ idx integer not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ tool_call_id text not null default '',
    \\ name text not null,
    \\ path text not null default '',
    \\ companion_id text not null default '',
    \\ open text not null default 'none',
    \\ created_at_ms integer not null default 0,
    \\ primary key (message_id, idx)
    \\);
    \\create index if not exists message_skill_uses_thread_idx on message_skill_uses(workspace_id, thread_id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Records the uses of one stored tool row. Idempotent per message id.
pub fn record(
    conn: zqlite.Conn,
    message_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    tool_call_id: []const u8,
    uses: []const Use,
    now_ms: i64,
) !void {
    if (uses.len == 0) return;
    try conn.exec("delete from message_skill_uses where message_id=?", .{message_id});
    for (uses, 0..) |use, idx| {
        try conn.exec(
            "insert into message_skill_uses(message_id,idx,workspace_id,thread_id,tool_call_id,name,path,companion_id,open,created_at_ms) values(?,?,?,?,?,?,?,?,?,?)",
            .{ message_id, @as(i64, @intCast(idx)), workspace_id, thread_id, tool_call_id, use.name, use.path, use.companion_id, use.open, now_ms },
        );
    }
}

pub fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("delete from message_skill_uses where workspace_id=? and thread_id=?", .{ workspace_id, thread_id });
}

/// The newest stored use a chat still shows, addressed the way clients do.
/// Rows a rewind removed are not found.
pub fn find(conn: zqlite.Conn, arena: std.mem.Allocator, request: store_protocol.SkillReadRequest) !?Use {
    var row = (try conn.row(
        \\select u.name, u.path, u.companion_id, u.open from message_skill_uses u
        \\ join workspaces w on w.workspace_id = u.workspace_id
        \\ join threads t on t.workspace_id = w.id and t.local_thread_id = u.thread_id
        \\ join messages m on m.thread_id = t.id and m.message_id = u.message_id
        \\ where u.workspace_id = ? and u.thread_id = ? and u.tool_call_id = ? and u.name = ?
        \\ order by m.sort_index desc limit 1
    , .{ request.workspace_id, request.local_thread_id, request.tool_call_id, request.name })) orelse return null;
    defer row.deinit();
    return try dupeUse(arena, .{ .name = row.text(0), .path = row.text(1), .companion_id = row.text(2), .open = row.text(3) });
}

/// Guarded SQL column (for a row aliased `m`) with the message's uses as a
/// JSON array in the wire shape, or null when none exist. The thread is
/// matched too, so a row elsewhere that reuses a message id shows nothing.
pub const JSON_COLUMN =
    "       case when exists (select 1 from message_skill_uses mu where mu.message_id = m.message_id) then " ++
    "(select json_group_array(json_object('name',u.name,'path',u.path,'companion_id',u.companion_id,'open',u.open)) " ++
    "from (select mu.name, mu.path, mu.companion_id, mu.open from message_skill_uses mu " ++
    "join threads ut on ut.id = m.thread_id and ut.local_thread_id = mu.thread_id " ++
    "join workspaces uw on uw.id = ut.workspace_id and uw.workspace_id = mu.workspace_id " ++
    "where mu.message_id = m.message_id order by mu.idx) u) else null end\n";

/// Parses `JSON_COLUMN` into an owned slice (release with `freeSlice`).
pub fn parseColumnAlloc(allocator: std.mem.Allocator, json: ?[]const u8) ![]const Use {
    const encoded = json orelse return &.{};
    const parsed = std.json.parseFromSlice([]const Use, allocator, encoded, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return &.{};
    };
    defer parsed.deinit();
    return try dupeSlice(allocator, parsed.value);
}

pub fn dupeUse(allocator: std.mem.Allocator, use: Use) !Use {
    const name = try allocator.dupe(u8, use.name);
    errdefer allocator.free(name);
    const path = try allocator.dupe(u8, use.path);
    errdefer allocator.free(path);
    const companion_id = try allocator.dupe(u8, use.companion_id);
    errdefer allocator.free(companion_id);
    return .{ .name = name, .path = path, .companion_id = companion_id, .open = try allocator.dupe(u8, use.open) };
}

pub fn freeUse(allocator: std.mem.Allocator, use: Use) void {
    allocator.free(use.name);
    allocator.free(use.path);
    allocator.free(use.companion_id);
    allocator.free(use.open);
}

pub fn dupeSlice(allocator: std.mem.Allocator, uses: []const Use) ![]const Use {
    if (uses.len == 0) return &.{};
    const out = try allocator.alloc(Use, uses.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |use| freeUse(allocator, use);
        allocator.free(out);
    }
    for (uses) |use| {
        out[filled] = try dupeUse(allocator, use);
        filled += 1;
    }
    return out;
}

pub fn freeSlice(allocator: std.mem.Allocator, uses: []const Use) void {
    if (uses.len == 0) return;
    for (uses) |use| freeUse(allocator, use);
    allocator.free(uses);
}

// ---- tests -----------------------------------------------------------------------

const testing = std.testing;

/// Two companions' homes and an ordinary project under one temporary folder.
const TestHost = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8 = "",
    pref: []const u8 = "",

    fn init(self: *TestHost) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena());
        self.pref = try self.path("pref");
        try self.write("pref/companions/cmp_a/skills/deploy/SKILL.md", "a's private deploy skill");
        try self.write("pref/companions/cmp_a/.agents/skills/legacy/SKILL.md", "legacy");
        try self.write("pref/companions/cmp_a/work/skills/nested/SKILL.md", "nested");
        try self.write("pref/companions/cmp_b/skills/paint/SKILL.md", "b's private paint skill");
        try self.write("project/skills/build/SKILL.md", "build skill");
    }

    fn deinit(self: *TestHost) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *TestHost) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *TestHost, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, sub });
    }

    fn write(self: *TestHost, sub: []const u8, content: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(sub).?);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = content });
    }

    fn link(self: *TestHost, target: []const u8, sub: []const u8) !void {
        if (std.fs.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.symLink(testing.io, try self.path(target), sub, .{});
    }

    fn opened(self: *TestHost, companion_id: []const u8, sub: []const u8) !?Opened {
        const full = try self.path(sub);
        const uses = try resolve(testing.io, self.arena(), .{ .pref_path = self.pref, .companion_id = companion_id }, &.{.{ .name = folderName(full), .path = full, .source = .read }});
        return if (uses.len == 0) null else uses[0];
    }

    fn expectUse(self: *TestHost, companion_id: []const u8, sub: []const u8, owner: []const u8, open: []const u8) !void {
        const found = (try self.opened(companion_id, sub)) orelse return error.TestExpectedUse;
        errdefer std.debug.print("{s} for '{s}': got {s}\n", .{ sub, companion_id, found.use.open });
        try testing.expectEqualStrings(owner, found.use.companion_id);
        try testing.expectEqualStrings(open, found.use.open);
    }

    fn readAs(self: *TestHost, companion_id: []const u8, sub: []const u8) ReadError![]const u8 {
        const full = self.path(sub) catch return error.OutOfMemory;
        return read(testing.io, self.arena(), .{ .pref_path = self.pref, .companion_id = companion_id }, full);
    }
};

test "skill files resolve to their owner and how they open" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host: TestHost = undefined;
    try host.init();
    defer host.deinit();

    try host.expectUse("", "project/skills/build/SKILL.md", "", "file");
    try host.expectUse("cmp_a", "project/skills/build/SKILL.md", "", "file");
    try host.expectUse("cmp_a", "pref/companions/cmp_a/skills/deploy/SKILL.md", "cmp_a", "companion");
    try host.expectUse("cmp_a", "pref/companions/cmp_a/.agents/skills/legacy/SKILL.md", "cmp_a", "companion");
    // The companion's own file, but not one its Skills tab lists.
    try host.expectUse("cmp_a", "pref/companions/cmp_a/work/skills/nested/SKILL.md", "cmp_a", "file");
    for ([_][]const u8{ "", "cmp_b", "cmp" }) |viewer| {
        try host.expectUse(viewer, "pref/companions/cmp_a/skills/deploy/SKILL.md", "cmp_a", "none");
    }

    // Symlinks: a linked folder keeps its own name and path, and the owner is
    // whoever's file it leads to.
    try host.link("project/skills/build", "home/skills/build-link");
    try host.expectUse("", "home/skills/build-link/SKILL.md", "", "file");
    const linked = (try host.opened("", "home/skills/build-link/SKILL.md")).?;
    try testing.expectEqualStrings("build-link", linked.use.name);
    try testing.expectEqualStrings(try host.path("home/skills/build-link/SKILL.md"), linked.use.path);
    try testing.expectEqualStrings(try host.path("project/skills/build/SKILL.md"), linked.real_path);
    try host.link("pref/companions/cmp_a/skills/deploy", "pref/companions/cmp_b/skills/borrowed");
    try host.expectUse("cmp_b", "pref/companions/cmp_b/skills/borrowed/SKILL.md", "cmp_a", "none");
    try host.expectUse("cmp_a", "pref/companions/cmp_b/skills/borrowed/SKILL.md", "cmp_b", "none");
    // Another companion's folder that leads to a shared skill is still theirs.
    try host.link("project/skills/build", "pref/companions/cmp_a/skills/shared");
    try host.expectUse("cmp_b", "pref/companions/cmp_a/skills/shared/SKILL.md", "cmp_a", "none");
    try host.expectUse("cmp_a", "pref/companions/cmp_a/skills/shared/SKILL.md", "cmp_a", "file");
    // A configured folder that is itself a symlink.
    try host.link("pref", "pref-link");
    host.pref = try host.path("pref-link");
    try host.expectUse("cmp_a", "pref-link/companions/cmp_a/skills/deploy/SKILL.md", "cmp_a", "companion");
    try host.expectUse("cmp_a", "pref/companions/cmp_a/skills/deploy/SKILL.md", "cmp_a", "companion");
    try host.expectUse("cmp_b", "pref/companions/cmp_a/skills/deploy/SKILL.md", "cmp_a", "none");

    // Not a skill file: missing, a folder, or a link to something else.
    try testing.expect(try host.opened("", "project/skills/gone/SKILL.md") == null);
    try host.tmp.dir.createDirPath(testing.io, "project/skills/folder/SKILL.md");
    try testing.expect(try host.opened("", "project/skills/folder/SKILL.md") == null);
    try host.write("project/secret.txt", "secret");
    try host.link("project/secret.txt", "project/skills/trick/SKILL.md");
    try host.expectUse("", "project/skills/trick/SKILL.md", "", "none");
}

test "skill calls, wildcards and duplicates resolve to one use each" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host: TestHost = undefined;
    try host.init();
    defer host.deinit();
    const arena = host.arena();
    const viewer: Viewer = .{ .pref_path = host.pref };
    const build = try host.path("project/skills/build/SKILL.md");
    try host.link("project/skills/build", "home/skills/alias");
    try host.write("other/skills/build/SKILL.md", "another build");

    const uses = try resolve(testing.io, arena, viewer, &.{
        .{ .name = "build", .path = build, .source = .read },
        // The same file by another name, and another file by the same name.
        .{ .name = "alias", .path = try host.path("home/skills/alias/SKILL.md"), .source = .read },
        .{ .name = "build", .path = try host.path("other/skills/build/SKILL.md"), .source = .read },
        .{ .name = "gone", .path = try host.path("gone/SKILL.md"), .source = .read },
        .{ .name = "bundled", .path = "", .source = .call },
        .{ .name = "gone", .path = try host.path("gone/SKILL.md"), .source = .call },
    });
    try testing.expectEqual(@as(usize, 3), uses.len);
    try testing.expectEqualStrings(build, uses[0].use.path);
    for (uses[1..], [_][]const u8{ "bundled", "gone" }) |item, name| {
        try testing.expectEqualStrings(name, item.use.name);
        try testing.expectEqualStrings("", item.use.path);
        try testing.expectEqualStrings("none", item.use.open);
    }

    const one = try resolve(testing.io, arena, viewer, &.{.{ .name = "*", .path = try host.path("project/skills/b*/SKILL.md"), .source = .read, .glob = true }});
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("build", one[0].use.name);
    try testing.expectEqualStrings(build, one[0].use.path);
    const sweep = try resolve(testing.io, arena, viewer, &.{.{ .name = "build", .path = try host.path("*/skills/build/SKILL.md"), .source = .read, .glob = true }});
    try testing.expectEqual(@as(usize, 0), sweep.len);

    // Across a turn: the same file, or the same name when a path is unknown.
    const recorded = try recordedDupe(testing.allocator, "c1", uses[0]);
    defer freeRecorded(testing.allocator, recorded);
    try testing.expect(isRepeat(&.{recorded}, .{ .use = .{ .name = "alias" }, .real_path = build }));
    try testing.expect(isRepeat(&.{recorded}, .{ .use = .{ .name = "build" }, .real_path = "" }));
    try testing.expect(!isRepeat(&.{recorded}, .{ .use = .{ .name = "build" }, .real_path = "/elsewhere/build/SKILL.md" }));
}

test "reading a skill refuses other companions, other files and large files" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var host: TestHost = undefined;
    try host.init();
    defer host.deinit();

    try testing.expectEqualStrings("build skill", try host.readAs("", "project/skills/build/SKILL.md"));
    try testing.expectEqualStrings("a's private deploy skill", try host.readAs("cmp_a", "pref/companions/cmp_a/skills/deploy/SKILL.md"));
    try host.link("pref/companions/cmp_a/skills/deploy", "project/skills/sneaky");
    try host.link("pref/companions/cmp_a/skills/deploy/SKILL.md", "project/skills/sneaky-file/SKILL.md");
    try host.link("project/skills/sneaky", "project/skills/sneaky-twice");
    for ([_][]const u8{
        "pref/companions/cmp_a/skills/deploy/SKILL.md",
        "pref/companions/cmp_a/skills/no-such-skill/SKILL.md",
        "project/skills/sneaky/SKILL.md",
        "project/skills/sneaky-file/SKILL.md",
        "project/skills/sneaky-twice/SKILL.md",
    }) |sub| for ([_][]const u8{ "", "cmp_b" }) |viewer| {
        try testing.expectError(error.SkillForbidden, host.readAs(viewer, sub));
    };
    try testing.expectEqualStrings("a's private deploy skill", try host.readAs("cmp_a", "project/skills/sneaky/SKILL.md"));

    try testing.expectError(error.SkillNotFound, host.readAs("", "project/skills/gone/SKILL.md"));
    try testing.expectError(error.SkillNotFound, read(testing.io, host.arena(), .{ .pref_path = host.pref }, ""));
    try testing.expectError(error.SkillNotFound, read(testing.io, host.arena(), .{ .pref_path = host.pref }, "skills/build/SKILL.md"));
    try host.write("project/secret.txt", "secret");
    try host.link("project/secret.txt", "project/skills/trick/SKILL.md");
    try testing.expectError(error.SkillUnreadable, host.readAs("", "project/skills/trick/SKILL.md"));
    try testing.expectError(error.SkillUnreadable, host.readAs("", "project/secret.txt"));
    try host.tmp.dir.createDirPath(testing.io, "project/skills/folder/SKILL.md");
    try testing.expectError(error.SkillUnreadable, host.readAs("", "project/skills/folder/SKILL.md"));
    try host.write("project/skills/binary/SKILL.md", "\xff\xfe");
    try testing.expectError(error.SkillUnreadable, host.readAs("", "project/skills/binary/SKILL.md"));

    const big = try host.arena().alloc(u8, MAX_FILE_BYTES + 1);
    @memset(big, 'x');
    try host.write("project/skills/big/SKILL.md", big);
    try testing.expectError(error.SkillTooLarge, host.readAs("", "project/skills/big/SKILL.md"));
    try host.write("project/skills/big/SKILL.md", big[0 .. MAX_FILE_BYTES - 1]);
    try testing.expectEqual(MAX_FILE_BYTES - 1, (try host.readAs("", "project/skills/big/SKILL.md")).len);
}

test "a call folds over its events and carries its uses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = (try callPrefixAlloc(arena, "it\"em")).?;
    try testing.expectEqualStrings("{\"call_id\":\"it\\\"em\"", prefix);
    try testing.expect(try callPrefixAlloc(arena, "") == null);

    const first = "{\"call_id\":\"c\",\"title\":\"skill\",\"kind\":\"mcp\",\"status\":\"in_progress\",\"input\":\"{\\\"id\\\":\\\"tiny\\\"}\"}";
    const last = "{\"call_id\":\"c\",\"title\":\"\",\"status\":\"completed\"}";
    try testing.expect(mayOpenSkill(&.{ first, last }));
    try testing.expect(!mayOpenSkill(&.{last}));
    try testing.expect(!mayOpenSkill(&.{"{\"call_id\":\"c\",\"title\":\"Read notes\",\"kind\":\"read\",\"output\":\"skill notes\"}"}));
    const call = try fold(arena, &.{ first, "not json", last });
    try testing.expectEqualStrings("skill", call.title);
    try testing.expectEqualStrings("completed", call.status.?);
    try testing.expectEqualStrings("{\"id\":\"tiny\"}", call.input.?);

    const joined = try withUsesAlloc(arena, last, &.{.{ .name = "tiny", .path = "/s/ti\"ny/SKILL.md", .open = OPEN_FILE }});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, joined, .{});
    try testing.expectEqualStrings("completed", parsed.object.get("status").?.string);
    try testing.expectEqualStrings("/s/ti\"ny/SKILL.md", parsed.object.get("skill_uses").?.array.items[0].object.get("path").?.string);
}

test "message_skill_uses round-trips in order, stays in its thread and purges" {
    const allocator = testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try initialize(conn);
    try conn.execNoArgs(
        \\create table workspaces (id integer primary key, workspace_id text);
        \\create table threads (id integer primary key, workspace_id integer, local_thread_id text);
        \\create table messages (id integer primary key, thread_id integer, sort_index integer, message_id text);
        \\insert into workspaces values (1, 'ws');
        \\insert into threads values (1, 1, 'chat-1'), (2, 1, 'chat-2');
        \\insert into messages values (1, 1, 0, 'm1'), (2, 1, 1, 'm2'), (3, 2, 0, 'm1');
    );
    const uses = [_]Use{ .{ .name = "build", .path = "/p/build/SKILL.md", .open = OPEN_FILE }, .{ .name = "deploy", .companion_id = "cmp_a" } };
    try record(conn, "m1", "ws", "chat-1", "c1", &uses, 5);
    try record(conn, "m1", "ws", "chat-1", "c1", &uses, 6);

    const column = "select " ++ JSON_COLUMN ++ " from messages m where m.id = ?";
    {
        var row = (try conn.row(column, .{1})).?;
        defer row.deinit();
        const loaded = try parseColumnAlloc(allocator, row.nullableText(0));
        defer freeSlice(allocator, loaded);
        try testing.expectEqual(@as(usize, 2), loaded.len);
        try testing.expectEqualStrings("build", loaded[0].name);
        try testing.expectEqualStrings("/p/build/SKILL.md", loaded[0].path);
        try testing.expectEqualStrings("cmp_a", loaded[1].companion_id);
        try testing.expectEqualStrings("none", loaded[1].open);
    }
    for ([_]i64{ 2, 3 }) |id| {
        var row = (try conn.row(column, .{id})).?;
        defer row.deinit();
        const loaded = try parseColumnAlloc(allocator, row.nullableText(0));
        try testing.expectEqual(@as(usize, 0), loaded.len);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request: store_protocol.SkillReadRequest = .{ .workspace_id = "ws", .local_thread_id = "chat-1", .tool_call_id = "c1", .name = "build" };
    try testing.expectEqualStrings("/p/build/SKILL.md", (try find(conn, arena, request)).?.path);
    var other = request;
    other.local_thread_id = "chat-2";
    try testing.expect(try find(conn, arena, other) == null);
    // A rewind takes the row away; undo brings it back.
    try conn.execNoArgs("delete from messages where id = 1");
    try testing.expect(try find(conn, arena, request) == null);
    try conn.execNoArgs("insert into messages values (1, 1, 0, 'm1')");
    try testing.expect(try find(conn, arena, request) != null);
    try purgeThread(conn, "ws", "chat-1");
    var count = (try conn.row("select count(*) from message_skill_uses", .{})).?;
    defer count.deinit();
    try testing.expectEqual(@as(i64, 0), count.int(0));
}
