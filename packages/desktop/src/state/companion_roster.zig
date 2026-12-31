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
pub const LOCAL_HOST_ID = "local";
pub const DEFAULT_LOCAL_LABEL = "This device";
pub const MAX_COMPANIONS: usize = 8;
pub const MAX_REMOTE_HOSTS: usize = 8;
pub const MAX_UNIFIED_COMPANIONS: usize = 16;
pub const NAME_CAPACITY: usize = 32;
pub const ORDERS_CAPACITY: usize = 1024;
/// Workspaces an "Only selected" companion may reach.
pub const MAX_SCOPE_WORKSPACES: usize = 32;
pub const ID_CAPACITY: usize = 64;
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
    scope_workspace_ids: [MAX_SCOPE_WORKSPACES]Ref = @as([MAX_SCOPE_WORKSPACES]Ref, @splat(.{})),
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
    /// Last activity or update timestamp in milliseconds (for `@`-mention recency ranking).
    last_active_ms: i64 = 0,
    /// R2: the lead companion (at most one), shown with a ★.
    lead: bool = false,
    /// R2: pending needs-you cards for this companion (approvals, routine
    /// proposals, workspace requests, budget warnings).
    needs_you: u32 = 0,
    /// Open questions the host lists apart from `needs_you`.
    questions_open: u32 = 0,
    /// R2 budget: background turns used today and the daily limit (0 = unknown).
    budget_used: u32 = 0,
    budget_limit: u32 = 0,
    /// R2: may create routines without asking (else they are proposals).
    routines_freely: bool = false,
    /// The workspace that holds `thread_id` (the Companions workspace): the
    /// daemon's `workspace_id`, else resolved from the local projection.
    home_workspace_id: Ref = .{},
    /// Stable host identity ("local" for this machine's daemon, or the remote
    /// profile/host id). Combined with `id`, uniquely identifies a companion
    /// even when two companions share an identical display name.
    host_id: Text(ID_CAPACITY) = .{},
    /// Verified canonical daemon `runtime_id` used to deduplicate repeated routes.
    canonical_host_id: Text(ID_CAPACITY) = .{},
    /// Remote runtime profile id for `RuntimeService.beginRpc`; empty when local.
    profile_id: Text(ID_CAPACITY) = .{},
    /// Human-readable home device label ("This device", "Lightning", "SLS").
    host_label: Text(NAME_CAPACITY) = .{},
    is_remote: bool = false,
    host_online: bool = true,

    pub fn appearance(self: *const Companion) Appearance {
        return .{ .look = self.look, .shape = self.shape, .color = self.color };
    }

    pub fn isLocal(self: *const Companion) bool {
        return !self.is_remote;
    }

    pub fn hostIdSlice(self: *const Companion) []const u8 {
        return if (self.host_id.isEmpty()) LOCAL_HOST_ID else self.host_id.slice();
    }

    pub fn hostLabelSlice(self: *const Companion) []const u8 {
        return if (self.host_label.isEmpty()) DEFAULT_LOCAL_LABEL else self.host_label.slice();
    }

    pub fn hasIdentity(self: *const Companion, host_id: []const u8, id: []const u8) bool {
        return std.mem.eql(u8, self.hostIdSlice(), host_id) and self.id.eql(id);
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

/// Lightweight per-remote-host companion metadata (omits 5 KB local scope-id
/// arrays and 1 KB orders so `Roster` stays compact and stack-safe).
pub const RemoteCompanion = struct {
    id: Text(ID_CAPACITY) = .{},
    name: Name = .{},
    look: Look = .cubby,
    shape: Shape = .cube,
    color: Color = .auto,
    scope: Scope = .all,
    autonomy: Autonomy = .steady,
    setup_pending: bool = false,
    thread_id: Ref = .{},
    home_workspace_id: Ref = .{},
    sort_index: i64 = 0,
    last_active_ms: i64 = 0,
    lead: bool = false,
    needs_you: u32 = 0,
    /// Open questions the host lists apart from `needs_you`.
    questions_open: u32 = 0,
    routines_freely: bool = false,

    fn fromWire(wire: *const WireCompanion) RemoteCompanion {
        var out: RemoteCompanion = .{
            .look = Look.parse(wire.look),
            .shape = Shape.parse(wire.shape),
            .color = Color.parse(wire.color),
            .scope = Scope.parse(wire.scope),
            .autonomy = Autonomy.parse(wire.autonomy),
            .setup_pending = std.mem.eql(u8, wire.setup_state, "pending"),
            .sort_index = wire.sort_index,
            .last_active_ms = @max(wire.last_active_ms, wire.updated_at_ms),
            .lead = wire.lead,
            .needs_you = clampCount(wire.needs_you),
            .questions_open = clampCount(wire.questions_open),
            .routines_freely = wire.routines_freely,
        };
        out.id.set(wire.id);
        const name = cleanName(wire.name);
        out.name.set(if (name.len > 0) name else out.look.label());
        out.thread_id.set(wire.thread_id);
        out.home_workspace_id.set(if (wire.workspace_id.len > 0) wire.workspace_id else HOME_WORKSPACE_ID);
        return out;
    }

    fn toCompanion(self: *const RemoteCompanion, slot: *const RemoteHostSlot, canon: []const u8) Companion {
        var entry: Companion = .{
            .id = self.id,
            .name = self.name,
            .look = self.look,
            .shape = self.shape,
            .color = self.color,
            .scope = self.scope,
            .autonomy = self.autonomy,
            .setup_pending = self.setup_pending,
            .thread_id = self.thread_id,
            .home_workspace_id = self.home_workspace_id,
            .sort_index = self.sort_index,
            .last_active_ms = self.last_active_ms,
            .lead = self.lead,
            .needs_you = self.needs_you,
            .questions_open = self.questions_open,
            .routines_freely = self.routines_freely,
            .host_id = slot.host_id,
            .profile_id = slot.profile_id,
            .host_label = slot.host_label,
            .is_remote = true,
            .host_online = slot.online,
        };
        entry.canonical_host_id.set(canon);
        return entry;
    }
};

pub const RemoteHostSlot = struct {
    host_id: Text(ID_CAPACITY) = .{},
    canonical_runtime_id: Text(ID_CAPACITY) = .{},
    profile_id: Text(ID_CAPACITY) = .{},
    host_label: Text(NAME_CAPACITY) = .{},
    online: bool = false,
    revoked: bool = false,
    loaded: bool = false,
    loading: bool = false,
    revision: i64 = 0,
    active_id: Text(ID_CAPACITY) = .{},
    entries: [MAX_COMPANIONS]RemoteCompanion = @as([MAX_COMPANIONS]RemoteCompanion, @splat(.{})),
    count: usize = 0,

    pub fn canonicalId(self: *const RemoteHostSlot) []const u8 {
        return if (!self.canonical_runtime_id.isEmpty()) self.canonical_runtime_id.slice() else self.host_id.slice();
    }
};

pub const SidebarAction = union(enum) {
    open_empty_create,
    open_loading,
    direct_open: usize,
    open_list,
};

/// Unified projected roster across local + authorized connected remote Verde daemons.
entries: [MAX_UNIFIED_COMPANIONS]Companion = @as([MAX_UNIFIED_COMPANIONS]Companion, @splat(.{})),
count: usize = 0,
active_index: usize = 0,
/// True once at least one authorized host's `companion.list` result arrived.
loaded: bool = false,
/// Local daemon's `companions_meta.revision` of the last applied list.
revision: i64 = 0,

/// Local daemon backing slot (merged first in `rebuildUnified`).
local_entries: [MAX_COMPANIONS]Companion = @as([MAX_COMPANIONS]Companion, @splat(.{})),
local_count: usize = 0,
local_active_id: Text(ID_CAPACITY) = .{},
local_runtime_id: Text(ID_CAPACITY) = .{},
local_label: Text(NAME_CAPACITY) = .{},
local_loaded: bool = false,

/// Connected/authorized remote daemon backing slots.
remote_hosts: [MAX_REMOTE_HOSTS]RemoteHostSlot = @as([MAX_REMOTE_HOSTS]RemoteHostSlot, @splat(.{})),
remote_host_count: usize = 0,

pub fn init() Self {
    var self: Self = .{};
    self.local_label.set(DEFAULT_LOCAL_LABEL);
    return self;
}

pub fn items(self: *const Self) []const Companion {
    return self.entries[0..@min(self.count, MAX_UNIFIED_COMPANIONS)];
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
    return self.local_count >= MAX_COMPANIONS;
}

/// True if any host (local or connected remote) has room to create another companion.
pub fn anyHomeCanCreate(self: *const Self) bool {
    var homes: [MAX_REMOTE_HOSTS + 1]CreateHome = undefined;
    const n = self.eligibleCreateHomes(&homes);
    for (homes[0..n]) |*h| {
        if (h.can_create) return true;
    }
    return false;
}

pub fn nameTakenOnHost(self: *const Self, host_id: []const u8, name: []const u8) bool {
    const cleaned = cleanName(name);
    if (cleaned.len == 0) return false;
    for (self.items()) |*entry| {
        if (!std.mem.eql(u8, entry.hostIdSlice(), host_id)) continue;
        if (std.ascii.eqlIgnoreCase(entry.name.slice(), cleaned)) return true;
    }
    return false;
}

/// One eligible or pinned Home machine destination for the desktop New companion flow.
pub const CreateHome = struct {
    host_id: Text(ID_CAPACITY) = .{},
    canonical_host_id: Text(ID_CAPACITY) = .{},
    label: Text(NAME_CAPACITY) = .{},
    is_remote: bool = false,
    online: bool = true,
    loaded: bool = true,
    can_create: bool = true,
    companion_count: usize = 0,
    unavailable_reason: Text(160) = .{},
};

/// Sources local + non-revoked paired remote daemons with stable identity, deduplicating
/// repeated routes to the same canonical `runtime_id`.
pub fn eligibleCreateHomes(self: *const Self, out: *[MAX_REMOTE_HOSTS + 1]CreateHome) usize {
    var n: usize = 0;
    const local_canonical = if (!self.local_runtime_id.isEmpty()) self.local_runtime_id.slice() else LOCAL_HOST_ID;
    const local_label = if (!self.local_label.isEmpty()) self.local_label.slice() else DEFAULT_LOCAL_LABEL;

    var local_home: CreateHome = .{
        .is_remote = false,
        .online = true,
        .loaded = self.loaded,
        .companion_count = self.local_count,
        .can_create = self.local_count < MAX_COMPANIONS,
    };
    local_home.host_id.set(LOCAL_HOST_ID);
    local_home.canonical_host_id.set(local_canonical);
    local_home.label.set(local_label);
    if (self.local_count >= MAX_COMPANIONS) {
        local_home.unavailable_reason.set("Already has 8 companions.");
    }
    out[n] = local_home;
    n += 1;

    var best_slot: [MAX_REMOTE_HOSTS]?usize = @splat(null);
    var canonicals: [MAX_REMOTE_HOSTS][]const u8 = undefined;
    var canon_count: usize = 0;

    for (self.remote_hosts[0..self.remote_host_count], 0..) |*slot, idx| {
        if (slot.revoked or slot.host_id.isEmpty()) continue;
        const canon = slot.canonicalId();
        if (std.mem.eql(u8, canon, local_canonical)) continue;
        var found: ?usize = null;
        for (canonicals[0..canon_count], 0..) |existing, c_idx| {
            if (std.mem.eql(u8, existing, canon)) {
                found = c_idx;
                break;
            }
        }
        if (found) |c_idx| {
            const prev_idx = best_slot[c_idx].?;
            if (remoteRouteRank(slot) > remoteRouteRank(&self.remote_hosts[prev_idx])) {
                best_slot[c_idx] = idx;
            }
        } else if (canon_count < MAX_REMOTE_HOSTS) {
            canonicals[canon_count] = canon;
            best_slot[canon_count] = idx;
            canon_count += 1;
        }
    }

    for (best_slot[0..canon_count]) |maybe_idx| {
        const idx = maybe_idx orelse continue;
        if (n >= out.len) break;
        const slot = &self.remote_hosts[idx];
        var home: CreateHome = .{
            .is_remote = true,
            .online = slot.online,
            .loaded = slot.loaded,
            .companion_count = slot.count,
            .can_create = slot.online and slot.loaded and slot.count < MAX_COMPANIONS,
        };
        home.host_id.set(slot.host_id.slice());
        home.canonical_host_id.set(slot.canonicalId());
        const lbl = if (!slot.host_label.isEmpty()) slot.host_label.slice() else slot.host_id.slice();
        home.label.set(lbl);
        if (!slot.online) {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s} is offline. Reconnect to create a companion here.", .{lbl}) catch "Offline. Reconnect to create a companion here.";
            home.unavailable_reason.set(msg);
        } else if (!slot.loaded) {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Connecting to {s}…", .{lbl}) catch "Connecting…";
            home.unavailable_reason.set(msg);
        } else if (slot.count >= MAX_COMPANIONS) {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s} already has 8 companions.", .{lbl}) catch "Already has 8 companions.";
            home.unavailable_reason.set(msg);
        }
        out[n] = home;
        n += 1;
    }
    return n;
}

/// Resolves the pinned Home machine selection without silently jumping to another host if
/// the chosen destination refreshes, disconnects, or is revoked.
pub fn resolveCreateHome(
    self: *const Self,
    selected_host_id: []const u8,
    selected_host_label: []const u8,
) CreateHome {
    var homes: [MAX_REMOTE_HOSTS + 1]CreateHome = undefined;
    const count = self.eligibleCreateHomes(&homes);
    if (selected_host_id.len > 0) {
        for (homes[0..count]) |home| {
            if (home.host_id.eql(selected_host_id)) return home;
        }
        var pinned: CreateHome = .{
            .is_remote = !std.mem.eql(u8, selected_host_id, LOCAL_HOST_ID),
            .online = false,
            .loaded = false,
            .can_create = false,
        };
        pinned.host_id.set(selected_host_id);
        pinned.canonical_host_id.set(selected_host_id);
        const lbl = if (selected_host_label.len > 0) selected_host_label else selected_host_id;
        pinned.label.set(lbl);
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s} is unavailable. Reconnect or pick another home machine.", .{lbl}) catch "Selected home machine is unavailable.";
        pinned.unavailable_reason.set(msg);
        return pinned;
    }
    for (homes[0..count]) |home| {
        if (home.can_create) return home;
    }
    return homes[0];
}

/// Upserts a companion returned by remote `companion.create` directly into that home's slot
/// and selects it so the UI opens it immediately with its authoritative home label.
pub fn applyRemoteCreatedCompanion(
    self: *Self,
    allocator: std.mem.Allocator,
    profile_id: []const u8,
    result_json: []const u8,
) ?[]const u8 {
    const Envelope = struct { companion: ?WireCompanion = null };
    const parsed = std.json.parseFromSlice(Envelope, allocator, result_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const wire = parsed.value.companion orelse return null;
    const slot = self.findRemoteSlot(profile_id) orelse return null;
    if (slot.revoked) return null;
    const parsed_comp = RemoteCompanion.fromWire(&wire);
    var updated = false;
    for (slot.entries[0..slot.count]) |*existing| {
        if (existing.id.eql(parsed_comp.id.slice())) {
            existing.* = parsed_comp;
            updated = true;
            break;
        }
    }
    if (!updated and slot.count < MAX_COMPANIONS) {
        slot.entries[slot.count] = parsed_comp;
        slot.count += 1;
    }
    slot.loaded = true;
    slot.online = true;
    self.rebuildUnified();
    if (self.indexForIdentity(profile_id, parsed_comp.id.slice())) |idx| {
        _ = self.select(idx);
        return self.entries[idx].id.slice();
    }
    return null;
}

pub fn accessibleCount(self: *const Self) usize {
    var total: usize = 0;
    for (self.items()) |*entry| {
        if (entry.host_online) total += 1;
    }
    return total;
}

pub fn anyHostLoading(self: *const Self) bool {
    if (!self.local_loaded) return true;
    for (self.remote_hosts[0..@min(self.remote_host_count, MAX_REMOTE_HOSTS)]) |*slot| {
        if (!slot.revoked and slot.loading and !slot.loaded) return true;
    }
    return false;
}

pub fn multiHost(self: *const Self) bool {
    var first_host: ?[]const u8 = null;
    for (self.items()) |*entry| {
        const host = if (!entry.canonical_host_id.isEmpty()) entry.canonical_host_id.slice() else entry.hostIdSlice();
        if (first_host) |prev| {
            if (!std.mem.eql(u8, prev, host)) return true;
        } else {
            first_host = host;
        }
    }
    return false;
}

/// Sidebar companion entry rule (counts companions, not devices):
/// - 2+ companions anywhere (including same host): one unified selectable list
/// - 1 accessible companion across hosts: direct open on its authoritative home
/// - 1 offline companion: unified list showing offline state (never wrong-host create)
/// - 0 companions while any authorized host is loading: loading state
/// - 0 companions settled: existing empty/create flow
pub fn sidebarAction(self: *const Self) SidebarAction {
    if (self.count >= 2) return .open_list;
    if (self.count == 1) {
        return if (self.entries[0].host_online) .{ .direct_open = 0 } else .open_list;
    }
    return if (self.anyHostLoading()) .open_loading else .open_empty_create;
}

pub fn indexForIdentity(self: *const Self, host_id: []const u8, id: []const u8) ?usize {
    for (self.items(), 0..) |*entry, index| {
        if (entry.hasIdentity(host_id, id)) return index;
    }
    return null;
}

pub fn indexForId(self: *const Self, id: []const u8) ?usize {
    // Prefer local companion first when unqualified, then any remote match.
    for (self.items(), 0..) |*entry, index| if (entry.isLocal() and entry.id.eql(id)) return index;
    for (self.items(), 0..) |*entry, index| if (entry.id.eql(id)) return index;
    return null;
}

/// Index of the companion that owns this thread, if any.
pub fn indexForThread(self: *const Self, workspace_id: []const u8, thread_id: []const u8) ?usize {
    for (self.items(), 0..) |*entry, index| {
        if (entry.isLocal() and entry.hasThread(workspace_id, thread_id)) return index;
    }
    for (self.items(), 0..) |*entry, index| {
        if (entry.hasThread(workspace_id, thread_id)) return index;
    }
    return null;
}

pub fn indexForHostThread(self: *const Self, host_id: []const u8, workspace_id: []const u8, thread_id: []const u8) ?usize {
    for (self.items(), 0..) |*entry, index| {
        if (std.mem.eql(u8, entry.hostIdSlice(), host_id) and entry.hasThread(workspace_id, thread_id)) return index;
    }
    return null;
}

/// Resolves a companion mention target by optional host token (`runtime_id`,
/// `profile_id`, `host_id`, or `host_label`), `companion_id`, and/or `thread_id`.
pub fn indexForMention(self: *const Self, host: ?[]const u8, companion_id: ?[]const u8, thread_id: []const u8) ?usize {
    const target_host = if (host) |h| (if (h.len > 0) h else null) else null;
    if (target_host) |h| {
        for (self.items(), 0..) |*entry, index| {
            if (!companionMatchesHost(entry, h)) continue;
            if (companion_id) |cid| if (cid.len > 0 and entry.id.eql(cid)) return index;
            if (thread_id.len > 0 and entry.thread_id.eql(thread_id)) return index;
        }
        return null;
    }
    // Unqualified mention: prefer local companion first, then any match.
    for (self.items(), 0..) |*entry, index| {
        if (!entry.isLocal()) continue;
        if (companion_id) |cid| if (cid.len > 0 and entry.id.eql(cid)) return index;
        if (thread_id.len > 0 and entry.thread_id.eql(thread_id)) return index;
    }
    for (self.items(), 0..) |*entry, index| {
        if (companion_id) |cid| if (cid.len > 0 and entry.id.eql(cid)) return index;
        if (thread_id.len > 0 and entry.thread_id.eql(thread_id)) return index;
    }
    return null;
}

fn companionMatchesHost(entry: *const Companion, host: []const u8) bool {
    if (!entry.canonical_host_id.isEmpty() and std.mem.eql(u8, entry.canonical_host_id.slice(), host)) return true;
    if (std.mem.eql(u8, entry.hostIdSlice(), host)) return true;
    if (!entry.profile_id.isEmpty() and std.mem.eql(u8, entry.profile_id.slice(), host)) return true;
    if (!entry.host_label.isEmpty() and std.ascii.eqlIgnoreCase(entry.host_label.slice(), host)) return true;
    return false;
}

pub fn setLocalIdentity(self: *Self, runtime_id: []const u8, label: []const u8) void {
    var changed = false;
    if (runtime_id.len > 0 and !self.local_runtime_id.eql(runtime_id)) {
        self.local_runtime_id.set(runtime_id);
        changed = true;
    }
    const clean_label = if (label.len > 0) label else DEFAULT_LOCAL_LABEL;
    if (!self.local_label.eql(clean_label)) {
        self.local_label.set(clean_label);
        changed = true;
    }
    if (changed) self.rebuildUnified();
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

/// Case-insensitive uniqueness check within the same home daemon (different
/// daemons may legitimately have identically named companions).
pub fn nameTaken(self: *const Self, name: []const u8, skip_index: ?usize) bool {
    const target_host: []const u8 = if (skip_index) |idx|
        (if (idx < self.count) self.entries[idx].hostIdSlice() else LOCAL_HOST_ID)
    else
        LOCAL_HOST_ID;
    for (self.items(), 0..) |*entry, index| {
        if (skip_index != null and skip_index.? == index) continue;
        if (!std.mem.eql(u8, entry.hostIdSlice(), target_host)) continue;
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
    updated_at_ms: i64 = 0,
    last_active_ms: i64 = 0,
    lead: bool = false,
    routines_freely: bool = false,
    needs_you: i64 = 0,
    questions_open: i64 = 0,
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

/// Replaces the local host's roster with a `companion.list` result object and
/// rebuilds the unified multi-host projection. GUI-only fields (the resolved
/// home workspace) carry over by id and thread.
pub fn applyList(self: *Self, allocator: std.mem.Allocator, result_json: []const u8) !void {
    const parsed = try std.json.parseFromSlice(WireList, allocator, result_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var next_entries: [MAX_COMPANIONS]Companion = @as([MAX_COMPANIONS]Companion, @splat(.{}));
    var next_count: usize = 0;
    for (parsed.value.companions) |*wire| {
        if (next_count >= MAX_COMPANIONS) break;
        if (wire.id.len == 0) continue;
        var entry = companionFromWire(wire);
        if (wire.workspace_id.len > 0) {
            entry.home_workspace_id.set(wire.workspace_id);
        } else {
            for (self.local_entries[0..@min(self.local_count, MAX_COMPANIONS)]) |*old| {
                if (old.id.eql(wire.id) and old.thread_id.eql(entry.thread_id.slice())) {
                    entry.home_workspace_id = old.home_workspace_id;
                    break;
                }
            }
            if (entry.home_workspace_id.isEmpty()) {
                if (self.indexForIdentity(LOCAL_HOST_ID, wire.id)) |previous| {
                    const old = &self.entries[previous];
                    if (old.thread_id.eql(entry.thread_id.slice())) entry.home_workspace_id = old.home_workspace_id;
                }
            }
        }
        next_entries[next_count] = entry;
        next_count += 1;
    }
    self.local_entries = next_entries;
    self.local_count = next_count;
    self.local_loaded = true;
    self.revision = parsed.value.revision;
    self.local_active_id.set(parsed.value.active_id);
    if (self.local_label.isEmpty()) self.local_label.set(DEFAULT_LOCAL_LABEL);
    // Keep this window's selected companion stable across background list
    // refreshes (another device's `companion.set_active` must not hijack the
    // active header/top button/target); `rebuildUnified` adopts
    // `local_active_id` on initial load or if the selected companion vanished.
    self.rebuildUnified();
}

/// Applies a connected remote daemon's `companion.list` result and rebuilds the
/// unified roster. Keeps companion data on its authoritative home daemon.
pub fn applyRemoteHostList(
    self: *Self,
    allocator: std.mem.Allocator,
    profile_id: []const u8,
    runtime_id: []const u8,
    host_label: []const u8,
    online: bool,
    result_json: []const u8,
) !void {
    if (profile_id.len == 0) return;
    const parsed = try std.json.parseFromSlice(WireList, allocator, result_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const slot = self.ensureRemoteSlot(profile_id) orelse return;
    slot.host_id.set(profile_id);
    slot.profile_id.set(profile_id);
    slot.canonical_runtime_id.set(if (runtime_id.len > 0) runtime_id else profile_id);
    slot.host_label.set(if (host_label.len > 0) host_label else profile_id);
    slot.online = online;
    slot.revoked = false;
    slot.loaded = true;
    slot.loading = false;
    slot.revision = parsed.value.revision;
    slot.active_id.set(parsed.value.active_id);
    slot.count = 0;
    for (parsed.value.companions) |*wire| {
        if (slot.count >= MAX_COMPANIONS) break;
        if (wire.id.len == 0) continue;
        slot.entries[slot.count] = RemoteCompanion.fromWire(wire);
        slot.count += 1;
    }
    self.rebuildUnified();
}

pub fn setRemoteHostLoading(self: *Self, profile_id: []const u8, runtime_id: []const u8, host_label: []const u8) void {
    if (profile_id.len == 0) return;
    const slot = self.ensureRemoteSlot(profile_id) orelse return;
    slot.host_id.set(profile_id);
    slot.profile_id.set(profile_id);
    if (runtime_id.len > 0) slot.canonical_runtime_id.set(runtime_id);
    slot.host_label.set(if (host_label.len > 0) host_label else profile_id);
    slot.revoked = false;
    slot.loading = !slot.loaded;
    self.rebuildUnified();
}

pub fn setRemoteHostAvailability(self: *Self, profile_id: []const u8, online: bool) void {
    const slot = self.findRemoteSlot(profile_id) orelse return;
    if (slot.online == online and (!online or !slot.loading)) return;
    slot.online = online;
    if (!online) slot.loading = false;
    self.rebuildUnified();
}

/// Revocation / sign-out / removal immediately purges all cached companions
/// for `profile_id` so the UI never exposes stale companion access.
pub fn revokeRemoteHost(self: *Self, profile_id: []const u8) void {
    var i: usize = 0;
    var removed = false;
    while (i < self.remote_host_count) {
        if (self.remote_hosts[i].profile_id.eql(profile_id) or self.remote_hosts[i].host_id.eql(profile_id)) {
            self.remote_hosts[i] = .{};
            var j = i;
            while (j + 1 < self.remote_host_count) : (j += 1) {
                self.remote_hosts[j] = self.remote_hosts[j + 1];
            }
            self.remote_host_count -= 1;
            self.remote_hosts[self.remote_host_count] = .{};
            removed = true;
        } else {
            i += 1;
        }
    }
    if (removed) self.rebuildUnified();
}

fn findRemoteSlot(self: *Self, profile_id: []const u8) ?*RemoteHostSlot {
    for (self.remote_hosts[0..@min(self.remote_host_count, MAX_REMOTE_HOSTS)]) |*slot| {
        if (slot.profile_id.eql(profile_id) or slot.host_id.eql(profile_id)) return slot;
    }
    return null;
}

fn ensureRemoteSlot(self: *Self, profile_id: []const u8) ?*RemoteHostSlot {
    if (self.findRemoteSlot(profile_id)) |slot| return slot;
    if (self.remote_host_count >= MAX_REMOTE_HOSTS) return null;
    const slot = &self.remote_hosts[self.remote_host_count];
    slot.* = .{};
    self.remote_host_count += 1;
    return slot;
}

fn remoteRouteRank(slot: *const RemoteHostSlot) u8 {
    var score: u8 = 0;
    if (slot.online) score += 4;
    if (slot.loaded) score += 2;
    if (slot.count > 0) score += 1;
    return score;
}

/// Projects local + non-revoked remote companion slots into `self.entries`,
/// deduplicating repeated routes to the same canonical `runtime_id` (preferring
/// local > online > loaded > first-seen) while preserving identical names across
/// distinct daemons or on the same daemon.
pub fn rebuildUnified(self: *Self) void {
    var prev_host: Text(ID_CAPACITY) = .{};
    var prev_id: Text(ID_CAPACITY) = .{};
    var had_prev = false;
    if (self.activeConst()) |cur| {
        prev_host.set(cur.hostIdSlice());
        prev_id = cur.id;
        had_prev = !cur.id.isEmpty();
    }

    var next_count: usize = 0;

    const local_canonical = if (!self.local_runtime_id.isEmpty()) self.local_runtime_id.slice() else LOCAL_HOST_ID;
    const local_label = if (!self.local_label.isEmpty()) self.local_label.slice() else DEFAULT_LOCAL_LABEL;

    // 1. Local companions first (source is `self.local_entries`, destination is `self.entries` — zero stack copy).
    for (self.local_entries[0..@min(self.local_count, MAX_COMPANIONS)]) |raw| {
        if (next_count >= MAX_UNIFIED_COMPANIONS) break;
        self.entries[next_count] = raw;
        self.entries[next_count].host_id.set(LOCAL_HOST_ID);
        self.entries[next_count].canonical_host_id.set(local_canonical);
        self.entries[next_count].profile_id.set("");
        self.entries[next_count].host_label.set(local_label);
        self.entries[next_count].is_remote = false;
        self.entries[next_count].host_online = true;
        next_count += 1;
    }

    // 2. Deduplicate remote host slots by canonical runtime_id (skip any route
    // pointing to the local daemon, and among duplicate remote routes pick the
    // best-ranked online/loaded route).
    const rcount = @min(self.remote_host_count, MAX_REMOTE_HOSTS);
    var best_for_slot = @as([MAX_REMOTE_HOSTS]bool, @splat(false));
    for (0..rcount) |i| {
        const slot = &self.remote_hosts[i];
        if (slot.revoked or !slot.loaded) continue;
        const canon = slot.canonicalId();
        if (!self.local_runtime_id.isEmpty() and std.mem.eql(u8, canon, self.local_runtime_id.slice())) continue;
        var dominated = false;
        for (0..rcount) |j| {
            if (i == j) continue;
            const other = &self.remote_hosts[j];
            if (other.revoked or !other.loaded) continue;
            if (!std.mem.eql(u8, canon, other.canonicalId())) continue;
            const rank_i = remoteRouteRank(slot);
            const rank_j = remoteRouteRank(other);
            if (rank_j > rank_i or (rank_j == rank_i and j < i)) {
                dominated = true;
                break;
            }
        }
        best_for_slot[i] = !dominated;
    }

    var any_loaded = self.local_loaded;
    for (0..rcount) |i| {
        if (!best_for_slot[i]) continue;
        const slot = &self.remote_hosts[i];
        any_loaded = true;
        const canon = slot.canonicalId();
        for (slot.entries[0..@min(slot.count, MAX_COMPANIONS)]) |*raw| {
            if (next_count >= MAX_UNIFIED_COMPANIONS) break;
            var duplicate = false;
            for (self.entries[0..next_count]) |*existing| {
                if (std.mem.eql(u8, existing.canonical_host_id.slice(), canon) and existing.id.eql(raw.id.slice())) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            self.entries[next_count] = raw.toCompanion(slot, canon);
            next_count += 1;
        }
    }

    self.count = next_count;
    self.loaded = any_loaded;

    // Preserve active selection by stable (host_id, companion_id) identity.
    self.active_index = 0;
    if (had_prev) {
        if (self.indexForIdentity(prev_host.slice(), prev_id.slice())) |idx| {
            self.active_index = idx;
            return;
        }
    }
    if (!self.local_active_id.isEmpty()) {
        if (self.indexForIdentity(LOCAL_HOST_ID, self.local_active_id.slice())) |idx| {
            self.active_index = idx;
            return;
        }
    }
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
        .last_active_ms = @max(wire.last_active_ms, wire.updated_at_ms),
        .lead = wire.lead,
        .routines_freely = wire.routines_freely,
        .needs_you = clampCount(wire.needs_you),
        .questions_open = clampCount(wire.questions_open),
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

/// What a daemon's refusal of a companion change means, for known codes.
pub fn errorText(code: []const u8) ?[]const u8 {
    const messages = [_]struct { code: []const u8, text: []const u8 }{
        .{ .code = "invalid_name", .text = "Names need 1 to 32 characters." },
        .{ .code = "duplicate_name", .text = "Another companion already uses that name." },
        .{ .code = "too_many_companions", .text = "You already have eight companions." },
        .{ .code = "invalid_look", .text = "This Verde doesn't know that look yet." },
        .{ .code = "invalid_shape", .text = "This Verde doesn't know that shape yet." },
        .{ .code = "invalid_color", .text = "That color isn't valid." },
        .{ .code = "invalid_scope", .text = "Pick at least one workspace, or choose All workspaces." },
        .{ .code = "not_found", .text = "That companion no longer exists." },
        .{ .code = "stale_revision", .text = "Another device changed this companion first. Try again." },
        .{ .code = "companion_busy", .text = "Wait for the companion's current turn to finish first." },
        .{ .code = "invalid_params", .text = "The daemon couldn't use that value." },
        .{ .code = "memory_conflict", .text = "The file changed since you started editing." },
    };
    for (messages) |entry| if (std.mem.eql(u8, entry.code, code)) return entry.text;
    return null;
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

    // Subsequent background list refreshes with a different daemon active_id
    // must keep this window's selected companion instead of hijacking it.
    try std.testing.expect(roster.select(0));
    try std.testing.expectEqualStrings("cmp_a", roster.activeConst().?.id.slice());
    try roster.applyList(allocator,
        \\{"revision":8,"active_id":"cmp_b","companions":[
        \\ {"id":"cmp_a","name":"Juniper","thread_id":"t-1","workspace_id":"verde-companions"},
        \\ {"id":"cmp_b","name":"Moss","thread_id":"t-2","workspace_id":"verde-companions"}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 0), roster.active_index);
    try std.testing.expectEqualStrings("cmp_a", roster.activeConst().?.id.slice());

    // Deleting the selected companion cleanly falls back to daemon active_id.
    try roster.applyList(allocator,
        \\{"revision":9,"active_id":"cmp_b","companions":[
        \\ {"id":"cmp_b","name":"Moss","thread_id":"t-2","workspace_id":"verde-companions"}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 0), roster.active_index);
    try std.testing.expectEqualStrings("cmp_b", roster.activeConst().?.id.slice());
}

test "companion list takes the daemon workspace, else keeps the resolved home while the thread is unchanged" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    try roster.applyList(allocator, "{\"revision\":1,\"companions\":[{\"id\":\"a\",\"name\":\"A\",\"thread_id\":\"t\",\"workspace_id\":\"verde-companions\"}]}");
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, roster.entries[0].home_workspace_id.slice());

    roster = Self.init();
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

test "unified multi-host roster: 0/1/2+ sidebar actions, duplicate names, route dedupe, offline and revocation" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    roster.setLocalIdentity("rt-local", "This Mac");

    // Local loading -> open_loading before settled.
    try std.testing.expectEqual(SidebarAction.open_loading, roster.sidebarAction());

    // 0 companions settled across local + remote -> open_empty_create.
    try roster.applyList(allocator, "{\"revision\":1,\"companions\":[]}");
    try roster.applyRemoteHostList(allocator, "prof-lightning", "rt-lightning", "Lightning", true, "{\"revision\":1,\"companions\":[]}");
    try std.testing.expectEqual(@as(usize, 0), roster.count);
    try std.testing.expectEqual(SidebarAction.open_empty_create, roster.sidebarAction());

    // 1 accessible companion on remote host when local has 0 -> direct_open(0)!
    try roster.applyRemoteHostList(allocator, "prof-lightning", "rt-lightning", "Lightning", true,
        \\{"revision":2,"active_id":"cmp_j","companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-l","workspace_id":"verde-companions","lead":true}]}
    );
    try std.testing.expectEqual(@as(usize, 1), roster.count);
    try std.testing.expectEqual(@as(usize, 1), roster.accessibleCount());
    try std.testing.expectEqual(SidebarAction{ .direct_open = 0 }, roster.sidebarAction());
    try std.testing.expectEqualStrings("Lightning", roster.entries[0].hostLabelSlice());
    try std.testing.expect(roster.entries[0].is_remote);

    // Identical name "Juniper" added on local host + duplicate route to Lightning -> 2 entries (route deduped!).
    try roster.applyList(allocator,
        \\{"revision":2,"active_id":"cmp_j","companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-local","workspace_id":"verde-companions"}]}
    );
    // Repeated offline route pointing to rt-lightning must dedupe against online prof-lightning.
    try roster.applyRemoteHostList(allocator, "prof-lightning-lan", "rt-lightning", "Lightning LAN", false,
        \\{"revision":2,"companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-l","workspace_id":"verde-companions"}]}
    );
    // Repeated route pointing to local daemon's runtime_id must also dedupe against local.
    try roster.applyRemoteHostList(allocator, "prof-loopback", "rt-local", "Loopback", true,
        \\{"revision":2,"companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-local","workspace_id":"verde-companions"}]}
    );
    try std.testing.expectEqual(@as(usize, 2), roster.count);
    try std.testing.expectEqual(SidebarAction.open_list, roster.sidebarAction());
    try std.testing.expect(roster.multiHost());
    const local_idx = roster.indexForIdentity(LOCAL_HOST_ID, "cmp_j").?;
    const remote_idx = roster.indexForIdentity("prof-lightning", "cmp_j").?;
    try std.testing.expect(local_idx != remote_idx);
    try std.testing.expectEqualStrings("This Mac", roster.entries[local_idx].hostLabelSlice());
    try std.testing.expectEqualStrings("Lightning", roster.entries[remote_idx].hostLabelSlice());

    // Remote Juniper was already active before local Juniper arrived, so rebuildUnified preserved it;
    // explicitly switch to local Juniper and back to remote Juniper, then verify local rename preserves remote selection.
    try std.testing.expect(roster.activeConst().?.hasIdentity("prof-lightning", "cmp_j"));
    try std.testing.expect(roster.select(local_idx));
    try std.testing.expect(roster.activeConst().?.hasIdentity(LOCAL_HOST_ID, "cmp_j"));
    try std.testing.expect(roster.select(remote_idx));
    try roster.applyList(allocator,
        \\{"revision":3,"active_id":"cmp_j","companions":[{"id":"cmp_j","name":"Juniper Local","thread_id":"th-local","workspace_id":"verde-companions"}]}
    );
    try std.testing.expect(roster.activeConst().?.hasIdentity("prof-lightning", "cmp_j"));

    // Mark remote offline -> availability reflects offline without dropping or wrong-host fallback.
    roster.setRemoteHostAvailability("prof-lightning", false);
    try std.testing.expectEqual(@as(usize, 1), roster.accessibleCount());
    try std.testing.expect(!roster.entries[roster.indexForIdentity("prof-lightning", "cmp_j").?].host_online);

    // Revoke remote host -> immediately purged (0 stale access) and remaining single local companion opens directly!
    roster.revokeRemoteHost("prof-lightning");
    roster.revokeRemoteHost("prof-lightning-lan");
    try std.testing.expect(roster.indexForIdentity("prof-lightning", "cmp_j") == null);
    try std.testing.expectEqual(@as(usize, 1), roster.count);
    try std.testing.expectEqual(SidebarAction{ .direct_open = 0 }, roster.sidebarAction());
}

test "companion roster parses last_active_ms from updated_at_ms and resolves cross-host mentions" {
    const allocator = std.testing.allocator;
    var roster = Self.init();
    roster.setLocalIdentity("rt-local", "This Mac");
    try roster.applyList(allocator,
        \\{"revision":1,"companions":[{"id":"cmp_1","name":"Moss","thread_id":"ct_local","workspace_id":"verde-companions","updated_at_ms":1700000100000}]}
    );
    try roster.applyRemoteHostList(allocator, "prof-mac", "rt-mac", "Mac mini", true,
        \\{"revision":1,"companions":[{"id":"cmp_2","name":"Juniper","thread_id":"ct_remote","workspace_id":"verde-companions","updated_at_ms":1700000500000}]}
    );

    const local_idx = roster.indexForMention(null, "cmp_1", "ct_local").?;
    const remote_idx = roster.indexForMention("rt-mac", "cmp_2", "ct_remote").?;
    try std.testing.expectEqual(@as(i64, 1700000100000), roster.entries[local_idx].last_active_ms);
    try std.testing.expectEqual(@as(i64, 1700000500000), roster.entries[remote_idx].last_active_ms);
    try std.testing.expectEqual(remote_idx, roster.indexForMention("Mac mini", "cmp_2", "").?);
    try std.testing.expect(roster.indexForMention("unknown-host", "cmp_2", "") == null);
}
