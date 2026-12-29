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
//! There is no error and no optional here, so nothing can be caught or unwrapped
//! into "the person": whatever goes wrong ends in `unclear`. Ask one of the four
//! functions of `Caller`. Whoever has to switch lists every case.
//!
//! Linux only so far; elsewhere every caller is `unclear`. The desktop app and
//! the gateway don't identify themselves yet, so `app`, `device` and `person`
//! never come out.

const std = @import("std");
const builtin = @import("builtin");
const access_level = @import("access_level.zig");
const chat_keys = @import("chat_keys.zig");
const agent_origin = @import("../platform/agent_origin.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const own_scope = @import("../platform/own_scope.zig");
const peer_process = @import("../platform/peer_process.zig");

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

const Found = struct {
    caller: Caller,
    run: ?agent_runs.Id = null,

    fn unclear(why: Why) Found {
        return .{ .caller = .{ .unclear = why } };
    }
};

threadlocal var answering: ?struct { found: Found, memory: std.heap.ArenaAllocator } = null;

pub const Why = enum {
    /// It ended before it could be looked at.
    gone,
    /// The system didn't say, or can't on this computer.
    no_answer,
    /// Nothing shows whose it is any more: what started it has ended.
    detached,
    /// It is outside the part of the system that the daemon can see.
    other_system,
    /// The daemon itself, on somebody's behalf.
    own_daemon,
    /// It came over the network address, and nobody was found behind it.
    network,
    /// Verde's app or gateway, which don't identify themselves yet.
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
/// next. Every connection brings one request. Pair with `end`.
pub fn begin(peer: peer_process.Peer) void {
    end();
    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const found = if (comptime peer_process.supported)
        find(System{}, memory.allocator(), peer) catch Found.unclear(.no_answer)
    else
        Found.unclear(.no_answer);
    answering = .{ .found = found, .memory = memory };
}

pub fn end() void {
    if (answering) |request| request.memory.deinit();
    answering = null;
}

/// Deeper than any chain of programs a person or an agent starts.
const MAX_DEPTH = 64;
const UNIT_BYTES = 4096;

/// What the operating system says. Tests put a made-up one in its place.
const System = struct {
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
    fn passesOn(_: System, pid: u32) bool {
        return isAppOrGateway(pid);
    }
    fn whoseIs(_: System, process: Process) ?agent_runs.Whose {
        return agent_runs.whoseIs(process);
    }
    /// By the number in the name of a scope.
    fn whoseWas(_: System, pid: u32) ?agent_runs.Whose {
        return agent_runs.whoseWas(pid);
    }
    fn givesScopes(_: System) bool {
        return own_scope.childrenGetScopes();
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
    for (0..3) |_| {
        var way: Way = .{};
        climb(system, pid, &way) catch |err| switch (err) {
            error.Moved => continue,
            error.Ended => return .unclear(.gone),
            error.NoAnswer => return .unclear(.no_answer),
        };
        const found = try judge(system, arena, &way);
        // Whoever has the number by now need not be who connected.
        return if (system.isStill(peer, way.steps[0].started)) found else .unclear(.gone);
    }
    return .unclear(.gone);
}

fn climb(system: anytype, first: u32, way: *Way) error{ Moved, Ended, NoAnswer }!void {
    var pid = first;
    while (pid != 0) {
        if (pid == system.ownId()) {
            way.to_daemon = true;
            return;
        }
        const stat = switch (system.stat(pid)) {
            .stat => |stat| stat,
            .ended => return if (way.len == 0) error.Ended else error.Moved,
            .unknown => return error.NoAnswer,
        };
        // Its number is used again: a parent is never younger.
        if (way.len > 0 and stat.started > way.steps[way.len - 1].started) return error.Moved;
        if (way.len == MAX_DEPTH) return error.NoAnswer;
        way.steps[way.len] = .{ .pid = pid, .started = stat.started };
        way.len += 1;
        if (system.isAgentCli(pid)) way.past_agent_cli = true;
        way.whose = system.whoseIs(way.steps[way.len - 1]);
        if (way.whose != null) return;
        pid = stat.parent;
    }
}

fn judge(system: anytype, arena: std.mem.Allocator, way: *const Way) error{OutOfMemory}!Found {
    const caller = way.steps[0];
    if (system.passesOn(caller.pid)) return .unclear(.not_registered);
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
                // Of a daemon before this one, or of another one.
                return if (scope.kind == .agent and !system.startedByAgent()) UNKNOWN_AGENT else .unclear(.detached);
            },
            // `verde lease run` takes a command out of its agent's scope.
            .build, .daemon => return .unclear(.detached),
        };
        if (system.givesScopes()) return outsideVerde(way);
    };
    return if (startedElsewhere(system, way)) outsideVerde(way) else .unclear(.detached);
}

const UNKNOWN_AGENT: Found = .{ .caller = .{ .agent = .{ .chat = null, .level = .supervised } } };

fn ofStart(arena: std.mem.Allocator, whose: agent_runs.Whose, way: *const Way) error{OutOfMemory}!Found {
    const id = switch (whose) {
        .person => return outsideVerde(way),
        .all_chats => return UNKNOWN_AGENT,
        .run => |id| id orelse return UNKNOWN_AGENT,
    };
    const known = (try agent_runs.ofId(arena, id)) orelse return UNKNOWN_AGENT;
    return .{ .run = id, .caller = .{ .agent = .{
        .chat = known.chat,
        .level = if (known.run.supervised or known.chat == null) .supervised else .full_access,
    } } };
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
fn startedElsewhere(system: anytype, way: *const Way) bool {
    var above: Way = .{};
    const me = system.ownId();
    const daemon = switch (system.stat(me)) {
        .stat => |stat| stat,
        .ended, .unknown => return false,
    };
    if (daemon.parent != 0) climb(system, daemon.parent, &above) catch return false;
    for (way.all()) |step| {
        if (step.pid == 1) return false;
        for (above.all()) |ancestor| if (ancestor.pid == step.pid) return false;
        if (step.started < daemon.started) return true;
    }
    return true;
}

/// By the file it runs and not by its name: the ones beside the daemon's own.
fn isAppOrGateway(pid: u32) bool {
    if (comptime !peer_process.supported) return false;
    var own_buffer: [std.posix.PATH_MAX]u8 = undefined;
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    const own = executable(peer_process.ownId(), &own_buffer) orelse return false;
    const other = executable(pid, &buffer) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.dirname(own) orelse return false, std.fs.path.dirname(other) orelse return false)) return false;
    for ([_][]const u8{ "verde-gui", "verde-web", "verde-server" }) |name| if (std.mem.eql(u8, std.fs.path.basename(other), name)) return true;
    return false;
}

fn executable(pid: u32, buffer: []u8) ?[]const u8 {
    var path_buffer: [32]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const len = std.c.readlink(link.ptr, buffer.ptr, buffer.len);
    if (len <= 0) return null;
    const path = buffer[0..@intCast(len)];
    // An update has replaced the file since.
    const replaced = " (deleted)";
    return if (std.mem.endsWith(u8, path, replaced)) path[0 .. path.len - replaced.len] else path;
}

const testing = std.testing;

/// A made-up computer. The daemon is 100, started at 1000 by the app below the
/// user's systemd.
const Computer = struct {
    const Row = struct { pid: u32, parent: u32, started: u64, unit: ?[]const u8 = null, cli: bool = false, passes_on: bool = false };
    const DAEMON = 100;
    const DESKTOP = [_]Row{
        .{ .pid = 1, .parent = 0, .started = 0 },
        .{ .pid = 10, .parent = 1, .started = 10 },
        .{ .pid = 20, .parent = 10, .started = 20 },
        .{ .pid = 90, .parent = 10, .started = 900, .passes_on = true },
        .{ .pid = DAEMON, .parent = 90, .started = 1000, .unit = "verde-daemon-100.scope" },
    };

    rows: []const Row = &DESKTOP,
    more: []const Row,
    starts: []const struct { u32, agent_runs.Whose } = &.{},
    scopes: bool = false,
    by_agent: bool = false,
    still: bool = true,

    fn row(self: Computer, pid: u32) ?Row {
        for ([_][]const Row{ self.more, self.rows }) |rows| for (rows) |found| if (found.pid == pid) return found;
        return null;
    }
    fn ownId(_: Computer) u32 {
        return DAEMON;
    }
    fn stat(self: Computer, pid: u32) peer_process.Answer {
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
    fn whoseIs(self: Computer, process: Process) ?agent_runs.Whose {
        const found = self.row(process.pid) orelse return null;
        return if (found.started == process.started) self.whoseWas(process.pid) else null;
    }
    fn whoseWas(self: Computer, pid: u32) ?agent_runs.Whose {
        for (self.starts) |start| if (start[0] == pid) return start[1];
        return null;
    }
    fn givesScopes(self: Computer) bool {
        return self.scopes;
    }
    fn startedByAgent(self: Computer) bool {
        return self.by_agent;
    }

    fn ask(self: Computer, pid: ?u32) Caller {
        return (self.look(testing.failing_allocator, pid) catch unreachable).caller;
    }
    fn look(self: Computer, arena: std.mem.Allocator, pid: ?u32) !Found {
        return find(self, arena, .{ .pid = pid });
    }
};

const SUPERVISED = UNKNOWN_AGENT.caller;

test "only a click is the person, and only a phone with the right may stand in" {
    const chat: chat_keys.Chat = .{ .workspace_id = "w", .thread_id = "t" };
    const phone: Device = .{ .id = "d", .by_agent = false, .answers_cards = true, .is_phone = true, .limited = false };
    const Case = struct { who: Caller, person: bool = false, card: bool = false, rest: bool = false, level: access_level.Level = .full_access };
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
        .{ .who = .person, .person = true, .card = true, .rest = true },
        .{ .who = .{ .device = phone }, .card = true, .rest = true },
        .{ .who = .{ .device = not_allowed }, .rest = true },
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
        try testing.expectEqual(case.rest, case.who.mayAllowRestOfTurn());
        try testing.expectEqual(case.level, case.who.highestLevel());
    }
}

test "whoever asks lists every caller" {
    const source = @embedFile("caller_check.zig");
    const start = std.mem.indexOf(u8, source, "pub const Caller = union").?;
    const functions = source[start..std.mem.indexOfPos(u8, source, start, "\n};\n").?];
    try testing.expectEqual(4, std.mem.count(u8, functions, "switch (self)"));
    try testing.expect(std.mem.indexOf(u8, functions, "else" ++ " =>") == null);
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

test "whatever goes wrong is unclear" {
    var chain: [MAX_DEPTH + 1]Computer.Row = undefined;
    for (&chain, 0..) |*row, index| row.* = .{ .pid = @intCast(700 + index), .parent = @intCast(if (index == 0) 20 else 699 + index), .started = 7000 };
    const deep: Computer = .{ .more = &chain };
    try testing.expectEqual(Caller.program, deep.ask(700));
    try testing.expectEqual(Caller{ .unclear = .no_answer }, deep.ask(700 + MAX_DEPTH));
    try testing.expectEqual(Caller{ .unclear = .no_answer }, deep.ask(null));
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
