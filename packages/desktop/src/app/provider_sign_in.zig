//! Hidden pseudo-terminal sign-in runner, URL/code extraction, secret redaction,
//! and provider authentication status checks for the unified onboarding engine.
//!
//! Security contract: links, device codes, pasted authorization codes, and
//! bearer/API tokens are NEVER logged, NEVER persisted, and NEVER returned by
//! `redactSensitiveAlloc`. Every sensitive buffer is wiped with
//! `std.crypto.secureZero` before release.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const db_types = @import("../db/types.zig");
const state_sync = @import("../state/sync.zig");
const process_env = @import("../platform/env.zig");
const platform_process = @import("../platform/process.zig");
const windows_integrations = @import("../platform/windows/integrations.zig");
const recipes = @import("provider_recipes.zig");

pub const Provider = db_types.Provider;

pub const DEFAULT_SIGN_IN_TIMEOUT_MS: i64 = 10 * 60 * 1000; // 10 minutes
pub const DEFAULT_STATUS_TIMEOUT_MS: i64 = 12 * 1000;
/// Short grace window to wait for a `$BROWSER`-captured OAuth URL (such as
/// Claude's full localhost-callback link) after a fallback link is printed.
pub const DEFAULT_BROWSER_CAPTURE_WAIT_MS: i64 = 1_200;
const MAX_CAPTURE_BYTES: usize = 64 * 1024;
const MAX_STATUS_OUTPUT_BYTES: usize = 64 * 1024;

pub const AuthCheckState = enum {
    signed_in,
    signed_out,
    unknown,
};

pub const SignInOutcome = enum {
    signed_in,
    cancelled,
    timed_out,
    failed,
};

/// Whether the running sign-in program expects a pasted code from the browser,
/// derived from the program's live prompt output (not a hardcoded provider list).
pub const CodePrompt = enum {
    /// Sign-in completes without pasting a code; hide the paste field.
    never,
    /// Browser normally returns on its own, but the page may show a code;
    /// keep the paste field behind a small "I have a code" button.
    sometimes,
    /// Sign-in cannot finish without pasting a code; show the paste field immediately.
    always,
};

pub const SignInCallbacks = struct {
    ctx: *anyopaque,
    is_cancelled: *const fn (ctx: *anyopaque) bool,
    /// Called when the sign-in URL is captured. `cli_already_opened` is true
    /// when the provider CLI invokes the system browser launcher directly
    /// (ignoring `BROWSER` / `NO_OPEN_BROWSER`), so Verde should still enable
    /// `reopenPage` without opening a duplicate browser tab.
    on_url: *const fn (ctx: *anyopaque, url: []const u8, cli_already_opened: bool) void,
    on_user_code: *const fn (ctx: *anyopaque, code: []const u8) void,
    on_code_prompt: *const fn (ctx: *anyopaque, prompt: CodePrompt) void,
    /// Optional callback fired when sign-in transitions into (or out of) a state
    /// that currently expects the user to paste a code (for example, when Claude
    /// falls back to its short link without a local callback).
    on_expects_pasted_code: ?*const fn (ctx: *anyopaque, expects: bool) void = null,
    /// Polls for a code submitted by the user via `Engine.submitCode`; copies
    /// it into `out_buf` and returns the slice (or null if none is queued).
    take_pasted_code: *const fn (ctx: *anyopaque, out_buf: []u8) ?[]const u8,
    on_redacted_output: *const fn (ctx: *anyopaque, chunk: []const u8) void,
    /// Optional hook to stop before launching the browser (used in lab tests).
    stop_before_browser: bool = false,
    /// Optional atomic PGID slot updated while a sign-in child process is live so
    /// `Engine.cancel()` / `Engine.deinit()` can kill it synchronously on close.
    active_pgid: ?*std.atomic.Value(i32) = null,
    /// Grace period (ms) to wait for a `$BROWSER` capture after a printed link arrives.
    browser_capture_wait_ms: i64 = DEFAULT_BROWSER_CAPTURE_WAIT_MS,
};

// ---- Hidden PTY / Process tree runner -------------------------------------

pub const HiddenPty = struct {
    allocator: Allocator,
    posix: if (builtin.os.tag != .windows) struct {
        read_fd: std.posix.fd_t = -1,
        write_fd: std.posix.fd_t = -1,
        is_pty: bool = false,
        child_pid: ?std.posix.pid_t = null,
    } else void = if (builtin.os.tag != .windows) .{} else {},
    win: if (builtin.os.tag == .windows) struct {
        threaded: ?std.Io.Threaded = null,
        child: ?platform_process.OwnedChild = null,
        stdout_eof: bool = false,
        stderr_eof: bool = false,
    } else void = if (builtin.os.tag == .windows) .{} else {},

    pub const SpawnOpts = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        env_map: *const std.process.Environ.Map,
        transport: recipes.SignInTransport = .pty,
        /// Very wide PTY so long OAuth URLs never wrap across lines.
        cols: u16 = 4096,
        rows: u16 = 48,
    };

    pub const ExitStatus = struct {
        exited: bool,
        code: ?u8 = null,
        signal: ?u32 = null,
    };

    pub fn spawn(allocator: Allocator, opts: SpawnOpts) !HiddenPty {
        if (opts.argv.len == 0) return error.InvalidArguments;
        if (builtin.os.tag == .windows) {
            return spawnWindows(allocator, opts);
        }
        return spawnPosix(allocator, opts);
    }

    pub fn deinit(self: *HiddenPty) void {
        self.killTree();
    }

    /// Writes bytes (such as a pasted authorization code or Enter) to the PTY.
    pub fn writeInput(self: *HiddenPty, data: []const u8) !void {
        if (data.len == 0) return;
        if (builtin.os.tag == .windows) {
            const child = &(self.win.child orelse return error.ProcessNotRunning);
            const stdin = child.child.stdin orelse return error.BrokenPipe;
            const io = self.win.threaded.?.io();
            var wbuf: [1024]u8 = undefined;
            var writer = stdin.writer(io, &wbuf);
            try writer.interface.writeAll(data);
            try writer.interface.flush();
            return;
        }
        if (self.posix.write_fd < 0) return error.ProcessNotRunning;
        var offset: usize = 0;
        var retries: usize = 0;
        while (offset < data.len) {
            const rc = std.c.write(self.posix.write_fd, data[offset..].ptr, data.len - offset);
            if (rc > 0) {
                offset += @intCast(rc);
                retries = 0;
                continue;
            }
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err == .AGAIN and retries < 50) {
                retries += 1;
                sleepMs(10);
                continue;
            }
            return error.BrokenPipe;
        }
    }

    /// Non-blocking read of available bytes from the hidden PTY or pipe. Returns 0
    /// when no data is immediately ready; returns null on EOF / closed slave.
    /// On Windows, uses `PeekNamedPipe` + single `ReadFile` on BOTH stdout and
    /// stderr so partial lines arrive immediately without waiting for 4096 bytes
    /// and Cancel/timeout are never blocked.
    pub fn readAvailable(self: *HiddenPty, out: []u8) ?usize {
        if (out.len == 0) return 0;
        if (builtin.os.tag == .windows) {
            const child = &(self.win.child orelse return null);
            if (!self.win.stdout_eof) {
                if (child.child.stdout) |stdout_file| {
                    switch (winPeekAndRead(stdout_file.handle, out)) {
                        .data => |n| return n,
                        .would_block => {},
                        .eof => self.win.stdout_eof = true,
                    }
                } else {
                    self.win.stdout_eof = true;
                }
            }
            if (!self.win.stderr_eof) {
                if (child.child.stderr) |stderr_file| {
                    switch (winPeekAndRead(stderr_file.handle, out)) {
                        .data => |n| return n,
                        .would_block => {},
                        .eof => self.win.stderr_eof = true,
                    }
                } else {
                    self.win.stderr_eof = true;
                }
            }
            if (self.win.stdout_eof and self.win.stderr_eof) return null;
            return 0;
        }
        if (self.posix.read_fd < 0) return null;
        while (true) {
            const rc = std.c.read(self.posix.read_fd, out.ptr, out.len);
            if (rc > 0) return @intCast(rc);
            if (rc == 0) return null;
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .AGAIN => return 0,
                .IO => return null, // Linux returns EIO once slave side closes.
                else => return null,
            }
        }
    }

    /// Returns the child PID/PGID on POSIX (0 when not running or on Windows)
    /// so external cancellation can signal the process group immediately.
    pub fn posixChildPid(self: *const HiddenPty) i32 {
        if (builtin.os.tag == .windows) return 0;
        return if (self.posix.child_pid) |pid| @intCast(pid) else 0;
    }

    /// Non-blocking check for child exit. Uses `waitid(WNOWAIT)` before reaping
    /// so any straggling descendants in the child's process group are killed
    /// while the leader PID/PGID is still pinned.
    pub fn pollExit(self: *HiddenPty) ?ExitStatus {
        if (builtin.os.tag == .windows) {
            const child = &(self.win.child orelse return .{ .exited = true, .code = 0 });
            const io = self.win.threaded.?.io();
            const term = (child.poll(io) catch return .{ .exited = true, .code = 1 }) orelse return null;
            self.win.child = null;
            return switch (term) {
                .exited => |c| .{ .exited = true, .code = c },
                else => .{ .exited = true, .code = 1 },
            };
        }
        const pid = self.posix.child_pid orelse return .{ .exited = true, .code = 0 };
        const exited = platform_process.waitForExitedUnreaped(pid, true) catch false;
        if (!exited) return null;
        // Terminate any descendants left in the process group while pid is pinned.
        std.posix.kill(-pid, .KILL) catch {};
        return self.reapPosixBlocking(pid);
    }

    fn reapPosixBlocking(self: *HiddenPty, pid: std.posix.pid_t) ExitStatus {
        var status: c_int = 0;
        while (true) {
            const rc = std.c.waitpid(pid, &status, 0);
            if (rc > 0) {
                self.posix.child_pid = null;
                const raw: u32 = @bitCast(status);
                if (std.posix.W.IFEXITED(raw)) {
                    return .{ .exited = true, .code = std.posix.W.EXITSTATUS(raw) };
                }
                if (std.posix.W.IFSIGNALED(raw)) {
                    return .{ .exited = true, .signal = @intCast(@backingInt(std.posix.W.TERMSIG(raw))) };
                }
                return .{ .exited = true, .code = 1 };
            }
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            self.posix.child_pid = null;
            return .{ .exited = true, .code = 1 };
        }
    }

    /// Kills the entire process tree (process group on POSIX, job object on Windows)
    /// and reaps the child without leaving zombies or orphans.
    pub fn killTree(self: *HiddenPty) void {
        if (builtin.os.tag == .windows) {
            if (self.win.child) |*child| {
                child.kill(self.win.threaded.?.io());
                self.win.child = null;
            }
            if (self.win.threaded) |*threaded| {
                threaded.deinit();
                self.win.threaded = null;
            }
            return;
        }
        if (self.posix.child_pid) |pid| {
            // Child ran setsid(), so -pid targets its entire process group/session tree.
            std.posix.kill(-pid, .TERM) catch {
                std.posix.kill(pid, .TERM) catch {};
            };
            // Wait briefly without reaping so PGID stays pinned while checking exit.
            var waited_ms: usize = 0;
            while (waited_ms < 150) : (waited_ms += 15) {
                if (platform_process.waitForExitedUnreaped(pid, true) catch false) break;
                sleepMs(15);
            }
            // Always SIGKILL the whole process group before reaping, even if the
            // direct leader exited quickly on SIGTERM while a grandchild lingered.
            std.posix.kill(-pid, .KILL) catch {
                std.posix.kill(pid, .KILL) catch {};
            };
            _ = self.reapPosixBlocking(pid);
        }
        if (self.posix.write_fd >= 0 and self.posix.write_fd != self.posix.read_fd) {
            _ = std.c.close(self.posix.write_fd);
        }
        if (self.posix.read_fd >= 0) {
            _ = std.c.close(self.posix.read_fd);
        }
        self.posix.read_fd = -1;
        self.posix.write_fd = -1;
    }

    fn spawnWindows(allocator: Allocator, opts: SpawnOpts) !HiddenPty {
        var threaded: std.Io.Threaded = .init(allocator, .{});
        errdefer threaded.deinit();
        const owned = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = opts.argv,
            .cwd = if (opts.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = opts.env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .own_process_tree = true,
            .hide_window = true,
        });
        return .{
            .allocator = allocator,
            .win = .{ .threaded = threaded, .child = owned, .stdout_eof = false, .stderr_eof = false },
        };
    }

    const WinPipeRead = union(enum) {
        data: usize,
        would_block,
        eof,
    };

    const win_kernel32 = if (builtin.os.tag == .windows) struct {
        const HANDLE = std.os.windows.HANDLE;
        const BOOL = std.os.windows.BOOL;
        const DWORD = std.os.windows.DWORD;
        const LPVOID = std.os.windows.LPVOID;
        const LPDWORD = *DWORD;
        const ERROR_BROKEN_PIPE: DWORD = 109;
        const ERROR_PIPE_NOT_CONNECTED: DWORD = 233;
        const ERROR_NO_DATA: DWORD = 232;

        extern "kernel32" fn PeekNamedPipe(
            hNamedPipe: HANDLE,
            lpBuffer: ?LPVOID,
            nBufferSize: DWORD,
            lpBytesRead: ?LPDWORD,
            lpTotalBytesAvail: ?LPDWORD,
            lpBytesLeftThisMessage: ?LPDWORD,
        ) callconv(.winapi) BOOL;

        extern "kernel32" fn ReadFile(
            hFile: HANDLE,
            lpBuffer: [*]u8,
            nNumberOfBytesToRead: DWORD,
            lpNumberOfBytesRead: ?LPDWORD,
            lpOverlapped: ?*anyopaque,
        ) callconv(.winapi) BOOL;

        extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
    } else struct {};

    fn winPeekAndRead(handle: std.os.windows.HANDLE, out: []u8) WinPipeRead {
        if (builtin.os.tag != .windows) return .eof;
        var avail: win_kernel32.DWORD = 0;
        if (win_kernel32.PeekNamedPipe(handle, null, 0, null, &avail, null) == .FALSE) {
            const err = win_kernel32.GetLastError();
            if (err == win_kernel32.ERROR_BROKEN_PIPE or err == win_kernel32.ERROR_PIPE_NOT_CONNECTED) {
                return .eof;
            }
            return .eof;
        }
        if (avail == 0) return .would_block;
        const to_read: win_kernel32.DWORD = @intCast(@min(@as(usize, avail), out.len));
        var got: win_kernel32.DWORD = 0;
        if (win_kernel32.ReadFile(handle, out.ptr, to_read, &got, null) == .FALSE) {
            const err = win_kernel32.GetLastError();
            if (err == win_kernel32.ERROR_NO_DATA) return .would_block;
            return .eof;
        }
        return if (got == 0) .eof else .{ .data = @intCast(got) };
    }

    fn spawnPosix(allocator: Allocator, opts: SpawnOpts) !HiddenPty {
        const executable = try process_env.resolveExecutableInEnvMapAlloc(allocator, opts.env_map, opts.argv[0]);
        defer allocator.free(executable);

        // Prepare null-terminated argv and envp BEFORE fork so the child does zero allocations.
        const argv_z = try allocator.allocSentinel(?[*:0]const u8, opts.argv.len, null);
        defer {
            for (argv_z) |maybe_ptr| {
                if (maybe_ptr) |ptr| allocator.free(std.mem.span(ptr));
            }
            allocator.free(argv_z);
        }
        @memset(argv_z, null);
        argv_z[0] = (try allocator.dupeSentinel(u8, executable, 0)).ptr;
        for (opts.argv[1..], 1..) |arg, idx| {
            argv_z[idx] = (try allocator.dupeSentinel(u8, arg, 0)).ptr;
        }

        const envp_z = try buildEnvpAlloc(allocator, opts.env_map);
        defer freeEnvp(allocator, envp_z);

        const cwd_z: ?[:0]u8 = if (opts.cwd) |c| try allocator.dupeSentinel(u8, c, 0) else null;
        defer if (cwd_z) |c| allocator.free(c);

        if (opts.transport == .pipe) {
            var stdin_fds: [2]std.posix.fd_t = .{ -1, -1 };
            var out_fds: [2]std.posix.fd_t = .{ -1, -1 };
            if (std.c.pipe(&stdin_fds) != 0) return error.PipeFailed;
            errdefer {
                _ = std.c.close(stdin_fds[0]);
                _ = std.c.close(stdin_fds[1]);
            }
            if (std.c.pipe(&out_fds) != 0) return error.PipeFailed;
            errdefer {
                _ = std.c.close(out_fds[0]);
                _ = std.c.close(out_fds[1]);
            }

            _ = std.c.fcntl(stdin_fds[1], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            _ = std.c.fcntl(out_fds[0], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            const cur_flags = std.c.fcntl(out_fds[0], std.c.F.GETFL, @as(c_int, 0));
            if (cur_flags >= 0) {
                _ = std.c.fcntl(out_fds[0], std.c.F.SETFL, cur_flags | posix_pty.O_NONBLOCK);
            }

            const pid = posix_pty.fork();
            if (pid < 0) return error.ForkFailed;
            if (pid == 0) {
                if (builtin.os.tag == .linux) {
                    _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(std.posix.SIG.KILL), 0, 0, 0);
                }
                _ = posix_pty.setpgid(0, 0);
                _ = std.c.dup2(stdin_fds[0], 0);
                _ = std.c.dup2(out_fds[1], 1);
                _ = std.c.dup2(out_fds[1], 2);
                _ = std.c.close(stdin_fds[0]);
                _ = std.c.close(stdin_fds[1]);
                _ = std.c.close(out_fds[0]);
                _ = std.c.close(out_fds[1]);
                if (cwd_z) |dir| {
                    if (std.c.chdir(dir.ptr) != 0) posix_pty._exit(126);
                }
                _ = posix_pty.execve(argv_z[0].?, argv_z.ptr, envp_z.ptr);
                posix_pty._exit(127);
            }

            // Close the fork-to-setsid window in pipe mode so immediate cancel
            // can always signal process group `-pid`.
            _ = posix_pty.setpgid(pid, pid);
            _ = std.c.close(stdin_fds[0]);
            _ = std.c.close(out_fds[1]);
            return .{
                .allocator = allocator,
                .posix = .{
                    .read_fd = out_fds[0],
                    .write_fd = stdin_fds[1],
                    .is_pty = false,
                    .child_pid = pid,
                },
            };
        }

        const master_fd = posix_pty.posix_openpt(posix_pty.O_RDWR | posix_pty.O_NOCTTY);
        if (master_fd < 0) return error.PtyOpenFailed;
        errdefer _ = std.c.close(master_fd);

        if (posix_pty.grantpt(master_fd) != 0) return error.PtySetupFailed;
        if (posix_pty.unlockpt(master_fd) != 0) return error.PtySetupFailed;
        // `ptsname` uses a static buffer in libc; serialize copy across threads.
        const slave_name = blk: {
            posix_pty.ptsname_mutex.lock();
            defer posix_pty.ptsname_mutex.unlock();
            const slave_name_ptr = posix_pty.ptsname(master_fd) orelse return error.PtySetupFailed;
            break :blk try allocator.dupeSentinel(u8, std.mem.span(slave_name_ptr), 0);
        };
        defer allocator.free(slave_name);

        // Set wide window size so long OAuth URLs do not wrap across lines.
        var winsize: posix_pty.Winsize = .{ .ws_row = opts.rows, .ws_col = opts.cols };
        _ = posix_pty.ioctl(master_fd, posix_pty.TIOCSWINSZ, &winsize);

        // Mark master CLOEXEC and non-blocking.
        _ = std.c.fcntl(master_fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        const cur_flags = std.c.fcntl(master_fd, std.c.F.GETFL, @as(c_int, 0));
        if (cur_flags >= 0) {
            _ = std.c.fcntl(master_fd, std.c.F.SETFL, cur_flags | posix_pty.O_NONBLOCK);
        }

        const pid = posix_pty.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            if (builtin.os.tag == .linux) {
                _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(std.posix.SIG.KILL), 0, 0, 0);
            }
            // Child process: start a new session and attach the slave PTY as controlling TTY.
            _ = posix_pty.setsid();
            const slave_fd = posix_pty.open(slave_name.ptr, posix_pty.O_RDWR, 0);
            if (slave_fd < 0) posix_pty._exit(126);
            _ = posix_pty.ioctl(slave_fd, posix_pty.TIOCSCTTY, @as(c_int, 0));
            _ = std.c.dup2(slave_fd, 0);
            _ = std.c.dup2(slave_fd, 1);
            _ = std.c.dup2(slave_fd, 2);
            if (slave_fd > 2) _ = std.c.close(slave_fd);
            _ = std.c.close(master_fd);
            if (cwd_z) |dir| {
                if (std.c.chdir(dir.ptr) != 0) posix_pty._exit(126);
            }
            _ = posix_pty.execve(argv_z[0].?, argv_z.ptr, envp_z.ptr);
            posix_pty._exit(127);
        }

        return .{
            .allocator = allocator,
            .posix = .{
                .read_fd = master_fd,
                .write_fd = master_fd,
                .is_pty = true,
                .child_pid = pid,
            },
        };
    }
};

const posix_pty = if (builtin.os.tag != .windows) struct {
    const O_RDWR: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR });
    const O_NOCTTY: c_int = @bitCast(std.c.O{ .NOCTTY = true });
    const O_NONBLOCK: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;
    const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;

    const Winsize = extern struct {
        ws_row: u16,
        ws_col: u16,
        ws_xpixel: u16 = 0,
        ws_ypixel: u16 = 0,
    };

    var ptsname_mutex: state_sync.Mutex = .{};

    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    extern "c" fn setsid() std.posix.pid_t;
    extern "c" fn setpgid(pid: std.posix.pid_t, pgid: std.posix.pid_t) c_int;
    extern "c" fn fork() std.posix.pid_t;
    extern "c" fn open(path: [*:0]const u8, flags: c_int, mode: std.c.mode_t) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn rmdir(path: [*:0]const u8) c_int;
} else struct {};

fn buildEnvpAlloc(allocator: Allocator, env_map: *const std.process.Environ.Map) ![:null]?[*:0]const u8 {
    var count: usize = 0;
    var it = env_map.iterator();
    while (it.next()) |_| count += 1;

    const envp = try allocator.allocSentinel(?[*:0]const u8, count, null);
    @memset(envp, null);
    errdefer freeEnvp(allocator, envp);

    var idx: usize = 0;
    var it2 = env_map.iterator();
    while (it2.next()) |entry| {
        const line = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
        envp[idx] = line.ptr;
        idx += 1;
    }
    return envp;
}

fn freeEnvp(allocator: Allocator, envp: [:null]?[*:0]const u8) void {
    for (envp) |maybe_ptr| {
        if (maybe_ptr) |ptr| allocator.free(std.mem.span(ptr));
    }
    allocator.free(envp);
}

fn sleepMs(ms: u64) void {
    var threaded = std.Io.Threaded.init_single_threaded;
    std.Io.sleep(threaded.io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs() i64 {
    var threaded = std.Io.Threaded.init_single_threaded;
    return @intCast(@divTrunc(std.Io.Clock.awake.now(threaded.io()).nanoseconds, std.time.ns_per_ms));
}

// ---- ANSI stripping, URL/code parsing, and secret redaction ---------------

/// Used ONLY by `redactSensitiveAlloc` (never by sign-in link extraction) to
/// keep redacting wrapped URLs in installer logs.
fn isRedactionProseLineStart(rest: []const u8) bool {
    if (rest.len == 0) return true;
    if (rest[0] == '\n' or rest[0] == ' ' or rest[0] == '\t') return true;
    if (std.ascii.startsWithIgnoreCase(rest, "http://") or std.ascii.startsWithIgnoreCase(rest, "https://")) return true;
    var j: usize = 0;
    while (j < rest.len and j < 24 and rest[j] != '\n' and rest[j] != ' ') : (j += 1) {
        if (rest[j] == ':' and j + 1 < rest.len and rest[j + 1] == ' ') return true;
    }
    return false;
}

/// Removes ANSI CSI/OSC/ESC sequences and carriage returns from terminal output.
pub fn stripAnsiAlloc(allocator: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b == 0x1b and i + 1 < input.len) {
            i += 1;
            switch (input[i]) {
                '[' => {
                    i += 1;
                    while (i < input.len and (input[i] < 0x40 or input[i] > 0x7e)) i += 1;
                    if (i < input.len) i += 1;
                },
                ']' => {
                    i += 1;
                    while (i < input.len) {
                        if (input[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                },
                else => i += 1,
            }
            continue;
        }
        i += 1;
        if (b == '\r') continue;
        try out.append(allocator, b);
    }
    return out.toOwnedSlice(allocator);
}

/// Validates that `url` is a clean HTTPS URL with no spaces, quotes, or
/// ASCII control characters before handing it to a browser opener.
pub fn isSafeHttpsAuthUrl(url: []const u8) bool {
    if (url.len <= "https://a.b".len or url.len > 4096) return false;
    if (!std.ascii.startsWithIgnoreCase(url, "https://")) return false;
    for (url) |c| {
        if (!isUrlChar(c)) return false;
    }
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const host_comp = uri.host orelse return false;
    var host_buf: [256]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return false;
    return host.len > 0;
}

pub const ExtractedUrl = struct {
    url: []u8,
    /// True when the URL is clearly terminated by whitespace/punctuation or a
    /// non-continuation line (not sitting incomplete at the buffer tail).
    complete: bool,

    pub fn deinit(self: *ExtractedUrl, allocator: Allocator) void {
        std.crypto.secureZero(u8, self.url);
        allocator.free(self.url);
    }
};

fn indexOfHttpsIgnoreCase(haystack: []const u8, start_pos: usize) ?usize {
    const needle = "https://";
    if (haystack.len < needle.len or start_pos > haystack.len - needle.len) return null;
    var i = start_pos;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Extracts the most likely HTTPS sign-in URL from ANSI-stripped terminal text.
/// Our hidden PTY is 4096 columns wide so long OAuth links never wrap; we never
/// glue text from a following line onto a link. A link is `complete == true`
/// ONLY when whitespace, a line end, or a non-URL delimiter follows it (never
/// merely because output paused).
pub fn extractSignInUrlRejoinedAlloc(allocator: Allocator, clean_text: []const u8) !?ExtractedUrl {
    var best_auth: ?ExtractedUrl = null;
    errdefer if (best_auth) |*u| u.deinit(allocator);
    var first_non_docs: ?ExtractedUrl = null;
    errdefer if (first_non_docs) |*u| u.deinit(allocator);

    var pos: usize = 0;
    while (pos < clean_text.len) {
        const start = indexOfHttpsIgnoreCase(clean_text, pos) orelse break;
        var end = start + "https://".len;
        while (end < clean_text.len and isUrlChar(clean_text[end])) : (end += 1) {}
        // Complete ONLY when a non-URL terminator (whitespace, `\n`, quote, paren, etc.)
        // has actually arrived after the URL — never when the URL still sits at buffer EOF.
        const complete = end < clean_text.len;
        pos = end;

        var trimmed_end = end;
        while (trimmed_end > start + "https://".len and isTrailingUrlPunct(clean_text[trimmed_end - 1])) {
            trimmed_end -= 1;
        }

        const candidate = clean_text[start..trimmed_end];
        if (!isSafeHttpsAuthUrl(candidate)) continue;

        const owned = try allocator.dupe(u8, candidate);
        if (isAuthLikeUrl(owned)) {
            if (best_auth) |*old| old.deinit(allocator);
            best_auth = .{ .url = owned, .complete = complete };
            break;
        }
        if (first_non_docs == null and !isDocsLikeUrl(owned)) {
            first_non_docs = .{ .url = owned, .complete = complete };
        } else {
            std.crypto.secureZero(u8, owned);
            allocator.free(owned);
        }
    }

    if (best_auth) |auth_u| {
        if (first_non_docs) |*other| other.deinit(allocator);
        return auth_u;
    }
    return first_non_docs;
}

/// Extracts the most likely HTTPS sign-in URL from ANSI-stripped terminal text.
/// Prefers OAuth/login/device/authorize URLs over documentation links.
pub fn extractSignInUrl(clean_text: []const u8) ?[]const u8 {
    var first_https: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < clean_text.len) {
        const start = indexOfHttpsIgnoreCase(clean_text, pos) orelse break;
        var end = start + "https://".len;
        while (end < clean_text.len and isUrlChar(clean_text[end])) end += 1;
        while (end > start and isTrailingUrlPunct(clean_text[end - 1])) end -= 1;
        pos = end;

        const url = clean_text[start..end];
        if (!isSafeHttpsAuthUrl(url)) continue;
        if (isAuthLikeUrl(url)) return url;
        if (first_https == null and !isDocsLikeUrl(url)) first_https = url;
    }
    return first_https;
}

fn isUrlChar(c: u8) bool {
    if (c <= 0x20 or c >= 0x7f) return false;
    return switch (c) {
        '"', '\'', '<', '>', '`', '{', '}', '|', '^', '[', ']' => false,
        else => true,
    };
}

fn isTrailingUrlPunct(c: u8) bool {
    return switch (c) {
        '.', ',', ';', ':', ')', ']', '!', '?' => true,
        else => false,
    };
}

fn isAuthLikeUrl(url: []const u8) bool {
    const needles = [_][]const u8{
        "oauth",
        "login",
        "authorize",
        "device",
        "signin",
        "sign-in",
        "auth",
        "accounts.google.com",
        "activate",
        "verify",
    };
    for (needles) |needle| {
        if (std.ascii.findIgnoreCase(url, needle) != null) return true;
    }
    return false;
}

fn isDocsLikeUrl(url: []const u8) bool {
    return std.ascii.findIgnoreCase(url, "/docs") != null or
        std.ascii.findIgnoreCase(url, "docs.") != null;
}

/// Extracts a short device-auth user code (e.g. `ABCD-EFGH`, `1234-5678`,
/// or a prompted `XXX-XXX` / `XXXX-XXXX-XXXX` code) from ANSI-stripped text.
/// Ignores tokens inside URLs and ISO dates (`YYYY-MM-DD`).
pub fn extractUserCode(clean_text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < clean_text.len) {
        // Skip URLs completely so query params / path segments are never mistaken for codes.
        if (std.mem.startsWith(u8, clean_text[i..], "https://") or std.mem.startsWith(u8, clean_text[i..], "http://")) {
            while (i < clean_text.len and isUrlChar(clean_text[i])) i += 1;
            continue;
        }
        if (isCodeChar(clean_text[i])) {
            const start = i;
            while (i < clean_text.len and (isCodeChar(clean_text[i]) or clean_text[i] == '-')) i += 1;
            const token = clean_text[start..i];
            if (isStandaloneDeviceCode(token)) return token;
            if (isContextualDeviceCode(clean_text, start, token)) return token;
            continue;
        }
        i += 1;
    }
    return null;
}

fn isCodeChar(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
}

fn isStandaloneDeviceCode(token: []const u8) bool {
    // Classic 4-4 device code (e.g. WDJB-MJHT, 1A2B-3C4D, 8421-9034).
    if (token.len != 9 or token[4] != '-') return false;
    var has_upper = false;
    var digits: usize = 0;
    for (token, 0..) |c, idx| {
        if (idx == 4) continue;
        if (c >= 'A' and c <= 'Z') has_upper = true else if (c >= '0' and c <= '9') digits += 1 else return false;
    }
    // Reject all-digit 4-4 pairs that look like year ranges (e.g. 2025-2026).
    if (!has_upper and digits == 8 and (std.mem.startsWith(u8, token, "19") or std.mem.startsWith(u8, token, "20"))) {
        return false;
    }
    return true;
}

fn isContextualDeviceCode(text: []const u8, start: usize, token: []const u8) bool {
    if (token.len < 6 or token.len > 14) return false;
    if (token[0] == '-' or token[token.len - 1] == '-') return false;
    var has_dash = false;
    var has_upper = false;
    for (token) |c| {
        if (c == '-') {
            has_dash = true;
        } else if (c >= 'A' and c <= 'Z') {
            has_upper = true;
        } else if (c < '0' or c > '9') {
            return false;
        }
    }
    if (!has_dash and !has_upper) return false;
    // Reject ISO dates like 2026-12-28.
    if (token.len == 10 and token[4] == '-' and token[7] == '-' and !has_upper) return false;

    const window_start = if (start > 120) start - 120 else 0;
    const prefix = text[window_start..start];
    return std.ascii.findIgnoreCase(prefix, "code") != null or
        std.ascii.findIgnoreCase(prefix, "enter") != null or
        std.ascii.findIgnoreCase(prefix, "confirm") != null;
}

/// Classifies whether terminal output asks the user to paste an authorization
/// code or callback URL: `.never` (no prompt), `.sometimes` (optional fallback
/// such as "if prompted", "or paste", or "if the browser doesn't return"), or
/// `.always` (unconditional prompt required to complete sign-in).
pub fn classifyCodePrompt(clean_text: []const u8) CodePrompt {
    const prompts = [_][]const u8{
        "paste code here",
        "paste the code",
        "paste authorization code",
        "paste the authorization code",
        "paste authentication code",
        "paste your code",
        "paste the callback",
        "paste the full callback",
        "paste redirect url",
        "paste the redirect url",
        "enter the authorization code",
        "enter authorization code",
        "api key",
    };
    const optional_markers = [_][]const u8{
        "if prompted",
        "if the browser",
        "if your browser",
        "if it doesn't",
        "if needed",
        "or paste",
        "optional",
    };

    var result: CodePrompt = .never;
    var prev_line: []const u8 = "";
    var lines = std.mem.splitScalar(u8, clean_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
        if (line.len == 0) continue;

        var matched = false;
        for (prompts) |p| {
            if (std.ascii.findIgnoreCase(line, p) != null) {
                matched = true;
                break;
            }
        }
        if (matched) {
            var is_optional = false;
            for (optional_markers) |opt| {
                if (std.ascii.findIgnoreCase(line, opt) != null or
                    std.ascii.findIgnoreCase(prev_line, opt) != null)
                {
                    is_optional = true;
                    break;
                }
            }
            if (!is_optional) return .always;
            result = .sometimes;
        }
        prev_line = line;
    }
    return result;
}

/// Returns true when terminal output asks the user to paste an auth code or API key.
pub fn detectsPastedCodePrompt(clean_text: []const u8) bool {
    return classifyCodePrompt(clean_text) != .never;
}

/// Strips ANSI escapes, removes HTTP(S) links (case-insensitive, including
/// wrapped lines), device codes, and token-like secrets. Used ONLY for
/// installation command output — sign-in never sends provider output to Details.
pub fn redactSensitiveAlloc(allocator: Allocator, raw: []const u8) ![]u8 {
    const clean = try stripAnsiAlloc(allocator, raw);
    defer {
        std.crypto.secureZero(u8, clean);
        allocator.free(clean);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < clean.len) {
        // 1. Remove any http:// or https:// URL (case-insensitive, including wrapped lines).
        if (std.ascii.startsWithIgnoreCase(clean[i..], "https://") or std.ascii.startsWithIgnoreCase(clean[i..], "http://")) {
            while (i < clean.len) {
                if (isUrlChar(clean[i])) {
                    i += 1;
                    continue;
                }
                if (clean[i] == '\n' and i + 1 < clean.len and !isRedactionProseLineStart(clean[i + 1 ..]) and isUrlChar(clean[i + 1])) {
                    i += 1;
                    continue;
                }
                break;
            }
            try out.appendSlice(allocator, "[link removed]");
            continue;
        }
        // 2. Remove Bearer / API key / JWT / JSON / cookie / HTTP auth header secrets.
        if (matchSecretPrefix(clean, i)) |skip_len| {
            i += skip_len;
            try out.appendSlice(allocator, "[redacted]");
            continue;
        }
        // 3. Remove device codes (standalone XXXX-XXXX and contextual codes, any case/digits).
        if (std.ascii.isAlphanumeric(clean[i])) {
            const start = i;
            while (i < clean.len and (std.ascii.isAlphanumeric(clean[i]) or clean[i] == '-')) i += 1;
            const tok = clean[start..i];
            if (isStandaloneDeviceCode(tok) or isContextualDeviceCode(clean, start, tok) or isContextualAnyCode(clean, start, tok)) {
                try out.appendSlice(allocator, "[code removed]");
                continue;
            }
            try out.appendSlice(allocator, tok);
            continue;
        }
        try out.append(allocator, clean[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn isContextualAnyCode(text: []const u8, start: usize, token: []const u8) bool {
    if (token.len < 6 or token.len > 24) return false;
    if (token[0] == '-' or token[token.len - 1] == '-') return false;
    var has_digit = false;
    var has_dash = false;
    for (token) |c| {
        if (std.ascii.isDigit(c)) has_digit = true;
        if (c == '-') has_dash = true;
    }
    if (!has_digit and !has_dash) return false;
    const window_start = if (start > 64) start - 64 else 0;
    const prefix = text[window_start..start];
    return std.ascii.findIgnoreCase(prefix, "code:") != null or
        std.ascii.findIgnoreCase(prefix, "code ") != null or
        std.ascii.findIgnoreCase(prefix, "otp") != null;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn matchSecretPrefix(clean: []const u8, pos: usize) ?usize {
    const slice = clean[pos..];
    const at_boundary = pos == 0 or !isIdentChar(clean[pos - 1]);

    // 1. HTTP headers whose values may contain spaces/semicolons (Authorization,
    //    Proxy-Authorization, Cookie, Set-Cookie, X-Api-Key, etc.).
    if (at_boundary) {
        const header_names = [_][]const u8{
            "proxy-authorization:",
            "authorization:",
            "set-cookie:",
            "cookie:",
            "x-api-key:",
            "x-auth-token:",
            "x-access-token:",
            "x-session-token:",
            "anthropic-api-key:",
        };
        for (header_names) |hdr| {
            if (std.ascii.startsWithIgnoreCase(slice, hdr)) {
                var end = hdr.len;
                while (end < slice.len and slice[end] != '\n' and slice[end] != '\r' and slice[end] != '"' and slice[end] != '}') {
                    end += 1;
                }
                if (end > hdr.len) return end;
            }
        }
    }

    // 2. JSON and escaped-JSON string fields (`"accessToken":"..."`, `\"refreshToken\": \"...\"`, etc.).
    const is_escaped_quote = slice.len >= 2 and slice[0] == '\\' and slice[1] == '"';
    if (slice.len > 0 and (slice[0] == '"' or is_escaped_quote)) {
        const q_len: usize = if (is_escaped_quote) 2 else 1;
        const json_keys = [_][]const u8{
            "accesstoken",
            "access_token",
            "access-token",
            "refreshtoken",
            "refresh_token",
            "refresh-token",
            "idtoken",
            "id_token",
            "id-token",
            "sessiontoken",
            "session_token",
            "authtoken",
            "auth_token",
            "oauthtoken",
            "oauth_token",
            "bearertoken",
            "bearer_token",
            "apikey",
            "api_key",
            "api-key",
            "clientsecret",
            "client_secret",
            "set-cookie",
            "cookie",
            "authorization",
            "proxy-authorization",
            "token",
        };
        const after_open = slice[q_len..];
        for (json_keys) |key| {
            if (after_open.len <= key.len + q_len) continue;
            if (!std.ascii.startsWithIgnoreCase(after_open, key)) continue;
            const close_slice = after_open[key.len..];
            const closed_ok = if (is_escaped_quote)
                close_slice.len >= 2 and close_slice[0] == '\\' and close_slice[1] == '"'
            else
                close_slice.len >= 1 and close_slice[0] == '"';
            if (!closed_ok) continue;

            var p = q_len + key.len + q_len;
            while (p < slice.len and (slice[p] == ' ' or slice[p] == '\t')) p += 1;
            if (p >= slice.len or slice[p] != ':') continue;
            p += 1;
            while (p < slice.len and (slice[p] == ' ' or slice[p] == '\t')) p += 1;

            if (is_escaped_quote) {
                if (p + 1 < slice.len and slice[p] == '\\' and slice[p + 1] == '"') {
                    p += 2;
                    while (p < slice.len and slice[p] != '\n' and slice[p] != '\r') {
                        if (slice[p] == '\\' and p + 1 < slice.len and slice[p + 1] == '"') {
                            p += 2;
                            break;
                        }
                        if (slice[p] == '\\' and p + 1 < slice.len) p += 2 else p += 1;
                    }
                    return p;
                }
            } else if (p < slice.len and slice[p] == '"') {
                p += 1;
                while (p < slice.len and slice[p] != '"' and slice[p] != '\n' and slice[p] != '\r') {
                    if (slice[p] == '\\' and p + 1 < slice.len) p += 2 else p += 1;
                }
                if (p < slice.len and slice[p] == '"') p += 1;
                return p;
            }
        }
    }

    // 3. Unquoted `key=value` / `key: value` token assignments (case-insensitive).
    if (at_boundary) {
        const kv_keys = [_][]const u8{
            "accesstoken",
            "access_token",
            "refreshtoken",
            "refresh_token",
            "idtoken",
            "id_token",
            "sessiontoken",
            "session_token",
            "authtoken",
            "auth_token",
            "apikey",
            "api_key",
            "clientsecret",
            "client_secret",
            "cookie",
            "set-cookie",
        };
        for (kv_keys) |key| {
            if (slice.len <= key.len + 1) continue;
            if (!std.ascii.startsWithIgnoreCase(slice, key)) continue;
            var p = key.len;
            if (slice[p] == '=') {
                p += 1;
            } else if (slice[p] == ':') {
                p += 1;
                while (p < slice.len and (slice[p] == ' ' or slice[p] == '\t')) p += 1;
            } else {
                continue;
            }
            const val_start = p;
            while (p < slice.len and !std.ascii.isWhitespace(slice[p]) and slice[p] != '"' and slice[p] != '\'' and slice[p] != ',' and slice[p] != '}' and slice[p] != '&' and slice[p] != ';') {
                p += 1;
            }
            if (p > val_start) return p;
        }
    }

    // 4. Known token prefixes (Bearer, Basic, API keys, JWTs).
    const prefixes = [_][]const u8{
        "Bearer ",
        "bearer ",
        "Basic ",
        "sk-",
        "gho_",
        "ghp_",
        "ghu_",
        "ghs_",
        "github_pat_",
        "xai-",
        "AIza",
        "ya29.",
        "eyJ",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, slice, prefix)) {
            var end = prefix.len;
            while (end < slice.len and !std.ascii.isWhitespace(slice[end]) and slice[end] != '"' and slice[end] != '\'' and slice[end] != ',' and slice[end] != '}') {
                end += 1;
            }
            if (end > prefix.len) return end;
        }
    }
    return null;
}

// ---- Provider status checks (non-interactive) -----------------------------

/// Checks whether `provider` is already signed in using its non-interactive
/// status command (or local read-only auth record for Muse), never modifying
/// existing credentials.
pub fn checkAuthStatus(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    chosen_account: ?[]const u8,
) AuthCheckState {
    return checkAuthStatusCancellable(allocator, provider, env_map, chosen_account, null, null);
}

/// Cancellable version of `checkAuthStatus` that terminates any hung status
/// child process tree within 25 ms when `cancel_flag` flips.
pub fn checkAuthStatusCancellable(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    chosen_account: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    return switch (provider) {
        .codex => checkCodexStatus(allocator, env_map, cancel_flag, active_pgid),
        .claude => checkClaudeStatus(allocator, env_map, cancel_flag, active_pgid),
        .cursor => checkCursorStatus(allocator, env_map, cancel_flag, active_pgid),
        .fx => checkFxStatus(allocator, env_map, cancel_flag, active_pgid),
        .muse => checkMuseStatus(allocator, env_map),
        .pi => checkPiStatus(allocator, env_map, chosen_account, cancel_flag, active_pgid),
        .opencode => checkOpencodeStatus(allocator, env_map, cancel_flag, active_pgid),
        .grok => checkGrokStatus(allocator, env_map, cancel_flag, active_pgid),
        .antigravity => checkAntigravityStatus(allocator, env_map, cancel_flag, active_pgid),
        .custom_acp => .unknown,
    };
}

pub const CancellableCommandResult = struct {
    exit_code: ?u8 = null,
    cancelled: bool = false,
    timed_out: bool = false,
    output: []u8,

    pub fn deinit(self: *CancellableCommandResult, allocator: Allocator) void {
        std.crypto.secureZero(u8, self.output);
        allocator.free(self.output);
    }
};

/// Runs a subprocess in its own process group (POSIX) / Job Object (Windows)
/// with bounded output, deadline, and immediate tree termination on `cancel_flag`.
pub fn runCancellableCommand(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    argv: []const []const u8,
    cwd: ?[]const u8,
    timeout_ms: i64,
    max_output_bytes: usize,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) !CancellableCommandResult {
    var pty = try HiddenPty.spawn(allocator, .{
        .argv = argv,
        .cwd = cwd,
        .env_map = env_map,
        .transport = .pipe,
    });
    if (active_pgid) |pg| pg.store(pty.posixChildPid(), .release);
    defer {
        if (active_pgid) |pg| pg.store(0, .release);
        pty.deinit();
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, out.items);
        out.deinit(allocator);
    }
    var buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);

    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) {
                pty.killTree();
                return .{ .cancelled = true, .output = try out.toOwnedSlice(allocator) };
            }
        }
        if (nowMs() >= deadline) {
            pty.killTree();
            return .{ .timed_out = true, .output = try out.toOwnedSlice(allocator) };
        }
        if (pty.readAvailable(&buf)) |n| {
            if (n > 0) {
                if (out.items.len < max_output_bytes) {
                    const take = @min(n, max_output_bytes - out.items.len);
                    try out.appendSlice(allocator, buf[0..take]);
                }
                continue;
            }
        } else {
            if (pty.pollExit()) |st| {
                return .{ .exit_code = st.code, .output = try out.toOwnedSlice(allocator) };
            }
        }
        if (pty.pollExit()) |st| {
            // Drain any remaining buffered bytes after exit.
            while (pty.readAvailable(&buf)) |n| {
                if (n == 0) break;
                if (out.items.len < max_output_bytes) {
                    const take = @min(n, max_output_bytes - out.items.len);
                    try out.appendSlice(allocator, buf[0..take]);
                }
            }
            return .{ .exit_code = st.code, .output = try out.toOwnedSlice(allocator) };
        }
        sleepMs(20);
    }
}

const StatusRunResult = struct {
    exit_code: u8,
    stdout: []u8,

    fn deinit(self: *StatusRunResult, allocator: Allocator) void {
        std.crypto.secureZero(u8, self.stdout);
        allocator.free(self.stdout);
    }
};

fn runStatusCommand(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    argv: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) ?StatusRunResult {
    var res = runCancellableCommand(
        allocator,
        env_map,
        argv,
        null,
        DEFAULT_STATUS_TIMEOUT_MS,
        MAX_STATUS_OUTPUT_BYTES,
        cancel_flag,
        active_pgid,
    ) catch return null;
    if (res.cancelled or res.timed_out or res.exit_code == null) {
        res.deinit(allocator);
        return null;
    }
    return .{ .exit_code = res.exit_code.?, .stdout = res.output };
}

fn checkCodexStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    var res = runStatusCommand(allocator, env_map, &.{ "codex", "login", "status" }, cancel_flag, active_pgid) orelse return .unknown;
    defer res.deinit(allocator);
    if (std.ascii.findIgnoreCase(res.stdout, "not logged in") != null) return .signed_out;
    // Genuine `codex login status` prints "Logged in using ..."; reject empty exit-0 shims.
    if (res.exit_code == 0 and std.ascii.findIgnoreCase(res.stdout, "logged in") != null) return .signed_in;
    return .unknown;
}

fn checkClaudeStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    var res = runStatusCommand(allocator, env_map, &.{ "claude", "auth", "status" }, cancel_flag, active_pgid) orelse return .unknown;
    defer res.deinit(allocator);
    return parseClaudeAuthStatus(allocator, res.stdout);
}

pub fn parseClaudeAuthStatus(allocator: Allocator, raw: []const u8) AuthCheckState {
    const clean = stripAnsiAlloc(allocator, raw) catch return .unknown;
    defer {
        std.crypto.secureZero(u8, clean);
        allocator.free(clean);
    }
    if (std.mem.indexOfScalar(u8, clean, '{')) |open| {
        if (std.mem.lastIndexOfScalar(u8, clean, '}')) |close| {
            if (close > open) {
                if (std.json.parseFromSlice(std.json.Value, allocator, clean[open .. close + 1], .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("loggedIn")) |v| {
                            if (v == .bool) return if (v.bool) .signed_in else .signed_out;
                        }
                    }
                } else |_| {}
            }
        }
    }
    return .unknown;
}

fn checkCursorStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    // `cursor-agent status --format json` always exits 0; read `isAuthenticated`.
    var res = runStatusCommand(allocator, env_map, &.{ "cursor-agent", "status", "--format", "json" }, cancel_flag, active_pgid) orelse return .unknown;
    defer res.deinit(allocator);
    const parsed = parseCursorAuthStatusJson(allocator, res.stdout);
    if (parsed != .unknown) return parsed;
    if (std.ascii.findIgnoreCase(res.stdout, "not logged in") != null) return .signed_out;
    return .unknown;
}

pub fn parseCursorAuthStatusJson(allocator: Allocator, raw: []const u8) AuthCheckState {
    const clean = stripAnsiAlloc(allocator, raw) catch return .unknown;
    defer {
        std.crypto.secureZero(u8, clean);
        allocator.free(clean);
    }
    const open = std.mem.indexOfScalar(u8, clean, '{') orelse return .unknown;
    const close = std.mem.lastIndexOfScalar(u8, clean, '}') orelse return .unknown;
    if (close <= open) return .unknown;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, clean[open .. close + 1], .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value != .object) return .unknown;
    if (parsed.value.object.get("isAuthenticated")) |v| {
        if (v == .bool) return if (v.bool) .signed_in else .signed_out;
    }
    return .unknown;
}

fn checkFxStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    var res = runStatusCommand(allocator, env_map, &.{ "fx", "status", "--json" }, cancel_flag, active_pgid) orelse return .unknown;
    defer res.deinit(allocator);
    return parseFxAuthStatus(allocator, res.stdout);
}

pub fn parseFxAuthStatus(allocator: Allocator, payload: []const u8) AuthCheckState {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value != .object) return .unknown;
    const auth_val = parsed.value.object.get("auth") orelse return .unknown;
    if (auth_val != .string) return .unknown;
    const trimmed = std.mem.trim(u8, auth_val.string, &std.ascii.whitespace);
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "missing") or std.ascii.eqlIgnoreCase(trimmed, "none")) {
        return .signed_out;
    }
    const expired = if (parsed.value.object.get("auth_expired")) |v| (v == .bool and v.bool) else false;
    const refreshable = if (parsed.value.object.get("auth_refreshable")) |v| (v == .bool and v.bool) else false;
    if (expired and !refreshable) return .signed_out;
    return .signed_in;
}

fn checkMuseStatus(allocator: Allocator, env_map: *const std.process.Environ.Map) AuthCheckState {
    if (env_map.get("META_API_KEY")) |key| {
        if (std.mem.trim(u8, key, &std.ascii.whitespace).len > 0) return .signed_in;
    }
    const config_root = if (env_map.get("XDG_CONFIG_HOME")) |root|
        allocator.dupe(u8, root) catch return .unknown
    else if (env_map.get("HOME") orelse env_map.get("USERPROFILE")) |home|
        std.fs.path.join(allocator, &.{ home, ".config" }) catch return .unknown
    else
        return .unknown;
    defer allocator.free(config_root);

    const auth_path = std.fs.path.join(allocator, &.{ config_root, "muse", "auth.json" }) catch return .unknown;
    defer allocator.free(auth_path);

    var threaded = std.Io.Threaded.init_single_threaded;
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), auth_path, allocator, .limited(256 * 1024)) catch |err| return switch (err) {
        error.FileNotFound => .signed_out,
        else => .unknown,
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value != .object) return .signed_out;
    const providers = parsed.value.object.get("providers") orelse return .signed_out;
    if (providers != .object) return .signed_out;
    return if (providers.object.get("meta") != null) .signed_in else .signed_out;
}

fn checkPiStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    chosen_account: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    if (chosen_account) |acct| {
        // `pi auth check --provider <p> --json` exits 0 (ready), 1 (not_ready), or 2 (invalid).
        var res = runStatusCommand(allocator, env_map, &.{ "pi", "auth", "check", "--provider", acct, "--json" }, cancel_flag, active_pgid) orelse return .unknown;
        defer res.deinit(allocator);
        if (res.exit_code == 1 or res.exit_code == 2) return .signed_out;
        if (res.exit_code == 0) {
            // Require valid JSON output so an unrelated `exit 0` binary cannot spoof Pi.
            const clean = stripAnsiAlloc(allocator, res.stdout) catch return .unknown;
            defer {
                std.crypto.secureZero(u8, clean);
                allocator.free(clean);
            }
            const open = std.mem.indexOfScalar(u8, clean, '{') orelse return .unknown;
            const close = std.mem.lastIndexOfScalar(u8, clean, '}') orelse return .unknown;
            if (close <= open) return .unknown;
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, clean[open .. close + 1], .{}) catch return .unknown;
            defer parsed.deinit();
            return if (parsed.value == .object) .signed_in else .unknown;
        }
        return .unknown;
    }
    // Before a choice is made, inspect ~/.pi/agent/auth.json read-only.
    const home = env_map.get("HOME") orelse env_map.get("USERPROFILE") orelse return .unknown;
    const auth_path = std.fs.path.join(allocator, &.{ home, ".pi", "agent", "auth.json" }) catch return .unknown;
    defer allocator.free(auth_path);
    var threaded = std.Io.Threaded.init_single_threaded;
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), auth_path, allocator, .limited(256 * 1024)) catch |err| return switch (err) {
        error.FileNotFound => .signed_out,
        else => .unknown,
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value == .object and parsed.value.object.count() > 0) return .signed_in;
    return .signed_out;
}

fn checkOpencodeStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    // Check ONLY real OpenCode accounts (`opencode auth list --standalone --format json`).
    // Free-start opt-in must never short-circuit setup into `.ready` so a person
    // who started free can always open setup again to add a real account.
    if (runStatusCommand(allocator, env_map, &.{ "opencode", "auth", "list", "--standalone", "--format", "json" }, cancel_flag, active_pgid)) |*res_val| {
        var res = res_val.*;
        defer res.deinit(allocator);
        if (res.exit_code == 0) {
            return parseOpencodeAuthListJson(allocator, res.stdout);
        }
    }
    return .unknown;
}

pub fn parseOpencodeAuthListJson(allocator: Allocator, raw: []const u8) AuthCheckState {
    const clean = stripAnsiAlloc(allocator, raw) catch return .unknown;
    defer {
        std.crypto.secureZero(u8, clean);
        allocator.free(clean);
    }
    const open = std.mem.indexOfScalar(u8, clean, '[') orelse return .unknown;
    const close = std.mem.lastIndexOfScalar(u8, clean, ']') orelse return .unknown;
    if (close < open) return .unknown;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, clean[open .. close + 1], .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value != .array) return .unknown;
    return if (parsed.value.array.items.len > 0) .signed_in else .signed_out;
}

fn checkGrokStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    if (env_map.get("XAI_API_KEY")) |key| {
        if (std.mem.trim(u8, key, &std.ascii.whitespace).len > 0) return .signed_in;
    }
    // `grok whoami` exits 0 with account info when signed in and 1 when signed out.
    if (runStatusCommand(allocator, env_map, &.{ "grok", "whoami" }, cancel_flag, active_pgid)) |*res_val| {
        var res = res_val.*;
        defer res.deinit(allocator);
        if (res.exit_code == 1) return .signed_out;
        if (res.exit_code == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, &std.ascii.whitespace);
            // Reject empty `exit 0` shims; genuine `grok whoami` prints an identity.
            if (trimmed.len > 0 and std.ascii.findIgnoreCase(trimmed, "not logged in") == null) return .signed_in;
        }
    }
    return .unknown;
}

fn checkAntigravityStatus(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) AuthCheckState {
    // `agy login --status` exits 0 with status info when signed in and 1 otherwise.
    if (runStatusCommand(allocator, env_map, &.{ "agy", "login", "--status" }, cancel_flag, active_pgid)) |*res_val| {
        var res = res_val.*;
        defer res.deinit(allocator);
        if (res.exit_code == 1) return .signed_out;
        if (res.exit_code == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, &std.ascii.whitespace);
            if (trimmed.len > 0 and std.ascii.findIgnoreCase(trimmed, "not logged in") == null) return .signed_in;
        }
    }
    return .unknown;
}

// ---- Sign-in orchestration (Codex RPC + general hidden PTY) ---------------

/// Runs the sign-in flow for `provider`.
/// Prefers Codex's `app-server` JSON-RPC (`account/login/start`), and runs
/// other providers inside a hidden PTY with time limit, URL/code extraction,
/// pasted-code handoff, and full process-tree kill on cancel.
pub fn runSignIn(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    chosen_account: ?[]const u8,
    timeout_ms: i64,
    callbacks: SignInCallbacks,
) SignInOutcome {
    const platform = recipes.Platform.current() orelse return .failed;
    const recipe = recipes.lookup(provider, platform);

    if (recipe.sign_in.kind == .codex_rpc) {
        const rpc_outcome = runCodexAppServerSignIn(allocator, env_map, timeout_ms, callbacks);
        if (rpc_outcome != null) return rpc_outcome.?;
        // Fall through to hidden PTY `codex login` if app-server RPC was unavailable.
    }

    if (provider == .opencode) {
        const choice = chosen_account orelse "free";
        const oc_argv = recipes.opencodeLoginArgv(choice) orelse return .signed_in;
        return runPtySignIn(allocator, provider, oc_argv, recipe.sign_in.transport, env_map, chosen_account, timeout_ms, callbacks);
    }

    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(allocator);
    for (recipe.sign_in.login_argv) |arg| {
        argv_list.append(allocator, arg) catch return .failed;
    }
    if (chosen_account) |acct| {
        if (provider == .pi or provider == .fx) {
            argv_list.append(allocator, acct) catch return .failed;
        }
    }
    if (argv_list.items.len == 0) return .failed;

    return runPtySignIn(allocator, provider, argv_list.items, recipe.sign_in.transport, env_map, chosen_account, timeout_ms, callbacks);
}

/// Runs `codex app-server` over stdio JSON-RPC (`initialize` -> `account/login/start`)
/// so Codex gives us the exact `authUrl` directly without screen scraping.
/// Returns `null` if app-server does not support `account/login/start` so caller
/// can fall back to `codex login` in a hidden PTY.
fn runCodexAppServerSignIn(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    timeout_ms: i64,
    callbacks: SignInCallbacks,
) ?SignInOutcome {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var child = platform_process.spawn(allocator, io, .{
        .argv = &.{ "codex", "app-server" },
        .environ_map = env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .own_process_tree = true,
        .hide_window = true,
    }) catch return null;
    if (builtin.os.tag != .windows) {
        if (callbacks.active_pgid) |slot| {
            if (child.child.id) |pid| slot.store(@intCast(pid), .release);
        }
    }
    defer {
        if (builtin.os.tag != .windows) {
            if (callbacks.active_pgid) |slot| slot.store(0, .release);
        }
        child.kill(io);
    }

    const stdin = child.child.stdin orelse return null;
    const stdout = child.child.stdout orelse return null;
    var wbuf: [1024]u8 = undefined;
    var writer = stdin.writer(io, &wbuf);
    writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"verde\",\"version\":\"1.0\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/login/start\",\"params\":{\"type\":\"chatgpt\"}}\n",
    ) catch return null;
    writer.interface.flush() catch return null;

    const deadline = nowMs() + timeout_ms;
    var done_flag = std.atomic.Value(bool).init(false);
    const WatchCtx = struct {
        child: *platform_process.OwnedChild,
        done: *std.atomic.Value(bool),
        callbacks: SignInCallbacks,
        deadline_ms: i64,

        fn run(ctx: *@This()) void {
            while (!ctx.done.load(.acquire)) {
                if (ctx.callbacks.is_cancelled(ctx.callbacks.ctx) or nowMs() >= ctx.deadline_ms) {
                    ctx.child.forceTerminateTree();
                    return;
                }
                sleepMs(30);
            }
        }
    };
    var watch_ctx: WatchCtx = .{
        .child = &child,
        .done = &done_flag,
        .callbacks = callbacks,
        .deadline_ms = deadline,
    };
    const watch_thread = std.Thread.spawn(.{}, WatchCtx.run, .{&watch_ctx}) catch null;
    defer {
        done_flag.store(true, .release);
        if (watch_thread) |t| t.join();
    }

    var rbuf: [8192]u8 = undefined;
    var reader = stdout.reader(io, &rbuf);
    var url_sent = false;

    while (nowMs() < deadline) {
        if (callbacks.is_cancelled(callbacks.ctx)) return .cancelled;
        const line = (reader.interface.takeDelimiter('\n') catch break) orelse break;

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;

        // Check response to id=2 (`account/login/start`).
        if (parsed.value.object.get("id")) |id_val| {
            if (id_val == .integer and id_val.integer == 2) {
                if (parsed.value.object.get("error") != null) return null; // Fall back to PTY.
                if (parsed.value.object.get("result")) |res| {
                    if (res == .object) {
                        if (res.object.get("authUrl")) |url_val| {
                            if (url_val == .string and isSafeHttpsAuthUrl(url_val.string)) {
                                url_sent = true;
                                callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                                callbacks.on_url(callbacks.ctx, url_val.string, false);
                                if (callbacks.stop_before_browser) return .cancelled;
                            }
                        }
                    }
                }
            }
        }
        // Check `account/login/completed` notification.
        if (parsed.value.object.get("method")) |m| {
            if (m == .string and std.mem.eql(u8, m.string, "account/login/completed")) {
                const status = checkCodexStatus(allocator, env_map, null, null);
                callbacks.on_redacted_output(callbacks.ctx, if (status == .signed_in) "Sign-in confirmed.\n" else "Sign-in did not complete.\n");
                return if (status == .signed_in) .signed_in else .failed;
            }
        }
    }

    if (!url_sent) return null;
    if (callbacks.is_cancelled(callbacks.ctx)) return .cancelled;
    if (nowMs() >= deadline) return .timed_out;
    return if (checkCodexStatus(allocator, env_map, null, null) == .signed_in) .signed_in else .failed;
}

/// Returns true when the provider CLI invokes the OS browser launcher directly
/// (e.g. `xdg-open` / `open`) even when `BROWSER=/bin/true` and
/// `NO_OPEN_BROWSER=1` are set, so Verde should not open a second browser tab.
/// Verified against all 9 providers in the sealed Linux lab with a stand-in
/// `xdg-open`: Claude, Codex, Cursor, Grok, OpenCode, Muse, and `fx login vercel`
/// do NOT open the browser; `fx login google|codex|grok`, `agy login` (with a
/// display), and `pi auth login` DO invoke `xdg-open` themselves.
pub fn cliOpensBrowserItself(
    provider: Provider,
    chosen_account: ?[]const u8,
    env_map: *const std.process.Environ.Map,
) bool {
    return switch (provider) {
        .pi => true,
        .fx => blk: {
            const acct = chosen_account orelse break :blk false;
            break :blk !std.mem.eql(u8, acct, "vercel");
        },
        .antigravity => blk: {
            if (builtin.os.tag == .macos or builtin.os.tag == .windows) break :blk true;
            const has_x11 = if (env_map.get("DISPLAY")) |v| v.len > 0 else false;
            const has_wayland = if (env_map.get("WAYLAND_DISPLAY")) |v| v.len > 0 else false;
            break :blk has_x11 or has_wayland;
        },
        else => false,
    };
}

/// Private temporary `$BROWSER` capture helper (POSIX only).
/// Creates a `0700` directory with an executable `0700` shell wrapper that
/// atomically writes `$1` to a `0600` file, then wipes and deletes everything
/// on `deinit`. Caught URLs go through the exact same `isSafeHttpsAuthUrl` check
/// as printed URLs.
pub const BrowserUrlCapture = if (builtin.os.tag != .windows) struct {
    allocator: Allocator,
    dir_path: []u8,
    helper_path: []u8,
    url_path: []u8,
    tmp_path: []u8,

    pub fn init(allocator: Allocator) !BrowserUrlCapture {
        const tmp_root: []const u8 = if (std.c.getenv("TMPDIR")) |p| blk: {
            const s = std.mem.span(p);
            break :blk if (s.len > 0) std.mem.trimEnd(u8, s, "/") else "/tmp";
        } else "/tmp";

        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();

        var dir_path: ?[]u8 = null;
        var attempt: usize = 0;
        while (attempt < 8) : (attempt += 1) {
            var rnd: [8]u8 = undefined;
            io.random(&rnd);
            const hex = std.fmt.bytesToHex(rnd, .lower);
            const candidate = try std.fmt.allocPrint(allocator, "{s}/verde-browser-{s}", .{ tmp_root, &hex });
            const cand_z = try allocator.dupeSentinel(u8, candidate, 0);
            defer allocator.free(cand_z);
            if (posix_pty.mkdir(cand_z.ptr, 0o700) == 0) {
                _ = posix_pty.chmod(cand_z.ptr, 0o700);
                dir_path = candidate;
                break;
            }
            allocator.free(candidate);
        }
        const dir = dir_path orelse return error.BrowserCaptureInitFailed;
        errdefer {
            if (allocator.dupeSentinel(u8, dir, 0)) |z| {
                _ = posix_pty.rmdir(z.ptr);
                allocator.free(z);
            } else |_| {}
            allocator.free(dir);
        }

        const helper_path = try std.fmt.allocPrint(allocator, "{s}/browser.sh", .{dir});
        errdefer allocator.free(helper_path);
        const url_path = try std.fmt.allocPrint(allocator, "{s}/url.txt", .{dir});
        errdefer allocator.free(url_path);
        const tmp_path = try std.fmt.allocPrint(allocator, "{s}/url.tmp", .{dir});
        errdefer allocator.free(tmp_path);

        const q_tmp = try shSingleQuoteAlloc(allocator, tmp_path);
        defer allocator.free(q_tmp);
        const q_url = try shSingleQuoteAlloc(allocator, url_path);
        defer allocator.free(q_url);

        const script = try std.fmt.allocPrint(
            allocator,
            "#!/bin/sh\numask 077\n[ -n \"$1\" ] || exit 0\nprintf '%s\\n' \"$1\" > {s} && chmod 600 {s} && mv -f {s} {s}\nexit 0\n",
            .{ q_tmp, q_tmp, q_tmp, q_url },
        );
        defer allocator.free(script);

        const helper_z = try allocator.dupeSentinel(u8, helper_path, 0);
        defer allocator.free(helper_z);
        const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true });
        const fd = posix_pty.open(helper_z.ptr, flags, @as(std.c.mode_t, 0o700));
        if (fd < 0) return error.BrowserCaptureInitFailed;
        errdefer {
            _ = std.c.close(fd);
            _ = posix_pty.unlink(helper_z.ptr);
        }
        var written: usize = 0;
        while (written < script.len) {
            const n = std.c.write(fd, script.ptr + written, script.len - written);
            if (n <= 0) return error.BrowserCaptureInitFailed;
            written += @intCast(n);
        }
        _ = std.c.close(fd);
        _ = posix_pty.chmod(helper_z.ptr, 0o700);

        return .{
            .allocator = allocator,
            .dir_path = dir,
            .helper_path = helper_path,
            .url_path = url_path,
            .tmp_path = tmp_path,
        };
    }

    pub fn helperPath(self: *const BrowserUrlCapture) []const u8 {
        return self.helper_path;
    }

    pub fn takeCapturedUrlAlloc(self: *BrowserUrlCapture, allocator: Allocator) ?[]u8 {
        const url_z = allocator.dupeSentinel(u8, self.url_path, 0) catch return null;
        defer allocator.free(url_z);

        const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
        const fd = posix_pty.open(url_z.ptr, flags, 0);
        if (fd < 0) return null;

        var buf: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        var total: usize = 0;
        while (total < buf.len) {
            const n = std.c.read(fd, buf[total..].ptr, buf.len - total);
            if (n <= 0) break;
            total += @intCast(n);
        }
        _ = std.c.close(fd);
        wipeAndUnlinkPosix(url_z.ptr);

        const trimmed = std.mem.trim(u8, buf[0..total], &std.ascii.whitespace);
        if (!isSafeHttpsAuthUrl(trimmed)) return null;
        return allocator.dupe(u8, trimmed) catch null;
    }

    pub fn deinit(self: *BrowserUrlCapture) void {
        inline for (.{ self.url_path, self.tmp_path }) |p| {
            if (self.allocator.dupeSentinel(u8, p, 0)) |z| {
                wipeAndUnlinkPosix(z.ptr);
                self.allocator.free(z);
            } else |_| {}
        }
        if (self.allocator.dupeSentinel(u8, self.helper_path, 0)) |z| {
            _ = posix_pty.unlink(z.ptr);
            self.allocator.free(z);
        } else |_| {}
        if (self.allocator.dupeSentinel(u8, self.dir_path, 0)) |z| {
            _ = posix_pty.rmdir(z.ptr);
            self.allocator.free(z);
        } else |_| {}
        self.allocator.free(self.tmp_path);
        self.allocator.free(self.url_path);
        self.allocator.free(self.helper_path);
        self.allocator.free(self.dir_path);
    }

    fn wipeAndUnlinkPosix(path_z: [*:0]const u8) void {
        const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .CLOEXEC = true });
        const fd = posix_pty.open(path_z, flags, 0);
        if (fd >= 0) {
            const zeros: [512]u8 = @splat(0);
            _ = std.c.write(fd, &zeros, zeros.len);
            _ = std.c.close(fd);
        }
        _ = posix_pty.unlink(path_z);
    }

    fn shSingleQuoteAlloc(allocator: Allocator, value: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, '\'');
        for (value) |c| {
            if (c == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, c);
            }
        }
        try out.append(allocator, '\'');
        return out.toOwnedSlice(allocator);
    }
} else struct {
    pub fn init(_: Allocator) !BrowserUrlCapture {
        return error.UnsupportedOperatingSystem;
    }
    pub fn helperPath(_: *const BrowserUrlCapture) []const u8 {
        return "";
    }
    pub fn takeCapturedUrlAlloc(_: *BrowserUrlCapture, _: Allocator) ?[]u8 {
        return null;
    }
    pub fn deinit(_: *BrowserUrlCapture) void {}
};

/// Runs an arbitrary login argv over plain pipes or inside a hidden PTY,
/// streaming output to find the sign-in URL and optional device code,
/// forwarding any pasted code, and confirming completion via the provider's
/// status command.
pub fn runPtySignIn(
    allocator: Allocator,
    provider: Provider,
    argv: []const []const u8,
    transport: recipes.SignInTransport,
    base_env: *const std.process.Environ.Map,
    chosen_account: ?[]const u8,
    timeout_ms: i64,
    callbacks: SignInCallbacks,
) SignInOutcome {
    var env_map = base_env.clone(allocator) catch return .failed;
    defer env_map.deinit();
    env_map.put("TERM", "xterm-256color") catch {};
    env_map.put("COLUMNS", "4096") catch {};
    env_map.put("NO_COLOR", "1") catch {};
    // Prevent CLIs from spawning a duplicate browser window; Verde opens the URL itself.
    env_map.put("NO_OPEN_BROWSER", "1") catch {};

    var browser_capture: ?BrowserUrlCapture = if (builtin.os.tag != .windows)
        BrowserUrlCapture.init(allocator) catch null
    else
        null;
    defer if (browser_capture) |*cap| cap.deinit();

    if (builtin.os.tag != .windows) {
        if (browser_capture) |*cap| {
            env_map.put("BROWSER", cap.helperPath()) catch {};
        } else {
            env_map.put("BROWSER", if (builtin.os.tag == .macos) "/usr/bin/true" else "/bin/true") catch {};
        }
    }

    var pty = HiddenPty.spawn(allocator, .{
        .argv = argv,
        .env_map = &env_map,
        .transport = transport,
        .cols = 4096,
    }) catch return .failed;
    if (builtin.os.tag != .windows) {
        if (callbacks.active_pgid) |slot| {
            if (pty.posix.child_pid) |pid| slot.store(@intCast(pid), .release);
        }
    }
    defer {
        if (builtin.os.tag != .windows) {
            if (callbacks.active_pgid) |slot| slot.store(0, .release);
        }
        pty.deinit();
    }

    var raw_output: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, raw_output.items);
        raw_output.deinit(allocator);
    }

    var url_reported = false;
    var pending_url: ?[]u8 = null;
    defer if (pending_url) |u| {
        std.crypto.secureZero(u8, u);
        allocator.free(u);
    };
    var printed_fallback_url: ?[]u8 = null;
    defer if (printed_fallback_url) |u| {
        std.crypto.secureZero(u8, u);
        allocator.free(u);
    };
    var printed_fallback_deadline_ms: ?i64 = null;

    var code_reported = false;
    var reported_code_prompt: CodePrompt = .never;
    var expects_pasted_reported = false;
    var copilot_enter_sent = false;
    var read_buf: [4096]u8 = undefined;
    var paste_buf: [1024]u8 = undefined;
    defer {
        std.crypto.secureZero(u8, &read_buf);
        std.crypto.secureZero(u8, &paste_buf);
    }

    const cli_opens_itself = cliOpensBrowserItself(provider, chosen_account, base_env);
    const capture_wait_ms: i64 = if (provider == .claude or provider == .codex)
        callbacks.browser_capture_wait_ms
    else
        @min(callbacks.browser_capture_wait_ms, 200);

    callbacks.on_redacted_output(callbacks.ctx, "Starting sign-in…\n");

    const deadline = nowMs() + timeout_ms;
    var exit_status: ?HiddenPty.ExitStatus = null;

    while (true) {
        if (callbacks.is_cancelled(callbacks.ctx)) {
            pty.killTree();
            callbacks.on_redacted_output(callbacks.ctx, "Sign-in cancelled.\n");
            return .cancelled;
        }
        if (nowMs() >= deadline) {
            pty.killTree();
            callbacks.on_redacted_output(callbacks.ctx, "Sign-in timed out.\n");
            return .timed_out;
        }

        // Prefer a valid HTTPS URL captured from our private `$BROWSER` helper
        // (e.g. Claude's full localhost-callback OAuth link). Because our helper
        // caught it instead of a real browser opening it, Verde opens it once.
        if (!url_reported) {
            if (browser_capture) |*cap| {
                if (cap.takeCapturedUrlAlloc(allocator)) |caught| {
                    defer {
                        std.crypto.secureZero(u8, caught);
                        allocator.free(caught);
                    }
                    if (pending_url) |old| {
                        std.crypto.secureZero(u8, old);
                        allocator.free(old);
                        pending_url = null;
                    }
                    if (printed_fallback_url) |old| {
                        std.crypto.secureZero(u8, old);
                        allocator.free(old);
                        printed_fallback_url = null;
                    }
                    printed_fallback_deadline_ms = null;
                    url_reported = true;
                    callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                    callbacks.on_url(callbacks.ctx, caught, false);
                    if (callbacks.stop_before_browser) {
                        pty.killTree();
                        return .cancelled;
                    }
                }
            }
        }

        // If a printed fallback URL waited past the short `$BROWSER` grace period
        // without a caught link arriving, open the printed URL once and mark
        // `expects_pasted_code` when this sign-in needs a pasted code fallback.
        if (!url_reported) {
            if (printed_fallback_deadline_ms) |fb_deadline| {
                if (nowMs() >= fb_deadline) {
                    if (printed_fallback_url) |fb| {
                        defer {
                            std.crypto.secureZero(u8, fb);
                            allocator.free(fb);
                            printed_fallback_url = null;
                        }
                        printed_fallback_deadline_ms = null;
                        url_reported = true;
                        callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                        callbacks.on_url(callbacks.ctx, fb, cli_opens_itself);
                        if (provider == .claude or reported_code_prompt != .never) {
                            if (!expects_pasted_reported) {
                                expects_pasted_reported = true;
                                if (callbacks.on_expects_pasted_code) |cb| cb(callbacks.ctx, true);
                            }
                            if (reported_code_prompt != .always) {
                                reported_code_prompt = .always;
                                callbacks.on_code_prompt(callbacks.ctx, .always);
                            }
                        }
                        if (callbacks.stop_before_browser) {
                            pty.killTree();
                            return .cancelled;
                        }
                    }
                }
            }
        }

        // Forward any pasted code submitted by the user (never logged or shown in Details).
        if (callbacks.take_pasted_code(callbacks.ctx, &paste_buf)) |pasted| {
            defer std.crypto.secureZero(u8, &paste_buf);
            pty.writeInput(pasted) catch {};
            pty.writeInput(if (transport == .pty) "\r" else "\n") catch {};
            callbacks.on_redacted_output(callbacks.ctx, "Submitted pasted code.\n");
        }

        const got = pty.readAvailable(&read_buf);
        if (got) |n| {
            if (n > 0) {
                const chunk = read_buf[0..n];
                // Answer terminal Cursor Position Report (DSR \x1b[6n) in hidden PTYs
                // so TUI login prompts (such as Pi) never stall waiting for a reply.
                if (transport == .pty and std.mem.indexOf(u8, chunk, "\x1b[6n") != null) {
                    pty.writeInput("\x1b[1;1R") catch {};
                }
                if (raw_output.items.len < MAX_CAPTURE_BYTES) {
                    const take = @min(n, MAX_CAPTURE_BYTES - raw_output.items.len);
                    raw_output.appendSlice(allocator, chunk[0..take]) catch {};
                }

                if (stripAnsiAlloc(allocator, raw_output.items)) |clean| {
                    defer {
                        std.crypto.secureZero(u8, clean);
                        allocator.free(clean);
                    }
                    // Pi's `github-copilot` login first prompts for a GitHub Enterprise
                    // domain where blank (Enter) selects standard github.com.
                    if (!copilot_enter_sent and provider == .pi and
                        chosen_account != null and std.mem.eql(u8, chosen_account.?, "github-copilot") and
                        (std.ascii.findIgnoreCase(clean, "github enterprise") != null or
                            std.ascii.findIgnoreCase(clean, "company.ghe.com") != null))
                    {
                        copilot_enter_sent = true;
                        pty.writeInput("\r") catch {};
                    }
                    if (!code_reported) {
                        if (extractUserCode(clean)) |code| {
                            code_reported = true;
                            callbacks.on_user_code(callbacks.ctx, code);
                        }
                    }
                    const prompt_kind = classifyCodePrompt(clean);
                    if (@backingInt(prompt_kind) > @backingInt(reported_code_prompt)) {
                        reported_code_prompt = prompt_kind;
                        callbacks.on_code_prompt(callbacks.ctx, prompt_kind);
                        if (prompt_kind == .always and !expects_pasted_reported) {
                            expects_pasted_reported = true;
                            if (callbacks.on_expects_pasted_code) |cb| cb(callbacks.ctx, true);
                        }
                    }
                    if (!url_reported and printed_fallback_url == null) {
                        if (extractSignInUrlRejoinedAlloc(allocator, clean) catch null) |found_val| {
                            var found = found_val;
                            if (found.complete) {
                                if (pending_url) |old| {
                                    std.crypto.secureZero(u8, old);
                                    allocator.free(old);
                                    pending_url = null;
                                }
                                // Check `$BROWSER` capture once immediately before deferring.
                                const immediate_caught = if (browser_capture) |*cap| cap.takeCapturedUrlAlloc(allocator) else null;
                                if (immediate_caught) |caught| {
                                    defer {
                                        std.crypto.secureZero(u8, caught);
                                        allocator.free(caught);
                                    }
                                    found.deinit(allocator);
                                    url_reported = true;
                                    callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                                    callbacks.on_url(callbacks.ctx, caught, false);
                                    if (callbacks.stop_before_browser) {
                                        pty.killTree();
                                        return .cancelled;
                                    }
                                } else if (browser_capture != null and !cli_opens_itself and capture_wait_ms > 0) {
                                    // Hold the printed link briefly so `$BROWSER` can deliver the
                                    // full callback URL (e.g. Claude sends it ~50 ms after printing).
                                    printed_fallback_url = found.url;
                                    printed_fallback_deadline_ms = nowMs() + capture_wait_ms;
                                } else {
                                    defer found.deinit(allocator);
                                    url_reported = true;
                                    callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                                    callbacks.on_url(callbacks.ctx, found.url, cli_opens_itself);
                                    if (callbacks.stop_before_browser) {
                                        pty.killTree();
                                        return .cancelled;
                                    }
                                }
                            } else {
                                if (pending_url) |old| {
                                    std.crypto.secureZero(u8, old);
                                    allocator.free(old);
                                }
                                pending_url = found.url;
                            }
                        }
                    }
                } else |_| {}

                // Security rule: NEVER emit raw or heuristically-redacted provider
                // sign-in output to Details. Details receives only Verde's own steps
                // and exit status.
                continue;
            }
        } else {
            // EOF on PTY/pipe: check `$BROWSER` one last time, then flush any pending/fallback URL.
            if (!url_reported) {
                if (browser_capture) |*cap| {
                    if (cap.takeCapturedUrlAlloc(allocator)) |caught| {
                        defer {
                            std.crypto.secureZero(u8, caught);
                            allocator.free(caught);
                        }
                        url_reported = true;
                        callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                        callbacks.on_url(callbacks.ctx, caught, false);
                        if (callbacks.stop_before_browser) {
                            pty.killTree();
                            return .cancelled;
                        }
                    }
                }
            }
            if (!url_reported) {
                const flush_url = printed_fallback_url orelse pending_url;
                if (flush_url) |u| {
                    url_reported = true;
                    callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                    callbacks.on_url(callbacks.ctx, u, cli_opens_itself);
                    if (provider == .claude or reported_code_prompt != .never) {
                        if (!expects_pasted_reported) {
                            expects_pasted_reported = true;
                            if (callbacks.on_expects_pasted_code) |cb| cb(callbacks.ctx, true);
                        }
                        if (reported_code_prompt != .always) {
                            reported_code_prompt = .always;
                            callbacks.on_code_prompt(callbacks.ctx, .always);
                        }
                    }
                    if (callbacks.stop_before_browser) {
                        pty.killTree();
                        return .cancelled;
                    }
                }
            }
            if (pty.pollExit()) |st| {
                exit_status = st;
                break;
            }
        }

        if (pty.pollExit()) |st| {
            exit_status = st;
            // Drain any remaining bytes so a split URL emitted right before exit is complete.
            while (pty.readAvailable(&read_buf)) |n| {
                if (n == 0) break;
                if (raw_output.items.len < MAX_CAPTURE_BYTES) {
                    const take = @min(n, MAX_CAPTURE_BYTES - raw_output.items.len);
                    raw_output.appendSlice(allocator, read_buf[0..take]) catch {};
                }
            }
            if (!url_reported) {
                if (browser_capture) |*cap| {
                    if (cap.takeCapturedUrlAlloc(allocator)) |caught| {
                        defer {
                            std.crypto.secureZero(u8, caught);
                            allocator.free(caught);
                        }
                        url_reported = true;
                        callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                        callbacks.on_url(callbacks.ctx, caught, false);
                        if (callbacks.stop_before_browser) return .cancelled;
                    }
                }
            }
            if (!url_reported) {
                if (printed_fallback_url) |fb| {
                    url_reported = true;
                    callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                    callbacks.on_url(callbacks.ctx, fb, cli_opens_itself);
                    if (provider == .claude or reported_code_prompt != .never) {
                        if (!expects_pasted_reported) {
                            expects_pasted_reported = true;
                            if (callbacks.on_expects_pasted_code) |cb| cb(callbacks.ctx, true);
                        }
                        if (reported_code_prompt != .always) {
                            reported_code_prompt = .always;
                            callbacks.on_code_prompt(callbacks.ctx, .always);
                        }
                    }
                    if (callbacks.stop_before_browser) return .cancelled;
                } else if (stripAnsiAlloc(allocator, raw_output.items)) |clean| {
                    defer {
                        std.crypto.secureZero(u8, clean);
                        allocator.free(clean);
                    }
                    if (extractSignInUrlRejoinedAlloc(allocator, clean) catch null) |found_val| {
                        var found = found_val;
                        defer found.deinit(allocator);
                        url_reported = true;
                        callbacks.on_redacted_output(callbacks.ctx, "Sign-in page ready.\n");
                        callbacks.on_url(callbacks.ctx, found.url, cli_opens_itself);
                        if (provider == .claude or reported_code_prompt != .never) {
                            if (!expects_pasted_reported) {
                                expects_pasted_reported = true;
                                if (callbacks.on_expects_pasted_code) |cb| cb(callbacks.ctx, true);
                            }
                            if (reported_code_prompt != .always) {
                                reported_code_prompt = .always;
                                callbacks.on_code_prompt(callbacks.ctx, .always);
                            }
                        }
                        if (callbacks.stop_before_browser) return .cancelled;
                    }
                } else |_| {}
            }
            break;
        }
        sleepMs(25);
    }

    if (exit_status) |st| {
        var msg_buf: [96]u8 = undefined;
        if (st.code) |code| {
            const line = std.fmt.bufPrint(&msg_buf, "Sign-in process exited with code {d}.\n", .{code}) catch "Sign-in process exited.\n";
            callbacks.on_redacted_output(callbacks.ctx, line);
        } else if (st.signal) |sig| {
            const line = std.fmt.bufPrint(&msg_buf, "Sign-in process ended by signal {d}.\n", .{sig}) catch "Sign-in process ended.\n";
            callbacks.on_redacted_output(callbacks.ctx, line);
        }
    }

    // Confirm sign-in strictly via the provider's authenticated status check;
    // never trust a bare `exit 0` from an unrelated binary.
    const auth = checkAuthStatus(allocator, provider, base_env, chosen_account);
    return if (auth == .signed_in) .signed_in else .failed;
}

/// Opens `url` in the system default browser without logging the URL.
pub fn openUrlInDefaultBrowser(allocator: Allocator, url: []const u8) !void {
    switch (builtin.os.tag) {
        .macos => try spawnDetachedBrowser(allocator, &.{ "/usr/bin/open", url }),
        .linux, .freebsd, .netbsd, .openbsd, .dragonfly => {
            if (process_env.commandExists("xdg-open")) {
                try spawnDetachedBrowser(allocator, &.{ "xdg-open", url });
            } else if (process_env.commandExists("gio")) {
                try spawnDetachedBrowser(allocator, &.{ "gio", "open", url });
            } else {
                return error.LauncherUnavailable;
            }
        },
        .windows => {
            if (!windows_integrations.shellOpen(url, null)) return error.LauncherUnavailable;
        },
        else => return error.UnsupportedOperatingSystem,
    }
}

fn spawnDetachedBrowser(allocator: Allocator, argv: []const []const u8) !void {
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();
    const exe = try process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, argv[0]);
    defer allocator.free(exe);
    const full_argv = try allocator.alloc([]const u8, argv.len);
    defer allocator.free(full_argv);
    full_argv[0] = exe;
    @memcpy(full_argv[1..], argv[1..]);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const child = try std.process.spawn(threaded.io(), .{
        .argv = full_argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = &env_map,
    });
    if (builtin.os.tag != .windows) {
        if (child.id) |pid| process_env.reapDetachedChild(pid);
    }
}

// ---- Tests ----------------------------------------------------------------

test "sign-in URL, device code, paste detection, and redaction" {
    const alloc = std.testing.allocator;

    const sample =
        "\x1b[1mOpen this page to sign in:\x1b[0m\r\n" ++
        "  https://auth.meta.com/device?user_code=ABCD-EFGH&token=secret123\r\n" ++
        "Enter this code:\r\n" ++
        "  \x1b[32mWDJB-MJHT\x1b[0m\r\n" ++
        "Or paste code here if prompted: Bearer super_secret_tok\r\n";

    const clean = try stripAnsiAlloc(alloc, sample);
    defer alloc.free(clean);

    try std.testing.expectEqualStrings(
        "https://auth.meta.com/device?user_code=ABCD-EFGH&token=secret123",
        extractSignInUrl(clean).?,
    );
    try std.testing.expectEqualStrings("WDJB-MJHT", extractUserCode(clean).?);
    try std.testing.expect(detectsPastedCodePrompt(clean));
    try std.testing.expectEqual(CodePrompt.sometimes, classifyCodePrompt("Paste code here if prompted >"));
    try std.testing.expectEqual(CodePrompt.sometimes, classifyCodePrompt("Paste the full callback URL and press enter if the browser cannot reach 127.0.0.1."));
    try std.testing.expectEqual(CodePrompt.sometimes, classifyCodePrompt("Paste the code shown by xAI and press enter if the browser doesn't return."));
    try std.testing.expectEqual(CodePrompt.sometimes, classifyCodePrompt("Complete login in your browser, or paste the authorization code / redirect URL here: (http://localhost:53692/callback):"));
    try std.testing.expectEqual(CodePrompt.always, classifyCodePrompt("Enter the authorization code:"));
    try std.testing.expectEqual(CodePrompt.never, classifyCodePrompt("Opening your browser to sign in with Google...\nWaiting for sign-in to complete..."));

    const redacted = try redactSensitiveAlloc(alloc, sample);
    defer alloc.free(redacted);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "https://") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "WDJB-MJHT") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "secret123") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "super_secret_tok") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "[link removed]") != null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "[code removed]") != null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "[redacted]") != null);

    // Cursor JSON status parser (exit is always 0; decision comes from isAuthenticated).
    try std.testing.expectEqual(AuthCheckState.signed_in, parseCursorAuthStatusJson(alloc, "{\"isAuthenticated\":true}"));
    try std.testing.expectEqual(AuthCheckState.signed_out, parseCursorAuthStatusJson(alloc, "{\"isAuthenticated\":false}"));
    // OpenCode JSON auth list parser.
    try std.testing.expectEqual(AuthCheckState.signed_out, parseOpencodeAuthListJson(alloc, "[]\n"));
    try std.testing.expectEqual(AuthCheckState.signed_in, parseOpencodeAuthListJson(alloc, "[{\"id\":\"opencode\"}]"));

    var env_with_display: std.process.Environ.Map = .init(alloc);
    defer env_with_display.deinit();
    try env_with_display.put("DISPLAY", ":0");
    var env_headless: std.process.Environ.Map = .init(alloc);
    defer env_headless.deinit();

    // Providers stopped by BROWSER=/bin/true + NO_OPEN_BROWSER=1 (or pipe mode):
    try std.testing.expect(!cliOpensBrowserItself(.claude, null, &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.codex, null, &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.cursor, null, &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.grok, null, &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.muse, null, &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.opencode, "opencode", &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.opencode, "openai", &env_with_display));
    try std.testing.expect(!cliOpensBrowserItself(.fx, "vercel", &env_with_display));
    // Providers that invoke xdg-open directly regardless of BROWSER/NO_OPEN_BROWSER:
    try std.testing.expect(cliOpensBrowserItself(.fx, "google", &env_with_display));
    try std.testing.expect(cliOpensBrowserItself(.fx, "codex", &env_with_display));
    try std.testing.expect(cliOpensBrowserItself(.fx, "grok", &env_with_display));
    try std.testing.expect(cliOpensBrowserItself(.pi, "anthropic", &env_with_display));
    try std.testing.expect(cliOpensBrowserItself(.antigravity, null, &env_with_display));
    if (builtin.os.tag == .linux) {
        try std.testing.expect(!cliOpensBrowserItself(.antigravity, null, &env_headless));
    }
}

test "hidden PTY captures link and code, accepts pasted code, and kills process tree on cancel" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;

    var env_map = try process_env.buildAugmentedEnvMap(alloc);
    defer env_map.deinit();

    // 1. Test link capture, device code capture, and pasted code handoff.
    const script =
        "printf 'Visit https://example.com/oauth/authorize?id=1\\nCode: ABCD-1234\\nPaste code here: '\n" ++
        "read line\n" ++
        "printf 'GOT=%s\\n' \"$line\"\n";

    var pty = try HiddenPty.spawn(alloc, .{
        .argv = &.{ "sh", "-c", script },
        .env_map = &env_map,
    });
    defer pty.deinit();

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(alloc);
    var buf: [512]u8 = undefined;
    var sent_code = false;
    const deadline = nowMs() + 5_000;

    while (nowMs() < deadline) {
        if (pty.readAvailable(&buf)) |n| {
            if (n > 0) {
                try captured.appendSlice(alloc, buf[0..n]);
                if (!sent_code and std.mem.indexOf(u8, captured.items, "Paste code here:") != null) {
                    try pty.writeInput("MY-AUTH-CODE\r");
                    sent_code = true;
                }
            }
        }
        if (pty.pollExit() != null) break;
        sleepMs(15);
    }

    const clean = try stripAnsiAlloc(alloc, captured.items);
    defer alloc.free(clean);
    try std.testing.expectEqualStrings("https://example.com/oauth/authorize?id=1", extractSignInUrl(clean).?);
    try std.testing.expectEqualStrings("ABCD-1234", extractUserCode(clean).?);
    try std.testing.expect(std.mem.indexOf(u8, clean, "GOT=MY-AUTH-CODE") != null);

    // 2. Test killing the entire process tree (parent + spawned child sleeper) on cancel.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const pid_file = try std.fs.path.join(alloc, &.{ path_buf[0..tmp_len], "grandchild.pid" });
    defer alloc.free(pid_file);

    const tree_script = try std.fmt.allocPrint(
        alloc,
        "sleep 60 & echo $! > \"{s}\"; echo READY; wait",
        .{pid_file},
    );
    defer alloc.free(tree_script);

    var tree_pty = try HiddenPty.spawn(alloc, .{
        .argv = &.{ "sh", "-c", tree_script },
        .env_map = &env_map,
    });
    defer tree_pty.deinit();

    const wait_ready_deadline = nowMs() + 3_000;
    var ready = false;
    while (nowMs() < wait_ready_deadline) {
        if (tree_pty.readAvailable(&buf)) |n| {
            if (n > 0 and std.mem.indexOf(u8, buf[0..n], "READY") != null) {
                ready = true;
                break;
            }
        }
        sleepMs(10);
    }
    try std.testing.expect(ready);

    const pid_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, pid_file, alloc, .limited(64));
    defer alloc.free(pid_text);
    const grandchild_pid = try std.fmt.parseInt(u32, std.mem.trim(u8, pid_text, &std.ascii.whitespace), 10);
    try std.testing.expect(platform_process.processIdIsAlive(grandchild_pid));

    tree_pty.killTree();
    sleepMs(50);
    try std.testing.expect(!platform_process.processIdIsAlive(grandchild_pid));

    // 3. Plain-pipe transport captures link/code, accepts input, and kills process tree.
    var pipe_proc = try HiddenPty.spawn(alloc, .{
        .argv = &.{ "sh", "-c", "printf 'Open https://opencode.ai/console/device?user_code=1\\nEnter code: WXYZ-9876\\n'" },
        .env_map = &env_map,
        .transport = .pipe,
    });
    defer pipe_proc.deinit();
    var pipe_out: std.ArrayList(u8) = .empty;
    defer pipe_out.deinit(alloc);
    const pipe_deadline = nowMs() + 3_000;
    while (nowMs() < pipe_deadline) {
        if (pipe_proc.readAvailable(&buf)) |n| {
            if (n > 0) try pipe_out.appendSlice(alloc, buf[0..n]);
        } else {
            if (pipe_proc.pollExit() != null) break;
        }
        sleepMs(10);
    }
    try std.testing.expectEqualStrings("https://opencode.ai/console/device?user_code=1", extractSignInUrl(pipe_out.items).?);
    try std.testing.expectEqualStrings("WXYZ-9876", extractUserCode(pipe_out.items).?);
}

test "sign-in Details hides provider output, split and wrapped links arrive whole, bad Codex URLs rejected, fake exit-0 fails" {
    const alloc = std.testing.allocator;

    // 1. Codex/auth URL sanitizer rejects spaces, quotes, control characters, and non-HTTPS.
    try std.testing.expect(isSafeHttpsAuthUrl("https://auth.openai.com/oauth/authorize?client_id=123&state=abc"));
    try std.testing.expect(!isSafeHttpsAuthUrl("https://auth.openai.com/oauth?a=1 b=2"));
    try std.testing.expect(!isSafeHttpsAuthUrl("https://auth.openai.com/oauth?a=1\r\nb=2"));
    try std.testing.expect(!isSafeHttpsAuthUrl("https://auth.openai.com/oauth?a=\"1\""));
    try std.testing.expect(!isSafeHttpsAuthUrl("https://auth.openai.com/oauth?a=\x071"));
    try std.testing.expect(!isSafeHttpsAuthUrl("http://auth.openai.com/oauth"));

    // 2. Link completion: never glue text from the next line (Pi's "Complete login..."),
    //    and unterminated tail URLs stay incomplete (`complete == false`).
    {
        var incomplete = (try extractSignInUrlRejoinedAlloc(alloc, "Open https://auth.example.com/oauth?a=AAAA")) orelse return error.TestUnexpectedResult;
        defer incomplete.deinit(alloc);
        try std.testing.expect(!incomplete.complete);

        // Pi's real sentence directly under a long (>72-col) link must NEVER glue "Complete" onto the URL.
        var pi_out = (try extractSignInUrlRejoinedAlloc(
            alloc,
            "https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&state=XYZ123\nComplete login in your browser\n",
        )) orelse return error.TestUnexpectedResult;
        defer pi_out.deinit(alloc);
        try std.testing.expect(pi_out.complete);
        try std.testing.expectEqualStrings(
            "https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&state=XYZ123",
            pi_out.url,
        );

        // Short line ending in `\n` followed by `token=...` must NOT swallow the next line.
        var separate = (try extractSignInUrlRejoinedAlloc(
            alloc,
            "Open https://auth.example.com/oauth?a=1\ntoken=not_part_of_url\n",
        )) orelse return error.TestUnexpectedResult;
        defer separate.deinit(alloc);
        try std.testing.expect(separate.complete);
        try std.testing.expectEqualStrings("https://auth.example.com/oauth?a=1", separate.url);
    }

    // 3. Install-output redactor strips HTTPS:// uppercase, wrapped URLs, JSON tokens, vendor keys, and lowercase codes.
    {
        const raw =
            "Visit HTTPS://AUTH.EXAMPLE.COM/login?token=AAA\nBBB&state=99\n" ++
            "{\"refresh_token\":\"rt_secret_999\",\"access_token\": \"at_secret_888\"}\n" ++
            "keys: github_pat_12345 ghs_67890 xai-secret AIzaSySecret ya29.googleToken\n" ++
            "Code: abcd-1234\n";
        const clean = try redactSensitiveAlloc(alloc, raw);
        defer alloc.free(clean);
        for ([_][]const u8{
            "AUTH.EXAMPLE.COM",
            "BBB&state=99",
            "rt_secret_999",
            "at_secret_888",
            "github_pat_12345",
            "ghs_67890",
            "xai-secret",
            "AIzaSySecret",
            "ya29.googleToken",
            "abcd-1234",
        }) |secret| {
            try std.testing.expect(std.mem.indexOf(u8, clean, secret) == null);
        }
    }

    if (builtin.os.tag == .windows) return;
    // Use an isolated temp HOME and PATH containing a fake `exit 0` `fx` script
    // so the test never touches host provider state and reproduces the fake-binary attack.
    var tmp_iso = std.testing.tmpDir(.{});
    defer tmp_iso.cleanup();
    var iso_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const iso_len = try tmp_iso.dir.realPath(std.testing.io, &iso_buf);
    const iso_root = iso_buf[0..iso_len];
    const iso_bin = try std.fs.path.join(alloc, &.{ iso_root, "bin" });
    defer alloc.free(iso_bin);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, iso_bin);
    const fake_fx = try std.fs.path.join(alloc, &.{ iso_bin, "fx" });
    defer alloc.free(fake_fx);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = fake_fx, .data = "#!/bin/sh\nexit 0\n" });
    const fake_fx_z = try alloc.dupeSentinel(u8, fake_fx, 0);
    defer alloc.free(fake_fx_z);
    _ = std.c.chmod(fake_fx_z.ptr, 0o755);

    var env_map: std.process.Environ.Map = .init(alloc);
    defer env_map.deinit();
    const iso_path = try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{iso_bin});
    defer alloc.free(iso_path);
    try env_map.put("HOME", iso_root);
    try env_map.put("PATH", iso_path);

    // 4. Split URL across two reads + pasted code echo: browser callback gets FULL URL,
    //    and Details receives ZERO provider output / ZERO secrets / ZERO pasted code.
    {
        const CaptureCtx = struct {
            alloc: Allocator,
            url: ?[]u8 = null,
            details: std.ArrayList(u8) = .empty,
            pasted_sent: bool = false,

            fn isCancelled(_: *anyopaque) bool {
                return false;
            }
            fn onUrl(raw_ctx: *anyopaque, u: []const u8, _: bool) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                if (self.url) |old| self.alloc.free(old);
                self.url = self.alloc.dupe(u8, u) catch null;
            }
            fn onUserCode(_: *anyopaque, _: []const u8) void {}
            fn onCodePrompt(_: *anyopaque, _: CodePrompt) void {}
            fn takePastedCode(raw_ctx: *anyopaque, out_buf: []u8) ?[]const u8 {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                if (self.pasted_sent) return null;
                self.pasted_sent = true;
                const code = "SUPER_SECRET_PASTE_42";
                @memcpy(out_buf[0..code.len], code);
                return out_buf[0..code.len];
            }
            fn onRedactedOutput(raw_ctx: *anyopaque, chunk: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx));
                self.details.appendSlice(self.alloc, chunk) catch {};
            }
        };

        var ctx: CaptureCtx = .{ .alloc = alloc };
        defer {
            if (ctx.url) |u| alloc.free(u);
            ctx.details.deinit(alloc);
        }

        // 400 ms pause inside a link must NEVER open half a link; link fires only after `\n`.
        const script =
            "printf 'Open https://auth.example.com/oauth?a=AAAA'; sleep 0.40; " ++
            "printf 'BBBB&state=SECRETSTATE99\\nComplete login in your browser\\n'; " ++
            "printf 'token=github_pat_LEAKME999\\n'; " ++
            "read line; printf 'ECHO=%s\\n' \"$line\"; exit 0";
        var active_pgid = std.atomic.Value(i32).init(0);
        const outcome = runPtySignIn(
            alloc,
            .fx,
            &.{ "sh", "-c", script },
            .pipe,
            &env_map,
            "vercel",
            5_000,
            .{
                .ctx = &ctx,
                .is_cancelled = CaptureCtx.isCancelled,
                .on_url = CaptureCtx.onUrl,
                .on_user_code = CaptureCtx.onUserCode,
                .on_code_prompt = CaptureCtx.onCodePrompt,
                .take_pasted_code = CaptureCtx.takePastedCode,
                .on_redacted_output = CaptureCtx.onRedactedOutput,
                .stop_before_browser = false,
                .active_pgid = &active_pgid,
            },
        );
        // Unrelated `sh` exiting 0 with no authenticated `fx status --json` must NOT be `.signed_in`!
        try std.testing.expectEqual(SignInOutcome.failed, outcome);
        // Full URL arrived whole despite the 400ms mid-link pause, and "Complete" was NOT glued on.
        try std.testing.expect(ctx.url != null);
        try std.testing.expectEqualStrings("https://auth.example.com/oauth?a=AAAABBBB&state=SECRETSTATE99", ctx.url.?);
        try std.testing.expectEqual(@as(i32, 0), active_pgid.load(.acquire));
        // Details contains ONLY Verde's own steps + exit code; ZERO secrets/provider text!
        try std.testing.expect(std.mem.indexOf(u8, ctx.details.items, "SECRETSTATE99") == null);
        try std.testing.expect(std.mem.indexOf(u8, ctx.details.items, "LEAKME999") == null);
        try std.testing.expect(std.mem.indexOf(u8, ctx.details.items, "SUPER_SECRET_PASTE_42") == null);
        try std.testing.expect(std.mem.indexOf(u8, ctx.details.items, "ECHO=") == null);
        try std.testing.expect(std.mem.indexOf(u8, ctx.details.items, "Sign-in process exited with code 0.") != null);
    }

    // 5. Small stderr output returns immediately without waiting for 4096 bytes or process exit.
    {
        var pty = try HiddenPty.spawn(alloc, .{
            .argv = &.{ "sh", "-c", "printf 'SHORT_STDERR_38_BYTES_IMMEDIATE_CHECK\\n' >&2; sleep 4" },
            .env_map = &env_map,
            .transport = .pipe,
        });
        defer pty.deinit();
        const start_ms = nowMs();
        var buf: [4096]u8 = undefined;
        var got_bytes = false;
        while (nowMs() - start_ms < 1_000) {
            if (pty.readAvailable(&buf)) |n| {
                if (n > 0 and std.mem.indexOf(u8, buf[0..n], "SHORT_STDERR_38_BYTES") != null) {
                    got_bytes = true;
                    break;
                }
            }
            sleepMs(15);
        }
        try std.testing.expect(got_bytes);
        try std.testing.expect(nowMs() - start_ms < 1_000);
        pty.killTree();
    }
}

test "BROWSER link capture prefers full Claude URL and Details scrubs accessToken/cookies/auth headers" {
    const alloc = std.testing.allocator;

    // S5: installer Details redaction must remove camelCase tokens, refresh tokens, cookies, and auth headers.
    const raw_installer =
        "Installing Claude Code 2.1.354...\n" ++
        "{\"accessToken\":\"tok_secret_camel_111\",\"refreshToken\": \"ref_secret_camel_222\"}\n" ++
        "{\\\"accessToken\\\":\\\"esc_tok_333\\\",\\\"refresh_token\\\":\\\"esc_ref_444\\\"}\n" ++
        "accessToken=raw_kv_555 refreshToken=raw_kv_666\n" ++
        "Authorization: Basic dXNlcjpwYXNzX3NlY3JldF83Nzc=\n" ++
        "Proxy-Authorization: Bearer proxy_tok_888\n" ++
        "Cookie: session=sess_cookie_999; cf_clearance=clr_cookie_000\n" ++
        "Set-Cookie: sid=set_cookie_aaa; HttpOnly; Secure\n" ++
        "X-Api-Key: xapi_secret_bbb\n" ++
        "Done.\n";
    const scrubbed = try redactSensitiveAlloc(alloc, raw_installer);
    defer alloc.free(scrubbed);
    for ([_][]const u8{
        "tok_secret_camel_111",
        "ref_secret_camel_222",
        "esc_tok_333",
        "esc_ref_444",
        "raw_kv_555",
        "raw_kv_666",
        "dXNlcjpwYXNzX3NlY3JldF83Nzc=",
        "proxy_tok_888",
        "sess_cookie_999",
        "clr_cookie_000",
        "set_cookie_aaa",
        "xapi_secret_bbb",
    }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, scrubbed, secret) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, scrubbed, "Installing Claude Code 2.1.354...") != null);
    try std.testing.expect(std.mem.indexOf(u8, scrubbed, "Done.") != null);

    // S1: when Claude prints short fallback first and invokes $BROWSER with the full callback URL 60ms later,
    // Verde MUST prefer the caught BROWSER URL and open strictly ONE browser page.
    if (builtin.os.tag != .windows) {
        var env_map: std.process.Environ.Map = .init(alloc);
        defer env_map.deinit();
        try env_map.put("PATH", "/usr/bin:/bin");

        const Ctx = struct {
            alloc: Allocator,
            url: ?[]u8 = null,
            url_calls: usize = 0,
            cli_opened: bool = false,
            code_prompt: CodePrompt = .never,
            expects_pasted: bool = false,

            fn isCancelled(_: *anyopaque) bool {
                return false;
            }
            fn onUrl(raw: *anyopaque, url: []const u8, cli_already_opened: bool) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.url_calls += 1;
                self.cli_opened = cli_already_opened;
                if (self.url) |old| self.alloc.free(old);
                self.url = self.alloc.dupe(u8, url) catch null;
            }
            fn onUserCode(_: *anyopaque, _: []const u8) void {}
            fn onCodePrompt(raw: *anyopaque, p: CodePrompt) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.code_prompt = p;
            }
            fn onExpectsPasted(raw: *anyopaque, expects: bool) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.expects_pasted = expects;
            }
            fn takePastedCode(_: *anyopaque, _: []u8) ?[]const u8 {
                return null;
            }
            fn onRedactedOutput(_: *anyopaque, _: []const u8) void {}
        };

        // 1a. Claude prints short fallback first, invokes $BROWSER with full localhost-callback link 60ms later.
        {
            var ctx: Ctx = .{ .alloc = alloc };
            defer if (ctx.url) |u| alloc.free(u);

            const claude_sim =
                "printf 'Opening browser to sign in...\\nIf the browser did not open, visit:\\n" ++
                "https://claude.ai/oauth/authorize?z-shortfallback\\nPaste code here if prompted > \\n'; " ++
                "sleep 0.06; " ++
                "\"$BROWSER\" 'https://claude.com/cai/oauth/authorize?code=true&client_id=cid&redirect_uri=http%3A%2F%2Flocalhost%3A45678%2Fcallback&state=st1'; " ++
                "sleep 2";
            _ = runPtySignIn(
                alloc,
                .claude,
                &.{ "sh", "-c", claude_sim },
                .pipe,
                &env_map,
                null,
                5_000,
                .{
                    .ctx = &ctx,
                    .is_cancelled = Ctx.isCancelled,
                    .on_url = Ctx.onUrl,
                    .on_user_code = Ctx.onUserCode,
                    .on_code_prompt = Ctx.onCodePrompt,
                    .on_expects_pasted_code = Ctx.onExpectsPasted,
                    .take_pasted_code = Ctx.takePastedCode,
                    .on_redacted_output = Ctx.onRedactedOutput,
                    .stop_before_browser = true,
                    .browser_capture_wait_ms = 500,
                },
            );
            try std.testing.expectEqual(@as(usize, 1), ctx.url_calls);
            try std.testing.expect(!ctx.cli_opened);
            try std.testing.expect(!ctx.expects_pasted);
            try std.testing.expectEqual(CodePrompt.sometimes, ctx.code_prompt);
            try std.testing.expect(ctx.url != null);
            try std.testing.expectEqualStrings(
                "https://claude.com/cai/oauth/authorize?code=true&client_id=cid&redirect_uri=http%3A%2F%2Flocalhost%3A45678%2Fcallback&state=st1",
                ctx.url.?,
            );
        }

        // 1b. Claude never invokes $BROWSER -> falls back to printed link and sets expects_pasted_code = true.
        {
            var ctx: Ctx = .{ .alloc = alloc };
            defer if (ctx.url) |u| alloc.free(u);

            const claude_no_browser =
                "printf 'Opening browser to sign in...\\nIf the browser did not open, visit:\\n" ++
                "https://claude.ai/oauth/authorize?z-shortfallback\\nPaste code here if prompted > \\n'; " ++
                "sleep 2";
            _ = runPtySignIn(
                alloc,
                .claude,
                &.{ "sh", "-c", claude_no_browser },
                .pipe,
                &env_map,
                null,
                5_000,
                .{
                    .ctx = &ctx,
                    .is_cancelled = Ctx.isCancelled,
                    .on_url = Ctx.onUrl,
                    .on_user_code = Ctx.onUserCode,
                    .on_code_prompt = Ctx.onCodePrompt,
                    .on_expects_pasted_code = Ctx.onExpectsPasted,
                    .take_pasted_code = Ctx.takePastedCode,
                    .on_redacted_output = Ctx.onRedactedOutput,
                    .stop_before_browser = true,
                    .browser_capture_wait_ms = 200,
                },
            );
            try std.testing.expectEqual(@as(usize, 1), ctx.url_calls);
            try std.testing.expect(!ctx.cli_opened);
            try std.testing.expect(ctx.expects_pasted);
            try std.testing.expectEqual(CodePrompt.always, ctx.code_prompt);
            try std.testing.expect(ctx.url != null);
            try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?z-shortfallback", ctx.url.?);
        }

        // 1c. Insecure URL handed to $BROWSER (http:// or file://) is rejected by the same check as printed links.
        {
            var ctx: Ctx = .{ .alloc = alloc };
            defer if (ctx.url) |u| alloc.free(u);

            const bad_browser =
                "\"$BROWSER\" 'http://evil.example/steal'; " ++
                "printf 'https://claude.ai/oauth/authorize?z-validfallback\\n'; sleep 2";
            _ = runPtySignIn(
                alloc,
                .claude,
                &.{ "sh", "-c", bad_browser },
                .pipe,
                &env_map,
                null,
                5_000,
                .{
                    .ctx = &ctx,
                    .is_cancelled = Ctx.isCancelled,
                    .on_url = Ctx.onUrl,
                    .on_user_code = Ctx.onUserCode,
                    .on_code_prompt = Ctx.onCodePrompt,
                    .on_expects_pasted_code = Ctx.onExpectsPasted,
                    .take_pasted_code = Ctx.takePastedCode,
                    .on_redacted_output = Ctx.onRedactedOutput,
                    .stop_before_browser = true,
                    .browser_capture_wait_ms = 150,
                },
            );
            try std.testing.expectEqual(@as(usize, 1), ctx.url_calls);
            try std.testing.expect(ctx.url != null);
            try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?z-validfallback", ctx.url.?);
        }

        // 1d. BrowserUrlCapture uses 0700 private dir, 0600 URL file, and deletes everything on deinit.
        {
            var cap = try BrowserUrlCapture.init(alloc);
            const dir_copy = try alloc.dupe(u8, cap.dir_path);
            defer alloc.free(dir_copy);

            const dir_st = try std.Io.Dir.cwd().statFile(std.testing.io, cap.dir_path, .{});
            try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(dir_st.permissions.toMode())) & 0o777);

            const invoke_cmd = try std.fmt.allocPrint(alloc, "'{s}' 'https://claude.com/cai/oauth/authorize?state=ok'", .{cap.helperPath()});
            defer alloc.free(invoke_cmd);
            var invoke_res = try runCancellableCommand(alloc, &env_map, &.{ "sh", "-c", invoke_cmd }, null, 3_000, 1024, null, null);
            defer invoke_res.deinit(alloc);
            try std.testing.expectEqual(@as(?u8, 0), invoke_res.exit_code);

            const url_st = try std.Io.Dir.cwd().statFile(std.testing.io, cap.url_path, .{});
            try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(url_st.permissions.toMode())) & 0o777);

            const got_url = cap.takeCapturedUrlAlloc(alloc);
            defer if (got_url) |u| alloc.free(u);
            try std.testing.expect(got_url != null);
            try std.testing.expectEqualStrings("https://claude.com/cai/oauth/authorize?state=ok", got_url.?);

            cap.deinit();
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, dir_copy, .{}));
        }

        // 1e. Device-code provider (Muse) without $BROWSER call opens once and does NOT set expects_pasted_code.
        {
            var ctx: Ctx = .{ .alloc = alloc };
            defer if (ctx.url) |u| alloc.free(u);

            const muse_sim = "printf 'Open https://auth.meta.com/oauth/device/?code=ABCD-EFGH\\n'; sleep 2";
            _ = runPtySignIn(
                alloc,
                .muse,
                &.{ "sh", "-c", muse_sim },
                .pipe,
                &env_map,
                null,
                5_000,
                .{
                    .ctx = &ctx,
                    .is_cancelled = Ctx.isCancelled,
                    .on_url = Ctx.onUrl,
                    .on_user_code = Ctx.onUserCode,
                    .on_code_prompt = Ctx.onCodePrompt,
                    .on_expects_pasted_code = Ctx.onExpectsPasted,
                    .take_pasted_code = Ctx.takePastedCode,
                    .on_redacted_output = Ctx.onRedactedOutput,
                    .stop_before_browser = true,
                    .browser_capture_wait_ms = 150,
                },
            );
            try std.testing.expectEqual(@as(usize, 1), ctx.url_calls);
            try std.testing.expect(!ctx.expects_pasted);
            try std.testing.expectEqual(CodePrompt.never, ctx.code_prompt);
        }
    }
}
