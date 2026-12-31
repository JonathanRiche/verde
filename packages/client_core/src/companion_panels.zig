//! Companions R2 side panels for the companion screen: activity, shared files,
//! memory, needs-you cards, private skills and the all-companion crew index, each
//! its own selector (`companion_activity`, `companion_files`, `companion_memory`,
//! `companion_needs_you`, `companion_skills`, `companion_crew_index`), plus the
//! R2 actions (memory write/undo, skill write/remove, routine and
//! workspace-access decisions, ask). Reads coalesce
//! per key; a `companions` change re-reads every panel the platform has loaded
//! except the shared files, whose pages would jump under the reader.
//! Results share the `@companion` RPC tag; `companion.zig` forwards them here.
//! Sans-IO: every step is an owned `/api/rpc` call.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const clone = @import("state_clone.zig");
const c = @import("companion.zig");
const SKILLS_CAPABILITY = @import("headless").protocol.COMPANION_SKILLS_CAPABILITY;
const FILES_CAPABILITY = @import("headless").protocol.COMPANION_FILES_CAPABILITY;
const add = @import("chat_catalogs.zig").append;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

pub const DEFAULT_ACTIVITY_LIMIT = 50;
pub const MAX_ACTIVITY_LIMIT = 500;
pub const MAX_ACTIVITY_EVENTS = 1000;
pub const MAX_MEMORY_BODY = 64 * 1024;
pub const MAX_TOPIC_NAME = 64;
pub const MAX_TOPICS = 64;
pub const MAX_JOURNAL = 14;
pub const MAX_CARDS = 200;
pub const MAX_CREW = 512;
pub const MAX_ASK_BYTES = 16 * 1024;
pub const MAX_SKILLS = 64;
pub const MAX_SKILL_NAME = 64;
pub const MAX_SKILL_CONTENT = 64 * 1024;
pub const FILES_PAGE = 40;
pub const MAX_FILES = 1000;

/// One activity line (`activity/*.jsonl`), newest first. Empty strings mean "not set".
pub const ActivityEvent = struct {
    ts_ms: i64 = 0,
    /// `chat_opened`, `crew_result`, `routine_run`, `approval_requested`, `approval_resolved`, `wake`, `error`, or newer.
    kind: []const u8 = "",
    summary: []const u8 = "",
    thread_id: []const u8 = "",
    workspace_id: []const u8 = "",
    routine_id: []const u8 = "",
    approval_id: []const u8 = "",
    outcome: []const u8 = "",
};
/// `has_more`: the last page was full, so an older page (`before_ms`) may exist.
pub const ActivityView = struct {
    companion_id: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    has_more: bool = false,
    events: []const ActivityEvent = &.{},
    @"error": ?h.LocalError = null,
};
pub const MemoryTopic = struct { name: []const u8, body: []const u8 = "", fingerprint: []const u8 = "" };
/// Fingerprints of SOUL.md, USER.md and MEMORY.md; empty on a host without them.
pub const MemoryFingerprints = struct { soul: []const u8 = "", user: []const u8 = "", memory: []const u8 = "" };
pub const JournalEntry = struct { date: []const u8, body: []const u8 = "" };
/// The companion's memory folder: SOUL.md, USER.md, MEMORY.md, topics and the newest 14 journal days.
pub const MemoryView = struct {
    companion_id: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    soul: []const u8 = "",
    user: []const u8 = "",
    memory: []const u8 = "",
    topics: []const MemoryTopic = &.{},
    journal: []const JournalEntry = &.{},
    fingerprints: MemoryFingerprints = .{},
    @"error": ?h.LocalError = null,
};
/// One of the companion's private skills. `problem` (`invalid_frontmatter`, `name_mismatch`,
/// `too_large`, `invalid_utf8`, `unreadable`, or newer) marks a file that needs fixing.
pub const Skill = struct {
    name: []const u8,
    description: []const u8 = "",
    path: []const u8 = "",
    /// Lives in the companion's older `.agents/skills` folder.
    legacy: bool = false,
    /// Files in the skill folder besides SKILL.md.
    other_files: i64 = 0,
    /// Null when the host could not read the file whole.
    fingerprint: ?[]const u8 = null,
    problem: ?[]const u8 = null,
};
/// The SKILL.md on screen. Only `companion_skill_open` and this phone's own save replace its
/// `content` and `fingerprint`; when the listed skill's `fingerprint` differs (or the skill is
/// gone), the file changed on the host and the platform offers a reload (open it again).
/// `fingerprint` is empty until the content arrived.
pub const OpenedSkill = struct {
    name: []const u8,
    path: []const u8 = "",
    legacy: bool = false,
    content: []const u8 = "",
    fingerprint: []const u8 = "",
    loading: bool = false,
    @"error": ?h.LocalError = null,
};
/// `total` counts every skill on the host, including those past the first 64.
/// `supported` is false on a host without `companion.skills.v1`: nothing is requested there.
pub const SkillsView = struct {
    companion_id: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    supported: bool = false,
    skills: []const Skill = &.{},
    total: i64 = 0,
    opened: ?OpenedSkill = null,
    @"error": ?h.LocalError = null,
};
/// One file or picture shared in the companion's chat (its latest share), newest first.
pub const SharedFile = struct {
    /// Stable identity, for list keys.
    key: []const u8,
    /// `path`, `image`, `attachment`, or newer.
    kind: []const u8 = "",
    name: []const u8 = "",
    /// Absolute path on the companion's host for `path`, and for an `image` the host keeps no copy of
    /// (open that one by its message and `image_index` all the same); else empty.
    path: []const u8 = "",
    /// Empty when unknown.
    mime: []const u8 = "",
    size: ?i64 = null,
    /// `companion`, `user`, or `other` (then `sender_name` says who).
    shared_by: []const u8 = "",
    sender_name: []const u8 = "",
    shared_at_ms: ?i64 = null,
    /// Shared in an earlier conversation of this companion.
    earlier: bool = false,
    workspace_id: []const u8 = "",
    local_thread_id: []const u8 = "",
    message_id: []const u8 = "",
    /// `image`: which of the message's images.
    image_index: ?i64 = null,
    /// `attachment`: its id, else empty.
    attachment_id: []const u8 = "",
    /// `available`, `missing`, or `elsewhere` (not a file this host serves: show the row only
    /// when another paired device has `path`, else hide it).
    state: []const u8 = "",
};
/// `supported` is false on a host without `companion.files.v1`: nothing is requested there.
/// `loading` is the first page, `loading_more` a later one; after a failed later page the rows
/// stay, `error` is set and `companion_files_more` tries again.
pub const FilesView = struct {
    companion_id: []const u8 = "",
    /// The filter: empty (all), `companion` or `user`.
    shared_by: []const u8 = "",
    loaded: bool = false,
    loading: bool = false,
    loading_more: bool = false,
    supported: bool = false,
    has_more: bool = false,
    files: []const SharedFile = &.{},
    @"error": ?h.LocalError = null,
};
/// One needs-you card. `kind` is `approval`, `routine_proposal`, `workspace_request`,
/// `self_change` (R5: the companion asks to raise its own autonomy or routines setting;
/// resolve with `companion_self_change_resolve`), or newer; `id` is the card's own id (else its approval,
/// request or schedule id). `detail_json` is the daemon's whole card as JSON text,
/// for fields this model does not name.
pub const NeedsYouCard = struct {
    kind: []const u8,
    id: []const u8 = "",
    companion_id: []const u8 = "",
    title: []const u8 = "",
    summary: []const u8 = "",
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    turn_id: []const u8 = "",
    approval_id: []const u8 = "",
    schedule_id: []const u8 = "",
    request_id: []const u8 = "",
    /// `approval`: the tool call to pass to `chat.turn.approve`.
    call_id: []const u8 = "",
    /// `approval`: `summary` leaves something out and says so. Then the card offers Deny and Open.
    cut: bool = false,
    /// `routine_proposal`: cron text and prompt.
    schedule: []const u8 = "",
    prompt: []const u8 = "",
    /// `workspace_request`.
    workspace_label: []const u8 = "",
    reason: []const u8 = "",
    /// `decision`: durable pending user decision fields.
    decision_id: []const u8 = "",
    waiting_on: []const u8 = "",
    relevance: []const u8 = "",
    /// The machine `thread_id` lives on; null when it is this host.
    host: ?c.LinkHost = null,
    created_at_ms: i64 = 0,
    detail_json: []const u8 = "{}",
};
/// What waits for the human: `approvals`, `requests` (routines, workspace access, changes the
/// companion asks for), `decisions` (in prose) and `questions` (forms). `total` is their union.
pub const NeedsYouCounts = struct { approvals: i64 = 0, requests: i64 = 0, decisions: i64 = 0, questions: i64 = 0, total: i64 = 0 };
/// `companion_id` null lists every companion's cards (the global Needs-you section).
/// `counts` is the host's own count for that filter, null from an older host.
pub const NeedsYouView = struct {
    companion_id: ?[]const u8 = null,
    loaded: bool = false,
    loading: bool = false,
    cards: []const NeedsYouCard = &.{},
    @"error": ?h.LocalError = null,
    counts: ?NeedsYouCounts = null,
};
pub const AvatarRing = c.AvatarRing;
pub const CrewSummary = c.CrewSummary;

/// One crew chat of any companion (a `chat_links` row whose parent is a companion thread).
/// `attention` is the daemon's string (`approval`, `running`, …), `needs_you` for `true`, else empty.
pub const CrewEntry = struct {
    companion_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    title: []const u8 = "",
    provider: []const u8 = "",
    status: []const u8 = "",
    status_label: []const u8 = "",
    attention: []const u8 = "",
    needs_you: bool = false,
    started_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    /// The machine the chat runs on; null when it is this host.
    host: ?c.LinkHost = null,
};
/// Per-companion crew summary for sidebar/header avatar rings and labels.
pub const CompanionCrewSummary = struct {
    companion_id: []const u8,
    summary: CrewSummary = .{},
};
/// `last_asked` is the latest successful `companion_ask`, for the originating chat's "Asked <Name>" chip.
pub const CrewIndexView = struct {
    loaded: bool = false,
    loading: bool = false,
    crew: []const CrewEntry = &.{},
    summaries: []const CompanionCrewSummary = &.{},
    last_asked: ?Asked = null,
    @"error": ?h.LocalError = null,
};
/// The latest successful `companion_ask`, for the "Asked <Name>" chip: the asking chat
/// (empty without one) and the daemon's `status` (`started`, `queued` or `deferred`).
pub const Asked = struct { intent_id: []const u8, companion_id: []const u8, workspace_id: []const u8 = "", thread_id: []const u8 = "", status: []const u8 = "", turn_id: []const u8 = "" };

const Read = struct {
    rpc_id: ?u64 = null,
    intent_id: []const u8 = "",
    dirty: bool = false,
    /// The read in flight is an older page (activity, files) to append.
    older: bool = false,
    limit: u32 = DEFAULT_ACTIVITY_LIMIT,
};

/// A skill save or removal in flight. For a save, `base` is the open copy's fingerprint when it was sent: the save
/// becomes the open copy only if nothing else replaced that in the meantime.
const SkillEdit = struct { intent_id: []const u8, name: []const u8, content: []const u8, base: []const u8 };

pub const State = struct {
    activity: ActivityView = .{},
    memory: MemoryView = .{},
    /// `supported` is filled in by `skillsView`.
    skills: SkillsView = .{},
    skill_edits: []const SkillEdit = &.{},
    /// `supported` and `has_more` are filled in by `filesView`.
    files: FilesView = .{},
    /// Where the next page of `files` starts; empty when there is none.
    files_cursor: []const u8 = "",
    needs_you: NeedsYouView = .{},
    crew_index: CrewIndexView = .{},
    /// Asks in flight, by intent id.
    asks: []const Asked = &.{},
    activity_read: Read = .{},
    memory_read: Read = .{},
    skills_read: Read = .{},
    skill_open: Read = .{},
    files_read: Read = .{},
    needs_read: Read = .{},
    crew_read: Read = .{},
};

const reads = [_][]const u8{ "companion_activity_refresh", "companion_memory_refresh", "companion_needs_you_refresh", "companion_crew_index_refresh", "companion_skills_refresh", "companion_skill_open", "companion_files_refresh", "companion_files_more" };
const writes = [_][]const u8{ "companion_memory_write", "companion_memory_undo", "companion_skill_write", "companion_skill_remove", "companion_routine_resolve", "companion_access_resolve", "companion_self_change_resolve", "companion_decision_update", "companion_ask" };

const ActivityRefresh = struct { id: []const u8, limit: ?u32 = null, before_ms: ?i64 = null };
const Id = struct { id: []const u8 };
const NeedsRefresh = struct { id: ?[]const u8 = null };
const MemoryWrite = struct { id: []const u8, file: []const u8, body: []const u8, expected_fingerprint: ?[]const u8 = null };
const MemoryUndo = struct { id: []const u8, memory_id: []const u8 };
const FilesRefresh = struct { id: []const u8, shared_by: []const u8 = "" };
const SkillName = struct { id: []const u8, name: []const u8 };
const SkillWrite = struct { id: []const u8, name: []const u8, content: []const u8, expected_fingerprint: ?[]const u8 = null };
const RoutineResolve = struct { id: []const u8, schedule_id: []const u8, approve: bool };
const SelfChangeResolve = struct { id: []const u8, request_id: []const u8, approve: bool };
const AccessResolve = struct { id: []const u8, request_id: []const u8, action: []const u8 };
const DecisionUpdate = struct { id: []const u8, decision_id: []const u8, action: []const u8, snooze_ms: ?i64 = null, note: ?[]const u8 = null };
const Ask = struct { id: []const u8, text: []const u8, workspace_id: ?[]const u8 = null, thread_id: ?[]const u8 = null };

pub fn owns(tag: []const u8) bool {
    for (reads) |t| if (eq(t, tag)) return true;
    for (writes) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "companion_activity_refresh")) return "id limit before_ms";
    if (eq(context, "companion_memory_refresh")) return "id";
    if (eq(context, "companion_needs_you_refresh")) return "id";
    if (eq(context, "companion_crew_index_refresh")) return "";
    if (eq(context, "companion_memory_write")) return "id file body expected_fingerprint";
    if (eq(context, "companion_memory_undo")) return "id memory_id";
    if (eq(context, "companion_skills_refresh") or eq(context, "companion_files_more")) return "id";
    if (eq(context, "companion_files_refresh")) return "id shared_by";
    if (eq(context, "companion_skill_open") or eq(context, "companion_skill_remove")) return "id name";
    if (eq(context, "companion_skill_write")) return "id name content expected_fingerprint";
    if (eq(context, "companion_routine_resolve")) return "id schedule_id approve";
    if (eq(context, "companion_access_resolve")) return "id request_id action";
    if (eq(context, "companion_self_change_resolve")) return "id request_id approve";
    if (eq(context, "companion_decision_update")) return "id decision_id action snooze_ms note";
    if (eq(context, "companion_ask")) return "id text workspace_id thread_id";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "companion_activity_refresh")) {
        _ = try h.decode(ActivityRefresh, a, event);
    } else if (eq(tag, "companion_memory_refresh") or eq(tag, "companion_skills_refresh") or eq(tag, "companion_files_more")) {
        _ = try h.decode(Id, a, event);
    } else if (eq(tag, "companion_files_refresh")) {
        _ = try h.decode(FilesRefresh, a, event);
    } else if (eq(tag, "companion_skill_open") or eq(tag, "companion_skill_remove")) {
        _ = try h.decode(SkillName, a, event);
    } else if (eq(tag, "companion_skill_write")) {
        _ = try h.decode(SkillWrite, a, event);
    } else if (eq(tag, "companion_needs_you_refresh")) {
        _ = try h.decode(NeedsRefresh, a, event);
    } else if (eq(tag, "companion_memory_write")) {
        _ = try h.decode(MemoryWrite, a, event);
    } else if (eq(tag, "companion_memory_undo")) {
        _ = try h.decode(MemoryUndo, a, event);
    } else if (eq(tag, "companion_routine_resolve")) {
        _ = try h.decode(RoutineResolve, a, event);
    } else if (eq(tag, "companion_access_resolve")) {
        _ = try h.decode(AccessResolve, a, event);
    } else if (eq(tag, "companion_self_change_resolve")) {
        _ = try h.decode(SelfChangeResolve, a, event);
    } else if (eq(tag, "companion_decision_update")) {
        _ = try h.decode(DecisionUpdate, a, event);
    } else if (eq(tag, "companion_ask")) {
        _ = try h.decode(Ask, a, event);
    }
}

/// Called by `companion.intent` after the online check.
pub fn intent(tx: *h.Transaction, tag: []const u8, id: []const u8, event: V) E!void {
    const a = tx.allocator();
    const s = &tx.state.companion;
    const ps = &s.panels;
    for (reads) |t| if (eq(t, tag)) {
        if (!c.scoped(&tx.state, "chat:read")) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't read chats on this host."));
        if (eq(tag, "companion_crew_index_refresh")) {
            if (ps.crew_read.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
            return requestCrew(tx, id);
        }
        if (eq(tag, "companion_needs_you_refresh")) {
            const r = try h.decode(NeedsRefresh, a, event);
            if (r.id) |cid| if (!c.ref(cid)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
            if (ps.needs_read.rpc_id != null and sameFilter(ps.needs_you.companion_id, r.id)) return c.receipt(tx, id, "succeeded", null);
            if (!sameFilter(ps.needs_you.companion_id, r.id)) ps.needs_you = .{ .companion_id = r.id };
            return requestNeeds(tx, id);
        }
        if (eq(tag, "companion_memory_refresh")) {
            const r = try h.decode(Id, a, event);
            if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
            if (ps.memory_read.rpc_id != null and eq(ps.memory.companion_id, r.id)) return c.receipt(tx, id, "succeeded", null);
            if (!eq(ps.memory.companion_id, r.id)) ps.memory = .{ .companion_id = r.id };
            return requestMemory(tx, id);
        }
        if (eq(tag, "companion_skills_refresh")) {
            const r = try h.decode(Id, a, event);
            if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
            showSkills(tx, r.id);
            if (!skillsSupported(&tx.state)) return c.receipt(tx, id, "failed", SKILLS_UNSUPPORTED);
            if (ps.skills_read.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
            return requestSkills(tx, id);
        }
        if (eq(tag, "companion_skill_open")) {
            const r = try h.decode(SkillName, a, event);
            if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
            if (!isValidSkillName(r.name)) return c.receipt(tx, id, "failed", skillFailure("skill_name_invalid"));
            showSkills(tx, r.id);
            if (!skillsSupported(&tx.state)) return c.receipt(tx, id, "failed", SKILLS_UNSUPPORTED);
            const same = ps.skills.opened != null and eq(ps.skills.opened.?.name, r.name);
            if (same and ps.skill_open.rpc_id != null) return c.receipt(tx, id, "succeeded", null);
            // Opening the skill on screen again reloads it; its text stays until the reply.
            if (!same) ps.skills.opened = .{ .name = r.name };
            return requestSkill(tx, id);
        }
        if (eq(tag, "companion_files_refresh")) {
            const r = try h.decode(FilesRefresh, a, event);
            if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
            if (!isValidFilesFilter(r.shared_by)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Choose all files, the companion's or yours."));
            showFiles(tx, r.id, r.shared_by);
            if (filesRefusal(&tx.state)) |err| {
                // The panel says `unsupported` by itself.
                if (filesSupported(&tx.state)) {
                    ps.files.@"error" = err;
                    tx.changed = true;
                }
                return c.receipt(tx, id, "failed", err);
            }
            if (ps.files.loading) return c.receipt(tx, id, "succeeded", null);
            return requestFiles(tx, id, false);
        }
        if (eq(tag, "companion_files_more")) {
            const r = try h.decode(Id, a, event);
            if (filesRefusal(&tx.state)) |err| return c.receipt(tx, id, "failed", err);
            // Nothing to add: a page is on its way, this was the last one, or another companion's list is shown.
            if (!eq(ps.files.companion_id, r.id) or ps.files_read.rpc_id != null or ps.files_cursor.len == 0) return c.receipt(tx, id, "succeeded", null);
            return requestFiles(tx, id, true);
        }
        // companion_activity_refresh
        const r = try h.decode(ActivityRefresh, a, event);
        if (!c.ref(r.id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
        const limit = r.limit orelse DEFAULT_ACTIVITY_LIMIT;
        if (limit == 0 or limit > MAX_ACTIVITY_LIMIT) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Ask for 1 to 500 activity lines."));
        if (r.before_ms) |b| if (b <= 0) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That page of activity can't be read."));
        const same = eq(ps.activity.companion_id, r.id);
        if (same and ps.activity_read.rpc_id != null and (r.before_ms == null) == !ps.activity_read.older) return c.receipt(tx, id, "succeeded", null);
        if (!same) ps.activity = .{ .companion_id = r.id };
        return requestActivity(tx, id, limit, r.before_ms);
    };
    // Writes.
    if (!c.scoped(&tx.state, "chat:write")) return c.receipt(tx, id, "failed", c.failure("insufficient_scope", "This phone can't change companions on this host."));
    if (!s.view.supported) return c.receipt(tx, id, "failed", c.failure("unsupported", "Update verde on the computer to use companions."));
    if (s.ops.len >= c.MAX_OPS) return c.receipt(tx, id, "failed", c.failure("busy", "Still saving earlier changes. Try again shortly."));
    const companion_id = p.s(event, "id");
    if (!c.ref(companion_id)) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
    if (s.view.loaded and c.find(s.view.companions, companion_id) == null) return c.receipt(tx, id, "failed", c.failure("not_found", "This companion no longer exists."));
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "id", .{ .string = companion_id });
    var rpc_id: u64 = 0;
    if (eq(tag, "companion_memory_write")) {
        const r = try h.decode(MemoryWrite, a, event);
        if (!isValidMemoryFile(r.file)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Choose SOUL, USER, MEMORY or a topic name."));
        if (r.body.len > MAX_MEMORY_BODY or !std.unicode.utf8ValidateSlice(r.body)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Keep each memory file under 64 KB."));
        try params.put(a, "file", .{ .string = r.file });
        try params.put(a, "body", .{ .string = r.body });
        if (r.expected_fingerprint) |fingerprint| try params.put(a, "expected_fingerprint", .{ .string = fingerprint });
        rpc_id = try rpc.request(tx, "companion.memory.write", V{ .object = params }, c.write);
    } else if (eq(tag, "companion_memory_undo")) {
        const r = try h.decode(MemoryUndo, a, event);
        if (!c.ref(r.memory_id) or r.memory_id.len > 64) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That memory can't be undone."));
        try params.put(a, "memory_id", .{ .string = r.memory_id });
        rpc_id = try rpc.request(tx, "companion.memory.undo", V{ .object = params }, c.write);
    } else if (eq(tag, "companion_skill_write")) {
        const r = try h.decode(SkillWrite, a, event);
        if (!skillsSupported(&tx.state)) return c.receipt(tx, id, "failed", SKILLS_UNSUPPORTED);
        if (!isValidSkillName(r.name)) return c.receipt(tx, id, "failed", skillFailure("skill_name_invalid"));
        if (r.content.len > MAX_SKILL_CONTENT) return c.receipt(tx, id, "failed", skillFailure("skill_too_large"));
        if (!std.unicode.utf8ValidateSlice(r.content)) return c.receipt(tx, id, "failed", skillFailure("skill_content_invalid"));
        try params.put(a, "name", .{ .string = r.name });
        try params.put(a, "content", .{ .string = r.content });
        if (r.expected_fingerprint) |fingerprint| try params.put(a, "expected_fingerprint", .{ .string = fingerprint });
        rpc_id = try rpc.request(tx, "companion.skill.write", V{ .object = params }, c.write);
        if (openedSkill(ps, companion_id, r.name)) |opened|
            try add(SkillEdit, a, &ps.skill_edits, .{ .intent_id = id, .name = r.name, .content = r.content, .base = opened.fingerprint });
    } else if (eq(tag, "companion_skill_remove")) {
        const r = try h.decode(SkillName, a, event);
        if (!skillsSupported(&tx.state)) return c.receipt(tx, id, "failed", SKILLS_UNSUPPORTED);
        if (!isValidSkillName(r.name)) return c.receipt(tx, id, "failed", skillFailure("skill_name_invalid"));
        try params.put(a, "name", .{ .string = r.name });
        rpc_id = try rpc.request(tx, "companion.skill.remove", V{ .object = params }, c.write);
        try add(SkillEdit, a, &ps.skill_edits, .{ .intent_id = id, .name = r.name, .content = "", .base = "" });
    } else if (eq(tag, "companion_routine_resolve")) {
        const r = try h.decode(RoutineResolve, a, event);
        if (!c.ref(r.schedule_id)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That routine proposal can't be found."));
        try params.put(a, "schedule_id", .{ .string = r.schedule_id });
        try params.put(a, "approve", .{ .bool = r.approve });
        rpc_id = try rpc.request(tx, "companion.routine.resolve", V{ .object = params }, c.write);
    } else if (eq(tag, "companion_access_resolve")) {
        const r = try h.decode(AccessResolve, a, event);
        if (!c.ref(r.request_id)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That workspace request can't be found."));
        if (!isValidAccessAction(r.action)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Choose allow once, add or deny."));
        try params.put(a, "request_id", .{ .string = r.request_id });
        try params.put(a, "action", .{ .string = r.action });
        rpc_id = try rpc.request(tx, "companion.access.resolve", V{ .object = params }, c.write);
    } else if (eq(tag, "companion_self_change_resolve")) {
        const r = try h.decode(SelfChangeResolve, a, event);
        if (!c.ref(r.request_id)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That change request can't be found."));
        try params.put(a, "request_id", .{ .string = r.request_id });
        try params.put(a, "approve", .{ .bool = r.approve });
        rpc_id = try rpc.request(tx, "companion.self_change.resolve", V{ .object = params }, c.write);
    } else if (eq(tag, "companion_decision_update")) {
        const r = try h.decode(DecisionUpdate, a, event);
        if (!c.ref(r.decision_id)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "That pending decision can't be found."));
        if (!isValidDecisionAction(r.action)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Choose snooze, unsnooze, dismiss or retire."));
        var dparams: std.json.ObjectMap = .empty;
        try dparams.put(a, "companion_id", .{ .string = companion_id });
        try dparams.put(a, "id", .{ .string = r.decision_id });
        try dparams.put(a, "action", .{ .string = r.action });
        if (r.snooze_ms) |ms| try dparams.put(a, "snooze_ms", .{ .integer = ms });
        if (r.note) |note| try dparams.put(a, "note", .{ .string = note });
        rpc_id = try rpc.request(tx, "companion.decision.update", V{ .object = dparams }, c.write);
    } else {
        // companion_ask
        const r = try h.decode(Ask, a, event);
        if (c.blank(r.text) or r.text.len > MAX_ASK_BYTES or !std.unicode.utf8ValidateSlice(r.text)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Write a message of up to 16 KB."));
        // The asking chat is optional, but both ids or neither.
        if ((r.workspace_id == null) != (r.thread_id == null)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Ask from an open chat."));
        // It runs in the companion's chat and can't carry a level.
        for (s.view.companions) |item| if (eq(item.id, companion_id) and @import("chat.zig").superviseWaits(&tx.state, item.thread_id)) {
            @import("chat_index.zig").need(tx);
            return c.receipt(tx, id, "failed", c.still_saving);
        };
        try params.put(a, "text", .{ .string = r.text });
        if (r.workspace_id) |w| {
            if (!c.ref(w) or !c.ref(r.thread_id.?)) return c.receipt(tx, id, "failed", c.failure("invalid_params", "Ask from an open chat."));
            var context: std.json.ObjectMap = .empty;
            try context.put(a, "workspace_id", .{ .string = w });
            try context.put(a, "thread_id", .{ .string = r.thread_id.? });
            try params.put(a, "context", .{ .object = context });
        }
        rpc_id = try rpc.request(tx, "companion.ask", V{ .object = params }, c.write);
        // Remember where the ask came from for the chip; settled in `mutated`.
        try add(Asked, a, &ps.asks, .{ .intent_id = id, .companion_id = companion_id, .workspace_id = r.workspace_id orelse "", .thread_id = r.thread_id orelse "" });
    }
    try c.started(tx, id, tag, companion_id, rpc_id);
}

/// `companion.zig` forwards each finished panel write (see `owns`).
pub fn mutated(tx: *h.Transaction, op: c.Op, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const ps = &s.panels;
    const a = tx.allocator();
    if (eq(op.kind, "companion_skill_write") or eq(op.kind, "companion_skill_remove")) return skillMutated(tx, op, result);
    var asked: ?Asked = null;
    if (eq(op.kind, "companion_ask")) {
        var rest: []const Asked = &.{};
        for (ps.asks) |item| {
            if (eq(item.intent_id, op.intent_id)) asked = item else try add(Asked, a, &rest, item);
        }
        ps.asks = rest;
    }
    if (result.@"error") |e| {
        if (c.unsupported(e)) s.view.supported = false;
        var failure = c.named(e);
        if (eq(failure.code, "memory_conflict")) failure.message = "This memory file changed since you opened it. Reload it before saving.";
        c.receipt(tx, op.intent_id, "failed", failure);
        // The card or memory line may already be gone: show the daemon's current state.
        markAfterWrite(ps, op);
        s.dirty = true;
        return;
    }
    const v = result.value orelse .null;
    if (try c.parseCompanion(a, p.get(v, "companion"), "")) |row| try c.upsertRow(tx, row);
    if (p.num(p.get(v, "revision"))) |r| if (r > s.view.revision) {
        s.view.revision = r;
    };
    if (asked) |item| {
        var done = item;
        done.status = p.s(v, "status");
        done.turn_id = p.s(v, "turn_id");
        ps.crew_index.last_asked = done;
    }
    markAfterWrite(ps, op);
    // Needs-you counts and scope live on the row.
    if (!eq(op.kind, "companion_memory_write") and !eq(op.kind, "companion_ask")) s.dirty = true;
    c.receipt(tx, op.intent_id, "succeeded", null);
}

fn markAfterWrite(ps: *State, op: c.Op) void {
    if ((eq(op.kind, "companion_memory_write") or eq(op.kind, "companion_memory_undo")) and eq(ps.memory.companion_id, op.companion_id)) ps.memory_read.dirty = true;
    if (eq(op.kind, "companion_routine_resolve") or eq(op.kind, "companion_access_resolve") or eq(op.kind, "companion_self_change_resolve") or eq(op.kind, "companion_decision_update")) ps.needs_read.dirty = true;
    if (eq(ps.activity.companion_id, op.companion_id) and !eq(op.kind, "companion_ask")) ps.activity_read.dirty = true;
}

/// Handles a panel read's result; false when `result` is not one.
pub fn readResult(tx: *h.Transaction, r: rpc.Result) E!bool {
    const ps = &tx.state.companion.panels;
    if (ps.activity_read.rpc_id != null and ps.activity_read.rpc_id.? == r.id) {
        try activityRead(tx, r);
    } else if (ps.memory_read.rpc_id != null and ps.memory_read.rpc_id.? == r.id) {
        try memoryRead(tx, r);
    } else if (ps.skills_read.rpc_id != null and ps.skills_read.rpc_id.? == r.id) {
        try skillsRead(tx, r);
    } else if (ps.skill_open.rpc_id != null and ps.skill_open.rpc_id.? == r.id) {
        skillRead(tx, r);
    } else if (ps.files_read.rpc_id != null and ps.files_read.rpc_id.? == r.id) {
        try filesRead(tx, r);
    } else if (ps.needs_read.rpc_id != null and ps.needs_read.rpc_id.? == r.id) {
        try needsRead(tx, r);
    } else if (ps.crew_read.rpc_id != null and ps.crew_read.rpc_id.? == r.id) {
        try crewRead(tx, r);
    } else return false;
    return true;
}

/// Live sync: a `companions` change re-reads every loaded panel. The open skill is left
/// alone: an editor may be on it, and the re-read list shows that it changed.
pub fn topicChanged(tx: *h.Transaction) void {
    const ps = &tx.state.companion.panels;
    ps.activity_read.dirty = true;
    ps.memory_read.dirty = true;
    ps.skills_read.dirty = true;
    ps.needs_read.dirty = true;
    ps.crew_read.dirty = true;
}

/// Re-reads dirty panels the platform has loaded, one read each at a time.
pub fn relistIfDirty(tx: *h.Transaction) E!void {
    const ps = &tx.state.companion.panels;
    const ready = c.online(&tx.state) and c.scoped(&tx.state, "chat:read");
    if (settle(&ps.activity_read, ps.activity.loaded, ready)) {
        // Keep as many lines as are shown, newest first.
        const shown: u32 = @intCast(@min(ps.activity.events.len, MAX_ACTIVITY_LIMIT));
        try requestActivity(tx, "", @max(shown, DEFAULT_ACTIVITY_LIMIT), null);
    }
    if (settle(&ps.memory_read, ps.memory.loaded, ready)) try requestMemory(tx, "");
    if (settle(&ps.skills_read, ps.skills.loaded, ready and skillsSupported(&tx.state))) try requestSkills(tx, "");
    if (settle(&ps.needs_read, ps.needs_you.loaded, ready)) try requestNeeds(tx, "");
    if (settle(&ps.crew_read, ps.crew_index.loaded, ready)) try requestCrew(tx, "");
}

/// True when a dirty, loaded panel should be read now; an unloaded one just forgets the change.
fn settle(r: *Read, loaded: bool, ready: bool) bool {
    if (!r.dirty or r.rpc_id != null) return false;
    if (!loaded) {
        r.dirty = false;
        return false;
    }
    return ready;
}

pub fn active(s: *const c.State) bool {
    const ps = &s.panels;
    return ps.activity.loaded or ps.memory.loaded or ps.skills.companion_id.len > 0 or ps.files.companion_id.len > 0 or ps.needs_you.loaded or ps.crew_index.loaded or ps.activity_read.rpc_id != null or ps.memory_read.rpc_id != null or ps.needs_read.rpc_id != null or ps.crew_read.rpc_id != null or ps.crew_index.last_asked != null;
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    const ps = &state.companion.panels;
    if (eq(selector, "companion_activity")) return try h.parseLimit(a, try h.encode(a, ps.activity), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_memory")) return try h.parseLimit(a, try h.encode(a, ps.memory), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_skills")) return try h.parseLimit(a, try h.encode(a, skillsView(state)), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_files")) return try h.parseLimit(a, try h.encode(a, filesView(state)), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_needs_you")) return try h.parseLimit(a, try h.encode(a, ps.needs_you), h.MAX_HTTP_INPUT);
    if (eq(selector, "companion_crew_index")) return try h.parseLimit(a, try h.encode(a, ps.crew_index), h.MAX_HTTP_INPUT);
    return null;
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State, host_changed: bool, out: *[]const []const u8) E!void {
    const x = &before.companion.panels;
    const y = &after.companion.panels;
    if (host_changed or !clone.equal(ActivityView, x.activity, y.activity)) try add([]const u8, a, out, "companion_activity");
    if (host_changed or !clone.equal(MemoryView, x.memory, y.memory)) try add([]const u8, a, out, "companion_memory");
    if (host_changed or !clone.equal(SkillsView, skillsView(before), skillsView(after))) try add([]const u8, a, out, "companion_skills");
    if (host_changed or !clone.equal(FilesView, filesView(before), filesView(after))) try add([]const u8, a, out, "companion_files");
    if (host_changed or !clone.equal(NeedsYouView, x.needs_you, y.needs_you)) try add([]const u8, a, out, "companion_needs_you");
    if (host_changed or !clone.equal(CrewIndexView, x.crew_index, y.crew_index)) try add([]const u8, a, out, "companion_crew_index");
}

// ---- Reads ----

fn begin(tx: *h.Transaction, rd: *Read, intent_id: []const u8) void {
    // A superseded read settles: the new one answers it too.
    if (rd.rpc_id != null and rd.intent_id.len > 0 and !eq(rd.intent_id, intent_id)) c.receipt(tx, rd.intent_id, "succeeded", null);
    rd.intent_id = intent_id;
    rd.dirty = false;
    tx.changed = true;
    c.receipt(tx, intent_id, "pending", null);
}

fn requestActivity(tx: *h.Transaction, intent_id: []const u8, limit: u32, before_ms: ?i64) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    begin(tx, &ps.activity_read, intent_id);
    ps.activity.loading = true;
    ps.activity_read.older = before_ms != null;
    ps.activity_read.limit = limit;
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "id", .{ .string = ps.activity.companion_id });
    try params.put(a, "limit", .{ .integer = limit });
    if (before_ms) |b| try params.put(a, "before_ms", .{ .integer = b });
    ps.activity_read.rpc_id = try rpc.request(tx, "companion.activity.list", V{ .object = params }, c.read);
}

fn requestMemory(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ps = &tx.state.companion.panels;
    begin(tx, &ps.memory_read, intent_id);
    ps.memory.loading = true;
    ps.memory_read.rpc_id = try rpc.request(tx, "companion.memory.read", .{ .id = ps.memory.companion_id }, c.read);
}

fn requestNeeds(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    begin(tx, &ps.needs_read, intent_id);
    ps.needs_you.loading = true;
    var params: std.json.ObjectMap = .empty;
    if (ps.needs_you.companion_id) |cid| try params.put(a, "id", .{ .string = cid });
    ps.needs_read.rpc_id = try rpc.request(tx, "companion.needs_you.list", V{ .object = params }, c.read);
}

fn requestCrew(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ps = &tx.state.companion.panels;
    begin(tx, &ps.crew_read, intent_id);
    ps.crew_index.loading = true;
    ps.crew_read.rpc_id = try rpc.request(tx, "companion.crew.list", .{}, c.read);
}

/// Clears the read and returns its intent id; on an error, records it and settles the receipt.
fn finish(tx: *h.Transaction, rd: *Read, r: rpc.Result, loading: *bool, err_slot: *?h.LocalError) ?[]const u8 {
    const id = rd.intent_id;
    rd.rpc_id = null;
    rd.intent_id = "";
    loading.* = false;
    if (r.@"error") |e| {
        if (c.unsupported(e)) tx.state.companion.view.supported = false;
        err_slot.* = c.named(e);
        c.receipt(tx, id, "failed", err_slot.*);
        return null;
    }
    err_slot.* = null;
    return id;
}

fn unreadable(tx: *h.Transaction, id: []const u8, err_slot: *?h.LocalError) void {
    err_slot.* = c.failure("invalid_response", "The host returned an unreadable companion reply.");
    c.receipt(tx, id, "failed", err_slot.*);
}

fn activityRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    const older = ps.activity_read.older;
    const limit = ps.activity_read.limit;
    const id = finish(tx, &ps.activity_read, r, &ps.activity.loading, &ps.activity.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "events") != .array) return unreadable(tx, id, &ps.activity.@"error");
    var events: []const ActivityEvent = if (older) ps.activity.events else &.{};
    const rows = p.rows(p.get(v, "events"));
    for (rows) |row| {
        if (events.len >= MAX_ACTIVITY_EVENTS) break;
        if (row != .object) continue;
        const kind = p.s(row, "kind");
        const outcome = p.s(row, "outcome");
        // Old activity logs can contain the full private result. Keep only
        // a generic update with its timestamp for before_ms pagination.
        if (eq(kind, "crew_result") and (eq(outcome, "blocked") or eq(outcome, "failed"))) {
            try add(ActivityEvent, a, &events, .{ .ts_ms = p.num(p.get(row, "ts_ms")) orelse 0, .kind = kind, .summary = "Crew update" });
            continue;
        }
        try add(ActivityEvent, a, &events, .{
            .ts_ms = p.num(p.get(row, "ts_ms")) orelse 0,
            .kind = kind,
            .summary = p.s(row, "summary"),
            .thread_id = p.s(row, "thread_id"),
            .workspace_id = p.s(row, "workspace_id"),
            .routine_id = p.s(row, "routine_id"),
            .approval_id = p.s(row, "approval_id"),
            .outcome = outcome,
        });
    }
    ps.activity.events = events;
    ps.activity.has_more = rows.len >= limit and events.len < MAX_ACTIVITY_EVENTS;
    ps.activity.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

fn memoryRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    const id = finish(tx, &ps.memory_read, r, &ps.memory.loading, &ps.memory.@"error") orelse return;
    const v = r.value orelse .null;
    if (v != .object) return unreadable(tx, id, &ps.memory.@"error");
    var topics: []const MemoryTopic = &.{};
    for (p.rows(p.get(v, "topics"))) |row| {
        if (topics.len >= MAX_TOPICS) break;
        const name = p.s(row, "name");
        if (name.len == 0) continue;
        try add(MemoryTopic, a, &topics, .{ .name = name, .body = p.s(row, "body"), .fingerprint = p.s(row, "fingerprint") });
    }
    var journal: []const JournalEntry = &.{};
    for (p.rows(p.get(v, "journal"))) |row| {
        if (journal.len >= MAX_JOURNAL) break;
        const date = p.s(row, "date");
        if (date.len == 0) continue;
        try add(JournalEntry, a, &journal, .{ .date = date, .body = p.s(row, "body") });
    }
    ps.memory.soul = p.s(v, "soul");
    ps.memory.user = p.s(v, "user");
    ps.memory.memory = p.s(v, "memory");
    const prints = p.get(v, "fingerprints");
    ps.memory.fingerprints = .{ .soul = p.s(prints, "soul"), .user = p.s(prints, "user"), .memory = p.s(prints, "memory") };
    ps.memory.topics = topics;
    ps.memory.journal = journal;
    ps.memory.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

fn countsOf(v: V) ?NeedsYouCounts {
    if (v != .object) return null;
    var out: NeedsYouCounts = .{};
    inline for (@typeInfo(NeedsYouCounts).@"struct".field_names) |name| @field(out, name) = @max(0, p.num(p.get(v, name)) orelse 0);
    return out;
}

fn needsRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    const id = finish(tx, &ps.needs_read, r, &ps.needs_you.loading, &ps.needs_you.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "cards") != .array) return unreadable(tx, id, &ps.needs_you.@"error");
    var cards: []const NeedsYouCard = &.{};
    const questions = for (tx.state.rpc.runtime_capabilities) |cap| {
        if (eq(cap, @import("headless").protocol.CHAT_QUESTIONS_CAPABILITY)) break true;
    } else false;
    for (p.rows(p.get(v, "cards"))) |row| {
        if (cards.len >= MAX_CARDS) break;
        const kind = p.s(row, "kind");
        // Filter before serializing detail_json, including on older daemons.
        if (kind.len == 0 or eq(kind, "blocked") or (questions and eq(kind, "decision"))) continue;
        const approval = p.s(row, "approval_id");
        const request = p.s(row, "request_id");
        const schedule = p.s(row, "schedule_id");
        const decision = p.s(row, "decision_id");
        const own = p.s(row, "id");
        const summary, const cut = try cardSummary(a, kind, p.s(row, "summary"), p.get(row, "cut"));
        try add(NeedsYouCard, a, &cards, .{
            .kind = kind,
            .id = if (own.len > 0) own else if (decision.len > 0) decision else if (approval.len > 0) approval else if (request.len > 0) request else schedule,
            .companion_id = p.s(row, "companion_id"),
            .title = p.s(row, "title"),
            .summary = summary,
            .cut = cut,
            .workspace_id = p.s(row, "workspace_id"),
            .thread_id = p.s(row, "thread_id"),
            .turn_id = p.s(row, "turn_id"),
            .approval_id = approval,
            .schedule_id = schedule,
            .request_id = request,
            .call_id = p.s(row, "call_id"),
            .schedule = p.s(row, "schedule"),
            .prompt = p.s(row, "prompt"),
            .workspace_label = p.s(row, "workspace_label"),
            .reason = p.s(row, "reason"),
            .decision_id = decision,
            .waiting_on = p.s(row, "waiting_on"),
            .relevance = p.s(row, "relevance"),
            .host = linkHost(row),
            .created_at_ms = p.num(p.get(row, "created_at_ms")) orelse 0,
            .detail_json = try h.encode(a, row),
        });
    }
    ps.needs_you.cards = cards;
    ps.needs_you.counts = countsOf(p.get(v, "counts"));
    ps.needs_you.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

/// An older host clips a summary to 280 bytes, a little less when a character would break, and
/// doesn't say so.
const OLD_SUMMARY_BYTES = 280;
fn cardSummary(a: std.mem.Allocator, kind: []const u8, text: []const u8, cut: std.json.Value) E!struct { []const u8, bool } {
    if (!eq(kind, "approval") or !(if (cut == .bool) cut.bool else text.len > OLD_SUMMARY_BYTES - 4)) return .{ text, false };
    const sign = @import("headless").provider_types.ApprovalSummary.CUT;
    if (std.mem.indexOf(u8, text, sign) != null) return .{ text, true };
    return .{ try std.fmt.allocPrint(a, "{s}{s}\n{s}", .{ text, if (std.mem.indexOf(u8, text, "…") != null) "" else " …", sign }), true };
}

/// `runtime_id` and `host_label` are sent only for a chat on another machine.
fn linkHost(row: std.json.Value) ?c.LinkHost {
    const runtime_id = p.s(row, "runtime_id");
    if (runtime_id.len == 0) return null;
    return .{ .runtime_id = runtime_id, .label = p.s(row, "host_label") };
}

fn crewRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    const id = finish(tx, &ps.crew_read, r, &ps.crew_index.loading, &ps.crew_index.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "crew") != .array) return unreadable(tx, id, &ps.crew_index.@"error");
    var crew: []const CrewEntry = &.{};
    for (p.rows(p.get(v, "crew"))) |row| {
        if (crew.len >= MAX_CREW) break;
        const companion_id = p.s(row, "companion_id");
        const workspace_id = p.s(row, "workspace_id");
        const thread_id = p.s(row, "thread_id");
        if (companion_id.len == 0 or workspace_id.len == 0 or thread_id.len == 0) continue;
        const attention = p.get(row, "attention");
        const status = p.s(row, "status");
        const blocked = eq(status, "blocked");
        const att = if (blocked or eq(p.s(row, "attention"), "blocked"))
            ""
        else if (attention == .string)
            attention.string
        else if (attention == .bool and attention.bool)
            "needs_you"
        else
            "";
        const needs_you = eq(att, "approval") or eq(status, "waiting_approval");
        const raw_started = p.num(p.get(row, "started_at_ms")) orelse 0;
        const started_at_ms = if (raw_started > 0) raw_started else (p.num(p.get(row, "created_at_ms")) orelse 0);
        try add(CrewEntry, a, &crew, .{
            .companion_id = companion_id,
            .workspace_id = workspace_id,
            .thread_id = thread_id,
            .title = p.s(row, "title"),
            .provider = p.s(row, "provider"),
            .status = status,
            .status_label = if (needs_you) "Needs you" else c.crewStatusLabel(status),
            .attention = att,
            .needs_you = needs_you,
            .started_at_ms = started_at_ms,
            .updated_at_ms = p.num(p.get(row, "updated_at_ms")) orelse 0,
            .host = linkHost(row),
        });
    }
    ps.crew_index.crew = crew;
    ps.crew_index.summaries = try summarizeCrewIndex(a, crew);
    ps.crew_index.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

fn summarizeCrewIndex(a: A, crew: []const CrewEntry) E![]const CompanionCrewSummary {
    var summaries: std.ArrayList(CompanionCrewSummary) = .empty;
    for (crew) |entry| {
        var slot: ?*CompanionCrewSummary = null;
        for (summaries.items) |*item| {
            if (eq(item.companion_id, entry.companion_id)) {
                slot = item;
                break;
            }
        }
        if (slot == null) {
            try summaries.append(a, .{ .companion_id = entry.companion_id });
            slot = &summaries.items[summaries.items.len - 1];
        }
        const summary = &slot.?.summary;
        if (entry.needs_you) {
            summary.needs_you_count += 1;
        } else if (eq(entry.status, "blocked")) {
            summary.blocked_count += 1;
        } else if (eq(entry.status, "running") or eq(entry.status, "sending") or eq(entry.status, "accepted")) {
            summary.working_count += 1;
        } else if (eq(entry.status, "completed")) {
            summary.done_count += 1;
        }
    }
    for (summaries.items) |*item| try c.finalizeCrewSummary(a, &item.summary);
    std.mem.sort(CompanionCrewSummary, summaries.items, {}, struct {
        fn lessThan(_: void, x: CompanionCrewSummary, y: CompanionCrewSummary) bool {
            return std.mem.lessThan(u8, x.companion_id, y.companion_id);
        }
    }.lessThan);
    return summaries.items;
}

// ---- Skills ----

const SKILLS_UNSUPPORTED = c.failure("unsupported", "Update verde on the computer to manage skills.");

fn skillsSupported(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (eq(name, SKILLS_CAPABILITY)) return true;
    return false;
}

fn skillsView(state: *const h.State) SkillsView {
    var view = state.companion.panels.skills;
    view.supported = skillsSupported(state);
    return view;
}

/// The open skill, when it is `name` of `companion_id`.
fn openedSkill(ps: *State, companion_id: []const u8, name: []const u8) ?*OpenedSkill {
    if (ps.skills.opened == null or !eq(ps.skills.companion_id, companion_id)) return null;
    const opened = &ps.skills.opened.?;
    return if (eq(opened.name, name)) opened else null;
}

/// Points the panel at `companion_id`. Replies still on their way for another one are dropped.
fn showSkills(tx: *h.Transaction, companion_id: []const u8) void {
    const ps = &tx.state.companion.panels;
    if (eq(ps.skills.companion_id, companion_id)) return;
    drop(tx, &ps.skills_read);
    drop(tx, &ps.skill_open);
    ps.skills = .{ .companion_id = companion_id };
    tx.changed = true;
}

/// Forgets a read in flight; its late reply matches nothing.
fn drop(tx: *h.Transaction, rd: *Read) void {
    c.receipt(tx, rd.intent_id, "succeeded", null);
    rd.* = .{};
}

fn requestSkills(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ps = &tx.state.companion.panels;
    begin(tx, &ps.skills_read, intent_id);
    ps.skills.loading = true;
    ps.skills_read.rpc_id = try rpc.request(tx, "companion.skill.list", .{ .id = ps.skills.companion_id }, c.read);
}

fn requestSkill(tx: *h.Transaction, intent_id: []const u8) E!void {
    const ps = &tx.state.companion.panels;
    const opened = &ps.skills.opened.?;
    begin(tx, &ps.skill_open, intent_id);
    opened.loading = true;
    ps.skill_open.rpc_id = try rpc.request(tx, "companion.skill.read", .{ .id = ps.skills.companion_id, .name = opened.name }, c.read);
}

/// Like `finish`, but a refused skill read says nothing about companions as a whole.
fn finishSkill(tx: *h.Transaction, rd: *Read, r: rpc.Result, loading: *bool, err_slot: *?h.LocalError) ?[]const u8 {
    const id = rd.intent_id;
    rd.rpc_id = null;
    rd.intent_id = "";
    loading.* = false;
    err_slot.* = if (r.@"error") |e| namedSkill(e) else null;
    if (err_slot.* == null) return id;
    c.receipt(tx, id, "failed", err_slot.*);
    return null;
}

fn skillsRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const id = finishSkill(tx, &ps.skills_read, r, &ps.skills.loading, &ps.skills.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "skills") != .array) return unreadable(tx, id, &ps.skills.@"error");
    var skills: []const Skill = &.{};
    for (p.rows(p.get(v, "skills"))) |row| {
        if (skills.len >= MAX_SKILLS) break;
        const name = p.s(row, "name");
        if (name.len == 0) continue;
        try add(Skill, tx.allocator(), &skills, .{
            .name = name,
            .description = p.s(row, "description"),
            .path = p.s(row, "path"),
            .legacy = p.yes(p.get(row, "legacy")),
            .other_files = p.num(p.get(row, "other_files")) orelse 0,
            .fingerprint = nonEmpty(p.s(row, "fingerprint")),
            .problem = nonEmpty(p.s(row, "problem")),
        });
    }
    ps.skills.skills = skills;
    ps.skills.total = @max(p.num(p.get(v, "total")) orelse 0, @as(i64, @intCast(skills.len)));
    ps.skills.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

fn skillRead(tx: *h.Transaction, r: rpc.Result) void {
    const ps = &tx.state.companion.panels;
    // Closing or switching the skill drops the read, so this reply is for the one on screen.
    const opened = &ps.skills.opened.?;
    const id = finishSkill(tx, &ps.skill_open, r, &opened.loading, &opened.@"error") orelse return;
    const v = r.value orelse .null;
    if (p.get(v, "content") != .string or p.s(v, "fingerprint").len == 0) return unreadable(tx, id, &opened.@"error");
    opened.path = p.s(v, "path");
    opened.legacy = p.yes(p.get(v, "legacy"));
    opened.content = p.s(v, "content");
    opened.fingerprint = p.s(v, "fingerprint");
    c.receipt(tx, id, "succeeded", null);
}

fn skillMutated(tx: *h.Transaction, op: c.Op, result: rpc.Result) E!void {
    const s = &tx.state.companion;
    const ps = &s.panels;
    var sent: ?SkillEdit = null;
    var rest: []const SkillEdit = &.{};
    for (ps.skill_edits) |item| {
        if (eq(item.intent_id, op.intent_id)) sent = item else try add(SkillEdit, tx.allocator(), &rest, item);
    }
    ps.skill_edits = rest;
    // Right or wrong, show the daemon's current list.
    if (eq(ps.skills.companion_id, op.companion_id)) ps.skills_read.dirty = true;
    const removing = eq(op.kind, "companion_skill_remove");
    if (result.@"error") |e| {
        const err = namedSkill(e);
        // Removing something already gone is what the user wanted.
        if (!removing or !eq(err.code, "skill_not_found")) return c.receipt(tx, op.intent_id, "failed", err);
    }
    const v = result.value orelse .null;
    if (p.num(p.get(v, "revision"))) |revision| if (revision > s.view.revision) {
        s.view.revision = revision;
    };
    if (sent) |edit| if (openedSkill(ps, op.companion_id, edit.name)) |opened| {
        if (removing) {
            drop(tx, &ps.skill_open);
            ps.skills.opened = null;
        } else if (ps.skill_open.rpc_id == null and eq(opened.fingerprint, edit.base) and p.s(v, "fingerprint").len > 0) {
            opened.content = edit.content;
            opened.fingerprint = p.s(v, "fingerprint");
            opened.@"error" = null;
        }
    };
    c.receipt(tx, op.intent_id, "succeeded", null);
}

/// The daemon's skill codes with this phone's own words (host text is never shown).
fn namedSkill(e: h.LocalError) h.LocalError {
    var out = c.named(e);
    if (c.unsupported(e)) {
        out.message = SKILLS_UNSUPPORTED.message;
    } else if (skillMessage(out.code)) |message| out.message = message;
    return out;
}

fn skillFailure(code: []const u8) h.LocalError {
    return c.failure(code, skillMessage(code).?);
}

fn skillMessage(code: []const u8) ?[]const u8 {
    const messages = [_][2][]const u8{
        .{ "skill_not_found", "This companion no longer has that skill." },
        .{ "skill_conflict", "This skill changed since you opened it. Reload it before saving." },
        .{ "skill_too_large", "Keep SKILL.md under 64 KB." },
        .{ "skill_content_invalid", "Start SKILL.md with a name and a description between two --- lines. The name must match the skill." },
        .{ "skill_name_invalid", "Skill names use lowercase letters, digits and dashes." },
        .{ "skill_symlink", "This skill is behind a symbolic link, which Verde does not follow." },
        .{ "invalid_params", "The host rejected this skill request." },
    };
    for (messages) |entry| if (eq(code, entry[0])) return entry[1];
    return null;
}

fn nonEmpty(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

// ---- Shared files ----

const FILES_UNSUPPORTED = c.failure("unsupported", "Update Verde on this machine to see shared files.");

fn filesSupported(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (eq(name, FILES_CAPABILITY)) return true;
    return false;
}

/// Why nothing can be asked of this host. The caller already checked `chat:read`.
fn filesRefusal(state: *const h.State) ?h.LocalError {
    if (!filesSupported(state)) return FILES_UNSUPPORTED;
    if (!c.scoped(state, "repository:read")) return c.failure("insufficient_scope", "This phone can't read files on this host.");
    return null;
}

fn filesView(state: *const h.State) FilesView {
    const ps = &state.companion.panels;
    var view = ps.files;
    view.supported = filesSupported(state);
    view.has_more = ps.files_cursor.len > 0;
    return view;
}

/// Points the panel at `companion_id` and a filter. Replies still on their way for another one are dropped.
fn showFiles(tx: *h.Transaction, companion_id: []const u8, shared_by: []const u8) void {
    const ps = &tx.state.companion.panels;
    if (eq(ps.files.companion_id, companion_id) and eq(ps.files.shared_by, shared_by)) return;
    drop(tx, &ps.files_read);
    ps.files = .{ .companion_id = companion_id, .shared_by = shared_by };
    ps.files_cursor = "";
    tx.changed = true;
}

/// Asks for the page after the shown rows (`more`), or for the first one, which overtakes a later page in flight.
fn requestFiles(tx: *h.Transaction, intent_id: []const u8, more: bool) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    begin(tx, &ps.files_read, intent_id);
    ps.files_read.older = more;
    ps.files.loading = !more;
    ps.files.loading_more = more;
    ps.files.@"error" = null;
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "id", .{ .string = ps.files.companion_id });
    if (ps.files.shared_by.len > 0) try params.put(a, "shared_by", .{ .string = ps.files.shared_by });
    try params.put(a, "limit", .{ .integer = FILES_PAGE });
    if (more) try params.put(a, "cursor", .{ .string = ps.files_cursor });
    ps.files_read.rpc_id = try rpc.request(tx, "companion.file.list", V{ .object = params }, c.read);
}

fn filesRead(tx: *h.Transaction, r: rpc.Result) E!void {
    const ps = &tx.state.companion.panels;
    const a = tx.allocator();
    const more = ps.files_read.older;
    const id = ps.files_read.intent_id;
    ps.files_read = .{};
    ps.files.loading = false;
    ps.files.loading_more = false;
    if (r.@"error") |e| {
        ps.files.@"error" = namedFiles(e);
        return c.receipt(tx, id, "failed", ps.files.@"error");
    }
    const v = r.value orelse .null;
    if (p.get(v, "files") != .array) return unreadable(tx, id, &ps.files.@"error");
    var files: std.ArrayList(SharedFile) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (more) for (ps.files.files) |file| {
        try files.append(a, file);
        try seen.put(a, file.key, {});
    };
    for (p.rows(p.get(v, "files"))) |row| {
        if (files.items.len >= MAX_FILES) break;
        const key = p.s(row, "key");
        const name = p.s(row, "name");
        if (key.len == 0 or name.len == 0) continue;
        // The first one is the latest share.
        if ((try seen.getOrPut(a, key)).found_existing) continue;
        try files.append(a, .{
            .key = key,
            .kind = p.s(row, "kind"),
            .name = name,
            .path = p.s(row, "path"),
            .mime = p.s(row, "mime"),
            .size = p.num(p.get(row, "size")),
            .shared_by = p.s(row, "shared_by"),
            .sender_name = p.s(row, "sender_name"),
            .shared_at_ms = p.num(p.get(row, "shared_at_ms")),
            .earlier = p.yes(p.get(row, "earlier")),
            .workspace_id = p.s(row, "workspace_id"),
            .local_thread_id = p.s(row, "local_thread_id"),
            .message_id = p.s(row, "message_id"),
            .image_index = p.num(p.get(row, "image_index")),
            .attachment_id = p.s(row, "attachment_id"),
            .state = p.s(row, "state"),
        });
    }
    const next = p.s(v, "next_cursor");
    // A cursor that doesn't advance would page forever.
    const stuck = more and eq(next, ps.files_cursor);
    ps.files_cursor = if (stuck or files.items.len >= MAX_FILES) "" else next;
    ps.files.files = files.items;
    ps.files.loaded = true;
    c.receipt(tx, id, "succeeded", null);
}

/// The daemon's codes with this phone's own words (host text is never shown).
fn namedFiles(e: h.LocalError) h.LocalError {
    var out = c.named(e);
    if (c.unsupported(e)) {
        out.message = FILES_UNSUPPORTED.message;
    } else if (eq(out.code, "invalid_params")) {
        out.message = "The host rejected this request for files.";
    } else if (eq(out.code, "cancelled") or eq(out.code, "offline") or eq(e.domain, "transport")) {
        out.message = "Connect to the host to see shared files.";
    } else if (!eq(out.code, "not_found")) {
        out.message = "The host couldn't list shared files.";
    }
    return out;
}

// ---- Local rules ----

/// All files, the companion's, or the user's.
pub fn isValidFilesFilter(shared_by: []const u8) bool {
    return shared_by.len == 0 or eq(shared_by, "companion") or eq(shared_by, "user");
}

/// 1..64 of `[a-z0-9-]` (the daemon's rule).
pub fn isValidSkillName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_SKILL_NAME) return false;
    for (name) |b| if (!((b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '-')) return false;
    return true;
}

/// `soul`, `user`, `memory` or `topics/<name>` with `name` 1..64 of `[a-z0-9_-]` (the daemon's rule).
pub fn isValidMemoryFile(file: []const u8) bool {
    if (eq(file, "soul") or eq(file, "user") or eq(file, "memory")) return true;
    if (!std.mem.startsWith(u8, file, "topics/")) return false;
    return isValidTopicName(file["topics/".len..]);
}

pub fn isValidTopicName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_TOPIC_NAME) return false;
    for (name) |b| if (!((b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '_' or b == '-')) return false;
    return true;
}

pub fn isValidAccessAction(action: []const u8) bool {
    return eq(action, "allow_once") or eq(action, "add") or eq(action, "deny");
}

pub fn isValidDecisionAction(action: []const u8) bool {
    return eq(action, "snooze") or eq(action, "unsnooze") or eq(action, "dismiss") or eq(action, "retire") or eq(action, "obsolete");
}

fn sameFilter(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return eq(x.?, y.?);
}
