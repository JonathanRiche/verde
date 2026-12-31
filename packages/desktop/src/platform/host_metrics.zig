//! Local CPU, memory and disk readings for `host.metrics`, plus the free-space
//! probe the self-updater uses.
//!
//! A reading that fails is null, never 0, so a client can tell "unavailable"
//! from "idle". Disks carry a role ("Home", "System") instead of a path: these
//! readings leave the machine over paired connections.

const std = @import("std");
const builtin = @import("builtin");
const platform_runtime = @import("platform_runtime");

const os_tag = builtin.os.tag;

/// A previous CPU reading this young is the start of the next measured span.
pub const CPU_REUSE_MS: i64 = 30_000;
/// Span measured when there is no usable previous reading.
pub const CPU_SAMPLE_GAP_MS: u64 = 200;
/// Two volumes with the same size whose free space differs by less than this
/// share one pool (btrfs subvolumes, APFS volumes of one container).
const SAME_POOL_SLACK_BYTES: u64 = 64 * 1024 * 1024;
const MAX_CGROUP_DEPTH: usize = 32;

pub const Cpu = struct {
    /// Busy share of all cores together, 0-100.
    used_percent: f64,
    cores: u32,
};

pub const Memory = struct {
    used_bytes: u64,
    total_bytes: u64,
    available_bytes: ?u64 = null,
    /// True when a cgroup limit below the machine's memory applies.
    limited: bool = false,
};

pub const Disk = struct {
    id: []const u8,
    label: []const u8,
    available_bytes: u64,
    total_bytes: u64,
};

pub const MAX_DISKS: usize = 2;

/// All strings are static, so a sample can be copied freely.
pub const Sample = struct {
    cpu: ?Cpu = null,
    memory: ?Memory = null,
    disk_buffer: [MAX_DISKS]Disk = undefined,
    disk_count: usize = 0,

    pub fn disks(self: *const Sample) []const Disk {
        return self.disk_buffer[0..self.disk_count];
    }
};

/// Cumulative ticks since boot; only differences mean anything.
pub const CpuTicks = struct {
    busy: u64,
    total: u64,
};

/// Keeps the previous CPU reading between calls. One per process; safe to call
/// from several threads. Never call it while holding a daemon lock: the first
/// reading sleeps for `CPU_SAMPLE_GAP_MS`.
pub const Sampler = struct {
    mutex: std.atomic.Mutex = .unlocked,
    ticks: ?CpuTicks = null,
    ticks_at_ms: i64 = 0,
    last_percent: ?f64 = null,

    pub fn sample(self: *Sampler) Sample {
        var out: Sample = .{ .cpu = self.sampleCpu(), .memory = readMemory() };
        const found = readDisks(&out.disk_buffer);
        out.disk_count = found;
        return out;
    }

    fn sampleCpu(self: *Sampler) ?Cpu {
        const cores = coreCount() orelse return null;
        const now_ms = monotonicMs();
        const current = readCpuTicks() orelse return null;

        self.lock();
        const previous = self.ticks;
        const age_ms = now_ms -| self.ticks_at_ms;
        const last_percent = self.last_percent;
        self.unlock();

        if (previous) |start| if (age_ms >= 0 and age_ms < CPU_REUSE_MS) {
            // Too short a span is mostly noise: answer with the last reading.
            if (age_ms < CPU_SAMPLE_GAP_MS) {
                if (last_percent) |percent| return .{ .used_percent = percent, .cores = cores };
            } else if (busyPercent(start, current)) |percent| {
                self.store(current, now_ms, percent);
                return .{ .used_percent = percent, .cores = cores };
            }
        };

        platform_runtime.sleepMillis(CPU_SAMPLE_GAP_MS);
        const later = readCpuTicks() orelse return null;
        const percent = busyPercent(current, later) orelse return null;
        self.store(later, monotonicMs(), percent);
        return .{ .used_percent = percent, .cores = cores };
    }

    fn store(self: *Sampler, ticks: CpuTicks, at_ms: i64, percent: f64) void {
        self.lock();
        defer self.unlock();
        self.ticks = ticks;
        self.ticks_at_ms = at_ms;
        self.last_percent = percent;
    }

    fn lock(self: *Sampler) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Sampler) void {
        self.mutex.unlock();
    }
};

/// Busy share between two readings, or null when no time passed or the
/// counters went backwards.
pub fn busyPercent(start: CpuTicks, end: CpuTicks) ?f64 {
    if (end.total <= start.total or end.busy < start.busy) return null;
    const total: f64 = @floatFromInt(end.total - start.total);
    const busy: f64 = @floatFromInt(end.busy - start.busy);
    const percent = std.math.clamp(busy / total * 100.0, 0.0, 100.0);
    return @round(percent * 10.0) / 10.0;
}

fn monotonicMs() i64 {
    return @intCast(platform_runtime.monotonicTimestampNs() / std.time.ns_per_ms);
}

fn coreCount() ?u32 {
    return std.math.cast(u32, std.Thread.getCpuCount() catch return null);
}

// ---- CPU -----------------------------------------------------------------------

fn readCpuTicks() ?CpuTicks {
    switch (os_tag) {
        .linux => {
            // Only the first line is needed; it always fits.
            var buffer: [512]u8 = undefined;
            return parseProcStat(readFile("/proc/stat", &buffer) orelse return null);
        },
        .macos => {
            var info: [4]c_uint = undefined;
            var count: c_uint = info.len;
            if (macos.host_statistics(macos.mach_host_self(), macos.HOST_CPU_LOAD_INFO, @ptrCast(&info), &count) != 0) return null;
            if (count < info.len) return null;
            // user, system, idle, nice. The kernel's counters are 32-bit.
            const busy = @as(u64, info[0]) + info[1] + info[3];
            return .{ .busy = busy, .total = busy + info[2] };
        },
        .windows => {
            var idle: u64 = 0;
            var kernel: u64 = 0;
            var user: u64 = 0;
            if (windows.GetSystemTimes(&idle, &kernel, &user) == .FALSE) return null;
            // Kernel time includes idle time.
            const total = kernel +| user;
            return .{ .busy = total -| idle, .total = total };
        },
        else => return null,
    }
}

/// The aggregate `cpu` line of `/proc/stat`. Guest time is already part of
/// user time, so only the first eight fields count.
pub fn parseProcStat(text: []const u8) ?CpuTicks {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const line = lines.first();
    if (!std.mem.startsWith(u8, line, "cpu ")) return null;
    var fields = std.mem.tokenizeAny(u8, line["cpu ".len..], " \t\r");
    var total: u64 = 0;
    var idle: u64 = 0;
    var index: usize = 0;
    while (index < 8) : (index += 1) {
        const field = fields.next() orelse break;
        const value = std.fmt.parseInt(u64, field, 10) catch return null;
        total +|= value;
        // idle and iowait
        if (index == 3 or index == 4) idle +|= value;
    }
    if (index < 4 or total == 0) return null;
    return .{ .busy = total - idle, .total = total };
}

// ---- Memory --------------------------------------------------------------------

fn readMemory() ?Memory {
    switch (os_tag) {
        .linux => {
            var buffer: [8 * 1024]u8 = undefined;
            const memory = parseMemInfo(readFile("/proc/meminfo", &buffer) orelse return null) orelse return null;
            const limit = readCgroupLimit() orelse return memory;
            return applyCgroupLimit(memory, limit);
        },
        .macos => {
            var total: u64 = 0;
            var total_size: usize = @sizeOf(u64);
            if (macos.sysctlbyname("hw.memsize", &total, &total_size, null, 0) != 0 or total == 0) return null;
            const host = macos.mach_host_self();
            var page_size: usize = 0;
            if (macos.host_page_size(host, &page_size) != 0 or page_size == 0) return null;
            var stats: macos.VmStatistics64 = .{};
            var count: c_uint = @sizeOf(macos.VmStatistics64) / @sizeOf(c_int);
            if (macos.host_statistics64(host, macos.HOST_VM_INFO64, @ptrCast(&stats), &count) != 0) return null;
            const pages = @as(u64, stats.active_count) + stats.wire_count + stats.compressor_page_count;
            const used = @min(pages *| page_size, total);
            return .{ .used_bytes = used, .total_bytes = total, .available_bytes = total - used };
        },
        .windows => {
            var status: windows.MEMORYSTATUSEX = .{};
            if (windows.GlobalMemoryStatusEx(&status) == .FALSE or status.ullTotalPhys == 0) return null;
            const available = @min(status.ullAvailPhys, status.ullTotalPhys);
            return .{ .used_bytes = status.ullTotalPhys - available, .total_bytes = status.ullTotalPhys, .available_bytes = available };
        },
        else => return null,
    }
}

/// `/proc/meminfo`, using the kernel's own estimate of what is available.
pub fn parseMemInfo(text: []const u8) ?Memory {
    const total = memInfoBytes(text, "MemTotal:") orelse return null;
    const available = memInfoBytes(text, "MemAvailable:") orelse return null;
    if (total == 0 or available > total) return null;
    return .{ .used_bytes = total - available, .total_bytes = total, .available_bytes = available };
}

fn memInfoBytes(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t\r");
        const kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
        return std.math.mul(u64, kib, 1024) catch null;
    }
    return null;
}

pub const CgroupLimit = struct {
    max_bytes: u64,
    /// Memory in use that the kernel cannot simply drop.
    used_bytes: u64,
};

/// `memory.max` holds a byte count, or `max` for no limit.
pub fn parseCgroupMax(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, &std.ascii.whitespace), 10) catch null;
}

/// The cgroup v2 path in `/proc/self/cgroup` (the `0::` line).
pub fn parseCgroupPath(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0::/")) continue;
        const path = std.mem.trimEnd(u8, line["0::".len..], " \r");
        if (std.mem.indexOf(u8, path, "..") != null) return null;
        return path;
    }
    return null;
}

/// Page cache the kernel drops first is counted in `memory.current` but is not
/// memory in use; `/proc/meminfo` treats it the same way.
pub fn cgroupUsedBytes(current: u64, memory_stat: []const u8) u64 {
    var lines = std.mem.splitScalar(u8, memory_stat, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "inactive_file ")) continue;
        const reclaimable = std.fmt.parseInt(u64, std.mem.trim(u8, line["inactive_file ".len..], &std.ascii.whitespace), 10) catch return current;
        return current -| reclaimable;
    }
    return current;
}

/// Replaces the machine's totals when the cgroup allows less than it has.
pub fn applyCgroupLimit(memory: Memory, limit: CgroupLimit) Memory {
    if (limit.max_bytes == 0 or limit.max_bytes >= memory.total_bytes) return memory;
    const used = @min(limit.used_bytes, limit.max_bytes);
    var available = limit.max_bytes - used;
    if (memory.available_bytes) |machine| available = @min(available, machine);
    return .{ .used_bytes = used, .total_bytes = limit.max_bytes, .available_bytes = available, .limited = true };
}

/// The tightest limit among this process's cgroup and its parents.
fn readCgroupLimit() ?CgroupLimit {
    var path_buffer: [4096]u8 = undefined;
    const cgroup = parseCgroupPath(readFile("/proc/self/cgroup", &path_buffer) orelse return null) orelse return null;
    var path = std.mem.trimEnd(u8, cgroup, "/");
    var best: ?CgroupLimit = null;
    var depth: usize = 0;
    while (depth < MAX_CGROUP_DEPTH) : (depth += 1) {
        if (readCgroupLevel(path)) |level| {
            if (best == null or level.max_bytes < best.?.max_bytes) best = level;
        }
        if (path.len == 0) break;
        path = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    }
    return best;
}

fn readCgroupLevel(path: []const u8) ?CgroupLimit {
    var small: [64]u8 = undefined;
    const max_bytes = parseCgroupMax(readCgroupFile(path, "memory.max", &small) orelse return null) orelse return null;
    const current = parseCgroupMax(readCgroupFile(path, "memory.current", &small) orelse return null) orelse return null;
    var stat_buffer: [8 * 1024]u8 = undefined;
    const stat = readCgroupFile(path, "memory.stat", &stat_buffer) orelse "";
    return .{ .max_bytes = max_bytes, .used_bytes = cgroupUsedBytes(current, stat) };
}

fn readCgroupFile(path: []const u8, name: []const u8, buffer: []u8) ?[]const u8 {
    var full_buffer: [4096 + 64]u8 = undefined;
    const full = std.fmt.bufPrint(&full_buffer, "/sys/fs/cgroup{s}/{s}", .{ path, name }) catch return null;
    return readFile(full, buffer);
}

/// Reads up to `buffer.len` bytes of a procfs/sysfs file.
fn readFile(path: []const u8, buffer: []u8) ?[]const u8 {
    if (os_tag != .linux) return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = std.c.close(fd);
    var filled: usize = 0;
    while (filled < buffer.len) {
        const count = std.c.read(fd, buffer.ptr + filled, buffer.len - filled);
        if (count < 0) return null;
        if (count == 0) break;
        filled += @intCast(count);
    }
    return if (filled == 0) null else buffer[0..filled];
}

// ---- Disks ---------------------------------------------------------------------

const Volume = struct {
    /// Filesystem identity where the OS gives one.
    id: ?u64 = null,
    available_bytes: u64,
    total_bytes: u64,
};

/// Fills `out` with the home volume, then the system volume when it is another one.
fn readDisks(out: *[MAX_DISKS]Disk) usize {
    var home_buffer: [4096]u8 = undefined;
    var system_buffer: [512]u8 = undefined;
    const home = if (homePath(&home_buffer)) |path| readVolume(path) else null;
    const system = if (systemPath(&system_buffer)) |path| readVolume(path) else null;
    var count: usize = 0;
    if (home) |volume| {
        out[count] = .{ .id = "home", .label = "Home", .available_bytes = volume.available_bytes, .total_bytes = volume.total_bytes };
        count += 1;
    }
    if (system) |volume| if (home == null or !sameVolume(home.?, volume)) {
        out[count] = .{ .id = "system", .label = "System", .available_bytes = volume.available_bytes, .total_bytes = volume.total_bytes };
        count += 1;
    };
    return count;
}

/// Subvolumes of one pool report different ids but the same space, and showing
/// that space twice would look like twice the room.
fn sameVolume(a: Volume, b: Volume) bool {
    if (a.id != null and b.id != null and a.id.? == b.id.?) return true;
    if (a.total_bytes != b.total_bytes) return false;
    const gap = @max(a.available_bytes, b.available_bytes) - @min(a.available_bytes, b.available_bytes);
    return gap < SAME_POOL_SLACK_BYTES;
}

fn homePath(buffer: []u8) ?[:0]const u8 {
    if (os_tag == .windows) return windowsEnvironment("USERPROFILE", buffer);
    const value = std.c.getenv("HOME") orelse return null;
    const path = std.mem.sliceTo(value, 0);
    if (path.len == 0) return null;
    return std.fmt.bufPrintSentinel(buffer, "{s}", .{path}, 0) catch null;
}

fn systemPath(buffer: []u8) ?[:0]const u8 {
    if (os_tag != .windows) return "/";
    var drive_buffer: [16]u8 = undefined;
    const drive = windowsEnvironment("SystemDrive", &drive_buffer) orelse return null;
    return std.fmt.bufPrintSentinel(buffer, "{s}\\", .{drive}, 0) catch null;
}

fn readVolume(path: [:0]const u8) ?Volume {
    if (os_tag == .windows) {
        var wide: [4096]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], path) catch return null;
        wide[len] = 0;
        var available: u64 = 0;
        var total: u64 = 0;
        if (windows.GetDiskFreeSpaceExW(wide[0..len :0].ptr, &available, &total, null) == .FALSE or total == 0) return null;
        return .{ .available_bytes = @min(available, total), .total_bytes = total };
    }
    var stat: posix.Statvfs = .{};
    if (posix.statvfs(path.ptr, &stat) != 0) return null;
    const total = blockBytes(stat, stat.f_blocks);
    if (total == 0) return null;
    return .{
        .id = if (stat.f_fsid != 0) @intCast(stat.f_fsid) else null,
        .available_bytes = @min(blockBytes(stat, stat.f_bavail), total),
        .total_bytes = total,
    };
}

/// Free bytes an unprivileged write in `dir_path` may use, or null if unknown.
pub fn availableDiskBytes(allocator: std.mem.Allocator, dir_path: []const u8) ?u64 {
    if (os_tag == .windows) {
        const path_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, dir_path) catch return null;
        defer allocator.free(path_w);
        var available: u64 = 0;
        if (windows.GetDiskFreeSpaceExW(path_w.ptr, &available, null, null) == .FALSE) return null;
        return available;
    }
    const path_z = allocator.dupeSentinel(u8, dir_path, 0) catch return null;
    defer allocator.free(path_z);
    var stat: posix.Statvfs = .{};
    if (posix.statvfs(path_z.ptr, &stat) != 0) return null;
    return blockBytes(stat, stat.f_bavail);
}

fn blockBytes(stat: posix.Statvfs, blocks: u64) u64 {
    const block_size: u64 = if (stat.f_frsize > 0) @intCast(stat.f_frsize) else @intCast(stat.f_bsize);
    return blocks *| block_size;
}

fn windowsEnvironment(comptime name: []const u8, buffer: []u8) ?[:0]const u8 {
    if (os_tag != .windows) return null;
    var wide: [2048]u16 = undefined;
    const len = windows.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(name), &wide, wide.len);
    if (len == 0 or len >= wide.len) return null;
    const written = std.unicode.utf16LeToUtf8(buffer[0 .. buffer.len - 1], wide[0..len]) catch return null;
    buffer[written] = 0;
    return buffer[0..written :0];
}

// ---- OS bindings ---------------------------------------------------------------

const posix = struct {
    const Statvfs = if (os_tag == .macos) extern struct {
        f_bsize: c_ulong = 0,
        f_frsize: c_ulong = 0,
        f_blocks: u32 = 0,
        f_bfree: u32 = 0,
        f_bavail: u32 = 0,
        f_files: u32 = 0,
        f_ffree: u32 = 0,
        f_favail: u32 = 0,
        f_fsid: c_ulong = 0,
        f_flag: c_ulong = 0,
        f_namemax: c_ulong = 0,
        _pad: [16]u64 = @splat(0),
    } else extern struct {
        f_bsize: c_ulong = 0,
        f_frsize: c_ulong = 0,
        f_blocks: u64 = 0,
        f_bfree: u64 = 0,
        f_bavail: u64 = 0,
        f_files: u64 = 0,
        f_ffree: u64 = 0,
        f_favail: u64 = 0,
        f_fsid: c_ulong = 0,
        f_flag: c_ulong = 0,
        f_namemax: c_ulong = 0,
        _pad: [16]u64 = @splat(0),
    };

    extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;
};

const macos = struct {
    const HOST_CPU_LOAD_INFO: c_int = 3;
    const HOST_VM_INFO64: c_int = 4;

    /// `vm_statistics64` from <mach/vm_statistics.h>.
    const VmStatistics64 = extern struct {
        free_count: c_uint = 0,
        active_count: c_uint = 0,
        inactive_count: c_uint = 0,
        wire_count: c_uint = 0,
        zero_fill_count: u64 = 0,
        reactivations: u64 = 0,
        pageins: u64 = 0,
        pageouts: u64 = 0,
        faults: u64 = 0,
        cow_faults: u64 = 0,
        lookups: u64 = 0,
        hits: u64 = 0,
        purges: u64 = 0,
        purgeable_count: c_uint = 0,
        speculative_count: c_uint = 0,
        decompressions: u64 = 0,
        compressions: u64 = 0,
        swapins: u64 = 0,
        swapouts: u64 = 0,
        compressor_page_count: c_uint = 0,
        throttled_count: c_uint = 0,
        external_page_count: c_uint = 0,
        internal_page_count: c_uint = 0,
        total_uncompressed_pages_in_compressor: u64 = 0,
    };

    extern "c" fn mach_host_self() c_uint;
    extern "c" fn host_statistics(host: c_uint, flavor: c_int, info: [*]c_int, count: *c_uint) c_int;
    extern "c" fn host_statistics64(host: c_uint, flavor: c_int, info: [*]c_int, count: *c_uint) c_int;
    extern "c" fn host_page_size(host: c_uint, page_size: *usize) c_int;
    extern "c" fn sysctlbyname(name: [*:0]const u8, old: ?*anyopaque, old_len: ?*usize, new: ?*const anyopaque, new_len: usize) c_int;
};

const windows = struct {
    const BOOL = std.os.windows.BOOL;

    const MEMORYSTATUSEX = extern struct {
        dwLength: u32 = @sizeOf(@This()),
        dwMemoryLoad: u32 = 0,
        ullTotalPhys: u64 = 0,
        ullAvailPhys: u64 = 0,
        ullTotalPageFile: u64 = 0,
        ullAvailPageFile: u64 = 0,
        ullTotalVirtual: u64 = 0,
        ullAvailVirtual: u64 = 0,
        ullAvailExtendedVirtual: u64 = 0,
    };

    // FILETIME is two u32 halves, low first: a u64 on every Windows target.
    extern "kernel32" fn GetSystemTimes(idle: *u64, kernel: *u64, user: *u64) callconv(.winapi) BOOL;
    extern "kernel32" fn GlobalMemoryStatusEx(status: *MEMORYSTATUSEX) callconv(.winapi) BOOL;
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buffer: [*]u16, size: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetDiskFreeSpaceExW(
        lpDirectoryName: ?[*:0]const u16,
        lpFreeBytesAvailableToCaller: ?*u64,
        lpTotalNumberOfBytes: ?*u64,
        lpTotalNumberOfFreeBytes: ?*u64,
    ) callconv(.winapi) BOOL;
};

// ---- Tests ---------------------------------------------------------------------

const testing = std.testing;

test "host metrics: /proc/stat gives the busy share of all cores and ignores guest time" {
    const before = parseProcStat(
        \\cpu  1000 100 400 8000 500 0 0 0 900 0
        \\cpu0 500 50 200 4000 250 0 0 0 450 0
        \\cpu1 500 50 200 4000 250 0 0 0 450 0
        \\intr 12345
    ).?;
    try testing.expectEqual(CpuTicks{ .busy = 1500, .total = 10_000 }, before);
    // 250 busy of 1000 ticks passed.
    const after = parseProcStat("cpu  1200 100 450 8700 550 0 0 0 1100 0\n").?;
    try testing.expectEqual(@as(?f64, 25.0), busyPercent(before, after));
    // No time passed, or counters reset: unknown, not 0.
    try testing.expectEqual(@as(?f64, null), busyPercent(after, after));
    try testing.expectEqual(@as(?f64, null), busyPercent(after, before));
    // A completely idle span is a real 0.
    try testing.expectEqual(@as(?f64, 0.0), busyPercent(.{ .busy = 10, .total = 100 }, .{ .busy = 10, .total = 200 }));
    for ([_][]const u8{ "", "cpu", "cpu0 1 2 3 4\n", "cpu  1 2\n", "cpu  a b c d\n", "cpu  0 0 0 0\n" }) |bad| {
        try testing.expectEqual(@as(?CpuTicks, null), parseProcStat(bad));
    }
}

test "host metrics: /proc/meminfo uses MemAvailable and is unknown without it" {
    const memory = parseMemInfo(
        \\MemTotal:       16000000 kB
        \\MemFree:          500000 kB
        \\MemAvailable:    6000000 kB
        \\Buffers:          100000 kB
    ).?;
    try testing.expectEqual(@as(u64, 16_000_000 * 1024), memory.total_bytes);
    try testing.expectEqual(@as(u64, 10_000_000 * 1024), memory.used_bytes);
    try testing.expectEqual(@as(?u64, 6_000_000 * 1024), memory.available_bytes);
    try testing.expect(!memory.limited);
    for ([_][]const u8{ "", "MemTotal: 100 kB\nMemFree: 50 kB\n", "MemTotal: 100 kB\nMemAvailable: 200 kB\n", "MemTotal: x kB\nMemAvailable: 2 kB\n" }) |bad| {
        try testing.expectEqual(@as(?Memory, null), parseMemInfo(bad));
    }
}

test "host metrics: a cgroup v2 limit applies only when it is below the machine's memory" {
    try testing.expectEqualStrings("/user.slice/verde.scope", parseCgroupPath("12:cpu:/x\n0::/user.slice/verde.scope\n").?);
    try testing.expectEqualStrings("/", parseCgroupPath("0::/\n").?);
    try testing.expectEqual(@as(?[]const u8, null), parseCgroupPath("0::/../outside\n"));
    try testing.expectEqual(@as(?[]const u8, null), parseCgroupPath("5:memory:/docker/abc\n"));
    try testing.expectEqual(@as(?u64, 4096), parseCgroupMax("4096\n"));
    try testing.expectEqual(@as(?u64, null), parseCgroupMax("max\n"));
    try testing.expectEqual(@as(u64, 700), cgroupUsedBytes(1000, "anon 600\ninactive_file 300\nactive_file 100\n"));
    try testing.expectEqual(@as(u64, 1000), cgroupUsedBytes(1000, "anon 600\n"));

    const machine: Memory = .{ .used_bytes = 6000, .total_bytes = 16_000, .available_bytes = 10_000 };
    const limited = applyCgroupLimit(machine, .{ .max_bytes = 4000, .used_bytes = 1000 });
    try testing.expectEqual(Memory{ .used_bytes = 1000, .total_bytes = 4000, .available_bytes = 3000, .limited = true }, limited);
    // A machine short of memory cannot offer the whole limit.
    try testing.expectEqual(@as(?u64, 500), applyCgroupLimit(.{ .used_bytes = 15_500, .total_bytes = 16_000, .available_bytes = 500 }, .{ .max_bytes = 4000, .used_bytes = 1000 }).available_bytes);
    try testing.expectEqual(machine, applyCgroupLimit(machine, .{ .max_bytes = 32_000, .used_bytes = 1000 }));
}

test "host metrics: volumes that share one pool are listed once" {
    const home: Volume = .{ .id = 1, .available_bytes = 500 << 30, .total_bytes = 1000 << 30 };
    try testing.expect(sameVolume(home, home));
    // btrfs subvolumes: different ids, same space.
    try testing.expect(sameVolume(home, .{ .id = 2, .available_bytes = (500 << 30) - 4096, .total_bytes = 1000 << 30 }));
    try testing.expect(!sameVolume(home, .{ .id = 2, .available_bytes = 100 << 30, .total_bytes = 1000 << 30 }));
    try testing.expect(!sameVolume(home, .{ .id = 2, .available_bytes = 500 << 30, .total_bytes = 2000 << 30 }));
}

test "host metrics: this machine answers with sane values and no paths" {
    if (os_tag != .linux and os_tag != .macos and os_tag != .windows) return;
    var sampler: Sampler = .{};
    const first = sampler.sample();
    // The second reading comes from the first one's ticks or value.
    const second = sampler.sample();
    for ([_]Sample{ first, second }) |sample| {
        const cpu = sample.cpu orelse return error.TestUnexpectedResult;
        try testing.expect(cpu.cores > 0);
        try testing.expect(cpu.used_percent >= 0 and cpu.used_percent <= 100);
        const memory = sample.memory orelse return error.TestUnexpectedResult;
        try testing.expect(memory.total_bytes > 0 and memory.used_bytes <= memory.total_bytes);
        try testing.expect(sample.disks().len > 0);
        for (sample.disks()) |disk| {
            try testing.expect(disk.total_bytes > 0 and disk.available_bytes <= disk.total_bytes);
            try testing.expect(std.mem.indexOfAny(u8, disk.id, "/\\:") == null);
            try testing.expect(std.mem.indexOfAny(u8, disk.label, "/\\:") == null);
        }
    }
    try testing.expect(availableDiskBytes(testing.allocator, ".").? > 0);
    try testing.expectEqual(@as(?u64, null), availableDiskBytes(testing.allocator, "./no/such/folder/for/verde"));
}
