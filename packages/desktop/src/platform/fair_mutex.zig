//! FIFO parking mutex for uncancelable daemon critical sections.

const std = @import("std");

/// Later arrivals cannot reacquire ahead of an already enrolled waiter.
/// Independent mutexes retain independent concurrency. Like the daemon's
/// previous parking lock, acquisition is not a cancellation point.
pub const Mutex = struct {
    next_ticket: std.atomic.Value(u32) = .init(0),
    serving: std.atomic.Value(u32) = .init(0),

    pub fn lock(self: *Mutex) void {
        const ticket = self.next_ticket.fetchAdd(1, .seq_cst);
        var current = self.serving.load(.seq_cst);
        if (current == ticket) return;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        while (current != ticket) {
            io.futexWaitUncancelable(u32, &self.serving.raw, current);
            current = self.serving.load(.acquire);
        }
    }

    pub fn unlock(self: *Mutex) void {
        std.debug.assert(self.serving.load(.monotonic) != self.next_ticket.load(.monotonic));
        const next = self.serving.fetchAdd(1, .seq_cst) +% 1;
        // Fast path: if no waiter has enrolled a ticket beyond ours, skip the
        // futexWake syscall completely. `.seq_cst` pairs with `lock()` so a
        // racing waiter either sees `serving == ticket` or we see `next_ticket != next`.
        if (self.next_ticket.load(.seq_cst) == next) return;
        var threaded = std.Io.Threaded.init_single_threaded;
        // A futex wake need not choose the next ticket. Wake all so a later
        // waiter cannot consume its wake and leave the eligible one parked.
        threaded.io().futexWake(u32, &self.serving.raw, std.math.maxInt(u32));
    }
};

test "fair mutex admits enrolled waiters in order under sustained contention" {
    const Fixture = struct {
        mutex: Mutex = .{},
        order: [16]usize = undefined,
        count: usize = 0,

        fn run(self: *@This(), index: usize) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.order[self.count] = index;
            self.count += 1;
        }
    };
    var fixture: Fixture = .{};
    fixture.mutex.lock();
    var held = true;
    var workers: [16]?std.Thread = @splat(null);
    defer {
        if (held) fixture.mutex.unlock();
        for (workers) |worker| if (worker) |thread| thread.join();
    }
    const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
    for (&workers, 0..) |*worker, index| {
        worker.* = try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, index });
        // Observe enrollment rather than sleeping and guessing thread order.
        while (fixture.mutex.next_ticket.load(.acquire) < index + 2) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.Timeout;
            std.atomic.spinLoopHint();
        }
    }
    fixture.mutex.unlock();
    held = false;
    for (&workers) |*worker| {
        worker.*.?.join();
        worker.* = null;
    }
    try std.testing.expectEqual(workers.len, fixture.count);
    for (fixture.order, 0..) |value, index| try std.testing.expectEqual(index, value);
}
