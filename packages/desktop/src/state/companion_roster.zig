//! Machine-wide Companion roster as the GUI sees it: a copy of the daemon's
//! `companion.list` result (Companions v2). The daemon owns every companion,
//! its conversation thread (in the built-in Companions workspace), and its
//! memory folder; the GUI only renders this snapshot and sends mutations
//! (`companion.create/update/delete/set_active`, see `companion_sync.zig`).
//!
//! Pure data: no GUI, provider, or daemon imports, so the daemon may share
//! the enums and labels.

const Self = @This();

const std = @import("std");

const log = std.log.scoped(.companion_roster);

/// File the pre-v2 desktop wrote its roster to. Companions v2 is a hard
/// reset: the GUI deletes it at startup and never reads it.
pub const LEGACY_FILE_NAME = "companions.json";
/// The daemon's built-in Companions workspace (`daemon/companions.zig`
/// `HOME_WORKSPACE_ID`; the GUI may not import the daemon). It holds every
/// companion's thread and is never offered as a scope choice.
pub const HOME_WORKSPACE_ID = "verde-companions";
pub const MAX_COMPANIONS: usize = 8;
pub const NAME_CAPACITY: usize = 32;
pub const ORDERS_CAPACITY: usize = 1024;
/// Workspaces an "Only selected" companion may reach.
pub const MAX_SCOPE_WORKSPACES: usize = 32;
const ID_CAPACITY: usize = 64;
pub const REF_CAPACITY: usize = 160;
const PROVIDER_CAPACITY: usize = 24;
const MODEL_CAPACITY: usize = 160;

/// Fixed-capacity, value-owned text so roster entries copy freely and never
/// need allocator ownership.
pub fn Text(comptime capacity: usize) type {
    return struct {
        const TextSelf = @This();
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn set(self: *TextSelf, value: []const u8) void {
            const clipped = utf8Prefix(value, capacity);
            @memcpy(self.bytes[0..clipped.len], clipped);
            self.len = clipped.len;
        }

        pub fn slice(self: *const TextSelf) []const u8 {
            return self.bytes[0..@min(self.len, capacity)];
        }

        pub fn isEmpty(self: *const TextSelf) bool {
            return self.len == 0;
        }

        pub fn eql(self: *const TextSelf, value: []const u8) bool {
            return std.mem.eql(u8, self.slice(), value);
        }
    };
}

pub const Name = Text(NAME_CAPACITY);
pub const Ref = Text(REF_CAPACITY);

// ---- enums (contract §3: exact strings, in this order) ---------------------

/// The visual model. Cubby is first and the default; unknown values from a
/// newer peer render as Cubby.
pub const Look = enum {
    cubby,
    sprout,
    moss,
    wren,
    cap,
    bloom,
    bolt,
    leo,
    pup,

    pub const all = std.enums.values(Look);

    pub fn parse(value: []const u8) Look {
        return std.meta.stringToEnum(Look, value) orelse .cubby;
    }

    pub fn label(self: Look) []const u8 {
        return switch (self) {
            .cubby => "Cubby",
            .sprout => "Sprout",
            .moss => "Moss",
            .wren => "Wren",
            .cap => "Cap",
            .bloom => "Bloom",
            .bolt => "Bolt",
            .leo => "Leo",
            .pup => "Pup",
        };
    }
};

/// Cubby's body shape; meaningless for the other looks.
pub const Shape = enum {
    cube,
    circle,
    blob,
    square,
    sparkle,
    clover,
    heart,
    flower,
    drop,
    pill,
    triangle,
    house,
    cog,
    hexagon,

    pub const all = std.enums.values(Shape);

    pub fn parse(value: []const u8) Shape {
        return std.meta.stringToEnum(Shape, value) orelse .cube;
    }

    pub fn label(self: Shape) []const u8 {
        return switch (self) {
            .cube => "Cube",
            .circle => "Circle",
            .blob => "Blob",
            .square => "Square",
            .sparkle => "Sparkle",
            .clover => "Clover",
            .heart => "Heart",
            .flower => "Flower",
            .drop => "Drop",
            .pill => "Pill",
            .triangle => "Triangle",
            .house => "Pentagon",
            .cog => "Cog",
            .hexagon => "Hexagon",
        };
    }
};

/// `auto` follows the theme, `original` pins the Verde Legacy palette, and a
/// hex pins the look's key color.
pub const Color = union(enum) {
    auto,
    original,
    hex: [3]u8,

    /// The Appearance sheet's swatches, in order.
    pub const SWATCHES = [_][]const u8{
        "#f4f4f4", "#8b5a2b", "#ff3b3b", "#ff6a00", "#ff9f0a", "#ffd60a",
        "#00c46a", "#00b8a9", "#0a84ff", "#8e5cf7", "#ff3ea5", "#8e8e93",
    };

    /// Unknown or malformed values render as `auto`.
    pub fn parse(value: []const u8) Color {
        if (std.mem.eql(u8, value, "auto")) return .auto;
        if (std.mem.eql(u8, value, "original")) return .original;
        if (value.len != 7 or value[0] != '#') return .auto;
        var rgb: [3]u8 = undefined;
        for (&rgb, 0..) |*channel, index| {
            channel.* = std.fmt.parseInt(u8, value[1 + index * 2 ..][0..2], 16) catch return .auto;
        }
        return .{ .hex = rgb };
    }

    /// Canonical wire form (`#rrggbb` lowercase).
    pub fn format(self: Color, buffer: *[7]u8) []const u8 {
        return switch (self) {
            .auto => "auto",
            .original => "original",
            .hex => |rgb| std.fmt.bufPrint(buffer, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch "auto",
        };
    }

    pub fn eql(a: Color, b: Color) bool {
        return std.meta.eql(a, b);
    }

    pub fn swatch(index: usize) ?Color {
        if (index >= SWATCHES.len) return null;
        return parse(SWATCHES[index]);
    }

    /// `auto` renders as `original` when theme matching is off (contract §5).
    pub fn effective(self: Color, match_theme_colors: bool) Color {
        return if (self == .auto and !match_theme_colors) .original else self;
    }
};

pub const Scope = enum {
    all,
    selected,

    pub fn parse(value: []const u8) Scope {
        return std.meta.stringToEnum(Scope, value) orelse .all;
    }
};

pub const Autonomy = enum {
    careful,
    steady,
    autonomous,

    pub const all = std.enums.values(Autonomy);

    pub fn parse(value: []const u8) Autonomy {
        return std.meta.stringToEnum(Autonomy, value) orelse .steady;
    }

    pub fn label(self: Autonomy) []const u8 {
        return switch (self) {
            .careful => "Careful",
            .steady => "Steady",
            .autonomous => "Autonomous",
        };
    }

    /// One-line description for pickers and the voice persona.
    pub fn tagline(self: Autonomy) []const u8 {
        return switch (self) {
            .careful => "Asks before commands and routines",
            .steady => "Reads and drafts freely; asks before commands",
            .autonomous => "Runs routine work; interrupts only when it matters",
        };
    }
};

/// Everything that decides how an avatar is drawn.
pub const Appearance = struct {
    look: Look = .cubby,
    shape: Shape = .cube,
    color: Color = .auto,
};

pub const Companion = struct {
    id: Text(ID_CAPACITY) = .{},
    name: Name = .{},
    look: Look = .cubby,
    shape: Shape = .cube,
    color: Color = .auto,
    scope: Scope = .all,
    scope_workspace_ids: [MAX_SCOPE_WORKSPACES]Ref = [_]Ref{.{}} ** MAX_SCOPE_WORKSPACES,
    scope_workspace_count: usize = 0,
    autonomy: Autonomy = .steady,
    /// Preferred brain; empty means "use the new-chat defaults".
    provider: Text(PROVIDER_CAPACITY) = .{},
    model: Text(MODEL_CAPACITY) = .{},
    /// R3: `minimal`…`max`, or "" for the harness default.
    effort: Text(32) = .{},
    /// R3: `standard`, `fast`, or "" for the harness default.
    speed: Text(16) = .{},
    /// R5: still in its first-run "getting to know you" setup.
    setup_pending: bool = false,
    /// The companion's conversation, created by the daemon on create.
    thread_id: Ref = .{},
    orders: Text(ORDERS_CAPACITY) = .{},
    sort_index: i64 = 0,
    /// R2: the lead companion (at most one), shown with a ★.
    lead: bool = false,
    /// R2: pending needs-you cards for this companion (approvals, routine
    /// proposals, workspace requests, budget warnings).
    needs_you: u32 = 0,
    /// R2 budget: background turns used today and the daily limit (0 = unknown).
    budget_used: u32 = 0,
    budget_limit: u32 = 0,
    /// R2: may create routines without asking (else they are proposals).
    routines_freely: bool = false,
    /// The workspace that holds `thread_id` (the Companions workspace): the
    /// daemon's `workspace_id`, else resolved from the local projection.
    home_workspace_id: Ref = .{},

    pub fn appearance(self: *const Companion) Appearance {
        return .{ .look = self.look, .shape = self.shape, .color = self.color };
    }

    pub fn scopeWorkspaceIds(self: *const Companion) []const Ref {
        return self.scope_workspace_ids[0..@min(self.scope_workspace_count, MAX_SCOPE_WORKSPACES)];
    }

    pub fn scopeIncludes(self: *const Companion, workspace_id: []const u8) bool {
        for (self.scopeWorkspaceIds()) |*id| if (id.eql(workspace_id)) return true;
        return false;
    }

    pub fn hasThread(self: *const Companion, workspace_id: []const u8, thread_id: []const u8) bool {
        return !self.thread_id.isEmpty() and self.home_workspace_id.eql(workspace_id) and self.thread_id.eql(thread_id);
    }
};

entries: [MAX_COMPANIONS]Companion = [_]Companion{.{}} ** MAX_COMPANIONS,
count: usize = 0,
active_index: usize = 0,
/// True once a `companion.list` result arrived. Until then the GUI never
/// assumes the roster is empty.
loaded: bool = false,
/// `companions_meta.revision` of the last applied list.
revision: i64 = 0,

pub fn init() Self {
    return .{};
}

pub fn items(self: *const Self) []const Companion {
    return self.entries[0..@min(self.count, MAX_COMPANIONS)];
}

pub fn active(self: *Self) ?*Companion {
    if (self.count == 0) return null;
    if (self.active_index >= self.count) self.active_index = 0;
    return &self.entries[self.active_index];
}

pub fn activeConst(self: *const Self) ?*const Companion {
    if (self.count == 0) return null;
    return &self.entries[@min(self.active_index, self.count - 1)];
}

pub fn isFull(self: *const Self) bool {
    return self.count >= MAX_COMPANIONS;
}

pub fn indexForId(self: *const Self, id: []const u8) ?usize {
    for (self.items(), 0..) |*entry, index| if (entry.id.eql(id)) return index;
    return null;
}

/// Index of the companion that owns this thread, if any.
pub fn indexForThread(self: *const Self, workspace_id: []const u8, thread_id: []const u8) ?usize {
    for (self.items(), 0..) |*entry, index| {
        if (entry.hasThread(workspace_id, thread_id)) return index;
    }
    return null;
}

/// Optimistic local pick; the caller also sends `companion.set_active`.
pub fn select(self: *Self, index: usize) bool {
    if (index >= self.count or index == self.active_index) return false;
    self.active_index = index;
    return true;
}

/// Index `forward`/back from the active companion; null with fewer than two.
pub fn cycleTarget(self: *const Self, forward: bool) ?usize {
    if (self.count < 2) return null;
    const current = @min(self.active_index, self.count - 1);
    return if (forward) (current + 1) % self.count else (current + self.count - 1) % self.count;
}

/// Case-insensitive, like the daemon's uniqueness check.
pub fn nameTaken(self: *const Self, name: []const u8, skip_index: ?usize) bool {
    for (self.items(), 0..) |*entry, index| {
        if (skip_index != null and skip_index.? == index) continue;
        if (std.ascii.eqlIgnoreCase(entry.name.slice(), name)) return true;
    }
    return false;
}

// ---- wire ----------------------------------------------------------------

const WireCompanion = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    look: []const u8 = "cubby",
    shape: []const u8 = "cube",
    color: []const u8 = "auto",
    scope: []const u8 = "all",
    scope_workspace_ids: []const []const u8 = &.{},
    autonomy: []const u8 = "steady",
    provider: []const u8 = "",
    model: []const u8 = "",
    thread_id: []const u8 = "",
    /// Workspace holding `thread_id` (`HOME_WORKSPACE_ID`).
    workspace_id: []const u8 = "",
    orders: []const u8 = "",
    sort_index: i64 = 0,
    lead: bool = false,
    routines_freely: bool = false,
    needs_you: i64 = 0,
    budget: ?WireBudget = null,
    /// R3: reasoning effort and speed ("" = harness default).
    effort: []const u8 = "",
    speed: []const u8 = "",
    /// R5: `pending` while the companion's first-run setup talk is open.
    setup_state: []const u8 = "done",
};

const WireBudget = struct {
    used: i64 = 0,
    limit: i64 = 0,
};

const WireList = struct {
    revision: i64 = 0,
    active_id: []const u8 = "",
    companions: []const WireCompanion = &.{},
};

/// Replaces the roster with a `companion.list` result object. GUI-only
/// fields (the resolved home workspace) carry over by id and thread.
pub fn applyList(self: *Self, allocator: std.mem.Allocator, result_json: []const u8) !void {
    const parsed = try std.json.parseFromSlice(WireList, allocator, result_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var next: Self = .{ .loaded = true, .revision = parsed.value.revision };
    for (parsed.value.companions) |*wire| {
        if (next.count >= MAX_COMPANIONS) break;
        if (wire.id.len == 0) continue;
        var entry = companionFromWire(wire);
        if (wire.workspace_id.len > 0) {
            entry.home_workspace_id.set(wire.workspace_id);
        } else if (self.indexForId(wire.id)) |previous| {
            const old = &self.entries[previous];
            if (old.thread_id.eql(entry.thread_id.slice())) entry.home_workspace_id = old.home_workspace_id;
        }
        if (std.mem.eql(u8, wire.id, parsed.value.active_id)) next.active_index = next.count;
        next.entries[next.count] = entry;
        next.count += 1;
    }
    self.* = next;
}

/// The `companion` object of a create/update/new_conversation result, for its id.
pub fn companionIdFromResult(allocator: std.mem.Allocator, result_json: []const u8, buffer: []u8) ?[]const u8 {
    const Result = struct { companion: struct { id: []const u8 = "" } = .{} };
    const parsed = std.json.parseFromSlice(Result, allocator, result_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const id = parsed.value.companion.id;
    if (id.len == 0 or id.len > buffer.len) return null;
    @memcpy(buffer[0..id.len], id);
    return buffer[0..id.len];
}

fn companionFromWire(wire: *const WireCompanion) Companion {
    var entry: Companion = .{
        .look = Look.parse(wire.look),
        .shape = Shape.parse(wire.shape),
        .color = Color.parse(wire.color),
        .scope = Scope.parse(wire.scope),
        .autonomy = Autonomy.parse(wire.autonomy),
        .sort_index = wire.sort_index,
        .lead = wire.lead,
        .routines_freely = wire.routines_freely,
        .needs_you = clampCount(wire.needs_you),
        .budget_used = if (wire.budget) |budget| clampCount(budget.used) else 0,
        .budget_limit = if (wire.budget) |budget| clampCount(budget.limit) else 0,
    };
    entry.id.set(wire.id);
    const name = cleanName(wire.name);
    entry.name.set(if (name.len > 0) name else entry.look.label());
    for (wire.scope_workspace_ids) |workspace_id| {
        if (entry.scope_workspace_count >= MAX_SCOPE_WORKSPACES) break;
        if (workspace_id.len == 0) continue;
        entry.scope_workspace_ids[entry.scope_workspace_count].set(workspace_id);
        entry.scope_workspace_count += 1;
    }
    entry.provider.set(wire.provider);
    entry.model.set(wire.model);
    entry.effort.set(wire.effort);
    entry.speed.set(wire.speed);
    entry.setup_pending = std.mem.eql(u8, wire.setup_state, "pending");
    entry.thread_id.set(wire.thread_id);
    entry.orders.set(wire.orders);
    return entry;
}

/// Deletes the pre-v2 roster file. Idempotent; run once per launch.
pub fn deleteLegacyFile(allocator: std.mem.Allocator, pref_path: []const u8) void {
    if (pref_path.len == 0) return;
    const path = std.fs.path.join(allocator, &.{ pref_path, LEGACY_FILE_NAME }) catch return;
    defer allocator.free(path);
    var threaded = std.Io.Threaded.init_single_threaded;
    std.Io.Dir.cwd().deleteFile(threaded.io(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn("could not delete the legacy companion roster: {s}", .{@errorName(err)}),
    };
}

// ---- helpers -------------------------------------------------------------

fn clampCount(value: i64) u32 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u32)));
}

/// Trims whitespace, drops control characters, and clips to capacity on a
/// UTF-8 boundary.
pub fn cleanName(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var end: usize = 0;
    while (end < trimmed.len and trimmed[end] >= 0x20 and trimmed[end] != 0x7f) end += 1;
    return std.mem.trimEnd(u8, utf8Prefix(trimmed[0..end], NAME_CAPACITY), " \t");
}

fn utf8Prefix(value: []const u8, capacity: usize) []const u8 {
    if (value.len <= capacity) return value;
    var end = capacity;
    while (end > 0 and (value[end] & 0xC0) == 0x80) end -= 1;
    return value[0..end];
}

test "companion list applies v2 fields, the active pick, and tolerates unknown values" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    try roster.applyList(allocator,
        \\{"revision":7,"active_id":"cmp_b","future":1,"companions":[
        \\ {"id":"cmp_a","name":"Juniper","look":"cubby","shape":"heart","color":"#0a84ff","scope":"all","autonomy":"careful","thread_id":"t-1","sort_index":0},
        \\ {"id":"cmp_b","name":"  ","look":"dragon","shape":"blobby","color":"#zzzzzz","scope":"selected","scope_workspace_ids":["ws-1","ws-2"],"autonomy":"reckless","provider":"claude","model":"opus","extra":true}
        \\]}
    );
    try std.testing.expect(roster.loaded);
    try std.testing.expectEqual(@as(i64, 7), roster.revision);
    try std.testing.expectEqual(@as(usize, 2), roster.count);
    try std.testing.expectEqual(@as(usize, 1), roster.active_index);
    const first = &roster.entries[0];
    try std.testing.expectEqual(Look.cubby, first.look);
    try std.testing.expectEqual(Shape.heart, first.shape);
    try std.testing.expect(first.color.eql(.{ .hex = .{ 0x0a, 0x84, 0xff } }));
    try std.testing.expectEqual(Autonomy.careful, first.autonomy);
    const second = &roster.entries[1];
    try std.testing.expectEqual(Look.cubby, second.look);
    try std.testing.expectEqual(Shape.cube, second.shape);
    try std.testing.expect(second.color.eql(.auto));
    try std.testing.expectEqual(Autonomy.steady, second.autonomy);
    try std.testing.expectEqual(Scope.selected, second.scope);
    try std.testing.expect(second.scopeIncludes("ws-2"));
    try std.testing.expectEqualStrings("Cubby", second.name.slice());
    try std.testing.expectEqualStrings("opus", second.model.slice());
}

test "companion list takes the daemon workspace, else keeps the resolved home while the thread is unchanged" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    try roster.applyList(allocator, "{\"revision\":1,\"companions\":[{\"id\":\"a\",\"name\":\"A\",\"thread_id\":\"t\",\"workspace_id\":\"verde-companions\"}]}");
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, roster.entries[0].home_workspace_id.slice());
}

test "companion list keeps the resolved home only while the thread is unchanged" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    try roster.applyList(allocator, "{\"revision\":1,\"companions\":[{\"id\":\"a\",\"name\":\"A\",\"thread_id\":\"t\"}]}");
    roster.entries[0].home_workspace_id.set("companions-ws");
    try roster.applyList(allocator, "{\"revision\":2,\"companions\":[{\"id\":\"a\",\"name\":\"B\",\"thread_id\":\"t\"}]}");
    try std.testing.expectEqualStrings("companions-ws", roster.entries[0].home_workspace_id.slice());
    try roster.applyList(allocator, "{\"revision\":3,\"companions\":[{\"id\":\"a\",\"name\":\"B\",\"thread_id\":\"u\"}]}");
    try std.testing.expect(roster.entries[0].home_workspace_id.isEmpty());
}

test "color parses, formats, and falls back to original when theme matching is off" {
    var buffer: [7]u8 = undefined;
    try std.testing.expectEqualStrings("#ff3ea5", Color.parse("#FF3EA5").format(&buffer));
    try std.testing.expectEqualStrings("auto", Color.parse("teal").format(&buffer));
    try std.testing.expect(Color.effective(.auto, false).eql(.original));
    try std.testing.expect(Color.effective(.auto, true).eql(.auto));
    try std.testing.expectEqual(@as(usize, 12), Color.SWATCHES.len);
    try std.testing.expectEqual(Look.cubby, Look.all[0]);
    try std.testing.expectEqualStrings("Pentagon", Shape.house.label());
}

test "result id extraction and the legacy file is deleted idempotently" {
    const allocator = std.testing.allocator;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("cmp_x", companionIdFromResult(allocator, "{\"revision\":3,\"companion\":{\"id\":\"cmp_x\"}}", &buffer).?);
    try std.testing.expect(companionIdFromResult(allocator, "{}", &buffer) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = LEGACY_FILE_NAME, .data = "{}" });
    deleteLegacyFile(allocator, dir_path);
    deleteLegacyFile(allocator, dir_path);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, LEGACY_FILE_NAME, .{}));
}
