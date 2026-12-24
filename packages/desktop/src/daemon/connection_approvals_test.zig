//! Tests of `connection_approvals.zig` against a real SQLite file, a clock the
//! test moves, and a fake connection that only counts what it was told to send.

const std = @import("std");
const zqlite = @import("zqlite");
const approvals_mod = @import("connection_approvals.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const testing = std.testing;
const Approvals = approvals_mod.Approvals;
const Book = approvals_mod.Book;
const Chat = approvals_mod.Chat;
const State = approvals_mod.State;

const MINUTE_MS: i64 = 60_000;
const HOUR_MS: i64 = 60 * MINUTE_MS;
const START_MS: i64 = 1_800_000_000_000;

const WREN: Chat = .{ .workspace_id = "ws-1", .thread_id = "thread-wren" };
const OTHER: Chat = .{ .workspace_id = "ws-1", .thread_id = "thread-other" };

/// Words that must be gone once a request ended.
const PLANTED = [_][]const u8{ "PLANTEDsummary", "PLANTEDlabel", "PLANTEDaccount", "PLANTEDname", "PLANTEDbody" };

/// One daemon after another on the same store file.
const World = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,
    conn: zqlite.Conn,
    mutex: Mutex = .{},
    book: Book = .{},
    wall_ms: std.atomic.Value(i64) = .init(START_MS),
    mono_ms: std.atomic.Value(i64) = .init(5_000),
    draining: bool = false,
    chats: usize = 0,
    arena: std.heap.ArenaAllocator,

    fn init(self: *World) !void {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &buffer);
        const joined = try std.fs.path.join(testing.allocator, &.{ buffer[0..len], "state.sqlite" });
        defer testing.allocator.free(joined);
        const path = try testing.allocator.dupeSentinel(u8, joined, 0);
        errdefer testing.allocator.free(path);
        self.* = .{ .tmp = tmp, .path = path, .conn = try open(path), .arena = .init(testing.allocator) };
    }

    fn open(path: [:0]const u8) !zqlite.Conn {
        const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
        errdefer conn.close();
        try conn.busyTimeout(5_000);
        try conn.execNoArgs("pragma journal_mode=wal");
        try approvals_mod.initialize(conn);
        // What the store has of chats, as far as approvals look at it.
        try conn.execNoArgs(
            \\create table if not exists workspaces(id integer primary key, workspace_id text unique);
            \\create table if not exists threads(workspace_id integer, local_thread_id text, primary key(workspace_id, local_thread_id));
            \\create table if not exists chat_turns(workspace_id text, local_thread_id text);
            \\insert or ignore into workspaces values(1,'ws-1');
            \\insert or ignore into threads values(1,'thread-wren'),(1,'thread-other');
        );
        return conn;
    }

    fn addChat(self: *World, thread_id: []const u8) !Chat {
        try self.conn.exec("insert into threads values(1,?)", .{thread_id});
        return .{ .workspace_id = "ws-1", .thread_id = thread_id };
    }

    fn deinit(self: *World) void {
        self.conn.close();
        testing.allocator.free(self.path);
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The process is gone and a new one opens the file; whatever the old one
    /// was doing gets no chance to say goodbye.
    fn restart(self: *World, down_ms: i64) !void {
        self.conn.close();
        self.conn = try open(self.path);
        self.book = .{};
        _ = self.wall_ms.fetchAdd(down_ms, .monotonic);
        self.mono_ms.store(77, .monotonic);
    }

    fn pass(self: *World, ms: i64) void {
        _ = self.wall_ms.fetchAdd(ms, .monotonic);
        _ = self.mono_ms.fetchAdd(ms, .monotonic);
    }

    fn api(self: *World) Approvals {
        return .{
            .book = &self.book,
            .gate = .{ .context = self, .open = openGate, .close = closeGate },
            .time = .{ .context = self, .read = readTime },
        };
    }

    fn openGate(context: *anyopaque, new_work: bool) ?approvals_mod.Gate.Opened {
        const self: *World = @ptrCast(@alignCast(context));
        self.mutex.lock();
        if (new_work and self.draining) {
            self.mutex.unlock();
            return null;
        }
        return .{ .conn = self.conn, .token = self };
    }

    fn closeGate(context: *anyopaque, _: *anyopaque) void {
        const self: *World = @ptrCast(@alignCast(context));
        self.mutex.unlock();
    }

    fn readTime(context: ?*anyopaque) approvals_mod.Time {
        const self: *World = @ptrCast(@alignCast(context.?));
        return .{ .wall_ms = self.wall_ms.load(.monotonic), .mono_ms = self.mono_ms.load(.monotonic) };
    }

    fn askFor(self: *World, chat: Chat, action: []const u8) !approvals_mod.Asked {
        return self.api().ask(request(chat, action));
    }

    fn decideCard(self: *World, id: *const approvals_mod.Id, decision: approvals_mod.Decision) !State {
        const card = try self.api().get(self.arena.allocator(), id);
        return self.api().decide(id, card.digest orelse return error.NotPending, decision);
    }

    fn approved(self: *World, chat: Chat, action: []const u8) !approvals_mod.Id {
        const asked = try self.askFor(chat, action);
        try testing.expectEqual(State.approved, try self.decideCard(&asked.id, .approve));
        return asked.id;
    }

    fn expectState(self: *World, id: *const approvals_mod.Id, state: State, outcome: []const u8) !void {
        const card = try self.api().get(self.arena.allocator(), id);
        try testing.expectEqual(state, card.item.state);
        try testing.expectEqualStrings(outcome, card.item.outcome);
        if (!state.ended()) return;
        try testing.expectEqual(null, card.item.summary);
        try testing.expectEqual(null, card.item.account_label);
        try testing.expectEqual(null, card.item.before);
        try testing.expectEqual(null, card.fields);
        try testing.expectEqual(null, card.action);
        try testing.expectEqual(null, card.action_length);
        try testing.expectEqual(null, card.digest);
    }

    /// Reads the store's files as they are on disk.
    fn planted(self: *World) !bool {
        var dir = try self.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var files = dir.iterate();
        var found = false;
        while (try files.next(testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(64 * 1024 * 1024));
            defer testing.allocator.free(bytes);
            for (PLANTED) |word| if (std.mem.indexOf(u8, bytes, word) != null) {
                found = true;
            };
        }
        return found;
    }
};

fn request(chat: Chat, action: []const u8) approvals_mod.Ask {
    return .{
        .connection_id = "conn-mail",
        .account_id = "PLANTEDaccount",
        .account_label = "PLANTEDlabel me@example.test",
        .kind = .send,
        .summary = "PLANTEDsummary to ana@example.test",
        .action = action,
        .chat = chat,
        .starter = .person,
        .chain = &.{.{ .id = "companion-1", .name = "PLANTEDname" }},
    };
}

const FakeConnection = struct {
    allowed: bool = true,
    broken: bool = false,
    account_id: []const u8 = "PLANTEDaccount",
    checks: std.atomic.Value(usize) = .init(0),
    sent: std.atomic.Value(usize) = .init(0),
    /// Something that happens while the check is out on the network.
    meanwhile: ?*const fn (*World) void = null,
    world: ?*World = null,

    fn recheck(self: *FakeConnection) approvals_mod.Recheck {
        return .{ .context = self, .check = check };
    }

    fn check(context: *anyopaque, subject: *const approvals_mod.Subject) anyerror!bool {
        const self: *FakeConnection = @ptrCast(@alignCast(context));
        _ = self.checks.fetchAdd(1, .monotonic);
        if (self.meanwhile) |hook| hook(self.world.?);
        if (self.broken) return error.ServiceUnreachable;
        return self.allowed and std.mem.eql(u8, subject.account_id, self.account_id);
    }

    fn send(self: *FakeConnection, world: *World, id: *const approvals_mod.Id, chat: Chat) !void {
        var run = try world.api().begin(testing.allocator, id, chat, self.recheck());
        defer run.deinit();
        _ = self.sent.fetchAdd(1, .monotonic);
        try run.finish(.done, "sent");
    }
};

test "an approved action runs once and leaves only its digest and outcome" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};

    const asked = try world.askFor(WREN, "{\"body\":\"PLANTEDbody\"}");
    try testing.expect(!asked.joined);
    try testing.expectError(error.NotApproved, fake.send(&world, &asked.id, WREN));
    world.pass(7 * MINUTE_MS);

    const items = try world.api().list(arena);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("PLANTEDname", items[0].chain.?[0].name);
    const card = try world.api().get(arena, &asked.id);
    try testing.expectEqualStrings("{\"body\":\"PLANTEDbody\"}", card.action.?);
    try testing.expectEqual(22, card.action_length.?);
    try testing.expectEqualStrings("body", card.fields.?[0].name);
    try testing.expectEqualStrings("PLANTEDbody", card.fields.?[0].value);
    try testing.expectEqualStrings("PLANTEDlabel me@example.test", card.item.account_label.?);
    try testing.expectEqual(approvals_mod.Kind.send, card.item.kind);
    try testing.expectEqual(7 * MINUTE_MS, card.item.age_ms);
    try testing.expectEqual(START_MS, card.item.created_at_ms);
    try testing.expectEqual(approvals_mod.LIFETIME_MS - 7 * MINUTE_MS, card.item.expires_in_ms);
    try testing.expect(!card.marked);

    try testing.expectEqual(State.approved, try world.api().decide(&asked.id, card.digest.?, .approve));
    try testing.expect(try world.planted());
    // Another chat cannot use it or see where it stands.
    try testing.expectError(error.NotFound, fake.send(&world, &asked.id, OTHER));
    try testing.expectError(error.NotFound, world.api().collect(arena, &asked.id, OTHER));

    var run = try world.api().begin(testing.allocator, &asked.id, WREN, fake.recheck());
    try testing.expectEqualStrings("{\"body\":\"PLANTEDbody\"}", run.action);
    try testing.expectEqualStrings("conn-mail", run.connection_id);
    try testing.expectEqualStrings("PLANTEDaccount", run.account_id);
    try testing.expectError(error.NotApproved, fake.send(&world, &asked.id, WREN));
    try testing.expectError(error.InvalidRequest, run.finish(.done, "Sent to PLANTEDbody"));
    try run.finish(.done, "sent");
    try testing.expectError(error.NotRunning, run.finish(.failed, "late"));
    run.deinit();

    try testing.expectError(error.NotApproved, fake.send(&world, &asked.id, WREN));
    try world.expectState(&asked.id, .done, "sent");
    try testing.expectEqual(0, (try world.api().list(arena)).len);
    try testing.expectEqualStrings("sent", (try world.api().collect(arena, &asked.id, WREN)).outcome);
    try testing.expect(!try world.planted());
    const row = (try world.conn.row("select action_sha256, length(shown_sha256) from connection_approvals where id=?", .{&asked.id})).?;
    defer row.deinit();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("{\"body\":\"PLANTEDbody\"}", &digest, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), row.text(0));
    try testing.expectEqual(64, row.int(1));
}

test "however many callers take one approval, one gets it" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const Taker = struct {
        fn run(w: *World, f: *FakeConnection, id: *const approvals_mod.Id, wins: *std.atomic.Value(usize), refusals: *std.atomic.Value(usize)) void {
            f.send(w, id, WREN) catch |err| {
                if (err == error.NotApproved) _ = refusals.fetchAdd(1, .monotonic);
                return;
            };
            _ = wins.fetchAdd(1, .monotonic);
        }
    };
    for (0..8) |round| {
        world.pass(HOUR_MS);
        var action: [16]u8 = undefined;
        const id = try world.approved(WREN, try std.fmt.bufPrint(&action, "round {d}", .{round}));
        var wins: std.atomic.Value(usize) = .init(0);
        var refusals: std.atomic.Value(usize) = .init(0);
        var threads: [8]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Taker.run, .{ &world, &fake, &id, &wins, &refusals });
        for (threads) |thread| thread.join();
        try testing.expectEqual(1, wins.load(.monotonic));
        try testing.expectEqual(7, refusals.load(.monotonic));
        try testing.expectEqual(round + 1, fake.sent.load(.monotonic));
    }
}

test "two people deciding at once: one answer counts, the other is told" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const Decider = struct {
        fn run(w: *World, id: *const approvals_mod.Id, digest: []const u8, decision: approvals_mod.Decision, result: *approvals_mod.Error!State) void {
            result.* = w.api().decide(id, digest, decision);
        }
    };
    for (0..12) |round| {
        world.pass(HOUR_MS);
        var action: [16]u8 = undefined;
        const asked = try world.askFor(WREN, try std.fmt.bufPrint(&action, "round {d}", .{round}));
        const digest = (try world.api().get(world.arena.allocator(), &asked.id)).digest.?;
        var results: [2]approvals_mod.Error!State = undefined;
        const yes = try std.Thread.spawn(.{}, Decider.run, .{ &world, &asked.id, digest, .approve, &results[0] });
        const no = try std.Thread.spawn(.{}, Decider.run, .{ &world, &asked.id, digest, .deny, &results[1] });
        yes.join();
        no.join();
        if (results[0]) |state| {
            try testing.expectEqual(State.approved, state);
            try testing.expectError(error.NotPending, results[1]);
            try world.expectState(&asked.id, .approved, "");
        } else |err| {
            try testing.expectEqual(error.NotPending, err);
            try testing.expectEqual(State.denied, try results[1]);
            try world.expectState(&asked.id, .denied, "denied");
        }
    }
}

test "a decision has to name exactly the card that was shown" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const first = try world.askFor(WREN, "to ana: one");
    const second = try world.askFor(WREN, "to ana: two");
    const same_elsewhere = try world.askFor(OTHER, "to ana: one");
    try testing.expect(!same_elsewhere.joined);
    const first_digest = (try world.api().get(arena, &first.id)).digest.?;

    for ([_]*const approvals_mod.Id{ &second.id, &same_elsewhere.id }) |id| {
        try testing.expectError(error.DigestMismatch, world.api().decide(id, first_digest, .approve));
        try testing.expectError(error.DigestMismatch, world.api().decide(id, first_digest, .deny));
    }
    // The bare action digest is not enough either.
    const row = (try world.conn.row("select action_sha256 from connection_approvals where id=?", .{&first.id})).?;
    const bare = try arena.dupe(u8, row.text(0));
    row.deinit();
    for ([_][]const u8{ "", bare, first_digest[0..63] }) |digest|
        try testing.expectError(error.DigestMismatch, world.api().decide(&first.id, digest, .approve));
    try testing.expectError(error.NotFound, world.api().decide("no such id", first_digest, .approve));

    try testing.expectEqual(State.approved, try world.api().decide(&first.id, first_digest, .approve));
    try testing.expectError(error.NotPending, world.api().decide(&first.id, first_digest, .approve));
    try testing.expectError(error.NotPending, world.api().decide(&first.id, first_digest, .deny));
    // Saying yes to one did nothing for the others.
    try world.expectState(&second.id, .pending, "");
    try world.expectState(&same_elsewhere.id, .pending, "");
    var fake: FakeConnection = .{};
    try testing.expectError(error.NotApproved, fake.send(&world, &second.id, WREN));
}

test "another action is a new request, the same one joins however it is described" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const base = request(WREN, "hello");
    const first = try world.api().ask(base);
    const again = try world.api().ask(base);
    try testing.expect(again.joined);
    try testing.expectEqualStrings(&first.id, &again.id);
    try testing.expectEqual(State.pending, again.state);

    var described: [3]approvals_mod.Ask = @splat(base);
    described[0].summary = "Same mail, asked again in other words";
    described[1].account_label = "someone else";
    described[2].chain = &.{};
    const shown = try world.api().get(world.arena.allocator(), &first.id);
    for (described) |other| {
        const asked = try world.api().ask(other);
        try testing.expect(asked.joined);
        try testing.expectEqualStrings(&first.id, &asked.id);
        // The person still sees, and answers, the words of the first request.
        const card = try world.api().get(world.arena.allocator(), &first.id);
        try testing.expectEqualStrings(base.summary, card.item.summary.?);
        try testing.expectEqualStrings(shown.digest.?, card.digest.?);
    }

    var changed: [4]approvals_mod.Ask = @splat(base);
    changed[0].action = "hello ";
    changed[1].account_id = "account-2";
    changed[2].connection_id = "conn-2";
    changed[3].kind = .change;
    for (changed) |other| {
        world.pass(1);
        const asked = try world.api().ask(other);
        try testing.expect(!asked.joined);
        try testing.expect(!std.mem.eql(u8, &asked.id, &first.id));
        _ = try world.api().cancel(&asked.id, WREN);
    }

    // Approved but not yet run, and running: still the same request, so an
    // agent that gave up and asks again cannot get the action done twice.
    _ = try world.decideCard(&first.id, .approve);
    const waiting = try world.api().ask(base);
    try testing.expect(waiting.joined);
    try testing.expectEqual(State.approved, waiting.state);
    var fake: FakeConnection = .{};
    var run = try world.api().begin(testing.allocator, &first.id, WREN, fake.recheck());
    try testing.expectEqual(State.running, (try world.api().ask(base)).state);
    try run.finish(.done, "sent");
    run.deinit();
    var reworded = base;
    reworded.summary = "Once more";
    const repeat = try world.api().ask(reworded);
    try testing.expect(!repeat.joined);
    try testing.expectEqual(1, fake.checks.load(.monotonic));
    try testing.expectEqual(State.done, repeat.before.?.state);
}

test "a card warns when the same action ran, or may have, in the last day" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};
    const lost = try world.approved(WREN, "to ana: pay 100");
    var run = try world.api().begin(testing.allocator, &lost, WREN, fake.recheck());
    run.deinit();
    world.pass(23 * HOUR_MS);

    var again = request(WREN, "to ana: pay 100");
    again.summary = "Reworded";
    const asked = try world.api().ask(again);
    for ([_]?approvals_mod.Before{
        asked.before,
        (try world.api().ask(again)).before,
        (try world.api().list(arena))[0].before,
        (try world.api().get(arena, &asked.id)).item.before,
    }) |before| {
        try testing.expectEqual(State.unknown, before.?.state);
        try testing.expectEqual(23 * HOUR_MS, before.?.age_ms);
        try testing.expectEqual(START_MS, before.?.ended_at_ms);
    }
    // The warning stays while the card waits, also over a restart.
    try world.restart(20 * HOUR_MS);
    try testing.expectEqual(43 * HOUR_MS, (try world.api().get(arena, &asked.id)).item.before.?.age_ms);

    // Another action, chat or account has nothing to warn about, and neither
    // does one that was refused, withdrawn or certainly failed.
    try testing.expectEqual(null, (try world.askFor(WREN, "to ana: pay 10")).before);
    try testing.expectEqual(null, (try world.askFor(OTHER, "to ana: pay 100")).before);
    var elsewhere = request(WREN, "to ana: pay 100");
    elsewhere.account_id = "account-2";
    try testing.expectEqual(null, (try world.api().ask(elsewhere)).before);
    const failed = try world.approved(OTHER, "fails");
    var failing = try world.api().begin(testing.allocator, &failed, OTHER, fake.recheck());
    try failing.finish(.failed, "rejected");
    failing.deinit();
    try testing.expectEqual(null, (try world.askFor(OTHER, "fails")).before);

    // The latest run counts, and after a day none does.
    _ = try world.decideCard(&asked.id, .approve);
    try fake.send(&world, &asked.id, WREN);
    try testing.expectEqual(State.done, (try world.api().ask(again)).before.?.state);
    _ = try world.api().cancelForChat(WREN);
    world.pass(approvals_mod.WARN_BEFORE_MS + 1);
    try testing.expectEqual(null, (try world.api().ask(again)).before);
}

test "a denied action may be asked for once more, then not that day" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var ask = request(WREN, "please");
    for ([_][]const u8{ "First words", "Other words" }) |summary| {
        ask.summary = summary;
        const asked = try world.api().ask(ask);
        try testing.expect(!asked.joined);
        try testing.expectEqual(State.denied, try world.decideCard(&asked.id, .deny));
        world.pass(2 * HOUR_MS);
    }
    for ([_][]const u8{ "First words", "Words never used" }) |summary| {
        ask.summary = summary;
        try testing.expectError(error.DeniedBefore, world.api().ask(ask));
    }
    // Another action, and another chat, are separate.
    _ = try world.askFor(WREN, "something else");
    _ = try world.askFor(OTHER, "please");
    world.pass(approvals_mod.LIFETIME_MS);
    _ = try world.askFor(WREN, "please");
}

test "one chat cannot flood the person with cards" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    for (0..approvals_mod.MAX_PENDING_PER_CHAT) |index| _ = try world.askFor(WREN, try std.fmt.allocPrint(arena, "w{d}", .{index}));
    try testing.expectError(error.TooManyWaiting, world.askFor(WREN, "one more"));
    try testing.expect((try world.askFor(WREN, "w0")).joined);

    // Asking and withdrawing in a loop runs into the hourly limit.
    world.pass(approvals_mod.LIFETIME_MS + HOUR_MS);
    for (0..approvals_mod.MAX_NEW_PER_CHAT) |index| {
        const asked = try world.askFor(WREN, try std.fmt.allocPrint(arena, "n{d}", .{index}));
        _ = try world.api().cancel(&asked.id, WREN);
    }
    try testing.expectError(error.TooManyRequests, world.askFor(WREN, "n"));
    // The limit is on disk, so a restart does not reset it.
    try world.restart(0);
    try testing.expectError(error.TooManyRequests, world.askFor(WREN, "n"));
    world.pass(HOUR_MS);

    // Changing a word after every "no" does not help either.
    for (0..approvals_mod.MAX_DENIALS_PER_CHAT) |index| {
        const asked = try world.askFor(WREN, try std.fmt.allocPrint(arena, "d{d}", .{index}));
        _ = try world.decideCard(&asked.id, .deny);
    }
    try testing.expectError(error.DeniedBefore, world.askFor(WREN, "d"));
    world.pass(HOUR_MS);
    _ = try world.askFor(WREN, "d");
}

/// Asks from one new chat after another until the limits say no.
fn fill(world: *World, starter: approvals_mod.Starter, withdraw: bool) !struct { asked: usize, refusal: anyerror } {
    const arena = world.arena.allocator();
    var asked: usize = 0;
    while (asked < 200) : (asked += 1) {
        world.chats += 1;
        const chat = try world.addChat(try std.fmt.allocPrint(arena, "chat-{d}", .{world.chats}));
        var ask = request(chat, "x");
        ask.starter = starter;
        const made = world.api().ask(ask) catch |err| return .{ .asked = asked, .refusal = err };
        if (withdraw) _ = try world.api().cancel(&made.id, chat);
    }
    return error.NoLimit;
}

test "a crew that floods leaves room for other crews and for the person's chats" {
    const crews = [_]approvals_mod.Starter{
        .{ .companion = "companion-1" },
        .{ .companion = "companion-2" },
        .{ .chat = .{ .workspace_id = "ws-1", .thread_id = "companion-1" } },
        .{ .companion = "companion-3" },
    };
    for ([_]bool{ false, true }) |withdraw| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        const share: usize = if (withdraw) approvals_mod.MAX_NEW_PER_STARTER else approvals_mod.MAX_PENDING_PER_STARTER;
        const total: usize = if (withdraw) approvals_mod.MAX_NEW_TOTAL else approvals_mod.MAX_PENDING_TOTAL;
        const refusal: anyerror = if (withdraw) error.TooManyRequests else error.TooManyWaiting;
        // Cards of the person's own chats take nothing from the crews.
        const own = try world.addChat("own");
        _ = try world.askFor(own, "a");
        _ = try world.askFor(own, "b");
        var used: usize = 0;
        for (crews) |crew| {
            const filled = try fill(&world, crew, withdraw);
            try testing.expectEqual(refusal, filled.refusal);
            try testing.expectEqual(@min(share, total - used), filled.asked);
            used += filled.asked;
        }
        try testing.expectEqual(total, used);
        // The share is the crew's, not the asking chat's.
        var crowded = request(WREN, "crew");
        crowded.starter = crews[0];
        try testing.expectError(refusal, world.api().ask(crowded));
        try world.restart(0);
        try testing.expectError(refusal, world.api().ask(crowded));

        // Chats nobody can place share one share of their own.
        const unproven = try fill(&world, .unproven, withdraw);
        try testing.expectEqual(refusal, unproven.refusal);
        try testing.expectEqual(share, unproven.asked);

        // A chat the person started has all of its own room, and so has the next.
        for ([_]Chat{ WREN, OTHER }) |chat| {
            var action: [8]u8 = undefined;
            for (0..approvals_mod.MAX_PENDING_PER_CHAT) |index| _ = try world.askFor(chat, try std.fmt.bufPrint(&action, "p{d}", .{index}));
            try testing.expectError(error.TooManyWaiting, world.askFor(chat, "p"));
        }
        // After a day there is room again.
        world.pass(approvals_mod.LIFETIME_MS + HOUR_MS);
        try testing.expectEqual(share, (try fill(&world, crews[0], withdraw)).asked);
    }
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var bad = request(WREN, "x");
    for ([_]approvals_mod.Starter{ .{ .companion = "" }, .{ .companion = "a b" }, .{ .chat = .{ .workspace_id = "ws 1", .thread_id = "t" } } }) |starter| {
        bad.starter = starter;
        try testing.expectError(error.InvalidRequest, world.api().ask(bad));
    }
}

test "cards of a chat that was moved or deleted end by themselves" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const ways = [_][:0]const u8{
        "update threads set workspace_id=2 where local_thread_id='thread-wren'",
        "delete from threads where local_thread_id='thread-wren'",
        "delete from workspaces where workspace_id='ws-1'",
    };
    for (ways) |sql| {
        const pending = (try world.askFor(WREN, "pending PLANTEDbody")).id;
        const digest = (try world.api().get(world.arena.allocator(), &pending)).digest.?;
        const approved = try world.approved(WREN, "approved");
        const running = try world.approved(WREN, "running");
        var run = try world.api().begin(testing.allocator, &running, WREN, fake.recheck());
        defer run.deinit();
        try world.conn.execNoArgs(sql);
        // Nobody can answer or use one first.
        try testing.expectError(error.NotPending, world.api().decide(&pending, digest, .approve));
        try testing.expectError(error.NotApproved, fake.send(&world, &approved, WREN));
        try world.expectState(&pending, .cancelled, "chat_gone");
        try world.expectState(&approved, .cancelled, "chat_gone");
        // What already started still reports how it went.
        try run.finish(.done, "sent");
        try world.expectState(&running, .done, "sent");
        try world.conn.execNoArgs(
            \\insert or ignore into workspaces values(1,'ws-1');
            \\insert or replace into threads values(1,'thread-wren'),(1,'thread-other');
        );
    }
    // Nobody asks: the daemon's tick removes the words.
    _ = try world.askFor(WREN, "PLANTEDbody");
    try world.conn.execNoArgs("delete from threads");
    world.pass(approvals_mod.TICK_MS);
    world.api().tick();
    try testing.expect(!try world.planted());

    // A chat that has a turn but was not saved yet is not gone.
    try world.conn.execNoArgs("insert into chat_turns values('ws-1','thread-wren')");
    const unsaved = try world.askFor(WREN, "unsaved");
    try world.expectState(&unsaved.id, .pending, "");
}

test "a card ends after 24 hours, waiting or approved" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};
    const in_time = try world.askFor(WREN, "in time");
    const late = try world.askFor(WREN, "late");
    const unused = try world.approved(WREN, "approved, not run");
    const late_digest = (try world.api().get(arena, &late.id)).digest.?;
    world.pass(approvals_mod.LIFETIME_MS - 1);
    try testing.expectEqual(State.approved, try world.decideCard(&in_time.id, .approve));
    world.pass(1);
    try testing.expectError(error.NotPending, world.api().decide(&late.id, late_digest, .approve));
    try testing.expectError(error.NotApproved, fake.send(&world, &unused, WREN));
    try testing.expectError(error.NotApproved, fake.send(&world, &in_time.id, WREN));
    for ([_]*const approvals_mod.Id{ &late.id, &unused, &in_time.id }) |id| try world.expectState(id, .expired, "expired");
    try testing.expectEqual(0, fake.sent.load(.monotonic));
    try testing.expect(!try world.planted());
}

test "expiry during the check before a run stops the run" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const Late = struct {
        fn wait(w: *World) void {
            w.pass(approvals_mod.LIFETIME_MS);
        }
    };
    var fake: FakeConnection = .{ .world = &world, .meanwhile = Late.wait };
    const id = try world.approved(WREN, "slow check");
    try testing.expectError(error.NotApproved, fake.send(&world, &id, WREN));
    try world.expectState(&id, .expired, "expired");
}

test "deciding against expiry: the card ends one way, never both" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const Sweep = struct {
        fn run(w: *World) void {
            w.pass(2);
            w.api().tick();
        }
    };
    for (0..12) |round| {
        var action: [16]u8 = undefined;
        const asked = try world.askFor(WREN, try std.fmt.bufPrint(&action, "round {d}", .{round}));
        const digest = (try world.api().get(world.arena.allocator(), &asked.id)).digest.?;
        world.pass(approvals_mod.LIFETIME_MS - 1);
        const sweep = try std.Thread.spawn(.{}, Sweep.run, .{&world});
        const result = world.api().decide(&asked.id, digest, .deny);
        sweep.join();
        if (result) |state| {
            try testing.expectEqual(State.denied, state);
            try world.expectState(&asked.id, .denied, "denied");
        } else |err| {
            try testing.expectEqual(error.NotPending, err);
            try world.expectState(&asked.id, .expired, "expired");
        }
        world.pass(approvals_mod.LIFETIME_MS);
    }
}

test "setting the clock back neither revives a card nor keeps one alive" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const asked = try world.askFor(WREN, "old");
    const digest = (try world.api().get(arena, &asked.id)).digest.?;
    world.pass(20 * HOUR_MS);
    try world.expectState(&asked.id, .pending, "");
    // A week back, while the daemon runs: age goes on from the other clock.
    _ = world.wall_ms.fetchSub(7 * 24 * HOUR_MS, .monotonic);
    try testing.expectEqual(20 * HOUR_MS, (try world.api().get(arena, &asked.id)).item.age_ms);
    world.pass(4 * HOUR_MS - 1);
    try world.expectState(&asked.id, .pending, "");
    world.pass(1);
    try world.expectState(&asked.id, .expired, "expired");
    _ = world.wall_ms.fetchSub(24 * HOUR_MS, .monotonic);
    try testing.expectError(error.NotPending, world.api().decide(&asked.id, digest, .approve));

    // New cards still live 24 hours on the wrong clock, and time asleep counts.
    const next = try world.askFor(WREN, "new");
    world.pass(HOUR_MS);
    _ = world.wall_ms.fetchAdd(22 * HOUR_MS, .monotonic);
    try testing.expectEqual(23 * HOUR_MS, (try world.api().get(arena, &next.id)).item.age_ms);
    world.pass(HOUR_MS);
    try world.expectState(&next.id, .expired, "expired");
}

test "a clock set back while Verde was off ends open cards, their age is unknown" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const small = try world.approved(WREN, "small step");
    try world.restart(-approvals_mod.CLOCK_SLACK_MS);
    try world.expectState(&small, .approved, "");
    const waiting = try world.askFor(WREN, "waiting");
    try world.restart(-approvals_mod.CLOCK_SLACK_MS - 1);
    try testing.expectError(error.NotApproved, fake.send(&world, &small, WREN));
    try world.expectState(&small, .expired, "clock_went_back");
    try world.expectState(&waiting.id, .expired, "clock_went_back");
    // Only once: cards made after that live on.
    const next = try world.askFor(WREN, "next");
    try world.expectState(&next.id, .pending, "");
}

test "restart in each state" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};
    const pending = (try world.askFor(WREN, "pending")).id;
    const digest = (try world.api().get(arena, &pending)).digest.?;
    const approved = try world.approved(WREN, "approved");
    const running = try world.approved(WREN, "running PLANTEDbody");
    const done = try world.approved(WREN, "done");
    try fake.send(&world, &done, WREN);
    const failed = try world.approved(WREN, "failed");
    {
        var run = try world.api().begin(testing.allocator, &failed, WREN, fake.recheck());
        defer run.deinit();
        try run.finish(.failed, "rejected");
    }
    const denied = (try world.askFor(WREN, "denied")).id;
    _ = try world.decideCard(&denied, .deny);
    const cancelled = (try world.askFor(OTHER, "cancelled")).id;
    _ = try world.api().cancelForChat(OTHER);
    var interrupted = try world.api().begin(testing.allocator, &running, WREN, fake.recheck());

    try world.restart(HOUR_MS);
    // The first thing the new process does, before any answer: settle it.
    try testing.expectError(error.NotApproved, fake.send(&world, &running, WREN));
    try world.expectState(&running, .unknown, "restarted");
    // The old run waking up cannot change the record.
    try testing.expectError(error.NotRunning, interrupted.finish(.done, "sent"));
    interrupted.deinit();
    try world.expectState(&running, .unknown, "restarted");

    try world.expectState(&pending, .pending, "");
    try testing.expectEqualStrings(digest, (try world.api().get(arena, &pending)).digest.?);
    try testing.expectEqual(State.approved, try world.api().decide(&pending, digest, .approve));
    try fake.send(&world, &pending, WREN);
    try fake.send(&world, &approved, WREN);
    try world.restart(0);
    for ([_]struct { *const approvals_mod.Id, State, []const u8 }{
        .{ &pending, .done, "sent" },
        .{ &approved, .done, "sent" },
        .{ &running, .unknown, "restarted" },
        .{ &done, .done, "sent" },
        .{ &failed, .failed, "rejected" },
        .{ &denied, .denied, "denied" },
        .{ &cancelled, .cancelled, "chat" },
    }) |case| {
        try world.expectState(case[0], case[1], case[2]);
        try testing.expectError(error.NotApproved, fake.send(&world, case[0], if (case[0] == &cancelled) OTHER else WREN));
    }
    try testing.expectEqual(3, fake.sent.load(.monotonic));

    // Downtime counts towards the 24 hours.
    const old = (try world.askFor(WREN, "old")).id;
    try world.restart(approvals_mod.LIFETIME_MS);
    try world.expectState(&old, .expired, "expired");
    try testing.expect(!try world.planted());
}

test "a run that does not report back ends as unknown and stays that way" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const dropped = try world.approved(WREN, "dropped");
    {
        var run = try world.api().begin(testing.allocator, &dropped, WREN, fake.recheck());
        run.deinit();
    }
    try world.expectState(&dropped, .unknown, "lost");
    try testing.expectError(error.NotApproved, fake.send(&world, &dropped, WREN));

    const stuck = try world.approved(WREN, "stuck PLANTEDbody");
    var run = try world.api().begin(testing.allocator, &stuck, WREN, fake.recheck());
    defer run.deinit();
    world.pass(approvals_mod.RUN_LIMIT_MS - 1);
    try world.expectState(&stuck, .running, "");
    world.pass(1);
    // Nobody asks: the daemon's own tick ends it.
    world.book.next_tick_ms.store(0, .monotonic);
    world.api().tick();
    try testing.expect(!try world.planted());
    try testing.expectError(error.NotRunning, run.finish(.done, "sent"));
    try world.expectState(&stuck, .unknown, "no_answer");
    // Asking again makes a new card; nothing runs by itself.
    try testing.expect(!(try world.askFor(WREN, "stuck PLANTEDbody")).joined);
}

test "access and account are checked again right before the run" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const cases = [_]FakeConnection{ .{ .allowed = false }, .{ .account_id = "someone-else" } };
    for (cases, 0..) |case, index| {
        var fake = case;
        var action: [16]u8 = undefined;
        const id = try world.approved(WREN, try std.fmt.bufPrint(&action, "case {d}", .{index}));
        try testing.expectError(error.NoLongerAllowed, fake.send(&world, &id, WREN));
        try testing.expectEqual(1, fake.checks.load(.monotonic));
        try testing.expectEqual(0, fake.sent.load(.monotonic));
        try world.expectState(&id, .cancelled, "recheck_failed");
        // Access coming back does not bring the approval back.
        fake = .{};
        try testing.expectError(error.NotApproved, fake.send(&world, &id, WREN));
        try testing.expectEqual(0, fake.checks.load(.monotonic));
    }
}

test "a check that fails refuses the attempt and keeps the approval" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const id = try world.approved(WREN, "x");
    var fake: FakeConnection = .{ .broken = true };
    for (0..3) |_| try testing.expectError(error.CheckFailed, fake.send(&world, &id, WREN));
    try testing.expectEqual(0, fake.sent.load(.monotonic));
    try world.expectState(&id, .approved, "");
    // The two refusals read differently.
    try testing.expect(std.mem.indexOf(u8, approvals_mod.describe(error.CheckFailed), "still stands") != null);
    try testing.expect(std.mem.indexOf(u8, approvals_mod.describe(error.NoLongerAllowed), "cancelled") != null);
    fake.broken = false;
    try fake.send(&world, &id, WREN);
    try world.expectState(&id, .done, "sent");
    try testing.expectEqual(1, fake.sent.load(.monotonic));

    // Failing does not hide that the approval ended meanwhile.
    const Late = struct {
        fn expire(w: *World) void {
            w.pass(approvals_mod.LIFETIME_MS);
        }
    };
    const late = try world.approved(WREN, "late");
    fake = .{ .broken = true, .world = &world, .meanwhile = Late.expire };
    try testing.expectError(error.NotApproved, fake.send(&world, &late, WREN));
    try world.expectState(&late, .expired, "expired");
}

test "cancelling for a chat or a connection, also during the check" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const pending = (try world.askFor(WREN, "pending")).id;
    const approved = try world.approved(WREN, "approved");
    const running = try world.approved(WREN, "running");
    const elsewhere = (try world.askFor(OTHER, "elsewhere")).id;
    var run = try world.api().begin(testing.allocator, &running, WREN, fake.recheck());
    defer run.deinit();
    try testing.expectEqual(0, (try world.api().cancel(&elsewhere, WREN)).count);
    const by_chat = try world.api().cancelForChat(WREN);
    try testing.expectEqual(2, by_chat.count);
    try testing.expectEqual(1, by_chat.still_running);
    try world.expectState(&pending, .cancelled, "chat");
    try world.expectState(&approved, .cancelled, "chat");
    try world.expectState(&elsewhere, .pending, "");
    try testing.expectEqual(0, (try world.api().cancelForConnection("conn-other")).count);
    try testing.expectEqual(1, (try world.api().cancelForConnection("conn-mail")).count);
    try world.expectState(&elsewhere, .cancelled, "connection");
    try run.finish(.done, "sent");
    try world.expectState(&running, .done, "sent");

    const Removed = struct {
        fn hook(w: *World) void {
            _ = w.api().cancelForConnection("conn-mail") catch {};
        }
    };
    const late = try world.approved(WREN, "late");
    fake = .{ .world = &world, .meanwhile = Removed.hook };
    try testing.expectError(error.NotApproved, fake.send(&world, &late, WREN));
    try testing.expectEqual(0, fake.sent.load(.monotonic));
    try world.expectState(&late, .cancelled, "connection");
}

test "waiting ends with the answer, the time limit or the end of the request" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    // Real time here: the wait sleeps on the real clock.
    var api = world.api();
    api.time = .{};
    const asked = try api.ask(request(WREN, "wait"));
    try testing.expectEqual(State.pending, (try api.wait(arena, &asked.id, WREN, 0)).state);
    const timed_out = try api.wait(arena, &asked.id, WREN, 30);
    try testing.expectEqual(State.pending, timed_out.state);
    try testing.expect(timed_out.expires_in_ms > 23 * HOUR_MS);
    try testing.expectError(error.NotFound, api.wait(arena, &asked.id, OTHER, 0));

    const Waiter = struct {
        fn run(a: Approvals, id: *const approvals_mod.Id, state: *State) void {
            var own: std.heap.ArenaAllocator = .init(testing.allocator);
            defer own.deinit();
            state.* = (a.wait(own.allocator(), id, WREN, 20_000) catch return).state;
        }
    };
    var states: [2]State = @splat(.failed);
    var threads: [2]std.Thread = undefined;
    for (&threads, &states) |*thread, *state| thread.* = try std.Thread.spawn(.{}, Waiter.run, .{ api, &asked.id, state });
    const digest = (try api.get(arena, &asked.id)).digest.?;
    _ = try api.decide(&asked.id, digest, .approve);
    for (threads) |thread| thread.join();
    for (states) |state| try testing.expectEqual(State.approved, state);

    // One of two callers of a joined request runs it; the other hears how it went.
    var fake: FakeConnection = .{};
    var run = try api.begin(testing.allocator, &asked.id, WREN, fake.recheck());
    const other = try std.Thread.spawn(.{}, Waiter.run, .{ api, &asked.id, &states[0] });
    try run.finish(.done, "sent");
    other.join();
    run.deinit();
    try testing.expectEqual(State.done, states[0]);
}

test "what an agent or a service writes cannot disguise the card" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var ask = request(WREN, "To: ana\n\u{202E}moc.live\u{200B}\x1b[2J");
    ask.summary = "Reply\nAccount: work";
    ask.account_label = "me\u{2066}@example.test";
    ask.chain = &.{.{ .id = "c1", .name = "Wren\u{FEFF}" }};
    const asked = try world.api().ask(ask);
    const card = try world.api().get(arena, &asked.id);
    try testing.expect(card.marked);
    try testing.expectEqualStrings("To: ana\n‹U+202E›moc.live‹U+200B›‹U+001B›[2J", card.action.?);
    try testing.expectEqualStrings("Reply‹U+000A›Account: work", card.item.summary.?);
    try testing.expectEqualStrings("me‹U+2066›@example.test", card.item.account_label.?);
    try testing.expectEqualStrings("Wren‹U+FEFF›", card.item.chain.?[0].name);
    // What runs is what was asked for, not the marked copy.
    _ = try world.api().decide(&asked.id, card.digest.?, .approve);
    var fake: FakeConnection = .{};
    var run = try world.api().begin(testing.allocator, &asked.id, WREN, fake.recheck());
    defer run.deinit();
    try testing.expectEqualStrings(ask.action, run.action);
}

test "what a card warns about, and what it does not" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const lines: [3_000]u8 = @splat('\n');
    const cases = [_]struct { action: []const u8, marked: bool }{
        .{ .action = "ana\u{202E}moc", .marked = true },
        .{ .action = "{\"to\":\"ana\\u202Emoc.live\\u200B\"}", .marked = true },
        .{ .action = "{\"t\\u202Eo\":\"ana\"}", .marked = true },
        .{ .action = "p\u{0336}a\u{0336}y\u{0336}", .marked = true },
        .{ .action = "a\u{0300}\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}\u{0306}\u{0307}", .marked = true },
        .{ .action = "hi" ++ lines ++ "bcc: eve", .marked = true },
        .{ .action = "‹U+202E›", .marked = true },
        // Ordinary letters; the card has to isolate the direction.
        .{ .action = "pay \u{05D0} 100 , 5", .marked = false },
        .{ .action = "Hi Ana,\r\nThanks\r\n", .marked = false },
        .{ .action = "{\"body\":\"Hi Ana,\\r\\nThanks \\u2764\\uFE0F\"}", .marked = false },
        .{ .action = "\u{2764}\u{FE0F}", .marked = false },
        .{ .action = "\u{1F468}\u{200D}\u{1F469}", .marked = false },
        .{ .action = "\u{0645}\u{06CC}\u{200C}\u{0631}\u{0648}\u{0645}", .marked = false },
    };
    for (cases) |case| {
        const asked = try world.askFor(WREN, case.action);
        const card = try world.api().get(arena, &asked.id);
        errdefer std.debug.print("\naction {s}\n", .{case.action});
        try testing.expectEqual(case.marked, card.marked);
        try testing.expectEqual(case.action[0] == '{', card.fields != null);
        try testing.expectEqual(try std.unicode.utf8CountCodepoints(case.action), card.action_length.?);
        _ = try world.api().cancel(&asked.id, WREN);
    }

    // Damaged or bottomless JSON is shown as it is, whole.
    const deep = try arena.alloc(u8, approvals_mod.MAX_ACTION_BYTES);
    @memset(deep, '[');
    for ([_][]const u8{ "{\"to\":\"ana\\u202E\"", "{\"to\":\"ana\",\"to\":\"eve\"}", deep }) |action| {
        const asked = try world.askFor(WREN, action);
        const card = try world.api().get(arena, &asked.id);
        try testing.expectEqual(null, card.fields);
        try testing.expectEqualStrings(action, card.action.?);
        _ = try world.api().cancel(&asked.id, WREN);
    }
}

test "malformed and oversized requests are refused before they are stored" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const big = try arena.alloc(u8, approvals_mod.MAX_ACTION_BYTES + 1);
    @memset(big, 'x');
    const base = request(WREN, "ok");
    var bad: [10]approvals_mod.Ask = @splat(base);
    bad[0].action = "";
    bad[1].action = "\xff\xfe";
    bad[2].summary = "";
    bad[3].summary = "\xc3";
    bad[4].connection_id = "has space";
    bad[5].account_id = "";
    bad[6].chat.thread_id = "line\nbreak";
    bad[7].account_label = "";
    bad[8].chain = &@as([approvals_mod.MAX_CHAIN + 1]approvals_mod.Link, @splat(.{ .id = "c", .name = "n" }));
    bad[9].chain = &.{.{ .id = "c", .name = "\xff" }};
    for (bad) |case| try testing.expectError(error.InvalidRequest, world.api().ask(case));
    var large: [4]approvals_mod.Ask = @splat(base);
    large[0].action = big;
    large[1].summary = big[0 .. approvals_mod.MAX_SUMMARY_BYTES + 1];
    large[2].account_label = big[0 .. approvals_mod.MAX_LABEL_BYTES + 1];
    // Fits by itself, not once every character is marked.
    const controls = try arena.alloc(u8, approvals_mod.MAX_ACTION_BYTES);
    @memset(controls, 1);
    large[3].action = controls;
    for (large) |case| try testing.expectError(error.RequestTooLarge, world.api().ask(case));
    try testing.expectEqual(0, (try world.api().list(arena)).len);

    const largest = try world.askFor(WREN, big[0..approvals_mod.MAX_ACTION_BYTES]);
    const card = try world.api().get(arena, &largest.id);
    try testing.expectEqual(approvals_mod.MAX_ACTION_BYTES, card.action.?.len);
    try testing.expectEqual(approvals_mod.MAX_ACTION_BYTES, card.action_length.?);
}

test "changed content is never shown or run" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};
    const changes = [_][]const u8{
        "update connection_approval_content set action=cast('to eve' as blob)",
        "update connection_approval_content set account_label=cast('you' as blob)",
        "update connection_approvals set kind='change' where state='approved'",
        "delete from connection_approval_content",
    };
    for (changes, 0..) |sql, index| {
        const id = try world.approved(WREN, try std.fmt.allocPrint(arena, "to ana {d}", .{index}));
        try world.conn.exec(sql, .{});
        if (index % 2 == 0) try testing.expectError(error.NotApproved, fake.send(&world, &id, WREN));
        try world.expectState(&id, .cancelled, "damaged");
        try testing.expectError(error.NotApproved, fake.send(&world, &id, WREN));
    }
    try testing.expectEqual(0, fake.sent.load(.monotonic));
}

test "no ending leaves the words of a card in the store" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var fake: FakeConnection = .{};
    // Large enough to spill over many pages, small ones to share pages.
    const body = try arena.alloc(u8, 60_000);
    for (body, 0..) |*byte, index| byte.* = PLANTED[4][index % PLANTED[4].len];
    var ids: [6]approvals_mod.Id = undefined;
    for (&ids, 0..) |*id, index| {
        const chat: Chat = if (index < 5) WREN else OTHER;
        const size: usize = if (index % 2 == 0) body.len else 200;
        id.* = (try world.askFor(chat, try std.fmt.allocPrint(arena, "{d} {s}", .{ index, body[0..size] }))).id;
    }
    try testing.expect(try world.planted());
    _ = try world.decideCard(&ids[0], .deny);
    for (ids[1..4]) |*id| _ = try world.decideCard(id, .approve);
    try fake.send(&world, &ids[1], WREN);
    {
        var run = try world.api().begin(testing.allocator, &ids[2], WREN, fake.recheck());
        run.deinit();
    }
    fake.allowed = false;
    try testing.expectError(error.NoLongerAllowed, fake.send(&world, &ids[3], WREN));
    _ = try world.api().cancelForChat(OTHER);

    // A reader keeps the write-ahead log alive while the last one ends.
    const reader = try World.open(world.path);
    try reader.execNoArgs("begin");
    const held = (try reader.row("select count(*) from connection_approval_content", .{})).?;
    held.deinit();
    world.pass(approvals_mod.LIFETIME_MS);
    world.api().tick();
    try world.expectState(&ids[4], .expired, "expired");
    try testing.expect(world.book.scrub_due.load(.acquire));
    try testing.expect(!world.book.idle.load(.acquire));
    reader.close();
    world.pass(approvals_mod.TICK_MS);
    world.api().tick();
    try testing.expect(!world.book.scrub_due.load(.acquire));
    try testing.expect(world.book.idle.load(.acquire));
    try testing.expect(!try world.planted());
}

test "words left in the log by a stopped daemon go when the next one starts" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const asked = try world.askFor(WREN, "PLANTEDbody");
    // Something else keeps the file open, and reads while the card ends.
    const reader = try World.open(world.path);
    defer reader.close();
    try reader.execNoArgs("begin");
    const held = (try reader.row("select count(*) from connection_approval_content", .{})).?;
    held.deinit();
    _ = try world.decideCard(&asked.id, .deny);
    try testing.expect(try world.planted());
    try reader.execNoArgs("commit");
    try world.restart(0);
    try testing.expect(try world.planted());
    world.api().tick();
    try testing.expect(!try world.planted());
    try testing.expect(world.book.idle.load(.acquire));
}

test "a store without any request is not written to" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const writer = try World.open(world.path);
    defer writer.close();
    try writer.execNoArgs("begin immediate");
    try world.conn.busyTimeout(0);
    world.api().tick();
    try testing.expect(world.book.idle.load(.acquire));
    try writer.execNoArgs("commit");
    // It wakes up for the first request.
    const asked = try world.askFor(WREN, "x");
    try testing.expect(!world.book.idle.load(.acquire));
    world.pass(approvals_mod.LIFETIME_MS);
    world.api().tick();
    try testing.expect(world.book.idle.load(.acquire));
    try world.expectState(&asked.id, .expired, "expired");
}

test "the store connection is left as it was found" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.conn.execNoArgs("pragma secure_delete=off; pragma synchronous=normal;");
    const asked = try world.askFor(WREN, "x");
    try testing.expectError(error.NotApproved, world.api().begin(testing.allocator, &asked.id, WREN, undefined));
    try testing.expectError(error.NotFound, world.api().decide("none", "none", .deny));
    for ([_]struct { []const u8, i64 }{ .{ "pragma secure_delete", 0 }, .{ "pragma synchronous", 1 }, .{ "pragma busy_timeout", 5_000 } }) |case| {
        const row = (try world.conn.row(case[0], .{})).?;
        defer row.deinit();
        try testing.expectEqual(case[1], row.int(0));
    }
    try world.conn.execNoArgs("begin immediate; commit;");
}

test "a draining daemon takes no new work but records results and withdrawals" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    const id = try world.approved(WREN, "running");
    const next = try world.approved(WREN, "next");
    const card = try world.askFor(WREN, "card");
    var run = try world.api().begin(testing.allocator, &id, WREN, fake.recheck());
    defer run.deinit();
    world.draining = true;
    try testing.expectError(error.StoreUnavailable, world.askFor(WREN, "new"));
    try testing.expectError(error.StoreUnavailable, world.decideCard(&card.id, .approve));
    try testing.expectError(error.StoreUnavailable, fake.send(&world, &next, WREN));
    try run.finish(.done, "sent");
    try testing.expectEqual(2, (try world.api().cancelForChat(WREN)).count);
}

test "ended requests are kept for a while, then forgotten" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const old = try world.askFor(WREN, "old");
    _ = try world.decideCard(&old.id, .deny);
    world.pass(approvals_mod.KEEP_ENDED_MS);
    const next = try world.askFor(WREN, "next");
    _ = try world.decideCard(&next.id, .deny);
    try testing.expectError(error.NotFound, world.api().get(arena, &old.id));
    try world.expectState(&next.id, .denied, "denied");
}

test "nothing but an error name is ever logged" {
    // Tests cannot listen to std.log, so this holds the only log line in place.
    const sources = [_][]const u8{ @embedFile("connection_approvals.zig"), @embedFile("connection_approval_rpc.zig"), @embedFile("connection_approval_text.zig") };
    var log_calls: usize = 0;
    for (sources, 0..) |source, index| {
        for ([_][]const u8{ "log.err(", "log.warn(", "log.info(", "log.debug(" }) |call| log_calls += std.mem.count(u8, source, call);
        if (index != 1) try testing.expectEqual(0, std.mem.count(u8, source, "debug.print"));
        try testing.expectEqual(0, std.mem.count(u8, source, "lastError"));
    }
    try testing.expectEqual(1, log_calls);
    try testing.expectEqual(1, std.mem.count(u8, sources[0], "log.warn(\"connection approvals: {s}\", .{@errorName(err)})"));
}

test "a second process on the same store cannot take the same approval" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    var fake: FakeConnection = .{};
    // The next daemon already serves while the last one still answers a call.
    var next = world;
    next.conn = try World.open(world.path);
    defer next.conn.close();
    next.mutex = .{};
    const Taker = struct {
        fn run(w: *World, f: *FakeConnection, id: *const approvals_mod.Id, wins: *std.atomic.Value(usize)) void {
            var run_ = w.api().begin(testing.allocator, id, WREN, f.recheck()) catch return;
            _ = wins.fetchAdd(1, .monotonic);
            run_.deinit();
        }
    };
    for (0..8) |round| {
        var action: [16]u8 = undefined;
        const id = try world.approved(WREN, try std.fmt.bufPrint(&action, "round {d}", .{round}));
        next.book = .{ .recovered = true };
        var wins: std.atomic.Value(usize) = .init(0);
        const a = try std.Thread.spawn(.{}, Taker.run, .{ &world, &fake, &id, &wins });
        const b = try std.Thread.spawn(.{}, Taker.run, .{ &next, &fake, &id, &wins });
        a.join();
        b.join();
        try testing.expectEqual(1, wins.load(.monotonic));
    }
}
