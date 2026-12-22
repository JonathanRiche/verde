//! Skills a tool call opened (`skill_uses` on stored rows and live `tool_call`
//! events, `chat.skill_uses.v1`): ownership and decoding for the transcript.
//!
//! The daemon decides what counts as an opened skill; nothing here reads tool
//! text. Hosts without the feature send no field, so their rows have no chip.

const std = @import("std");
const headless = @import("headless");

pub const SkillUse = headless.store.MessageSkillUse;

/// What a click on the chip does. Anything the client doesn't know stays a
/// plain label, so a newer host can never make it open the wrong thing.
pub const Open = enum { companion, file, none };

pub fn openKind(use: SkillUse) Open {
    const kind = std.meta.stringToEnum(Open, use.open) orelse return .none;
    if (kind == .companion and use.companion_id.len == 0) return .none;
    return kind;
}

/// Everything a click needs, so it still means the same skill after the
/// transcript moved on. `profile_id` is the chat's own host.
pub const Target = struct {
    profile_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    tool_call_id: []const u8,
    name: []const u8,
    companion_id: []const u8 = "",
    open: Open = .none,

    /// Whether the chip is a button. A file is asked for by its tool call.
    pub fn clickable(self: Target) bool {
        return switch (self.open) {
            .companion => true,
            .file => self.tool_call_id.len > 0,
            .none => false,
        };
    }

    pub fn dupe(self: Target, arena: std.mem.Allocator) !Target {
        return .{
            .profile_id = try arena.dupe(u8, self.profile_id),
            .workspace_id = try arena.dupe(u8, self.workspace_id),
            .thread_id = try arena.dupe(u8, self.thread_id),
            .tool_call_id = try arena.dupe(u8, self.tool_call_id),
            .name = try arena.dupe(u8, self.name),
            .companion_id = try arena.dupe(u8, self.companion_id),
            .open = self.open,
        };
    }
};

// ---- viewer panes ----------------------------------------------------------------------

/// A file pane showing a skill has this instead of a disk path: it names the
/// recorded use, so the host's checks always decide what is shown.
const PANE_SCHEME = "verde-skill:///";

pub fn isPanePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, PANE_SCHEME);
}

/// `verde-skill:///<profile>/<workspace>/<chat>/<call>/<skill>`: the last
/// part is the skill's name, so tabs title it like any other file.
pub fn panePathAlloc(allocator: std.mem.Allocator, target: Target) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const parts = [_][]const u8{ target.profile_id, target.workspace_id, target.thread_id, target.tool_call_id, target.name };
    out.writer.writeAll(PANE_SCHEME) catch return error.OutOfMemory;
    for (parts, 0..) |part, index| {
        if (index > 0) out.writer.writeByte('/') catch return error.OutOfMemory;
        std.Uri.Component.percentEncode(&out.writer, part, plainPathByte) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// The use a pane path names; null when it is not one.
pub fn parsePanePath(arena: std.mem.Allocator, path: []const u8) !?Target {
    if (!isPanePath(path)) return null;
    var parts: [5][]const u8 = undefined;
    var iterator = std.mem.splitScalar(u8, path[PANE_SCHEME.len..], '/');
    for (&parts) |*part| {
        const raw = iterator.next() orelse return null;
        if (raw.len == 0) return null;
        part.* = std.Uri.percentDecodeInPlace(try arena.dupe(u8, raw));
    }
    if (iterator.next() != null) return null;
    return .{ .profile_id = parts[0], .workspace_id = parts[1], .thread_id = parts[2], .tool_call_id = parts[3], .name = parts[4], .open = .file };
}

fn plainPathByte(byte: u8) bool {
    return byte >= ' ' and byte != '%' and byte != '/' and byte != '\\' and byte != 0x7f;
}

/// Counts uses filled into rows that were already laid out. Part of the
/// transcript layout key: the row's text didn't change but its height did.
var layout_revision: u64 = 0;

pub fn currentRevision() u64 {
    return layout_revision;
}

/// Deep copy; an empty list never allocates.
pub fn dupe(allocator: std.mem.Allocator, uses: []const SkillUse) ![]const SkillUse {
    if (uses.len == 0) return &.{};
    const out = try allocator.alloc(SkillUse, uses.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |use| freeUse(allocator, use);
        allocator.free(out);
    }
    for (uses) |use| {
        out[copied] = try dupeUse(allocator, use);
        copied += 1;
    }
    return out;
}

pub fn free(allocator: std.mem.Allocator, uses: []const SkillUse) void {
    if (uses.len == 0) return;
    for (uses) |use| freeUse(allocator, use);
    allocator.free(uses);
}

/// Decodes a row's or event's `skill_uses`. Entries without a name are
/// dropped; an absent or malformed list is an empty one.
pub fn parse(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const SkillUse {
    const list = value orelse return &.{};
    if (list != .array or list.array.items.len == 0) return &.{};
    var out: std.ArrayList(SkillUse) = .empty;
    errdefer {
        for (out.items) |use| freeUse(allocator, use);
        out.deinit(allocator);
    }
    for (list.array.items) |entry| {
        const use = view(entry) orelse continue;
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try dupeUse(allocator, use));
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return &.{};
    }
    return out.toOwnedSlice(allocator);
}

/// One decoded entry, borrowing the JSON's text; null without a name.
pub fn view(entry: std.json.Value) ?SkillUse {
    if (entry != .object) return null;
    const name = text(entry.object, "name");
    if (name.len == 0) return null;
    return .{
        .name = name,
        .path = text(entry.object, "path"),
        .companion_id = text(entry.object, "companion_id"),
        .open = text(entry.object, "open"),
    };
}

/// Replaces `target` with the decoded list. A later update of the same call
/// may leave the field out, so an empty list keeps what is already known.
/// Returns whether anything was stored.
pub fn adopt(allocator: std.mem.Allocator, target: *[]const SkillUse, value: ?std.json.Value) !bool {
    const uses = try parse(allocator, value);
    if (uses.len == 0) return false;
    free(allocator, target.*);
    target.* = uses;
    return true;
}

/// `adopt` for a row that is already on screen: only fills a gap, and makes
/// the transcript measure itself again.
pub fn fillCommitted(allocator: std.mem.Allocator, target: *[]const SkillUse, value: ?std.json.Value) !void {
    if (target.len > 0) return;
    if (try adopt(allocator, target, value)) layout_revision +%= 1;
}

fn dupeUse(allocator: std.mem.Allocator, use: SkillUse) !SkillUse {
    const name = try allocator.dupe(u8, use.name);
    errdefer allocator.free(name);
    const path = try allocator.dupe(u8, use.path);
    errdefer allocator.free(path);
    const companion_id = try allocator.dupe(u8, use.companion_id);
    errdefer allocator.free(companion_id);
    return .{ .name = name, .path = path, .companion_id = companion_id, .open = try allocator.dupe(u8, use.open) };
}

fn freeUse(allocator: std.mem.Allocator, use: SkillUse) void {
    allocator.free(use.name);
    allocator.free(use.path);
    allocator.free(use.companion_id);
    allocator.free(use.open);
}

fn text(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

test "skill uses decode, copy and free, and an absent field keeps the known ones" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa,
        \\[{"name":"tiny","path":"/s/tiny/SKILL.md","companion_id":"","open":"file"},
        \\ {"path":"/nameless"}, 7,
        \\ {"name":"mail","path":"","companion_id":"comp_1","open":"companion"},
        \\ {"name":"odd","open":"companion"}, {"name":"later","open":"teleport"}]
    , .{});
    defer parsed.deinit();
    var uses: []const SkillUse = &.{};
    defer free(gpa, uses);
    try std.testing.expect(try adopt(gpa, &uses, parsed.value));
    try std.testing.expectEqual(@as(usize, 4), uses.len);
    try std.testing.expectEqualStrings("tiny", uses[0].name);
    try std.testing.expectEqual(Open.file, openKind(uses[0]));
    try std.testing.expectEqual(Open.companion, openKind(uses[1]));
    // No companion to open, or a kind this client doesn't know: a plain chip.
    try std.testing.expectEqual(Open.none, openKind(uses[2]));
    try std.testing.expectEqual(Open.none, openKind(uses[3]));

    try std.testing.expect(!try adopt(gpa, &uses, null));
    try std.testing.expectEqual(@as(usize, 4), uses.len);

    const copy = try dupe(gpa, uses);
    defer free(gpa, copy);
    try std.testing.expectEqualStrings("comp_1", copy[1].companion_id);
    try std.testing.expect(copy[1].companion_id.ptr != uses[1].companion_id.ptr);
}

test "a skill pane path round-trips the recorded use and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try panePathAlloc(arena, .{ .profile_id = "local", .workspace_id = "ws", .thread_id = "thr", .tool_call_id = "call/1%", .name = "über plan", .companion_id = "c", .open = .file });
    try std.testing.expectEqualStrings("verde-skill:///local/ws/thr/call%2F1%25/über plan", path);
    try std.testing.expectEqualStrings("über plan", std.fs.path.basename(path));
    const target = (try parsePanePath(arena, path)).?;
    try std.testing.expectEqualStrings("call/1%", target.tool_call_id);
    try std.testing.expectEqualStrings("über plan", target.name);
    for ([_][]const u8{ "/home/me/SKILL.md", "verde-skill:///a/b/c/d", "verde-skill:///a/b/c//e", "verde-skill:///a/b/c/d/e/f" }) |bad| {
        try std.testing.expect(try parsePanePath(arena, bad) == null);
    }
}

test "skill uses never leak when memory runs out" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const source = [_]SkillUse{ .{ .name = "a", .path = "/a", .open = "file" }, .{ .name = "b", .companion_id = "c", .open = "companion" } };
            const copy = try dupe(allocator, &source);
            defer free(allocator, copy);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "filling a committed row's skills relayouts once" {
    const gpa = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, "[{\"name\":\"tiny\",\"open\":\"file\"}]", .{});
    defer parsed.deinit();
    var uses: []const SkillUse = &.{};
    defer free(gpa, uses);
    const before = currentRevision();
    try fillCommitted(gpa, &uses, null);
    try std.testing.expectEqual(before, currentRevision());
    try fillCommitted(gpa, &uses, parsed.value);
    try fillCommitted(gpa, &uses, parsed.value);
    try std.testing.expectEqual(before + 1, currentRevision());
}
