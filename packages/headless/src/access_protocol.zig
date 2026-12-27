//! Direct-runtime pairing, device, access-token, and WebSocket-ticket DTOs.
//!
//! These types are transport-neutral. The HTTP gateway and detached clients
//! share their validated shapes, while durable verifier storage remains owned
//! by the runtime. Secret-bearing values redact during generic serialization;
//! a transport must use an explicit, immediately cleared wire buffer.

const std = @import("std");
const attachment_protocol = @import("attachment_protocol.zig");

pub const ACCESS_PROTOCOL_VERSION: u32 = 1;

pub const HTTP_PAIR_EXCHANGE_PATH: []const u8 = "/auth/pair/exchange";
pub const HTTP_ACCESS_TOKEN_PATH: []const u8 = "/auth/access-token";
pub const HTTP_WEBSOCKET_TICKET_PATH: []const u8 = "/auth/websocket-ticket";
pub const HTTP_RUNTIME_METADATA_PATH: []const u8 = "/.well-known/verde-runtime";
pub const HTTP_AUTHORIZATION_HEADER: []const u8 = "Authorization";
pub const HTTP_WEBSOCKET_PROTOCOL_HEADER: []const u8 = "Sec-WebSocket-Protocol";
pub const DEVICE_AUTHORIZATION_SCHEME: []const u8 = "VerdeDevice";
pub const WEBSOCKET_PROTOCOL_NAME: []const u8 = "verde.v1";
pub const WEBSOCKET_TICKET_PROTOCOL_PREFIX: []const u8 = "verde.ticket.";

pub const DEFAULT_PAIRING_TTL_SECONDS: u32 = 10 * 60;
pub const MAX_PAIRING_TTL_SECONDS: u32 = 60 * 60;
pub const DEFAULT_ACCESS_TOKEN_TTL_SECONDS: u32 = 15 * 60;
pub const DEFAULT_WEBSOCKET_TICKET_TTL_SECONDS: u32 = 30;
pub const PAIR_RUNTIME_CAPABILITY: []const u8 = "access.pair.v1";
pub const ACCESS_TOKEN_TYPE: []const u8 = "Bearer";
pub const MAX_DEVICE_LABEL_BYTES: usize = 128;
pub const MAX_SCOPE_COUNT: usize = 16;
pub const GRANT_ID_BYTES: usize = 16;
pub const GRANT_ID_HEX_BYTES: usize = GRANT_ID_BYTES * 2;
pub const DEVICE_ID_BYTES: usize = 16;
pub const DEVICE_ID_HEX_BYTES: usize = DEVICE_ID_BYTES * 2;
pub const SECRET_BYTES: usize = 32;
pub const SECRET_HEX_BYTES: usize = SECRET_BYTES * 2;
pub const REDACTED_SECRET: []const u8 = "[REDACTED]";
pub const MAX_PAIR_EXCHANGE_BODY_BYTES: usize = 4 * 1024;

// Pairing by approval (no codes): a tailnet peer asks, the owner allows it on
// this machine, and the requester receives one short-lived pairing grant that
// it exchanges through the ordinary `/auth/pair/exchange` path.
pub const HTTP_PAIR_REQUEST_PATH: []const u8 = "/auth/pair/request";
pub const HTTP_PAIR_REQUEST_STATUS_PATH: []const u8 = "/auth/pair/request/status";
pub const PAIR_REQUEST_CAPABILITY: []const u8 = "access.pair.request.v1";
/// Unanswered requests expire after two minutes.
pub const PAIR_REQUEST_TTL_MS: i64 = 2 * 60 * 1000;
/// Lifetime of the one-time grant an approval hands to the requester.
pub const PAIR_REQUEST_GRANT_TTL_SECONDS: u32 = 2 * 60;
/// Bounded owner queue: total pending requests, and per requesting identity.
pub const MAX_PENDING_PAIR_REQUESTS: usize = 8;
pub const MAX_PENDING_PAIR_REQUESTS_PER_REQUESTER: usize = 2;
pub const MAX_REQUESTER_LOGIN_BYTES: usize = 256;
pub const MAX_REQUESTER_ADDRESS_BYTES: usize = 64;
pub const MAX_PAIR_REQUEST_BODY_BYTES: usize = 1024;
/// Short code shown on both screens so the user can match the two prompts.
pub const PAIR_MATCH_CODE_LEN: usize = 4;
/// No 0/O, 1/I/L: the code is read from one screen and compared on another.
pub const PAIR_MATCH_CODE_ALPHABET: []const u8 = "23456789ABCDEFGHJKMNPQRSTUVWXYZ";
/// `core.changes` resource id (topic `notification`) published whenever the
/// pending pairing request set changes, so the desktop re-reads the list.
pub const PAIRING_REQUEST_CHANGE_RESOURCE: []const u8 = "access.pairing.requests";

// Owner-only daemon RPCs. They are intentionally not remotely callable even
// when the runtime advertises the complete Pair transport capability.
pub const METHOD_DAEMON_PAIRING_GRANT_CREATE: []const u8 = "daemon.access.pairing.create";
pub const METHOD_DAEMON_PAIRING_GRANT_LIST: []const u8 = "daemon.access.pairing.list";
pub const METHOD_DAEMON_PAIRING_GRANT_REVOKE: []const u8 = "daemon.access.pairing.revoke";
pub const METHOD_DEVICE_SELF_GET: []const u8 = "device.self.get";
pub const METHOD_DEVICE_SELF_REVOKE: []const u8 = "device.self.revoke";
/// A paired device reports its own app/settings record (`device.client_info.v1`).
pub const METHOD_DEVICE_CLIENT_INFO_REPORT: []const u8 = "device.client_info.report";
/// Owner-authorized peer host introductions (`peer.introduce.v1`).
pub const METHOD_PEER_INTRODUCE_STATUS: []const u8 = "peer.introduce.status";
pub const METHOD_PEER_INTRODUCE_GRANT: []const u8 = "peer.introduce.grant";
pub const METHOD_PEER_INTRODUCE_ACCEPT: []const u8 = "peer.introduce.accept";
pub const METHOD_DEVICE_LIST: []const u8 = "device.list";
pub const METHOD_DEVICE_REVOKE: []const u8 = "device.revoke";

pub const METHOD_DAEMON_DEVICE_LIST: []const u8 = "daemon.access.device.list";
pub const METHOD_DAEMON_DEVICE_REVOKE: []const u8 = "daemon.access.device.revoke";
/// Owner-only local RPC to explicitly authorize or revoke transitive peer-introduction
/// authority for an active paired device on this host (never remotely callable).
pub const METHOD_DAEMON_PEER_INTRO_AUTHORIZE: []const u8 = "daemon.access.peer_intro.authorize";
// Gateway-only bridge RPCs. These remain blocked from generic HTTP and
// WebSocket forwarding; the loopback gateway invokes them over the private
// daemon socket after applying its network authentication policy.
pub const METHOD_DAEMON_PAIRING_EXCHANGE: []const u8 = "daemon.access.pairing.exchange";
pub const METHOD_DAEMON_DEVICE_AUTHENTICATE: []const u8 = "daemon.access.device.authenticate";
pub const METHOD_DAEMON_DEVICE_AUTHORIZE: []const u8 = "daemon.access.device.authorize";
// Gateway-only approval-pairing bridge RPCs (blocked from generic forwarding).
pub const METHOD_DAEMON_PAIRING_REQUEST_SUBMIT: []const u8 = "daemon.access.pairing.request.submit";
pub const METHOD_DAEMON_PAIRING_REQUEST_POLL: []const u8 = "daemon.access.pairing.request.poll";
// Owner-only approval RPCs used by the desktop on the runtime machine.
pub const METHOD_DAEMON_PAIRING_REQUEST_LIST: []const u8 = "daemon.access.pairing.request.list";
pub const METHOD_DAEMON_PAIRING_REQUEST_DECIDE: []const u8 = "daemon.access.pairing.request.decide";

/// Secret-bearing protocol value whose default JSON representation is always
/// redacted. A transport must deliberately call `reveal` and write the one
/// secret-bearing response/request field; generic structured logging cannot
/// serialize the credential by accident.
pub const Secret = struct {
    bytes: []const u8,

    pub fn reveal(self: Secret) []const u8 {
        return self.bytes;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Secret {
        const token = try source.nextAlloc(allocator, options.allocate orelse .alloc_always);
        return switch (token) {
            .string => |value| .{ .bytes = value },
            .allocated_string => |value| .{ .bytes = value },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonParseFromValue(
        _: std.mem.Allocator,
        source: std.json.Value,
        _: std.json.ParseOptions,
    ) !Secret {
        if (source != .string) return error.UnexpectedToken;
        return .{ .bytes = source.string };
    }

    pub fn jsonStringify(_: Secret, writer: anytype) !void {
        try writer.write(REDACTED_SECRET);
    }

    pub fn format(_: Secret, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(REDACTED_SECRET);
    }
};

/// Stable authorization scopes enforced independently for every daemon RPC.
/// Tag order is the durable scope-mask bit order: append new scopes only.
pub const Scope = enum {
    runtime_read,
    chat_read,
    chat_write,
    terminal_read,
    terminal_write,
    repository_read,
    repository_write,
    device_read,
    process_read,
    process_write,
    device_write,

    pub fn wireName(self: Scope) []const u8 {
        return switch (self) {
            .runtime_read => "runtime:read",
            .chat_read => "chat:read",
            .chat_write => "chat:write",
            .terminal_read => "terminal:read",
            .terminal_write => "terminal:write",
            .repository_read => "repository:read",
            .repository_write => "repository:write",
            .device_read => "device:read",
            .process_read => "process:read",
            .process_write => "process:write",
            .device_write => "device:write",
        };
    }
};

/// Every scope an administrator may grant, in durable bit order.
pub const ALL_SCOPE_NAMES = names: {
    const tags = std.meta.tags(Scope);
    var names: [tags.len][]const u8 = undefined;
    for (tags, 0..) |scope, index| names[index] = scope.wireName();
    break :names names;
};

/// Legacy scope selection retained for existing clients and explicit grants.
/// New pairing grants without explicit scopes use PairingPreset.full instead.
/// Keeping this array frozen does not silently widen legacy token requests.
pub const DEFAULT_SCOPE_NAMES = [_][]const u8{
    Scope.runtime_read.wireName(),
    Scope.chat_read.wireName(),
    Scope.chat_write.wireName(),
    Scope.terminal_read.wireName(),
    Scope.terminal_write.wireName(),
    Scope.repository_read.wireName(),
    Scope.repository_write.wireName(),
    Scope.device_read.wireName(),
};

/// Preset names are stable wire values; custom/legacy grants have no preset.
pub const PairingPreset = enum {
    full,
    chat,
    monitor,

    pub fn scopes(self: PairingPreset) []const []const u8 {
        return switch (self) {
            .full => &ALL_SCOPE_NAMES,
            .chat => &.{ "runtime:read", "chat:read", "chat:write", "terminal:read", "repository:read", "device:read", "device:write" },
            .monitor => &.{ "runtime:read", "chat:read", "terminal:read", "repository:read", "device:read", "process:read", "device:write" },
        };
    }

    pub fn maxAccessMode(self: PairingPreset) ?AccessMode {
        return if (self == .chat) .supervised else null;
    }
};
pub const PAIRING_PRESETS = [_]PairingPreset{ .full, .chat, .monitor };
pub const AccessMode = enum { supervised, full_access };

/// Parse one stable scope spelling without accepting case or separator aliases.
pub fn parseScope(value: []const u8) !Scope {
    inline for (std.meta.tags(Scope)) |scope| {
        if (std.mem.eql(u8, value, scope.wireName())) return scope;
    }
    return error.UnknownAccessScope;
}

/// Reject an empty, oversized, unknown, or duplicate scope request.
pub fn validateScopeNames(values: []const []const u8) !void {
    if (values.len == 0) return error.AccessScopesRequired;
    if (values.len > MAX_SCOPE_COUNT) return error.TooManyAccessScopes;
    for (values, 0..) |value, index| {
        _ = try parseScope(value);
        for (values[0..index]) |earlier| {
            if (std.mem.eql(u8, value, earlier)) return error.DuplicateAccessScope;
        }
    }
}

/// Convert a validated scope list into its durable, protocol-versioned mask.
pub fn scopeMask(values: []const []const u8) !u16 {
    try validateScopeNames(values);
    var mask: u16 = 0;
    for (values) |value| {
        const scope = try parseScope(value);
        mask |= @as(u16, 1) << @intFromEnum(scope);
    }
    return mask;
}

/// Expand a durable scope mask into frozen wire names. The returned outer
/// slice is allocator-owned; its strings are static protocol constants.
pub fn scopeNamesAlloc(allocator: std.mem.Allocator, mask: u16) ![][]const u8 {
    try validateScopeMask(mask);
    const names = try allocator.alloc([]const u8, @popCount(mask));
    var index: usize = 0;
    inline for (std.meta.tags(Scope)) |scope| {
        const bit = @as(u16, 1) << @intFromEnum(scope);
        if (mask & bit != 0) {
            names[index] = scope.wireName();
            index += 1;
        }
    }
    return names;
}

/// Reject empty or future-version scope bits in durable version-1 records.
pub fn validateScopeMask(mask: u16) !void {
    const known_mask: u16 = (@as(u16, 1) << @intCast(std.meta.tags(Scope).len)) - 1;
    if (mask == 0) return error.AccessScopesRequired;
    if (mask & ~known_mask != 0) return error.UnknownAccessScope;
}

/// Return whether every requested scope is contained in the authorized set.
pub fn scopeMaskContains(authorized: u16, requested: u16) bool {
    return requested != 0 and authorized & requested == requested;
}

pub fn scopeBit(scope: Scope) u16 {
    return @as(u16, 1) << @intFromEnum(scope);
}

const SNAPSHOT_READ_MASK: u16 = scopeBit(.runtime_read) |
    scopeBit(.chat_read) |
    scopeBit(.terminal_read) |
    scopeBit(.repository_read);

pub fn webSocketBootstrapScopeMask() u16 {
    return SNAPSHOT_READ_MASK;
}

/// One paired-session RPC and the exact scope mask it requires.
pub const PairedRpcMethod = struct {
    method: []const u8,
    scope_mask: u16,
};

const RUNTIME_READ: u16 = scopeBit(.runtime_read);
const CHAT_READ: u16 = scopeBit(.chat_read);
const CHAT_WRITE: u16 = scopeBit(.chat_write);
const TERMINAL_READ: u16 = scopeBit(.terminal_read);
const TERMINAL_WRITE: u16 = scopeBit(.terminal_write);
const REPOSITORY_READ: u16 = scopeBit(.repository_read);
const REPOSITORY_WRITE: u16 = scopeBit(.repository_write);
const PROCESS_READ: u16 = scopeBit(.process_read);
const PROCESS_WRITE: u16 = scopeBit(.process_write);
/// Committing and pushing a chat's own changes is a chat action: the Chat
/// preset (chat:write + repository:read) may do it, Monitor (no chat:write)
/// may not, and it never requires general repository:write.
const GIT_COMMIT: u16 = CHAT_WRITE | REPOSITORY_READ;

/// The complete paired-session allowlist. Every entry except the gateway-local
/// `core.changes.mode` must be dispatched by the runtime daemon. Desktop-only workspace.rename,
/// chat.open_subagent (the GUI's read-only provider-subagent view) and
/// terminal.open/tail/screen/write/key are intentionally excluded: they need
/// the desktop app. Mobile uses workspace.upsert, chat.subagent.open,
/// chat.thread.* and session.* instead; GUI-only lifecycle gaps need new RPCs.
pub const PAIRED_RPC_METHODS = [_]PairedRpcMethod{
    .{ .method = "core.snapshot", .scope_mask = SNAPSHOT_READ_MASK },
    .{ .method = "core.changes", .scope_mask = SNAPSHOT_READ_MASK },
    // K-16 WebSocket delta opt-in. The gateway answers it on the feed socket
    // itself (never forwarded to the daemon, refused on /api/rpc), under the
    // same scope as the core.changes stream it configures.
    .{ .method = "core.changes.mode", .scope_mask = SNAPSHOT_READ_MASK },

    .{ .method = "core.status", .scope_mask = RUNTIME_READ },
    .{ .method = "core.capabilities", .scope_mask = RUNTIME_READ },
    .{ .method = "status", .scope_mask = RUNTIME_READ },
    .{ .method = "provider.models.list", .scope_mask = RUNTIME_READ },
    .{ .method = "provider.slash.list", .scope_mask = RUNTIME_READ },
    .{ .method = "providers.status", .scope_mask = RUNTIME_READ },
    // Plan limits of the runtime's provider accounts: read-only and turn-free,
    // like the provider inventory above.
    .{ .method = "providers.usage", .scope_mask = RUNTIME_READ },
    .{ .method = "daemon.storeStatus", .scope_mask = RUNTIME_READ },
    // The gateway intercepts registration and answers with its own bounded,
    // non-persistent identity; caller params are never forwarded.
    .{ .method = "daemon.client.register", .scope_mask = RUNTIME_READ },

    .{ .method = "chat.thread.get", .scope_mask = CHAT_READ },
    .{ .method = "chat.thread.list", .scope_mask = CHAT_READ },
    .{ .method = "chat.message.list", .scope_mask = CHAT_READ },
    .{ .method = "chat.question.list", .scope_mask = CHAT_READ },
    .{ .method = "chat.links.list", .scope_mask = CHAT_READ },
    // Image previews: only images a message in the named thread carries.
    .{ .method = "chat.attachment.read", .scope_mask = CHAT_READ },
    // Skill text: only skills a tool call in the named thread opened.
    .{ .method = "chat.skill.read", .scope_mask = CHAT_READ },
    // The machine Companions: who the user's companions are, their looks,
    // brains, scope, standing orders, and which thread each one talks through.
    .{ .method = "companion.list", .scope_mask = CHAT_READ },
    // Companions R2: activity log, memory files, crew index, needs-you cards.
    .{ .method = "companion.activity.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.memory.read", .scope_mask = CHAT_READ },
    .{ .method = "companion.crew.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.needs_you.list", .scope_mask = CHAT_READ },
    // Standing rules, commitments and the recovery snapshot (contract R9).
    .{ .method = "companion.rule.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.commitment.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.snapshot.get", .scope_mask = CHAT_READ },
    // Pending user decisions (missed-decision follow-up).
    .{ .method = "companion.decision.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.decision.settings.get", .scope_mask = CHAT_READ },
    // A companion's private skills.
    .{ .method = "companion.skill.list", .scope_mask = CHAT_READ },
    .{ .method = "companion.skill.read", .scope_mask = CHAT_READ },
    // Files shared in a companion's chat: chat text, plus the file checks of
    // the gateway's `/api/file`.
    .{ .method = "companion.file.list", .scope_mask = CHAT_READ | REPOSITORY_READ },
    // Change-chip detail: what one self-change did (contract R10).
    .{ .method = "companion.change.get", .scope_mask = CHAT_READ },
    .{ .method = "companion.change.for_tool", .scope_mask = CHAT_READ },
    // Scheduled tasks: prompts the daemon sends into chats later or on a repeat.
    .{ .method = "schedule.list", .scope_mask = CHAT_READ },
    // Real-time voice: list providers (never keys) and mint short-lived
    // provider session tokens; configuring a key needs chat:write.
    .{ .method = "voice.providers", .scope_mask = CHAT_READ },
    .{ .method = "chat.tasks.get", .scope_mask = CHAT_READ },
    .{ .method = "chat.tasks.watch", .scope_mask = CHAT_READ },
    .{ .method = "chat.turn.list", .scope_mask = CHAT_READ },
    .{ .method = "chat.turn.tail", .scope_mask = CHAT_READ },
    .{ .method = "provider.threads.list", .scope_mask = CHAT_READ },

    // Composer shell mode appends to the transcript and executes arbitrary
    // commands, so it needs both chat and terminal write authority.
    .{ .method = "chat.shell.run", .scope_mask = CHAT_WRITE | TERMINAL_WRITE },

    // Staged attachment uploads share the chat-write authority of the turn
    // that will claim them. Named through the protocol constants so the
    // advertised chat.attachments.v1 capability and this allowlist cannot
    // drift apart silently (see the protocol.zig reachability test).
    .{ .method = "chat.links.create", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.create", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.update", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.delete", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.set_active", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.new_conversation", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.memory.write", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.memory.undo", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.memory.remember", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.memory.forget", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.journal.append", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.routine.propose", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.routine.resolve", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.access.request", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.access.resolve", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.ask", .scope_mask = CHAT_WRITE },
    // Companion self-modification (contract R5).
    .{ .method = "companion.self.update_soul", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.update_user", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.update_profile", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.set_autonomy", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.set_scope", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.finish_setup", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self_change.resolve", .scope_mask = CHAT_WRITE },
    // Emoji reactions on chat messages (contract R8).
    .{ .method = "chat.message.react", .scope_mask = CHAT_WRITE },
    // Standing rules, commitments and the recovery snapshot (contract R9).
    .{ .method = "companion.rule.upsert", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.rule.delete", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.commitment.create", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.commitment.update", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.snapshot.set", .scope_mask = CHAT_WRITE },
    // Pending user decisions (missed-decision follow-up).
    .{ .method = "companion.decision.create", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.decision.update", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.decision.resolve", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.decision.settings.set", .scope_mask = CHAT_WRITE },
    // A companion's private skills: the user's edits and its own tools.
    .{ .method = "companion.skill.write", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.skill.remove", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.create_skill", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.update_skill", .scope_mask = CHAT_WRITE },
    .{ .method = "companion.self.remove_skill", .scope_mask = CHAT_WRITE },
    // Moves a companion's conversation to another provider with a handoff.
    .{ .method = "companion.brain.switch", .scope_mask = CHAT_WRITE },
    .{ .method = "schedule.create", .scope_mask = CHAT_WRITE },
    .{ .method = "schedule.update", .scope_mask = CHAT_WRITE },
    .{ .method = "schedule.delete", .scope_mask = CHAT_WRITE },
    .{ .method = "schedule.run", .scope_mask = CHAT_WRITE },
    .{ .method = "voice.session.create", .scope_mask = CHAT_WRITE },
    .{ .method = "voice.provider.configure", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.subagent.open", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.links.clear", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.tasks.blocked", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.tasks.milestone", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.tasks.resume", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.tasks.retitle", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.start", .scope_mask = CHAT_WRITE },
    .{ .method = "provider.slash.run", .scope_mask = CHAT_WRITE },
    .{ .method = attachment_protocol.METHOD_CHAT_ATTACHMENT_CREATE, .scope_mask = CHAT_WRITE },
    .{ .method = attachment_protocol.METHOD_CHAT_ATTACHMENT_APPEND, .scope_mask = CHAT_WRITE },
    .{ .method = attachment_protocol.METHOD_CHAT_ATTACHMENT_COMMIT, .scope_mask = CHAT_WRITE },
    .{ .method = "chat.question.answer", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.approve", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.steer", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.mid_task_reply", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.followup", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.cancel", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.consume", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.turn.record", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.thread.upsert", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.thread.close", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.thread.review", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.thread.move", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.thread.archive.set", .scope_mask = CHAT_WRITE },
    .{ .method = "provider.thread.sync", .scope_mask = CHAT_WRITE },
    .{ .method = "provider.title.generate", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.draft.set", .scope_mask = CHAT_WRITE },
    .{ .method = "chat.message.append", .scope_mask = CHAT_WRITE },
    .{ .method = "surface.upsert", .scope_mask = CHAT_WRITE },
    .{ .method = "surface.clear", .scope_mask = CHAT_WRITE },
    .{ .method = "notification.chatCompletion.upsert", .scope_mask = CHAT_WRITE },
    .{ .method = "notification.chatCompletion.clear", .scope_mask = CHAT_WRITE },

    .{ .method = "session.list", .scope_mask = TERMINAL_READ },
    .{ .method = "session.inspect", .scope_mask = TERMINAL_READ },
    .{ .method = "session.tail", .scope_mask = TERMINAL_READ },
    .{ .method = "session.tail.batch", .scope_mask = TERMINAL_READ },
    .{ .method = "session.screen", .scope_mask = TERMINAL_READ },

    .{ .method = "session.create", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.attach", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.detach", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.write", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.resize", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.kill", .scope_mask = TERMINAL_WRITE },
    .{ .method = "session.cleanup", .scope_mask = TERMINAL_WRITE },

    .{ .method = "workspace.resolve", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.list", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.repository.manifest.get", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.directory.list", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.files.search", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.files.list", .scope_mask = REPOSITORY_READ },
    .{ .method = "workspace.files.read", .scope_mask = REPOSITORY_READ },
    // Saving an edited text file changes the working tree like a commit does,
    // so it needs the same chat:write + repository:read pair.
    .{ .method = "workspace.files.write", .scope_mask = GIT_COMMIT },
    .{ .method = "git.changes.summary", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.status", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.review", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.commit_message", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.workspace", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.file_patch", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.commit", .scope_mask = GIT_COMMIT },
    .{ .method = "git.changes.push", .scope_mask = GIT_COMMIT },
    .{ .method = "git.changes.pull_push", .scope_mask = GIT_COMMIT },
    .{ .method = "git.changes.pr_prepare", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.pr_message", .scope_mask = REPOSITORY_READ },
    .{ .method = "git.changes.pr_create", .scope_mask = GIT_COMMIT },
    .{ .method = "git.changes.pr_status", .scope_mask = REPOSITORY_READ },
    // Marking ready acts on the chat's own PR, like pr_create. pr_merge is
    // appended below from PR_MERGE_PAIRED_SCOPE_MASK (owner-only for now).
    .{ .method = "git.changes.pr_ready", .scope_mask = GIT_COMMIT },
    // Rewind preview reads the chat's files and freezes an in-memory plan,
    // like a commit review. `chat.rewind.apply` / `chat.rewind.undo` write the
    // working tree and stay owner-only (desktop) in v1: not listed here.
    .{ .method = "chat.rewind.preview", .scope_mask = GIT_COMMIT },
    // Issue intake reads only the workspace's own GitHub remotes (the daemon
    // refuses any other repository), like pr_prepare reads PRs; linking an
    // issue to a chat is chat metadata.
    .{ .method = "issue.list", .scope_mask = REPOSITORY_READ },
    .{ .method = "issue.view", .scope_mask = REPOSITORY_READ },
    .{ .method = "chat.issue.link", .scope_mask = CHAT_WRITE },
    // config.commit.set is owner-only, like config.ui.set and
    // config.favoriteModel.set: shared settings are not paired-device RPCs.

    .{ .method = "links.open", .scope_mask = REPOSITORY_WRITE | CHAT_WRITE },
    .{ .method = "workspace.create", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.close", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.upsert", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.reorder", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.repository.upsert", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.repository.remove", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.repository.default.set", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.repository.binding.upsert", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.attach", .scope_mask = REPOSITORY_WRITE },
    .{ .method = "workspace.repository.binding.remove", .scope_mask = REPOSITORY_WRITE },

    // Self-service and push calls are bound to the authenticated device by the gateway.
    .{ .method = METHOD_DEVICE_SELF_GET, .scope_mask = scopeBit(.device_read) },
    // Signing out must remain available to default (non-device:write) grants.
    .{ .method = METHOD_DEVICE_SELF_REVOKE, .scope_mask = scopeBit(.device_read) },
    // Describes only the calling device, like self-service; legacy grants have device:read.
    .{ .method = METHOD_DEVICE_CLIENT_INFO_REPORT, .scope_mask = scopeBit(.device_read) },
    .{ .method = "device.push.register", .scope_mask = scopeBit(.device_write) },
    .{ .method = "device.push.unregister", .scope_mask = scopeBit(.device_write) },
    .{ .method = "device.push.test", .scope_mask = scopeBit(.device_write) },
    // Owner-authorized peer host introductions require device:write (Full preset)
    // and are further restricted by the daemon to uncapped owner devices.
    .{ .method = METHOD_PEER_INTRODUCE_STATUS, .scope_mask = scopeBit(.device_write) },
    .{ .method = METHOD_PEER_INTRODUCE_GRANT, .scope_mask = scopeBit(.device_write) },
    .{ .method = METHOD_PEER_INTRODUCE_ACCEPT, .scope_mask = scopeBit(.device_write) },

    // Managed processes run arbitrary project commands, so they sit behind
    // their own opt-in scopes rather than terminal or repository authority.
    .{ .method = "process.list", .scope_mask = PROCESS_READ },
    .{ .method = "process.definitions", .scope_mask = PROCESS_READ },
    .{ .method = "process.start", .scope_mask = PROCESS_WRITE },
    .{ .method = "process.restart", .scope_mask = PROCESS_WRITE },
    .{ .method = "process.stop", .scope_mask = PROCESS_WRITE },
} ++ PR_MERGE_PAIRED_ENTRY;

/// Who may merge a pull request from a paired device: `git.changes.pr_merge`,
/// which also turns on auto-merge, lands commits on the base branch (usually
/// the default branch). Owner decision pending: null keeps it owner-only
/// (paired sessions are refused with `PR_MERGE_OWNER_ONLY_MESSAGE`). To let
/// the Chat preset merge like it creates PRs, change only this line to
/// `GIT_COMMIT` (chat:write + repository:read).
pub const PR_MERGE_PAIRED_SCOPE_MASK: ?u16 = null;

pub const METHOD_PR_MERGE: []const u8 = "git.changes.pr_merge";
pub const PR_MERGE_OWNER_ONLY_MESSAGE: []const u8 = "Merging is only available on the computer running Verde.";

const PR_MERGE_PAIRED_ENTRY = if (PR_MERGE_PAIRED_SCOPE_MASK) |mask|
    [1]PairedRpcMethod{.{ .method = METHOD_PR_MERGE, .scope_mask = mask }}
else
    [0]PairedRpcMethod{};

/// The user-facing reason a paired session may not call `method`, for
/// methods refused on purpose; null for every other refusal (the gateway's
/// generic message).
pub fn pairedDenialMessage(method: []const u8) ?[]const u8 {
    if (PR_MERGE_PAIRED_SCOPE_MASK == null and std.mem.eql(u8, method, METHOD_PR_MERGE)) return PR_MERGE_OWNER_ONLY_MESSAGE;
    return null;
}

/// Return the exact scope mask required to forward one runtime RPC through a
/// paired session. Unknown and owner-only methods return null and therefore
/// fail closed. This is the single policy used by HTTP and WebSocket paths.
pub fn requiredScopeMaskForRpc(method: []const u8) ?u16 {
    for (PAIRED_RPC_METHODS) |entry| {
        if (std.mem.eql(u8, method, entry.method)) return entry.scope_mask;
    }
    return null;
}

/// Validate a user-visible device label before it enters durable runtime data.
pub fn validateDeviceLabel(value: []const u8) !void {
    if (value.len == 0) return error.DeviceLabelRequired;
    if (value.len > MAX_DEVICE_LABEL_BYTES) return error.DeviceLabelTooLong;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidDeviceLabel;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidDeviceLabel;
    }
}

/// Validate a canonical opaque identifier without accepting aliases.
pub fn validateGrantId(value: []const u8) !void {
    if (!isCanonicalLowerHex(value, GRANT_ID_HEX_BYTES)) return error.InvalidGrantId;
}

/// Validate a canonical opaque identifier without accepting aliases.
pub fn validateDeviceId(value: []const u8) !void {
    if (!isCanonicalLowerHex(value, DEVICE_ID_HEX_BYTES)) return error.InvalidDeviceId;
}

/// Validate the encoded entropy returned once for a grant or device.
pub fn validateSecret(value: []const u8) !void {
    if (!isCanonicalLowerHex(value, SECRET_HEX_BYTES)) return error.InvalidAccessSecret;
}

/// Pairing grants are deliberately short lived even when requested locally.
pub fn validatePairingTtl(ttl_seconds: u32) !void {
    if (ttl_seconds == 0 or ttl_seconds > MAX_PAIRING_TTL_SECONDS) {
        return error.InvalidPairingTtl;
    }
}

fn isCanonicalLowerHex(value: []const u8, expected_len: usize) bool {
    if (value.len != expected_len) return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

/// Local administrator request. `ttl_seconds` is bounded again by the owner.
pub const PairingGrantCreateRequest = struct {
    access_protocol_version: u32,
    label: ?[]const u8 = null,
    ttl_seconds: u32 = DEFAULT_PAIRING_TTL_SECONDS,
    /// Omit scopes to select a preset (Full by default). Explicit scopes are custom.
    scopes: []const []const u8 = &.{},
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    /// Explicit owner opt-in allowing the paired device to orchestrate transitive
    /// peer host introductions (`peer.introduce.v1`). Always defaults to false so
    /// a shared Full pairing is never by itself consent for transitive introductions.
    allow_peer_intro: bool = false,
};

pub const PairingGrantListRequest = struct {
    access_protocol_version: u32,
};

/// Secret-bearing local result for a future explicit administrator surface.
/// Generic serialization redacts the token; wire output must be deliberate.
pub const PairingGrantCreateResult = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    access_protocol_version: u32,
    runtime_id: []const u8,
    instance_id: []const u8,
    grant_id: []const u8,
    pairing_token: Secret,
    expires_at_ms: i64,
    scopes: []const []const u8,
};

/// Durable non-secret administrator view of a one-time pairing grant.
pub const PairingGrantRecord = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    grant_id: []const u8,
    label: ?[]const u8 = null,
    scopes: []const []const u8,
    created_at_ms: i64,
    expires_at_ms: i64,
    consumed_at_ms: ?i64 = null,
    revoked_at_ms: ?i64 = null,
};

pub const PairingGrantListResult = struct {
    access_protocol_version: u32,
    runtime_id: []const u8,
    instance_id: []const u8,
    grants: []const PairingGrantRecord,
};

pub const PairingGrantRevokeRequest = struct {
    access_protocol_version: u32,
    grant_id: []const u8,
};

pub const PairingGrantRevokeResult = struct {
    access_protocol_version: u32,
    revoked: bool,
    grant_id: []const u8,
};

/// Remote exchange with optional retry recovery on capable hosts.
/// Authentication inputs reject unknown fields instead of silently accepting them.
pub const PairingGrantExchangeRequest = struct {
    access_protocol_version: u32,
    grant_id: []const u8,
    pairing_token: Secret,
    device_label: []const u8,
    /// Random 16-byte value encoded as canonical lowercase hex, reused on retries.
    client_nonce: ?[]const u8 = null,
};

/// Strict authentication-input parser. Unknown/duplicate fields, missing
/// versions, noncanonical secrets, and oversized bodies fail closed.
pub fn parsePairingGrantExchangeRequest(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(PairingGrantExchangeRequest) {
    if (body.len > MAX_PAIR_EXCHANGE_BODY_BYTES) return error.PairExchangeBodyTooLarge;
    var parsed = try std.json.parseFromSlice(PairingGrantExchangeRequest, allocator, body, .{});
    errdefer parsed.deinit();
    if (parsed.value.access_protocol_version != ACCESS_PROTOCOL_VERSION) {
        return error.IncompatibleAccessProtocol;
    }
    try validateGrantId(parsed.value.grant_id);
    try validateSecret(parsed.value.pairing_token.reveal());
    try validateDeviceLabel(parsed.value.device_label);
    if (parsed.value.client_nonce) |nonce| try validateGrantId(nonce);
    return parsed;
}

/// Long-lived device material is returned once and stored by clients only in
/// their OS credential store. The runtime retains a verifier, not this value.
pub const PairingGrantExchangeResult = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    access_protocol_version: u32,
    runtime_id: []const u8,
    instance_id: []const u8,
    device_id: []const u8,
    device_credential: Secret,
    scopes: []const []const u8,
};

/// Non-secret identity and endpoint advertisement exposed by an explicitly
/// configured HTTPS reverse-proxy profile.
pub const RuntimeEndpointMetadata = struct {
    access_protocol_version: u32,
    runtime_id: []const u8,
    instance_id: []const u8,
    https_url: []const u8,
    wss_url: []const u8,
    capabilities: []const []const u8,
};

pub const PairingRequestStatus = enum { pending, approved, denied, expired };

/// Requester body for `POST /auth/pair/request`. The requester generates the
/// random `request_id` (canonical 32-hex) and keeps it private: it is the
/// handle used to poll for the decision.
pub const PairingRequestHttpRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    device_label: []const u8,
};

/// Requester body for `POST /auth/pair/request/status`. A POST body keeps the
/// request id out of URLs and access logs.
pub const PairingRequestPollHttpRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
};

pub fn parsePairingRequestHttpRequest(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(PairingRequestHttpRequest) {
    if (body.len > MAX_PAIR_REQUEST_BODY_BYTES) return error.PairRequestBodyTooLarge;
    var parsed = try std.json.parseFromSlice(PairingRequestHttpRequest, allocator, body, .{});
    errdefer parsed.deinit();
    if (parsed.value.access_protocol_version != ACCESS_PROTOCOL_VERSION) return error.IncompatibleAccessProtocol;
    try validatePairRequestId(parsed.value.request_id);
    try validateDeviceLabel(parsed.value.device_label);
    return parsed;
}

pub fn parsePairingRequestPollHttpRequest(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(PairingRequestPollHttpRequest) {
    if (body.len > MAX_PAIR_REQUEST_BODY_BYTES) return error.PairRequestBodyTooLarge;
    var parsed = try std.json.parseFromSlice(PairingRequestPollHttpRequest, allocator, body, .{});
    errdefer parsed.deinit();
    if (parsed.value.access_protocol_version != ACCESS_PROTOCOL_VERSION) return error.IncompatibleAccessProtocol;
    try validatePairRequestId(parsed.value.request_id);
    return parsed;
}

/// Gateway → daemon. The requester identity comes only from the Tailscale
/// Serve envelope the gateway verified, never from the request body.
pub const PairingRequestSubmitRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    device_label: []const u8,
    requester_login: []const u8,
    requester_name: ?[]const u8 = null,
    requester_address: []const u8,
};

pub const PairingRequestSubmitResult = struct {
    access_protocol_version: u32,
    status: PairingRequestStatus,
    match_code: []const u8,
    expires_at_ms: i64,
};

/// Gateway → daemon. Polls are bound to the identity and tailnet address that
/// submitted the request; a mismatch is indistinguishable from an unknown id.
pub const PairingRequestPollRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    requester_login: []const u8,
    requester_address: []const u8,
};

/// `approved` carries the one-time grant exactly once; later polls report
/// `expired`. The grant is exchanged through `/auth/pair/exchange`.
pub const PairingRequestPollResult = struct {
    access_protocol_version: u32,
    status: PairingRequestStatus,
    match_code: []const u8,
    expires_at_ms: i64,
    runtime_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    grant_id: ?[]const u8 = null,
    pairing_token: ?Secret = null,
    preset: ?PairingPreset = null,
};

pub const PairingRequestListRequest = struct {
    access_protocol_version: u32,
};

/// Owner view of one request. Never contains grant material.
pub const PairingRequestRecord = struct {
    request_id: []const u8,
    device_label: []const u8,
    requester_login: []const u8,
    requester_name: ?[]const u8 = null,
    match_code: []const u8,
    created_at_ms: i64,
    expires_at_ms: i64,
    status: PairingRequestStatus,
};

pub const PairingRequestListResult = struct {
    access_protocol_version: u32,
    now_ms: i64,
    requests: []const PairingRequestRecord,
};

pub const PairingRequestDecideRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    allow: bool,
    preset: PairingPreset = .full,
};

pub const PairingRequestDecideResult = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    status: PairingRequestStatus,
};

/// Request ids are 16 random bytes in canonical lowercase hex.
pub fn validatePairRequestId(value: []const u8) !void {
    if (!isCanonicalLowerHex(value, GRANT_ID_HEX_BYTES)) return error.InvalidPairRequestId;
}

/// Tailscale login names (`user@example.com`, `name@github`): printable ASCII
/// without spaces, bounded.
pub fn validateRequesterLogin(value: []const u8) !void {
    if (value.len == 0 or value.len > MAX_REQUESTER_LOGIN_BYTES) return error.InvalidRequesterLogin;
    for (value) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return error.InvalidRequesterLogin;
    }
}

pub fn validateMatchCode(value: []const u8) !void {
    if (value.len != PAIR_MATCH_CODE_LEN) return error.InvalidMatchCode;
    for (value) |byte| {
        if (std.mem.indexOfScalar(u8, PAIR_MATCH_CODE_ALPHABET, byte) == null) return error.InvalidMatchCode;
    }
}

/// Map uniformly random bytes onto the match-code alphabet (rejection
/// sampling keeps every symbol equally likely). Returns false when the input
/// ran out before every symbol was filled.
pub fn matchCodeFromRandom(random_bytes: []const u8, out: *[PAIR_MATCH_CODE_LEN]u8) bool {
    const alphabet_len: u16 = PAIR_MATCH_CODE_ALPHABET.len;
    const limit: u16 = 256 - (256 % alphabet_len);
    var filled: usize = 0;
    for (random_bytes) |byte| {
        if (filled == out.len) break;
        if (byte >= limit) continue;
        out[filled] = PAIR_MATCH_CODE_ALPHABET[byte % alphabet_len];
        filled += 1;
    }
    return filled == out.len;
}

/// Short requester tag for prompts: `j.riche64@example.com` → `j.riche64@`.
pub fn requesterLoginShort(login: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, login, '@') orelse return login;
    return login[0 .. at + 1];
}

pub const DeviceRecord = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    device_id: []const u8,
    grant_id: ?[]const u8 = null,
    source: DeviceSource = .pair,
    source_id: ?[]const u8 = null,
    label: []const u8,
    scopes: []const []const u8,
    created_at_ms: i64,
    last_used_at_ms: ?i64 = null,
    revoked_at_ms: ?i64 = null,
};

/// Identity is supplied by the gateway, never trusted from paired input.
pub const DeviceSelfRequest = struct {
    access_protocol_version: u32 = ACCESS_PROTOCOL_VERSION,
    device_id: []const u8,
};

pub const DeviceSelfResult = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    device_id: []const u8,
    label: []const u8,
    scopes: []const []const u8,
    created_at_ms: i64,
    last_used_at_ms: ?i64,
};

pub const DeviceSource = enum { pair, connect };

pub const DeviceListResult = struct {
    access_protocol_version: u32,
    runtime_id: []const u8,
    instance_id: []const u8,
    devices: []const DeviceRecord,
};

pub const DeviceListRequest = struct {
    access_protocol_version: u32,
};

pub const DeviceRevokeRequest = struct {
    access_protocol_version: u32,
    device_id: []const u8,
};

pub const DeviceRevokeResult = struct {
    access_protocol_version: u32,
    revoked: bool,
    device_id: []const u8,
};

/// The device ID and credential are carried only by the Authorization header;
/// request bodies and ordinary structured request logs never contain them.
pub const AccessTokenRequest = struct {
    access_protocol_version: u32,
    requested_scopes: []const []const u8,
};

pub fn parseAccessTokenRequest(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(AccessTokenRequest) {
    if (body.len > MAX_PAIR_EXCHANGE_BODY_BYTES) return error.AccessRequestBodyTooLarge;
    var parsed = try std.json.parseFromSlice(AccessTokenRequest, allocator, body, .{});
    errdefer parsed.deinit();
    if (parsed.value.access_protocol_version != ACCESS_PROTOCOL_VERSION) {
        return error.IncompatibleAccessProtocol;
    }
    try validateScopeNames(parsed.value.requested_scopes);
    return parsed;
}

pub const AccessTokenResult = struct {
    access_protocol_version: u32,
    access_token: Secret,
    token_type: []const u8,
    expires_at_ms: i64,
    scopes: []const []const u8,
};

pub const WebSocketTicketRequest = struct {
    access_protocol_version: u32,
};

pub fn parseWebSocketTicketRequest(
    allocator: std.mem.Allocator,
    body: []const u8,
) !std.json.Parsed(WebSocketTicketRequest) {
    if (body.len > MAX_PAIR_EXCHANGE_BODY_BYTES) return error.AccessRequestBodyTooLarge;
    var parsed = try std.json.parseFromSlice(WebSocketTicketRequest, allocator, body, .{});
    errdefer parsed.deinit();
    if (parsed.value.access_protocol_version != ACCESS_PROTOCOL_VERSION) {
        return error.IncompatibleAccessProtocol;
    }
    return parsed;
}

pub const WebSocketTicketResult = struct {
    access_protocol_version: u32,
    ticket: Secret,
    expires_at_ms: i64,
};

/// Secret-bearing requests accepted only over the private daemon transport.
pub const DeviceAuthenticateRequest = struct {
    access_protocol_version: u32,
    device_id: []const u8,
    device_credential: Secret,
    requested_scopes: []const []const u8,
};

pub const DeviceAuthorizeRequest = struct {
    access_protocol_version: u32,
    device_id: []const u8,
    required_scopes: []const []const u8,
};

pub const DeviceAuthorizationResult = struct {
    preset: ?PairingPreset = null,
    max_access_mode: ?AccessMode = null,
    access_protocol_version: u32,
    device_id: []const u8,
    scopes: []const []const u8,
};

test "access scopes use frozen names and reject aliases or duplicates" {
    try std.testing.expectEqual(Scope.terminal_write, try parseScope("terminal:write"));
    try std.testing.expectError(error.UnknownAccessScope, parseScope("TERMINAL:WRITE"));
    try std.testing.expectError(error.UnknownAccessScope, parseScope("terminal_write"));
    try validateScopeNames(&DEFAULT_SCOPE_NAMES);
    try std.testing.expectError(error.AccessScopesRequired, validateScopeNames(&.{}));
    try std.testing.expectError(
        error.DuplicateAccessScope,
        validateScopeNames(&.{ "runtime:read", "runtime:read" }),
    );
    const mask = try scopeMask(&.{ "runtime:read", "terminal:write" });
    try std.testing.expect(scopeMaskContains(mask, try scopeMask(&.{"runtime:read"})));
    try std.testing.expect(!scopeMaskContains(mask, try scopeMask(&.{"chat:write"})));
    const names = try scopeNamesAlloc(std.testing.allocator, mask);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("runtime:read", names[0]);
    try std.testing.expectEqualStrings("terminal:write", names[1]);
}

test "opaque access identifiers and pairing TTLs are canonical" {
    try validateGrantId("0123456789abcdef0123456789abcdef");
    try validateDeviceId("fedcba9876543210fedcba9876543210");
    try validateSecret(&@as([SECRET_HEX_BYTES]u8, @splat('a')));
    try std.testing.expectError(
        error.InvalidGrantId,
        validateGrantId("0123456789ABCDEF0123456789ABCDEF"),
    );
    try std.testing.expectError(error.InvalidAccessSecret, validateSecret("short"));
    try validatePairingTtl(DEFAULT_PAIRING_TTL_SECONDS);
    try std.testing.expectError(error.InvalidPairingTtl, validatePairingTtl(0));
    try std.testing.expectError(
        error.InvalidPairingTtl,
        validatePairingTtl(MAX_PAIRING_TTL_SECONDS + 1),
    );
}

test "pair exchange and WebSocket ticket DTOs have stable object shapes" {
    const request: PairingGrantExchangeRequest = .{
        .access_protocol_version = ACCESS_PROTOCOL_VERSION,
        .grant_id = "grant-1",
        .pairing_token = .{ .bytes = "pair-secret" },
        .device_label = "Laptop",
    };
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, request, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "pair-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, REDACTED_SECRET) != null);

    const wire =
        \\{"access_protocol_version":1,"grant_id":"0123456789abcdef0123456789abcdef","pairing_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","device_label":"Laptop"}
    ;
    var parsed = try parsePairingGrantExchangeRequest(std.testing.allocator, wire);
    defer parsed.deinit();
    try std.testing.expectEqual(ACCESS_PROTOCOL_VERSION, parsed.value.access_protocol_version);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", parsed.value.grant_id);
    try std.testing.expectEqualStrings(&@as([SECRET_HEX_BYTES]u8, @splat('a')), parsed.value.pairing_token.reveal());
    try std.testing.expectEqualStrings("Laptop", parsed.value.device_label);
    try std.testing.expectError(
        error.UnknownField,
        parsePairingGrantExchangeRequest(std.testing.allocator,
            \\{"access_protocol_version":1,"grant_id":"0123456789abcdef0123456789abcdef","pairing_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","device_label":"Laptop","future":true}
        ),
    );
    try std.testing.expectError(
        error.MissingField,
        parsePairingGrantExchangeRequest(std.testing.allocator,
            \\{"grant_id":"0123456789abcdef0123456789abcdef","pairing_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","device_label":"Laptop"}
        ),
    );
    try std.testing.expectError(
        error.DuplicateField,
        parsePairingGrantExchangeRequest(std.testing.allocator,
            \\{"access_protocol_version":1,"access_protocol_version":1,"grant_id":"0123456789abcdef0123456789abcdef","pairing_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","device_label":"Laptop"}
        ),
    );

    const ticket_request = try std.json.Stringify.valueAlloc(
        std.testing.allocator,
        WebSocketTicketRequest{ .access_protocol_version = ACCESS_PROTOCOL_VERSION },
        .{},
    );
    defer std.testing.allocator.free(ticket_request);
    try std.testing.expectEqualStrings("{\"access_protocol_version\":1}", ticket_request);
}

test "links.open requires both repository:write and chat:write" {
    const required = requiredScopeMaskForRpc("links.open").?;
    const repository = scopeBit(.repository_write);
    const chat = scopeBit(.chat_write);
    try std.testing.expectEqual(repository | chat, required);
    try std.testing.expect(!scopeMaskContains(repository, required));
    try std.testing.expect(!scopeMaskContains(chat, required));
    try std.testing.expect(scopeMaskContains(repository | chat, required));
}

test "paired RPC scope policy is exact and fails closed" {
    try std.testing.expectEqual(
        scopeBit(.chat_write),
        requiredScopeMaskForRpc("chat.turn.start").?,
    );
    // Staged attachment uploads share the chat-write authority of the turn
    // that will claim them.
    try std.testing.expectEqual(
        scopeBit(.chat_write),
        requiredScopeMaskForRpc("chat.attachment.create").?,
    );
    try std.testing.expectEqual(
        scopeBit(.chat_write),
        requiredScopeMaskForRpc("chat.attachment.append").?,
    );
    try std.testing.expectEqual(
        scopeBit(.chat_write),
        requiredScopeMaskForRpc("chat.attachment.commit").?,
    );
    try std.testing.expectEqual(
        scopeBit(.terminal_read),
        requiredScopeMaskForRpc("session.tail").?,
    );
    try std.testing.expectEqual(
        webSocketBootstrapScopeMask(),
        requiredScopeMaskForRpc("core.snapshot").?,
    );
    // A skill a chat opened is read with the same access as its messages.
    try std.testing.expectEqual(scopeBit(.chat_read), requiredScopeMaskForRpc("chat.skill.read").?);
    try std.testing.expectEqual(requiredScopeMaskForRpc("chat.message.list").?, requiredScopeMaskForRpc("chat.skill.read").?);
    try std.testing.expectEqual(scopeBit(.chat_read) | scopeBit(.repository_read), requiredScopeMaskForRpc("companion.file.list").?);
    // Issue intake: reads like pr_prepare, links like other chat metadata.
    try std.testing.expectEqual(scopeBit(.repository_read), requiredScopeMaskForRpc("issue.list").?);
    try std.testing.expectEqual(scopeBit(.repository_read), requiredScopeMaskForRpc("issue.view").?);
    try std.testing.expectEqual(scopeBit(.chat_write), requiredScopeMaskForRpc("chat.issue.link").?);
    try std.testing.expect(requiredScopeMaskForRpc("daemon.stop") == null);
    try std.testing.expect(requiredScopeMaskForRpc("future.method") == null);
    try std.testing.expect(requiredScopeMaskForRpc(METHOD_DAEMON_DEVICE_AUTHORIZE) == null);
}

test "merging a pull request follows the one owner-only switch; status and ready stay paired" {
    const chat_preset = scopeBit(.chat_write) | scopeBit(.repository_read);
    try std.testing.expectEqual(scopeBit(.repository_read), requiredScopeMaskForRpc("git.changes.pr_status").?);
    try std.testing.expectEqual(chat_preset, requiredScopeMaskForRpc("git.changes.pr_ready").?);
    try std.testing.expectEqual(chat_preset, requiredScopeMaskForRpc("git.changes.pr_create").?);
    // pr_merge (and with it auto-merge) is reachable exactly when the switch says so.
    try std.testing.expectEqual(PR_MERGE_PAIRED_SCOPE_MASK, requiredScopeMaskForRpc(METHOD_PR_MERGE));
    if (PR_MERGE_PAIRED_SCOPE_MASK == null) {
        try std.testing.expect(requiredScopeMaskForRpc(METHOD_PR_MERGE) == null);
        try std.testing.expectEqualStrings("Merging is only available on the computer running Verde.", pairedDenialMessage(METHOD_PR_MERGE).?);
    } else {
        try std.testing.expect(pairedDenialMessage(METHOD_PR_MERGE) == null);
    }
    var listed: usize = 0;
    for (PAIRED_RPC_METHODS) |entry| {
        if (std.mem.eql(u8, entry.method, METHOD_PR_MERGE)) listed += 1;
    }
    try std.testing.expectEqual(@as(usize, if (PR_MERGE_PAIRED_SCOPE_MASK == null) 0 else 1), listed);
    try std.testing.expect(pairedDenialMessage("git.changes.pr_ready") == null);
    try std.testing.expect(pairedDenialMessage("daemon.stop") == null);
}

test "rewind preview needs chat:write + repository:read and apply/undo stay owner-only" {
    try std.testing.expectEqual(scopeBit(.chat_write) | scopeBit(.repository_read), requiredScopeMaskForRpc("chat.rewind.preview").?);
    try std.testing.expect(requiredScopeMaskForRpc("chat.rewind.apply") == null);
    try std.testing.expect(requiredScopeMaskForRpc("chat.rewind.undo") == null);
}

test "new access scopes are opt-in and preserve stored scope bits" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u16, 0xff), try scopeMask(&DEFAULT_SCOPE_NAMES));
    const stored = try scopeNamesAlloc(allocator, 0xff);
    defer allocator.free(stored);
    try std.testing.expectEqualSlices([]const u8, &DEFAULT_SCOPE_NAMES, stored);
    try validateScopeNames(&ALL_SCOPE_NAMES);
    inline for (.{ Scope.process_read, Scope.process_write, Scope.device_write }, 8..) |scope, bit| {
        try std.testing.expectEqual(@as(u16, 1) << bit, scopeBit(scope));
        try std.testing.expectEqual(scope, try parseScope(scope.wireName()));
        const names = try scopeNamesAlloc(allocator, scopeBit(scope));
        defer allocator.free(names);
        try std.testing.expectEqualStrings(scope.wireName(), names[0]);
        try std.testing.expect(!scopeMaskContains(0xff, scopeBit(scope)));
    }
}

test "P2 daemon RPC mappings require their exact scopes and desktop methods stay excluded" {
    const cases = .{
        .{ "workspace.close", Scope.repository_write },
        .{ "workspace.attach", Scope.repository_write },
        .{ "chat.subagent.open", Scope.chat_write },
        .{ "provider.threads.list", Scope.chat_read },
        .{ "provider.title.generate", Scope.chat_write },
        .{ "process.list", Scope.process_read },
        .{ "process.definitions", Scope.process_read },
        .{ "process.start", Scope.process_write },
        .{ "process.restart", Scope.process_write },
        .{ "process.stop", Scope.process_write },
        .{ "daemon.client.register", Scope.runtime_read },
        .{ "providers.usage", Scope.runtime_read },
    };
    inline for (cases) |case| try std.testing.expectEqual(scopeBit(case[1]), requiredScopeMaskForRpc(case[0]).?);
    // The delta opt-in is authorized exactly like the stream it configures.
    try std.testing.expectEqual(requiredScopeMaskForRpc("core.changes").?, requiredScopeMaskForRpc("core.changes.mode").?);
    for ([_][]const u8{
        "workspace.rename",         "workspace.identity",
        "chat.open_subagent",       "terminal.open",
        "terminal.tail",            "terminal.screen",
        "terminal.write",           "terminal.key",
        "workspaces",               "panes",
        "chat.status",              "config.ui.set",
        "web.directory.list",       "config.commit.set",
        "config.favoriteModel.set",
    }) |method| try std.testing.expect(requiredScopeMaskForRpc(method) == null);
}

test "approval pairing DTOs parse strictly and validate identities" {
    const allocator = std.testing.allocator;
    var parsed = try parsePairingRequestHttpRequest(allocator,
        \\{"access_protocol_version":1,"request_id":"0123456789abcdef0123456789abcdef","device_label":"lightning"}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("lightning", parsed.value.device_label);
    try std.testing.expectError(error.UnknownField, parsePairingRequestHttpRequest(allocator,
        \\{"access_protocol_version":1,"request_id":"0123456789abcdef0123456789abcdef","device_label":"x","requester_login":"forged@example.com"}
    ));
    try std.testing.expectError(error.InvalidPairRequestId, parsePairingRequestHttpRequest(allocator,
        \\{"access_protocol_version":1,"request_id":"0123456789ABCDEF0123456789ABCDEF","device_label":"x"}
    ));
    try std.testing.expectError(error.IncompatibleAccessProtocol, parsePairingRequestPollHttpRequest(allocator,
        \\{"access_protocol_version":2,"request_id":"0123456789abcdef0123456789abcdef"}
    ));
    try validateRequesterLogin("j.riche64@gmail.com");
    try std.testing.expectError(error.InvalidRequesterLogin, validateRequesterLogin(""));
    try std.testing.expectError(error.InvalidRequesterLogin, validateRequesterLogin("a b@c"));
    try std.testing.expectEqualStrings("j.riche64@", requesterLoginShort("j.riche64@gmail.com"));
    try std.testing.expectEqualStrings("tagged-device", requesterLoginShort("tagged-device"));
    try std.testing.expect(requiredScopeMaskForRpc(METHOD_DAEMON_PAIRING_REQUEST_DECIDE) == null);
    try std.testing.expect(requiredScopeMaskForRpc(METHOD_DAEMON_PAIRING_REQUEST_POLL) == null);
}

test "match codes use the unambiguous alphabet without modulo bias" {
    var code: [PAIR_MATCH_CODE_LEN]u8 = undefined;
    // 248..255 are rejected for the 31-symbol alphabet; the rest map in order.
    try std.testing.expect(matchCodeFromRandom(&.{ 255, 0, 250, 1, 30, 31 }, &code));
    try std.testing.expectEqualStrings("23Z2", &code);
    try validateMatchCode(&code);
    try std.testing.expect(!matchCodeFromRandom(&.{ 255, 254, 0 }, &code));
    try std.testing.expectError(error.InvalidMatchCode, validateMatchCode("4F0K"));
    try std.testing.expectError(error.InvalidMatchCode, validateMatchCode("4F2"));
}
