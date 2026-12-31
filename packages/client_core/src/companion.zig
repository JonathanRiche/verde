//! Machine-wide Companions (v2) for the `companion` selector. The daemon owns
//! the companions (`companion.list/create/update/delete/set_active`, one row
//! each in its state database) and appends the companion persona to turns on
//! its thread, so the platform only reads and edits them here and talks through
//! the ordinary chat engine. Every mutation is validated locally with the
//! daemon's rules (forms get immediate errors) and maps 1:1 to one RPC. The
//! daemon publishes the `companions` change topic on every mutation; the sync
//! feed calls `topicChanged` and a loaded list is re-read (live sync).
//! The crew is a companion thread's orchestration links (`chat.links.list`).
//! Sans-IO: every step is an owned `/api/rpc` call.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const chat = @import("chat.zig");
const chat_index = @import("chat_index.zig");
const clone = @import("state_clone.zig");
const add = @import("chat_catalogs.zig").append;
/// R2 side panels (activity, memory, needs-you, crew index) and their actions.
pub const panels = @import("companion_panels.zig");
/// R9 standing rules and commitments of the open companion.
pub const rules = @import("companion_rules.zig");
pub const delegations = @import("companion_delegations.zig");
pub const changes = @import("companion_changes.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

/// Daemon limits (Companions v2 contract §2); enforced before a write.
pub const MAX_COMPANIONS = 8;
pub const MAX_NAME_BYTES = 32;
pub const MAX_ORDERS_BYTES = 1024;
pub const MAX_SCOPE_WORKSPACES = 256;
pub const MAX_LINKS = 256;
/// Concurrent create/update/delete/set_active calls; more fail with `busy`.
pub const MAX_OPS = 8;
/// `companion_transcript_save` bounds: messages per event and bytes per body.
pub const MAX_TRANSCRIPT_MESSAGES = 200;
pub const MAX_TRANSCRIPT_BODY = 8192;
const MAX_TRANSCRIPT_REF = 128;
const MAX_SAVE_JOBS = 8;
const MAX_REF_BYTES = 160;
const MAX_PROVIDER_BYTES = 24;

/// Avatar look, in picker order. Cubby is first and the default.
pub const Look = enum { cubby, sprout, moss, wren, cap, bloom, bolt, leo, pup };
/// Cubby's silhouette, in picker order (only meaningful when look = cubby).
pub const Shape = enum { cube, circle, blob, square, sparkle, clover, heart, flower, drop, pill, triangle, house, cog, hexagon };
/// `all` includes workspaces created later; `selected` uses `scope_workspace_ids`.
pub const Scope = enum { all, selected };
pub const Autonomy = enum { careful, steady, autonomous };
/// The theme role a `#rrggbb` color pins for a look.
pub const KeyRole = enum { accent, warning, danger };

pub const DEFAULT_LOOK: Look = .cubby;
pub const DEFAULT_SHAPE: Shape = .cube;
pub const DEFAULT_COLOR = "auto";
pub const DEFAULT_SCOPE: Scope = .all;
pub const DEFAULT_AUTONOMY: Autonomy = .steady;

/// One companion as the daemon returns it (contract §4). Unknown enum values
/// from a newer peer read as the defaults; `color` is `auto`, `original` or a
/// lowercase `#rrggbb` (anything else reads as `auto`). `workspace_id` is the
/// Companions workspace holding `thread_id` (`verde-companions` on current
/// daemons; older ones fall back to the synced thread's, else empty).
pub const Companion = struct {
    id: []const u8,
    name: []const u8 = "",
    look: Look = DEFAULT_LOOK,
    shape: Shape = DEFAULT_SHAPE,
    color: []const u8 = DEFAULT_COLOR,
    scope: Scope = DEFAULT_SCOPE,
    scope_workspace_ids: []const []const u8 = &.{},
    autonomy: Autonomy = DEFAULT_AUTONOMY,
    provider: []const u8 = "",
    model: []const u8 = "",
    thread_id: []const u8 = "",
    workspace_id: []const u8 = "",
    orders: []const u8 = "",
    sort_index: i64 = 0,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    /// R2: at most one lead (★); setting it clears the others.
    lead: bool = false,
    /// R2: pending approvals, routine proposals and workspace requests.
    needs_you: i64 = 0,
    /// Open questions for the human, besides `needs_you`; 0 on a host that doesn't count them.
    questions_open: i64 = 0,
    /// R2: "may create routines freely" (proposals skip the needs-you card).
    routines_freely: bool = false,
    /// R3: reasoning effort and speed (`off`/`on`, as in `composer_select`) for the brain; "" = the harness default.
    effort: []const u8 = "",
    speed: []const u8 = "",
    /// R5: `pending` while first-run onboarding runs ("Setting up · <Name> is getting to know you").
    setup_state: SetupState = .done,
};
/// R5 onboarding state; unknown values read as `done`.
pub const SetupState = enum { pending, done };
/// The latest `companion_brain_switch`: `pending` until the daemon answers, then `briefing`
/// (the outgoing brain writes a handoff brief) or `switched`, or `failed` with `error_code`.
/// `from`/`to` are the daemon's brain labels ("Claude · opus").
pub const BrainSwitch = struct {
    intent_id: []const u8,
    status: []const u8 = "pending",
    error_code: ?[]const u8 = null,
    from: []const u8 = "",
    to: []const u8 = "",
};
/// The latest successful `companion_create`, so the platform can open the new companion.
pub const Created = struct {
    intent_id: []const u8,
    companion_id: []const u8,
};
/// The remote runtime owning a linked chat.
pub const LinkHost = struct {
    runtime_id: []const u8 = "",
    label: []const u8 = "",
};

/// Avatar ring state for a companion's active crew.
pub const AvatarRing = enum { none, working, needs_you };
/// Aggregated crew counts, ring state, and display label for a companion.
pub const CrewSummary = struct {
    working_count: u32 = 0,
    needs_you_count: u32 = 0,
    blocked_count: u32 = 0,
    done_count: u32 = 0,
    active_count: u32 = 0,
    avatar_ring: AvatarRing = .none,
    label: []const u8 = "",
};

/// One delegated chat of the companion thread; `workspace_id` is the child's.
pub const Link = struct {
    host: ?LinkHost = null,
    turn_id: ?[]const u8 = null,
    link_id: []const u8 = "",
    workspace_id: []const u8 = "",
    parent_workspace_id: []const u8 = "",
    local_thread_id: []const u8 = "",
    title: []const u8 = "",
    provider: []const u8 = "",
    status: []const u8 = "idle",
    status_label: []const u8 = "",
    needs_you: bool = false,
    summary: []const u8 = "",
    started_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    hidden: bool = false,
};
pub const Crew = struct {
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    links: []const Link = &.{},
    summary: CrewSummary = .{},
    loaded: bool = false,
    loading: bool = false,
    @"error": ?h.LocalError = null,
};
/// `revision` is `companions_meta.revision` (0 before a list). `companions` is
/// sorted by `sort_index`. `busy_ids` are companions with a mutation in flight.
/// `supported` turns false when the host predates the v2 RPCs.
pub const View = struct {
    loaded: bool = false,
    loading: bool = false,
    saving: bool = false,
    supported: bool = true,
    can_edit: bool = false,
    revision: i64 = 0,
    active_id: []const u8 = "",
    companions: []const Companion = &.{},
    busy_ids: []const []const u8 = &.{},
    last_created: ?Created = null,
    crew: Crew,
    brain_switch: ?BrainSwitch = null,
    @"error": ?h.LocalError = null,
};

/// Static picker data for the `companion_catalog` selector, so every client
/// shows the same order, labels and key-color roles.
pub const LookInfo = struct { id: Look, label: []const u8, key_role: KeyRole };
pub const ShapeInfo = struct { id: Shape, label: []const u8 };
pub const Catalog = struct {
    looks: []const LookInfo,
    shapes: []const ShapeInfo,
    autonomy: []const Autonomy,
    default_look: Look = DEFAULT_LOOK,
    default_shape: Shape = DEFAULT_SHAPE,
    default_color: []const u8 = DEFAULT_COLOR,
    default_scope: Scope = DEFAULT_SCOPE,
    default_autonomy: Autonomy = DEFAULT_AUTONOMY,
    max_companions: u32 = MAX_COMPANIONS,
    max_name_bytes: u32 = MAX_NAME_BYTES,
    max_orders_bytes: u32 = MAX_ORDERS_BYTES,
};
pub const catalog: Catalog = .{
    .looks = &.{
        .{ .id = .cubby, .label = "Cubby", .key_role = keyRole(.cubby) },
        .{ .id = .sprout, .label = "Sprout", .key_role = keyRole(.sprout) },
        .{ .id = .moss, .label = "Moss", .key_role = keyRole(.moss) },
        .{ .id = .wren, .label = "Wren", .key_role = keyRole(.wren) },
        .{ .id = .cap, .label = "Cap", .key_role = keyRole(.cap) },
        .{ .id = .bloom, .label = "Bloom", .key_role = keyRole(.bloom) },
        .{ .id = .bolt, .label = "Bolt", .key_role = keyRole(.bolt) },
        .{ .id = .leo, .label = "Leo", .key_role = keyRole(.leo) },
        .{ .id = .pup, .label = "Pup", .key_role = keyRole(.pup) },
    },
    .shapes = &.{
        .{ .id = .cube, .label = "Cube" },         .{ .id = .circle, .label = "Circle" },
        .{ .id = .blob, .label = "Blob" },         .{ .id = .square, .label = "Square" },
        .{ .id = .sparkle, .label = "Sparkle" },   .{ .id = .clover, .label = "Clover" },
        .{ .id = .heart, .label = "Heart" },       .{ .id = .flower, .label = "Flower" },
        .{ .id = .drop, .label = "Drop" },         .{ .id = .pill, .label = "Pill" },
        .{ .id = .triangle, .label = "Triangle" }, .{ .id = .house, .label = "Pentagon" },
        .{ .id = .cog, .label = "Cog" },           .{ .id = .hexagon, .label = "Hexagon" },
    },
    .autonomy = &.{ .careful, .steady, .autonomous },
};

/// One saved line of a live voice session; `key` is stable per line within the session.
pub const TranscriptMessage = struct {
    key: []const u8,
    role: []const u8,
    author: []const u8 = "",
    body: []const u8,
    created_at_ms: i64 = 0,
};
/// A queued `companion_transcript_save`, appended one message at a time.
const SaveJob = struct {
    intent_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    session_id: []const u8,
    messages: []const TranscriptMessage,
    index: usize = 0,
    rpc_id: ?u64 = null,
    registering: bool = false,
};
pub const Op = struct {
    rpc_id: u64,
    intent_id: []const u8,
    /// The intent tag.
    kind: []const u8,
    companion_id: []const u8 = "",
};

pub const State = struct {
    saves: []const SaveJob = &.{},
    view: View = .{ .crew = .{} },
    list_id: ?u64 = null,
    list_intent: []const u8 = "",
    /// A `companions` change (or failed write) arrived: re-read the list once
    /// none is in flight, if the platform has loaded it.
    dirty: bool = false,
    ops: []const Op = &.{},
    crew_id: ?u64 = null,
    crew_intent: []const u8 = "",
    /// A `companions` change arrived: re-read a loaded crew too.
    crew_dirty: bool = false,
    /// Last active companion thread for which crew was auto-loaded.
    crew_auto_workspace: []const u8 = "",
    crew_auto_thread: []const u8 = "",
    /// Deadline until which one `companions` journal bounce from our own
    /// `companion_set_active` skips invalidating panels/rules/crew.
    set_active_echo_until_ms: i64 = 0,
    brain_id: ?u64 = null,
    /// The switch's companion and target provider, to notice when it has taken effect.
    brain_companion: []const u8 = "",
    brain_provider: []const u8 = "",
    /// New conversations that wait until the old one's switch to Supervised is saved: they start
    /// with the level the host has.
    fresh: []const Fresh = &.{},
    panels: panels.State = .{},
    rules: rules.State = .{},
    delegations: delegations.State = .{},
    changes: changes.State = .{},
};

const tags = [_][]const u8{ "companion_refresh", "companion_create", "companion_update", "companion_delete", "companion_set_active", "companion_new_conversation", "companion_crew_refresh", "companion_transcript_save", "companion_brain_switch" };
pub const read: rpc.Options = .{ .mutation = false, .intent_id = "@companion" };
pub const write: rpc.Options = .{ .intent_id = "@companion" };

/// `companion_create` fields; enum-like values are strings so a bad one gets
/// the contract's error code rather than a decode failure.
pub const Create = struct {
    name: []const u8,
    look: ?[]const u8 = null,
    shape: ?[]const u8 = null,
    color: ?[]const u8 = null,
    autonomy: ?[]const u8 = null,
    /// Required and non-empty (Revision R1): a companion always has its own brain.
    provider: []const u8,
    model: []const u8,
    orders: ?[]const u8 = null,
    /// R3: "" = the harness default.
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
};
/// `companion_update` fields; absent fields are left unchanged. `revision`
/// makes the write conditional (`stale_revision` when another write landed).
pub const Update = struct {
    id: []const u8,
    revision: ?i64 = null,
    name: ?[]const u8 = null,
    look: ?[]const u8 = null,
    shape: ?[]const u8 = null,
    color: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    scope_workspace_ids: ?[]const []const u8 = null,
    autonomy: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    orders: ?[]const u8 = null,
    sort_index: ?i64 = null,
    /// R2: `true` makes it the only lead; `false` clears it.
    lead: ?bool = null,
    /// R2: let the companion create routines without a proposal card.
    routines_freely: ?bool = null,
    /// R3: "" = the harness default.
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
};
const Id = struct { id: []const u8 };
const Fresh = struct { intent_id: []const u8, id: []const u8, thread_id: []const u8, at_ms: i64 };
/// The apps give up on an answer after 20 s or more; nothing may start after that.
const FRESH_WAIT_MS = 15_000;
const Crewing = struct { workspace_id: []const u8, thread_id: []const u8, fresh: bool = false };
const BrainSwitchRequest = struct { companion_id: ?[]const u8 = null, provider: []const u8, model: []const u8, effort: ?[]const u8 = null, speed: ?[]const u8 = null, brief: ?bool = null };
const TranscriptSave = struct { workspace_id: []const u8, thread_id: []const u8, session_id: []const u8, messages: []const TranscriptMessage };

// ---- Validation helpers (shared with the platforms through `companion_catalog`) ----

pub fn isValidLook(value: []const u8) bool {
    return std.meta.stringToEnum(Look, value) != null;
}
pub fn isValidShape(value: []const u8) bool {
    return std.meta.stringToEnum(Shape, value) != null;
}
pub fn isValidScope(value: []const u8) bool {
    return std.meta.stringToEnum(Scope, value) != null;
}
pub fn isValidAutonomy(value: []const u8) bool {
    return std.meta.stringToEnum(Autonomy, value) != null;
}
/// `auto`, `original`, or `#rrggbb` (hex digits in either case; the core sends lowercase).
pub fn isValidColor(value: []const u8) bool {
    if (eq(value, "auto") or eq(value, "original")) return true;
    if (value.len != 7 or value[0] != '#') return false;
    for (value[1..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}
/// The theme role a pinned `#rrggbb` color replaces for `look` (contract §3).
pub fn keyRole(look: Look) KeyRole {
    return switch (look) {
        .cubby, .sprout, .moss, .wren => .accent,
        .cap => .danger,
        .bloom, .bolt, .leo, .pup => .warning,
    };
}
/// A daemon value read leniently: unknown values become the default.
pub fn lookOf(value: []const u8) Look {
    return std.meta.stringToEnum(Look, value) orelse DEFAULT_LOOK;
}
pub fn shapeOf(value: []const u8) Shape {
    return std.meta.stringToEnum(Shape, value) orelse DEFAULT_SHAPE;
}
pub fn scopeOf(value: []const u8) Scope {
    return std.meta.stringToEnum(Scope, value) orelse DEFAULT_SCOPE;
}
pub fn autonomyOf(value: []const u8) Autonomy {
    return std.meta.stringToEnum(Autonomy, value) orelse DEFAULT_AUTONOMY;
}
/// A daemon color read leniently: valid values lowercased, anything else `auto`.
pub fn colorOf(a: A, value: []const u8) E![]const u8 {
    if (!isValidColor(value)) return DEFAULT_COLOR;
    if (value[0] != '#') return value;
    return std.ascii.allocLowerString(a, value);
}

// ---- Host hooks ----

pub fn owns(tag: []const u8) bool {
    for (tags) |t| if (eq(t, tag)) return true;
    return panels.owns(tag) or rules.owns(tag) or delegations.owns(tag) or changes.owns(tag);
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "companion_refresh")) return "";
    if (eq(context, "companion_create")) return "name look shape color autonomy provider model orders effort speed";
    if (eq(context, "companion_update")) return "id revision name look shape color scope scope_workspace_ids autonomy provider model orders sort_index lead routines_freely effort speed";
    if (panels.receiptFields(context)) |fields| return fields;
    if (rules.receiptFields(context)) |fields| return fields;
    if (delegations.receiptFields(context)) |fields| return fields;
    if (changes.receiptFields(context)) |fields| return fields;
    if (eq(context, "companion_delete") or eq(context, "companion_set_active") or eq(context, "companion_new_conversation")) return "id";
    if (eq(context, "companion_crew_refresh")) return "workspace_id thread_id fresh";
    if (eq(context, "companion_brain_switch")) return "companion_id provider model effort speed brief";
    if (eq(context, "companion_transcript_save")) return "workspace_id thread_id session_id messages";
    if (eq(context, "messages")) return "key role author body created_at_ms";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (panels.owns(tag)) return panels.validate(a, tag, event);
    if (rules.owns(tag)) return rules.validate(a, tag, event);
    if (delegations.owns(tag)) return delegations.validate(a, tag, event);
    if (changes.owns(tag)) return changes.validate(a, tag, event);
    if (eq(tag, "companion_create")) {
        _ = try h.decode(Create, a, event);
    } else if (eq(tag, "companion_update")) {
        _ = try h.decode(Update, a, event);
    } else if (eq(tag, "companion_delete") or eq(tag, "companion_set_active") or eq(tag, "companion_new_conversation")) {
        _ = try h.decode(Id, a, event);
    } else if (eq(tag, "companion_crew_refresh")) {
        _ = try h.decode(Crewing, a, event);
    } else if (eq(tag, "companion_transcript_save")) {
        _ = try h.decode(TranscriptSave, a, event);
    } else if (eq(tag, "companion_brain_switch")) {
        _ = try h.decode(BrainSwitchRequest, a, event);
    }
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!owns(tag)) return;
    const id = try h.string(event, "intent_id");
    const s = &tx.state.companion;
    if (!online(&tx.state)) return receipt(tx, id, "failed", failure("offline", "Connect to the host first."));
    if (eq(tag, "companion_refresh")) {
        if (!scoped(&tx.state, "chat:read")) return receipt(tx, id, "failed", failure("insufficient_scope", "This phone can't read chats on this host."));
        // Coalesce: the read in flight answers this refresh too.
        if (s.list_id != null) return receipt(tx, id, "succeeded", null);
        return requestList(tx, id);
    }
    if (eq(tag, "companion_transcript_save")) return transcriptSave(tx, id, event);
    if (eq(tag, "companion_brain_switch")) return brainSwitch(tx, id, event);
    if (eq(tag, "companion_crew_refresh")) return crewRefresh(tx, id, event);
    if (panels.owns(tag)) return panels.intent(tx, tag, id, event);
    if (rules.owns(tag)) return rules.intent(tx, tag, id, event);
    if (delegations.owns(tag)) return delegations.intent(tx, tag, id, event);
    if (changes.owns(tag)) return changes.intent(tx, tag, id, event);
    if (!scoped(&tx.state, "chat:write")) return receipt(tx, id, "failed", failure("insufficient_scope", "This phone can't change companions on this host."));
    if (!s.view.supported) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to use companions."));
    if (s.ops.len >= MAX_OPS) return receipt(tx, id, "failed", failure("busy", "Still saving earlier changes. Try again shortly."));
    if (eq(tag, "companion_create")) return create(tx, id, event);
    if (eq(tag, "companion_update")) return update(tx, id, event);
    // companion_delete / companion_set_active / companion_new_conversation
    const a = tx.allocator();
    const r = try h.decode(Id, a, event);
    if (!ref(r.id)) return receipt(tx, id, "failed", failure("not_found", "This companion no longer exists."));
    if (eq(tag, "companion_new_conversation")) for (s.view.companions) |c| if (eq(c.id, r.id) and chat.superviseWaits(&tx.state, c.thread_id)) {
        for (s.fresh) |waiting| if (eq(waiting.id, r.id)) return receipt(tx, id, "failed", still_saving);
        chat_index.need(tx);
        try add(Fresh, a, &s.fresh, .{ .intent_id = id, .id = r.id, .thread_id = c.thread_id, .at_ms = tx.state.now_ms orelse 0 });
        return receipt(tx, id, "pending", null);
    };
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "id", .{ .string = r.id });
    const rpc_id = if (eq(tag, "companion_delete"))
        try rpc.request(tx, "companion.delete", V{ .object = params }, write)
    else if (eq(tag, "companion_new_conversation"))
        try rpc.request(tx, "companion.new_conversation", V{ .object = params }, write)
    else
        try rpc.request(tx, "companion.set_active", V{ .object = params }, write);
    try started(tx, id, tag, r.id, rpc_id);
}

/// Drains `@companion` RPC outcomes, then re-lists after a `companions` change.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    const a = tx.allocator();
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (result.intent_id == null or !eq(result.intent_id.?, "@companion")) {
            try add(rpc.Result, a, &tx.state.rpc.results, result);
            continue;
        }
        tx.changed = true;
        if (s.list_id != null and s.list_id.? == result.id) {
            try listed(tx, result);
        } else if (s.crew_id != null and s.crew_id.? == result.id) {
            try crewListed(tx, result);
        } else if (s.saves.len > 0 and s.saves[0].rpc_id != null and s.saves[0].rpc_id.? == result.id) {
            try transcriptStep(tx, result);
        } else if (s.brain_id != null and s.brain_id.? == result.id) {
            brainSwitched(tx, result);
        } else if (try panels.readResult(tx, result)) {
            // A side-panel read.
        } else if (try rules.result(tx, result)) {
            // A rules/commitments read or write.
        } else if (try delegations.result(tx, result)) {
            // A "let <companion> decide" preference or its log.
        } else if (try changes.result(tx, result)) {
            // A change-chip detail read (R10).
        } else for (s.ops, 0..) |op, i| if (op.rpc_id == result.id) {
            const rest = try a.alloc(Op, s.ops.len - 1);
            @memcpy(rest[0..i], s.ops[0..i]);
            @memcpy(rest[i..], s.ops[i + 1 ..]);
            s.ops = rest;
            try syncBusy(tx);
            try mutated(tx, op, result);
            break;
        };
    }
    try startFresh(tx);
    try relistIfDirty(tx);
    try panels.relistIfDirty(tx);
    try rules.relistIfDirty(tx);
    try delegations.relistIfDirty(tx);
    settleBrainSwitch(tx);
}

pub const still_saving = failure("busy", "Still saving earlier changes. Try again shortly.");
fn startFresh(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    const waiting = s.fresh;
    s.fresh = &.{};
    for (waiting) |item| {
        if (!online(&tx.state)) {
            receipt(tx, item.intent_id, "failed", failure("offline", "Connect to the host first."));
        } else if ((tx.state.now_ms orelse 0) - item.at_ms > FRESH_WAIT_MS) {
            receipt(tx, item.intent_id, "failed", still_saving);
        } else if (chat.superviseWaits(&tx.state, item.thread_id)) {
            try add(Fresh, tx.allocator(), &s.fresh, item);
        } else if (chat.accessError(&tx.state, item.thread_id)) |err| {
            receipt(tx, item.intent_id, "failed", err);
        } else {
            try started(tx, item.intent_id, "companion_new_conversation", item.id, try rpc.request(tx, "companion.new_conversation", .{ .id = item.id }, write));
        }
    }
}

/// Live sync: the daemon published the `companions` topic (any device's
/// mutation). Called by the sync feed; the next pump re-reads a loaded list.
pub fn topicChanged(tx: *h.Transaction) void {
    const s = &tx.state.companion;
    const now = tx.state.now_ms orelse 0;
    if (s.set_active_echo_until_ms > 0 and now <= s.set_active_echo_until_ms) {
        s.set_active_echo_until_ms = 0;
        return;
    }
    s.dirty = true;
    s.crew_dirty = true;
    panels.topicChanged(tx);
    rules.topicChanged(tx);
    delegations.topicChanged(tx);
    changes.topicChanged(tx);
}

/// True when a `chat.turn` or `chat.thread` journal entry matches a known crew
/// child thread (or its active turn) in either the active companion's crew or
/// the all-companion crew index.
pub fn matchesCrewResource(state: *const h.State, workspace_id: ?[]const u8, resource_id: []const u8) bool {
    const s = &state.companion;
    if (resource_id.len == 0) return false;
    if (eq(resource_id, "*")) return s.view.crew.links.len > 0 or s.panels.crew_index.crew.len > 0;
    const ws = workspace_id orelse "";
    for (s.view.crew.links) |link| {
        if (ws.len > 0 and !eq(link.workspace_id, ws)) continue;
        if (eq(link.local_thread_id, resource_id) or (link.turn_id != null and eq(link.turn_id.?, resource_id))) return true;
    }
    for (s.panels.crew_index.crew) |row| {
        if (ws.len > 0 and !eq(row.workspace_id, ws)) continue;
        if (eq(row.thread_id, resource_id)) return true;
    }
    return false;
}

/// Live sync: a crew child turn or thread changed in the journal; re-read
/// loaded crew views on the next pump without polling.
pub fn crewChanged(tx: *h.Transaction) void {
    const s = &tx.state.companion;
    s.crew_dirty = true;
    s.panels.crew_read.dirty = true;
}

/// Reconnect sync: when a host's session re-establishes (`core.hello`), mark
/// any previously loaded companion list dirty so creates/renames/removes made
/// while offline are fetched immediately. When the daemon's `instance_id`
/// changed, reset the revision floor so a fresh store can replace the old list.
pub fn onReconnect(tx: *h.Transaction, instance_changed: bool) void {
    const s = &tx.state.companion;
    if (instance_changed) {
        s.view.revision = 0;
        // It may have been updated.
        s.delegations.refused = false;
    }
    if (s.view.loaded) topicChanged(tx);
}

/// Signing out, forgetting, revocation (`repair_required`), identity change, or
/// losing `chat:read` drops the companions, crew and queued transcript saves so
/// clients never expose stale companion access.
pub fn observe(tx: *h.Transaction) void {
    const revoked = tx.state.auth.credential == null or
        tx.state.auth.credential_invalid or
        eq(tx.state.auth_state, "repair_required") or
        eq(tx.state.auth_state, "unpaired") or
        eq(tx.state.auth_state, "signed_out") or
        eq(tx.state.auth_state, "signing_out") or
        tx.state.rpc.phase == .awaiting_trust or
        (tx.state.rpc.phase == .ready and !scoped(&tx.state, "chat:read"));
    if (!revoked) return;
    const s = &tx.state.companion;
    if (s.view.loaded or s.view.companions.len > 0 or s.view.crew.links.len > 0 or panels.active(s) or rules.active(s) or delegations.active(s) or changes.active(s) or s.list_id != null or s.ops.len > 0 or s.crew_id != null or s.saves.len > 0 or s.dirty) {
        tx.state.companion = .{};
        tx.changed = true;
    }
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (try panels.query(a, state, selector)) |view| return view;
    if (try rules.query(a, state, selector)) |view| return view;
    if (try delegations.query(a, state, selector)) |view| return view;
    if (try changes.query(a, state, selector)) |view| return view;
    if (eq(selector, "companion_catalog")) return try h.parseLimit(a, try h.encode(a, catalog), h.MAX_HTTP_INPUT);
    if (!eq(selector, "companion")) return null;
    var view = state.companion.view;
    view.can_edit = view.supported and view.loaded and online(state) and scoped(state, "chat:write");
    // Fill each companion's workspace from the synced thread when the daemon didn't send it.
    var filled: ?[]Companion = null;
    for (view.companions, 0..) |c, i| if (c.workspace_id.len == 0 and c.thread_id.len > 0) {
        for (state.chat.threads) |t| if (eq(t.id, c.thread_id)) {
            const list = filled orelse try a.dupe(Companion, view.companions);
            list[i].workspace_id = t.workspace_id;
            filled = list;
            break;
        };
    };
    if (filled) |list| view.companions = list;
    return try h.parseLimit(a, try h.encode(a, view), h.MAX_HTTP_INPUT);
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State, host_changed: bool) E![]const []const u8 {
    var out: []const []const u8 = &.{};
    if (host_changed or !clone.equal(View, before.companion.view, after.companion.view)) try add([]const u8, a, &out, "companion");
    try panels.scopes(a, before, after, host_changed, &out);
    try rules.scopes(a, before, after, host_changed, &out);
    try delegations.scopes(a, before, after, host_changed, &out);
    try changes.scopes(a, before, after, host_changed, &out);
    return out;
}

// ---- Mutations ----

fn create(tx: *h.Transaction, id: []const u8, event: V) E!void {
    const s = &tx.state.companion;
    const a = tx.allocator();
    const r = try h.decode(Create, a, event);
    if (s.view.loaded and s.view.companions.len >= MAX_COMPANIONS) return receipt(tx, id, "failed", failure("too_many_companions", "Keep at most 8 companions."));
    const name = std.mem.trim(u8, r.name, " \t");
    if (invalidName(name)) |err| return receipt(tx, id, "failed", err);
    if (taken(s.view.companions, name, "")) return receipt(tx, id, "failed", failure("duplicate_name", "Another companion already has that name."));
    if (try appearance(r.look, r.shape, r.color)) |err| return receipt(tx, id, "failed", err);
    if (blank(r.provider) or blank(r.model)) return receipt(tx, id, "failed", failure("invalid_params", "Choose a provider and model."));
    if (invalidBrain(r.autonomy, r.provider, r.model, r.orders)) |err| return receipt(tx, id, "failed", err);
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "name", .{ .string = name });
    try putAppearance(a, &params, r.look, r.shape, r.color);
    if (r.autonomy) |v| try params.put(a, "autonomy", .{ .string = v });
    try params.put(a, "provider", .{ .string = r.provider });
    try params.put(a, "model", .{ .string = r.model });
    if (try invalidSelection(tx, "", r.provider, r.model, r.effort, r.speed)) |err| return receipt(tx, id, "failed", err);
    try putSelection(a, &params, r.effort, r.speed);
    if (r.orders) |v| try params.put(a, "orders", .{ .string = v });
    try started(tx, id, "companion_create", "", try rpc.request(tx, "companion.create", V{ .object = params }, write));
}

fn update(tx: *h.Transaction, id: []const u8, event: V) E!void {
    const s = &tx.state.companion;
    const a = tx.allocator();
    const r = try h.decode(Update, a, event);
    if (!ref(r.id)) return receipt(tx, id, "failed", failure("not_found", "This companion no longer exists."));
    if (s.view.loaded and find(s.view.companions, r.id) == null) return receipt(tx, id, "failed", failure("not_found", "This companion no longer exists."));
    if (r.revision) |v| if (v < 0) return receipt(tx, id, "failed", failure("stale_revision", "Companions changed. Refresh and try again."));
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "id", .{ .string = r.id });
    if (r.revision) |v| try params.put(a, "revision", .{ .integer = v });
    if (r.name) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (invalidName(name)) |err| return receipt(tx, id, "failed", err);
        if (taken(s.view.companions, name, r.id)) return receipt(tx, id, "failed", failure("duplicate_name", "Another companion already has that name."));
        try params.put(a, "name", .{ .string = name });
    }
    if (try appearance(r.look, r.shape, r.color)) |err| return receipt(tx, id, "failed", err);
    try putAppearance(a, &params, r.look, r.shape, r.color);
    if (r.scope) |v| {
        if (!isValidScope(v)) return receipt(tx, id, "failed", failure("invalid_scope", "Choose all workspaces or selected ones."));
        try params.put(a, "scope", .{ .string = v });
    }
    if (r.scope_workspace_ids) |list| {
        if (list.len > MAX_SCOPE_WORKSPACES) return receipt(tx, id, "failed", failure("invalid_scope", "Select fewer workspaces."));
        var ids = try std.json.Array.initCapacity(a, list.len);
        for (list) |w| {
            if (!ref(w)) return receipt(tx, id, "failed", failure("invalid_scope", "A selected workspace can't be used."));
            ids.appendAssumeCapacity(.{ .string = w });
        }
        try params.put(a, "scope_workspace_ids", .{ .array = ids });
    }
    if (r.scope) |v| if (eq(v, "selected")) {
        // The daemon refuses `selected` with no workspaces; check the ids this write leaves in place.
        const ids = r.scope_workspace_ids orelse if (find(s.view.companions, r.id)) |c| c.scope_workspace_ids else null;
        if (ids) |list| if (list.len == 0) return receipt(tx, id, "failed", failure("invalid_scope", "Select at least one workspace."));
    };
    // Provider and model may change but never be cleared (Revision R1).
    if ((r.provider != null and blank(r.provider.?)) or (r.model != null and blank(r.model.?))) return receipt(tx, id, "failed", failure("invalid_params", "Choose a provider and model."));
    if (invalidBrain(r.autonomy, r.provider, r.model, r.orders)) |err| return receipt(tx, id, "failed", err);
    if (r.autonomy) |v| try params.put(a, "autonomy", .{ .string = v });
    if (r.provider) |v| try params.put(a, "provider", .{ .string = v });
    if (r.model) |v| try params.put(a, "model", .{ .string = v });
    if (r.effort != null or r.speed != null) {
        // Checked against the brain this write leaves in place.
        const row = find(s.view.companions, r.id);
        const provider = r.provider orelse if (row) |x| x.provider else "";
        const model = r.model orelse if (row) |x| x.model else "";
        if (try invalidSelection(tx, if (row) |x| x.thread_id else "", provider, model, r.effort, r.speed)) |err| return receipt(tx, id, "failed", err);
        try putSelection(a, &params, r.effort, r.speed);
    }
    if (r.orders) |v| try params.put(a, "orders", .{ .string = v });
    if (r.sort_index) |v| try params.put(a, "sort_index", .{ .integer = v });
    if (r.lead) |v| try params.put(a, "lead", .{ .bool = v });
    if (r.routines_freely) |v| try params.put(a, "routines_freely", .{ .bool = v });
    try started(tx, id, "companion_update", r.id, try rpc.request(tx, "companion.update", V{ .object = params }, write));
}

pub fn started(tx: *h.Transaction, intent_id: []const u8, tag: []const u8, companion_id: []const u8, rpc_id: u64) E!void {
    try add(Op, tx.allocator(), &tx.state.companion.ops, .{ .rpc_id = rpc_id, .intent_id = intent_id, .kind = tag, .companion_id = companion_id });
    try syncBusy(tx);
    receipt(tx, intent_id, "pending", null);
}

fn mutated(tx: *h.Transaction, op: Op, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const a = tx.allocator();
    if (panels.owns(op.kind)) return panels.mutated(tx, op, result);
    if (result.@"error") |e| {
        const err = named(e);
        if (unsupported(e)) s.view.supported = false;
        if (eq(err.code, "not_found") and op.companion_id.len > 0) {
            removeRow(tx, op.companion_id);
            // Deleting something already gone is what the user wanted.
            if (eq(op.kind, "companion_delete")) receipt(tx, op.intent_id, "succeeded", null) else receipt(tx, op.intent_id, "failed", err);
        } else receipt(tx, op.intent_id, "failed", err);
        // Re-read so the platform can re-apply its edit on the daemon's current state.
        s.dirty = true;
        return;
    }
    const v = result.value orelse .null;
    const revision = p.num(p.get(v, "revision"));
    if (eq(op.kind, "companion_delete")) {
        removeRow(tx, op.companion_id);
        if (eq(s.view.active_id, op.companion_id)) s.view.active_id = "";
    } else if (eq(op.kind, "companion_set_active")) {
        const active = p.get(v, "active_id");
        s.view.active_id = if (active == .string) active.string else op.companion_id;
        s.set_active_echo_until_ms = (tx.state.now_ms orelse 0) + 5_000;
    } else if (try parseCompanion(a, p.get(v, "companion"), "")) |c| {
        try upsertRow(tx, c);
        if (c.lead) try clearOtherLeads(tx, c.id);
        if (eq(op.kind, "companion_create")) s.view.last_created = .{ .intent_id = op.intent_id, .companion_id = c.id };
    } else {
        // Accepted but unreadable: re-read rather than guess.
        s.dirty = true;
    }
    if (revision) |r| if (r > s.view.revision) {
        s.view.revision = r;
    };
    receipt(tx, op.intent_id, "succeeded", null);
}

fn removeRow(tx: *h.Transaction, companion_id: []const u8) void {
    const s = &tx.state.companion;
    if (companion_id.len == 0) return;
    for (s.view.companions, 0..) |row, i| if (eq(row.id, companion_id)) {
        const rest = tx.allocator().alloc(Companion, s.view.companions.len - 1) catch return;
        @memcpy(rest[0..i], s.view.companions[0..i]);
        @memcpy(rest[i..], s.view.companions[i + 1 ..]);
        s.view.companions = rest;
        tx.changed = true;
        return;
    };
}

/// Shows a confirmed write at once, in the daemon's order.
pub fn upsertRow(tx: *h.Transaction, c: Companion) E!void {
    const s = &tx.state.companion;
    const rows = try tx.allocator().alloc(Companion, s.view.companions.len + 1);
    var n: usize = 0;
    for (s.view.companions) |row| if (!eq(row.id, c.id)) {
        rows[n] = row;
        n += 1;
    };
    rows[n] = c;
    n += 1;
    std.mem.sort(Companion, rows[0..n], {}, bySortIndex);
    s.view.companions = rows[0..n];
    tx.changed = true;
}

fn bySortIndex(_: void, x: Companion, y: Companion) bool {
    if (x.sort_index != y.sort_index) return x.sort_index < y.sort_index;
    if (x.created_at_ms != y.created_at_ms) return x.created_at_ms < y.created_at_ms;
    return std.mem.lessThan(u8, x.id, y.id);
}

fn syncBusy(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    var ids: []const []const u8 = &.{};
    for (s.ops) |op| if (op.companion_id.len > 0) try add([]const u8, tx.allocator(), &ids, op.companion_id);
    s.view.busy_ids = ids;
    s.view.saving = s.ops.len > 0;
    tx.changed = true;
}

// ---- List ----

fn requestList(tx: *h.Transaction, intent_id: []const u8) E!void {
    const s = &tx.state.companion;
    s.list_intent = intent_id;
    s.dirty = false;
    s.view.loading = true;
    s.list_id = try rpc.request(tx, "companion.list", .{}, read);
    tx.changed = true;
    receipt(tx, intent_id, "pending", null);
}

/// Re-reads after a `companions` change once no read is in flight. Also
/// auto-fetches `chat.links.list` once when the active companion loads or
/// switches, with zero polling timers.
fn relistIfDirty(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    try ensureActiveCrew(tx);
    if (s.crew_dirty and s.crew_id == null) {
        if (!s.view.crew.loaded) {
            s.crew_dirty = false;
        } else if (online(&tx.state) and scoped(&tx.state, "chat:read")) {
            s.crew_dirty = false;
            s.view.crew.loading = true;
            s.crew_id = try rpc.request(tx, "chat.links.list", .{ .workspace_id = s.view.crew.workspace_id, .parent_thread_id = s.view.crew.thread_id }, read);
            tx.changed = true;
        }
    }
    if (!s.dirty or s.list_id != null) return;
    if (!s.view.loaded) {
        s.dirty = false;
        return;
    }
    if (!online(&tx.state) or !scoped(&tx.state, "chat:read")) return;
    try requestList(tx, "");
}

fn activeWorkspace(state: *const h.State, active: Companion) []const u8 {
    if (active.workspace_id.len > 0) return active.workspace_id;
    if (active.thread_id.len == 0) return "";
    for (state.chat.threads) |t| if (eq(t.id, active.thread_id)) return t.workspace_id;
    return "";
}

fn ensureActiveCrew(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    if (!s.view.loaded or !online(&tx.state) or !scoped(&tx.state, "chat:read")) return;
    const active = activeOf(s.view) orelse {
        if (s.crew_auto_thread.len > 0) {
            s.crew_auto_workspace = "";
            s.crew_auto_thread = "";
            s.view.crew = .{};
            s.crew_id = null;
            if (s.crew_intent.len > 0) receipt(tx, s.crew_intent, "succeeded", null);
            s.crew_intent = "";
            s.crew_dirty = false;
            tx.changed = true;
        }
        return;
    };
    const ws = activeWorkspace(&tx.state, active);
    const th = active.thread_id;
    if (ws.len == 0 or th.len == 0) {
        if (s.crew_auto_thread.len > 0) {
            s.crew_auto_workspace = "";
            s.crew_auto_thread = "";
            s.view.crew = .{};
            s.crew_id = null;
            if (s.crew_intent.len > 0) receipt(tx, s.crew_intent, "succeeded", null);
            s.crew_intent = "";
            s.crew_dirty = false;
            tx.changed = true;
        }
        return;
    }
    if (eq(s.crew_auto_workspace, ws) and eq(s.crew_auto_thread, th)) return;
    s.crew_auto_workspace = ws;
    s.crew_auto_thread = th;
    const same = eq(s.view.crew.workspace_id, ws) and eq(s.view.crew.thread_id, th);
    if (!same) {
        s.view.crew = .{ .workspace_id = ws, .thread_id = th };
        if (s.crew_intent.len > 0) receipt(tx, s.crew_intent, "succeeded", null);
        s.crew_intent = "";
        s.crew_id = null;
        s.crew_dirty = false;
        tx.changed = true;
    }
    if (!s.view.crew.loaded and s.crew_id == null) {
        s.view.crew.loading = true;
        s.crew_id = try rpc.request(tx, "chat.links.list", .{ .workspace_id = ws, .parent_thread_id = th }, read);
        tx.changed = true;
    }
}

fn listed(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const id = s.list_intent;
    s.list_id = null;
    s.list_intent = "";
    s.view.loading = false;
    if (result.@"error") |e| {
        if (unsupported(e)) s.view.supported = false;
        s.view.@"error" = named(e);
        return receipt(tx, id, "failed", s.view.@"error");
    }
    const a = tx.allocator();
    const v = result.value orelse .null;
    const revision = p.num(p.get(v, "revision"));
    if (revision == null or p.get(v, "companions") != .array) {
        s.view.@"error" = failure("invalid_companions", "The host returned an unreadable companion list.");
        return receipt(tx, id, "failed", s.view.@"error");
    }
    // A write that landed meanwhile already moved the local revision forward;
    // its own change topic brings a newer read.
    if (!s.view.loaded or revision.? >= s.view.revision) {
        const workspace = p.s(v, "workspace_id");
        var list: []const Companion = &.{};
        for (p.rows(p.get(v, "companions"))) |row| {
            if (list.len >= MAX_COMPANIONS) break;
            const c = try parseCompanion(a, row, workspace) orelse continue;
            try add(Companion, a, &list, c);
        }
        const sorted = try a.dupe(Companion, list);
        std.mem.sort(Companion, sorted, {}, bySortIndex);
        s.view.companions = sorted;
        s.view.revision = revision.?;
        s.view.active_id = p.s(v, "active_id");
    }
    s.view.loaded = true;
    s.view.supported = true;
    s.view.@"error" = null;
    settleFromList(tx);
    receipt(tx, id, "succeeded", null);
}

/// Lenient read of one daemon companion: unknown fields are ignored, unknown
/// enum values read as defaults, and a row without an id is dropped.
pub fn parseCompanion(a: A, v: V, workspace_id: []const u8) E!?Companion {
    if (v != .object) return null;
    const id = p.s(v, "id");
    if (id.len == 0) return null;
    var scope_ids: []const []const u8 = &.{};
    for (p.rows(p.get(v, "scope_workspace_ids"))) |w| {
        if (w != .string or w.string.len == 0 or scope_ids.len >= MAX_SCOPE_WORKSPACES) continue;
        try add([]const u8, a, &scope_ids, w.string);
    }
    const own_workspace = p.s(v, "workspace_id");
    return .{
        .id = id,
        .name = p.s(v, "name"),
        .look = lookOf(p.s(v, "look")),
        .shape = shapeOf(p.s(v, "shape")),
        .color = try colorOf(a, p.s(v, "color")),
        .scope = scopeOf(p.s(v, "scope")),
        .scope_workspace_ids = scope_ids,
        .autonomy = autonomyOf(p.s(v, "autonomy")),
        .provider = p.s(v, "provider"),
        .model = p.s(v, "model"),
        .thread_id = p.s(v, "thread_id"),
        .workspace_id = if (own_workspace.len > 0) own_workspace else workspace_id,
        .orders = p.s(v, "orders"),
        .sort_index = p.num(p.get(v, "sort_index")) orelse 0,
        .created_at_ms = p.num(p.get(v, "created_at_ms")) orelse 0,
        .updated_at_ms = p.num(p.get(v, "updated_at_ms")) orelse 0,
        .lead = p.yes(p.get(v, "lead")),
        .needs_you = @max(0, p.num(p.get(v, "needs_you")) orelse 0),
        .questions_open = @max(0, p.num(p.get(v, "questions_open")) orelse 0),
        .routines_freely = p.yes(p.get(v, "routines_freely")),
        .effort = p.s(v, "effort"),
        .speed = speedShown(p.s(v, "speed")),
        .setup_state = std.meta.stringToEnum(SetupState, p.s(v, "setup_state")) orelse .done,
    };
}

/// A confirmed lead clears the others locally, as the daemon does.
fn clearOtherLeads(tx: *h.Transaction, lead_id: []const u8) E!void {
    const s = &tx.state.companion;
    const rows = try tx.allocator().dupe(Companion, s.view.companions);
    for (rows) |*row| if (!eq(row.id, lead_id)) {
        row.lead = false;
    };
    s.view.companions = rows;
}

// ---- Crew ----

fn crewRefresh(tx: *h.Transaction, id: []const u8, event: V) E!void {
    const s = &tx.state.companion;
    if (!scoped(&tx.state, "chat:read")) return receipt(tx, id, "failed", failure("insufficient_scope", "This phone can't read chats on this host."));
    const r = try h.decode(Crewing, tx.allocator(), event);
    if (!ref(r.workspace_id) or !ref(r.thread_id)) return receipt(tx, id, "failed", failure("invalid_thread", "This companion has no conversation yet."));
    const same = eq(s.view.crew.workspace_id, r.workspace_id) and eq(s.view.crew.thread_id, r.thread_id);
    if (!same) {
        // A different companion: never show the previous companion's crew.
        s.view.crew = .{ .workspace_id = r.workspace_id, .thread_id = r.thread_id };
        s.crew_id = null;
        if (s.crew_intent.len > 0) receipt(tx, s.crew_intent, "succeeded", null);
        s.crew_intent = "";
    } else if (s.crew_id != null) {
        if (!r.fresh) return receipt(tx, id, "succeeded", null);
        // Voice needs a read issued after this call, not a foreground poll already in flight.
        // Its eventual result is ignored by RPC id; reads have no external side effects.
        if (s.crew_intent.len > 0) receipt(tx, s.crew_intent, "succeeded", null);
    }
    s.view.crew.loading = true;
    s.crew_intent = id;
    s.crew_id = try rpc.request(tx, "chat.links.list", .{ .workspace_id = r.workspace_id, .parent_thread_id = r.thread_id }, read);
    tx.changed = true;
    receipt(tx, id, "pending", null);
}

fn invalidCrew(tx: *h.Transaction, id: []const u8) E!void {
    // Preserve the last view for UI continuity, but never certify an incomplete read as fresh.
    tx.state.companion.view.crew.@"error" = failure("invalid_response", "The host didn't return a complete crew status.");
    receipt(tx, id, "failed", tx.state.companion.view.crew.@"error");
}

fn crewListed(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const id = s.crew_intent;
    s.crew_id = null;
    s.crew_intent = "";
    s.view.crew.loading = false;
    if (result.@"error") |e| {
        s.view.crew.@"error" = named(e);
        return receipt(tx, id, "failed", s.view.crew.@"error");
    }
    const a = tx.allocator();
    var links: []const Link = &.{};
    const wire_links = p.get(result.value orelse .null, "links");
    if (wire_links != .array or wire_links.array.items.len > MAX_LINKS) return invalidCrew(tx, id);
    for (wire_links.array.items) |row| {
        var link = std.json.parseFromValueLeaky(Link, a, row, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return invalidCrew(tx, id);
        if (link.local_thread_id.len == 0 or link.workspace_id.len == 0 or p.s(row, "status").len == 0) return invalidCrew(tx, id);
        if (link.started_at_ms == 0) link.started_at_ms = p.num(p.get(row, "created_at_ms")) orelse 0;
        // Private blocker/failure reasons stay redacted, while preserving
        // "blocked" for display without raising needs_you.
        if (eq(link.status, "blocked") or eq(link.status, "failed")) link.summary = "";
        link.needs_you = eq(link.status, "waiting_approval");
        link.status_label = crewStatusLabel(link.status);
        try add(Link, a, &links, link);
    }
    const sorted = try a.dupe(Link, links);
    std.mem.sort(Link, sorted, {}, crewLinkOrder);
    s.view.crew.links = sorted;
    s.view.crew.summary = try summarizeLinks(a, sorted);
    s.view.crew.loaded = true;
    s.view.crew.@"error" = null;
    receipt(tx, id, "succeeded", null);
}

pub fn crewStatusLabel(status: []const u8) []const u8 {
    if (eq(status, "running") or eq(status, "sending") or eq(status, "accepted")) return "Working";
    if (eq(status, "waiting_approval")) return "Needs you";
    if (eq(status, "blocked")) return "Blocked";
    if (eq(status, "completed")) return "Done";
    if (eq(status, "failed")) return "Failed";
    if (eq(status, "aborted") or eq(status, "canceled") or eq(status, "cancelled")) return "Stopped";
    if (eq(status, "interrupted")) return "Interrupted";
    if (eq(status, "idle")) return "Idle";
    return status;
}

fn crewLinkRank(link: Link) u8 {
    if (link.needs_you or eq(link.status, "waiting_approval")) return 0;
    if (eq(link.status, "blocked")) return 1;
    if (eq(link.status, "running") or eq(link.status, "sending") or eq(link.status, "accepted")) return 2;
    return 3;
}

fn crewLinkOrder(_: void, x: Link, y: Link) bool {
    const rx = crewLinkRank(x);
    const ry = crewLinkRank(y);
    if (rx != ry) return rx < ry;
    if (x.updated_at_ms != y.updated_at_ms) return x.updated_at_ms > y.updated_at_ms;
    return std.mem.lessThan(u8, x.link_id, y.link_id);
}

pub fn summarizeLinks(a: A, links: []const Link) E!CrewSummary {
    var summary: CrewSummary = .{};
    for (links) |link| {
        if (link.hidden) continue;
        if (link.needs_you or eq(link.status, "waiting_approval")) {
            summary.needs_you_count += 1;
        } else if (eq(link.status, "blocked")) {
            summary.blocked_count += 1;
        } else if (eq(link.status, "running") or eq(link.status, "sending") or eq(link.status, "accepted")) {
            summary.working_count += 1;
        } else if (eq(link.status, "completed")) {
            summary.done_count += 1;
        }
    }
    try finalizeCrewSummary(a, &summary);
    return summary;
}

pub fn finalizeCrewSummary(a: A, summary: *CrewSummary) E!void {
    summary.active_count = summary.working_count + summary.needs_you_count + summary.blocked_count;
    summary.avatar_ring = if (summary.needs_you_count > 0)
        .needs_you
    else if (summary.active_count > 0)
        .working
    else
        .none;
    if (summary.active_count == 0) {
        summary.label = "";
        return;
    }
    const running = summary.working_count + summary.blocked_count;
    if (running > 0 and summary.needs_you_count > 0) {
        summary.label = try std.fmt.allocPrint(
            a,
            "{d} crew{s} working \u{00B7} {d} need{s} you",
            .{
                running,
                if (running == 1) "" else "s",
                summary.needs_you_count,
                if (summary.needs_you_count == 1) "s" else "",
            },
        );
    } else if (running > 0) {
        summary.label = try std.fmt.allocPrint(
            a,
            "{d} crew{s} working",
            .{ running, if (running == 1) "" else "s" },
        );
    } else {
        summary.label = try std.fmt.allocPrint(
            a,
            "{d} crew{s} need{s} you",
            .{
                summary.needs_you_count,
                if (summary.needs_you_count == 1) "" else "s",
                if (summary.needs_you_count == 1) "s" else "",
            },
        );
    }
}

// ---- Brain switch ----

/// Asks the daemon to move a companion to another brain on the same conversation.
fn brainSwitch(tx: *h.Transaction, id: []const u8, event: V) E!void {
    const s = &tx.state.companion;
    const a = tx.allocator();
    if (!scoped(&tx.state, "chat:write")) return receipt(tx, id, "failed", failure("insufficient_scope", "This phone can't change companions on this host."));
    const r = try h.decode(BrainSwitchRequest, a, event);
    if (blank(r.provider) or blank(r.model)) return receipt(tx, id, "failed", failure("invalid_params", "Choose a provider and model."));
    if (invalidBrain(null, r.provider, r.model, null)) |err| return receipt(tx, id, "failed", err);
    if (s.brain_id != null) return receipt(tx, id, "failed", failure("busy", "Still switching brains."));
    const companion_id = r.companion_id orelse if (activeOf(s.view)) |c| c.id else "";
    const thread_id = if (find(s.view.companions, companion_id)) |c| c.thread_id else "";
    if (try invalidSelection(tx, thread_id, r.provider, r.model, r.effort, r.speed)) |err| return receipt(tx, id, "failed", err);
    var params: std.json.ObjectMap = .empty;
    if (r.companion_id) |value| try params.put(a, "companion_id", .{ .string = value });
    try params.put(a, "provider", .{ .string = r.provider });
    try params.put(a, "model", .{ .string = r.model });
    try putSelection(a, &params, r.effort, r.speed);
    if (r.brief) |brief| try params.put(a, "brief", .{ .bool = brief });
    s.view.brain_switch = .{ .intent_id = id };
    s.brain_companion = companion_id;
    s.brain_provider = r.provider;
    s.brain_id = try rpc.request(tx, "companion.brain.switch", V{ .object = params }, write);
    tx.changed = true;
    receipt(tx, id, "pending", null);
}

fn brainSwitched(tx: *h.Transaction, result: rpc.Result) void {
    const s = &tx.state.companion;
    s.brain_id = null;
    const current = s.view.brain_switch orelse return;
    if (result.@"error") |e| {
        const err = named(e);
        s.view.brain_switch = .{ .intent_id = current.intent_id, .status = "failed", .error_code = err.code };
        return receipt(tx, current.intent_id, "failed", err);
    }
    const v = result.value orelse .null;
    const status = p.s(v, "status");
    s.view.brain_switch = .{ .intent_id = current.intent_id, .status = if (eq(status, "briefing")) "briefing" else "switched", .from = p.s(v, "from"), .to = p.s(v, "to") };
    receipt(tx, current.intent_id, "succeeded", null);
}

/// Clears a finished switch once the companion's thread runs on the new provider.
fn settleBrainSwitch(tx: *h.Transaction) void {
    const s = &tx.state.companion;
    const current = s.view.brain_switch orelse return;
    if (!(eq(current.status, "briefing") or eq(current.status, "switched"))) return;
    const c = find(s.view.companions, s.brain_companion) orelse return;
    if (c.thread_id.len == 0) return;
    for (tx.state.chat.threads) |t| if (eq(t.id, c.thread_id) and eq(t.metadata.provider, s.brain_provider)) return clearBrain(tx);
}

/// After a list: a finished switch whose companion now has the new provider is done.
fn settleFromList(tx: *h.Transaction) void {
    const s = &tx.state.companion;
    const current = s.view.brain_switch orelse return;
    if (!(eq(current.status, "briefing") or eq(current.status, "switched"))) return;
    const c = find(s.view.companions, s.brain_companion) orelse return;
    if (eq(c.provider, s.brain_provider)) clearBrain(tx);
}

fn clearBrain(tx: *h.Transaction) void {
    tx.state.companion.view.brain_switch = null;
    tx.changed = true;
}

fn activeOf(view: View) ?Companion {
    if (find(view.companions, view.active_id)) |c| return c;
    return if (view.companions.len > 0) view.companions[0] else null;
}

pub fn find(list: []const Companion, id: []const u8) ?Companion {
    if (id.len == 0) return null;
    for (list) |c| if (eq(c.id, id)) return c;
    return null;
}

// ---- Transcript save ----

/// Validates, bounds and queues a live voice transcript for `chat.message.append`.
fn transcriptSave(tx: *h.Transaction, id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const s = &tx.state.companion;
    if (!scoped(&tx.state, "chat:write")) return receipt(tx, id, "failed", failure("insufficient_scope", "This phone can't write to chats on this host."));
    const r = try h.decode(TranscriptSave, a, event);
    if (!ref(r.workspace_id) or !ref(r.thread_id) or !ref(r.session_id) or r.session_id.len > MAX_TRANSCRIPT_REF)
        return receipt(tx, id, "failed", failure("invalid_thread", "This companion has no conversation yet."));
    if (r.messages.len > MAX_TRANSCRIPT_MESSAGES) return receipt(tx, id, "failed", failure("too_many", "Save at most 200 lines at a time."));
    var messages: []const TranscriptMessage = &.{};
    for (r.messages) |m| {
        if (!ref(m.key) or m.key.len > MAX_TRANSCRIPT_REF) return receipt(tx, id, "failed", failure("invalid_message", "A transcript line has no key."));
        if (!(eq(m.role, "user") or eq(m.role, "assistant") or eq(m.role, "system"))) return receipt(tx, id, "failed", failure("invalid_role", "A transcript line has an unknown role."));
        if (std.mem.trim(u8, m.body, " \t\r\n").len == 0) continue;
        try add(TranscriptMessage, a, &messages, .{ .key = m.key, .role = m.role, .author = m.author, .body = try clip(a, m.body, MAX_TRANSCRIPT_BODY), .created_at_ms = m.created_at_ms });
    }
    if (messages.len == 0) return receipt(tx, id, "succeeded", null);
    if (s.saves.len >= MAX_SAVE_JOBS) return receipt(tx, id, "failed", failure("busy", "Still saving earlier transcripts. Try again shortly."));
    try add(SaveJob, a, &s.saves, .{ .intent_id = id, .workspace_id = r.workspace_id, .thread_id = r.thread_id, .session_id = r.session_id, .messages = messages });
    receipt(tx, id, "pending", null);
    if (s.saves.len == 1) try advanceSave(tx);
}

/// Issues the next request of the oldest queued save: register a client first, then one append per line.
fn advanceSave(tx: *h.Transaction) E!void {
    const s = &tx.state.companion;
    while (s.saves.len > 0) {
        const job = @constCast(&s.saves[0]);
        if (!online(&tx.state)) {
            const id = job.intent_id;
            dropSave(tx);
            receipt(tx, id, "failed", failure("offline", "Connect to the host to save the voice transcript."));
            continue;
        }
        const client = tx.state.chat.client_id orelse {
            job.registering = true;
            job.rpc_id = try rpc.request(tx, "daemon.client.register", .{ .persistent = false }, write);
            return;
        };
        const m = job.messages[job.index];
        const a = tx.allocator();
        const message_id = try std.fmt.allocPrint(a, "live:{s}:{s}", .{ job.session_id, m.key });
        job.registering = false;
        job.rpc_id = try rpc.request(tx, "chat.message.append", .{
            .mutation = .{ .request_key = message_id, .client_id = client },
            .workspace_id = job.workspace_id,
            .thread_id = job.thread_id,
            .message = .{ .message_id = message_id, .role = m.role, .author = m.author, .body = m.body, .created_at_ms = m.created_at_ms, .updated_at_ms = m.created_at_ms },
        }, write);
        return;
    }
}

fn transcriptStep(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const job = @constCast(&s.saves[0]);
    job.rpc_id = null;
    if (result.@"error") |e| {
        const id = job.intent_id;
        dropSave(tx);
        receipt(tx, id, "failed", named(e));
        return advanceSave(tx);
    }
    if (job.registering) {
        const client = p.s(result.value orelse .null, "client_id");
        if (client.len == 0) {
            const id = job.intent_id;
            dropSave(tx);
            receipt(tx, id, "failed", failure("invalid_client", "The host did not register this device."));
            return advanceSave(tx);
        }
        tx.state.chat.client_id = client;
        return advanceSave(tx);
    }
    job.index += 1;
    if (job.index >= job.messages.len) {
        const id = job.intent_id;
        dropSave(tx);
        receipt(tx, id, "succeeded", null);
    }
    try advanceSave(tx);
}

fn dropSave(tx: *h.Transaction) void {
    const s = &tx.state.companion;
    s.saves = s.saves[1..];
    tx.changed = true;
}

/// At most `max` bytes, cut on a UTF-8 boundary and ending with an ellipsis when clipped.
pub fn clip(a: A, body: []const u8, max: usize) E![]const u8 {
    if (body.len <= max) return body;
    const ellipsis = "\u{2026}";
    var end = max - ellipsis.len;
    while (end > 0 and (body[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(a, "{s}{s}", .{ body[0..end], ellipsis });
}

// ---- Local rules ----

/// 1..32 bytes after trimming, valid UTF-8, no control characters.
pub fn invalidName(name: []const u8) ?h.LocalError {
    if (name.len == 0 or name.len > MAX_NAME_BYTES or !std.unicode.utf8ValidateSlice(name)) return failure("invalid_name", "Use a name between 1 and 32 bytes.");
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return failure("invalid_name", "Use a name without line breaks.");
    return null;
}

/// Names are unique case-insensitively (ASCII folding, as the daemon does).
fn taken(list: []const Companion, name: []const u8, except_id: []const u8) bool {
    for (list) |c| if (!eq(c.id, except_id) and std.ascii.eqlIgnoreCase(std.mem.trim(u8, c.name, " \t"), name)) return true;
    return false;
}

fn appearance(look: ?[]const u8, shape: ?[]const u8, color: ?[]const u8) E!?h.LocalError {
    if (look) |v| if (!isValidLook(v)) return failure("invalid_look", "Choose one of the companion looks.");
    if (shape) |v| if (!isValidShape(v)) return failure("invalid_shape", "Choose one of Cubby's shapes.");
    if (color) |v| if (!isValidColor(v)) return failure("invalid_color", "Use auto, original or a #rrggbb color.");
    return null;
}

fn putAppearance(a: A, params: *std.json.ObjectMap, look: ?[]const u8, shape: ?[]const u8, color: ?[]const u8) E!void {
    if (look) |v| try params.put(a, "look", .{ .string = v });
    if (shape) |v| try params.put(a, "shape", .{ .string = v });
    if (color) |v| try params.put(a, "color", .{ .string = try colorOf(a, v) });
}

/// R3 effort/speed, checked like the chat composer's `composer_select`: "" (the harness
/// default) always passes; otherwise the value must be a short token, and when the core
/// has the host's model list for that provider (the companion's own thread, else any
/// loaded thread on it) it must be one the composer would offer for that model.
fn invalidSelection(tx: *h.Transaction, thread_id: []const u8, provider: []const u8, model: []const u8, effort: ?[]const u8, speed: ?[]const u8) E!?h.LocalError {
    const bad = failure("invalid_params", "That effort or speed isn't offered for this model.");
    if (effort) |v| if (v.len > 0 and !token(v)) return bad;
    if (speed) |v| if (v.len > 0 and !(eq(v, "off") or eq(v, "on"))) return bad;
    const e = if (effort) |v| (if (v.len > 0) v else null) else null;
    const sp = if (speed) |v| (if (v.len > 0) v else null) else null;
    if (e == null and sp == null) return null;
    var dynamic: V = .null;
    for (tx.state.chat.threads) |t| {
        const thread_provider = t.saved.selection.provider orelse t.metadata.provider;
        if (t.dynamic_models == .null or !eq(thread_provider, provider)) continue;
        dynamic = t.dynamic_models;
        if (thread_id.len > 0 and eq(t.id, thread_id)) break;
    }
    if (dynamic == .null) return null;
    const chat_catalogs = @import("chat_catalogs.zig");
    const catalogs = try chat_catalogs.catalogs(tx.allocator(), .{ .provider = provider, .model = model, .effort = e, .speed = sp }, dynamic, .null);
    if (!chat_catalogs.contains(catalogs.efforts, e) or !chat_catalogs.contains(catalogs.speeds, sp)) return bad;
    return null;
}

fn token(v: []const u8) bool {
    if (v.len > 32) return false;
    for (v) |b| if (!(std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.')) return false;
    return true;
}

fn putSelection(a: A, params: *std.json.ObjectMap, effort: ?[]const u8, speed: ?[]const u8) E!void {
    if (effort) |v| try params.put(a, "effort", .{ .string = v });
    if (speed) |v| try params.put(a, "speed", .{ .string = speedSent(v) });
}

/// The daemon names a companion's speed `standard`/`fast`; the composer catalogs and both apps
/// use a thread's `off`/`on`.
fn speedSent(v: []const u8) []const u8 {
    return if (eq(v, "on")) "fast" else if (eq(v, "off")) "standard" else v;
}

fn speedShown(v: []const u8) []const u8 {
    return if (eq(v, "fast")) "on" else if (eq(v, "standard")) "off" else v;
}

fn invalidBrain(autonomy: ?[]const u8, provider: ?[]const u8, model: ?[]const u8, orders: ?[]const u8) ?h.LocalError {
    if (autonomy) |v| if (!isValidAutonomy(v)) return failure("invalid_autonomy", "Choose careful, steady or autonomous.");
    if (provider) |v| if (v.len > MAX_PROVIDER_BYTES or !clean(v)) return failure("invalid_provider", "Choose a provider.");
    if (model) |v| if (v.len > MAX_REF_BYTES or !clean(v)) return failure("invalid_model", "That model name is too long.");
    if (orders) |v| if (v.len > MAX_ORDERS_BYTES or !std.unicode.utf8ValidateSlice(v)) return failure("invalid_orders", "Keep standing orders under 1024 bytes.");
    return null;
}

pub fn blank(v: []const u8) bool {
    return std.mem.trim(u8, v, " \t\r\n").len == 0;
}

pub fn clean(v: []const u8) bool {
    for (v) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub fn ref(id: []const u8) bool {
    if (id.len == 0 or id.len > 256) return false;
    return clean(id);
}

pub fn unsupported(e: h.LocalError) bool {
    const code = e.rpc_code orelse e.code;
    // `forbidden`: an older remote gateway whose allowlist predates these methods.
    return eq(code, "method_not_found") or eq(code, "unknown_method") or eq(code, "scope_denied") or eq(code, "forbidden");
}

/// Daemon codes the platform acts on become the local code; messages never
/// carry host text.
pub fn named(e: h.LocalError) h.LocalError {
    const code = e.rpc_code orelse e.code;
    var out: h.LocalError = .{ .domain = "companion", .code = code, .message = "The host couldn't update companions.", .retryable = e.retryable, .delivery = e.delivery, .rpc_code = e.rpc_code };
    if (eq(code, "stale_revision") or eq(code, "conflict")) {
        out.message = "Companions changed on another device.";
    } else if (unsupported(e)) {
        out.message = "Update verde on the computer to use companions.";
    } else if (eq(code, "invalid_name")) {
        out.message = "Use a name between 1 and 32 bytes.";
    } else if (eq(code, "duplicate_name")) {
        out.message = "Another companion already has that name.";
    } else if (eq(code, "too_many_companions")) {
        out.message = "Keep at most 8 companions.";
    } else if (eq(code, "invalid_look") or eq(code, "invalid_shape") or eq(code, "invalid_color") or eq(code, "invalid_scope")) {
        out.message = "The host rejected this companion.";
    } else if (eq(code, "not_found")) {
        out.message = "This companion no longer exists.";
    } else if (eq(code, "invalid_params")) {
        out.message = "The host rejected this companion. Check its provider and model.";
    } else if (eq(code, "companion_busy")) {
        out.message = "This companion is working. Try again when its turn ends.";
    } else if (eq(code, "cancelled") or eq(code, "offline") or eq(e.domain, "transport")) {
        out.message = "Connect to the host to refresh companions.";
    }
    return out;
}

pub fn failure(code: []const u8, message: []const u8) h.LocalError {
    return .{ .domain = "companion", .code = code, .message = message };
}

pub fn receipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    if (id.len == 0) return;
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
    };
    tx.changed = true;
}

pub fn scoped(s: *const h.State, name: []const u8) bool {
    const credential = s.auth.credential orelse return false;
    for (credential.scopes) |scope| if (eq(scope, name)) return true;
    return false;
}

pub fn online(s: *const h.State) bool {
    return s.lifecycle == .foreground and s.network_available and s.rpc.phase == .ready and s.rpc.bearer != null;
}
