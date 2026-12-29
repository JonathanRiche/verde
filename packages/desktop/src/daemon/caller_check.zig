//! Who sent the request this thread is answering, found out by the daemon
//! itself and not taken from what the request says.
//!
//! The system says which process opened the connection. From there the way goes
//! up through its parents until it is clear whose it is, at most to the daemon:
//! the desktop app often starts the daemon, so what is above it says nothing
//! about an agent below. Only processes known by their number and start time
//! settle anything (platform/agent_runs.zig keeps those that the daemon has
//! started). A name never does, since any program can have it. An agent has a
//! systemd scope of its own where there is one, and what it leaves behind stays
//! in that.
//!
//! What the request says of itself comes after that (`settle`). A key proves a
//! chat, and a conversation names one where a process serves several; whatever
//! else is said can only lower the level. None of it moves a process to another
//! chat than the one that started it, and only the desktop app's own key makes a
//! person of it.
//!
//! The desktop app says hello when it starts and to each new daemon (`hello`).
//! It is known by its program file and by holding the address for live control,
//! and gets a key if no agent started it. A request with that key, from that
//! process, for the person's own click is the person's (`hearApp`). One that is
//! shown to be the work of a supervised chat's agent counts as that agent for as
//! long as it runs: by a run known here, or by the mark of a supervised one. So
//! does the gateway.
//!
//! A tool call comes over the network address, and the daemon then asks itself.
//! `Ticket` carries what was found about the program over to that request.
//!
//! There is no error and no optional here, so nothing can be caught or unwrapped
//! into "the person": whatever goes wrong ends in `unclear`. Ask one of the five
//! functions of `Caller`. Whoever has to switch lists every case.
//!
//! Linux only so far; elsewhere every caller is `unclear`. The gateway doesn't
//! identify itself yet, so `device` never comes out.

const std = @import("std");
const builtin = @import("builtin");
const access_level = @import("access_level.zig");
const chat_keys = @import("chat_keys.zig");
const agent_origin = @import("../platform/agent_origin.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const own_scope = @import("../platform/own_scope.zig");
const peer_process = @import("../platform/peer_process.zig");
const codex_commands = @import("../providers/codex_commands.zig");
const codex_peer = @import("../providers/codex_peer.zig");
const opencode = @import("../providers/opencode.zig");
const desktop_app = @import("desktop_app.zig");
const request_caller = @import("request_caller.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const Process = peer_process.Process;

/// Who sent the request this thread answers. Found once, when it came in.
/// Strings live as long as the request.
pub fn current() Caller {
    return if (answering) |request| request.found.caller else .{ .unclear = .no_request };
}

/// The run of the agent that sent it (platform/agent_runs.zig), if it has one.
pub fn currentRun() ?agent_runs.Id {
    return if (answering) |request| request.found.run else null;
}

/// Whether the process shows more than the words of the request do. Without it
/// `current` is only as good as what the caller says of itself.
pub fn shownByProcess() bool {
    return if (answering) |request| request.found.by == .process and request.found.caller != .unclear else false;
}

/// Whether `current` is the agent of a chat's turn that still runs, by its
/// process: as good as that chat's key.
pub fn provesChat() bool {
    return if (answering) |request| request.found.proves and request.found.by == .process else false;
}

/// Whether there is a caller that can't be looked at. That counts as an agent
/// nobody knows.
pub fn isOutOfSight() bool {
    return outOfSight(current());
}

fn outOfSight(caller: Caller) bool {
    return switch (caller) {
        .unclear => |why| switch (why) {
            // Whoever waits for the answer hasn't ended.
            .gone, .too_deep, .hidden, .unreadable => true,
            .no_answer, .unconfirmed, .detached, .other_system, .own_daemon, .network, .not_registered, .passed_on, .no_request => false,
        },
        .agent, .own_agent, .program, .device, .app, .person => false,
    };
}

/// Whether nothing is known of the caller because it had ended already.
pub fn hasEnded() bool {
    return std.meta.eql(current(), .{ .unclear = .gone });
}

/// What was found out, before `settle`: null when this thread answers no request.
pub fn unsettled() ?Found {
    return if (answering) |request| request.found else null;
}

pub const Found = struct {
    caller: Caller,
    run: ?agent_runs.Id = null,
    /// The run hasn't ended, and its process is the one that Verde started for it.
    proves: bool = false,
    by: enum { process, words } = .process,
    /// It came to the network address.
    over_network: bool = false,
    /// Nobody was found, and an agent's program doesn't let itself be looked at.
    agent_hides: bool = false,
    /// The process itself, when its program is Verde's app or gateway.
    of_verde: ?Process = null,
    /// It is the app, and `caller` the supervised chat's agent that started it.
    agents_app: bool = false,
    /// A supervised chat's agent has started it: a run that this daemon knows as
    /// one, or the mark that such an agent's programs carry, also one of an
    /// earlier daemon's.
    by_supervised: bool = false,
    /// An agent of an earlier daemon of this Verde has started it. Then no
    /// conversation that it names says whose it is.
    earlier: bool = false,
    /// The conversations that the shells on the way to it belong to.
    conversations: []const []const u8 = &.{},
    /// OpenCode's service, when it is on the way.
    service: ?u32 = null,
    /// The process and those above it, up to the helper that opens the shells of
    /// OpenCode's service. One of them is the shell, and only the service knows
    /// whose. Empty when it comes from no such shell.
    shells: []const u32 = &.{},
    /// A shell of Verde's OpenCode service has left it running: it is in the
    /// scope of the service, and no longer below it.
    left_by_shell: bool = false,
    /// A program that Verde's Codex app-server runs for one of its conversations.
    codex: union(enum) {
        no,
        /// The child of the app-server that it comes from, or is.
        command: Process,
        /// It is no longer below the app-server.
        left_behind: Process,
    } = .no,
    /// The conversations that the service itself was started from.
    started_from: []const []const u8 = &.{},
    /// Who it is if the conversation turns out to be none of Verde's. Null: it
    /// stays an agent nobody knows. An agent when it has started the service:
    /// then no conversation there gets more than that agent has.
    if_own: ?Caller = null,

    fn unclear(why: Why) Found {
        return .{ .caller = .{ .unclear = why } };
    }

    /// Whether it can't be looked at, by its own doing or an agent's.
    pub fn isOutOfSight(self: Found) bool {
        return self.agent_hides or outOfSight(self.caller);
    }

    /// Whether an agent may have started the service, and only `started_from`
    /// can say which.
    pub fn asksForStarter(self: Found) bool {
        if (self.service == null or self.started_from.len == 0) return false;
        return switch (self.if_own orelse return false) {
            .agent => |agent| agent.chat == null,
            .unclear => true,
            .own_agent, .program, .device, .app, .person => false,
        };
    }

    fn copy(self: Found, arena: std.mem.Allocator) error{OutOfMemory}!Found {
        var own = self;
        own.conversations = try copyList(arena, self.conversations);
        own.started_from = try copyList(arena, self.started_from);
        own.shells = try arena.dupe(u32, self.shells);
        own.caller = try copyCaller(arena, self.caller);
        if (self.if_own) |caller| own.if_own = try copyCaller(arena, caller);
        return own;
    }
};

fn copyList(arena: std.mem.Allocator, list: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const own = try arena.alloc([]const u8, list.len);
    for (own, list) |*to, from| to.* = try arena.dupe(u8, from);
    return own;
}

fn copyCaller(arena: std.mem.Allocator, caller: Caller) error{OutOfMemory}!Caller {
    if (caller != .agent) return caller;
    const chat = caller.agent.chat orelse return caller;
    return .{ .agent = .{
        .chat = .{ .workspace_id = try arena.dupe(u8, chat.workspace_id), .thread_id = try arena.dupe(u8, chat.thread_id) },
        .level = caller.agent.level,
    } };
}

/// What a request says of its caller, looked up by the daemon.
pub const Said = struct {
    /// It carries an agent's mark.
    marked: bool = false,
    /// The chat that its key or token proves, with the level that has now.
    proven: ?Agent = null,
    /// It shows a key that proves nothing (any more).
    bad_key: bool = false,
    /// Something of it belongs to a supervised turn.
    lowers: bool = false,
    /// What the conversations say that it or its shells name.
    conversation: Conversation = .none,
    /// What those say that OpenCode's service was started from.
    starter: Conversation = .none,

    pub const Conversation = union(enum) {
        none,
        /// One of a chat's, or of a sub-agent there.
        chat: Agent,
        /// One that a person has outside Verde's chats.
        own,
        /// Whoever could know didn't say.
        no_answer,
    };
};

/// Call it once per request, before anything asks who called.
pub fn settle(said: Said) void {
    defer settleAgentsApp();
    const request = if (answering) |*request| request else return;
    if (request.before == null) request.before = request.found;
    // What was said lives only as long as the request does.
    request.found = join(request.found, said).copy(request.memory.allocator()) catch .unclear(.unreadable);
}

/// What the process behind the request shows, whatever the request says of
/// itself. For a tool call with a key it is only looked for now, so ask while the
/// caller waits.
pub fn shownAlone() Found {
    const request = if (answering) |*request| request else return .unclear(.no_request);
    if (request.connection) |connection| {
        request.connection = null;
        request.before = connection.look(request.memory.allocator());
    }
    return request.before orelse request.found;
}

fn join(before: Found, said: Said) Found {
    var found = before;
    if (found.asksForStarter()) switch (said.starter) {
        .chat => |agent| found.if_own = .{ .agent = .{ .chat = agent.chat, .level = if (agent.chat == null) .supervised else agent.level } },
        .own => found.if_own = .own_agent,
        .none, .no_answer => {},
    };
    var joined = found;
    const lowers = said.proven == null and (said.lowers or said.bad_key);
    switch (found.caller) {
        .agent => |agent| {
            var whose = agent;
            if (agent.chat) |chat| {
                if (said.proven) |proven| if (!chat.eql(proven.chat.?)) {
                    whose.level = access_level.lower(whose.level, proven.level);
                };
            } else if (said.proven) |proven| {
                whose = proven;
                joined.by = .words;
            } else switch (said.conversation) {
                .none => {},
                .chat => |named| whose = named,
                .own => if (!lowers) if (found.if_own) |own| {
                    joined.caller = own;
                    return joined;
                },
                .no_answer => {
                    joined.caller = .{ .unclear = .unconfirmed };
                    return joined;
                },
            }
            if (lowers or whose.chat == null) whose.level = .supervised;
            if (found.service != null) if (found.if_own) |starter| if (starter == .agent and starter.agent.level == .supervised) {
                whose.level = .supervised;
                joined.by = .process;
            };
            joined.caller = .{ .agent = whose };
        },
        .own_agent, .program, .unclear => {
            if (said.proven) |proven| {
                joined.caller = .{ .agent = proven };
                joined.by = .words;
                return joined;
            }
            switch (said.conversation) {
                .chat => |named| {
                    joined.caller = .{ .agent = .{ .chat = named.chat, .level = if (lowers or named.chat == null) .supervised else named.level } };
                    return joined;
                },
                .no_answer => {
                    joined.caller = .{ .unclear = .unconfirmed };
                    return joined;
                },
                .none, .own => {},
            }
            // Nobody else's marks go over the network address.
            const passes_on = found.caller == .program and said.marked and !found.over_network;
            if (found.caller != .unclear and (lowers or passes_on)) joined.caller = .{ .unclear = .passed_on };
        },
        .device, .app, .person => {},
    }
    return joined;
}

/// An app or gateway that a supervised agent started stays its work, whatever a
/// conversation says.
fn settleAgentsApp() void {
    const request = if (answering) |*request| request else return;
    if (!request.found.agents_app and (request.found.of_verde == null or !request.found.by_supervised)) return;
    if (request.found.caller != .agent or request.found.caller.agent.level != .supervised) request.found.caller = SUPERVISED;
}

/// Whether the caller is the desktop app, started by a supervised chat's agent.
/// `current` is that agent then.
pub fn isAgentsApp() bool {
    return if (answering) |request| request.found.agents_app else false;
}

/// Whether the caller is the process that listens at `address`, the one for live
/// control, whatever its program is.
pub fn listensForCommands(address: []const u8) bool {
    if (comptime !peer_process.supported) return false;
    return listensOn(System{}, address);
}

fn listensOn(system: anytype, address: []const u8) bool {
    const request = if (answering) |*request| request else return false;
    const pid = request.peer.pid orelse return false;
    if (request.found.over_network) return false;
    const caller: Process = switch (system.stat(pid)) {
        .stat => |stat| .{ .pid = pid, .started = stat.started },
        .ended, .unknown => return false,
    };
    // The app was found there when it said hello.
    if (!system.isRegistered(caller) and !system.listensAt(caller, address)) return false;
    return system.isStill(request.peer, caller.started);
}

/// Whether this process is Verde's command, running as the MCP server of one
/// agent.
pub fn isBridge(pid: u32) bool {
    if (comptime !peer_process.supported) return false;
    if (!isBesideDaemon(pid, &.{"verde"})) return false;
    var buffer: [std.posix.PATH_MAX + 64]u8 = undefined;
    var arguments = std.mem.splitScalar(u8, peer_process.commandLine(pid, &buffer) orelse return false, 0);
    _ = arguments.next();
    return std.mem.eql(u8, arguments.next() orelse "", "mcp");
}

/// Beside `params`: what the desktop app says of itself, its `key` and whether
/// the person's own click or key press asked for this (`by_hand`).
pub const APP = "app";

/// Reads that. Call it with every request, before anything asks who called.
pub fn hearApp(envelope: std.json.Value) void {
    const request = if (answering) |*request| request else return;
    if (request.found.caller != .app) return;
    // What the app passes on for an agent is the agent's.
    if (envelope != .object or request_caller.marks(envelope) != null) {
        request.found.caller = .{ .unclear = .not_registered };
        return;
    }
    const app = envelope.object.get(APP) orelse return;
    if (app != .object) return;
    const by_hand = app.object.get("by_hand") orelse return;
    const key = app.object.get("key") orelse return;
    if (by_hand != .bool or !by_hand.bool or key != .string) return;
    if (desktop_app.proves(request.found.of_verde orelse return, key.string)) request.found.caller = .person;
}

pub const Hello = struct {
    /// Null when the person didn't start the app: it is known as the app, and
    /// nothing it sends is ever the person's.
    key: ?desktop_app.Key,
};

/// Makes the caller known as Verde's desktop app, if it is that. `address` is
/// the one for live control. Null when it isn't, or can't be told now.
pub fn hello(envelope: std.json.Value, address: []const u8) ?Hello {
    if (comptime !peer_process.supported) return null;
    return helloOn(System{}, envelope, address);
}

fn helloOn(system: anytype, envelope: std.json.Value, address: []const u8) ?Hello {
    const request = if (answering) |*request| request else return null;
    if (envelope != .object or request_caller.marks(envelope) != null) return null;
    const app = request.found.of_verde orelse return null;
    if (request.found.over_network or !system.isApp(app.pid)) return null;
    // One process at a time can hold it, so another app is only taken for the
    // one here when the one before has let go of it.
    if (!system.listensAt(app, address)) return null;
    _ = peer_process.lackedHandle();
    const found = startedBy(system, request.memory.allocator(), app) catch return null;
    if (peer_process.lackedHandle()) return null;
    const starter: desktop_app.Starter = if (found.by_supervised) .{ .supervised = chatOf(found) } else switch (found.caller) {
        .program => .person,
        .agent, .own_agent => .agent,
        .unclear, .device, .app, .person => return null,
    };
    // Whoever has the number by now need not be who asked.
    if (!system.isStill(request.peer, app.started)) return null;
    return .{ .key = desktop_app.register(app, starter) catch return null };
}

fn chatOf(found: Found) ?chat_keys.Chat {
    return if (found.caller == .agent) found.caller.agent.chat else null;
}

/// `program` when nothing shows an agent behind the app.
fn startedBy(system: anytype, arena: std.mem.Allocator, app: Process) error{ OutOfMemory, Moved, Ended, TooDeep, NoAnswer }!Found {
    var way: Way = .{};
    try climb(system, app.pid, &way);
    if (!std.meta.eql(way.steps[0], app)) return error.Moved;
    // One from before the daemon is no work of its agents, nor is the one that
    // has started it, which may be in the same hundredth of a second.
    const older = switch (system.stat(system.ownId())) {
        .stat => |daemon| app.started < daemon.started or app.pid == daemon.parent,
        .ended, .unknown => return error.NoAnswer,
    };
    const placed = try place(system, arena, &way, older);
    var found = try withEnvironment(system, arena, &way, null, placed);
    // It has an agent's marks, or comes from the shell of a conversation.
    if (placed.caller == .program and found.caller != .agent and (found.caller != .program or found.conversations.len > 0)) found.caller = .own_agent;
    return found;
}

/// While Verde does something of its own within a request, nobody asked for it.
pub fn setAside() Aside {
    const kept = answering;
    answering = null;
    return .{ .kept = kept };
}

pub const Aside = struct {
    kept: ?Answering,

    pub fn end(self: Aside) void {
        answering = self.kept;
    }
};

const Answering = struct {
    found: Found,
    memory: std.heap.ArenaAllocator,
    peer: peer_process.Peer = .{},
    /// Without what the request says of itself. Null until that is added.
    before: ?Found = null,
    /// Whose request this is, when nobody has looked yet.
    connection: ?Connection = null,
};
threadlocal var answering: ?Answering = null;

pub const Why = enum {
    /// It ended before it could be looked at.
    gone,
    /// It is below more programs than are looked at.
    too_deep,
    /// The system didn't say which process asks, or can't on this computer.
    no_answer,
    /// There is a process, and the system didn't say more about it.
    unreadable,
    /// Nobody was found at the other end, and a supervised agent's program is
    /// there that doesn't let its open files be seen.
    hidden,
    /// Whoever knows the conversation that it names didn't say.
    unconfirmed,
    /// Nothing shows whose it is any more: what started it has ended.
    detached,
    /// It is outside the part of the system that the daemon can see.
    other_system,
    /// The daemon itself, on somebody's behalf.
    own_daemon,
    /// It came over the network address, and nobody was found behind it.
    network,
    /// Verde's gateway, or an app that hasn't said hello.
    not_registered,
    /// A program that carries somebody else's marks.
    passed_on,
    /// This thread answers no request.
    no_request,
};

/// Without a chat the level is always supervised.
pub const Agent = struct { chat: ?chat_keys.Chat, level: access_level.Level };

pub const Device = struct {
    /// Null when the gateway names no paired device.
    id: ?[]const u8,
    /// An agent there asks.
    by_agent: bool,
    /// The person has allowed this phone to answer connection cards.
    answers_cards: bool,
    is_phone: bool = false,
    /// It may only have supervised work done.
    limited: bool = true,
};

pub const Caller = union(enum) {
    /// Verde can't tell. Every error and every forgotten case ends here.
    unclear: Why,
    /// An agent that Verde started, or anything such an agent started.
    agent: Agent,
    /// An agent that a person started outside Verde's chats.
    own_agent,
    /// Some other program: a command in a terminal, a script. Not proof of a person.
    program,
    /// Verde's gateway, for a phone, a browser or a paired computer.
    device: Device,
    /// Verde's desktop app, but nobody's click: background work, live voice, live control.
    app,
    /// The person, by hand, in the desktop app on this computer.
    person,

    /// For what only the person may do at this computer: account levels, ticking
    /// companions and workspaces, signing in and out, letting a phone answer cards.
    pub fn isPersonHere(self: Caller) bool {
        return switch (self) {
            .person => true,
            .unclear, .agent, .own_agent, .program, .device, .app => false,
        };
    }

    /// For answering a connection card, and nothing else.
    pub fn mayAnswerConnectionCard(self: Caller) bool {
        return switch (self) {
            .person => true,
            .device => |device| device.id != null and device.is_phone and device.answers_cards and !device.limited and !device.by_agent,
            .unclear, .agent, .own_agent, .program, .app => false,
        };
    }

    /// For refusing a connection card, and nothing else: a phone with full
    /// rights may do that also when it isn't allowed to answer yes.
    pub fn mayRefuseConnectionCard(self: Caller) bool {
        return switch (self) {
            .person => true,
            .device => |device| device.id != null and device.is_phone and !device.limited and !device.by_agent,
            .unclear, .agent, .own_agent, .program, .app => false,
        };
    }

    /// For "Allow the rest of this turn", and nothing else.
    pub fn mayAllowRestOfTurn(self: Caller) bool {
        return switch (self) {
            .person => true,
            .device => |device| device.id != null and device.is_phone and !device.limited and !device.by_agent,
            .unclear, .agent, .own_agent, .program, .app => false,
        };
    }

    /// The most a new chat or schedule may get. A device keeps its own limit.
    pub fn highestLevel(self: Caller) access_level.Level {
        return switch (self) {
            .person, .app, .program, .own_agent, .device => .full_access,
            .agent => |agent| if (agent.chat == null) .supervised else agent.level,
            .unclear => .supervised,
        };
    }
};

/// Finds out who is at the other end, for the request that this thread answers
/// next. Every connection brings one request. Pair with `end`, and close `peer`
/// after that.
pub fn begin(peer: peer_process.Peer) void {
    beginOn(System{}, peer);
}

fn beginOn(system: anytype, peer: peer_process.Peer) void {
    end();
    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    _ = peer_process.lackedHandle();
    var found = if (comptime peer_process.supported)
        find(system, memory.allocator(), peer) catch Found.unclear(.unreadable)
    else
        Found.unclear(.no_answer);
    if (peer_process.lackedHandle()) found = .unclear(.unreadable);
    answering = .{ .found = found, .memory = memory, .peer = peer };
}

/// As if this had been found out.
pub fn beginForTest(found: Found) void {
    end();
    answering = .{ .found = found, .memory = .init(std.heap.page_allocator) };
}

pub fn end() void {
    if (answering) |request| request.memory.deinit();
    answering = null;
}

/// From 127.0.0.1:`from` to 127.0.0.1:`port`.
const Connection = struct {
    from: u16,
    port: u16,

    /// Who has called over it.
    fn look(self: Connection, arena: std.mem.Allocator) Found {
        _ = peer_process.lackedHandle();
        var found = behindConnection(arena, self.from, self.port) catch Found.unclear(.unreadable);
        if (peer_process.lackedHandle()) found = .unclear(.unreadable);
        found.over_network = true;
        // The app itself asks the daemon directly.
        if (found.caller == .app) found.caller = .{ .unclear = .not_registered };
        return found;
    }
};

/// What was found out about the program behind a tool call, for the requests
/// that the daemon makes to itself for it. Whoever is to use it has to be the
/// daemon itself.
pub const Ticket = struct {
    number: [32]u8,
    memory: std.heap.ArenaAllocator,

    const Open = struct { number: [32]u8, who: union(enum) { found: Found, not_looked: Connection } };
    var mutex: Mutex = .{};
    var open: std.ArrayList(Open) = .empty;

    /// For the connection from 127.0.0.1:`from` to 127.0.0.1:`port`. Null when
    /// there is none to be had; the request then says that the daemon asks.
    pub fn forClient(from: u16, port: u16) ?Ticket {
        var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        const found = (Connection{ .from = from, .port = port }).look(memory.allocator());
        return issue(&memory, .{ .found = found }) orelse {
            memory.deinit();
            return null;
        };
    }

    /// The same without looking: a key says which chat calls, and only
    /// `shownAlone` wants to know more.
    pub fn forKeyed(from: u16, port: u16) ?Ticket {
        var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        return issue(&memory, .{ .not_looked = .{ .from = from, .port = port } });
    }

    fn issue(memory: *std.heap.ArenaAllocator, who: @FieldType(Open, "who")) ?Ticket {
        var random: [16]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&random) catch return null;
        const ticket: Ticket = .{ .number = std.fmt.bytesToHex(random, .lower), .memory = memory.* };
        mutex.lock();
        defer mutex.unlock();
        open.append(std.heap.page_allocator, .{ .number = ticket.number, .who = who }) catch return null;
        return ticket;
    }

    pub fn text(self: *const Ticket) []const u8 {
        return &self.number;
    }

    pub fn end(self: *Ticket) void {
        {
            mutex.lock();
            defer mutex.unlock();
            for (open.items, 0..) |entry, index| if (std.mem.eql(u8, &entry.number, &self.number)) {
                _ = open.swapRemove(index);
                break;
            };
        }
        self.memory.deinit();
    }

    /// The answer that this request brings with it.
    pub fn use(number: []const u8) void {
        const request = if (answering) |*request| request else return;
        if (!std.meta.eql(request.found.caller, .{ .unclear = .own_daemon })) return;
        mutex.lock();
        defer mutex.unlock();
        for (open.items) |entry| if (std.mem.eql(u8, &entry.number, number)) {
            switch (entry.who) {
                .found => |found| request.found = found.copy(request.memory.allocator()) catch .unclear(.unreadable),
                .not_looked => |connection| request.connection = connection,
            }
            return;
        };
    }
};

/// Only a process that is found holding the other end counts. Verde's own agents
/// come first, since they are fewer. Not finding any is no answer: a socket can
/// change hands while one looks, or its holder doesn't let itself be looked at.
fn behindConnection(arena: std.mem.Allocator, from: u16, port: u16) error{OutOfMemory}!Found {
    if (comptime !peer_process.supported) return .unclear(.no_answer);
    const socket = codex_peer.clientSocket(from, port) orelse return .unclear(.network);
    const every = try peer_process.everyAlloc(arena);
    const own = try arena.alloc(bool, every.len);
    for (own, every) |*is_own, pid| {
        var buffer: [UNIT_BYTES]u8 = undefined;
        is_own.* = own_scope.parseUnit(peer_process.unit(pid, &buffer) orelse "") != null;
    }
    var hidden: std.ArrayList(u32) = .empty;
    for ([_]bool{ true, false }) |owns| for (own, every) |is_own, pid| {
        if (is_own != owns or pid == peer_process.ownId()) continue;
        var peer = peer_process.ofProcess(pid);
        defer peer.close();
        switch (codex_peer.holdsSocket(pid, socket)) {
            .yes => return find(System{}, arena, peer),
            .no => {},
            // Where agents have scopes, one outside them is none.
            .hidden => if (is_own or !own_scope.childrenGetScopes()) try hidden.append(arena, pid),
        }
    };
    var found: Found = .unclear(.network);
    for (hidden.items) |pid| {
        var peer = peer_process.ofProcess(pid);
        defer peer.close();
        const whose = (try find(System{}, arena, peer)).caller;
        if (whose != .agent) continue;
        found.agent_hides = true;
        if (whose.agent.level == .supervised) found.caller = .{ .unclear = .hidden };
    }
    return found;
}

/// Deeper than any chain of programs a person or an agent starts.
const MAX_DEPTH = 256;
const UNIT_BYTES = 4096;

/// What the operating system says. Tests put a made-up one in its place.
const System = struct {
    /// The app's program file, beside the daemon's.
    app: []const u8 = "verde-gui",

    fn ownId(_: System) u32 {
        return peer_process.ownId();
    }
    fn stat(_: System, pid: u32) peer_process.Answer {
        return peer_process.stat(pid);
    }
    fn unit(_: System, pid: u32, buffer: []u8) ?[]const u8 {
        return peer_process.unit(pid, buffer);
    }
    fn isStill(_: System, peer: peer_process.Peer, started: u64) bool {
        return peer.isStill(started);
    }
    fn isAgentCli(_: System, pid: u32) bool {
        return agent_origin.isAgentCli(pid);
    }
    fn passesOn(self: System, pid: u32) bool {
        return self.isApp(pid) or isBesideDaemon(pid, &.{ "verde-web", "verde-server" });
    }
    fn isApp(self: System, pid: u32) bool {
        return isBesideDaemon(pid, &.{self.app});
    }
    fn isRegistered(_: System, process: Process) bool {
        return desktop_app.is(process);
    }
    fn listensAt(_: System, process: Process, address: []const u8) bool {
        var listener = peer_process.ofListener(address);
        defer listener.close();
        return listener.pid == process.pid and listener.isStill(process.started);
    }
    fn whoseIs(_: System, process: Process) ?agent_runs.Whose {
        return agent_runs.whoseIs(process);
    }
    /// By the number in the name of a scope.
    fn whoseWas(_: System, pid: u32) ?agent_runs.Whose {
        return agent_runs.whoseWas(pid);
    }
    fn codexServer(_: System) ?Process {
        return codex_commands.serverProcess();
    }
    fn opencodeService(_: System, arena: std.mem.Allocator) ?u32 {
        return opencode.serviceProcess(arena);
    }
    /// Whether it is the helper of OpenCode's that opens the shells.
    fn opensShells(_: System, pid: u32) bool {
        var buffer: [std.posix.PATH_MAX]u8 = undefined;
        return std.mem.eql(u8, std.fs.path.basename(executable(pid, &buffer) orelse return false), "opencode-pty");
    }
    fn environ(_: System, arena: std.mem.Allocator, pid: u32) error{OutOfMemory}!?[]const u8 {
        return peer_process.environAlloc(arena, pid);
    }
    fn givesScopes(_: System) bool {
        return own_scope.childrenGetScopes();
    }
    /// By the mark of an agent or the name of its scope.
    fn isThisVerde(_: System, text: []const u8) bool {
        return agent_origin.isThisVerde(text);
    }
    /// Then agents of another Verde are at work around this one.
    fn startedByAgent(_: System) bool {
        return std.c.getenv(agent_origin.ENV_NAME) != null;
    }
};

/// The way from a process up through its parents, itself first.
const Way = struct {
    steps: [MAX_DEPTH]Process = undefined,
    len: usize = 0,
    /// It ended at the daemon.
    to_daemon: bool = false,
    /// It goes on above, where /proc doesn't show this user the processes.
    cut: bool = false,
    /// It ended at a process that the daemon has started for somebody.
    whose: ?agent_runs.Whose = null,
    /// An agent CLI is on it.
    past_agent_cli: bool = false,

    fn all(self: *const Way) []const Process {
        return self.steps[0..self.len];
    }
};

fn find(system: anytype, arena: std.mem.Allocator, peer: peer_process.Peer) error{OutOfMemory}!Found {
    const pid = peer.pid orelse return .unclear(.no_answer);
    if (pid == 0) return .unclear(.other_system);
    if (pid == system.ownId()) return .unclear(.own_daemon);
    // Again if a parent ended on the way: then its children have another one.
    for (0..10) |_| {
        var way: Way = .{};
        climb(system, pid, &way) catch |err| switch (err) {
            error.Moved => continue,
            error.Ended => return .unclear(.gone),
            error.TooDeep => return .unclear(.too_deep),
            error.NoAnswer => return .unclear(.unreadable),
        };
        const registered = system.opencodeService(arena);
        const service: ?usize = if (registered) |service| for (way.all(), 0..) |step, index| {
            if (step.pid == service) break index;
        } else null else null;
        var found = try judge(system, arena, &way);
        // A process in the scope that the service has from Verde. Another service
        // in it was started from one of the conversations there.
        if (way.whose == null and found.caller == .agent and found.if_own != null and found.if_own.? == .own_agent) {
            if (service != null) found.if_own = SUPERVISED else {
                found.left_by_shell = true;
                if (registered) |other| switch (system.stat(other)) {
                    .stat => |stat| if (system.whoseIs(.{ .pid = other, .started = stat.started })) |whose| {
                        if (whose == .opencode_service) found.service = other;
                    },
                    .ended, .unknown => {},
                };
            }
        }
        // The service of an earlier daemon goes on, so its shells are also of now.
        if (found.earlier and service == null) if (registered) |other| {
            if (inSameUnit(system, pid, other)) found = .{ .caller = SUPERVISED, .service = other, .left_by_shell = true };
        };
        found = throughService(&way, service, try withEnvironment(system, arena, &way, service, found));
        // Another server of OpenCode's has a helper of its own, and the service
        // knows nothing of the shells there.
        if (service) |index| if (index > 0 and system.opensShells(way.steps[index - 1].pid)) {
            found.shells = try belowAlloc(arena, &way, index - 1);
        };
        if (found.service == null and found.caller == .agent) if (isOfCodex(system, &way)) {
            if (way.whose == null)
                found.codex = .{ .left_behind = way.steps[0] }
            else if (system.codexServer()) |server| for (way.all(), 0..) |step, at| {
                if (at > 0 and std.meta.eql(step, server)) found.codex = .{ .command = way.steps[at - 1] };
            };
        };
        // Whoever has the number by now need not be who connected.
        return if (system.isStill(peer, way.steps[0].started)) found else .unclear(.gone);
    }
    return .unclear(.gone);
}

fn inSameUnit(system: anytype, pid: u32, other: u32) bool {
    var buffers: [2][UNIT_BYTES]u8 = undefined;
    const unit = system.unit(pid, &buffers[0]) orelse return false;
    return std.mem.eql(u8, unit, system.unit(other, &buffers[1]) orelse return false);
}

/// Whether an app-server that this daemon started for all chats is above it, or
/// has given it its scope.
fn isOfCodex(system: anytype, way: *const Way) bool {
    var buffer: [UNIT_BYTES]u8 = undefined;
    const whose = way.whose orelse system.whoseWas((own_scope.parseUnit(system.unit(way.steps[0].pid, &buffer) orelse return false) orelse return false).pid) orelse return false;
    return whose == .all_chats;
}

fn belowAlloc(arena: std.mem.Allocator, way: *const Way, index: usize) error{OutOfMemory}![]const u32 {
    const below = try arena.alloc(u32, index);
    for (below, way.steps[0..index]) |*pid, step| pid.* = step.pid;
    return below;
}

fn climb(system: anytype, first: u32, way: *Way) error{ Moved, Ended, TooDeep, NoAnswer }!void {
    var pid = first;
    while (pid != 0) {
        if (pid == system.ownId()) {
            way.to_daemon = true;
            return;
        }
        const stat = switch (system.stat(pid)) {
            .stat => |stat| stat,
            .ended => {
                if (way.len == 0) return error.Ended;
                way.cut = isHidden(system, way.steps[way.len - 1], pid);
                return if (way.cut) {} else error.Moved;
            },
            .unknown => {
                if (way.len == 0) return error.NoAnswer;
                way.cut = isHidden(system, way.steps[way.len - 1], pid);
                return if (way.cut) {} else error.NoAnswer;
            },
        };
        // Its number is used again: a parent is never younger.
        if (way.len > 0 and stat.started > way.steps[way.len - 1].started) return error.Moved;
        if (way.len == MAX_DEPTH) return error.TooDeep;
        way.steps[way.len] = .{ .pid = pid, .started = stat.started };
        way.len += 1;
        if (system.isAgentCli(pid)) way.past_agent_cli = true;
        way.whose = system.whoseIs(way.steps[way.len - 1]);
        if (way.whose != null) return;
        pid = stat.parent;
    }
}

/// Whether `parent` runs, and /proc keeps it from this user (`hidepid`). Process
/// 1 always runs, so where that can't be seen, not seeing one says nothing.
fn isHidden(system: anytype, child: Process, parent: u32) bool {
    if (system.stat(1) == .stat) return false;
    return switch (system.stat(child.pid)) {
        .stat => |stat| stat.started == child.started and stat.parent == parent,
        .ended, .unknown => false,
    };
}

fn judge(system: anytype, arena: std.mem.Allocator, way: *const Way) error{OutOfMemory}!Found {
    const caller = way.steps[0];
    if (!system.passesOn(caller.pid)) return place(system, arena, way, false);
    const is_app = system.isApp(caller.pid);
    // The daemon's own gateway has the marks that the daemon has.
    const of_daemon = !is_app and way.to_daemon and system.startedByAgent();
    if (!of_daemon) if (try supervisedStarter(system, arena, caller)) |agent| return .{ .caller = .{ .agent = agent }, .of_verde = caller, .agents_app = is_app, .by_supervised = true };
    return .{ .caller = if (is_app and system.isRegistered(caller)) .app else .{ .unclear = .not_registered }, .of_verde = caller };
}

/// The agent of a supervised chat that is shown to have started this app or
/// gateway: as was found when it said hello, or as it shows before. An
/// agent that nobody knows may have had full access, as the one that starts Verde
/// again after an update, so it limits nothing: whoever sends such an app a
/// command is still looked at.
fn supervisedStarter(system: anytype, arena: std.mem.Allocator, app: Process) error{OutOfMemory}!?Agent {
    if (system.isRegistered(app)) if (try desktop_app.starterOf(arena, app)) |starter| return switch (starter) {
        .supervised => |chat| .{ .chat = chat, .level = .supervised },
        .person, .agent => null,
    };
    const found = startedBy(system, arena, app) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return if (found.by_supervised) .{ .chat = chatOf(found), .level = .supervised } else null;
}

/// By what is above it. `elsewhere`: it is known to be no agent's of this
/// daemon, unless a run or a scope shows one.
fn place(system: anytype, arena: std.mem.Allocator, way: *const Way, elsewhere: bool) error{OutOfMemory}!Found {
    const caller = way.steps[0];
    if (way.whose) |whose| return ofStart(arena, whose, way);
    // What the daemon started for itself, or what was left to it when its
    // parent ended.
    if (way.to_daemon) return .unclear(.detached);
    // The scope stays with a process whatever becomes of its parents.
    var unit_buffer: [UNIT_BYTES]u8 = undefined;
    var own_buffer: [UNIT_BYTES]u8 = undefined;
    const own_unit = system.unit(system.ownId(), &own_buffer) orelse "";
    if (system.unit(caller.pid, &unit_buffer)) |unit| if (!std.mem.eql(u8, unit, own_unit)) {
        if (own_scope.parseUnit(unit)) |scope| switch (scope.kind) {
            .agent, .terminal => {
                if (system.whoseWas(scope.pid)) |whose| return ofStart(arena, whose, way);
                if (system.isThisVerde(scope.verde) and !isBelowApp(system, way)) return EARLIER_AGENT;
                // Of another Verde, or of a daemon before this one.
                return if (scope.kind == .agent and !system.startedByAgent()) UNKNOWN_AGENT else .unclear(.detached);
            },
            // `verde lease run` takes a command out of its agent's scope.
            .build, .daemon => return .unclear(.detached),
        };
        if (system.givesScopes()) return outsideVerde(way);
    };
    return if (elsewhere or startedElsewhere(system, way)) outsideVerde(way) else .unclear(.detached);
}

const SUPERVISED: Caller = .{ .agent = .{ .chat = null, .level = .supervised } };
const UNKNOWN_AGENT: Found = .{ .caller = SUPERVISED };
const EARLIER_AGENT: Found = .{ .caller = SUPERVISED, .earlier = true };
/// This daemon has started it, and doesn't know for which chat.
const UNKNOWN_START: Found = .{ .caller = SUPERVISED, .if_own = SUPERVISED };

/// Whether the desktop app has started it, or what did: that app may come from an
/// agent of an earlier daemon, as after an update, and the person uses it.
fn isBelowApp(system: anytype, way: *const Way) bool {
    for (way.all()[1..]) |step| if (system.isRegistered(step)) return true;
    return false;
}

fn ofStart(arena: std.mem.Allocator, whose: agent_runs.Whose, way: *const Way) error{OutOfMemory}!Found {
    const id = switch (whose) {
        .person => return outsideVerde(way),
        .all_chats => return UNKNOWN_START,
        .opencode_service => {
            var shared = UNKNOWN_AGENT;
            shared.if_own = .own_agent;
            return shared;
        },
        .run => |id| id orelse return UNKNOWN_START,
    };
    const known = (try agent_runs.ofId(arena, id)) orelse return UNKNOWN_START;
    return .{ .run = id, .proves = !known.run.ended, .by_supervised = known.run.supervised, .caller = .{ .agent = .{
        .chat = known.chat,
        .level = if (known.run.supervised or known.chat == null) .supervised else .full_access,
    } } };
}

/// Adds what the processes on the way were started with: the marks of an agent
/// where nothing else shows one, and the conversations of their shells. Marks can
/// be copied, so they never speak against what a process shows.
fn withEnvironment(system: anytype, arena: std.mem.Allocator, way: *const Way, service: ?usize, found: Found) error{OutOfMemory}!Found {
    switch (found.caller) {
        .agent => |agent| if (agent.chat != null and service == null) return found,
        .own_agent, .program => {},
        .unclear => |why| if (why != .detached) return found,
        .device, .app, .person => return found,
    }
    var joined = found;
    var conversations: std.ArrayList([]const u8) = .empty;
    var started_from: std.ArrayList([]const u8) = .empty;
    var marked = false;
    var supervised = false;
    var run: ?agent_runs.Id = null;
    var several = false;
    var of_this_verde = false;
    for (way.all(), 0..) |step, index| {
        var entries = std.mem.splitScalar(u8, try system.environ(arena, step.pid) orelse continue, 0);
        while (entries.next()) |entry| {
            const equals = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            const name = entry[0..equals];
            const value = entry[equals + 1 ..];
            if (value.len == 0) continue;
            // The service passes on what whoever started it had, but names its
            // own conversation to each shell.
            const above = if (service) |at| index >= at else false;
            if (above or service == null or std.mem.startsWith(u8, value, "ses_")) for (agent_origin.CONVERSATION_ENV) |known| if (std.mem.eql(u8, name, known)) {
                const list = if (above) &started_from else &conversations;
                for (list.items) |id| {
                    if (std.mem.eql(u8, id, value)) break;
                } else try list.append(arena, value);
            };
            if (std.mem.eql(u8, name, agent_origin.ENV_NAME) and system.isThisVerde(value)) of_this_verde = true;
            const numbered = std.mem.eql(u8, name, agent_runs.ENV_NAME);
            if (numbered) {
                const id = agent_runs.idOf(value);
                if (run) |other| if (!std.mem.eql(u8, &other, &id)) {
                    several = true;
                };
                run = id;
            }
            if (std.mem.eql(u8, name, agent_origin.ACCESS_ENV)) {
                supervised = true;
                // Verde's own service serves every level, and has no such mark.
                if (above and found.if_own == null) joined.if_own = SUPERVISED;
            }
            if (numbered or supervised or std.mem.eql(u8, name, agent_origin.ENV_NAME)) marked = true;
        }
    }
    // What only the service was started from says nothing of a shell that names
    // another one.
    var shells: std.ArrayList([]const u8) = .empty;
    for (conversations.items) |id| {
        for (started_from.items) |other| {
            if (std.mem.eql(u8, id, other)) break;
        } else try shells.append(arena, id);
    }
    joined.conversations = if (shells.items.len > 0) shells.items else conversations.items;
    joined.started_from = started_from.items;
    joined.by_supervised = found.by_supervised or supervised;
    if (found.caller == .agent or !marked) return joined;
    if (!several) if (run) |id| if (try agent_runs.ofId(arena, id)) |known| {
        joined.run = id;
        if (known.run.supervised) joined.by_supervised = true;
        joined.caller = .{ .agent = .{
            .chat = known.chat,
            .level = if (supervised or known.run.supervised or known.chat == null) .supervised else .full_access,
        } };
        return joined;
    };
    // What the daemon starts for itself may have the marks that the daemon has.
    if (way.to_daemon or isBelowApp(system, way)) of_this_verde = false;
    // A command of Codex's has no number, also one of this daemon's.
    joined.earlier = of_this_verde and run != null;
    // Of another Verde, or of a daemon before this one.
    joined.caller = if (system.startedByAgent() and !of_this_verde) .{ .unclear = .detached } else UNKNOWN_AGENT.caller;
    return joined;
}

/// One service of OpenCode's runs the conversations of Verde's chats and the
/// person's own, whoever started it, so only the conversation says whose a call
/// is. Which chat happened to need the service first says nothing. One that an
/// agent started by itself, from its shell, gives nobody more than that agent has.
fn throughService(way: *const Way, service: ?usize, found: Found) Found {
    const index = service orelse return found;
    var shared = found;
    switch (found.caller) {
        .own_agent, .program => shared.if_own = .own_agent,
        .agent => |agent| if (agent.chat != null) {
            shared.if_own = found.caller;
        } else if (found.if_own == null) {
            shared.if_own = .{ .unclear = .detached };
        },
        .unclear, .device, .app, .person => return found,
    }
    shared.caller = SUPERVISED;
    shared.earlier = false;
    shared.service = way.steps[index].pid;
    shared.run = null;
    shared.proves = false;
    return shared;
}

fn outsideVerde(way: *const Way) Found {
    return .{ .caller = if (way.past_agent_cli) .own_agent else .program };
}

/// Whether the parents alone show that no agent of this daemon is behind it.
///
/// When a process ends, its children go to one of its own ancestors, and those
/// of an agent are the daemon and what is above that. So a process elsewhere
/// that is older than the daemon has nothing to do with its agents, nor has what
/// is below it. The same goes for one that came in from outside a container.
/// Where part of the parents can't be seen they show nothing.
fn startedElsewhere(system: anytype, way: *const Way) bool {
    var above: Way = .{};
    const me = system.ownId();
    const daemon = switch (system.stat(me)) {
        .stat => |stat| stat,
        .ended, .unknown => return false,
    };
    if (daemon.parent != 0) climb(system, daemon.parent, &above) catch return false;
    if (way.cut or above.cut) return false;
    for (way.all()) |step| {
        if (step.pid == 1) return false;
        for (above.all()) |ancestor| if (ancestor.pid == step.pid) return false;
        if (step.started < daemon.started) return true;
    }
    return true;
}

/// By the file it runs and not by its name: one beside the daemon's own.
fn isBesideDaemon(pid: u32, files: []const []const u8) bool {
    if (comptime !peer_process.supported) return false;
    var own_buffer: [std.posix.PATH_MAX]u8 = undefined;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const own = executable(peer_process.ownId(), &own_buffer) orelse return false;
    const other = executable(pid, &buffer) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.dirname(own) orelse return false, std.fs.path.dirname(other) orelse return false)) return false;
    for (files) |name| if (std.mem.eql(u8, std.fs.path.basename(other), name)) return true;
    return false;
}

fn executable(pid: u32, buffer: []u8) ?[]const u8 {
    if (comptime !peer_process.supported) return null;
    const linux = std.os.linux;
    var link_buffer: [32]u8 = undefined;
    const program = std.fmt.bufPrintSentinel(&link_buffer, "/proc/{d}/exe", .{pid}, 0) catch return null;
    // Held on to, so that both answers are about the same file.
    const file = peer_process.openAt(program.ptr, .{ .PATH = true, .CLOEXEC = true }) orelse return null;
    defer _ = std.c.close(file);
    var about: linux.Statx = undefined;
    if (linux.errno(linux.statx(file, "", linux.AT.EMPTY_PATH, .{ .NLINK = true }, &about)) != .SUCCESS) return null;
    const link = std.fmt.bufPrintSentinel(&link_buffer, "/proc/self/fd/{d}", .{file}, 0) catch return null;
    const len = std.c.readlink(link.ptr, buffer.ptr, buffer.len);
    if (len <= 0) return null;
    const path = buffer[0..@intCast(len)];
    // Linux adds that once the file has no name any more: an update has replaced it.
    const added = " (deleted)";
    return if (about.nlink == 0 and std.mem.endsWith(u8, path, added)) path[0 .. path.len - added.len] else path;
}

const testing = std.testing;

/// A made-up computer. The daemon is 100, started at 1000 by the app below the
/// user's systemd.
const Computer = struct {
    const Row = struct { pid: u32, parent: u32, started: u64, unit: ?[]const u8 = null, cli: bool = false, passes_on: bool = false, app: bool = false, opens_shells: bool = false, environ: []const u8 = "" };
    const DAEMON = 100;
    const DESKTOP = [_]Row{
        .{ .pid = 1, .parent = 0, .started = 0 },
        .{ .pid = 10, .parent = 1, .started = 10 },
        .{ .pid = 20, .parent = 10, .started = 20 },
        .{ .pid = 90, .parent = 10, .started = 900, .passes_on = true, .app = true },
        .{ .pid = DAEMON, .parent = 90, .started = 1000, .unit = "verde-daemon-100.scope" },
    };

    rows: []const Row = &DESKTOP,
    more: []const Row,
    starts: []const struct { u32, agent_runs.Whose } = &.{},
    scopes: bool = false,
    by_agent: bool = false,
    still: bool = true,
    service: ?u32 = null,
    codex: ?u32 = null,
    /// Who holds the address for live control.
    listener: u32 = 90,
    /// Nothing can be read about it.
    hidden: u32 = 0,
    /// The processes of others, where /proc doesn't show them, and what it says
    /// instead.
    others: []const u32 = &.{},
    others_are: peer_process.Answer = .ended,

    fn row(self: Computer, pid: u32) ?Row {
        for ([_][]const Row{ self.more, self.rows }) |rows| for (rows) |found| if (found.pid == pid) return found;
        return null;
    }
    fn ownId(_: Computer) u32 {
        return DAEMON;
    }
    fn stat(self: Computer, pid: u32) peer_process.Answer {
        if (pid == self.hidden) return .unknown;
        if (std.mem.indexOfScalar(u32, self.others, pid) != null) return self.others_are;
        const found = self.row(pid) orelse return .ended;
        return .{ .stat = .{ .parent = found.parent, .started = found.started } };
    }
    fn unit(self: Computer, pid: u32, buffer: []u8) ?[]const u8 {
        const name = (self.row(pid) orelse return null).unit orelse return null;
        @memcpy(buffer[0..name.len], name);
        return buffer[0..name.len];
    }
    fn isStill(self: Computer, _: peer_process.Peer, _: u64) bool {
        return self.still;
    }
    fn isAgentCli(self: Computer, pid: u32) bool {
        return (self.row(pid) orelse return false).cli;
    }
    fn passesOn(self: Computer, pid: u32) bool {
        return (self.row(pid) orelse return false).passes_on;
    }
    fn isApp(self: Computer, pid: u32) bool {
        return (self.row(pid) orelse return false).app;
    }
    fn opensShells(self: Computer, pid: u32) bool {
        return (self.row(pid) orelse return false).opens_shells;
    }
    fn isRegistered(_: Computer, process: Process) bool {
        return desktop_app.is(process);
    }
    fn listensAt(self: Computer, process: Process, _: []const u8) bool {
        return self.listener == process.pid;
    }
    fn whoseIs(self: Computer, process: Process) ?agent_runs.Whose {
        const found = self.row(process.pid) orelse return null;
        return if (found.started == process.started) self.whoseWas(process.pid) else null;
    }
    fn whoseWas(self: Computer, pid: u32) ?agent_runs.Whose {
        for (self.starts) |start| if (start[0] == pid) return start[1];
        return null;
    }
    fn codexServer(self: Computer) ?Process {
        const found = self.row(self.codex orelse return null) orelse return null;
        return .{ .pid = found.pid, .started = found.started };
    }
    fn opencodeService(self: Computer, _: std.mem.Allocator) ?u32 {
        return self.service;
    }
    fn environ(self: Computer, _: std.mem.Allocator, pid: u32) error{OutOfMemory}!?[]const u8 {
        return (self.row(pid) orelse return null).environ;
    }
    fn givesScopes(self: Computer) bool {
        return self.scopes;
    }
    fn isThisVerde(_: Computer, text: []const u8) bool {
        return std.mem.eql(u8, "0a1b2c3d", text);
    }
    fn startedByAgent(self: Computer) bool {
        return self.by_agent;
    }

    fn ask(self: Computer, pid: ?u32) Caller {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        return (self.look(arena_state.allocator(), pid) catch unreachable).caller;
    }
    /// Null where the daemon doesn't take it for the app here.
    fn hello(self: Computer, pid: u32) ?Hello {
        beginOn(self, .{ .pid = pid });
        defer end();
        return helloOn(self, .{ .object = .empty }, "");
    }
    /// What a request comes out as, with this beside its params.
    fn sends(self: Computer, pid: u32, beside: []const u8) Caller {
        self.asks(pid, beside);
        defer end();
        return current();
    }
    /// The same for a chat's agent: its names last only as long as the request.
    fn sendsAs(self: Computer, chat: chat_keys.Chat, pid: u32, beside: []const u8) !void {
        self.asks(pid, beside);
        defer end();
        try testing.expect(isAgentsApp());
        try testing.expectEqualDeep(Caller{ .agent = .{ .chat = chat, .level = .supervised } }, current());
    }
    fn asks(self: Computer, pid: u32, beside: []const u8) void {
        var buffer: [512]u8 = undefined;
        var parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, std.fmt.bufPrint(&buffer, "{{\"params\":{{}}{s}}}", .{beside}) catch unreachable, .{}) catch unreachable;
        defer parsed.deinit();
        beginOn(self, .{ .pid = pid });
        hearApp(parsed.value);
    }
    fn look(self: Computer, arena: std.mem.Allocator, pid: ?u32) !Found {
        return find(self, arena, .{ .pid = pid });
    }
};

test "only a click is the person, and only a phone with the right may stand in" {
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "t" };
    const phone: Device = .{ .id = "d", .by_agent = false, .answers_cards = true, .is_phone = true, .limited = false };
    const Case = struct { who: Caller, person: bool = false, card: bool = false, refuse: bool = false, rest: bool = false, level: access_level.Level = .full_access };
    var asked = phone;
    asked.by_agent = true;
    var limited = phone;
    limited.limited = true;
    var not_allowed = phone;
    not_allowed.answers_cards = false;
    var browser = phone;
    browser.is_phone = false;
    var nameless = phone;
    nameless.id = null;
    for ([_]Case{
        .{ .who = .person, .person = true, .card = true, .refuse = true, .rest = true },
        .{ .who = .{ .device = phone }, .card = true, .refuse = true, .rest = true },
        .{ .who = .{ .device = not_allowed }, .refuse = true, .rest = true },
        .{ .who = .{ .device = asked } },
        .{ .who = .{ .device = limited } },
        .{ .who = .{ .device = browser } },
        .{ .who = .{ .device = nameless } },
        .{ .who = .app },
        .{ .who = .program },
        .{ .who = .own_agent },
        .{ .who = .{ .agent = .{ .chat = chat, .level = .full_access } } },
        .{ .who = .{ .agent = .{ .chat = chat, .level = .supervised } }, .level = .supervised },
        .{ .who = .{ .agent = .{ .chat = null, .level = .full_access } }, .level = .supervised },
        .{ .who = .{ .unclear = .gone }, .level = .supervised },
    }) |case| {
        try testing.expectEqual(case.person, case.who.isPersonHere());
        try testing.expectEqual(case.card, case.who.mayAnswerConnectionCard());
        try testing.expectEqual(case.refuse, case.who.mayRefuseConnectionCard());
        try testing.expectEqual(case.rest, case.who.mayAllowRestOfTurn());
        try testing.expectEqual(case.level, case.who.highestLevel());
    }
}

test "whoever asks lists every caller" {
    const source = @embedFile("caller_check.zig");
    const start = std.mem.indexOf(u8, source, "pub const Caller = union").?;
    const functions = source[start..std.mem.indexOfPos(u8, source, start, "\n};\n").?];
    try testing.expectEqual(5, std.mem.count(u8, functions, "switch (self)"));
    try testing.expect(std.mem.indexOf(u8, functions, "else" ++ " =>") == null);
}

fn click(buffer: []u8, key: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, ",\"app\":{{\"key\":\"{s}\",\"by_hand\":true}}", .{key}) catch unreachable;
}

test "only the app's own click is the person, and what else it does is the app" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    const NOBODY: Caller = .{ .unclear = .not_registered };
    const computer: Computer = .{ .scopes = true, .more = &.{
        .{ .pid = 200, .parent = 20, .started = 2000 },
        .{ .pid = 210, .parent = 100, .started = 2100, .passes_on = true },
    } };
    var buffer: [256]u8 = undefined;
    // An app that never says hello, like one from before there was a key.
    try testing.expectEqual(NOBODY, computer.sends(90, ""));
    try testing.expectEqual(NOBODY, computer.sends(90, click(&buffer, &@as(desktop_app.Key, @splat('0')))));

    const key = computer.hello(90).?.key.?;
    const real = click(&buffer, &key);
    try testing.expectEqual(Caller.person, computer.sends(90, real));
    // Work in the background, live control and voice say nothing.
    try testing.expectEqual(Caller.app, computer.sends(90, ""));
    var other: [256]u8 = undefined;
    for ([_][]const u8{
        std.fmt.bufPrint(&other, ",\"app\":{{\"key\":\"{s}\",\"by_hand\":false}}", .{&key}) catch unreachable,
        std.fmt.bufPrint(other[128..], ",\"app\":{{\"key\":\"{s}\"}}", .{&key}) catch unreachable,
        ",\"app\":{\"by_hand\":true}",
        ",\"app\":{\"key\":\"\",\"by_hand\":true}",
        ",\"app\":{\"key\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"by_hand\":true}",
        ",\"app\":{\"key\":null,\"by_hand\":true}",
        ",\"app\":{\"key\":true,\"by_hand\":\"true\"}",
        ",\"app\":true",
        ",\"app\":null",
    }) |beside| {
        errdefer std.debug.print("{s}\n", .{beside});
        try testing.expectEqual(Caller.app, computer.sends(90, beside));
    }
    // The key says nothing from another process, also not from the gateway.
    try testing.expectEqual(Caller.program, computer.sends(200, real));
    try testing.expectEqual(NOBODY, computer.sends(210, real));
    // An agent's marks beside it make the call an agent's.
    for ([_][]const u8{ "{}", "true", "{\"via_agent\":true}", "{\"chat_key\":\"k\"}", "{\"agent_run\":\"r\"}" }) |mark| for ([_][]const u8{ "", real }) |beside| {
        var marked: [400]u8 = undefined;
        try testing.expectEqual(NOBODY, computer.sends(90, std.fmt.bufPrint(&marked, "{s},\"caller\":{s}", .{ beside, mark }) catch unreachable));
    };
}

test "the app here is Verde's program and holds the address for live control" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    var computer: Computer = .{
        .scopes = true,
        .more = &.{
            // Named like it, and another program of Verde's.
            .{ .pid = 200, .parent = 20, .started = 2000 },
            .{ .pid = 210, .parent = 20, .started = 2100, .passes_on = true },
            // A second copy.
            .{ .pid = 220, .parent = 20, .started = 2200, .passes_on = true, .app = true },
        },
    };
    for ([_]u32{ 200, 210 }) |pid| {
        computer.listener = pid;
        try testing.expect(computer.hello(pid) == null);
    }
    computer.listener = 90;
    const first = computer.hello(90).?.key.?;
    try testing.expect(computer.hello(220) == null);
    var buffer: [256]u8 = undefined;
    try testing.expectEqual(Caller.person, computer.sends(90, click(&buffer, &first)));
    try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.sends(220, click(&buffer, &first)));
    // The first one has let go.
    computer.listener = 220;
    const second = computer.hello(220).?.key.?;
    try testing.expectEqual(Caller.person, computer.sends(220, click(&buffer, &second)));
    try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.sends(90, click(&buffer, &first)));

    // Its number, used again by the same program.
    const reused: Computer = .{ .more = &.{.{ .pid = 220, .parent = 20, .started = 2300, .passes_on = true, .app = true }} };
    try testing.expectEqual(Caller{ .unclear = .not_registered }, reused.sends(220, click(&buffer, &second)));
    // Whoever asked has ended since.
    beginOn(computer, .{ .pid = 220 });
    defer end();
    computer.still = false;
    try testing.expect(helloOn(computer, .{ .object = .empty }, "") == null);
    computer.still = true;
    try testing.expect(helloOn(computer, .{ .object = .empty }, "") != null);
}

test "an app that an agent started is known, and nothing it sends is the person's" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer desktop_app.forgetForTest();
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "t" };
    const run = agent_runs.idOf(&agent_runs.beginFor(chat, .{ .supervised = false }).?);
    const App = struct {
        fn row(pid: u32, parent: u32, unit: ?[]const u8, environ: []const u8) Computer.Row {
            return .{ .pid = pid, .parent = parent, .started = 7000 + pid, .unit = unit, .environ = environ, .passes_on = true, .app = true };
        }
    };
    var computer: Computer = .{
        .scopes = true,
        .starts = &.{ .{ 700, .{ .run = run } }, .{ 710, .person } },
        .more = &.{
            .{ .pid = 700, .parent = 100, .started = 7000 },
            .{ .pid = 710, .parent = 100, .started = 7000 },
            .{ .pid = 720, .parent = 20, .started = 7000, .cli = true },
            App.row(701, 700, null, ""),
            // What started it has ended, or was an agent of another daemon.
            App.row(702, 10, "verde-agent-700.scope", ""),
            App.row(703, 10, "verde-agent-444.scope", ""),
            App.row(704, 10, "app-verde.scope", agent_origin.ENV_NAME ++ "=1\x00"),
            App.row(705, 10, "app-verde.scope", "CODEX_THREAD_ID=c-1\x00"),
            // Of an agent in somebody's terminal.
            App.row(706, 720, null, ""),
            // The person's: from a terminal here, and from the desktop.
            App.row(711, 710, null, ""),
            App.row(712, 10, "app-verde.scope", ""),
            // Nothing shows whose it is.
            App.row(713, 10, "verde-build-5.scope", ""),
            App.row(714, 100, null, ""),
        },
    };
    var buffer: [256]u8 = undefined;
    for (701..707) |pid| {
        errdefer std.debug.print("{d}\n", .{pid});
        desktop_app.forgetForTest();
        computer.listener = @intCast(pid);
        try testing.expect(computer.hello(@intCast(pid)).?.key == null);
        for ([_][]const u8{ "", click(&buffer, "") }) |beside| try testing.expectEqual(Caller.app, computer.sends(@intCast(pid), beside));
    }
    // Also where an agent started the daemon.
    computer.by_agent = true;
    computer.listener = 704;
    try testing.expect(computer.hello(704).?.key == null);
    computer.by_agent = false;
    for ([_]u32{ 711, 712 }) |pid| {
        desktop_app.forgetForTest();
        computer.listener = pid;
        const key = computer.hello(pid).?.key.?;
        try testing.expectEqual(Caller.person, computer.sends(pid, click(&buffer, &key)));
    }
    for ([_]u32{ 713, 714 }) |pid| {
        desktop_app.forgetForTest();
        computer.listener = pid;
        try testing.expect(computer.hello(pid) == null);
        try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.sends(pid, ""));
    }
}

test "an app that a supervised chat started counts as its agent for as long as it runs" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const its_agent: Caller = .{ .agent = .{ .chat = chat, .level = .supervised } };
    const run = agent_runs.idOf(&agent_runs.beginFor(chat, .{ .supervised = true }).?);
    var computer: Computer = .{
        .listener = 701,
        .starts = &.{.{ 700, .{ .run = run } }},
        .more = &.{
            .{ .pid = 700, .parent = 100, .started = 7000 },
            .{ .pid = 701, .parent = 700, .started = 7001, .passes_on = true, .app = true },
        },
    };
    var buffer: [256]u8 = undefined;
    // Before it has said hello too, and with a click.
    try computer.sendsAs(chat, 701, "");
    try testing.expect(computer.hello(701).?.key == null);
    try computer.sendsAs(chat, 701, click(&buffer, ""));
    // Its agent has ended, and nothing shows any more who that was.
    computer.more = &.{.{ .pid = 701, .parent = 10, .started = 7001, .unit = "app-verde.scope", .passes_on = true, .app = true }};
    computer.scopes = true;
    try computer.sendsAs(chat, 701, "");
    try testing.expect(computer.hello(701).?.key == null);
    try computer.sendsAs(chat, 701, "");
    // The next one is the person's.
    computer.more = &.{.{ .pid = 702, .parent = 10, .started = 7002, .unit = "app-verde.scope", .passes_on = true, .app = true }};
    computer.listener = 702;
    try testing.expect(computer.hello(702).?.key != null);
    try testing.expectEqual(Caller.app, computer.sends(702, ""));

    // No conversation gives it more.
    const full: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "full" };
    for ([_]struct { Found, Said, Caller }{
        .{ .{ .caller = its_agent, .agents_app = true }, .{}, its_agent },
        .{ .{ .caller = SUPERVISED, .agents_app = true }, .{ .conversation = .no_answer }, SUPERVISED },
        .{ .{ .caller = SUPERVISED, .agents_app = true }, .{ .conversation = .{ .chat = .{ .chat = chat, .level = .supervised } } }, its_agent },
        .{ .{ .caller = SUPERVISED, .agents_app = true }, .{ .conversation = .{ .chat = .{ .chat = full, .level = .full_access } } }, SUPERVISED },
    }) |case| {
        beginForTest(case[0]);
        defer end();
        settle(case[1]);
        try testing.expectEqualDeep(case[2], current());
        try testing.expect(isAgentsApp());
    }
    try testing.expect(!isAgentsApp());
}

test "an app that an agent of an earlier daemon started is limited only when that was a supervised one" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer desktop_app.forgetForTest();
    const marks = agent_origin.ENV_NAME ++ "=1\x00" ++ agent_runs.ENV_NAME ++ "=7777\x00";
    const App = struct {
        fn row(pid: u32, unit: []const u8, environ: []const u8) Computer.Row {
            return .{ .pid = pid, .parent = 10, .started = 7000 + pid, .unit = unit, .environ = environ, .passes_on = true, .app = true };
        }
    };
    // As after an update: `systemd-run --scope`, then the app, which has the
    // marks of a run that this daemon doesn't know.
    var computer: Computer = .{ .scopes = true, .more = &.{
        App.row(701, "run-r1.scope", marks),
        App.row(702, "run-r2.scope", marks ++ "CODEX_THREAD_ID=c-1\x00"),
        App.row(711, "run-r3.scope", marks ++ agent_origin.ACCESS_ENV ++ "=supervised\x00"),
        App.row(712, "verde-agent-444.scope", marks ++ agent_origin.ACCESS_ENV ++ "=supervised\x00"),
    } };
    var buffer: [256]u8 = undefined;
    // The daemon that such an app starts carries the marks too.
    for ([_]bool{ false, true }) |by_agent| for ([_]u32{ 701, 702, 711, 712 }) |pid| {
        errdefer std.debug.print("{d}, the daemon by an agent: {}\n", .{ pid, by_agent });
        computer.by_agent = by_agent;
        computer.listener = pid;
        desktop_app.forgetForTest();
        const limited = pid > 710;
        for ([_]bool{ false, true }) |said_hello| {
            if (said_hello) try testing.expect(computer.hello(pid).?.key == null);
            const other: Caller = if (said_hello) .app else .{ .unclear = .not_registered };
            for ([_][]const u8{ "", click(&buffer, "") }) |beside|
                try testing.expectEqual(if (limited) SUPERVISED else other, computer.sends(pid, beside));
        }
    };
}

test "a gateway that a supervised chat started counts as its agent, and any other is Verde's own" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    const low: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const full: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "full" };
    const marks = agent_origin.ENV_NAME ++ "=1\x00" ++ agent_runs.ENV_NAME ++ "=7777\x00";
    const Gateway = struct {
        fn row(pid: u32, parent: u32, unit: ?[]const u8, environ: []const u8) Computer.Row {
            return .{ .pid = pid, .parent = parent, .started = 7000 + pid, .unit = unit, .environ = environ, .passes_on = true };
        }
    };
    var computer: Computer = .{
        .scopes = true,
        .starts = &.{
            .{ 700, .{ .run = agent_runs.idOf(&agent_runs.beginFor(low, .{ .supervised = true }).?) } },
            .{ 710, .{ .run = agent_runs.idOf(&agent_runs.beginFor(full, .{ .supervised = false }).?) } },
        },
        .more = &.{
            .{ .pid = 700, .parent = 100, .started = 7000 },
            .{ .pid = 710, .parent = 100, .started = 7000 },
            Gateway.row(801, 700, null, ""),
            Gateway.row(802, 10, "run-r1.scope", marks ++ agent_origin.ACCESS_ENV ++ "=supervised\x00"),
            // Of the app or a terminal, of the daemon, of a chat with full
            // access, and of an agent that nobody knows.
            Gateway.row(811, 90, null, ""),
            Gateway.row(812, 20, null, ""),
            Gateway.row(813, 100, null, ""),
            Gateway.row(814, 710, null, ""),
            Gateway.row(815, 10, "run-r2.scope", marks),
            // The daemon's, with what the daemon has from whoever started it.
            Gateway.row(816, 100, null, marks ++ agent_origin.ACCESS_ENV ++ "=supervised\x00"),
        },
    };
    const its_agent: Caller = .{ .agent = .{ .chat = low, .level = .supervised } };
    for ([_]bool{ false, true }) |by_agent| for (801..817) |number| {
        const pid: u32 = @intCast(number);
        if (computer.row(pid) == null or (pid == 816 and !by_agent)) continue;
        errdefer std.debug.print("{d}, the daemon by an agent: {}\n", .{ pid, by_agent });
        computer.by_agent = by_agent;
        computer.asks(pid, "");
        defer end();
        const expected: Caller = switch (pid) {
            801 => its_agent,
            802 => SUPERVISED,
            else => .{ .unclear = .not_registered },
        };
        try testing.expectEqualDeep(expected, current());
        // It isn't the app, and what it passes on gives it no more.
        try testing.expect(!isAgentsApp());
        if (pid > 810) continue;
        settle(.{ .conversation = .{ .chat = .{ .chat = full, .level = .full_access } } });
        try testing.expectEqualDeep(expected, current());
    };
}

test "only the process that listens for commands may ask about a sender" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    var computer: Computer = .{
        .more = &.{
            // An app that was built here, and another program.
            .{ .pid = 200, .parent = 20, .started = 2000 },
            .{ .pid = 210, .parent = 20, .started = 2100 },
        },
    };
    const asks = struct {
        fn asks(on: Computer, pid: ?u32) bool {
            beginOn(on, .{ .pid = pid });
            defer end();
            return listensOn(on, "");
        }
    }.asks;
    try testing.expect(asks(computer, 90) and !asks(computer, 200) and !asks(computer, 210));
    computer.listener = 200;
    try testing.expect(asks(computer, 200));
    // It gets no more than that.
    try testing.expect(computer.hello(200) == null);
    try testing.expectEqual(Caller.program, computer.sends(200, ""));
    for ([_]?u32{ 90, 210, 999, null }) |other| try testing.expect(!asks(computer, other));
    computer.still = false;
    try testing.expect(!asks(computer, 200));
    computer.still = true;
    // One that has said hello was found there.
    computer.listener = 90;
    _ = computer.hello(90).?;
    computer.listener = 0;
    try testing.expect(asks(computer, 90) and !asks(computer, 200));
    // Not over the network address.
    beginOn(computer, .{ .pid = 90 });
    defer end();
    answering.?.found.over_network = true;
    try testing.expect(!listensOn(computer, ""));
}

test "Verde's command is a bridge when it runs as one" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const io = testing.io;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const folder = std.fs.path.dirname(executable(peer_process.ownId(), &buffer).?).?;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "mcp", "live" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "read x" });
    const files = std.Io.Dir.cwd();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "verde", "mcp", true },
        .{ "verde", "live", false },
        .{ "verde-other", "mcp", false },
    }) |case| {
        var file_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buffer, "{s}/{s}", .{ folder, case[0] });
        try files.copyFile("/bin/bash", files, file, io, .{});
        defer files.deleteFile(io, file) catch {};
        var program = try std.process.spawn(io, .{ .argv = &.{ file, case[1] }, .cwd = .{ .dir = tmp.dir }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer program.kill(io);
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], isBridge(@intCast(program.id.?)));
    }
}

test "a new daemon knows the app once it has said hello again" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    // The app is above the daemon that it has started, also without scopes.
    for ([_]bool{ false, true, false }, [_]u64{ 900, 900, 1000 }) |scopes, started| {
        const computer: Computer = .{ .scopes = scopes, .more = &.{.{ .pid = 90, .parent = 10, .started = started, .passes_on = true, .app = true }} };
        var buffer: [256]u8 = undefined;
        const before = computer.hello(90).?.key.?;
        desktop_app.forgetForTest();
        try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.sends(90, click(&buffer, &before)));
        const after = computer.hello(90).?.key.?;
        try testing.expectEqual(Caller.app, computer.sends(90, click(&buffer, &before)));
        try testing.expectEqual(Caller.person, computer.sends(90, click(&buffer, &after)));
    }
}

test "a program is somebody's own when it can't come from an agent here" {
    // A terminal app from before the daemon, and one that systemd opened after it.
    const computer: Computer = .{ .more = &.{
        .{ .pid = 200, .parent = 20, .started = 2000 },
        .{ .pid = 201, .parent = 200, .started = 2001, .cli = true },
        .{ .pid = 202, .parent = 201, .started = 2002 },
        .{ .pid = 300, .parent = 10, .started = 3000, .unit = "app-foot-300.scope" },
        .{ .pid = 301, .parent = 300, .started = 3001, .unit = "app-foot-300.scope", .cli = true },
        .{ .pid = 400, .parent = 0, .started = 4000 },
    } };
    try testing.expectEqual(Caller.program, computer.ask(200));
    try testing.expectEqual(Caller.own_agent, computer.ask(201));
    try testing.expectEqual(Caller.own_agent, computer.ask(202));
    // Came into the container from outside.
    try testing.expectEqual(Caller.program, computer.ask(400));
    // The parents say nothing here: systemd also takes what others left.
    try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(300));
    try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(301));
    var with_scopes = computer;
    with_scopes.scopes = true;
    try testing.expectEqual(Caller.program, with_scopes.ask(300));
    try testing.expectEqual(Caller.own_agent, with_scopes.ask(301));
}

test "a detached process is placed by its scope, or not at all" {
    const rows = [_]Computer.Row{
        .{ .pid = 500, .parent = 10, .started = 5000, .unit = "verde-agent-444.scope" },
        .{ .pid = 501, .parent = 10, .started = 5000, .unit = "verde-build-444.scope" },
        .{ .pid = 502, .parent = 10, .started = 5000, .unit = "verde-terminal-444.scope" },
        .{ .pid = 503, .parent = 10, .started = 5000, .unit = "verde-daemon-100.scope" },
        .{ .pid = 504, .parent = 1, .started = 5000 },
        .{ .pid = 505, .parent = 100, .started = 5000 },
    };
    for ([_]bool{ false, true }) |scopes| {
        const computer: Computer = .{ .more = &rows, .scopes = scopes };
        try testing.expectEqualDeep(SUPERVISED, computer.ask(500));
        for (501..506) |pid| try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(@intCast(pid)));
    }
    // Then the scope may be that of whoever started this daemon.
    try testing.expectEqual(Caller{ .unclear = .detached }, (Computer{ .more = &rows, .by_agent = true }).ask(500));
}

test "what is above the daemon says nothing about what is below it" {
    // The daemon below the app, and an agent CLI below the daemon.
    const computer: Computer = .{ .scopes = true, .more = &.{
        .{ .pid = 600, .parent = 100, .started = 6000, .cli = true, .unit = "app-foot-300.scope" },
        .{ .pid = 601, .parent = 600, .started = 6001, .unit = "app-foot-300.scope" },
        .{ .pid = 602, .parent = 90, .started = 6002 },
    } };
    for ([_]u32{ 600, 601 }) |pid| try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(pid));
    // Below the app: that one may have taken over what the daemon left.
    try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(602));
    try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.ask(90));
}

test "whatever an agent started is that agent, with its chat and level" {
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const full: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "full" };
    const low_run = agent_runs.idOf(&agent_runs.beginFor(low, .{ .supervised = true }).?);
    const full_run = agent_runs.idOf(&agent_runs.beginFor(full, .{ .supervised = false }).?);
    const nameless = agent_runs.idOf(&agent_runs.begin(.{ .supervised = false }).?);
    const computer: Computer = .{
        .scopes = true,
        .starts = &.{
            .{ 610, .{ .run = low_run } },
            .{ 620, .{ .run = full_run } },
            .{ 630, .{ .run = nameless } },
            .{ 640, .{ .run = null } },
            .{ 650, .{ .run = agent_runs.idOf("forgotten") } },
            .{ 660, .all_chats },
            .{ 670, .person },
            .{ 680, .{ .run = low_run } },
        },
        .more = &.{
            .{ .pid = 610, .parent = 100, .started = 6100, .cli = true },
            // An agent of the same name that this one started is its work.
            .{ .pid = 611, .parent = 610, .started = 6110, .cli = true },
            .{ .pid = 612, .parent = 611, .started = 6120 },
            .{ .pid = 613, .parent = 10, .started = 6130, .unit = "verde-agent-610.scope" },
            .{ .pid = 620, .parent = 100, .started = 6200 },
            .{ .pid = 621, .parent = 10, .started = 6210, .unit = "verde-agent-620.scope" },
            .{ .pid = 630, .parent = 100, .started = 6300 },
            .{ .pid = 640, .parent = 100, .started = 6400 },
            .{ .pid = 650, .parent = 100, .started = 6500 },
            .{ .pid = 660, .parent = 100, .started = 6600 },
            .{ .pid = 670, .parent = 100, .started = 6700 },
            .{ .pid = 671, .parent = 670, .started = 6710, .cli = true },
            .{ .pid = 672, .parent = 10, .started = 6720, .unit = "verde-terminal-670.scope" },
            // A terminal that a supervised chat had opened.
            .{ .pid = 680, .parent = 100, .started = 6800 },
            .{ .pid = 681, .parent = 680, .started = 6810, .cli = true },
            .{ .pid = 682, .parent = 10, .started = 6820, .unit = "verde-terminal-680.scope" },
        },
    };
    for ([_]u32{ 610, 611, 612, 613, 680, 681, 682 }) |pid| {
        const found = try computer.look(arena, pid);
        try testing.expectEqualDeep(Caller{ .agent = .{ .chat = low, .level = .supervised } }, found.caller);
        try testing.expectEqual(low_run, found.run.?);
    }
    for ([_]u32{ 620, 621 }) |pid| try testing.expectEqualDeep(Caller{ .agent = .{ .chat = full, .level = .full_access } }, (try computer.look(arena, pid)).caller);
    for ([_]u32{ 630, 640, 650, 660 }) |pid| try testing.expectEqualDeep(SUPERVISED, (try computer.look(arena, pid)).caller);
    for ([_]u32{ 670, 672 }) |pid| try testing.expectEqual(Caller.program, computer.ask(pid));
    try testing.expectEqual(Caller.own_agent, computer.ask(671));
}

test "marks in the environment place what nothing else does" {
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const full: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "full" };
    const low_number = agent_runs.beginFor(low, .{ .supervised = true }).?;
    const full_number = agent_runs.beginFor(full, .{ .supervised = false }).?;
    const low_run = try arena.print("A=1\x00{s}=1\x00{s}={s}\x00", .{ agent_origin.ENV_NAME, agent_runs.ENV_NAME, &low_number });
    const full_run = try arena.print("{s}={s}\x00", .{ agent_runs.ENV_NAME, &full_number });
    const marked = agent_origin.ENV_NAME ++ "=1\x00OPENCODE_SESSION_ID=ses_1\x00";
    var computer: Computer = .{
        .starts = &.{ .{ 720, .{ .run = agent_runs.idOf(&low_number) } }, .{ 730, .all_chats } },
        .more = &.{
            // Detached, where no scope says anything.
            .{ .pid = 701, .parent = 1, .started = 7000, .environ = low_run },
            .{ .pid = 702, .parent = 1, .started = 7000, .environ = full_run },
            .{ .pid = 703, .parent = 1, .started = 7000, .environ = marked },
            .{ .pid = 704, .parent = 702, .started = 7001, .environ = low_run },
            // In a terminal window that an agent opened.
            .{ .pid = 710, .parent = 20, .started = 7100, .environ = low_run },
            .{ .pid = 711, .parent = 710, .started = 7101 },
            // The process shows more than what it was started with.
            .{ .pid = 720, .parent = 100, .started = 7200 },
            .{ .pid = 721, .parent = 720, .started = 7201, .environ = full_run },
            .{ .pid = 730, .parent = 100, .started = 7300 },
            .{ .pid = 731, .parent = 730, .started = 7301, .environ = "CODEX_THREAD_ID=c-1\x00CODEX_SESSION_ID=c-1\x00" },
            .{ .pid = 732, .parent = 731, .started = 7302, .environ = full_run },
        },
    };
    for ([_]u32{ 701, 710, 711, 720, 721 }) |pid| try testing.expectEqualDeep(Caller{ .agent = .{ .chat = low, .level = .supervised } }, (try computer.look(arena, pid)).caller);
    const by_number = try computer.look(arena, 702);
    try testing.expectEqualDeep(Caller{ .agent = .{ .chat = full, .level = .full_access } }, by_number.caller);
    // A number can be copied, so it proves no chat.
    try testing.expect(!by_number.proves and (try computer.look(arena, 720)).proves);
    // One it doesn't know, two of them, and a server of all chats.
    for ([_]u32{ 703, 704, 730, 732 }) |pid| try testing.expectEqualDeep(SUPERVISED, (try computer.look(arena, pid)).caller);
    const shared = try computer.look(arena, 732);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"c-1"}), shared.conversations);
    computer.by_agent = true;
    try testing.expectEqual(Caller{ .unclear = .detached }, computer.ask(703));
}

test "what an earlier daemon's agents left running is known by which Verde it is from" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const HERE = agent_origin.ENV_NAME ++ "=0a1b2c3d\x00";
    const OTHER = agent_origin.ENV_NAME ++ "=99999999\x00";
    const RUN = agent_runs.ENV_NAME ++ "=7777\x00";
    const NAMES = "CODEX_THREAD_ID=c-1\x00";
    const DETACHED: Caller = .{ .unclear = .detached };
    const full: Agent = .{ .chat = .{ .workspace_id = "w", .thread_id = "full" }, .level = .full_access };
    for ([_]bool{ false, true }) |by_agent| {
        desktop_app.forgetForTest();
        const as_before: Caller = if (by_agent) DETACHED else SUPERVISED;
        // By their scopes.
        var computer: Computer = .{
            .scopes = true,
            .by_agent = by_agent,
            .more = &.{
                .{ .pid = 701, .parent = 10, .started = 7000, .unit = "verde-agent-444-0a1b2c3d.scope" },
                .{ .pid = 702, .parent = 10, .started = 7000, .unit = "verde-agent-444-0a1b2c3d.scope", .environ = NAMES },
                // Of another Verde around this one or beside it, and of an older version.
                .{ .pid = 703, .parent = 10, .started = 7000, .unit = "verde-agent-444-99999999.scope", .environ = OTHER ++ RUN ++ NAMES },
                .{ .pid = 704, .parent = 10, .started = 7000, .unit = "verde-agent-444.scope", .environ = agent_origin.ENV_NAME ++ "=1\x00" ++ RUN ++ NAMES },
                // The app, started from such an agent's shell, and what the person starts there.
                .{ .pid = 710, .parent = 10, .started = 7100, .unit = "verde-agent-444-0a1b2c3d.scope", .environ = HERE ++ RUN, .passes_on = true, .app = true },
                .{ .pid = 711, .parent = 710, .started = 7101, .unit = "verde-agent-444-0a1b2c3d.scope" },
                .{ .pid = 720, .parent = 10, .started = 7200, .unit = "run-r1.scope", .environ = HERE ++ RUN },
            },
        };
        // And without any, by their marks.
        const unscoped: Computer = .{
            .by_agent = by_agent,
            .more = &.{
                .{ .pid = 701, .parent = 1, .started = 7000, .environ = HERE ++ RUN },
                .{ .pid = 702, .parent = 1, .started = 7000, .environ = HERE ++ RUN ++ NAMES },
                .{ .pid = 703, .parent = 1, .started = 7000, .environ = OTHER ++ RUN ++ NAMES },
                .{ .pid = 704, .parent = 1, .started = 7000, .environ = agent_origin.ENV_NAME ++ "=1\x00" ++ RUN ++ NAMES },
                // It has no number of a run, so it may be a command of Codex's from now.
                .{ .pid = 705, .parent = 1, .started = 7000, .environ = HERE ++ NAMES },
                // The daemon's own, with what the daemon has from whoever started it.
                .{ .pid = 706, .parent = 100, .started = 7000, .environ = HERE ++ RUN },
            },
        };
        for ([_]Computer{ computer, unscoped }) |on| {
            errdefer std.debug.print("scopes: {}, the daemon by an agent: {}\n", .{ on.scopes, by_agent });
            for ([_]u32{ 701, 702 }) |pid| {
                const found = try (try on.look(arena, pid)).copy(arena);
                try testing.expectEqualDeep(SUPERVISED, found.caller);
                try testing.expect(found.earlier);
            }
            for ([_]u32{ 703, 704 }) |pid| {
                const found = try on.look(arena, pid);
                try testing.expectEqualDeep(as_before, found.caller);
                try testing.expect(!found.earlier);
                try testing.expectEqualDeep(Caller{ .agent = full }, join(found, .{ .conversation = .{ .chat = full } }).caller);
            }
        }
        const command = try unscoped.look(arena, 705);
        try testing.expectEqualDeep(SUPERVISED, command.caller);
        try testing.expect(!command.earlier);
        try testing.expectEqual(as_before, unscoped.ask(706));
        try testing.expect(!(try unscoped.look(arena, 706)).earlier);

        // The app is known, without a key, and nothing the person starts there
        // gets less through it.
        try testing.expectEqualDeep(SUPERVISED, computer.ask(711));
        for ([_]u32{ 710, 720 }) |pid| {
            if (pid == 720) computer.more = &.{
                .{ .pid = 720, .parent = 10, .started = 7200, .unit = "run-r1.scope", .environ = HERE ++ RUN, .passes_on = true, .app = true },
                .{ .pid = 721, .parent = 720, .started = 7201, .unit = "run-r1.scope" },
            };
            computer.listener = pid;
            try testing.expect(computer.hello(pid).?.key == null);
            try testing.expectEqual(Caller.app, computer.sends(pid, ""));
            const found = try computer.look(arena, pid + 1);
            try testing.expectEqualDeep(as_before, found.caller);
            try testing.expect(!found.earlier);
        }
    }
}

test "a command of Codex's is known by the child of the app-server it comes from" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const SCOPE = "verde-agent-500.scope";
    var computer: Computer = .{
        .scopes = true,
        .codex = 501,
        .starts = &.{ .{ 500, .all_chats }, .{ 600, .opencode_service } },
        .more = &.{
            // A launcher, and Codex below it.
            .{ .pid = 500, .parent = 100, .started = 5000, .unit = SCOPE },
            .{ .pid = 501, .parent = 500, .started = 5001, .unit = SCOPE },
            .{ .pid = 510, .parent = 501, .started = 5100, .unit = SCOPE },
            .{ .pid = 511, .parent = 510, .started = 5110, .unit = SCOPE },
            .{ .pid = 512, .parent = 511, .started = 5120, .unit = SCOPE },
            .{ .pid = 520, .parent = 10, .started = 5200, .unit = SCOPE },
            .{ .pid = 521, .parent = 520, .started = 5210, .unit = SCOPE },
            .{ .pid = 610, .parent = 10, .started = 6100, .unit = "verde-agent-600.scope" },
            .{ .pid = 710, .parent = 10, .started = 7100, .unit = "verde-agent-700.scope" },
        },
    };
    const command: @FieldType(Found, "codex") = .{ .command = .{ .pid = 510, .started = 5100 } };
    for ([_]struct { u32, @FieldType(Found, "codex") }{
        .{ 510, command },
        .{ 511, command },
        .{ 512, command },
        // Codex itself, and what started it.
        .{ 501, .no },
        .{ 500, .no },
        .{ 520, .{ .left_behind = .{ .pid = 520, .started = 5200 } } },
        .{ 521, .{ .left_behind = .{ .pid = 521, .started = 5210 } } },
        // Another service's, and one of a daemon before this one.
        .{ 610, .no },
        .{ 710, .no },
    }) |case| {
        errdefer std.debug.print("{d}\n", .{case[0]});
        const found = try computer.look(arena, case[0]);
        try testing.expectEqualDeep(SUPERVISED, found.caller);
        try testing.expectEqualDeep(case[1], found.codex);
    }
    // Its process isn't known.
    computer.codex = null;
    try testing.expectEqualDeep(@FieldType(Found, "codex").no, (try computer.look(arena, 511)).codex);
}

test "a conversation says whose a call through OpenCode's service is" {
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const full: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "full" };
    const low_run: agent_runs.Whose = .{ .run = agent_runs.idOf(&agent_runs.beginFor(low, .{ .supervised = true }).?) };
    const full_run: agent_runs.Whose = .{ .run = agent_runs.idOf(&agent_runs.beginFor(full, .{ .supervised = false }).?) };
    const from_low: Caller = .{ .agent = .{ .chat = low, .level = .supervised } };
    const from_full: Caller = .{ .agent = .{ .chat = full, .level = .full_access } };
    const DETACHED: Caller = .{ .unclear = .detached };
    const low_codex: Said.Conversation = .{ .chat = from_low.agent };
    const full_codex: Said.Conversation = .{ .chat = from_full.agent };
    const Case = struct { unit: ?[]const u8 = null, starts: []const struct { u32, agent_runs.Whose } = &.{}, environ: []const u8 = "", starter: Said.Conversation = .none, caller: Caller = SUPERVISED, own: Caller, most: access_level.Level = .full_access };
    for ([_]Case{
        // By the person, by Verde whichever chat needed it first, and by a
        // daemon before this one.
        .{ .unit = "app.scope", .own = .own_agent },
        .{ .unit = "verde-agent-500.scope", .starts = &.{ .{ 500, .opencode_service }, .{ 800, .opencode_service } }, .starter = low_codex, .own = .own_agent },
        .{ .starts = &.{.{ 800, .opencode_service }}, .own = .own_agent },
        .{ .unit = "verde-agent-500.scope", .own = DETACHED },
        .{ .unit = "verde-agent-500-0a1b2c3d.scope", .own = DETACHED },
        // By an agent from its shell: nobody gets more there than it has.
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, full_run }}, .own = from_full },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, low_run }}, .own = from_low, .most = .supervised },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .{ .run = null } }}, .own = SUPERVISED, .most = .supervised },
        .{ .unit = "verde-agent-500.scope", .environ = "VERDE_AGENT_ACCESS=supervised\x00", .own = SUPERVISED, .most = .supervised },
        // The same from a server of all chats, or from within Verde's service.
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .all_chats }}, .own = SUPERVISED, .most = .supervised },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .all_chats }}, .starter = low_codex, .own = from_low, .most = .supervised },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .all_chats }}, .starter = full_codex, .own = from_full },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .opencode_service }}, .own = SUPERVISED, .most = .supervised },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .opencode_service }}, .starter = full_codex, .own = from_full },
        .{ .unit = "verde-agent-500.scope", .starts = &.{.{ 500, .opencode_service }}, .starter = .own, .own = .own_agent },
        // Nothing shows who did.
        .{ .own = DETACHED, .caller = DETACHED },
    }) |case| {
        const computer: Computer = .{
            .scopes = case.unit != null,
            .service = 800,
            .starts = case.starts,
            .more = &.{
                .{ .pid = 800, .parent = 1, .started = 8000, .unit = case.unit, .cli = true, .environ = try std.mem.concat(arena, u8, &.{ "CODEX_THREAD_ID=c-1\x00OPENCODE_SESSION_ID=ses_0\x00", case.environ }) },
                // A helper of the service's that opens the shells.
                .{ .pid = 802, .parent = 800, .started = 8001, .unit = case.unit, .opens_shells = true, .environ = "CODEX_THREAD_ID=c-1\x00OPENCODE_SESSION_ID=ses_0\x00" },
                .{ .pid = 801, .parent = 802, .started = 8001, .unit = case.unit, .environ = "CODEX_THREAD_ID=c-1\x00OPENCODE_SESSION_ID=ses_1\x00" },
                .{ .pid = 803, .parent = 801, .started = 8002, .unit = case.unit },
                // A server that the shell started, and one beside the service.
                .{ .pid = 804, .parent = 803, .started = 8003, .unit = case.unit, .opens_shells = true },
                .{ .pid = 805, .parent = 804, .started = 8003, .unit = case.unit },
                .{ .pid = 812, .parent = 1, .started = 8001, .unit = "app.scope", .opens_shells = true },
                .{ .pid = 811, .parent = 812, .started = 8001, .unit = "app.scope", .environ = "OPENCODE_SESSION_ID=ses_1\x00" },
            },
        };
        const found = try computer.look(arena, 801);
        try testing.expectEqualDeep(case.caller, found.caller);
        // The service itself says whose its shells are.
        try testing.expect(!found.earlier and !found.left_by_shell);
        try testing.expectEqualDeep(case.own, join(found, .{ .starter = case.starter, .conversation = .own }).caller);
        try testing.expectEqualDeep(case.caller, join(found, .{ .starter = case.starter }).caller);
        try testing.expectEqualDeep(@as([]const []const u8, &.{"ses_1"}), found.conversations);
        try testing.expectEqualDeep(@as([]const []const u8, &.{ "c-1", "ses_0" }), found.started_from);
        for ([_]u32{ 800, 801, 802, 803, 805, 811 }, [_][]const u32{ &.{}, &.{801}, &.{}, &.{ 803, 801 }, &.{ 805, 804, 803, 801 }, &.{} }) |pid, shells|
            try testing.expectEqualDeep(shells, (try (try computer.look(arena, pid)).copy(arena)).shells);
        // The conversation that it was started from goes on in it.
        try testing.expectEqualDeep(@as([]const []const u8, &.{"ses_0"}), (try computer.look(arena, 802)).conversations);
        const others: Agent = .{ .chat = .{ .workspace_id = "w", .thread_id = "others" }, .level = .full_access };
        for ([_]Said{ .{ .starter = case.starter, .conversation = .{ .chat = others } }, .{ .starter = case.starter, .proven = others } }) |said| {
            const joined = join(found, said);
            try testing.expectEqualDeep(Caller{ .agent = .{ .chat = others.chat, .level = case.most } }, joined.caller);
            try testing.expect(case.most == .full_access or joined.by == .process);
        }
    }

    // What a conversation in Verde's service left running, and in another one
    // that was started from there.
    const rows = [_]Computer.Row{
        .{ .pid = 800, .parent = 1, .started = 8000, .unit = "verde-agent-500.scope" },
        .{ .pid = 900, .parent = 1, .started = 9000, .unit = "verde-agent-500.scope", .environ = "OPENCODE_SESSION_ID=ses_1\x00" },
    };
    for ([_][]const struct { u32, agent_runs.Whose }{ &.{ .{ 500, .opencode_service }, .{ 800, .opencode_service } }, &.{.{ 500, .opencode_service }} }, [_]?u32{ 800, null }) |starts, service| {
        const left = try (Computer{ .scopes = true, .service = 800, .starts = starts, .more = &rows }).look(arena, 900);
        try testing.expectEqualDeep(SUPERVISED, left.caller);
        try testing.expectEqual(service, left.service);
        try testing.expect(left.left_by_shell);
        try testing.expectEqualDeep(@as([]const []const u8, &.{"ses_1"}), left.conversations);
        try testing.expectEqual(Caller.own_agent, join(left, .{ .conversation = .own }).caller);
    }
    // The service of an earlier daemon is in its scope, or another one is there.
    for ([_][]const u8{ "verde-agent-500-0a1b2c3d.scope", "app.scope" }) |unit| {
        const left = try (Computer{ .scopes = true, .service = 800, .more = &.{
            .{ .pid = 800, .parent = 1, .started = 8000, .unit = unit },
            .{ .pid = 900, .parent = 1, .started = 9000, .unit = "verde-agent-500-0a1b2c3d.scope", .environ = "OPENCODE_SESSION_ID=ses_1\x00" },
        } }).look(arena, 900);
        const by_shell = unit[0] == 'v';
        try testing.expectEqualDeep(SUPERVISED, left.caller);
        try testing.expect(left.left_by_shell == by_shell and left.earlier == !by_shell);
        try testing.expectEqual(@as(?u32, if (by_shell) 800 else null), left.service);
        try testing.expectEqualDeep(if (by_shell) from_full else SUPERVISED, join(left, if (left.earlier) .{} else .{ .conversation = full_codex }).caller);
    }
}

test "what a request says never gives it more than its process does" {
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "t" };
    const other: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "other" };
    const L = access_level.Level;
    const agent = struct {
        fn of(whose: ?chat_keys.Chat, level: L) Caller {
            return .{ .agent = .{ .chat = whose, .level = level } };
        }
    }.of;
    const PASSED: Caller = .{ .unclear = .passed_on };
    const DETACHED: Caller = .{ .unclear = .detached };
    const proven_full: Said = .{ .marked = true, .proven = .{ .chat = other, .level = .full_access } };
    const proven_low: Said = .{ .marked = true, .proven = .{ .chat = other, .level = .supervised } };
    const Case = struct { Caller, Said, Caller };
    for ([_]Case{
        // The chat stays, with the lower level of the two.
        .{ agent(chat, .supervised), proven_full, agent(chat, .supervised) },
        .{ agent(chat, .full_access), proven_low, agent(chat, .supervised) },
        .{ agent(chat, .full_access), proven_full, agent(chat, .full_access) },
        .{ agent(chat, .full_access), .{ .marked = true }, agent(chat, .full_access) },
        .{ agent(chat, .full_access), .{ .marked = true, .lowers = true }, agent(chat, .supervised) },
        .{ agent(chat, .full_access), .{ .marked = true, .bad_key = true }, agent(chat, .supervised) },
        .{ agent(chat, .supervised), .{ .conversation = .own }, agent(chat, .supervised) },
        // Where the process serves several, a key or a conversation says whose.
        .{ agent(null, .supervised), proven_full, agent(other, .full_access) },
        .{ agent(null, .supervised), .{ .conversation = .{ .chat = .{ .chat = other, .level = .full_access } } }, agent(other, .full_access) },
        .{ agent(null, .supervised), .{ .conversation = .{ .chat = .{ .chat = null, .level = .full_access } } }, agent(null, .supervised) },
        .{ agent(null, .supervised), .{ .lowers = true, .conversation = .{ .chat = .{ .chat = other, .level = .full_access } } }, agent(other, .supervised) },
        .{ agent(null, .supervised), .{ .marked = true }, agent(null, .supervised) },
        .{ agent(null, .supervised), .{ .conversation = .own }, agent(null, .supervised) },
        .{ agent(null, .supervised), .{ .conversation = .no_answer }, .{ .unclear = .unconfirmed } },
        // A person's own.
        .{ .own_agent, .{ .marked = true }, .own_agent },
        .{ .own_agent, .{ .marked = true, .lowers = true }, PASSED },
        .{ .own_agent, .{ .marked = true, .bad_key = true }, PASSED },
        .{ .own_agent, .{ .conversation = .{ .chat = .{ .chat = other, .level = .supervised } } }, agent(other, .supervised) },
        .{ .own_agent, .{ .conversation = .own }, .own_agent },
        .{ .program, .{}, .program },
        .{ .program, .{ .marked = true }, PASSED },
        .{ .program, proven_low, agent(other, .supervised) },
        // Nothing said makes it clearer, but for a key.
        .{ DETACHED, .{}, DETACHED },
        .{ DETACHED, .{ .marked = true }, DETACHED },
        .{ DETACHED, .{ .conversation = .own }, DETACHED },
        .{ .{ .unclear = .gone }, .{ .marked = true, .lowers = true }, .{ .unclear = .gone } },
        .{ DETACHED, proven_full, agent(other, .full_access) },
    }) |case| {
        const joined = join(.{ .caller = case[0] }, case[1]);
        try testing.expectEqualDeep(case[2], joined.caller);
        try testing.expect(!joined.caller.isPersonHere() and !joined.caller.mayAnswerConnectionCard() and !joined.caller.mayAllowRestOfTurn());
    }
    // A tool call brings no marks of anybody else's.
    try testing.expectEqualDeep(Caller.program, join(.{ .caller = .program, .over_network = true }, .{ .marked = true }).caller);
}

test "whatever goes wrong is unclear" {
    var chain: [MAX_DEPTH + 1]Computer.Row = undefined;
    for (&chain, 0..) |*row, index| row.* = .{ .pid = @intCast(700 + index), .parent = @intCast(if (index == 0) 20 else 699 + index), .started = 7000 };
    const deep: Computer = .{ .more = &chain };
    try testing.expectEqual(Caller.program, deep.ask(700));
    try testing.expectEqual(Caller{ .unclear = .too_deep }, deep.ask(700 + MAX_DEPTH));
    try testing.expectEqual(Caller{ .unclear = .no_answer }, deep.ask(null));
    for ([_]u32{ 700, 20 }) |pid| try testing.expectEqual(Caller{ .unclear = .unreadable }, (Computer{ .more = &chain, .hidden = pid }).ask(700));
    try testing.expectEqual(Caller{ .unclear = .other_system }, deep.ask(0));
    try testing.expectEqual(Caller{ .unclear = .own_daemon }, deep.ask(Computer.DAEMON));
    try testing.expectEqual(Caller{ .unclear = .gone }, deep.ask(8000));
    try testing.expectEqual(Caller{ .unclear = .gone }, (Computer{ .more = &chain, .still = false }).ask(700));
    // A younger parent only has the number, and one that is missing ended.
    const reused: Computer = .{ .more = &.{
        .{ .pid = 801, .parent = 802, .started = 8000 },
        .{ .pid = 802, .parent = 20, .started = 8001 },
        .{ .pid = 803, .parent = 804, .started = 8000 },
    } };
    for ([_]u32{ 801, 803 }) |pid| try testing.expectEqual(Caller{ .unclear = .gone }, reused.ask(pid));
    try testing.expectEqual(Caller{ .unclear = .no_request }, current());
}

test "where others' processes can't be seen the way ends below them" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const low_run = agent_runs.idOf(&agent_runs.beginFor(low, .{ .supervised = true }).?);
    const by_low: Caller = .{ .agent = .{ .chat = low, .level = .supervised } };
    // They are missing, or say nothing.
    for ([_]peer_process.Answer{ .ended, .unknown }) |others_are| for ([_]bool{ true, false }) |scopes| {
        errdefer std.debug.print("{any}, scopes: {}\n", .{ others_are, scopes });
        desktop_app.forgetForTest();
        var computer: Computer = .{
            .scopes = scopes,
            .others = &.{ 1, 30, 750 },
            .others_are = others_are,
            .starts = &.{.{ 710, .{ .run = low_run } }},
            .more = &.{
                .{ .pid = 30, .parent = 1, .started = 30 },
                // From a terminal, over SSH, and the gateway.
                .{ .pid = 700, .parent = 20, .started = 7000, .unit = if (scopes) "app-terminal.scope" else null },
                .{ .pid = 701, .parent = 700, .started = 7001, .unit = if (scopes) "app-terminal.scope" else null },
                .{ .pid = 702, .parent = 30, .started = 7002, .unit = if (scopes) "session-3.scope" else null },
                .{ .pid = 703, .parent = 10, .started = 7003, .unit = if (scopes) "verde-web.service" else null, .passes_on = true },
                // An agent, what it left running, and one with a parent that is hidden.
                .{ .pid = 710, .parent = 100, .started = 7100, .unit = if (scopes) "verde-agent-710.scope" else null },
                .{ .pid = 711, .parent = 710, .started = 7101, .unit = if (scopes) "verde-agent-710.scope" else null },
                .{ .pid = 712, .parent = 10, .started = 7102, .unit = if (scopes) "verde-agent-710.scope" else null },
                .{ .pid = 750, .parent = 710, .started = 7103 },
                .{ .pid = 713, .parent = 750, .started = 7104, .unit = if (scopes) "verde-agent-710.scope" else null },
            },
        };
        const by_person: Caller = if (scopes) .program else .{ .unclear = .detached };
        for ([_]u32{ 700, 701, 702 }) |pid| try testing.expectEqual(by_person, computer.ask(pid));
        for ([_]u32{ 90, 703 }) |pid| try testing.expectEqual(Caller{ .unclear = .not_registered }, computer.ask(pid));
        // The app shows itself as before, also one from after the daemon.
        try testing.expect(computer.hello(90).?.key != null);
        for ([_]u32{ 710, 711 }) |pid| try testing.expectEqualDeep(by_low, (try computer.look(arena, pid)).caller);
        for ([_]u32{ 712, 713 }) |pid| try testing.expectEqualDeep(if (scopes) by_low else Caller{ .unclear = .detached }, (try computer.look(arena, pid)).caller);
        // Only the caller itself can have ended, or not be seen itself.
        try testing.expectEqual(Caller{ .unclear = .gone }, computer.ask(8000));
        try testing.expect(outOfSight(computer.ask(750)));
        computer.still = false;
        try testing.expectEqual(Caller{ .unclear = .gone }, computer.ask(701));
    };
}

test "where the system says nothing about processes nobody is known by one" {
    if (comptime peer_process.supported) return error.SkipZigTest;
    const envelope: std.json.Value = .{ .object = .empty };
    // Without a request of its own there is nobody to ask about either.
    try testing.expectEqual(Caller{ .unclear = .no_request }, current());
    for ([_]?u32{ null, 1, peer_process.ownId() }) |pid| {
        begin(.{ .pid = pid });
        defer end();
        hearApp(envelope);
        try testing.expectEqual(Caller{ .unclear = .no_answer }, current());
        // What the request says of itself still counts, and nothing is hidden.
        try testing.expect(!shownByProcess() and !provesChat() and !isOutOfSight() and !hasEnded() and !isAgentsApp());
        try testing.expect(!current().isPersonHere() and !current().mayAllowRestOfTurn());
        try testing.expect(hello(envelope, "") == null and !listensForCommands("") and !isBridge(peer_process.ownId()));
    }
}

test "a connection from this process, a child and one that is gone" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    defer end();
    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    var own = peer_process.ofConnection(pair[0]);
    defer own.close();
    begin(own);
    try testing.expectEqual(Caller{ .unclear = .own_daemon }, current());
    end();
    try testing.expectEqual(Caller{ .unclear = .no_request }, current());

    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const pid: u32 = @intCast(child.id.?);
    const started = peer_process.identify(pid).?.started;
    begin(.{ .pid = pid, .accepted = started });
    // Below the tests, which stand for the daemon.
    try testing.expectEqual(Caller{ .unclear = .detached }, current());
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    agent_runs.noteStart(pid, .person);
    begin(.{ .pid = pid, .accepted = started });
    try testing.expectEqual(Caller.program, current());
    begin(.{ .pid = pid, .accepted = started - 1 });
    try testing.expectEqual(Caller{ .unclear = .gone }, current());
    child.kill(testing.io);
    begin(.{ .pid = pid, .accepted = started });
    try testing.expectEqual(Caller{ .unclear = .gone }, current());
}

test "the app is known by its program file, and by the system's word for who listens" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const io = testing.io;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    desktop_app.forgetForTest();
    defer desktop_app.forgetForTest();
    defer end();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        // Another program under the app's name.
        try std.Io.Dir.cwd().copyFile("/bin/sh", tmp.dir, "verde-gui", io, .{});
        var named = try std.process.spawn(io, .{ .argv = &.{ "./verde-gui", "-c", "read x" }, .cwd = .{ .dir = tmp.dir }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer named.kill(io);
        agent_runs.noteStart(@intCast(named.id.?), .person);
        try testing.expect(!(System{}).isApp(@intCast(named.id.?)));
        begin(.{ .pid = @intCast(named.id.?), .accepted = std.math.maxInt(u64) });
        try testing.expectEqual(Caller.program, current());
        try testing.expect(hello(.{ .object = .empty }, "") == null);
    }

    // The tests' own program stands for the app: a child of theirs that listens.
    var address_buffer: [64]u8 = undefined;
    var random: [6]u8 = undefined;
    io.random(&random);
    const address = try std.fmt.bufPrintSentinel(&address_buffer, "/tmp/verde-hello-{x}", .{std.fmt.bytesToHex(random, .lower)}, 0);
    defer _ = std.c.unlink(address.ptr);
    var own_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const system: System = .{ .app = std.fs.path.basename(executable(peer_process.ownId(), &own_buffer).?) };
    var ready: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &ready));
    defer for (ready) |fd| {
        _ = std.c.close(fd);
    };
    const child = std.c.fork();
    if (child == 0) {
        var name: std.posix.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(name.path[0..address.len], address);
        const listener = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
        const failed = std.c.bind(listener, @ptrCast(&name), @sizeOf(std.posix.sockaddr.un)) != 0 or std.c.listen(listener, 8) != 0;
        _ = std.c.write(ready[1], if (failed) "0" else "1", 1);
        var none: [0]std.posix.pollfd = .{};
        while (true) _ = std.c.poll(&none, 0, -1);
    }
    try testing.expect(child > 0);
    const pid: u32 = @intCast(child);
    defer {
        _ = std.c.kill(child, .KILL);
        _ = std.c.waitpid(child, null, 0);
    }
    var said: [1]u8 = undefined;
    try testing.expectEqual(1, std.c.read(ready[0], &said, 1));
    try testing.expectEqualStrings("1", &said);

    var peer = peer_process.ofProcess(pid);
    defer peer.close();
    // Nothing shows who started it, then that the person did.
    beginOn(system, peer);
    try testing.expect(helloOn(system, .{ .object = .empty }, address) == null);
    agent_runs.noteStart(pid, .person);
    beginOn(system, peer);
    try testing.expectEqual(Caller{ .unclear = .not_registered }, current());
    try testing.expect(helloOn(system, .{ .object = .empty }, "/tmp/verde-nobody-listens") == null);
    const key = helloOn(system, .{ .object = .empty }, address).?.key.?;
    beginOn(system, peer);
    try testing.expectEqual(Caller.app, current());
    var buffer: [256]u8 = undefined;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, try std.fmt.bufPrint(&buffer, "{{\"app\":{{\"key\":\"{s}\",\"by_hand\":true}}}}", .{&key}), .{});
    defer parsed.deinit();
    hearApp(parsed.value);
    try testing.expectEqual(Caller.person, current());
}

test "what an agent of a chat starts is known by its process" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer end();
    const platform_process = @import("../platform/process.zig");
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "t" };
    for ([_]access_level.Level{ .supervised, .full_access }) |level| {
        agent_runs.current = agent_runs.beginFor(chat, .{ .supervised = level == .supervised });
        defer agent_runs.current = null;
        for ([_]bool{ false, true }, [_]bool{ false, true }) |shared, typed| {
            var agent = try platform_process.spawn(testing.allocator, testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "sleep 60 & echo $!; wait" },
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
                .scope = .agent,
                .for_all_chats = shared,
                .typed_by_person = typed,
            });
            defer agent.kill(testing.io);
            var line: [16]u8 = undefined;
            const len = std.c.read(agent.child.stdout.?.handle, &line, line.len);
            const below = try std.fmt.parseInt(u32, std.mem.trimEnd(u8, line[0..@intCast(len)], "\n"), 10);
            for ([_]u32{ agent.processId().?, below }) |pid| {
                begin(.{ .pid = pid, .accepted = peer_process.identify(pid).?.started });
                try testing.expectEqualDeep(if (typed) Caller.program else Caller{ .agent = .{ .chat = chat, .level = level } }, current());
                try testing.expectEqual(!typed, currentRun() != null);
            }
        }
    }
}

test "a tool call is known by whoever holds the other end" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer end();
    const io = testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var command_buffer: [64]u8 = undefined;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", try std.fmt.bufPrint(&command_buffer, "exec 3<>/dev/tcp/127.0.0.1/{d}; sleep 60", .{port}) },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    agent_runs.noteStart(@intCast(child.id.?), .person);
    const stream = try listener.accept(io);
    defer stream.close(io);
    const client = stream.socket.address.getPort();

    var ticket = Ticket.forClient(client, port).?;
    // Only the daemon's own requests can bring one.
    begin(.{ .pid = @intCast(child.id.?), .accepted = std.math.maxInt(u64) });
    agent_runs.forgetAllForTest();
    Ticket.use(ticket.text());
    try testing.expect(!unsettled().?.over_network);
    begin(.{ .pid = peer_process.ownId(), .accepted = std.math.maxInt(u64) });
    Ticket.use("0123456789abcdef0123456789abcdef");
    try testing.expectEqual(Caller{ .unclear = .own_daemon }, current());
    Ticket.use(ticket.text());
    try testing.expectEqual(Caller.program, current());
    try testing.expect(unsettled().?.over_network);
    const number = ticket.number;
    ticket.end();
    begin(.{ .pid = peer_process.ownId(), .accepted = std.math.maxInt(u64) });
    Ticket.use(&number);
    try testing.expectEqual(Caller{ .unclear = .own_daemon }, current());

    // Nobody has that connection.
    var none = Ticket.forClient(1, port).?;
    defer none.end();
    Ticket.use(none.text());
    try testing.expectEqual(Caller{ .unclear = .network }, current());
}

/// A supervised chat at work, for the real processes below.
const Working = struct {
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "low" };
    const its_agent: Caller = .{ .agent = .{ .chat = chat, .level = .supervised } };

    fn start() agent_runs.Id {
        agent_runs.forgetAllForTest();
        return agent_runs.idOf(&agent_runs.beginFor(chat, .{ .supervised = true }).?);
    }
};

test "a program many shells down is still its agent's" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const run = Working.start();
    defer agent_runs.forgetAllForTest();
    defer end();
    for ([_]u32{ 10, 70 }) |depth| {
        errdefer std.debug.print("{d} shells down: {any}\n", .{ depth, current() });
        var number: [8]u8 = undefined;
        var agent = try std.process.spawn(testing.io, .{
            .argv = &.{ "/bin/bash", "-c", "f() { if [ $1 = 0 ]; then echo $BASHPID; exec sleep 60; fi; ( f $(($1 - 1)); true ); }; f $1; true", "x", try std.fmt.bufPrint(&number, "{d}", .{depth}) },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer agent.kill(testing.io);
        agent_runs.noteStart(@intCast(agent.id.?), .{ .run = run });
        var line: [16]u8 = undefined;
        const len = std.c.read(agent.stdout.?.handle, &line, line.len);
        const deepest = try std.fmt.parseInt(u32, std.mem.trimEnd(u8, line[0..@intCast(len)], "\n"), 10);
        defer _ = std.c.kill(@intCast(deepest), .KILL);
        begin(.{ .pid = deepest, .accepted = std.math.maxInt(u64) });
        try testing.expectEqualDeep(Working.its_agent, current());
    }
}

test "a tool call whose sender only listens by now is still its agent's" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const run = Working.start();
    defer agent_runs.forgetAllForTest();
    defer end();
    const io = testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    for ([_]bool{ false, true }) |only_listens| {
        errdefer std.debug.print("only listens: {}: {any}\n", .{ only_listens, current() });
        const child = std.c.fork();
        if (child == 0) {
            const socket = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
            const to: std.posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
            _ = std.c.connect(socket, @ptrCast(&to), @sizeOf(std.posix.sockaddr.in));
            _ = std.c.write(socket, "x", 1);
            if (only_listens) _ = std.c.shutdown(socket, 1);
            var none: [0]std.posix.pollfd = .{};
            while (true) _ = std.c.poll(&none, 0, -1);
        }
        defer {
            _ = std.c.kill(child, .KILL);
            _ = std.c.waitpid(child, null, 0);
        }
        agent_runs.noteStart(@intCast(child), .{ .run = run });
        const stream = try listener.accept(io);
        defer stream.close(io);
        try io.sleep(.fromMilliseconds(200), .awake);
        var ticket = Ticket.forClient(stream.socket.address.getPort(), port).?;
        defer ticket.end();
        begin(.{ .pid = peer_process.ownId(), .accepted = std.math.maxInt(u64) });
        Ticket.use(ticket.text());
        try testing.expectEqualDeep(Working.its_agent, current());
    }
}

test "one that has ended before its request is read counts as an unknown agent" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const ipc = @import("../platform/ipc.zig");
    const run = Working.start();
    defer agent_runs.forgetAllForTest();
    const Server = struct {
        var stopping: std.atomic.Value(bool) = .init(false);
        var answered: std.atomic.Value(u32) = .init(0);
        var who: Caller = .person;
        var out_of_sight = false;

        fn shouldStop(_: *anyopaque) bool {
            return stopping.load(.acquire);
        }
        fn peer(_: *anyopaque, from: peer_process.Peer) void {
            begin(from);
        }
        fn handle(_: *anyopaque, request: []u8) anyerror![]u8 {
            defer std.heap.page_allocator.free(request);
            who = current();
            out_of_sight = isOutOfSight();
            _ = answered.fetchAdd(1, .release);
            return std.heap.page_allocator.dupe(u8, "ok");
        }
        fn main(path: []const u8) void {
            var nothing: u8 = 0;
            ipc.serve(std.heap.page_allocator, path, .{ .context = &nothing, .should_stop = shouldStop, .handle_request = handle, .on_peer = peer }, .{}) catch |err| std.debug.print("no server: {t}\n", .{err});
        }
    };
    var random: [6]u8 = undefined;
    testing.io.random(&random);
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/verde-ended-{x}", .{std.fmt.bytesToHex(random, .lower)});
    var name: std.posix.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(name.path[0..path.len], path);
    const thread = try std.Thread.spawn(.{}, Server.main, .{path});
    defer thread.join();
    defer {
        Server.stopping.store(true, .release);
        ipc.wake(testing.allocator, path, .{});
    }
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    // One connection that says nothing for each thread that answers.
    var silent: [ipc.TRANSPORT_WORKER_COUNT]std.c.fd_t = undefined;
    for (&silent) |*socket| {
        socket.* = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
        try testing.expectEqual(0, std.c.connect(socket.*, @ptrCast(&name), @sizeOf(std.posix.sockaddr.un)));
    }
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    var go: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &go));
    defer for (go) |fd| {
        _ = std.c.close(fd);
    };
    const child = std.c.fork();
    if (child == 0) {
        var byte: [1]u8 = undefined;
        _ = std.c.read(go[1], &byte, 1);
        const socket = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
        _ = std.c.connect(socket, @ptrCast(&name), @sizeOf(std.posix.sockaddr.un));
        _ = std.c.write(socket, "{\"id\":1}\n", 9);
        std.c._exit(0);
    }
    agent_runs.noteStart(@intCast(child), .{ .run = run });
    _ = std.c.write(go[0], "g", 1);
    _ = std.c.waitpid(child, null, 0);
    for (silent) |socket| _ = std.c.close(socket);
    for (0..100) |_| {
        if (Server.answered.load(.acquire) > 0) break;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    try testing.expectEqual(1, Server.answered.load(.acquire));
    errdefer std.debug.print("ended: {any}\n", .{Server.who});
    try testing.expect(Server.out_of_sight);
}

test "the app stays the app when an update has replaced its file, and only then" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const io = testing.io;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const folder = std.fs.path.dirname(executable(peer_process.ownId(), &buffer).?).?;
    const files = std.Io.Dir.cwd();
    for ([_]struct { []const u8, bool, bool }{
        .{ "verde-other", false, false },
        .{ "verde-gui", false, true },
        .{ "verde-gui", true, true },
        // That is its name, and the file is still there or not.
        .{ "verde-gui (deleted)", false, false },
        .{ "verde-gui (deleted)", true, false },
    }) |case| {
        const name, const replaced, const is_app = case;
        var file_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buffer, "{s}/{s}", .{ folder, name });
        try files.copyFile("/bin/bash", files, file, io, .{});
        defer files.deleteFile(io, file) catch {};
        var program = try std.process.spawn(io, .{ .argv = &.{ file, "-c", "read x" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer program.kill(io);
        if (replaced) {
            try files.deleteFile(io, file);
            try files.writeFile(io, .{ .sub_path = file, .data = "the next version" });
        }
        errdefer std.debug.print("\"{s}\", replaced: {}\n", .{ name, replaced });
        try testing.expectEqual(is_app, (System{}).isApp(@intCast(program.id.?)));
    }
}

test "a request doesn't wait for the file of OpenCode's service" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "opencode");
    const pipe = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ folder, "opencode/service.json" }), 0);
    try testing.expectEqual(0, c.mkfifo(pipe.ptr, 0o600));
    const before = if (std.c.getenv("XDG_STATE_HOME")) |value| try arena.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0) else null;
    _ = c.setenv("XDG_STATE_HOME", (try arena.dupeSentinel(u8, folder, 0)).ptr, 1);
    defer _ = if (before) |value| c.setenv("XDG_STATE_HOME", value.ptr, 1) else c.unsetenv("XDG_STATE_HOME");
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(testing.io);
    const Asks = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn main(pid: u32) void {
            begin(.{ .pid = pid, .accepted = std.math.maxInt(u64) });
            end();
            done.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Asks.main, .{@as(u32, @intCast(child.id.?))});
    defer thread.join();
    for (0..100) |_| {
        if (Asks.done.load(.acquire)) return;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    // Lets it go on.
    const fd = std.c.open(pipe.ptr, .{ .ACCMODE = .RDWR });
    _ = std.c.write(fd, "{}", 2);
    _ = std.c.close(fd);
    return error.TestWaited;
}

/// A program that has called over the network address and waits. `hides`: it
/// doesn't let its open files be seen.
const Calling = struct {
    pid: u32,
    stream: std.Io.net.Stream,

    fn start(listener: *std.Io.net.Server, hides: bool) !Calling {
        const port = listener.socket.address.getPort();
        const child = std.c.fork();
        if (child == 0) {
            if (hides) _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
            const socket = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
            const to: std.posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
            _ = std.c.connect(socket, @ptrCast(&to), @sizeOf(std.posix.sockaddr.in));
            var none: [0]std.posix.pollfd = .{};
            while (true) _ = std.c.poll(&none, 0, -1);
        }
        return .{ .pid = @intCast(child), .stream = try listener.accept(testing.io) };
    }
    fn stop(self: Calling) void {
        self.stream.close(testing.io);
        _ = std.c.kill(@intCast(self.pid), .KILL);
        _ = std.c.waitpid(@intCast(self.pid), null, 0);
    }
    fn ask(self: Calling, port: u16) !Caller {
        var ticket = Ticket.forClient(self.stream.socket.address.getPort(), port).?;
        defer ticket.end();
        begin(.{ .pid = peer_process.ownId(), .accepted = std.math.maxInt(u64) });
        Ticket.use(ticket.text());
        return current();
    }
};

test "a supervised agent's program that doesn't let itself be looked at counts as an unknown agent" {
    // Root sees everything, and where agents have scopes a process of the test has none.
    if (comptime !peer_process.supported) return error.SkipZigTest;
    if (std.c.geteuid() == 0 or own_scope.childrenGetScopes()) return error.SkipZigTest;
    defer agent_runs.forgetAllForTest();
    defer end();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const calling: Calling = try .start(&listener, true);
    defer calling.stop();
    for ([_]?bool{ null, false, true }) |supervised| {
        agent_runs.forgetAllForTest();
        if (supervised) |low| agent_runs.noteStart(calling.pid, .{ .run = agent_runs.idOf(&agent_runs.beginFor(Working.chat, .{ .supervised = low }).?) });
        errdefer std.debug.print("supervised: {any}: {any}\n", .{ supervised, current() });
        try testing.expectEqualDeep(Caller{ .unclear = if (supervised orelse false) .hidden else .network }, try calling.ask(listener.socket.address.getPort()));
        try testing.expectEqual(supervised orelse false, isOutOfSight());
        try testing.expectEqual(supervised != null, unsettled().?.agent_hides);
    }
}

test "without a free file handle nobody becomes somebody else" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    agent_runs.forgetAllForTest();
    defer agent_runs.forgetAllForTest();
    defer end();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const port = listener.socket.address.getPort();
    const calling: Calling = try .start(&listener, false);
    defer calling.stop();
    const peer: peer_process.Peer = .{ .pid = calling.pid, .accepted = std.math.maxInt(u64) };
    const LACKS: Caller = .{ .unclear = .unreadable };
    const usual = try std.posix.getrlimit(.NOFILE);
    defer std.posix.setrlimit(.NOFILE, usual) catch {};
    for ([_]bool{ false, true }) |of_agent| {
        if (of_agent) agent_runs.noteStart(calling.pid, .{ .run = agent_runs.idOf(&agent_runs.beginFor(Working.chat, .{ .supervised = true }).?) });
        begin(peer);
        // The strings of an answer live as long as its request.
        const known: Caller = if (of_agent) Working.its_agent else current();
        for (0..6) |free| {
            const next = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
            _ = std.c.close(next);
            try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(@as(usize, @intCast(next)) + free), .max = usual.max });
            defer std.posix.setrlimit(.NOFILE, usual) catch {};
            for ([_]bool{ false, true }) |by_tool| {
                errdefer std.debug.print("of an agent: {}, by a tool: {}, {d} free: {any}\n", .{ of_agent, by_tool, free, current() });
                if (by_tool) _ = try calling.ask(port) else begin(peer);
                if (free == 0) try testing.expect(isOutOfSight());
                if (!std.meta.eql(current(), LACKS)) try testing.expectEqualDeep(known, current());
            }
        }
    }
}

test "behind a tool call with a key nobody is looked for until somebody asks" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const run = Working.start();
    defer agent_runs.forgetAllForTest();
    defer end();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const calling: Calling = try .start(&listener, false);
    defer calling.stop();
    agent_runs.noteStart(calling.pid, .{ .run = run });
    var ticket = Ticket.forKeyed(calling.stream.socket.address.getPort(), listener.socket.address.getPort()).?;
    defer ticket.end();
    begin(.{ .pid = peer_process.ownId(), .accepted = std.math.maxInt(u64) });
    Ticket.use(ticket.text());
    try testing.expectEqual(Caller{ .unclear = .own_daemon }, current());
    const shown: Agent = .{ .chat = .{ .workspace_id = "w", .thread_id = "other" }, .level = .full_access };
    settle(.{ .proven = shown });
    try testing.expectEqualDeep(Caller{ .agent = shown }, current());
    try testing.expectEqualDeep(Working.its_agent, shownAlone().caller);
    // That changes nothing for the request itself, and holds from then on.
    try testing.expectEqualDeep(Caller{ .agent = shown }, current());
    try testing.expectEqualDeep(Working.its_agent, shownAlone().caller);
}
