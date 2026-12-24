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
    waiting: usize = MAX_WAITING,

    /// 256 at most: four downloads of 64 slices, all a phone's core asks for at once.
    fn waitingPerDevice(self: Limits) usize {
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

pub const Sender = struct {
    context: *anyopaque,
    /// Checks and answers one request whose turn has come. Must call
    /// `Queue.begin` before the first byte of the slice. Doesn't close.
    send: *const fn (context: *anyopaque, io: std.Io, queue: *Queue, place: *Place) void,
    /// Answers a request that gave up its place. Never just close it: a proxy
    /// repeats a request whose connection ended without any answer, and the
    /// repeated one would replace the request that is still wanted.
    refuse: *const fn (io: std.Io, stream: std.Io.net.Stream) void,
};

pub const Queue = struct {
    allocator: std.mem.Allocator,
    sender: Sender,
    limits: Limits = .{},
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Event = .unset,
    /// Waiting and sending. An entry leaves the list, under the mutex, before
    /// its connection is closed, so a listed descriptor is never a reused one.
    places: std.ArrayList(*Place) = .empty,
    counter: u64 = 0,
    closed: bool = false,

    /// Starts slices until canceled, then ends every request it still holds.
    pub fn run(self: *Queue, io: std.Io) void {
        var senders: std.Io.Group = .init;
        defer self.close(io);
        defer senders.cancel(io);
        while (true) {
            self.changed.reset();
            const waiting = self.startNext(io, &senders) catch return;
            if (waiting) {
                self.changed.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(HANGUP_CHECK_MS), .clock = .awake } }) catch |err| switch (err) {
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

    /// Whether the slice may be sent now. False: it was asked for again, by a
    /// request that is already in the queue.
    pub fn begin(self: *Queue, io: std.Io, place: *Place) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (place.replaced) return false;
        place.state = .sending;
        return true;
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

    /// Returns whether requests are left waiting.
    fn startNext(self: *Queue, io: std.Io, senders: *std.Io.Group) !bool {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.dropClosedLocked(io);
        while (self.nextPlaceLocked()) |place| {
            place.state = .checking;
            senders.concurrent(io, serve, .{ self, io, place }) catch |err| {
                log.err("unable to start a slice: {s}", .{@errorName(err)});
                place.state = .waiting;
                return true;
            };
            // The pass goes to the back, behind every pass that waits now.
            const turn = self.nextLocked();
            for (self.places.items) |other| {
                if (other.state == .waiting and other.samePass(place.request)) other.turn = turn;
            }
        }
        for (self.places.items) |place| if (place.state == .waiting) return true;
        return false;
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
        for (self.places.items) |other| {
            if (other.state == .waiting) continue;
            all += 1;
            if (other.sameDevice(place.request)) device += 1;
            // One that was replaced is ending: its successor needn't wait for it.
            if (!other.replaced and other.samePass(place.request)) return false;
        }
        return all < self.limits.sending and device < self.limits.sending_per_device;
    }

    fn serve(self: *Queue, io: std.Io, place: *Place) void {
        self.sender.send(self.sender.context, io, self, place);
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

/// Requests over real loopback connections. The sender writes "s" once a slice
/// is under way and ends when its client writes or leaves; "r" is a refusal.
const TestQueue = struct {
    const t = std.testing;
    const io = std.testing.io;

    listener: std.Io.net.Server,
    queue: Queue,
    group: std.Io.Group = .init,

    fn init(limits: Limits) !TestQueue {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{
            .listener = try address.listen(io, .{}),
            .queue = .{ .allocator = t.allocator, .limits = limits, .sender = .{ .context = undefined, .send = send, .refuse = refuse } },
        };
    }

    fn deinit(self: *TestQueue) void {
        self.group.cancel(io);
        self.queue.close(io);
        self.listener.deinit(io);
    }

    fn send(_: *anyopaque, _: std.Io, queue: *Queue, place: *Place) void {
        const stream = place.request.stream;
        if (!queue.begin(io, place)) return refuse(io, stream);
        say(stream, "s");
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
    try t.expect(!idle.queue.begin(io, place));
    try t.expect(idle.queue.nextPlaceLocked().? != place);
    try t.expect(idle.queue.begin(io, idle.queue.places.items[1]));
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
    var q = try TestQueue.init(.{});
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
