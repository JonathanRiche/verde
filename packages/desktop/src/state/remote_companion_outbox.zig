//! What a person writes to companions on paired machines: the unsent text per
//! companion, and each message from Enter until her machine has taken it.
//!
//! The text stays in the box until then. A message that is refused or gets no
//! answer leaves it there, with the reason. Both are kept by companion, so
//! switching companions or closing the panel changes nothing.

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const runtime_service_mod = @import("../runtime/service.zig");

const log = std.log.scoped(.remote_companion_outbox);
const Companion = roster_mod.Companion;
const RpcTicket = runtime_service_mod.RpcTicket;
const RpcCallResult = runtime_service_mod.RpcCallResult;

/// How long a message keeps trying a machine that is busy or not answering.
pub const GIVE_UP_MS: i64 = 20_000;
pub const RETRY_MS: i64 = 1_000;

/// The machine a companion lives on. Two connections to one machine share it.
fn machineOf(entry: *const Companion) []const u8 {
    return if (entry.canonical_host_id.isEmpty()) entry.hostIdSlice() else entry.canonical_host_id.slice();
}

const Owner = struct {
    machine: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},

    fn of(entry: *const Companion) Owner {
        var self: Owner = .{ .companion_id = entry.id };
        self.machine.set(machineOf(entry));
        return self;
    }

    fn eql(self: *const Owner, other: *const Owner) bool {
        return self.machine.eql(other.machine.slice()) and self.companion_id.eql(other.companion_id.slice());
    }
};

const Draft = struct { owner: Owner, text: []u8 };

const Message = struct {
    const Step = enum {
        /// Asks her machine for her access, model and effort. A turn without
        /// an access level gets full access there, and keeps it.
        read_settings,
        start_turn,
        /// Refused or unanswered; `failure` says why. Enter tries again.
        stopped,
    };

    owner: Owner,
    name: roster_mod.Name = .{},
    host_label: roster_mod.Name = .{},
    profile_id: roster_mod.Text(64) = .{},
    workspace_id: roster_mod.Ref = .{},
    thread_id: roster_mod.Ref = .{},
    /// Stays the same on every retry: her machine takes each id once.
    turn_id: roster_mod.Text(64) = .{},
    prompt: []u8,
    /// What the box held at Enter; empty when a button sent the prompt.
    draft: []u8,
    step: Step = .read_settings,
    ticket: ?RpcTicket = null,
    next_try_ms: i64 = 0,
    give_up_ms: i64 = 0,
    /// A start went out and its answer was lost.
    may_have_arrived: bool = false,
    settings: ?std.json.Parsed(std.json.Value) = null,
    failure: roster_mod.Text(256) = .{},

    fn deinit(self: *Message, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        allocator.free(self.draft);
        if (self.settings) |*settings| settings.deinit();
        self.* = undefined;
    }

    fn sending(self: *const Message) bool {
        return self.step != .stopped;
    }

    fn messageId(self: *const Message, buf: *[80]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}:user", .{self.turn_id.slice()}) catch unreachable;
    }

    fn route(self: *Message, entry: *const Companion) void {
        self.name = entry.name;
        self.host_label.set(entry.hostLabelSlice());
        self.profile_id.set(entry.profile_id.slice());
        self.workspace_id.set(if (entry.home_workspace_id.isEmpty()) roster_mod.HOME_WORKSPACE_ID else entry.home_workspace_id.slice());
        self.thread_id.set(entry.thread_id.slice());
    }
};

pub const Outbox = struct {
    drafts: std.ArrayListUnmanaged(Draft) = .empty,
    messages: std.ArrayListUnmanaged(Message) = .empty,
    /// The companion whose box a delivered message emptied; see `takeEmptied`.
    emptied: ?Owner = null,
    unseen_failure: ?Owner = null,

    pub fn deinit(self: *Outbox, allocator: std.mem.Allocator) void {
        for (self.drafts.items) |*entry| allocator.free(entry.text);
        self.drafts.deinit(allocator);
        for (self.messages.items) |*message| message.deinit(allocator);
        self.messages.deinit(allocator);
        self.* = .{};
    }

    // ---- unsent text -------------------------------------------------------

    pub fn draft(self: *const Outbox, entry: *const Companion) []const u8 {
        const owner: Owner = .of(entry);
        return self.draftOf(&owner);
    }

    fn draftOf(self: *const Outbox, owner: *const Owner) []const u8 {
        for (self.drafts.items) |*kept| if (kept.owner.eql(owner)) return kept.text;
        return "";
    }

    /// Follows the box as the person types. Emptying it drops a message that
    /// was not sent: the same words written later are a new message.
    pub fn setDraft(self: *Outbox, allocator: std.mem.Allocator, entry: *const Companion, text: []const u8) !void {
        const owner: Owner = .of(entry);
        try self.saveDraft(allocator, &owner, text);
        if (text.len > 0) return;
        const index = self.indexOf(&owner) orelse return;
        if (!self.messages.items[index].sending()) self.drop(allocator, index);
    }

    fn saveDraft(self: *Outbox, allocator: std.mem.Allocator, owner: *const Owner, text: []const u8) !void {
        for (self.drafts.items, 0..) |*kept, index| {
            if (!kept.owner.eql(owner)) continue;
            if (std.mem.eql(u8, kept.text, text)) return;
            if (text.len == 0) {
                allocator.free(kept.text);
                _ = self.drafts.swapRemove(index);
                return;
            }
            const copy = try allocator.dupe(u8, text);
            allocator.free(kept.text);
            kept.text = copy;
            return;
        }
        if (text.len == 0) return;
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        try self.drafts.append(allocator, .{ .owner = owner.*, .text = copy });
    }

    /// Forgets machines that are no longer paired. A lost or revoked
    /// connection keeps its text.
    pub fn keepMachines(self: *Outbox, allocator: std.mem.Allocator, context: anytype, comptime known: fn (@TypeOf(context), []const u8) bool) void {
        var i: usize = 0;
        while (i < self.drafts.items.len) {
            if (known(context, self.drafts.items[i].owner.machine.slice())) {
                i += 1;
                continue;
            }
            allocator.free(self.drafts.items[i].text);
            _ = self.drafts.swapRemove(i);
        }
        i = 0;
        while (i < self.messages.items.len) {
            if (known(context, self.messages.items[i].owner.machine.slice())) i += 1 else self.drop(allocator, i);
        }
    }

    // ---- messages ----------------------------------------------------------

    fn indexOf(self: *const Outbox, owner: *const Owner) ?usize {
        for (self.messages.items, 0..) |*message, index| if (message.owner.eql(owner)) return index;
        return null;
    }

    fn drop(self: *Outbox, allocator: std.mem.Allocator, index: usize) void {
        self.messages.items[index].deinit(allocator);
        _ = self.messages.swapRemove(index);
    }

    pub fn isSending(self: *const Outbox, entry: *const Companion) bool {
        const owner: Owner = .of(entry);
        const index = self.indexOf(&owner) orelse return false;
        return self.messages.items[index].sending();
    }

    /// True while a message needs this connection's one request slot.
    pub fn needsProfile(self: *const Outbox, profile_id: []const u8) bool {
        for (self.messages.items) |*message| if (message.sending() and message.profile_id.eql(profile_id)) return true;
        return false;
    }

    /// Why this companion's last message is still in the box.
    pub fn failure(self: *const Outbox, entry: *const Companion) ?[]const u8 {
        const owner: Owner = .of(entry);
        const index = self.indexOf(&owner) orelse return null;
        const message = &self.messages.items[index];
        return if (message.sending()) null else message.failure.slice();
    }

    /// True once for each companion whose box a delivered message emptied.
    pub fn takeEmptied(self: *Outbox, entry: *const Companion) bool {
        const owner = self.emptied orelse return false;
        if (!owner.eql(&.of(entry))) return false;
        self.emptied = null;
        return true;
    }

    /// The last failure, once, unless its companion is the one on screen.
    pub fn takeUnseenFailure(self: *Outbox, on_screen: ?*const Companion, buf: []u8) ?[]const u8 {
        const owner = self.unseen_failure orelse return null;
        self.unseen_failure = null;
        if (on_screen) |entry| if (owner.eql(&.of(entry))) return null;
        const index = self.indexOf(&owner) orelse return null;
        const message = &self.messages.items[index];
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ message.name.slice(), message.failure.slice() }) catch null;
    }

    /// Takes a message for a companion on a paired machine; `step` delivers
    /// it. False when it cannot go out, or while her last one is still going.
    pub fn send(self: *Outbox, allocator: std.mem.Allocator, entry: *const Companion, prompt: []const u8, box: []const u8, now_ms: i64) !bool {
        if (!entry.is_remote or prompt.len == 0 or entry.profile_id.isEmpty()) return false;
        const owner: Owner = .of(entry);
        const index = blk: {
            if (self.indexOf(&owner)) |index| {
                const last = &self.messages.items[index];
                if (last.sending()) return false;
                if (std.mem.eql(u8, last.prompt, prompt) and std.mem.eql(u8, last.draft, box)) break :blk index;
            }
            var message: Message = .{ .owner = owner, .prompt = try allocator.dupe(u8, prompt), .draft = &.{} };
            errdefer message.deinit(allocator);
            message.draft = try allocator.dupe(u8, box);
            var random: [16]u8 = undefined;
            std.Io.Threaded.global_single_threaded.io().random(&random);
            message.turn_id.set(&("gui:companion:".* ++ std.fmt.bytesToHex(random, .lower)));
            try self.messages.ensureUnusedCapacity(allocator, 1);
            if (self.indexOf(&owner)) |old| self.drop(allocator, old);
            self.messages.appendAssumeCapacity(message);
            break :blk self.messages.items.len - 1;
        };
        const message = &self.messages.items[index];
        message.route(entry);
        message.next_try_ms = 0;
        message.give_up_ms = now_ms + GIVE_UP_MS;
        message.step = .read_settings;
        if (!entry.host_online) return self.stop(allocator, message, "{s} is offline.", .{message.host_label.slice()});
        if (message.thread_id.isEmpty()) return self.stop(allocator, message, "{s} has no conversation on {s} yet.", .{ message.name.slice(), message.host_label.slice() });
        return true;
    }

    /// Moves every message on by at most one request. True when what the
    /// person sees changed. `service` is duck-typed for tests.
    pub fn step(self: *Outbox, allocator: std.mem.Allocator, service: anytype, now_ms: i64) bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.messages.items.len) {
            const message = &self.messages.items[i];
            const outcome = if (message.sending()) self.stepOne(allocator, service, message, now_ms) else .waiting;
            switch (outcome) {
                .waiting => i += 1,
                .stopped => {
                    changed = true;
                    i += 1;
                },
                .delivered => {
                    self.delivered(allocator, i);
                    changed = true;
                },
            }
        }
        return changed;
    }

    /// Her transcript shows a message whose answer was lost.
    pub fn noteTranscriptMessage(self: *Outbox, allocator: std.mem.Allocator, message_id: []const u8) bool {
        for (self.messages.items, 0..) |*message, index| {
            var buf: [80]u8 = undefined;
            if (message.sending() or !std.mem.eql(u8, message.messageId(&buf), message_id)) continue;
            self.delivered(allocator, index);
            return true;
        }
        return false;
    }

    const Outcome = enum { waiting, stopped, delivered };

    fn stepOne(self: *Outbox, allocator: std.mem.Allocator, service: anytype, message: *Message, now_ms: i64) Outcome {
        if (message.ticket) |ticket| {
            var result: RpcCallResult = (service.takeRpcResult(ticket) catch .canceled) orelse return .waiting;
            defer result.deinit();
            message.ticket = null;
            return self.takeAnswer(allocator, message, &result, now_ms);
        }
        if (now_ms < message.next_try_ms) return .waiting;
        if (now_ms >= message.give_up_ms) {
            _ = self.stop(allocator, message, "{s} didn't answer.", .{message.host_label.slice()});
            return .stopped;
        }
        message.ticket = self.request(allocator, service, message) catch |err| {
            switch (@as(anyerror, err)) {
                // The connection's one request slot is shared with every reader.
                error.RuntimeRpcBusy, error.RuntimeRpcResultPending => {},
                error.RuntimeRpcRequestTooLarge => {
                    _ = self.stop(allocator, message, "the message is too long for {s}.", .{message.host_label.slice()});
                    return .stopped;
                },
                else => {
                    log.debug("message to {s} waits: {s}", .{ message.profile_id.slice(), @errorName(err) });
                    message.next_try_ms = now_ms + RETRY_MS;
                },
            }
            return .waiting;
        };
        return .waiting;
    }

    fn request(_: *Outbox, allocator: std.mem.Allocator, service: anytype, message: *Message) !RpcTicket {
        const profile_id = message.profile_id.slice();
        const settings = switch (message.step) {
            .stopped => unreachable,
            // Her settings only: a long chat doesn't fit in one answer.
            .read_settings => return service.beginRpc(profile_id, "chat.thread.get", .{
                .workspace_id = message.workspace_id.slice(),
                .local_thread_id = message.thread_id.slice(),
                .message_limit = @as(u32, 0),
            }),
            .start_turn => &message.settings.?,
        };
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        return service.beginRpc(profile_id, "chat.turn.start", try startParams(arena_state.allocator(), message, threadOf(settings.value).?));
    }

    fn takeAnswer(self: *Outbox, allocator: std.mem.Allocator, message: *Message, result: *RpcCallResult, now_ms: i64) Outcome {
        const starting = message.step == .start_turn;
        const host = message.host_label.slice();
        const json = switch (result.*) {
            .response => |response| response.json,
            .failed, .canceled => {
                // Told no before it reached her daemon; asking again changes nothing.
                if (result.* == .failed and result.failed == .permission_denied) return self.notAllowed(allocator, message);
                if (starting) message.may_have_arrived = true;
                message.next_try_ms = now_ms + RETRY_MS;
                return .waiting;
            },
        };
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{ .allocate = .alloc_always }) catch {
            if (starting) message.may_have_arrived = true;
            message.next_try_ms = now_ms + RETRY_MS;
            return .waiting;
        };
        var keep = false;
        defer if (!keep) parsed.deinit();
        const root = parsed.value;
        const refusal = fieldOf(root, "error");
        if (refusal != .null) {
            const code = stringOf(refusal, "code");
            const reason = stringOf(refusal, "message");
            log.info("message to {s} refused: {s}: {s}", .{ message.profile_id.slice(), code, reason });
            // An earlier try arrived after all.
            if (starting and std.mem.eql(u8, code, "invalid_state") and std.mem.indexOf(u8, reason, "already consumed") != null) return .delivered;
            if (std.mem.eql(u8, code, "insufficient_scope") or std.mem.eql(u8, code, "forbidden")) return self.notAllowed(allocator, message);
            if (starting and std.mem.eql(u8, code, "provider_unavailable")) {
                _ = self.stop(allocator, message, "{s} can't find {s}, which {s} runs on.", .{ host, textOf(threadOf(message.settings.?.value).?, "provider"), message.name.slice() });
            } else if (!starting and std.mem.eql(u8, code, "resource_not_found")) {
                _ = self.stop(allocator, message, "{s}'s conversation is no longer on {s}.", .{ message.name.slice(), host });
            } else if (std.mem.eql(u8, code, "invalid_params") or std.mem.eql(u8, code, "method_not_found")) {
                _ = self.stop(allocator, message, "{s} needs a newer Verde for this.", .{host});
            } else {
                _ = self.stop(allocator, message, "{s} refused it: {s}", .{ host, if (reason.len > 0) reason else code });
            }
            return .stopped;
        }
        if (starting) {
            if (fieldOf(root, "result") == .object) return .delivered;
            message.may_have_arrived = true;
            message.next_try_ms = now_ms + RETRY_MS;
            return .waiting;
        }
        const thread = threadOf(root) orelse std.json.ObjectMap.empty;
        if (textOf(thread, "provider").len == 0 or textOf(thread, "access_mode").len == 0) {
            _ = self.stop(allocator, message, "{s} didn't say which access {s} has.", .{ host, message.name.slice() });
            return .stopped;
        }
        if (thread.get("archived")) |archived| if (archived == .bool and archived.bool) {
            _ = self.stop(allocator, message, "{s} has a new conversation on {s}. Try again in a moment.", .{ message.name.slice(), host });
            return .stopped;
        };
        if (message.settings) |*old| old.deinit();
        message.settings = parsed;
        keep = true;
        message.step = .start_turn;
        return .waiting;
    }

    fn notAllowed(self: *Outbox, allocator: std.mem.Allocator, message: *Message) Outcome {
        _ = self.stop(allocator, message, "{s} doesn't let this device send messages.", .{message.host_label.slice()});
        return .stopped;
    }

    /// Always false, so `send` can return it.
    fn stop(self: *Outbox, allocator: std.mem.Allocator, message: *Message, comptime reason: []const u8, args: anytype) bool {
        var buf: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        // The reason may not fit; its beginning still tells why.
        writer.writeAll(if (message.may_have_arrived) "Maybe not sent: " else "Not sent: ") catch {};
        writer.print(reason, args) catch {};
        if (message.may_have_arrived) writer.writeAll(" Resending is safe.") catch {};
        message.failure.set(writer.buffered());
        message.step = .stopped;
        self.unseen_failure = message.owner;
        self.restoreDraft(allocator, message) catch |err| log.warn("unsent text not restored: {s}", .{@errorName(err)});
        return false;
    }

    /// The box still holds the text unless the person changed it meanwhile;
    /// then what they wrote stays, below the message that did not go out.
    fn restoreDraft(self: *Outbox, allocator: std.mem.Allocator, message: *const Message) !void {
        const now = self.draftOf(&message.owner);
        if (std.mem.startsWith(u8, now, message.draft)) return;
        if (now.len == 0) return self.saveDraft(allocator, &message.owner, message.draft);
        const both = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ message.draft, now });
        defer allocator.free(both);
        try self.saveDraft(allocator, &message.owner, both);
    }

    /// Takes the sent text out of the box and leaves what was typed since.
    fn delivered(self: *Outbox, allocator: std.mem.Allocator, index: usize) void {
        const message = &self.messages.items[index];
        const now = self.draftOf(&message.owner);
        if (message.draft.len > 0 and std.mem.startsWith(u8, now, message.draft)) {
            const rest = std.mem.trimStart(u8, now[message.draft.len..], &std.ascii.whitespace);
            if (rest.len == 0) self.emptied = message.owner;
            self.saveDraft(allocator, &message.owner, rest) catch |err| log.warn("sent text left in the box: {s}", .{@errorName(err)});
        }
        self.drop(allocator, index);
    }
};

/// The turn with her own saved settings: her machine takes what a turn says,
/// or leaves out, as her settings from then on.
fn startParams(arena: std.mem.Allocator, message: *const Message, thread: std.json.ObjectMap) !std.json.Value {
    var params: std.json.ObjectMap = .empty;
    const title = textOf(thread, "title");
    const harness = textOf(thread, "harness");
    var id_buf: [80]u8 = undefined;
    const fields = [_]struct { []const u8, []const u8 }{
        .{ "turn_id", message.turn_id.slice() },
        .{ "message_id", try arena.dupe(u8, message.messageId(&id_buf)) },
        .{ "workspace_id", message.workspace_id.slice() },
        .{ "local_thread_id", message.thread_id.slice() },
        .{ "prompt", message.prompt },
        .{ "thread_title", if (title.len > 0) title else message.name.slice() },
        .{ "provider", textOf(thread, "provider") },
        .{ "harness", if (harness.len > 0) harness else "local_cli" },
        .{ "access_mode", textOf(thread, "access_mode") },
    };
    for (fields) |entry| try params.put(arena, entry[0], .{ .string = entry[1] });
    for ([_][2][]const u8{
        .{ "provider_thread_id", "provider_thread_id" },
        .{ "model_ref", "model_ref" },
        .{ "reasoning_effort", "reasoning_effort" },
        .{ "reasoning_variant", "opencode_reasoning_variant" },
    }) |names| {
        const value = textOf(thread, names[0]);
        if (value.len > 0) try params.put(arena, names[1], .{ .string = value });
    }
    try params.put(arena, "fast_mode", .{ .bool = std.mem.eql(u8, textOf(thread, "fast_mode"), "on") });
    try params.put(arena, "require_provider_ready", .{ .bool = true });
    const repository = textOf(thread, "repository_id");
    if (repository.len > 0) {
        try params.put(arena, "repository_id", .{ .string = repository });
        const cwd = textOf(thread, "repository_cwd");
        if (cwd.len > 0) try params.put(arena, "relative_cwd", .{ .string = cwd });
    } else {
        // Empty means her conversation's own folder, which only she knows.
        try params.put(arena, "project_path", .{ .string = "" });
    }
    return .{ .object = params };
}

fn threadOf(root: std.json.Value) ?std.json.ObjectMap {
    const thread = fieldOf(fieldOf(root, "result"), "thread");
    return if (thread == .object) thread.object else null;
}

fn fieldOf(value: std.json.Value, name: []const u8) std.json.Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn stringOf(value: std.json.Value, name: []const u8) []const u8 {
    const found = fieldOf(value, name);
    return if (found == .string) found.string else "";
}

fn textOf(object: std.json.ObjectMap, name: []const u8) []const u8 {
    return stringOf(.{ .object = object }, name);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// Stands in for the paired machine: records each request and answers in turn.
const FakeHost = struct {
    const Answer = union(enum) { json: []const u8, lost, forbidden, busy };

    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    answers: []const Answer,
    next: usize = 0,
    methods: std.ArrayListUnmanaged([]const u8) = .empty,
    turns: std.ArrayListUnmanaged(std.json.ObjectMap) = .empty,

    fn deinit(self: *FakeHost) void {
        self.arena.deinit();
    }

    pub fn beginRpc(self: *FakeHost, _: []const u8, method: []const u8, params: anytype) !RpcTicket {
        const a = self.arena.allocator();
        if (self.answers[self.next] == .busy) {
            self.next += 1;
            return error.RuntimeRpcBusy;
        }
        try self.methods.append(a, method);
        if (std.mem.eql(u8, method, "chat.turn.start")) {
            const json = try std.json.Stringify.valueAlloc(a, params, .{});
            try self.turns.append(a, (try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{})).object);
        }
        return .{ .id = self.next + 1 };
    }

    pub fn takeRpcResult(self: *FakeHost, ticket: RpcTicket) !?RpcCallResult {
        try testing.expectEqual(self.next + 1, ticket.id);
        defer self.next += 1;
        return switch (self.answers[self.next]) {
            .json => |json| .{ .response = .{ .allocator = testing.allocator, .json = try testing.allocator.dupe(u8, json) } },
            .lost => .{ .failed = .network },
            .forbidden => .{ .failed = .permission_denied },
            .busy => unreachable,
        };
    }

    fn turn(self: *FakeHost, index: usize, name: []const u8) []const u8 {
        return textOf(self.turns.items[index], name);
    }
};

const SUPERVISED: FakeHost.Answer = .{ .json =
    \\{"result":{"thread":{"local_thread_id":"t","title":"Fern","provider":"claude","harness":"local_cli","model_ref":"opus","reasoning_effort":"high","reasoning_variant":null,"fast_mode":"on","access_mode":"supervised","provider_thread_id":"sess-1","archived":false,"messages":[]}}}
};
const TAKEN: FakeHost.Answer = .{ .json = "{\"result\":{\"turn_id\":\"x\",\"created\":true}}" };

fn testCompanion(id: []const u8) Companion {
    var entry: Companion = .{ .is_remote = true, .host_online = true };
    entry.id.set(id);
    entry.name.set("Fern");
    entry.host_id.set("prof");
    entry.profile_id.set("prof");
    entry.canonical_host_id.set("rt-lightning");
    entry.host_label.set("Lightning");
    entry.thread_id.set("t");
    entry.home_workspace_id.set("verde-companions");
    return entry;
}

/// Runs the outbox on a clock that jumps a retry each round.
fn settle(outbox: *Outbox, host: *FakeHost, start_ms: i64) !void {
    var now = start_ms;
    for (0..40) |_| {
        _ = outbox.step(testing.allocator, host, now);
        now += RETRY_MS;
        for (outbox.messages.items) |*message| {
            if (message.sending()) break;
        } else return;
    }
    return error.TestStillSending;
}

test "a message to a paired machine's companion carries her own settings and leaves the box once taken" {
    const a = testing.allocator;
    var outbox: Outbox = .{};
    defer outbox.deinit(a);
    var host: FakeHost = .{ .answers = &.{ .busy, SUPERVISED, .busy, TAKEN } };
    defer host.deinit();
    const fern = testCompanion("cmp_fern");
    try outbox.setDraft(a, &fern, "hello");
    try testing.expect(try outbox.send(a, &fern, "hello", "hello", 0));
    // Not taken yet: the text is still there, and Enter doesn't send it twice.
    try testing.expectEqualStrings("hello", outbox.draft(&fern));
    try testing.expect(!try outbox.send(a, &fern, "hello", "hello", 0));
    try outbox.setDraft(a, &fern, "hello and more");
    try settle(&outbox, &host, 0);
    try testing.expectEqualStrings("and more", outbox.draft(&fern));
    try testing.expect(outbox.failure(&fern) == null);

    try testing.expectEqual(@as(usize, 1), host.turns.items.len);
    try testing.expectEqualStrings("supervised", host.turn(0, "access_mode"));
    try testing.expectEqualStrings("claude", host.turn(0, "provider"));
    try testing.expectEqualStrings("opus", host.turn(0, "model_ref"));
    try testing.expectEqualStrings("high", host.turn(0, "reasoning_effort"));
    try testing.expectEqualStrings("sess-1", host.turn(0, "provider_thread_id"));
    try testing.expectEqualStrings("hello", host.turn(0, "prompt"));
    try testing.expect(host.turns.items[0].get("fast_mode").?.bool);
    // The machine resolves her folder; a phone or web prefix would make her
    // model the default for new chats.
    try testing.expectEqualStrings("", host.turns.items[0].get("project_path").?.string);
    try testing.expect(std.mem.startsWith(u8, host.turn(0, "turn_id"), "gui:"));
}

test "without her access level nothing is sent and the text stays" {
    const a = testing.allocator;
    for ([_]FakeHost.Answer{
        .{ .json = "{\"result\":{\"thread\":{\"provider\":\"claude\",\"access_mode\":null}}}" },
        .{ .json = "{\"error\":{\"code\":\"resource_not_found\",\"message\":\"no thread\"}}" },
        .{ .json = "{\"error\":{\"code\":\"insufficient_scope\",\"message\":\"paired device lacks required scope\"}}" },
        .forbidden,
    }, [_][]const u8{
        "Not sent: Lightning didn't say which access Fern has.",
        "Not sent: Fern's conversation is no longer on Lightning.",
        "Not sent: Lightning doesn't let this device send messages.",
        "Not sent: Lightning doesn't let this device send messages.",
    }) |answer, reason| {
        var outbox: Outbox = .{};
        defer outbox.deinit(a);
        var host: FakeHost = .{ .answers = &.{answer} };
        defer host.deinit();
        const fern = testCompanion("cmp_fern");
        try outbox.setDraft(a, &fern, "hello");
        try testing.expect(try outbox.send(a, &fern, "hello", "hello", 0));
        try settle(&outbox, &host, 0);
        try testing.expectEqual(@as(usize, 0), host.turns.items.len);
        try testing.expectEqualStrings("hello", outbox.draft(&fern));
        try testing.expectEqualStrings(reason, outbox.failure(&fern).?);
    }
    // Offline is known at once.
    var outbox: Outbox = .{};
    defer outbox.deinit(a);
    var fern = testCompanion("cmp_fern");
    fern.host_online = false;
    try outbox.setDraft(a, &fern, "hello");
    try testing.expect(!try outbox.send(a, &fern, "hello", "hello", 0));
    try testing.expectEqualStrings("Not sent: Lightning is offline.", outbox.failure(&fern).?);
    try testing.expectEqualStrings("hello", outbox.draft(&fern));
}

test "a refused message comes back without losing what was typed since, in its own companion's box" {
    const a = testing.allocator;
    var outbox: Outbox = .{};
    defer outbox.deinit(a);
    const refused: FakeHost.Answer = .{ .json = "{\"error\":{\"code\":\"conflict\",\"message\":\"a rewind of this chat is in progress\"}}" };
    var host: FakeHost = .{ .answers = &.{ SUPERVISED, refused } };
    defer host.deinit();
    const fern = testCompanion("cmp_fern");
    const moss = testCompanion("cmp_moss");
    const long: [20_000]u8 = @splat('x');
    try outbox.setDraft(a, &fern, &long);
    try testing.expect(try outbox.send(a, &fern, &long, &long, 0));
    // She switches to another companion, and meanwhile cleared the first box.
    try outbox.setDraft(a, &fern, "");
    try outbox.setDraft(a, &fern, "next");
    try outbox.setDraft(a, &moss, "for Moss");
    try settle(&outbox, &host, 0);
    try testing.expectEqualStrings(&long ++ "\nnext", outbox.draft(&fern));
    try testing.expectEqualStrings("for Moss", outbox.draft(&moss));
    try testing.expectEqualStrings("Not sent: Lightning refused it: a rewind of this chat is in progress", outbox.failure(&fern).?);
    try testing.expect(outbox.failure(&moss) == null);
    // Told once, outside her panel only.
    var buf: [320]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, outbox.takeUnseenFailure(&moss, &buf).?, "Fern: Not sent"));
    try testing.expect(outbox.takeUnseenFailure(&moss, &buf) == null);
}

test "a lost answer is retried with the same turn id, so the message never runs twice" {
    const a = testing.allocator;
    var outbox: Outbox = .{};
    defer outbox.deinit(a);
    const lost: [40]FakeHost.Answer = @splat(.lost);
    var gone: FakeHost = .{ .answers = &([_]FakeHost.Answer{SUPERVISED} ++ lost) };
    defer gone.deinit();
    const fern = testCompanion("cmp_fern");
    try outbox.setDraft(a, &fern, "hello");
    try testing.expect(try outbox.send(a, &fern, "hello", "hello", 0));
    try settle(&outbox, &gone, 0);
    try testing.expectEqualStrings("hello", outbox.draft(&fern));
    try testing.expectEqualStrings("Maybe not sent: Lightning didn't answer. Resending is safe.", outbox.failure(&fern).?);

    // Sent again later: it had arrived, and her machine knows the id.
    var back: FakeHost = .{ .answers = &.{ SUPERVISED, .{ .json = "{\"error\":{\"code\":\"invalid_state\",\"message\":\"turn id is already consumed; retry with a new turn id\"}}" } } };
    defer back.deinit();
    try testing.expect(try outbox.send(a, &fern, "hello", "hello", 60_000));
    try settle(&outbox, &back, 60_000);
    try testing.expectEqualStrings("", outbox.draft(&fern));
    try testing.expect(outbox.takeEmptied(&fern));
    try testing.expect(outbox.failure(&fern) == null);
    try testing.expect(gone.turns.items.len > 1);
    for (gone.turns.items) |*turn| try testing.expectEqualStrings(back.turn(0, "turn_id"), textOf(turn.*, "turn_id"));

    // Her transcript can settle it too. The same words after an empty box are
    // a new message with a new id.
    var again: FakeHost = .{ .answers = &([_]FakeHost.Answer{SUPERVISED} ++ lost) };
    defer again.deinit();
    try outbox.setDraft(a, &fern, "hello");
    try testing.expect(try outbox.send(a, &fern, "hello", "hello", 0));
    try settle(&outbox, &again, 0);
    try testing.expect(!std.mem.eql(u8, again.turn(0, "turn_id"), back.turn(0, "turn_id")));
    try testing.expect(outbox.noteTranscriptMessage(a, again.turn(0, "message_id")));
    try testing.expectEqualStrings("", outbox.draft(&fern));
    try outbox.setDraft(a, &fern, "hello");
    try testing.expect(outbox.failure(&fern) == null);
}

test "unsent text is kept per companion through a lost connection and forgotten with the machine" {
    const a = testing.allocator;
    var outbox: Outbox = .{};
    defer outbox.deinit(a);
    const fern = testCompanion("cmp_fern");
    var other_route = fern;
    other_route.host_id.set("prof-lan");
    other_route.profile_id.set("prof-lan");
    var twin = fern;
    twin.canonical_host_id.set("rt-sls");
    try outbox.setDraft(a, &fern, "for Lightning");
    try outbox.setDraft(a, &twin, "for SLS");
    try testing.expectEqualStrings("for Lightning", outbox.draft(&other_route));
    const Known = struct {
        fn only(name: []const u8, machine: []const u8) bool {
            return std.mem.eql(u8, name, machine);
        }
    };
    outbox.keepMachines(a, @as([]const u8, "rt-lightning"), Known.only);
    try testing.expectEqualStrings("for Lightning", outbox.draft(&fern));
    try testing.expectEqualStrings("", outbox.draft(&twin));
}
