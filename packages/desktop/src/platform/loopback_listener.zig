//! Listening on a loopback port that nobody else may share.
//!
//! Verde's own servers read bearer tokens, session cookies, chat keys and
//! sign-in codes from their connections. `std.Io.net`'s `reuse_address` also
//! sets SO_REUSEPORT, with which any program of the same user can listen on
//! the port too and gets part of the connections. This sets only what a
//! restart needs: to bind while old connections are in TIME_WAIT.
//!
//! - Linux: with SO_REUSEADDR alone a port that is listened on is refused to
//!   everybody else, whatever they set.
//! - macOS and the BSDs: the same for the same address and port. A program
//!   listening on every address (`0.0.0.0`) can exist beside this one, but the
//!   system gives connections to 127.0.0.1 to the exact address.
//! - Windows: SO_REUSEADDR lets others in there, and std binds as if it were
//!   always set. The port is bound exclusively instead. Windows may then keep
//!   it a while after an exit, until old connections are gone.
//!
//! It does not stop a program that takes the port while Verde is not running.

const std = @import("std");
const builtin = @import("builtin");

const net = std.Io.net;
const posix = std.posix;

pub const Error = net.IpAddress.ListenError;

pub const Options = struct {
    kernel_backlog: u31 = 128,
};

/// `error.AddressInUse` when anything else has the port.
pub fn listen(io: std.Io, address: net.IpAddress, options: Options) Error!net.Server {
    const socket = if (comptime builtin.os.tag == .windows)
        try windows.listen(io, address, options)
    else
        try listenPosix(address, options);
    return .{
        .socket = socket,
        .options = if (net.Server.AcceptOptions != void) .{ .mode = .stream, .protocol = .tcp },
    };
}

const Storage = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,

    fn init(address: net.IpAddress) struct { Storage, posix.socklen_t } {
        return switch (address) {
            .ip4 => |ip4| .{ .{ .in = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            } }, @sizeOf(posix.sockaddr.in) },
            .ip6 => |ip6| .{ .{ .in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            } }, @sizeOf(posix.sockaddr.in6) },
        };
    }

    /// `asked` with the port the system chose.
    fn bound(self: *const Storage, asked: net.IpAddress) net.IpAddress {
        var address = asked;
        address.setPort(std.mem.bigToNative(u16, switch (asked) {
            .ip4 => self.in.port,
            .ip6 => self.in6.port,
        }));
        return address;
    }
};

fn listenPosix(address: net.IpAddress, options: Options) Error!net.Socket {
    const system = posix.system;
    const atomic_cloexec = !builtin.os.tag.isDarwin();
    const family: c_uint = switch (address) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
    const opened = system.socket(family, posix.SOCK.STREAM | (if (atomic_cloexec) posix.SOCK.CLOEXEC else 0), posix.IPPROTO.TCP);
    try check(opened);
    const fd: posix.fd_t = @intCast(opened);
    errdefer _ = system.close(fd);
    if (!atomic_cloexec) try check(system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)));

    const on: c_int = 1;
    try check(system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, @ptrCast(&on), @sizeOf(c_int)));
    var storage, var len = Storage.init(address);
    try check(system.bind(fd, &storage.any, len));
    // Two that only bound can hold a port together; only one gets past this.
    try check(system.listen(fd, options.kernel_backlog));
    try check(system.getsockname(fd, &storage.any, &len));
    return .{ .handle = fd, .address = storage.bound(address) };
}

fn check(result: anytype) Error!void {
    return switch (posix.errno(result)) {
        .SUCCESS => {},
        .ADDRINUSE => error.AddressInUse,
        .ACCES => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}

/// What `std.Io.Threaded` does, but for how the port is shared.
const windows = struct {
    const w = std.os.windows;
    const AFD = w.AFD;

    /// AFD's own name for SO_EXCLUSIVEADDRUSE. std's `.Passive` (1) is
    /// SO_REUSEADDR.
    const EXCLUSIVE: AFD.BIND_INFO.MODE = @fromBackingInt(@intCast(3));

    fn listen(io: std.Io, address: net.IpAddress, options: Options) Error!net.Socket {
        const handle = try open(address);
        errdefer w.CloseHandle(handle);
        const Bind = extern struct { info: AFD.BIND_INFO, address: Storage };
        const storage, const len = Storage.init(address);
        var bind: Bind = .{ .info = .{ .Mode = EXCLUSIVE }, .address = storage };
        try control(io, handle, w.IOCTL.AFD.BIND, @as([]const u8, @ptrCast(&bind))[0 .. @offsetOf(Bind, "address") + @as(usize, @intCast(len))], @as([]u8, @ptrCast(&bind.address))[0..@intCast(len)]);
        try control(io, handle, w.IOCTL.AFD.START_LISTEN, @ptrCast(&AFD.LISTEN_INFO{
            .UseSAN = .FALSE,
            .MaximumConnectionQueue = options.kernel_backlog,
            .UseDelayedAcceptance = .FALSE,
        }), &.{});
        return .{ .handle = handle, .address = bind.address.bound(address) };
    }

    fn open(address: net.IpAddress) Error!w.HANDLE {
        const ws2_32 = w.ws2_32;
        var handle: w.HANDLE = undefined;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        const status = w.ntdll.NtCreateFile(
            &handle,
            .{
                .STANDARD = .{ .RIGHTS = .{ .WRITE_DAC = true }, .SYNCHRONIZE = true },
                .GENERIC = .{ .WRITE = true, .READ = true },
            },
            &.{ .ObjectName = @constCast(&w.UNICODE_STRING.init(AFD.DEVICE_NAME ++ .{ '\\', 'E', 'n', 'd', 'p', 'o', 'i', 'n', 't' })) },
            &iosb,
            null,
            .{},
            .{ .READ = true, .WRITE = true },
            .OPEN_IF,
            .{ .IO = .ASYNCHRONOUS },
            &AFD.OPEN_PACKET.FULL_EA_INFORMATION{ .Value = .{
                .EndpointType = .{ .CONNECTIONLESS = false, .MESSAGEMODE = false, .RAW = false },
                .GroupID = 0,
                .AddressFamily = switch (address) {
                    .ip4 => ws2_32.AF.INET,
                    .ip6 => ws2_32.AF.INET6,
                },
                .SocketType = ws2_32.SOCK.STREAM,
                .Protocol = ws2_32.IPPROTO.TCP,
                .TransportDeviceNameLength = 0,
                .TransportDeviceName = undefined,
            } },
            @sizeOf(AFD.OPEN_PACKET.FULL_EA_INFORMATION),
        );
        return switch (status) {
            .SUCCESS => handle,
            .PROTOCOL_NOT_SUPPORTED => error.AddressFamilyUnsupported,
            .NO_SUCH_FILE => error.ProtocolUnsupportedByAddressFamily,
            else => w.unexpectedStatus(status),
        };
    }

    fn control(io: std.Io, handle: w.HANDLE, code: w.CTL_CODE, in: []const u8, out: []u8) Error!void {
        const result = try io.operate(.{ .device_io_control = .{
            .file = .{ .handle = handle, .flags = .{ .nonblocking = true } },
            .code = code,
            .in = in,
            .out = out,
        } });
        return switch (result.device_io_control.u.Status) {
            .SUCCESS => {},
            // The second is what an exclusive bind gets from a shared one.
            .SHARING_VIOLATION, .ACCESS_DENIED, .ADDRESS_ALREADY_EXISTS => error.AddressInUse,
            .INSUFFICIENT_RESOURCES => error.SystemResources,
            else => |status| w.unexpectedStatus(status),
        };
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// One connection the server closed first, which leaves the port in TIME_WAIT
/// on its side, as a daemon that just exited does.
fn serveOne(io: std.Io, server: *net.Server) !void {
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const accepted = try server.accept(io);
    accepted.close(io);
    var buffer: [1]u8 = undefined;
    var reader = client.reader(io, &buffer);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "nobody shares a port Verde listens on" {
    const io = testing.io;
    for ([_]net.IpAddress{ .{ .ip4 = .loopback(0) }, .{ .ip6 = .loopback(0) } }) |any_port| {
        var server = listen(io, any_port, .{}) catch |err| switch (err) {
            // No IPv6 here.
            error.AddressUnavailable, error.AddressFamilyUnsupported => if (any_port == .ip6) continue else return err,
            else => return err,
        };
        defer server.deinit(io);
        const address = server.socket.address;
        try testing.expect(address.getPort() != 0);
        // A second Verde, and a program that sets everything it can to share.
        try testing.expectError(error.AddressInUse, listen(io, address, .{}));
        try testing.expectError(error.AddressInUse, address.listen(io, .{ .reuse_address = true }));
        try testing.expectError(error.AddressInUse, address.listen(io, .{}));
        try serveOne(io, &server);
    }
}

test "a port that is shared already is not joined" {
    const io = testing.io;
    var other = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer other.deinit(io);
    try testing.expectError(error.AddressInUse, listen(io, other.socket.address, .{}));
}

test "a restart gets its port back while old connections linger" {
    // Whether Windows gives it back at once is not known.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var first = try listen(io, .{ .ip4 = .loopback(0) }, .{});
    const address = first.socket.address;
    serveOne(io, &first) catch |err| {
        first.deinit(io);
        return err;
    };
    first.deinit(io);
    // They do linger: without the option the port is taken.
    try testing.expectError(error.AddressInUse, address.listen(io, .{}));

    // Again, with a connection that is still open when the server goes away.
    var second = try listen(io, address, .{});
    const client = try address.connect(io, .{ .mode = .stream });
    const accepted = try second.accept(io);
    second.deinit(io);
    var third = listen(io, address, .{});
    accepted.close(io);
    client.close(io);
    if (third) |*server| server.deinit(io) else |err| return err;

    // And after a Verde from before this file, which shared its port.
    var old = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    const old_address = old.socket.address;
    const served = serveOne(io, &old);
    old.deinit(io);
    try served;
    var upgraded = try listen(io, old_address, .{});
    upgraded.deinit(io);
}
