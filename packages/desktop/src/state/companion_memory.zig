//! The active companion's memory files from the last `companion.memory.read`:
//! SOUL, USER and MEMORY, plus topics and journal as one read-only text.
//! Bodies live on the heap and are always whole. A body the editor could not
//! write back in full carries a `Problem`, and saving it is refused.

const Self = @This();

const std = @import("std");
const roster_model = @import("companion_roster.zig");

/// The daemon's cap for one memory file (`MAX_FILE_BYTES` in
/// `daemon/companion_memory.zig`).
pub const MAX_FILE_BYTES: usize = 64 * 1024;
/// Wire names of the editable files, in tab order.
pub const FILES = [_][]const u8{ "soul", "user", "memory" };

pub const CompanionId = roster_model.Text(96);

pub const Problem = enum {
    none,
    /// Over the daemon's cap: it can be read here but not written back.
    too_large,
    /// Missing from the reply or not valid text.
    unreadable,

    /// Why the file cannot be edited or saved.
    pub fn reason(self: Problem) []const u8 {
        return switch (self) {
            .none => "",
            .too_large => "This file is over the 64 KB limit, so it can't be edited or saved here. Shorten it in the companion's folder.",
            .unreadable => "This file could not be read completely, so it can't be edited or saved here. The file itself is unchanged.",
        };
    }
};

pub const SaveResult = struct { id: CompanionId, file: usize, ok: bool, message: []const u8 = "" };

/// Companion the bodies belong to; empty until a read landed.
owner: CompanionId = .{},
bodies: [FILES.len]std.ArrayListUnmanaged(u8) = @splat(.empty),
problems: [FILES.len]Problem = @splat(.unreadable),
/// "TOPIC · …" and "JOURNAL · …" sections, whole.
notes: std.ArrayListUnmanaged(u8) = .empty,
/// Bumped on every read so unedited views reload.
generation: u32 = 0,
/// The last read failed and nothing is loaded for its companion.
read_failed: bool = false,
/// The one save in flight, then its result until the editor takes it.
saving: ?struct { id: CompanionId, file: usize } = null,
save_result: ?SaveResult = null,

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    for (&self.bodies) |*body| body.deinit(allocator);
    self.notes.deinit(allocator);
    self.* = .{};
}

pub fn loadedFor(self: *const Self, id: []const u8) bool {
    return id.len > 0 and self.owner.eql(id);
}

/// Takes over a `companion.memory.read` result for companion `id`. On an
/// allocation failure nothing counts as loaded, so nothing can be saved.
pub fn apply(self: *Self, allocator: std.mem.Allocator, id: []const u8, root: std.json.ObjectMap) !void {
    self.owner = .{};
    self.generation +%= 1;
    for (FILES, &self.bodies, &self.problems) |key, *body, *problem| {
        body.clearRetainingCapacity();
        const text = stringOf(root, key) orelse {
            problem.* = .unreadable;
            continue;
        };
        try body.appendSlice(allocator, text);
        problem.* = if (text.len > MAX_FILE_BYTES) .too_large else .none;
    }
    self.notes.clearRetainingCapacity();
    inline for (.{ .{ "topics", "name", "TOPIC · " }, .{ "journal", "date", "JOURNAL · " } }) |group| {
        if (root.get(group[0])) |list| if (list == .array) for (list.array.items) |item| {
            if (item != .object) continue;
            const body = if (stringOf(item.object, "body")) |text| std.mem.trim(u8, text, " \t\r\n") else "(could not be read)";
            try self.notes.print(allocator, "{s}{s}{s}\n{s}", .{ if (self.notes.items.len > 0) "\n\n" else "", group[2], stringOf(item.object, group[1]) orelse "", if (body.len > 0) body else "(empty)" });
        };
    }
    self.owner.set(id);
    self.read_failed = false;
}

/// Records what a landed save wrote, ahead of the read that follows it.
pub fn setBody(self: *Self, allocator: std.mem.Allocator, file: usize, text: []const u8) !void {
    try self.bodies[file].ensureTotalCapacity(allocator, text.len);
    self.bodies[file].clearRetainingCapacity();
    self.bodies[file].appendSliceAssumeCapacity(text);
}

pub fn finishSave(self: *Self, ok: bool, message: []const u8) void {
    const saving = self.saving orelse return;
    self.saving = null;
    self.save_result = .{ .id = saving.id, .file = saving.file, .ok = ok, .message = message };
}

pub fn takeSaveResult(self: *Self) ?SaveResult {
    defer self.save_result = null;
    return self.save_result;
}

fn stringOf(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

test "memory bodies stay whole and unusable ones say so" {
    const allocator = std.testing.allocator;
    var docs: Self = .{};
    defer docs.deinit(allocator);
    const big = try allocator.alloc(u8, MAX_FILE_BYTES + 1);
    defer allocator.free(big);
    @memset(big, 'x');
    // Invalid UTF-8 arrives as a byte array instead of a string.
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .soul = big[0..MAX_FILE_BYTES],
        .user = big,
        .memory = [_]u8{ 1, 2 },
        .topics = .{.{ .name = "release", .body = big }},
        .journal = .{.{ .date = "2026-12-20", .body = "tail" }},
    }, .{});
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    var object = parsed.value.object;
    try object.put(parsed.arena.allocator(), "memory", .{ .array = .init(parsed.arena.allocator()) });
    try docs.apply(allocator, "cmp_a", object);
    try std.testing.expect(docs.loadedFor("cmp_a") and !docs.loadedFor("cmp_b"));
    try std.testing.expectEqualSlices(Problem, &.{ .none, .too_large, .unreadable }, &docs.problems);
    try std.testing.expectEqualStrings(big, docs.bodies[1].items);
    try std.testing.expect(std.mem.startsWith(u8, docs.notes.items, "TOPIC · release\nxxx"));
    try std.testing.expect(std.mem.endsWith(u8, docs.notes.items, "x\n\nJOURNAL · 2026-12-20\ntail"));
}
