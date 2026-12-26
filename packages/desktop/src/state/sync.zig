//! Small synchronization wrappers shared by state substates.

const std = @import("std");

pub const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn lock(self: *Mutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

/// Parks the waiter in the operating system. Change what is waited for under
/// the mutex, then broadcast; `wait` may return without a broadcast.
pub const Condition = struct {
    /// Bumped by every broadcast. A waiter reads it before it gives up the
    /// mutex, so a broadcast from then on keeps it from going to sleep.
    epoch: std.atomic.Value(u32) = .init(0),

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        const epoch = self.epoch.load(.acquire);
        mutex.unlock();
        defer mutex.lock();
        var threaded = std.Io.Threaded.init_single_threaded;
        threaded.io().futexWaitUncancelable(u32, &self.epoch.raw, epoch);
    }

    pub fn broadcast(self: *Condition) void {
        _ = self.epoch.fetchAdd(1, .release);
        var threaded = std.Io.Threaded.init_single_threaded;
        threaded.io().futexWake(u32, &self.epoch.raw, std.math.maxInt(u32));
    }
};

test "waiting on a condition sleeps until it is broadcast" {
    const Fixture = struct {
        mutex: Mutex = .{},
        condition: Condition = .{},
        waiting: bool = false,
        ready: bool = false,
        done: std.atomic.Value(bool) = .init(false),
        wakes: usize = 0,

        fn run(self: *@This()) void {
            self.mutex.lock();
            self.waiting = true;
            while (!self.ready) {
                self.condition.wait(&self.mutex);
                self.wakes += 1;
            }
            self.mutex.unlock();
            self.done.store(true, .release);
        }
    };
    const io = std.testing.io;
    var fixture: Fixture = .{};
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    while (true) {
        fixture.mutex.lock();
        const waiting = fixture.waiting;
        fixture.mutex.unlock();
        if (waiting) break;
        std.atomic.spinLoopHint();
    }
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    fixture.mutex.lock();
    fixture.ready = true;
    fixture.condition.broadcast();
    fixture.mutex.unlock();
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 5 * std.time.ns_per_s;
    while (!fixture.done.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) @panic("the broadcast was lost");
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    thread.join();
    // One for the broadcast; an operating system may add a stray one.
    try std.testing.expect(fixture.wakes < 10);
}

test "a broadcast right before the wait begins is not lost" {
    const ROUNDS = 20_000;
    const Fixture = struct {
        mutex: Mutex = .{},
        condition: Condition = .{},
        turn: usize = 0,
        progress: std.atomic.Value(usize) = .init(0),

        /// Two threads hand the turn back and forth, so every round broadcasts
        /// close to the moment the other side goes to sleep.
        fn run(self: *@This(), side: usize) void {
            for (0..ROUNDS) |_| {
                self.mutex.lock();
                while (self.turn % 2 != side) self.condition.wait(&self.mutex);
                self.turn += 1;
                self.condition.broadcast();
                self.mutex.unlock();
                _ = self.progress.fetchAdd(1, .release);
            }
        }
    };
    const io = std.testing.io;
    var fixture: Fixture = .{};
    const threads = [_]std.Thread{
        try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, 0 }),
        try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, 1 }),
    };
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 30 * std.time.ns_per_s;
    while (fixture.progress.load(.acquire) < 2 * ROUNDS) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) @panic("a broadcast was lost");
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    for (threads) |thread| thread.join();
}
