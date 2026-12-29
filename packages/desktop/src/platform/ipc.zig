//! Bounded local request/response transport for live-control protocols.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("platform_runtime");
const peer_process = @import("peer_process.zig");

const windows = std.os.windows;

pub const DEFAULT_MAX_MESSAGE_BYTES: usize = 256 * 1024;
pub const DEFAULT_MAX_RESPONSE_BYTES: usize = 16 * 1024 * 1024;
pub const DEFAULT_TIMEOUT_MS: u32 = 5000;
const WINDOWS_PIPE_BUFFER_BYTES: usize = 64 * 1024;
/// Cancellation normally completes immediately, but a broken driver must not
/// turn a request deadline into an infinite drain. This is the only permitted
/// transport overrun after the shared request deadline expires.
pub const WINDOWS_CANCEL_DRAIN_TIMEOUT_MS: u32 = 250;
const WINDOWS_RETIRED_POLL_INTERVAL_MS: u32 = 100;
const WINDOWS_PIPE_RECREATE_ATTEMPTS: usize = 5;
const WINDOWS_PIPE_RECREATE_BACKOFF_MS: u32 = 25;
const RESPONSE_TOO_LARGE_RESPONSE = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":\"response_too_large\",\"message\":\"response exceeds transport limit\"}}";

// M5-P3 transport concurrency limits (m4m5_decisions Q7). These are real,
// enforced limits — not tuning suggestions — and each exists to bound a
// specific resource:
/// Fixed number of per-connection worker threads. Bounds concurrent in-flight
/// requests so a slow handler can never spawn unbounded threads; no client
/// class (desktop included) gets a reserved slot. Sized for the real client
/// population (GUI display-rate chat/terminal pollers, web gateway, several
/// MCP servers, CLI): at 4 workers the pool measurably saturated and GUI
/// transcript polls queued for seconds, rendering streamed text in chunks.
pub const TRANSPORT_WORKER_COUNT: usize = 24;
/// Bounds accepted-but-unassigned connections. Overflow receives the fast
/// structured busy response below instead of queueing unboundedly.
pub const TRANSPORT_ACCEPT_QUEUE_CAP: usize = 32;
/// At most half the pool may be parked in a long-poll so short requests
/// always find a free worker. This bounds the SHARED total across every
/// parking handler (`core.changes` and `chat.turn.tail wait_ms` share one
/// counter) — per-kind counters would let combined parks consume the whole
/// pool. Handlers that park consult this cap and degrade an over-cap wait to
/// an immediate check (never an error). The cap lives here because it is a
/// property of the worker pool; the enforcement lives with the parking
/// handler, which owns wait semantics.
pub const MAX_PARKED_LONG_POLL_WAITERS: usize = TRANSPORT_WORKER_COUNT / 2;
/// Concurrent folder-browsing handlers (`workspace.directory.list`,
/// `workspace.attach`). Their filesystem calls can block without bound (a
/// macOS privacy prompt, a hung network mount), so at most this many workers
/// may sit in one; over-cap requests answer busy at once and the rest of the
/// pool stays serviceable. Enforced by the handlers, like the park cap.
pub const MAX_DIRECTORY_BROWSE_IN_FLIGHT: usize = 2;
/// Q7 accept-queue overflow reply: `invalid_state` + Error.data.reason="busy".
/// Written before any request byte is read, so the id is necessarily null.
pub const BUSY_RESPONSE = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":\"invalid_state\",\"message\":\"transport worker pool and accept queue are saturated\",\"data\":{\"reason\":\"busy\"}}}";
/// Busy replies must stay fast: the payload fits any socket buffer so this
/// write virtually never blocks, and the short deadline keeps a stalled
/// overflow peer from holding the accept loop hostage.
const BUSY_WRITE_TIMEOUT_MS: u32 = 250;

pub const Options = struct {
    /// Maximum request size. Kept under the historical field name so existing
    /// callers continue to compile while responses use their own larger cap.
    max_message_bytes: usize = DEFAULT_MAX_MESSAGE_BYTES,
    max_response_bytes: usize = DEFAULT_MAX_RESPONSE_BYTES,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    /// Client-side cancellation for long-poll requests. The requesting
    /// thread re-checks it between short receive slices while it waits for
    /// the response and abandons the request with `error.RequestCanceled`,
    /// closing its own socket; another thread only sets the flag. Windows
    /// pipes observe only the deadline.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// Receive granularity while a cancellable request waits for its response.
const CANCEL_POLL_SLICE_MS: u32 = 50;

/// A response plus the authenticated Windows server PID that produced it.
/// Unix transports authenticate through their filesystem endpoint and leave
/// `server_process_id` null.
pub const RequestResult = struct {
    response: []u8,
    server_process_id: ?u32 = null,
};

/// The callback takes ownership of `request` and returns an owned response.
pub const ServerCallbacks = struct {
    context: *anyopaque,
    should_stop: *const fn (context: *anyopaque) bool,
    handle_request: *const fn (context: *anyopaque, request: []u8) anyerror![]u8,
    /// Learns who connected, on the thread that then handles the request and
    /// before that is read: a caller may be gone right after sending it.
    /// Unix transports only.
    on_peer: ?*const fn (context: *anyopaque, peer: peer_process.Peer) void = null,
    /// Runs after the transport has acquired exclusive endpoint ownership.
    /// Servers use this to publish state and start lifetime-dependent workers.
    on_ready: ?*const fn (context: *anyopaque) anyerror!void = null,
    /// Runs after the accept loop exits but BEFORE endpoint teardown defers
    /// (socket unlink, listener close, exclusive lock release). Servers use
    /// this for transfer commit + store close so successor bind cannot race
    /// a pre-transfer snapshot. Invoked on both Unix and Windows serve paths.
    /// M5-P3 ordering guarantee: on_closing fires only after every in-flight
    /// transport worker has been quiesced/joined (see on_draining).
    on_closing: ?*const fn (context: *anyopaque) void = null,
    /// Runs after the accept loop exits, BEFORE in-flight workers are joined
    /// and therefore before on_closing. Servers wake handler-parked waiters
    /// here (e.g. `core.changes` long-polls) so worker quiesce is bounded by
    /// request work rather than by a parked wait. Invoked on every serve exit
    /// path, error returns included.
    on_draining: ?*const fn (context: *anyopaque) void = null,
};

/// Serves newline-delimited messages until the callback requests shutdown.
pub fn serve(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    callbacks: ServerCallbacks,
    options: Options,
) !void {
    if (builtin.os.tag == .windows) return serveWindows(allocator, endpoint, callbacks, options);
    return serveUnix(allocator, endpoint, callbacks, options);
}

/// Sends one newline-delimited request and returns its response without CR/LF.
pub fn requestAlloc(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    request: []const u8,
    options: Options,
) ![]u8 {
    const result = try requestWithPeerAlloc(allocator, endpoint, request, options);
    return result.response;
}

/// Sends a request and returns the authenticated transport peer when the
/// platform exposes one. The caller owns `result.response`.
pub fn requestWithPeerAlloc(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    request: []const u8,
    options: Options,
) !RequestResult {
    if (request.len > options.max_message_bytes) return error.MessageTooLarge;
    const deadline = deadlineFromNow(options.timeout_ms);
    if (builtin.os.tag == .windows) return requestWindowsAlloc(allocator, endpoint, request, options, deadline);
    return .{ .response = try requestUnixAlloc(allocator, endpoint, request, options, deadline) };
}

/// Wakes a listener so it can observe its shutdown flag.
pub fn wake(allocator: std.mem.Allocator, endpoint: []const u8, options: Options) void {
    if (builtin.os.tag == .windows) {
        const connection = openWindowsPipe(allocator, endpoint, deadlineFromNow(options.timeout_ms)) catch return;
        windows.CloseHandle(connection.handle);
        return;
    }

    var threaded = std.Io.Threaded.init_single_threaded;
    const address = std.Io.net.UnixAddress.init(endpoint) catch return;
    const stream = address.connect(threaded.io()) catch return;
    stream.close(threaded.io());
}

fn serveUnix(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    callbacks: ServerCallbacks,
    options: Options,
) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var endpoint_guard = try UnixEndpointGuard.acquire(allocator, io, endpoint);
    defer endpoint_guard.deinit();
    // The lock serializes the probe, reclaim, and bind with every Verde
    // server using this transport, closing the check/unlink/listen TOCTOU.
    try endpoint_guard.reclaimStaleEndpoint();

    const address = try std.Io.net.UnixAddress.init(endpoint);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    endpoint_guard.claimListener();
    // The guard remains held while the listener is live. Re-checking the
    // claim before unlink prevents cleanup from deleting a replacement path.
    defer endpoint_guard.deleteIfOwned();

    // Transfer/store finalization must complete while this process still owns
    // the endpoint — on EVERY exit path, error returns included. Declared
    // after the teardown defers so LIFO runs it first: on_closing, then
    // deleteIfOwned (unlink socket), then listener.deinit, then endpoint_guard
    // deinit (releases exclusive lock).
    defer if (callbacks.on_closing) |on_closing| on_closing(callbacks.context);

    // Bounded per-connection worker pool (M5-P3). Declared AFTER the
    // on_closing defer so LIFO ordering quiesces the pool first: on_draining
    // (wake parked long-poll waiters), worker join, THEN on_closing, then the
    // endpoint teardown defers — on error paths included. Workers start before
    // on_ready, mirroring the pre-M5 shape where the listener existed before
    // on_ready and requests were only processed afterwards.
    var pool: UnixWorkerPool = .{
        .allocator = allocator,
        .callbacks = callbacks,
        .options = options,
    };
    try pool.start();
    defer pool.stopAndJoin();

    if (callbacks.on_ready) |on_ready| try on_ready(callbacks.context);

    while (!callbacks.should_stop(callbacks.context)) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionAborted => continue,
            else => return err,
        };
        var accepted: Accepted = .{ .stream = stream };
        if (callbacks.on_peer != null) accepted.peer = peer_process.ofConnection(stream.socket.handle);
        if (!pool.tryPush(accepted)) {
            accepted.peer.close();
            rejectBusyUnix(io, stream);
        }
    }
}

/// Spin-acquire the queue lock. Critical sections are a handful of pointer
/// moves, so a spin beats parking a worker for them.
fn lockPoolQueue(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

const Accepted = struct { stream: std.Io.net.Stream, peer: peer_process.Peer = .{} };

/// Fixed worker pool + bounded accept queue for the Unix serve loop (Q7).
/// The accept loop stays the single accept() caller; workers only consume
/// accepted streams, so first-bind endpoint ownership semantics are unchanged.
const UnixWorkerPool = struct {
    allocator: std.mem.Allocator,
    callbacks: ServerCallbacks,
    options: Options,
    /// Ring of accepted-but-unassigned connections, capped at
    /// TRANSPORT_ACCEPT_QUEUE_CAP; overflow is rejected at accept time.
    queue: [TRANSPORT_ACCEPT_QUEUE_CAP]Accepted = undefined,
    queue_head: usize = 0,
    queue_len: usize = 0,
    queue_lock: std.atomic.Mutex = .unlocked,
    /// Futex word idle workers sleep on; bumped by every push and by
    /// shutdown so a sleeping worker can never miss either event.
    signal: std.atomic.Value(u32) = .init(0),
    shutdown: std.atomic.Value(bool) = .init(false),
    threads: [TRANSPORT_WORKER_COUNT]?std.Thread = @splat(null),

    fn start(self: *UnixWorkerPool) !void {
        errdefer self.shutdownAndJoinWorkers();
        for (&self.threads) |*slot| {
            slot.* = try std.Thread.spawn(.{}, workerMain, .{self});
        }
    }

    /// Bounded handoff: false when the queue is at cap (caller sends busy).
    /// Only the accept thread pushes, so a false result is an authoritative
    /// overflow signal, not a transient race.
    fn tryPush(self: *UnixWorkerPool, accepted: Accepted) bool {
        {
            lockPoolQueue(&self.queue_lock);
            defer self.queue_lock.unlock();
            if (self.queue_len == TRANSPORT_ACCEPT_QUEUE_CAP) return false;
            self.queue[(self.queue_head + self.queue_len) % TRANSPORT_ACCEPT_QUEUE_CAP] = accepted;
            self.queue_len += 1;
        }
        self.bumpSignal(1);
        return true;
    }

    fn pop(self: *UnixWorkerPool) ?Accepted {
        lockPoolQueue(&self.queue_lock);
        defer self.queue_lock.unlock();
        if (self.queue_len == 0) return null;
        const accepted = self.queue[self.queue_head];
        self.queue_head = (self.queue_head + 1) % TRANSPORT_ACCEPT_QUEUE_CAP;
        self.queue_len -= 1;
        return accepted;
    }

    fn bumpSignal(self: *UnixWorkerPool, max_waiters: u32) void {
        _ = self.signal.fetchAdd(1, .release);
        // The Threaded futex shim is stateless; an ephemeral instance is the
        // sanctioned way to reach it from an arbitrary thread.
        var threaded = std.Io.Threaded.init_single_threaded;
        threaded.io().futexWake(u32, &self.signal.raw, max_waiters);
    }

    fn workerMain(self: *UnixWorkerPool) void {
        // Each worker owns its Io instance; the shared allocator must be
        // thread-safe (both daemon entry points already require this for the
        // drain and chat worker threads).
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        while (true) {
            const observed = self.signal.load(.acquire);
            if (self.pop()) |accepted| {
                handleUnixClient(self.allocator, io, accepted, self.callbacks, self.options);
                continue;
            }
            // pop-before-shutdown-check: accepted connections are always
            // served (bounded by the queue cap) before shutdown completes.
            if (self.shutdown.load(.acquire)) return;
            io.futexWait(u32, &self.signal.raw, observed) catch {};
        }
    }

    /// Quiesce order (M5-P3/A2): on_draining first so handler-parked waiters
    /// (long-polls) are woken and their workers can finish, then join every
    /// worker. The caller's on_closing defer therefore observes a transport
    /// with zero in-flight requests.
    fn stopAndJoin(self: *UnixWorkerPool) void {
        if (self.callbacks.on_draining) |on_draining| on_draining(self.callbacks.context);
        self.shutdownAndJoinWorkers();
    }

    fn shutdownAndJoinWorkers(self: *UnixWorkerPool) void {
        self.shutdown.store(true, .release);
        self.bumpSignal(std.math.maxInt(u32));
        for (&self.threads) |*slot| {
            if (slot.*) |thread| thread.join();
            slot.* = null;
        }
    }
};

/// Volatile-zeros `bytes` in aligned `u64` chunks (with byte-granularity ends)
/// so large IPC buffers avoid byte-by-byte volatile loops while keeping
/// compiler-barrier erasure identical to `std.crypto.secureZero(u8, ...)`.
pub fn secureZeroBytes(bytes: []u8) void {
    var offset: usize = 0;
    if (bytes.len >= @sizeOf(u64)) {
        const misalign = @intFromPtr(bytes.ptr) & (@alignOf(u64) - 1);
        const lead = if (misalign == 0) 0 else @alignOf(u64) - misalign;
        if (lead > 0 and lead <= bytes.len) {
            std.crypto.secureZero(u8, bytes[0..lead]);
            offset = lead;
        }
        const word_count = (bytes.len - offset) / @sizeOf(u64);
        if (word_count > 0) {
            const words: [*]volatile u64 = @ptrCast(@alignCast(bytes.ptr + offset));
            @memset(words[0..word_count], 0);
            offset += word_count * @sizeOf(u64);
        }
    }
    if (offset < bytes.len) std.crypto.secureZero(u8, bytes[offset..]);
}

/// Fast-fail an accepted connection when workers and queue are saturated
/// (Q7). The reply is written without reading the request — the peer gets a
/// definitive structured busy signal instead of an opaque stall — and the
/// connection is closed immediately afterwards.
pub fn rejectBusyUnix(io: std.Io, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    const deadline = deadlineFromNow(BUSY_WRITE_TIMEOUT_MS);
    writeUnixLineWithDeadline(stream, BUSY_RESPONSE, deadline) catch return;
}

fn handleUnixClient(
    allocator: std.mem.Allocator,
    io: std.Io,
    accepted: Accepted,
    callbacks: ServerCallbacks,
    options: Options,
) void {
    const stream = accepted.stream;
    defer stream.close(io);
    var peer = accepted.peer;
    defer peer.close();
    if (callbacks.on_peer) |on_peer| on_peer(callbacks.context, peer);
    const request = readUnixLineAlloc(
        allocator,
        io,
        stream,
        options.max_message_bytes,
        options.timeout_ms,
    ) catch return;
    const response = callbacks.handle_request(callbacks.context, request) catch return;
    defer {
        secureZeroBytes(response);
        allocator.free(response);
    }
    const response_to_write = if (response.len <= options.max_response_bytes)
        response
    else
        RESPONSE_TOO_LARGE_RESPONSE;

    // Keep a stalled peer from holding the single-threaded accept loop hostage.
    const deadline = deadlineFromNow(options.timeout_ms);
    writeUnixLineWithDeadline(stream, response_to_write, deadline) catch return;
}

fn writeUnixLineWithDeadline(stream: std.Io.net.Stream, bytes: []const u8, deadline: u64) !void {
    comptime if (builtin.os.tag == .windows) @compileError("Unix transport helper on Windows");

    const newline = "\n";
    var iov = [2]std.posix.iovec_const{
        .{ .base = bytes.ptr, .len = bytes.len },
        .{ .base = newline.ptr, .len = newline.len },
    };
    var iov_idx: usize = if (bytes.len == 0) 1 else 0;
    while (iov_idx < iov.len) {
        var msg: std.posix.msghdr_const = std.mem.zeroes(std.posix.msghdr_const);
        msg.iov = iov[iov_idx..].ptr;
        msg.iovlen = @intCast(iov.len - iov_idx);
        const written_raw = std.c.sendmsg(
            stream.socket.handle,
            &msg,
            std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT,
        );
        if (written_raw < 0) {
            switch (std.posix.errno(written_raw)) {
                .INTR => continue,
                .AGAIN => {
                    var poll_fds = [_]std.posix.pollfd{.{
                        .fd = stream.socket.handle,
                        .events = std.posix.POLL.OUT,
                        .revents = 0,
                    }};
                    _ = try pollUnixUntilDeadline(&poll_fds, deadline);
                    if (poll_fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) {
                        return error.ConnectionResetByPeer;
                    }
                    continue;
                },
                else => return error.ConnectionResetByPeer,
            }
        }
        var written: usize = @intCast(written_raw);
        if (written == 0) return error.ConnectionResetByPeer;
        while (iov_idx < iov.len and written > 0) {
            if (written < iov[iov_idx].len) {
                iov[iov_idx].base += written;
                iov[iov_idx].len -= written;
                written = 0;
            } else {
                written -= iov[iov_idx].len;
                iov_idx += 1;
            }
        }
    }
}

/// Polls beneath one absolute deadline while keeping EINTR visible. The
/// standard wrapper retries with its original duration; recomputing here is
/// what prevents repeated signals from extending the request budget.
fn pollUnixUntilDeadline(fds: []std.posix.pollfd, deadline: u64) !usize {
    while (true) {
        const remaining_ms = remainingTimeoutMs(deadline) orelse return error.ConnectionTimedOut;
        const timeout: c_int = @intCast(@min(remaining_ms, std.math.maxInt(c_int)));
        const ready = std.c.poll(@ptrCast(fds.ptr), @intCast(fds.len), timeout);
        if (ready >= 0) {
            if (ready == 0) return error.ConnectionTimedOut;
            return @intCast(ready);
        }
        switch (std.posix.errno(ready)) {
            .INTR => continue,
            .NOMEM => return error.SystemResources,
            .FAULT, .INVAL => unreachable,
            else => return error.Unexpected,
        }
    }
}

fn readUnixLineAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    max_bytes: usize,
    timeout_ms: u32,
) ![]u8 {
    return readUnixLineAllocWithDeadline(allocator, io, stream, max_bytes, deadlineFromNow(timeout_ms), null);
}

fn readUnixLineAllocWithDeadline(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    max_bytes: usize,
    deadline: u64,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    _ = io;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer {
        secureZeroBytes(bytes.items);
        bytes.deinit(allocator);
    }
    var buffer: [16384]u8 = undefined;
    var max_read: usize = 0;
    defer if (max_read > 0) secureZeroBytes(buffer[0..max_read]);

    while (bytes.items.len <= max_bytes) {
        if (cancel) |flag| if (flag.load(.acquire)) return error.RequestCanceled;
        const n_raw = std.c.recv(stream.socket.handle, &buffer, buffer.len, std.posix.MSG.DONTWAIT);
        if (n_raw < 0) {
            switch (std.posix.errno(n_raw)) {
                .INTR => continue,
                .AGAIN => {
                    const remaining_ms = remainingTimeoutMs(deadline) orelse return error.ConnectionTimedOut;
                    const wait_ms = if (cancel != null) @min(remaining_ms, CANCEL_POLL_SLICE_MS) else remaining_ms;
                    const wait_deadline = deadlineFromNow(@intCast(@min(wait_ms, std.math.maxInt(u32))));
                    var poll_fds = [_]std.posix.pollfd{.{
                        .fd = stream.socket.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    _ = pollUnixUntilDeadline(&poll_fds, wait_deadline) catch |err| switch (err) {
                        error.ConnectionTimedOut => if (wait_ms < remaining_ms) continue else return error.ConnectionTimedOut,
                        else => return err,
                    };
                    if (poll_fds[0].revents & std.posix.POLL.NVAL != 0) return error.ConnectionResetByPeer;
                    continue;
                },
                else => return error.ConnectionResetByPeer,
            }
        }
        const n: usize = @intCast(n_raw);
        if (n == 0) return error.ConnectionAborted;
        if (n > max_read) max_read = n;
        const data = buffer[0..n];
        if (std.mem.indexOfScalar(u8, data, '\n')) |newline| {
            if (bytes.items.len == 0) {
                if (newline > max_bytes) return error.MessageTooLarge;
                const line = if (newline > 0 and data[newline - 1] == '\r') data[0 .. newline - 1] else data[0..newline];
                return try allocator.dupe(u8, line);
            }
            if (bytes.items.len + newline > max_bytes) return error.MessageTooLarge;
            try bytes.appendSlice(allocator, data[0..newline]);
            trimTrailingCarriageReturn(&bytes);
            return try bytes.toOwnedSlice(allocator);
        }
        if (bytes.items.len + data.len > max_bytes) return error.MessageTooLarge;
        try bytes.appendSlice(allocator, data);
    }
    return error.MessageTooLarge;
}

fn requestUnixAlloc(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    request: []const u8,
    options: Options,
    deadline: u64,
) ![]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const stream = try connectUnixWithDeadline(endpoint, deadline);
    defer stream.close(io);

    try writeUnixLineWithDeadline(stream, request, deadline);
    return readUnixLineAllocWithDeadline(allocator, io, stream, options.max_response_bytes, deadline, options.cancel);
}

/// Opens a nonblocking Unix-domain socket and waits only beneath the request's
/// one monotonic deadline. The returned descriptor is restored to blocking
/// mode because `std.Io.Threaded` owns response reads after connection.
fn connectUnixWithDeadline(endpoint: []const u8, deadline: u64) !std.Io.net.Stream {
    comptime if (builtin.os.tag == .windows) @compileError("Unix transport helper on Windows");

    const NativeUnixAddress = extern union {
        any: std.posix.sockaddr,
        un: std.posix.sockaddr.un,
    };
    var storage: NativeUnixAddress = undefined;
    storage.un.family = std.posix.AF.UNIX;
    if (endpoint.len >= storage.un.path.len) return error.NameTooLong;
    @memcpy(storage.un.path[0..endpoint.len], endpoint);
    storage.un.path[endpoint.len] = 0;
    const address_len: std.posix.socklen_t = @intCast(@offsetOf(std.posix.sockaddr.un, "path") + endpoint.len + 1);
    if (@hasField(std.posix.sockaddr.un, "len")) storage.un.len = @intCast(address_len);

    const socket_fd = try createNonblockingUnixSocket();
    errdefer _ = std.c.close(socket_fd);

    const original_flags = std.c.fcntl(socket_fd, std.c.F.GETFL, @as(c_int, 0));
    if (original_flags < 0) return error.Unexpected;
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    const blocking_flags = original_flags & ~@as(c_int, @intCast(nonblock));

    if (remainingTimeoutMs(deadline) == null) return error.ConnectionTimedOut;
    const connected = std.c.connect(socket_fd, &storage.any, address_len);
    if (connected != 0) {
        // EINTR does not prove connect failed. The socket may already be
        // pending or complete, so resolve it exactly once through poll/SO_ERROR.
        switch (std.posix.errno(connected)) {
            .INTR, .AGAIN, .ALREADY, .INPROGRESS => {},
            else => |err| return unixConnectError(err),
        }

        var poll_fds = [_]std.posix.pollfd{.{
            .fd = socket_fd,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        _ = try pollUnixUntilDeadline(&poll_fds, deadline);
        if (poll_fds[0].revents & std.posix.POLL.NVAL != 0) return error.ConnectionAborted;

        var socket_error: c_int = 0;
        var socket_error_len: std.c.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(
            socket_fd,
            std.c.SOL.SOCKET,
            std.c.SO.ERROR,
            &socket_error,
            &socket_error_len,
        ) != 0) return error.Unexpected;
        if (socket_error != 0) return unixConnectError(@fromBackingInt(@intCast(socket_error)));
    }

    if (std.c.fcntl(socket_fd, std.c.F.SETFL, blocking_flags) < 0) return error.Unexpected;
    return .{ .socket = .{
        .handle = socket_fd,
        .address = .{ .ip4 = .loopback(0) },
    } };
}

/// Creates the descriptor atomically close-on-exec and nonblocking on kernels
/// that support socket type flags. Darwin/Haiku and old kernels use the
/// unavoidable fcntl fallback.
fn createNonblockingUnixSocket() !std.posix.fd_t {
    const socket_flags_supported = switch (builtin.os.tag) {
        .driverkit, .haiku, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => false,
        else => true,
    };
    const atomic_type = std.posix.SOCK.STREAM |
        (if (socket_flags_supported) std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK else 0);

    var socket_raw: c_int = undefined;
    while (true) {
        socket_raw = std.c.socket(std.posix.AF.UNIX, atomic_type, 0);
        if (socket_raw >= 0) break;
        switch (std.posix.errno(socket_raw)) {
            .INTR => continue,
            .INVAL => if (socket_flags_supported) return createNonblockingUnixSocketFallback(),
            else => |err| return unixConnectError(err),
        }
    }
    const socket_fd: std.posix.fd_t = @intCast(socket_raw);
    if (!socket_flags_supported) {
        errdefer _ = std.c.close(socket_fd);
        try setUnixSocketFlagsFallback(socket_fd);
    }
    return socket_fd;
}

fn createNonblockingUnixSocketFallback() !std.posix.fd_t {
    const socket_raw = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (socket_raw < 0) return unixConnectError(std.posix.errno(socket_raw));
    const socket_fd: std.posix.fd_t = @intCast(socket_raw);
    errdefer _ = std.c.close(socket_fd);
    try setUnixSocketFlagsFallback(socket_fd);
    return socket_fd;
}

fn setUnixSocketFlagsFallback(socket_fd: std.posix.fd_t) !void {
    if (std.c.fcntl(socket_fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) {
        return error.Unexpected;
    }
    const flags = std.c.fcntl(socket_fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.Unexpected;
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    if (std.c.fcntl(socket_fd, std.c.F.SETFL, flags | @as(c_int, @intCast(nonblock))) < 0) {
        return error.Unexpected;
    }
}

fn unixConnectError(err: std.c.E) anyerror {
    return switch (err) {
        .ACCES => error.AccessDenied,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .PERM => error.PermissionDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

/// True when a peer can complete a connection to a Unix endpoint path.
/// Shared with the sessionizer live-endpoint bind guard so both refuse to
/// unlink/steal a pathname still accepted by another process.
pub fn unixEndpointAcceptsConnections(io: std.Io, endpoint: []const u8) bool {
    const address = std.Io.net.UnixAddress.init(endpoint) catch return false;
    const stream = address.connect(io) catch return false;
    stream.close(io);
    return true;
}

/// Holds an advisory lock beside a Unix endpoint for the complete reclaim and
/// listener lifetime. The lock file is intentionally persistent; its inode is
/// the cross-process coordination object, while the socket pathname is owned
/// only by the listener that successfully claimed it.
pub const UnixEndpointGuard = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    lock_file: std.Io.File,
    listener_claimed: bool = false,

    pub fn acquire(allocator: std.mem.Allocator, io: std.Io, endpoint: []const u8) !UnixEndpointGuard {
        const lock_path = try unixEndpointLockPathAlloc(allocator, endpoint);
        defer allocator.free(lock_path);
        var lock_file = if (std.fs.path.isAbsolute(lock_path))
            std.Io.Dir.createFileAbsolute(io, lock_path, .{ .read = true, .lock = .exclusive, .lock_nonblocking = true }) catch |err|
                return switch (err) {
                    error.WouldBlock => error.EndpointInUse,
                    else => err,
                }
        else
            std.Io.Dir.cwd().createFile(io, lock_path, .{ .read = true, .lock = .exclusive, .lock_nonblocking = true }) catch |err|
                return switch (err) {
                    error.WouldBlock => error.EndpointInUse,
                    else => err,
                };
        errdefer lock_file.close(io);
        return .{
            .allocator = allocator,
            .io = io,
            .endpoint = endpoint,
            .lock_file = lock_file,
        };
    }

    pub fn reclaimStaleEndpoint(self: *UnixEndpointGuard) !void {
        // Do not unlink a live instance: existing hooks retain this pathname
        // and would otherwise be stranded on an anonymous listening descriptor.
        if (unixEndpointAcceptsConnections(self.io, self.endpoint)) return error.EndpointInUse;
        deleteUnixEndpoint(self.io, self.endpoint);
    }

    pub fn claimListener(self: *UnixEndpointGuard) void {
        self.listener_claimed = true;
    }

    pub fn deleteIfOwned(self: *UnixEndpointGuard) void {
        if (!self.listener_claimed) return;
        self.listener_claimed = false;
        // The exclusive lock is the ownership re-check: another compliant
        // daemon cannot reclaim or bind this pathname until this guard closes.
        deleteUnixEndpoint(self.io, self.endpoint);
    }

    pub fn deinit(self: *UnixEndpointGuard) void {
        self.deleteIfOwned();
        self.lock_file.close(self.io);
        self.* = undefined;
    }
};

fn unixEndpointLockPathAlloc(allocator: std.mem.Allocator, endpoint: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.lock", .{endpoint});
}

fn deleteUnixEndpoint(io: std.Io, endpoint: []const u8) void {
    if (std.fs.path.isAbsolute(endpoint)) {
        std.Io.Dir.deleteFileAbsolute(io, endpoint) catch {};
    } else {
        std.Io.Dir.cwd().deleteFile(io, endpoint) catch {};
    }
}

fn serveWindows(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    callbacks: ServerCallbacks,
    options: Options,
) !void {
    var pipe = try createWindowsPipe(allocator, endpoint, options, .claim_endpoint);
    defer windows.CloseHandle(pipe);
    // Mirror Unix: finalize on every exit path (error returns included)
    // before the deferred pipe CloseHandle runs (LIFO).
    defer if (callbacks.on_closing) |on_closing| on_closing(callbacks.context);

    // Multi-instance equivalence of the Unix worker pool (M5-P3/Q7). Declared
    // AFTER the on_closing defer so LIFO ordering quiesces the additional
    // instances first (on_draining, then stop+join), and only then runs
    // on_closing while the FIRST_PIPE_INSTANCE handle — the endpoint claim —
    // is still open. There is no user-space accept queue on Windows: the OS
    // itself parks up to `nMaxInstances` connects and reports PIPE_BUSY
    // beyond that, which clients already surface as a bounded busy/timeout.
    var pool: WindowsPipeWorkerPool = .{
        .allocator = allocator,
        .endpoint = endpoint,
        .callbacks = callbacks,
        .options = options,
    };
    try pool.start();
    defer pool.stopAndJoin();

    if (callbacks.on_ready) |on_ready| try on_ready(callbacks.context);

    // Keep the FIRST_PIPE_INSTANCE handle for the server lifetime except when
    // the sanctioned pathological cancellation path must retire it. Ordinary
    // requests and signaled cancellations continue to reuse this instance.
    try servePipeInstanceLoop(allocator, endpoint, &pipe, callbacks, options, &pool.stop);
}

/// Serves one named-pipe instance until shutdown. Shared by the main-thread
/// FIRST_PIPE_INSTANCE loop and the additional worker instances; `stop` lets
/// pool teardown terminate workers on serve error paths where the caller's
/// should_stop flag never flips. Connect timeouts bound every re-check, so
/// worker join latency is capped at `options.timeout_ms`.
fn servePipeInstanceLoop(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    pipe: *windows.HANDLE,
    callbacks: ServerCallbacks,
    options: Options,
    stop: *const std.atomic.Value(bool),
) !void {
    while (!callbacks.should_stop(callbacks.context) and !stop.load(.acquire)) {
        const connect_result = connectWindowsPipe(pipe.*, deadlineFromNow(options.timeout_ms)) catch |err| {
            _ = DisconnectNamedPipe(pipe.*);
            return err;
        };
        switch (connect_result) {
            .connected => {},
            .timed_out => {
                // Normal cancellation completed inside the drain window, so
                // the instance is safe to reset and reuse exactly as before.
                _ = DisconnectNamedPipe(pipe.*);
                continue;
            },
            .retired => |operation| {
                // Never disconnect or reuse a handle while Windows may still
                // complete into its OVERLAPPED. This worker owns at most one
                // retired operation: it waits here, then either serves a
                // racing connection or replaces a confirmed-aborted instance.
                switch (operation.waitForRetiredServerCompletion(pipe.*, callbacks, stop)) {
                    .connected => {},
                    .aborted => {
                        windows.CloseHandle(pipe.*);
                        pipe.* = windows.INVALID_HANDLE_VALUE;
                        // Five shutdown-checked attempts cover transient
                        // instance saturation. Persistent failure propagates
                        // from the main instance and stops the server; a pool
                        // worker's existing catch exits only that worker.
                        pipe.* = (try recreateWindowsPipe(allocator, endpoint, options, callbacks, stop)) orelse return;
                        continue;
                    },
                    .stopping => return,
                }
            },
        }
        defer _ = DisconnectNamedPipe(pipe.*);
        if (callbacks.should_stop(callbacks.context) or stop.load(.acquire)) break;

        const request = readWindowsLineAlloc(allocator, pipe.*, options) catch continue;
        const response = callbacks.handle_request(callbacks.context, request) catch continue;
        defer {
            std.crypto.secureZero(u8, response);
            allocator.free(response);
        }
        const response_to_write = if (response.len <= options.max_response_bytes)
            response
        else
            RESPONSE_TOO_LARGE_RESPONSE;

        const deadline = deadlineFromNow(options.timeout_ms);
        writeWindowsAll(pipe.*, response_to_write, deadline) catch continue;
        writeWindowsAll(pipe.*, "\n", deadline) catch continue;
        // DisconnectNamedPipe discards unread bytes. Wait until the client has
        // consumed the complete newline-delimited reply before the loop's
        // deferred disconnect makes this instance available again.
        _ = FlushFileBuffers(pipe.*);
    }
}

/// Additional named-pipe instances behind the FIRST_PIPE_INSTANCE endpoint
/// claim (M5-P3 Windows equivalence of `UnixWorkerPool`). The main thread's
/// instance plus these workers total TRANSPORT_WORKER_COUNT concurrent
/// connections; the OS enforces that as `nMaxInstances`.
const WindowsPipeWorkerPool = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    callbacks: ServerCallbacks,
    options: Options,
    stop: std.atomic.Value(bool) = .init(false),
    threads: [TRANSPORT_WORKER_COUNT - 1]?std.Thread = @splat(null),

    fn start(self: *WindowsPipeWorkerPool) !void {
        errdefer self.stopAndJoinWorkers();
        for (&self.threads) |*slot| {
            slot.* = try std.Thread.spawn(.{}, workerMain, .{self});
        }
    }

    fn workerMain(self: *WindowsPipeWorkerPool) void {
        // The endpoint is already claimed by the main thread's first instance;
        // a failure here only reduces available concurrency, never endpoint
        // ownership, so it degrades silently instead of aborting the server.
        var pipe = createWindowsPipe(self.allocator, self.endpoint, self.options, .additional_instance) catch return;
        defer windows.CloseHandle(pipe);
        servePipeInstanceLoop(self.allocator, self.endpoint, &pipe, self.callbacks, self.options, &self.stop) catch {};
    }

    /// Quiesce order (M5-P3/A2), mirroring UnixWorkerPool.stopAndJoin:
    /// on_draining wakes handler-parked waiters first so worker joins are
    /// bounded by request work plus one connect timeout, never a parked wait.
    fn stopAndJoin(self: *WindowsPipeWorkerPool) void {
        if (self.callbacks.on_draining) |on_draining| on_draining(self.callbacks.context);
        self.stopAndJoinWorkers();
    }

    fn stopAndJoinWorkers(self: *WindowsPipeWorkerPool) void {
        self.stop.store(true, .release);
        for (&self.threads) |*slot| {
            if (slot.*) |thread| thread.join();
            slot.* = null;
        }
    }
};

fn requestWindowsAlloc(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    request: []const u8,
    options: Options,
    deadline: u64,
) !RequestResult {
    const connection = try openWindowsPipe(allocator, endpoint, deadline);
    defer windows.CloseHandle(connection.handle);
    try writeWindowsAll(connection.handle, request, deadline);
    try writeWindowsAll(connection.handle, "\n", deadline);
    return .{
        .response = try readWindowsLineAllocWithDeadline(allocator, connection.handle, options.max_response_bytes, deadline),
        .server_process_id = connection.server_process_id,
    };
}

/// Whether a pipe instance claims exclusive endpoint ownership or extends an
/// already-claimed endpoint with additional concurrency (M5-P3).
const WindowsPipeRole = enum {
    /// FIRST_PIPE_INSTANCE: fails with ACCESS_DENIED if another process
    /// already serves this name — the endpoint ownership semantic.
    claim_endpoint,
    /// A further instance of an endpoint this process already claimed.
    additional_instance,
};

fn createWindowsPipe(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    options: Options,
    role: WindowsPipeRole,
) !windows.HANDLE {
    const endpoint_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, endpoint);
    defer allocator.free(endpoint_w);
    var security = try PipeSecurity.init(allocator);
    defer security.deinit();

    const first_instance_flag: windows.DWORD = switch (role) {
        .claim_endpoint => FILE_FLAG_FIRST_PIPE_INSTANCE,
        .additional_instance => 0,
    };
    const pipe = CreateNamedPipeW(
        endpoint_w,
        PIPE_ACCESS_DUPLEX | first_instance_flag | FILE_FLAG_OVERLAPPED,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        // The OS-enforced concurrent-connection bound, matching the Unix
        // worker pool: one instance per transport worker.
        @intCast(TRANSPORT_WORKER_COUNT),
        @intCast(@min(options.max_response_bytes, WINDOWS_PIPE_BUFFER_BYTES)),
        @intCast(@min(options.max_message_bytes, WINDOWS_PIPE_BUFFER_BYTES)),
        options.timeout_ms,
        &security.attributes,
    );
    if (pipe == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .ACCESS_DENIED => error.EndpointInUse,
        else => error.OpenFailed,
    };
    return pipe;
}

fn recreateWindowsPipe(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    options: Options,
    callbacks: ServerCallbacks,
    stop: *const std.atomic.Value(bool),
) !?windows.HANDLE {
    for (0..WINDOWS_PIPE_RECREATE_ATTEMPTS) |attempt| {
        if (callbacks.should_stop(callbacks.context) or stop.load(.acquire)) return null;
        return createWindowsPipe(allocator, endpoint, options, .additional_instance) catch |err| {
            if (callbacks.should_stop(callbacks.context) or stop.load(.acquire)) return null;
            if (attempt + 1 == WINDOWS_PIPE_RECREATE_ATTEMPTS) return err;
            Sleep(WINDOWS_PIPE_RECREATE_BACKOFF_MS);
            continue;
        };
    }
    unreachable;
}

const WindowsPipeConnection = struct {
    handle: windows.HANDLE,
    server_process_id: u32,
};

fn openWindowsPipe(allocator: std.mem.Allocator, endpoint: []const u8, deadline: u64) !WindowsPipeConnection {
    const endpoint_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, endpoint);
    defer allocator.free(endpoint_w);
    while (true) {
        if (remainingTimeoutMs(deadline) == null) return error.ConnectionTimedOut;
        const pipe = CreateFileW(
            endpoint_w,
            GENERIC_READ | GENERIC_WRITE,
            0,
            null,
            OPEN_EXISTING,
            WINDOWS_PIPE_CLIENT_FLAGS,
            null,
        );
        if (pipe != windows.INVALID_HANDLE_VALUE) {
            errdefer windows.CloseHandle(pipe);
            return .{
                .handle = pipe,
                .server_process_id = try authenticateWindowsPipeServer(allocator, pipe),
            };
        }

        switch (windows.GetLastError()) {
            .PIPE_BUSY => {
                const remaining = remainingTimeoutMs(deadline) orelse return error.ConnectionTimedOut;
                _ = WaitNamedPipeW(endpoint_w, @min(remaining, 100));
            },
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => return error.FileNotFound,
            .ACCESS_DENIED => return error.AccessDenied,
            else => return error.Unexpected,
        }
    }
}

/// Verifies the process behind a connected pipe belongs to this logon session.
/// The server ACL protects a legitimate listener from foreign clients, but it
/// cannot prevent a foreign process from pre-creating the predictable name.
fn authenticateWindowsPipeServer(allocator: std.mem.Allocator, pipe: windows.HANDLE) !u32 {
    var server_process_id: windows.DWORD = 0;
    if (!GetNamedPipeServerProcessId(pipe, &server_process_id).toBool() or server_process_id == 0) {
        return error.UntrustedServer;
    }

    const process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, .FALSE, server_process_id) orelse
        return error.UntrustedServer;
    defer windows.CloseHandle(process);
    var token: windows.HANDLE = undefined;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token).toBool()) return error.UntrustedServer;
    defer windows.CloseHandle(token);

    const expected_logon_sid = try currentLogonSidStringAlloc(allocator);
    defer allocator.free(expected_logon_sid);
    const server_logon_sid = logonSidStringForTokenAlloc(allocator, token) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UntrustedServer,
    };
    defer allocator.free(server_logon_sid);
    if (!std.mem.eql(u8, expected_logon_sid, server_logon_sid)) return error.UntrustedServer;
    return server_process_id;
}

const ServerPipeConnectResult = union(enum) {
    connected,
    timed_out,
    retired: *OverlappedOperation,
};

fn connectWindowsPipe(pipe: windows.HANDLE, deadline: u64) !ServerPipeConnectResult {
    if (remainingTimeoutMs(deadline) == null) return .timed_out;
    const operation = try OverlappedOperation.init(0);
    if (ConnectNamedPipe(pipe, &operation.overlapped).toBool()) {
        operation.deinit();
        return .connected;
    }
    switch (windows.GetLastError()) {
        .PIPE_CONNECTED => {
            operation.deinit();
            return .connected;
        },
        .IO_PENDING => operation.wait(pipe, deadline, null) catch |err| {
            if (operation.abandoned) return .{ .retired = operation };
            operation.deinit();
            return switch (err) {
                error.ConnectionTimedOut => .timed_out,
                else => err,
            };
        },
        else => {
            operation.deinit();
            return error.ConnectionAborted;
        },
    }
    operation.deinit();
    return .connected;
}

fn readWindowsLineAlloc(allocator: std.mem.Allocator, pipe: windows.HANDLE, options: Options) ![]u8 {
    return readWindowsLineAllocWithDeadline(allocator, pipe, options.max_message_bytes, deadlineFromNow(options.timeout_ms));
}

fn readWindowsLineAllocWithDeadline(
    allocator: std.mem.Allocator,
    pipe: windows.HANDLE,
    max_message_bytes: usize,
    deadline: u64,
) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, bytes.items);
        bytes.deinit(allocator);
    }
    var buffer: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, buffer[0..]);

    while (bytes.items.len <= max_message_bytes) {
        const read_len = try readWindows(pipe, &buffer, deadline);
        if (read_len == 0) return error.ConnectionAborted;
        const chunk = buffer[0..read_len];
        if (std.mem.indexOfScalar(u8, chunk, '\n')) |newline| {
            if (bytes.items.len + newline > max_message_bytes) return error.MessageTooLarge;
            try bytes.appendSlice(allocator, chunk[0..newline]);
            trimTrailingCarriageReturn(&bytes);
            return try bytes.toOwnedSlice(allocator);
        }
        if (bytes.items.len + chunk.len > max_message_bytes) return error.MessageTooLarge;
        try bytes.appendSlice(allocator, chunk);
    }
    return error.MessageTooLarge;
}

fn readWindows(pipe: windows.HANDLE, buffer: []u8, deadline: u64) !usize {
    if (remainingTimeoutMs(deadline) == null) return error.ConnectionTimedOut;
    const operation = try OverlappedOperation.init(buffer.len);
    defer operation.deinit();
    var read_len: windows.DWORD = 0;
    if (!ReadFile(pipe, operation.buffer.ptr, @intCast(operation.buffer.len), &read_len, &operation.overlapped).toBool()) {
        switch (windows.GetLastError()) {
            .IO_PENDING => try operation.wait(pipe, deadline, &read_len),
            .BROKEN_PIPE, .NO_DATA => return error.ConnectionAborted,
            else => return error.ConnectionAborted,
        }
    }
    @memcpy(buffer[0..read_len], operation.buffer[0..read_len]);
    return read_len;
}

fn writeWindowsAll(pipe: windows.HANDLE, bytes: []const u8, deadline: u64) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (remainingTimeoutMs(deadline) == null) return error.ConnectionTimedOut;
        const chunk = bytes[offset..@min(bytes.len, offset + 64 * 1024)];
        const operation = try OverlappedOperation.init(chunk.len);
        defer operation.deinit();
        @memcpy(operation.buffer, chunk);
        var written: windows.DWORD = 0;
        if (!WriteFile(pipe, operation.buffer.ptr, @intCast(operation.buffer.len), &written, &operation.overlapped).toBool()) {
            switch (windows.GetLastError()) {
                .IO_PENDING => try operation.wait(pipe, deadline, &written),
                .BROKEN_PIPE, .NO_DATA => return error.ConnectionAborted,
                else => return error.ConnectionAborted,
            }
        }
        if (written == 0) return error.ConnectionAborted;
        offset += written;
    }
}

const Overlapped = extern struct {
    internal: windows.ULONG_PTR = 0,
    internal_high: windows.ULONG_PTR = 0,
    offset: windows.DWORD = 0,
    offset_high: windows.DWORD = 0,
    event: ?windows.HANDLE = null,
};

const OverlappedOperation = struct {
    event: windows.HANDLE,
    overlapped: Overlapped,
    /// What Windows reads into or writes from. It belongs to the operation,
    /// not to the caller, who may be gone before Windows is done with it.
    buffer: []u8,
    abandoned: bool = false,

    fn init(buffer_len: usize) !*OverlappedOperation {
        const self = try std.heap.page_allocator.create(OverlappedOperation);
        errdefer std.heap.page_allocator.destroy(self);
        const buffer = try std.heap.page_allocator.alloc(u8, buffer_len);
        errdefer std.heap.page_allocator.free(buffer);
        const event = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
        self.* = .{ .event = event, .overlapped = .{ .event = event }, .buffer = buffer };
        return self;
    }

    fn deinit(self: *OverlappedOperation) void {
        // A cancellation that did not signal within the bounded drain keeps
        // its OVERLAPPED storage and its buffer alive. Windows may still
        // complete into them; freeing them here would be a use-after-free.
        if (self.abandoned) return;
        windows.CloseHandle(self.event);
        std.crypto.secureZero(u8, self.buffer);
        std.heap.page_allocator.free(self.buffer);
        std.heap.page_allocator.destroy(self);
    }

    fn wait(self: *OverlappedOperation, pipe: windows.HANDLE, deadline: u64, transferred: ?*windows.DWORD) !void {
        const remaining = remainingTimeoutMs(deadline) orelse {
            self.cancelAndDrain(pipe);
            return error.ConnectionTimedOut;
        };
        const result = WaitForSingleObject(self.event, remaining);
        if (result == WAIT_TIMEOUT) {
            self.cancelAndDrain(pipe);
            return error.ConnectionTimedOut;
        }
        if (result != WAIT_OBJECT_0) {
            self.cancelAndDrain(pipe);
            return error.ConnectionAborted;
        }

        var ignored: windows.DWORD = 0;
        if (!GetOverlappedResult(pipe, &self.overlapped, transferred orelse &ignored, .FALSE).toBool()) {
            return switch (windows.GetLastError()) {
                .BROKEN_PIPE, .NO_DATA, .OPERATION_ABORTED => error.ConnectionAborted,
                else => error.Unexpected,
            };
        }
    }

    fn cancelAndDrain(self: *OverlappedOperation, pipe: windows.HANDLE) void {
        _ = CancelIoEx(pipe, &self.overlapped);
        if (WaitForSingleObject(self.event, WINDOWS_CANCEL_DRAIN_TIMEOUT_MS) != WAIT_OBJECT_0) {
            self.abandoned = true;
        }
    }

    const RetiredServerCompletion = enum { connected, aborted, stopping };

    /// A pathological server cancellation owns this worker until completion,
    /// bounding retention to one operation per pipe instance. On shutdown,
    /// deinit deliberately keeps the storage alive.
    fn waitForRetiredServerCompletion(
        self: *OverlappedOperation,
        pipe: windows.HANDLE,
        callbacks: ServerCallbacks,
        stop: *const std.atomic.Value(bool),
    ) RetiredServerCompletion {
        while (!callbacks.should_stop(callbacks.context) and !stop.load(.acquire)) {
            switch (WaitForSingleObject(self.event, WINDOWS_RETIRED_POLL_INTERVAL_MS)) {
                WAIT_OBJECT_0 => {
                    self.abandoned = false;
                    var transferred: windows.DWORD = 0;
                    if (GetOverlappedResult(pipe, &self.overlapped, &transferred, .FALSE).toBool()) {
                        self.deinit();
                        return .connected;
                    }
                    const completion_error = windows.GetLastError();
                    if (completion_error != .OPERATION_ABORTED) {
                        std.log.err("retired named-pipe accept failed: {s}", .{@tagName(completion_error)});
                    }
                    self.deinit();
                    return .aborted;
                },
                WAIT_TIMEOUT => continue,
                else => return .stopping,
            }
        }
        return .stopping;
    }
};

const PipeSecurity = struct {
    descriptor: *anyopaque,
    attributes: windows.SECURITY_ATTRIBUTES,

    fn init(allocator: std.mem.Allocator) !PipeSecurity {
        const logon_sid = try currentLogonSidStringAlloc(allocator);
        defer allocator.free(logon_sid);
        const sddl = try std.fmt.allocPrint(allocator, PIPE_SDDL_FORMAT, .{logon_sid});
        defer allocator.free(sddl);
        const sddl_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, sddl);
        defer allocator.free(sddl_w);

        var descriptor: ?*anyopaque = null;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl_w,
            SDDL_REVISION_1,
            &descriptor,
            null,
        ).toBool()) return error.SecurityDescriptorFailed;
        const non_null = descriptor orelse return error.SecurityDescriptorFailed;
        return .{
            .descriptor = non_null,
            .attributes = .{
                .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
                .lpSecurityDescriptor = non_null,
                .bInheritHandle = .FALSE,
            },
        };
    }

    fn deinit(self: *PipeSecurity) void {
        _ = LocalFree(self.descriptor);
    }
};

const SidAndAttributes = extern struct {
    sid: *anyopaque,
    attributes: windows.DWORD,
};

const TokenGroups = extern struct {
    group_count: windows.DWORD,
    groups: [1]SidAndAttributes,
};

fn currentLogonSidStringAlloc(allocator: std.mem.Allocator) ![]u8 {
    comptime std.debug.assert(builtin.os.tag == .windows);

    var token: windows.HANDLE = undefined;
    if (!OpenProcessToken(windows.GetCurrentProcess(), TOKEN_QUERY, &token).toBool()) {
        return error.SecurityDescriptorFailed;
    }
    defer windows.CloseHandle(token);

    return logonSidStringForTokenAlloc(allocator, token);
}

fn logonSidStringForTokenAlloc(allocator: std.mem.Allocator, token: windows.HANDLE) ![]u8 {
    comptime std.debug.assert(builtin.os.tag == .windows);

    var required_bytes: windows.DWORD = 0;
    _ = GetTokenInformation(token, TOKEN_GROUPS_INFORMATION_CLASS, null, 0, &required_bytes);
    if (required_bytes < @offsetOf(TokenGroups, "groups") + @sizeOf(SidAndAttributes)) {
        return error.SecurityDescriptorFailed;
    }

    // usize storage supplies native pointer alignment for TOKEN_GROUPS while
    // still allowing the variable-length Win32 result to be treated as bytes.
    const word_count = (required_bytes + @sizeOf(usize) - 1) / @sizeOf(usize);
    const storage = try allocator.alloc(usize, word_count);
    defer allocator.free(storage);
    const storage_bytes = std.mem.sliceAsBytes(storage);
    if (!GetTokenInformation(
        token,
        TOKEN_GROUPS_INFORMATION_CLASS,
        storage_bytes.ptr,
        @intCast(storage_bytes.len),
        &required_bytes,
    ).toBool()) return error.SecurityDescriptorFailed;

    const token_groups: *const TokenGroups = @ptrCast(storage.ptr);
    const groups_offset = @offsetOf(TokenGroups, "groups");
    const max_group_count = (storage_bytes.len - groups_offset) / @sizeOf(SidAndAttributes);
    if (token_groups.group_count > max_group_count) return error.SecurityDescriptorFailed;
    const groups: [*]const SidAndAttributes = @ptrCast(&token_groups.groups);
    for (groups[0..token_groups.group_count]) |group| {
        if (group.attributes & SE_GROUP_LOGON_ID != SE_GROUP_LOGON_ID) continue;

        var sid_w: ?[*:0]u16 = null;
        if (!ConvertSidToStringSidW(group.sid, &sid_w).toBool()) {
            return error.SecurityDescriptorFailed;
        }
        defer _ = LocalFree(@ptrCast(sid_w.?));
        return try std.unicode.wtf16LeToWtf8Alloc(allocator, std.mem.span(sid_w.?));
    }
    return error.SecurityDescriptorFailed;
}

// Microsoft recommends a logon SID for named pipes so another user or terminal
// session cannot connect. LocalSystem retains access for OS-level diagnostics.
const PIPE_SDDL_FORMAT = "D:P(A;;GA;;;{s})(A;;GA;;;SY)";
const SDDL_REVISION_1: windows.DWORD = 1;
const TOKEN_QUERY: windows.DWORD = 0x0008;
const TOKEN_GROUPS_INFORMATION_CLASS: c_int = 2;
const SE_GROUP_LOGON_ID: windows.DWORD = 0xc0000000;
const PIPE_ACCESS_DUPLEX: windows.DWORD = 0x00000003;
const FILE_FLAG_FIRST_PIPE_INSTANCE: windows.DWORD = 0x00080000;
const FILE_FLAG_OVERLAPPED: windows.DWORD = 0x40000000;
const PIPE_TYPE_BYTE: windows.DWORD = 0x00000000;
const PIPE_READMODE_BYTE: windows.DWORD = 0x00000000;
const PIPE_WAIT: windows.DWORD = 0x00000000;
const PIPE_REJECT_REMOTE_CLIENTS: windows.DWORD = 0x00000008;
const GENERIC_READ: windows.DWORD = 0x80000000;
const GENERIC_WRITE: windows.DWORD = 0x40000000;
const OPEN_EXISTING: windows.DWORD = 3;
const FILE_ATTRIBUTE_NORMAL: windows.DWORD = 0x00000080;
const SECURITY_IDENTIFICATION: windows.DWORD = 0x00010000;
const SECURITY_SQOS_PRESENT: windows.DWORD = 0x00100000;
const WINDOWS_PIPE_CLIENT_FLAGS = FILE_ATTRIBUTE_NORMAL |
    FILE_FLAG_OVERLAPPED |
    SECURITY_SQOS_PRESENT |
    SECURITY_IDENTIFICATION;
const PROCESS_QUERY_LIMITED_INFORMATION: windows.DWORD = 0x1000;
const WAIT_OBJECT_0: windows.DWORD = 0;
const WAIT_TIMEOUT: windows.DWORD = 258;

fn deadlineFromNow(timeout_ms: u32) u64 {
    return monotonicMilliseconds() +| timeout_ms;
}

fn remainingTimeoutMs(deadline: u64) ?u32 {
    const now = monotonicMilliseconds();
    if (now >= deadline) return null;
    return @intCast(@min(deadline - now, std.math.maxInt(u32) - 1));
}

fn monotonicMilliseconds() u64 {
    return runtime.monotonicTimestampNs() / std.time.ns_per_ms;
}

fn trimTrailingCarriageReturn(bytes: *std.ArrayList(u8)) void {
    if (bytes.items.len > 0 and bytes.items[bytes.items.len - 1] == '\r') bytes.items.len -= 1;
}

extern "kernel32" fn CreateEventW(
    event_attributes: ?*windows.SECURITY_ATTRIBUTES,
    manual_reset: windows.BOOL,
    initial_state: windows.BOOL,
    name: ?windows.LPCWSTR,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: windows.DWORD) callconv(.winapi) windows.DWORD;
extern "kernel32" fn Sleep(milliseconds: windows.DWORD) callconv(.winapi) void;
extern "kernel32" fn GetOverlappedResult(
    file: windows.HANDLE,
    overlapped: *Overlapped,
    transferred: *windows.DWORD,
    wait: windows.BOOL,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CancelIoEx(file: windows.HANDLE, overlapped: ?*Overlapped) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CreateNamedPipeW(
    name: windows.LPCWSTR,
    open_mode: windows.DWORD,
    pipe_mode: windows.DWORD,
    max_instances: windows.DWORD,
    output_buffer_size: windows.DWORD,
    input_buffer_size: windows.DWORD,
    default_timeout_ms: windows.DWORD,
    security_attributes: ?*windows.SECURITY_ATTRIBUTES,
) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn ConnectNamedPipe(pipe: windows.HANDLE, overlapped: ?*Overlapped) callconv(.winapi) windows.BOOL;
extern "kernel32" fn DisconnectNamedPipe(pipe: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn FlushFileBuffers(file: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetNamedPipeServerProcessId(
    pipe: windows.HANDLE,
    server_process_id: *windows.DWORD,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CreateFileW(
    name: windows.LPCWSTR,
    desired_access: windows.DWORD,
    share_mode: windows.DWORD,
    security_attributes: ?*windows.SECURITY_ATTRIBUTES,
    creation_disposition: windows.DWORD,
    flags_and_attributes: windows.DWORD,
    template_file: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn OpenProcess(
    desired_access: windows.DWORD,
    inherit_handle: windows.BOOL,
    process_id: windows.DWORD,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn WaitNamedPipeW(name: windows.LPCWSTR, timeout_ms: windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ReadFile(
    file: windows.HANDLE,
    buffer: [*]u8,
    bytes_to_read: windows.DWORD,
    bytes_read: *windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WriteFile(
    file: windows.HANDLE,
    buffer: [*]const u8,
    bytes_to_write: windows.DWORD,
    bytes_written: *windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn LocalFree(memory: *anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(
    process: windows.HANDLE,
    desired_access: windows.DWORD,
    token: *windows.HANDLE,
) callconv(.winapi) windows.BOOL;
extern "advapi32" fn GetTokenInformation(
    token: windows.HANDLE,
    information_class: c_int,
    information: ?*anyopaque,
    information_length: windows.DWORD,
    return_length: *windows.DWORD,
) callconv(.winapi) windows.BOOL;
extern "advapi32" fn ConvertSidToStringSidW(
    sid: *anyopaque,
    string_sid: *?[*:0]u16,
) callconv(.winapi) windows.BOOL;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(
    string_security_descriptor: windows.LPCWSTR,
    string_revision: windows.DWORD,
    security_descriptor: *?*anyopaque,
    security_descriptor_size: ?*windows.ULONG,
) callconv(.winapi) windows.BOOL;

// ---- M5-P3 test helpers -------------------------------------------------

fn testNeverStop(ctx: *anyopaque) bool {
    _ = ctx;
    return false;
}

fn testRejectRequest(ctx: *anyopaque, request: []u8) anyerror![]u8 {
    _ = ctx;
    _ = request;
    return error.UnexpectedRequest;
}

test "unix accept queue is bounded at TRANSPORT_ACCEPT_QUEUE_CAP" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    var dummy_context: u8 = 0;
    // Workers intentionally NOT started: tryPush only enqueues, so ring
    // capacity behavior is deterministic without racing consumers.
    var pool: UnixWorkerPool = .{
        .allocator = std.testing.allocator,
        .callbacks = .{
            .context = &dummy_context,
            .should_stop = testNeverStop,
            .handle_request = testRejectRequest,
        },
        .options = .{},
    };
    // Queue slots are plain value storage; the streams are never read here.
    const fake_stream: std.Io.net.Stream = .{ .socket = .{ .handle = undefined, .address = undefined } };

    for (0..TRANSPORT_ACCEPT_QUEUE_CAP) |_| {
        try std.testing.expect(pool.tryPush(.{ .stream = fake_stream }));
    }
    // Overflow is an authoritative bounded-queue signal (caller sends busy).
    try std.testing.expect(!pool.tryPush(.{ .stream = fake_stream }));

    for (0..TRANSPORT_ACCEPT_QUEUE_CAP) |_| {
        try std.testing.expect(pool.pop() != null);
    }
    try std.testing.expect(pool.pop() == null);
    // The ring recovers after wrap-around: capacity is reusable, not consumed.
    try std.testing.expect(pool.tryPush(.{ .stream = fake_stream }));
    try std.testing.expect(pool.pop() != null);
}

test "unix request cancel abandons a pending response promptly" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    // A socket path holds about 100 bytes, fewer than the path of a checkout
    // may have, so the socket is not in the test's own folder.
    var random: [8]u8 = undefined;
    std.testing.io.random(&random);
    const endpoint = try std.testing.allocator.print("/tmp/verde-cancel-{s}.sock", .{&std.fmt.bytesToHex(random, .lower)});
    defer std.testing.allocator.free(endpoint);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, endpoint) catch {};
    // A listener that never answers stands in for a parked long-poll.
    const address = try std.Io.net.UnixAddress.init(endpoint);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var cancel = std.atomic.Value(bool).init(false);
    const Canceller = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            runtime.sleepMillis(100);
            flag.store(true, .release);
        }
    };
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&cancel});
    defer canceller.join();
    const started = monotonicMilliseconds();
    try std.testing.expectError(
        error.RequestCanceled,
        requestAlloc(std.testing.allocator, endpoint, "{}", .{ .timeout_ms = 10_000, .cancel = &cancel }),
    );
    try std.testing.expect(monotonicMilliseconds() - started < 2_000);
}

test "UnixEndpointGuard reclaims and deletes relative unix endpoint paths" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel_endpoint = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/rel.sock", .{tmp.sub_path});
    defer std.testing.allocator.free(rel_endpoint);

    const stale = try std.Io.Dir.cwd().createFile(io, rel_endpoint, .{});
    stale.close(io);

    var guard = try UnixEndpointGuard.acquire(std.testing.allocator, io, rel_endpoint);
    defer guard.deinit();

    try guard.reclaimStaleEndpoint();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, rel_endpoint, .{}));

    const owned = try std.Io.Dir.cwd().createFile(io, rel_endpoint, .{});
    owned.close(io);
    guard.claimListener();
    guard.deleteIfOwned();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, rel_endpoint, .{}));
}
