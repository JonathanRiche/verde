//! The SKILL.md on screen after tapping a "Using skill" chip whose `open` is
//! `file` (`chat.skill.read`). One at a time: opening another replaces it. The
//! chip is named by its call and skill name; the host reads the path it
//! recorded and refuses another companion's private skill.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const clone = @import("state_clone.zig");
const add = @import("chat_catalogs.zig").append;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

const SELECTOR = "opened_skill";
const RPC_INTENT = "@skill";
const MAX_REF_BYTES = 256;

/// `status`: `loading`, `ready` (with `content`, the whole SKILL.md as Markdown) or `failed` (with
/// `error`: `not_found`, `skill_too_large`, `skill_unreadable`, `forbidden` or a connection code).
pub const Skill = struct { workspace_id: []const u8, thread_id: []const u8, tool_call_id: []const u8, name: []const u8, path: []const u8 = "", status: []const u8 = "loading", content: ?[]const u8 = null, @"error": ?h.LocalError = null };
pub const View = struct { skill: ?Skill = null };

pub const State = struct { skill: ?Skill = null, rpc_id: ?u64 = null, intents: []const []const u8 = &.{} };

const tags = [_][]const u8{ "skill_open", "skill_close" };
const Open = struct { workspace_id: []const u8, thread_id: []const u8, tool_call_id: []const u8, name: []const u8 };

pub fn owns(tag: []const u8) bool {
    for (tags) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "skill_open")) return "workspace_id thread_id tool_call_id name";
    if (eq(context, "skill_close")) return "";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "skill_open")) _ = try h.decode(Open, a, event);
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!owns(tag)) return;
    const a = tx.allocator();
    const id = try h.string(event, "intent_id");
    if (eq(tag, "skill_close")) {
        replace(tx, .{});
        return receipt(tx, id, "succeeded", null);
    }
    const r = try h.decode(Open, a, event);
    for ([_][]const u8{ r.workspace_id, r.thread_id, r.tool_call_id, r.name }) |ref|
        if (ref.len == 0 or ref.len > MAX_REF_BYTES) return receipt(tx, id, "failed", failure("invalid_skill"));
    if (!scoped(&tx.state, "chat:read")) return receipt(tx, id, "failed", failure("insufficient_scope"));
    // A second tap while it loads shares the request; otherwise it reloads.
    if (tx.state.opened_skill.skill) |open| if (eq(open.status, "loading") and same(open, r)) {
        try add([]const u8, a, &tx.state.opened_skill.intents, id);
        return receipt(tx, id, "pending", null);
    };
    var intents: []const []const u8 = &.{};
    try add([]const u8, a, &intents, id);
    replace(tx, .{ .skill = .{ .workspace_id = r.workspace_id, .thread_id = r.thread_id, .tool_call_id = r.tool_call_id, .name = r.name }, .intents = intents });
    receipt(tx, id, "pending", null);
    try advance(tx);
}

/// Takes `@skill` results and sends a waiting read once the host is ready.
pub fn pump(tx: *h.Transaction) E!void {
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (result.intent_id == null or !eq(result.intent_id.?, RPC_INTENT)) {
            try add(rpc.Result, tx.allocator(), &tx.state.rpc.results, result);
            continue;
        }
        // An answer for a skill that was closed or replaced.
        const s = &tx.state.opened_skill;
        if (s.rpc_id == null or s.rpc_id.? != result.id) continue;
        s.rpc_id = null;
        const skill = &s.skill.?;
        if (result.@"error") |err| {
            skill.status = "failed";
            skill.@"error" = failure(err.rpc_code orelse err.code);
        } else if (p.get(result.value orelse .null, "content") == .string) {
            const v = result.value.?;
            skill.status = "ready";
            skill.path = p.s(v, "path");
            skill.content = p.s(v, "content");
        } else {
            skill.status = "failed";
            skill.@"error" = failure("invalid_response");
        }
        for (s.intents) |id| receipt(tx, id, if (skill.@"error" == null) "succeeded" else "failed", skill.@"error");
        s.intents = &.{};
        tx.changed = true;
    }
    try advance(tx);
}

/// Signing out closes it.
pub fn observe(tx: *h.Transaction) E!void {
    if (tx.state.auth.credential == null and tx.state.opened_skill.skill != null) replace(tx, .{});
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, SELECTOR)) return null;
    return try h.parseLimit(a, try h.encode(a, View{ .skill = state.opened_skill.skill }), h.MAX_HTTP_INPUT);
}

pub fn scopes(before: *const h.State, after: *const h.State) []const []const u8 {
    if (!clone.equal(?Skill, before.opened_skill.skill, after.opened_skill.skill)) return &.{SELECTOR};
    return &.{};
}

fn advance(tx: *h.Transaction) E!void {
    const s = &tx.state.opened_skill;
    const skill = s.skill orelse return;
    if (!eq(skill.status, "loading") or s.rpc_id != null or !online(&tx.state)) return;
    s.rpc_id = try rpc.request(tx, "chat.skill.read", .{ .workspace_id = skill.workspace_id, .local_thread_id = skill.thread_id, .tool_call_id = skill.tool_call_id, .name = skill.name }, .{ .mutation = false, .intent_id = RPC_INTENT });
    tx.changed = true;
}

/// Swaps the open skill; whoever still waited for the old one is told.
fn replace(tx: *h.Transaction, next: State) void {
    for (tx.state.opened_skill.intents) |id| receipt(tx, id, "failed", failure("closed"));
    tx.state.opened_skill = next;
    tx.changed = true;
}

fn same(open: Skill, r: Open) bool {
    return eq(open.workspace_id, r.workspace_id) and eq(open.thread_id, r.thread_id) and eq(open.tool_call_id, r.tool_call_id) and eq(open.name, r.name);
}

fn failure(code: []const u8) h.LocalError {
    const messages = [_][2][]const u8{
        .{ "not_found", "This skill file is no longer there." },
        .{ "skill_too_large", "This skill is too large to show (64 KB at most)." },
        .{ "skill_unreadable", "This skill can't be read as text." },
        .{ "forbidden", "This skill belongs to a companion and opens only in its own chat." },
        .{ "insufficient_scope", "This phone can't read chats on this host." },
        .{ "closed", "This skill was closed." },
        .{ "method_not_found", "Update verde on the computer to open skills here." },
    };
    const message = for (messages) |entry| {
        if (eq(entry[0], code)) break entry[1];
    } else "This skill couldn't be opened.";
    return .{ .domain = "skills", .code = code, .message = message };
}

fn receipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
    };
    tx.changed = true;
}

fn scoped(s: *const h.State, name: []const u8) bool {
    const credential = s.auth.credential orelse return false;
    for (credential.scopes) |scope| if (eq(scope, name)) return true;
    return false;
}

fn online(s: *const h.State) bool {
    return s.lifecycle == .foreground and s.network_available and s.rpc.phase == .ready and s.rpc.bearer != null;
}
