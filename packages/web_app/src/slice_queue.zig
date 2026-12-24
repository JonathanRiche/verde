//! Decides which file slices are sent now. A phone's system downloader asks for
//! all slices of a file at once, up to 64. Sent together they would take every
//! gateway connection and all finish at the end, so a lost link would cost all of
//! them. One is sent at a time per pass; the rest wait here, each as an open
//! connection without a thread or a connection slot.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.web_slices);

pub const Limits = struct {
    sending: usize = 16,
    sending_per_device: usize = 4,
    /// So many more may stand still without taking a place from the others.
    stalled: usize = 16,
    stalled_per_device: usize = 4,
    waiting: usize = MAX_WAITING,
    /// How long a client may take nothing before its slice counts as stalled,
    /// and before it is ended.
    stalled_ms: i64 = 60 * 1000,
    give_up_ms: i64 = GIVE_UP_MS,
    progress_check_ms: i64 = 5 * 1000,

    /// 256 at most: four downloads of 64 slices, all a phone's core asks for at once.
    pub fn waitingPerDevice(self: Limits) usize {
        return @max(1, self.waiting / 4);
    }

    /// Every waiting request holds one descriptor, so they may use half of what
    /// the process has. Common defaults (1024, or 256 on macOS) are raised first.
    pub fn forProcess() Limits {
        if (std.posix.rlimit_resource == void) return .{};
        var files = std.posix.getrlimit(.NOFILE) catch return .{ .waiting = 128 };
        if (files.cur < 2 * MAX_WAITING and files.cur < files.max) {
            const before = files.cur;
            files.cur = @min(2 * MAX_WAITING, files.max);
            std.posix.setrlimit(.NOFILE, files) catch {
                files.cur = before;
            };
        }
        return .{ .waiting = @intCast(@min(MAX_WAITING, files.cur / 2)) };
    }
};

pub const MAX_WAITING = 1024;
pub const MAX_WAITING_PER_DEVICE = MAX_WAITING / 4;
pub const GIVE_UP_MS = 15 * 60 * 1000;
/// How soon a closed connection is noticed while its request waits.
const HANGUP_CHECK_MS = 250;

/// One request for a slice: its connection, and what its turn needs to check
/// everything again. The pass itself isn't kept, only its digest.
pub const Request = struct {
    stream: std.Io.net.Stream,
    device_id: [32]u8,
    pass: [32]u8,
    from: u64,
    target: []const u8,
};

pub const Place = struct {
    request: Request,
    state: enum { waiting, checking, sending } = .waiting,
    /// The same slice was asked for again; this request is over.
    replaced: bool = false,
    arrival: u64 = 0,
    /// Shared by the waiting slices of a pass. The lowest goes first.
    turn: u64 = 0,
    /// Bytes of the slice the connection has taken so far.
    written: std.atomic.Value(u64) = .init(0),
    /// What the last look at the client's progress saw, and when it last moved.
    seen_written: u64 = 0,
    seen_unread: ?u64 = null,
    unread: u64 = 0,
    moved_ms: i64 = 0,
    /// The client has taken nothing for a while. Not final: it may go on.
    stalled: bool = false,

    fn sameSlice(self: *const Place, request: Request) bool {
        return self.request.from == request.from and self.samePass(request);
    }

    fn samePass(self: *const Place, request: Request) bool {
        return std.mem.eql(u8, &self.request.pass, &request.pass);
    }

    fn sameDevice(self: *const Place, request: Request) bool {
        return std.mem.eql(u8, &self.request.device_id, &request.device_id);
    }
};

/// One request whose turn has come, while it is answered.
pub const Turn = struct {
    queue: *Queue,
    io: std.Io,
    place: *Place,

    /// Whether to refuse it, before anything was sent.
    pub fn replaced(self: Turn) bool {
        self.queue.mutex.lockUncancelable(self.io);
        defer self.queue.mutex.unlock(self.io);
        return self.place.replaced;
    }

    /// Call once the headers are out, and send no more if this returns false: the
    /// slice was asked for again. From here on a repeated request ends the
    /// connection. Not earlier: a proxy that sees it end without an answer
    /// repeats the old request.
    pub fn begin(self: Turn) bool {
        self.queue.mutex.lockUncancelable(self.io);
        defer self.queue.mutex.unlock(self.io);
        if (self.place.replaced) return false;
        self.place.state = .sending;
        self.place.moved_ms = nowMillis(self.io);
        return true;
    }

    pub fn wrote(self: Turn, bytes: usize) void {
        _ = self.place.written.fetchAdd(bytes, .monotonic);
    }
};

pub const Sender = struct {
    context: *anyopaque,
    /// Checks and answers one request whose turn has come. Must call
    /// `Turn.begin` between the headers and the slice. Doesn't close.
    send: *const fn (context: *anyopaque, turn: Turn) void,
    /// Answers a request that gave up its place. Never just close it: a proxy
    /// repeats a request whose connection ended without any answer, and the
    /// repeated one would replace the request that is still wanted.
    refuse: *const fn (io: std.Io, stream: std.Io.net.Stream) void,
};

pub const Queue = struct {
    allocator: std.mem.Allocator,
    sender: Sender,
    limits: Limits = .{},
    /// The gateway's own port, to find its connections in the system's list.
    port: u16 = 0,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Event = .unset,
    /// Waiting and sending. An entry leaves the list, under the mutex, before
    /// its connection is closed, so a listed descriptor is never a reused one.
    places: std.ArrayList(*Place) = .empty,
    counter: u64 = 0,
    progress_checked_ms: i64 = 0,
    closed: bool = false,

    /// Starts slices until canceled, then ends every request it still holds.
    pub fn run(self: *Queue, io: std.Io) void {
        var senders: std.Io.Group = .init;
        defer self.close(io);
        defer senders.cancel(io);
        while (true) {
            self.changed.reset();
            const next_look_ms = self.startNext(io, &senders) catch return;
            if (next_look_ms) |ms| {
                self.changed.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return,
                };
            } else self.changed.wait(io) catch return;
        }
    }

    /// Takes over the connection unless it fails. The caller has checked the
    /// request already, so nothing refusable waits.
    pub fn enter(self: *Queue, io: std.Io, request: Request) !void {
        const place = try self.allocator.create(Place);
        errdefer self.allocator.destroy(place);
        place.* = .{ .request = request };
        place.request.target = try self.allocator.dupe(u8, request.target);
        errdefer self.allocator.free(place.request.target);
        const dropped = dropped: {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            if (self.closed) return error.SliceQueueClosed;
            try self.places.ensureUnusedCapacity(self.allocator, 1);
            const dropped = try self.makeRoomLocked(io, request);
            // Last, so that a refused request ends nothing.
            for (self.places.items) |other| {
                if (other.replaced or !other.sameSlice(request)) continue;
                other.replaced = true;
                if (other.state == .sending) other.request.stream.shutdown(io, .both) catch {};
            }
            place.arrival = self.nextLocked();
            place.turn = for (self.places.items) |other| {
                if (other.state == .waiting and other.samePass(request)) break other.turn;
            } else place.arrival;
            self.places.appendAssumeCapacity(place);
            break :dropped dropped;
        };
        self.changed.set(io);
        if (dropped) |old| {
            self.sender.refuse(io, old.request.stream);
            self.free(io, old);
        }
    }

    /// Takes the older waiting request for the same slice off the list. Without
    /// one, a device at its limit gives up its own oldest: those are most likely
    /// requests of a link it has lost, and refusing the new one would use up the
    /// phone's retries. Only a queue full of other devices refuses.
    fn makeRoomLocked(self: *Queue, io: std.Io, request: Request) !?*Place {
        for (self.places.items, 0..) |place, index| {
            if (place.state == .waiting and place.sameSlice(request)) return self.places.swapRemove(index);
        }
        var held = self.countWaiting(request);
        if (held.device >= self.limits.waitingPerDevice() or held.all >= self.limits.waiting) {
            self.dropClosedLocked(io);
            held = self.countWaiting(request);
        }
        if (held.device >= self.limits.waitingPerDevice()) return self.places.swapRemove(held.oldest);
        if (held.all >= self.limits.waiting) return error.SliceQueueFull;
        return null;
    }

    fn countWaiting(self: *const Queue, request: Request) struct { all: usize, device: usize, oldest: usize } {
        var all: usize = 0;
        var device: usize = 0;
        var oldest: usize = 0;
        for (self.places.items, 0..) |place, index| {
            if (place.state != .waiting) continue;
            all += 1;
            if (!place.sameDevice(request)) continue;
            if (device == 0 or place.arrival < self.places.items[oldest].arrival) oldest = index;
            device += 1;
        }
        return .{ .all = all, .device = device, .oldest = oldest };
    }

    /// Returns when to look again at the latest, null when nothing is open.
    fn startNext(self: *Queue, io: std.Io, senders: *std.Io.Group) !?i64 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.dropClosedLocked(io);
        self.checkProgressLocked(io);
        while (self.nextPlaceLocked()) |place| {
            place.state = .checking;
            senders.concurrent(io, serve, .{ self, io, place }) catch |err| {
                log.err("unable to start a slice: {s}", .{@errorName(err)});
                place.state = .waiting;
                return HANGUP_CHECK_MS;
            };
            // The pass goes to the back, behind every pass that waits now.
            const turn = self.nextLocked();
            for (self.places.items) |other| {
                if (other.state == .waiting and other.samePass(place.request)) other.turn = turn;
            }
        }
        for (self.places.items) |place| if (place.state == .waiting) return @min(HANGUP_CHECK_MS, self.limits.progress_check_ms);
        return if (self.places.items.len > 0) self.limits.progress_check_ms else null;
    }

    /// The first pass in line that may send, and its lowest slice.
    fn nextPlaceLocked(self: *const Queue) ?*Place {
        var best: ?*Place = null;
        for (self.places.items) |place| {
            if (place.state != .waiting) continue;
            if (best) |b| if (place.turn > b.turn or (place.turn == b.turn and place.request.from > b.request.from)) continue;
            if (self.maySendLocked(place)) best = place;
        }
        return best;
    }

    fn maySendLocked(self: *const Queue, place: *const Place) bool {
        var all: usize = 0;
        var device: usize = 0;
        var all_stalled: usize = 0;
        var device_stalled: usize = 0;
        for (self.places.items) |other| {
            if (other.state == .waiting) continue;
            // One that was replaced is ending: its successor needn't wait for it.
            if (!other.replaced and other.samePass(place.request)) return false;
            const same: usize = @intFromBool(other.sameDevice(place.request));
            if (other.stalled) {
                all_stalled += 1;
                device_stalled += same;
            } else {
                all += 1;
                device += same;
            }
        }
        // A phone may have left them behind when it lost its link: a download
        // started again has a new pass and replaces nothing. Beyond their own
        // limits they count like the others.
        return all + (all_stalled -| self.limits.stalled) < self.limits.sending and
            device + (device_stalled -| self.limits.stalled_per_device) < self.limits.sending_per_device;
    }

    /// Notes which clients still take data. A slice moves when the connection takes
    /// more of it, or when the client reads something it was already given. The
    /// second needs the system's list: the connection takes nothing more until
    /// the reader, in practice a proxy with megabytes of buffer, has emptied a good part of
    /// it, which takes minutes on a slow link.
    fn checkProgressLocked(self: *Queue, io: std.Io) void {
        const now = nowMillis(io);
        if (now - self.progress_checked_ms < self.limits.progress_check_ms) return;
        self.progress_checked_ms = now;
        // Errors are skipped below. A skipped cancellation would never come again,
        // and stopping would hang.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        var quiet = false;
        for (self.places.items) |place| {
            if (place.state != .sending) continue;
            const written = place.written.load(.monotonic);
            if (written != place.seen_written) {
                place.seen_written = written;
                place.seen_unread = null;
                place.moved_ms = now;
            } else quiet = true;
            place.unread = 0;
        }
        if (quiet) self.countUnreadLocked(io);
        for (self.places.items) |place| {
            if (place.state != .sending) continue;
            if (place.seen_unread != place.unread) {
                if (place.seen_unread != null) place.moved_ms = now;
                place.seen_unread = place.unread;
            }
            place.stalled = now - place.moved_ms >= self.limits.stalled_ms;
            if (now - place.moved_ms >= self.limits.give_up_ms) place.request.stream.shutdown(io, .both) catch {};
        }
    }

    /// What lies unread between the gateway and each client: Linux lists both ends
    /// of a local connection, and every client of the gateway is local.
    fn countUnreadLocked(self: *Queue, io: std.Io) void {
        if (builtin.os.tag != .linux) return;
        for ([_][]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |path| {
            const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch continue;
            defer file.close(io);
            var buffer: [16 * 1024]u8 = undefined;
            var reader = file.reader(io, &buffer);
            while (reader.interface.takeDelimiter('\n') catch null) |line| {
                const connection = Connection.parse(line) orelse continue;
                for (self.places.items) |place| {
                    if (place.state != .sending) continue;
                    const client = place.request.stream.socket.address.getPort();
                    // Ports are enough: a stray match can only make a stalled slice look alive.
                    if ((connection.local == self.port and connection.remote == client) or
                        (connection.local == client and connection.remote == self.port)) place.unread += connection.queued;
                }
            }
        }
    }

    fn serve(self: *Queue, io: std.Io, place: *Place) void {
        self.sender.send(self.sender.context, .{ .queue = self, .io = io, .place = place });
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            _ = self.places.swapRemove(std.mem.indexOfScalar(*Place, self.places.items, place).?);
        }
        self.free(io, place);
        self.changed.set(io);
    }

    /// Frees the places of waiting requests whose peer is gone.
    fn dropClosedLocked(self: *Queue, io: std.Io) void {
        if (builtin.os.tag == .windows) return;
        // Linux reports a peer that closed only as RDHUP; elsewhere HUP covers it.
        const closed: i16 = std.posix.POLL.HUP | if (builtin.os.tag == .linux) 0x2000 else 0;
        var polled: [MAX_WAITING]std.posix.pollfd = undefined;
        var count: usize = 0;
        for (self.places.items) |place| {
            if (place.state != .waiting) continue;
            polled[count] = .{ .fd = place.request.stream.socket.handle, .events = closed, .revents = 0 };
            count += 1;
        }
        if (count == 0 or (std.posix.poll(polled[0..count], 0) catch return) == 0) return;
        var kept: usize = 0;
        var index: usize = 0;
        for (self.places.items) |place| {
            if (place.state == .waiting) {
                defer index += 1;
                if (polled[index].revents != 0) {
                    self.free(io, place);
                    continue;
                }
            }
            self.places.items[kept] = place;
            kept += 1;
        }
        self.places.shrinkRetainingCapacity(kept);
    }

    /// Nothing is sending any more: only waiting requests are left.
    fn close(self: *Queue, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        for (self.places.items) |place| self.free(io, place);
        self.places.clearAndFree(self.allocator);
    }

    fn free(self: *Queue, io: std.Io, place: *Place) void {
        place.request.stream.close(io);
        self.allocator.free(place.request.target);
        self.allocator.destroy(place);
    }

    fn nextLocked(self: *Queue) u64 {
        self.counter += 1;
        return self.counter;
    }
};

/// A line of `/proc/net/tcp`: `0: 0100007F:1A7F 0100007F:E3C4 01 <sent>:<received> ...`.
const Connection = struct {
    local: u16,
    remote: u16,
    /// Not yet accepted by the other end, and not yet read by this one.
    queued: u64,

    fn parse(line: []const u8) ?Connection {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        _ = words.next();
        const local = pair(words.next() orelse return null) orelse return null;
        const remote = pair(words.next() orelse return null) orelse return null;
        _ = words.next();
        const queues = pair(words.next() orelse return null) orelse return null;
        return .{
            .local = std.fmt.parseInt(u16, local[1], 16) catch return null,
            .remote = std.fmt.parseInt(u16, remote[1], 16) catch return null,
            .queued = @as(u64, std.fmt.parseInt(u32, queues[0], 16) catch return null) + (std.fmt.parseInt(u32, queues[1], 16) catch return null),
        };
    }

    fn pair(word: []const u8) ?[2][]const u8 {
        const colon = std.mem.indexOfScalar(u8, word, ':') orelse return null;
        return .{ word[0..colon], word[colon + 1 ..] };
    }
};

/// Stands still while the computer sleeps, so nothing looks stalled afterwards.
fn nowMillis(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Requests over real loopback connections. The sender writes "s" once a slice
/// is under way and ends when its client writes or leaves; "r" is a refusal. A
/// slice of pass "W" is endless data instead.
const TestQueue = struct {
    const t = std.testing;
    const io = std.testing.io;

    listener: std.Io.net.Server,
    queue: Queue,
    group: std.Io.Group = .init,

    fn init(limits: Limits) !TestQueue {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try address.listen(io, .{});
        return .{
            .listener = listener,
            .queue = .{ .allocator = t.allocator, .limits = limits, .port = listener.socket.address.getPort(), .sender = .{ .context = undefined, .send = send, .refuse = refuse } },
        };
    }

    fn deinit(self: *TestQueue) void {
        self.group.cancel(io);
        self.queue.close(io);
        self.listener.deinit(io);
    }

    fn send(_: *anyopaque, turn: Turn) void {
        const stream = turn.place.request.stream;
        if (turn.replaced()) return refuse(io, stream);
        say(stream, "s");
        if (!turn.begin()) return;
        if (turn.place.request.pass[0] == 'W') {
            const data: [4096]u8 = @splat('w');
            var writer = stream.writer(io, &.{});
            while (true) {
                writer.interface.writeAll(&data) catch return;
                turn.wrote(data.len);
            }
        }
        var buffer: [1]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        _ = reader.interface.takeByte() catch {};
    }

    fn refuse(_: std.Io, stream: std.Io.net.Stream) void {
        say(stream, "r");
    }

    fn say(stream: std.Io.net.Stream, byte: []const u8) void {
        var writer = stream.writer(io, &.{});
        writer.interface.writeAll(byte) catch {};
    }

    fn connect(self: *TestQueue) ![2]std.Io.net.Stream {
        const client = try self.listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        return .{ client, try self.listener.accept(io) };
    }

    /// Asks for a slice and returns the client's end.
    fn ask(self: *TestQueue, device: u8, pass: u8, from: u64) !std.Io.net.Stream {
        const client, const served = try self.connect();
        errdefer client.close(io);
        errdefer served.close(io);
        try self.queue.enter(io, .{ .stream = served, .device_id = @splat(device), .pass = @splat(pass), .from = from, .target = "/api/file" });
        return client;
    }

    /// The next byte, 0 when the connection has ended, null when nothing comes.
    fn next(client: std.Io.net.Stream, timeout_ms: i32) !?u8 {
        var polled = [_]std.posix.pollfd{.{ .fd = client.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&polled, timeout_ms) == 0) return null;
        var buffer: [1]u8 = undefined;
        var reader = client.reader(io, &buffer);
        return reader.interface.takeByte() catch 0;
    }

    fn expect(expected: ?u8, client: std.Io.net.Stream) !void {
        try t.expectEqual(expected, try next(client, if (expected == null) 40 else 5_000));
    }

    fn finish(client: std.Io.net.Stream) !void {
        say(client, "x");
        try expect(0, client);
    }

    fn waiting(self: *TestQueue) usize {
        self.queue.mutex.lockUncancelable(io);
        defer self.queue.mutex.unlock(io);
        return self.queue.countWaiting(.{ .stream = undefined, .device_id = @splat(0), .pass = undefined, .from = 0, .target = "" }).all;
    }
};

test "one slice of a pass is sent at a time, the lowest first, and passes take turns" {
    const io = std.testing.io;
    var q = try TestQueue.init(.{ .sending = 1 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const a16 = try q.ask('p', 'a', 16);
    defer a16.close(io);
    try TestQueue.expect('s', a16);
    const a24 = try q.ask('p', 'a', 24);
    defer a24.close(io);
    const a8 = try q.ask('p', 'a', 8);
    defer a8.close(io);
    const b0 = try q.ask('p', 'b', 0);
    defer b0.close(io);
    const b8 = try q.ask('p', 'b', 8);
    defer b8.close(io);
    const order = [_]std.Io.net.Stream{ a16, a8, b0, a24, b8 };
    for (order, 0..) |current, index| {
        if (index > 0) try TestQueue.expect('s', current);
        for (order[index + 1 ..]) |later| try TestQueue.expect(null, later);
        try TestQueue.finish(current);
    }

    // With room to spare, a pass still sends only one.
    var free = try TestQueue.init(.{});
    defer free.deinit();
    try free.group.concurrent(io, Queue.run, .{ &free.queue, io });
    const first = try free.ask('p', 'a', 0);
    defer first.close(io);
    const second = try free.ask('p', 'a', 8);
    defer second.close(io);
    try TestQueue.expect('s', first);
    try TestQueue.expect(null, second);
    try TestQueue.finish(first);
    try TestQueue.expect('s', second);
}

test "slices sent at once are limited in total and per phone, in arrival order" {
    const t = std.testing;
    const io = t.io;
    const defaults: Limits = .{};
    try t.expectEqual([4]usize{ 16, 4, 1024, 256 }, .{ defaults.sending, defaults.sending_per_device, defaults.waiting, defaults.waitingPerDevice() });
    const actual = Limits.forProcess();
    const files = try std.posix.getrlimit(.NOFILE);
    try t.expect(actual.waiting <= files.cur / 2 and actual.waiting > 0);

    var q = try TestQueue.init(.{ .sending = 3, .sending_per_device = 2 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const Ask = struct { device: u8, pass: u8 };
    var clients: [6]std.Io.net.Stream = undefined;
    for ([_]Ask{ .{ .device = 'p', .pass = 1 }, .{ .device = 'p', .pass = 2 }, .{ .device = 'p', .pass = 3 }, .{ .device = 't', .pass = 4 }, .{ .device = 't', .pass = 5 }, .{ .device = 'u', .pass = 6 } }, 0..) |ask, index|
        clients[index] = try q.ask(ask.device, ask.pass, 0);
    defer for (clients) |client| client.close(io);
    // The phone's third pass waits although one more could be sent.
    for ([_]?u8{ 's', 's', null, 's', null, null }, clients) |expected, client| try TestQueue.expect(expected, client);
    // Its turn came before the others', so it's next once the phone has room.
    try TestQueue.finish(clients[0]);
    for ([_]?u8{ 's', null, null }, [_]std.Io.net.Stream{ clients[2], clients[4], clients[5] }) |expected, client| try TestQueue.expect(expected, client);
    try TestQueue.finish(clients[1]);
    for ([_]?u8{ 's', null }, clients[4..6]) |expected, client| try TestQueue.expect(expected, client);
    try TestQueue.finish(clients[3]);
    try TestQueue.expect('s', clients[5]);
}

test "a repeated request replaces the older one, waiting or sending" {
    const t = std.testing;
    const io = t.io;
    var q = try TestQueue.init(.{});
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    var sending = try q.ask('p', 'a', 0);
    defer sending.close(io);
    try TestQueue.expect('s', sending);
    const waiting = try q.ask('p', 'a', 8);
    defer waiting.close(io);
    const again = try q.ask('p', 'a', 8);
    defer again.close(io);
    // Answered, not only closed: a proxy would repeat it.
    try TestQueue.expect('r', waiting);
    try TestQueue.expect(0, waiting);
    // Another pass, or another slice, is none of its business.
    const other = try q.ask('p', 'b', 0);
    defer other.close(io);
    try TestQueue.expect('s', other);
    // Descriptor numbers are reused at once here: ending the wrong one would
    // take the "s" away from a later request.
    for (0..100) |_| {
        const newer = try q.ask('p', 'a', 0);
        errdefer newer.close(io);
        try TestQueue.expect('s', newer);
        try TestQueue.expect(0, sending);
        sending.close(io);
        sending = newer;
    }
    try TestQueue.expect(null, again);
    try TestQueue.expect(null, other);
    try TestQueue.finish(sending);
    try TestQueue.expect('s', again);

    // Replaced while its turn is being checked: it learns that before sending.
    var idle = try TestQueue.init(.{});
    defer idle.deinit();
    const checked = try idle.ask('p', 'a', 0);
    defer checked.close(io);
    const place = idle.queue.places.items[0];
    place.state = .checking;
    const newest = try idle.ask('p', 'a', 0);
    defer newest.close(io);
    try TestQueue.expect(null, checked);
    const old: Turn = .{ .queue = &idle.queue, .io = io, .place = place };
    try t.expect(old.replaced() and !old.begin());
    try t.expect(idle.queue.nextPlaceLocked().? != place);
    const current: Turn = .{ .queue = &idle.queue, .io = io, .place = idle.queue.places.items[1] };
    try t.expect(!current.replaced() and current.begin());
}

test "a closed connection gives its place back while it waits" {
    const t = std.testing;
    const io = t.io;
    var q = try TestQueue.init(.{ .sending = 1 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const sending = try q.ask('p', 'a', 0);
    defer sending.close(io);
    try TestQueue.expect('s', sending);
    for (1..20) |from| (try q.ask('p', 'a', from)).close(io);
    const kept = try q.ask('p', 'a', 99);
    defer kept.close(io);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5_000;
    while (q.waiting() > 1) {
        try t.expect(std.Io.Clock.awake.now(io).toMilliseconds() < deadline);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try TestQueue.expect(null, kept);
    try TestQueue.finish(sending);
    try TestQueue.expect('s', kept);
}

test "a phone that waits with too many requests loses its own oldest" {
    const t = std.testing;
    const io = t.io;
    // Eight may wait, two per phone. Nothing is sent.
    var q = try TestQueue.init(.{ .waiting = 8 });
    defer q.deinit();
    var clients: std.ArrayList(std.Io.net.Stream) = .empty;
    defer clients.deinit(t.allocator);
    defer for (clients.items) |client| client.close(io);
    for ([_]u64{ 0, 8, 16 }) |from| try clients.append(t.allocator, try q.ask('p', 'a', from));
    try TestQueue.expect('r', clients.items[0]);
    try TestQueue.expect(null, clients.items[1]);
    try TestQueue.expect(null, clients.items[2]);
    // One that has gone makes room before one that still waits does.
    (try q.ask('p', 'b', 0)).close(io);
    try TestQueue.expect('r', clients.items[1]);
    try clients.append(t.allocator, try q.ask('p', 'b', 8));
    try TestQueue.expect(null, clients.items[2]);

    for ([_]u8{ 'q', 'r', 's' }) |device| for ([_]u64{ 0, 8 }) |from| try clients.append(t.allocator, try q.ask(device, device, from));
    try t.expectEqual(8, q.waiting());
    // Full of other phones: refused, and nobody pays for it.
    try t.expectError(error.SliceQueueFull, q.ask('z', 'z', 0));
    for (clients.items[2..]) |client| try TestQueue.expect(null, client);
    // A repeated slice needs no room.
    try clients.append(t.allocator, try q.ask('s', 's', 8));
    try t.expectEqual(8, q.waiting());
}

test "stopping ends every waiting and sending request at once" {
    const t = std.testing;
    const io = t.io;
    // Looking at the clients' progress all the time, which a stop has to interrupt.
    var q = try TestQueue.init(.{ .progress_check_ms = 0 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    var clients: [100]std.Io.net.Stream = undefined;
    for (&clients, 0..) |*client, index| client.* = try q.ask('p', @intCast(index % 4), index);
    defer for (clients) |client| client.close(io);
    for (clients[0..4]) |client| try TestQueue.expect('s', client);
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    q.group.cancel(io);
    try t.expect(std.Io.Clock.awake.now(io).toMilliseconds() - start < 1_000);
    for (clients) |client| try TestQueue.expect(0, client);
    try t.expectError(error.SliceQueueClosed, q.ask('p', 'a', 0));
}

test "a stalled slice makes room for others, up to a limit, until it moves again" {
    const io = std.testing.io;
    // Their clients read the "s" and nothing more comes.
    var q = try TestQueue.init(.{ .sending_per_device = 1, .stalled_per_device = 1, .progress_check_ms = 10, .stalled_ms = 600 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const first = try q.ask('p', 1, 0);
    defer first.close(io);
    try TestQueue.expect('s', first);
    const same_pass = try q.ask('p', 1, 8);
    defer same_pass.close(io);
    const second = try q.ask('p', 2, 0);
    defer second.close(io);
    try TestQueue.expect(null, second);
    try TestQueue.expect('s', second);
    // Both stand still now, and only one goes uncounted.
    const third = try q.ask('p', 3, 0);
    defer third.close(io);
    try std.testing.expectEqual(null, try TestQueue.next(third, 1_000));
    try TestQueue.expect(null, same_pass);
    // Neither was ended.
    try TestQueue.finish(second);
    try TestQueue.expect('s', third);
    try TestQueue.finish(first);

    // Total limit: four phones' stalled slices don't hold up a fifth phone.
    var all = try TestQueue.init(.{ .sending = 4, .stalled = 4, .progress_check_ms = 10, .stalled_ms = 100 });
    defer all.deinit();
    try all.group.concurrent(io, Queue.run, .{ &all.queue, io });
    var stuck: [4]std.Io.net.Stream = undefined;
    for (&stuck, 0..) |*client, index| client.* = try all.ask(@intCast(index), @intCast(index), 0);
    defer for (stuck) |client| client.close(io);
    const fifth = try all.ask('z', 'z', 0);
    defer fifth.close(io);
    try TestQueue.expect('s', fifth);
}

test "a client that reads slowly isn't stalled, however full the buffers are" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var q = try TestQueue.init(.{ .sending_per_device = 1, .progress_check_ms = 10, .stalled_ms = 800 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const slow = try q.ask('p', 'W', 0);
    defer slow.close(io);
    try TestQueue.expect('s', slow);
    const other = try q.ask('p', 'b', 0);
    defer other.close(io);
    var buffer: [1024]u8 = undefined;
    var reader = slow.reader(io, &buffer);
    const read = struct {
        fn some(r: *std.Io.net.Stream.Reader, client: std.Io.net.Stream) !?u8 {
            for (0..30) |_| {
                _ = try r.interface.take(1024);
                if (try TestQueue.next(client, 40)) |byte| return byte;
            }
            return null;
        }
    }.some;
    // 30 KiB in more than a second: far too little for the connection to take more.
    try t.expectEqual(null, try read(&reader, other));
    const place = q.queue.places.items[0];
    const written = place.written.load(.monotonic);
    try t.expectEqual(null, try read(&reader, other));
    try t.expectEqual(written, place.written.load(.monotonic));
    // It stops: the other one may start.
    try TestQueue.expect('s', other);
    // It goes on: it counts again, so the next has to wait although it could start before.
    _ = try reader.interface.take(1024);
    const deadline = nowMillis(io) + 5_000;
    while (stalled: {
        try q.queue.mutex.lock(io);
        defer q.queue.mutex.unlock(io);
        break :stalled place.stalled;
    }) {
        try t.expect(nowMillis(io) < deadline);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try TestQueue.finish(other);
    const next = try q.ask('p', 'c', 0);
    defer next.close(io);
    try t.expectEqual(null, try read(&reader, next));
    try TestQueue.expect('s', next);
}

test "a client that takes nothing for too long is ended" {
    const io = std.testing.io;
    var q = try TestQueue.init(.{ .progress_check_ms = 10, .stalled_ms = 50, .give_up_ms = 200 });
    defer q.deinit();
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    const stuck = try q.ask('p', 'a', 0);
    defer stuck.close(io);
    try TestQueue.expect('s', stuck);
    const next = try q.ask('p', 'a', 8);
    defer next.close(io);
    try TestQueue.expect(0, stuck);
    try TestQueue.expect('s', next);
}

test "a connection leaves the list before it is closed" {
    const t = std.testing;
    const Hook = struct {
        var queue: *Queue = undefined;
        var closed: usize = 0;
        var listed: usize = 0;

        fn netClose(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
            // Under the mutex, nobody else can use the list anyway.
            if (queue.mutex.tryLock()) {
                defer queue.mutex.unlock(t.io);
                closed += 1;
                for (queue.places.items) |place| {
                    if (place.request.stream.socket.handle == sockets[0].handle) listed += 1;
                }
            }
            t.io.vtable.netClose(userdata, sockets);
        }
    };
    var vtable = t.io.vtable.*;
    vtable.netClose = Hook.netClose;
    const io: std.Io = .{ .userdata = t.io.userdata, .vtable = &vtable };
    var q = try TestQueue.init(.{});
    defer q.deinit();
    Hook.queue = &q.queue;
    try q.group.concurrent(io, Queue.run, .{ &q.queue, io });
    for (0..20) |from| {
        const client = try q.ask('p', 'a', from);
        defer client.close(t.io);
        try TestQueue.expect('s', client);
        try TestQueue.finish(client);
    }
    try t.expect(Hook.closed > 0);
    try t.expectEqual(0, Hook.listed);
}

test "the system's list of connections is read" {
    const t = std.testing;
    const line = "   0: 0100007F:1A7F 0100007F:E3C4 01 00000010:00000A00 00:00000000 00000000  1000        0 12345 1";
    try t.expectEqual(Connection{ .local = 0x1A7F, .remote = 0xE3C4, .queued = 0xA10 }, Connection.parse(line).?);
    for ([_][]const u8{ "", "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when", "0: 0100007F:1A7F" }) |bad|
        try t.expect(Connection.parse(bad) == null);
}
