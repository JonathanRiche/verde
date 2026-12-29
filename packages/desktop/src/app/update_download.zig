//! Self-contained HTTPS download, SHA-256 verification, and safe archive
//! extraction helpers used by Verde's in-process self-updater.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

const MAX_MANIFEST_BYTES: u64 = 2 * 1024 * 1024;
const MANIFEST_TIMEOUT_MS: u64 = 30 * 1000;
const MAX_EXTRACTED_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_EXTRACTED_FILES: usize = 16_384;

pub const Checksum = union(enum) {
    sha256: [32]u8,
};

pub const ProgressCallback = struct {
    ctx: ?*anyopaque = null,
    on_progress: ?*const fn (ctx: ?*anyopaque, done: u64, total: ?u64) void = null,

    fn report(self: ProgressCallback, done: u64, total: ?u64) void {
        if (self.on_progress) |cb| cb(self.ctx, done, total);
    }
};

pub const FetchOptions = struct {
    max_bytes: u64 = MAX_MANIFEST_BYTES,
    timeout_ms: u64 = MANIFEST_TIMEOUT_MS,
    max_redirects: u8 = 5,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    progress: ProgressCallback = .{},
    extra_headers: []const std.http.Header = &.{},
    /// ONLY enabled by hermetic loopback unit tests and dev builds; production ALWAYS enforces HTTPS.
    allow_loopback_http: bool = false,
    /// Optional test hook: simulate `NoSpaceLeft` once this many bytes have been written.
    test_disk_full_after_bytes: ?u64 = null,
};

pub const TextResponse = struct {
    body: []u8,

    pub fn deinit(self: *TextResponse, allocator: Allocator) void {
        allocator.free(self.body);
    }
};

pub const DownloadFileResult = struct {
    bytes_written: u64,
    sha256: [32]u8,

    pub fn deinit(_: *DownloadFileResult, _: Allocator) void {}
};

pub fn parseHexDigest(comptime byte_len: usize, raw: []const u8) error{InvalidChecksum}![byte_len]u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len != byte_len * 2) return error.InvalidChecksum;
    var out: [byte_len]u8 = undefined;
    for (0..byte_len) |i| {
        const hi = hexNibble(trimmed[i * 2]) orelse return error.InvalidChecksum;
        const lo = hexNibble(trimmed[i * 2 + 1]) orelse return error.InvalidChecksum;
        out[i] = (@as(u8, hi) << 4) | lo;
    }
    return out;
}

fn hexNibble(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        'A'...'F' => @intCast(byte - 'A' + 10),
        else => null,
    };
}

/// Parses a `SHA256SUMS.txt` file or single-file `.sha256` sidecar.
/// When `expected_filename` is non-null, matches `<64hex>  [*]<filename>` (or a
/// bare single-line `<64hex>` when the file contains exactly one non-empty line).
pub fn parseSha256Sums(content: []const u8, expected_filename: ?[]const u8) error{InvalidChecksum}![32]u8 {
    var single_bare: ?[32]u8 = null;
    var non_empty_lines: usize = 0;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        non_empty_lines += 1;

        if (line.len < 64) continue;
        const digest = parseHexDigest(32, line[0..64]) catch continue;
        const rest = std.mem.trimStart(u8, line[64..], " \t");
        if (rest.len == 0) {
            single_bare = digest;
            continue;
        }
        const name = if (rest[0] == '*') rest[1..] else rest;
        const trimmed_name = std.mem.trimEnd(u8, name, " \t");
        const base = if (std.mem.startsWith(u8, trimmed_name, "./")) trimmed_name[2..] else trimmed_name;
        if (expected_filename) |want| {
            if (std.mem.eql(u8, base, want)) return digest;
        } else {
            return digest;
        }
    }

    if (non_empty_lines == 1) {
        if (single_bare) |digest| return digest;
    }
    return error.InvalidChecksum;
}

/// Validates that `url` uses HTTPS (unless `allow_loopback_http` is set AND the
/// host is strictly loopback). Rejects credentials embedded in URLs.
pub fn validateDownloadUrl(url: []const u8, allow_loopback_http: bool) error{ InsecureUrl, InvalidUrl }!std.Uri {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (uri.user != null or uri.password != null) return error.InvalidUrl;
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [256]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
    if (host.len == 0) return error.InvalidUrl;

    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return uri;
    if (allow_loopback_http and std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        if (std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "localhost") or
            std.mem.eql(u8, host, "::1") or
            std.mem.eql(u8, host, "[::1]"))
        {
            return uri;
        }
    }
    return error.InsecureUrl;
}

/// Resolves a redirect `Location` header against `current_url`, enforcing HTTPS on every hop.
pub fn resolveRedirectUrlAlloc(
    allocator: Allocator,
    current_url: []const u8,
    location: []const u8,
    allow_loopback_http: bool,
) ![]u8 {
    const trimmed = std.mem.trim(u8, location, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.InvalidUrl;

    const resolved: []u8 = if (std.mem.indexOf(u8, trimmed, "://") != null)
        try allocator.dupe(u8, trimmed)
    else if (std.mem.startsWith(u8, trimmed, "//")) blk: {
        const cur = std.Uri.parse(current_url) catch return error.InvalidUrl;
        break :blk try std.fmt.allocPrint(allocator, "{s}:{s}", .{ cur.scheme, trimmed });
    } else blk: {
        const cur = std.Uri.parse(current_url) catch return error.InvalidUrl;
        const host_comp = cur.host orelse return error.InvalidUrl;
        var host_buf: [256]u8 = undefined;
        const host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
        const port_str = if (cur.port) |p| try std.fmt.allocPrint(allocator, ":{d}", .{p}) else try allocator.dupe(u8, "");
        defer allocator.free(port_str);
        if (trimmed[0] == '/') {
            break :blk try std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{ cur.scheme, host, port_str, trimmed });
        }
        break :blk try std.fmt.allocPrint(allocator, "{s}://{s}{s}/{s}", .{ cur.scheme, host, port_str, trimmed });
    };
    errdefer allocator.free(resolved);

    _ = try validateDownloadUrl(resolved, allow_loopback_http);
    return resolved;
}

/// Fetches small HTTPS metadata/checksum text into memory with strict limits,
/// timeout, redirect enforcement, and cancellation.
pub fn fetchText(allocator: Allocator, url: []const u8, opts: FetchOptions) !TextResponse {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);

    const Sink = struct {
        allocator: Allocator,
        list: *std.ArrayList(u8),
        fn write(ctx: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.list.appendSlice(self.allocator, chunk);
        }
    };
    var sink: Sink = .{ .allocator = allocator, .list = &body };
    _ = try streamHttpDownload(allocator, url, opts, &sink, Sink.write);
    return .{ .body = try body.toOwnedSlice(allocator) };
}

/// Downloads `url` into `dest_path` over HTTPS, hashing SHA-256 while streaming,
/// enforcing size/time limits and cancellation, and verifying `expected_checksum`
/// BEFORE returning. Deletes `dest_path` on ANY error or mismatch.
pub fn downloadVerifiedToFile(
    allocator: Allocator,
    url: []const u8,
    dest_path: []const u8,
    expected_checksum: ?Checksum,
    opts: FetchOptions,
) !DownloadFileResult {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var file = std.Io.Dir.cwd().createFile(io, dest_path, .{ .truncate = true }) catch |err| {
        return mapFsError(err);
    };
    var keep_file = false;
    defer {
        file.close(io);
        if (!keep_file) {
            std.Io.Dir.cwd().deleteFile(io, dest_path) catch {};
        }
    }

    const FileSink = struct {
        io: std.Io,
        file: std.Io.File,
        written: u64 = 0,
        limit_err_after: ?u64,

        fn write(ctx: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.limit_err_after) |cap| {
                if (self.written + chunk.len > cap) return error.NoSpaceLeft;
            }
            var wbuf: [16 * 1024]u8 = undefined;
            var writer = self.file.writerStreaming(self.io, &wbuf);
            writer.interface.writeAll(chunk) catch |err| {
                if (writer.err) |file_err| return mapFsError(file_err);
                return err;
            };
            writer.interface.flush() catch |err| {
                if (writer.err) |file_err| return mapFsError(file_err);
                return err;
            };
            self.written += chunk.len;
        }
    };
    var sink: FileSink = .{
        .io = io,
        .file = file,
        .limit_err_after = opts.test_disk_full_after_bytes,
    };

    const hashes = try streamHttpDownload(allocator, url, opts, &sink, FileSink.write);

    if (expected_checksum) |want| {
        const matched = switch (want) {
            .sha256 => |exp| std.crypto.timing_safe.eql([32]u8, hashes.sha256, exp),
        };
        if (!matched) return error.ChecksumMismatch;
    }

    keep_file = true;
    return .{
        .bytes_written = hashes.bytes,
        .sha256 = hashes.sha256,
    };
}

const StreamHashes = struct {
    bytes: u64,
    sha256: [32]u8,
};

fn streamHttpDownload(
    allocator: Allocator,
    initial_url: []const u8,
    opts: FetchOptions,
    sink_ctx: *anyopaque,
    sink_write: *const fn (*anyopaque, []const u8) anyerror!void,
) !StreamHashes {
    if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;
    _ = try validateDownloadUrl(initial_url, opts.allow_loopback_http);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const deadline_ns: i128 = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i128, opts.timeout_ms) * std.time.ns_per_ms;

    const SelectResult = union(enum) {
        work: anyerror!StreamHashes,
        watchdog: WatchdogEvent,
    };
    var select_buf: [2]SelectResult = undefined;
    var select = std.Io.Select(SelectResult).init(io, &select_buf);
    select.async(.work, streamHttpDownloadInner, .{
        allocator,
        io,
        initial_url,
        opts,
        sink_ctx,
        sink_write,
    });
    select.async(.watchdog, watchCancelAndDeadline, .{ io, opts.cancel_flag, deadline_ns });
    defer select.cancelDiscard();

    const selected = select.await() catch return error.Cancelled;
    return switch (selected) {
        .work => |res| res,
        .watchdog => |ev| switch (ev) {
            .cancelled => error.Cancelled,
            .timed_out => error.TimedOut,
        },
    };
}

const WatchdogEvent = enum { cancelled, timed_out };

fn watchCancelAndDeadline(io: std.Io, cancel_flag: ?*const std.atomic.Value(bool), deadline_ns: i128) WatchdogEvent {
    while (true) {
        if (isFlagCancelled(cancel_flag)) return .cancelled;
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (now >= deadline_ns) return .timed_out;
        const remain_ms: i64 = @intCast(@min(@divTrunc(deadline_ns - now, std.time.ns_per_ms) + 1, 50));
        std.Io.sleep(io, .fromMilliseconds(remain_ms), .awake) catch return .cancelled;
    }
}

fn streamHttpDownloadInner(
    allocator: Allocator,
    io: std.Io,
    initial_url: []const u8,
    opts: FetchOptions,
    sink_ctx: *anyopaque,
    sink_write: *const fn (*anyopaque, []const u8) anyerror!void,
) anyerror!StreamHashes {
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
        .read_buffer_size = 64 * 1024,
    };
    defer client.deinit();

    var current_url = try allocator.dupe(u8, initial_url);
    defer allocator.free(current_url);

    var redirect_count: u8 = 0;
    while (true) {
        if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;
        const uri = try validateDownloadUrl(current_url, opts.allow_loopback_http);

        var req = client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .extra_headers = opts.extra_headers,
            .headers = .{
                .user_agent = .{ .override = "verde-updater/1.0" },
                // Keep transfer identity so Content-Length matches the on-disk/hashed payload.
                .accept_encoding = .{ .override = "identity" },
            },
        }) catch |err| return mapHttpConnectError(err);
        defer req.deinit();

        req.sendBodiless() catch |err| return mapHttpConnectError(err);
        var response = req.receiveHead(&.{}) catch |err| return mapHttpReadError(err);

        const status = response.head.status;
        if (isRedirectStatus(status)) {
            if (redirect_count >= opts.max_redirects) return error.TooManyRedirects;
            const loc = response.head.location orelse return error.HttpStatusError;
            const next_url = try resolveRedirectUrlAlloc(allocator, current_url, loc, opts.allow_loopback_http);
            allocator.free(current_url);
            current_url = next_url;
            redirect_count += 1;
            continue;
        }

        if (status != .ok) return error.HttpStatusError;

        const expected_len: ?u64 = response.head.content_length;
        if (expected_len) |len| {
            if (len > opts.max_bytes) return error.DownloadTooLarge;
        }
        opts.progress.report(0, expected_len);

        var sha256 = std.crypto.hash.sha2.Sha256.init(.{});

        var transfer_buf: [32 * 1024]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        var read_buf: [32 * 1024]u8 = undefined;
        var total_read: u64 = 0;

        while (true) {
            if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;
            const n = body_reader.readSliceShort(&read_buf) catch |err| switch (err) {
                error.ReadFailed => {
                    if (response.bodyErr()) |body_err| return mapHttpReadError(body_err);
                    return error.DownloadInterrupted;
                },
            };
            if (n == 0) break;

            total_read += n;
            if (total_read > opts.max_bytes) return error.DownloadTooLarge;

            const chunk = read_buf[0..n];
            sha256.update(chunk);
            try sink_write(sink_ctx, chunk);
            opts.progress.report(total_read, expected_len);
        }

        if (expected_len) |want_len| {
            if (total_read != want_len) return error.DownloadInterrupted;
        }

        var d256: [32]u8 = undefined;
        sha256.final(&d256);
        return .{ .bytes = total_read, .sha256 = d256 };
    }
}

fn isRedirectStatus(status: std.http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

fn isFlagCancelled(flag: ?*const std.atomic.Value(bool)) bool {
    return if (flag) |f| f.load(.acquire) else false;
}

fn mapHttpConnectError(err: anyerror) anyerror {
    return switch (err) {
        error.Canceled => error.Cancelled,
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownHostName,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.SystemResources,
        => error.Offline,
        else => error.DownloadInterrupted,
    };
}

fn mapHttpReadError(err: anyerror) anyerror {
    return switch (err) {
        error.Canceled => error.Cancelled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.DownloadInterrupted,
    };
}

fn mapFsError(err: anyerror) anyerror {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => error.NoSpaceLeft,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InstallFailed,
    };
}

// ---- Safe archive extraction (tar.gz & zip) -------------------------------

pub const ExtractOptions = struct {
    strip_components: usize = 0,
    max_total_bytes: u64 = MAX_EXTRACTED_BYTES,
    max_files: usize = MAX_EXTRACTED_FILES,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
};

pub const ArchiveError = error{
    ArchivePathEscape,
    ArchiveTooLarge,
    ArchiveUnsupportedEntry,
    Cancelled,
    NoSpaceLeft,
    OutOfMemory,
};

/// Validates an archive member path so it CANNOT escape the extraction root.
/// Rejects absolute paths, Windows drive letters, NUL bytes, backslashes, and
/// any `..` segment BEFORE `strip_components` is applied.
pub fn sanitizeArchivePath(raw_name: []const u8, strip_components: usize, out_buf: []u8) error{ ArchivePathEscape, NameTooLong }!?[]const u8 {
    if (raw_name.len == 0) return null;
    if (std.mem.indexOfScalar(u8, raw_name, 0) != null) return error.ArchivePathEscape;
    if (raw_name[0] == '/' or raw_name[0] == '\\') return error.ArchivePathEscape;
    if (raw_name.len >= 2 and std.ascii.isAlphabetic(raw_name[0]) and raw_name[1] == ':') return error.ArchivePathEscape;
    if (std.mem.indexOfScalar(u8, raw_name, '\\') != null) return error.ArchivePathEscape;

    var parts_kept: usize = 0;
    var parts_seen: usize = 0;
    var out_len: usize = 0;

    var it = std.mem.splitScalar(u8, raw_name, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.ArchivePathEscape;
        if (comp.len >= 2 and std.ascii.isAlphabetic(comp[0]) and comp[1] == ':') return error.ArchivePathEscape;
        parts_seen += 1;
        if (parts_seen <= strip_components) continue;

        if (parts_kept > 0) {
            if (out_len + 1 > out_buf.len) return error.NameTooLong;
            out_buf[out_len] = '/';
            out_len += 1;
        }
        if (out_len + comp.len > out_buf.len) return error.NameTooLong;
        @memcpy(out_buf[out_len..][0..comp.len], comp);
        out_len += comp.len;
        parts_kept += 1;
    }

    if (parts_kept == 0) return null;
    return out_buf[0..out_len];
}

/// Validates that a symlink at `entry_rel_path` pointing to `link_target`
/// resolves strictly inside the extraction root.
pub fn validateArchiveSymlinkTarget(entry_rel_path: []const u8, link_target: []const u8) error{ArchivePathEscape}!void {
    if (link_target.len == 0) return error.ArchivePathEscape;
    if (std.mem.indexOfScalar(u8, link_target, 0) != null) return error.ArchivePathEscape;
    if (link_target[0] == '/' or link_target[0] == '\\') return error.ArchivePathEscape;
    if (link_target.len >= 2 and std.ascii.isAlphabetic(link_target[0]) and link_target[1] == ':') return error.ArchivePathEscape;
    if (std.mem.indexOfScalar(u8, link_target, '\\') != null) return error.ArchivePathEscape;

    var depth: isize = 0;
    if (std.fs.path.dirname(entry_rel_path)) |parent| {
        var pit = std.mem.splitScalar(u8, parent, '/');
        while (pit.next()) |seg| {
            if (seg.len > 0 and !std.mem.eql(u8, seg, ".")) depth += 1;
        }
    }
    var tit = std.mem.splitScalar(u8, link_target, '/');
    while (tit.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return error.ArchivePathEscape;
        } else {
            depth += 1;
        }
    }
}

/// Safely extracts a `.tar.gz` archive at `archive_path` into `dest_dir_path`,
/// refusing any path traversal, escaping symlink, or decompression bomb.
pub fn extractTarGzSafe(
    allocator: Allocator,
    archive_path: []const u8,
    dest_dir_path: []const u8,
    opts: ExtractOptions,
) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try std.Io.Dir.cwd().createDirPath(io, dest_dir_path);
    var dest_dir = try std.Io.Dir.cwd().openDir(io, dest_dir_path, .{});
    defer dest_dir.close(io);

    var archive_file = try std.Io.Dir.cwd().openFile(io, archive_path, .{});
    defer archive_file.close(io);

    var file_buf: [32 * 1024]u8 = undefined;
    var file_reader = archive_file.reader(io, &file_buf);

    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);
    var decomp = std.compress.flate.Decompress.init(&file_reader.interface, .gzip, window_buf);

    var safe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var pax_name: ?[]u8 = null;
    defer if (pax_name) |p| allocator.free(p);
    var pax_link: ?[]u8 = null;
    defer if (pax_link) |p| allocator.free(p);
    var pax_size: ?u64 = null;

    var total_bytes: u64 = 0;
    var file_count: usize = 0;
    var header_block: [512]u8 = undefined;

    while (true) {
        if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;

        const hdr_read = readExactOrEof(&decomp.reader, &header_block) catch return error.ArchiveUnsupportedEntry;
        if (hdr_read == 0) break;
        if (hdr_read < 512) return error.ArchiveUnsupportedEntry;
        if (isAllZero(&header_block)) break;

        const hdr_size = parseTarSizeField(header_block[124..136]) catch return error.ArchiveTooLarge;
        const typeflag = header_block[156];
        const mode = parseTarOctal(header_block[100..108]) catch 0o644;

        if (typeflag == 'L' or typeflag == 'K') {
            if (hdr_size == 0 or hdr_size > std.Io.Dir.max_path_bytes) return error.ArchiveTooLarge;
            const n: usize = @intCast(hdr_size);
            const buf = try allocator.alloc(u8, n);
            errdefer allocator.free(buf);
            if ((readExactOrEof(&decomp.reader, buf) catch return error.ArchiveUnsupportedEntry) != n) return error.ArchiveUnsupportedEntry;
            try discardTarPadding(&decomp.reader, hdr_size);
            const trimmed_len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
            const clean_copy = try allocator.dupe(u8, buf[0..trimmed_len]);
            allocator.free(buf);
            if (typeflag == 'L') {
                if (pax_name) |old| allocator.free(old);
                pax_name = clean_copy;
            } else {
                if (pax_link) |old| allocator.free(old);
                pax_link = clean_copy;
            }
            continue;
        }
        if (typeflag == 'x' or typeflag == 'g') {
            if (hdr_size > 64 * 1024) return error.ArchiveTooLarge;
            const n: usize = @intCast(hdr_size);
            const buf = try allocator.alloc(u8, n);
            defer allocator.free(buf);
            if ((readExactOrEof(&decomp.reader, buf) catch return error.ArchiveUnsupportedEntry) != n) return error.ArchiveUnsupportedEntry;
            try discardTarPadding(&decomp.reader, hdr_size);
            if (typeflag == 'x') {
                try parsePaxHeader(allocator, buf, &pax_name, &pax_link, &pax_size);
            }
            continue;
        }

        const effective_size = pax_size orelse hdr_size;
        defer {
            if (pax_name) |p| allocator.free(p);
            pax_name = null;
            if (pax_link) |p| allocator.free(p);
            pax_link = null;
            pax_size = null;
        }

        if (effective_size > opts.max_total_bytes or total_bytes > opts.max_total_bytes - effective_size) {
            return error.ArchiveTooLarge;
        }

        var name_join_buf: [512]u8 = undefined;
        const raw_name: []const u8 = if (pax_name) |pn| pn else blk: {
            const name_part = trimTarField(header_block[0..100]);
            const prefix_part = trimTarField(header_block[345..500]);
            if (prefix_part.len > 0) {
                break :blk std.fmt.bufPrint(&name_join_buf, "{s}/{s}", .{ prefix_part, name_part }) catch return error.ArchivePathEscape;
            }
            break :blk name_part;
        };
        const raw_link: []const u8 = if (pax_link) |pl| pl else trimTarField(header_block[157..257]);

        const rel_opt = try sanitizeArchivePath(raw_name, opts.strip_components, &safe_buf);
        if (rel_opt == null) {
            try discardStreamBytes(&decomp.reader, effective_size, opts.cancel_flag);
            try discardTarPadding(&decomp.reader, effective_size);
            continue;
        }
        const rel_path = rel_opt.?;

        file_count += 1;
        if (file_count > opts.max_files) return error.ArchiveTooLarge;

        switch (typeflag) {
            '5' => {
                try ensureNoSymlinkPrefix(io, dest_dir, rel_path);
                try dest_dir.createDirPath(io, rel_path);
                try discardStreamBytes(&decomp.reader, effective_size, opts.cancel_flag);
                try discardTarPadding(&decomp.reader, effective_size);
            },
            '0', 0 => {
                if (std.fs.path.dirname(rel_path)) |parent| {
                    try ensureNoSymlinkPrefix(io, dest_dir, parent);
                    try dest_dir.createDirPath(io, parent);
                }
                try ensureNotSymlink(io, dest_dir, rel_path);

                const perm: std.Io.File.Permissions = if (builtin.os.tag == .windows)
                    .default_file
                else if ((mode & 0o111) != 0)
                    .fromMode(0o755)
                else
                    .fromMode(0o644);

                var out_file = dest_dir.createFile(io, rel_path, .{ .truncate = true, .permissions = perm }) catch |err| {
                    return mapFsError(err);
                };
                defer out_file.close(io);

                var out_buf: [32 * 1024]u8 = undefined;
                var out_writer = out_file.writerStreaming(io, &out_buf);
                var remaining: u64 = effective_size;
                var chunk_buf: [16 * 1024]u8 = undefined;
                while (remaining > 0) {
                    if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;
                    const want: usize = @intCast(@min(remaining, chunk_buf.len));
                    const got = decomp.reader.readSliceShort(chunk_buf[0..want]) catch return error.ArchiveUnsupportedEntry;
                    if (got == 0) return error.ArchiveUnsupportedEntry;
                    out_writer.interface.writeAll(chunk_buf[0..got]) catch |err| {
                        if (out_writer.err) |fe| return mapFsError(fe);
                        return mapFsError(err);
                    };
                    remaining -= got;
                }
                out_writer.interface.flush() catch |err| {
                    if (out_writer.err) |fe| return mapFsError(fe);
                    return mapFsError(err);
                };
                try discardTarPadding(&decomp.reader, effective_size);
                total_bytes += effective_size;
            },
            '2' => {
                try validateArchiveSymlinkTarget(rel_path, raw_link);
                if (std.fs.path.dirname(rel_path)) |parent| {
                    try ensureNoSymlinkPrefix(io, dest_dir, parent);
                    try dest_dir.createDirPath(io, parent);
                }
                dest_dir.deleteFile(io, rel_path) catch {};
                try dest_dir.symLink(io, raw_link, rel_path, .{});
                verifySymlinkChainInsideRoot(allocator, io, dest_dir, rel_path) catch |err| {
                    dest_dir.deleteFile(io, rel_path) catch {};
                    return err;
                };
                try discardStreamBytes(&decomp.reader, effective_size, opts.cancel_flag);
                try discardTarPadding(&decomp.reader, effective_size);
            },
            else => {
                try discardStreamBytes(&decomp.reader, effective_size, opts.cancel_flag);
                try discardTarPadding(&decomp.reader, effective_size);
            },
        }
    }
    if (builtin.os.tag != .windows) {
        try verifyAllSymlinksInsideRoot(allocator, io, dest_dir, "");
    }
}

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

fn trimTarField(bytes: []const u8) []const u8 {
    const nul = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..nul];
}

fn parseTarOctal(bytes: []const u8) !u64 {
    const trimmed = std.mem.trim(u8, trimTarField(bytes), " \t\r\n");
    if (trimmed.len == 0) return 0;
    return std.fmt.parseInt(u64, trimmed, 8);
}

fn parseTarSizeField(bytes: []const u8) !u64 {
    if (bytes.len > 0 and (bytes[0] & 0x80) != 0) {
        if ((bytes[0] & 0x40) != 0) return error.ArchiveTooLarge;
        var val: u64 = bytes[0] & 0x3f;
        for (bytes[1..]) |b| {
            val = std.math.mul(u64, val, 256) catch return error.ArchiveTooLarge;
            val = std.math.add(u64, val, b) catch return error.ArchiveTooLarge;
        }
        return val;
    }
    return parseTarOctal(bytes);
}

fn parsePaxHeader(
    allocator: Allocator,
    data: []const u8,
    pax_name: *?[]u8,
    pax_link: *?[]u8,
    pax_size: *?u64,
) !void {
    var pos: usize = 0;
    while (pos < data.len) {
        const sp = std.mem.indexOfScalarPos(u8, data, pos, ' ') orelse break;
        const rec_len = std.fmt.parseInt(usize, data[pos..sp], 10) catch return error.ArchiveUnsupportedEntry;
        if (rec_len == 0 or rec_len > data.len - pos) return error.ArchiveUnsupportedEntry;
        const rec = data[sp + 1 .. pos + rec_len];
        pos += rec_len;
        const trimmed = std.mem.trimEnd(u8, rec, "\n");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = trimmed[0..eq];
        const val = trimmed[eq + 1 ..];
        if (std.mem.eql(u8, key, "path")) {
            if (val.len > std.Io.Dir.max_path_bytes) return error.ArchivePathEscape;
            if (pax_name.*) |old| allocator.free(old);
            pax_name.* = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "linkpath")) {
            if (val.len > std.Io.Dir.max_path_bytes) return error.ArchivePathEscape;
            if (pax_link.*) |old| allocator.free(old);
            pax_link.* = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "size")) {
            pax_size.* = std.fmt.parseInt(u64, val, 10) catch return error.ArchiveTooLarge;
        }
    }
}

fn readExactOrEof(reader: *std.Io.Reader, dst: []u8) !usize {
    var total: usize = 0;
    while (total < dst.len) {
        const n = try reader.readSliceShort(dst[total..]);
        if (n == 0) break;
        total += n;
    }
    return total;
}

fn discardStreamBytes(reader: *std.Io.Reader, count: u64, cancel_flag: ?*const std.atomic.Value(bool)) !void {
    var rem = count;
    var scratch: [4096]u8 = undefined;
    while (rem > 0) {
        if (isFlagCancelled(cancel_flag)) return error.Cancelled;
        const want: usize = @intCast(@min(rem, scratch.len));
        const got = reader.readSliceShort(scratch[0..want]) catch return error.ArchiveUnsupportedEntry;
        if (got == 0) return error.ArchiveUnsupportedEntry;
        rem -= got;
    }
}

fn discardTarPadding(reader: *std.Io.Reader, size: u64) !void {
    const rem: usize = @intCast(size % 512);
    if (rem == 0) return;
    const pad = 512 - rem;
    var scratch: [512]u8 = undefined;
    const got = readExactOrEof(reader, scratch[0..pad]) catch return error.ArchiveUnsupportedEntry;
    if (got != pad) return error.ArchiveUnsupportedEntry;
}

/// Safely extracts a `.zip` archive at `archive_path` into `dest_dir_path`,
/// refusing any path traversal, integer overflow, or decompression bomb.
pub fn extractZipSafe(
    allocator: Allocator,
    archive_path: []const u8,
    dest_dir_path: []const u8,
    opts: ExtractOptions,
) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try std.Io.Dir.cwd().createDirPath(io, dest_dir_path);
    var dest_dir = try std.Io.Dir.cwd().openDir(io, dest_dir_path, .{});
    defer dest_dir.close(io);

    var archive_file = try std.Io.Dir.cwd().openFile(io, archive_path, .{});
    defer archive_file.close(io);
    const archive_stat = try archive_file.stat(io);
    const archive_size: u64 = archive_stat.size;

    var file_buf: [32 * 1024]u8 = undefined;
    var file_reader = archive_file.reader(io, &file_buf);

    var zip_it = try std.zip.Iterator.init(&file_reader);
    var raw_name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var safe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    var total_bytes: u64 = 0;
    var file_count: usize = 0;

    while (try zip_it.next()) |entry| {
        if (isFlagCancelled(opts.cancel_flag)) return error.Cancelled;

        if (entry.filename_len > raw_name_buf.len) return error.ArchivePathEscape;
        const name_offset = std.math.add(u64, entry.header_zip_offset, @sizeOf(std.zip.CentralDirectoryFileHeader)) catch return error.ArchiveTooLarge;
        const name_end = std.math.add(u64, name_offset, entry.filename_len) catch return error.ArchiveTooLarge;
        if (name_end > archive_size) return error.ArchiveTooLarge;

        const local_min_end = std.math.add(u64, entry.file_offset, @sizeOf(std.zip.LocalFileHeader) + @as(u64, entry.filename_len)) catch return error.ArchiveTooLarge;
        if (local_min_end > archive_size) return error.ArchiveTooLarge;
        if (entry.compressed_size > archive_size) return error.ArchiveTooLarge;

        const raw_name = raw_name_buf[0..entry.filename_len];
        try file_reader.seekTo(name_offset);
        try file_reader.interface.readSliceAll(raw_name);

        const is_dir = raw_name.len > 0 and raw_name[raw_name.len - 1] == '/';
        const rel_path = (try sanitizeArchivePath(raw_name, opts.strip_components, &safe_buf)) orelse continue;

        file_count += 1;
        if (file_count > opts.max_files) return error.ArchiveTooLarge;

        if (is_dir) {
            try ensureNoSymlinkPrefix(io, dest_dir, rel_path);
            try dest_dir.createDirPath(io, rel_path);
            continue;
        }

        if (entry.uncompressed_size > opts.max_total_bytes or total_bytes > opts.max_total_bytes - entry.uncompressed_size) return error.ArchiveTooLarge;
        if (std.fs.path.dirname(rel_path)) |parent| {
            try ensureNoSymlinkPrefix(io, dest_dir, parent);
            try dest_dir.createDirPath(io, parent);
        }
        try ensureNotSymlink(io, dest_dir, rel_path);

        var out_file = dest_dir.createFile(io, rel_path, .{ .truncate = true }) catch |err| {
            return mapFsError(err);
        };
        defer out_file.close(io);

        var out_buf: [32 * 1024]u8 = undefined;
        var out_writer = out_file.writerStreaming(io, &out_buf);
        entry.extractTo(&file_reader, &out_writer.interface) catch |err| {
            if (out_writer.err) |fe| return mapFsError(fe);
            return err;
        };
        out_writer.interface.flush() catch |err| {
            if (out_writer.err) |fe| return mapFsError(fe);
            return err;
        };
        total_bytes += entry.uncompressed_size;
    }
}

fn ensureNoSymlinkPrefix(io: std.Io, dir: std.Io.Dir, rel_path: []const u8) error{ArchivePathEscape}!void {
    if (builtin.os.tag == .windows) return;
    var end: usize = 0;
    while (end < rel_path.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, rel_path, end, '/') orelse rel_path.len;
        const prefix = rel_path[0..next_slash];
        try ensureNotSymlink(io, dir, prefix);
        end = next_slash + 1;
    }
}

fn ensureNotSymlink(io: std.Io, dir: std.Io.Dir, rel_path: []const u8) error{ArchivePathEscape}!void {
    if (builtin.os.tag == .windows) return;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (dir.readLink(io, rel_path, &link_buf)) |_| {
        return error.ArchivePathEscape;
    } else |_| {}
}

fn verifySymlinkChainInsideRoot(
    allocator: Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    start_rel: []const u8,
) !void {
    if (builtin.os.tag == .windows) return;
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    try current.appendSlice(allocator, start_rel);

    var hops: usize = 0;
    while (hops < 32) : (hops += 1) {
        var resolved: std.ArrayList(u8) = .empty;
        defer resolved.deinit(allocator);

        var restarted = false;
        var pos: usize = 0;
        const path = current.items;
        while (pos < path.len) {
            const next_slash = std.mem.indexOfScalarPos(u8, path, pos, '/') orelse path.len;
            const seg = path[pos..next_slash];
            const rest = if (next_slash < path.len) path[next_slash + 1 ..] else "";
            pos = if (next_slash < path.len) next_slash + 1 else path.len;

            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                if (resolved.items.len == 0) return error.ArchivePathEscape;
                if (std.mem.lastIndexOfScalar(u8, resolved.items, '/')) |idx| {
                    resolved.items.len = idx;
                } else {
                    resolved.items.len = 0;
                }
                continue;
            }
            if (resolved.items.len > 0) try resolved.append(allocator, '/');
            try resolved.appendSlice(allocator, seg);

            var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (root_dir.readLink(io, resolved.items, &link_buf)) |target_len| {
                const target = link_buf[0..target_len];
                if (target.len == 0 or target[0] == '/' or target[0] == '\\') return error.ArchivePathEscape;
                if (target.len >= 2 and std.ascii.isAlphabetic(target[0]) and target[1] == ':') return error.ArchivePathEscape;

                const parent_len = std.mem.lastIndexOfScalar(u8, resolved.items, '/') orelse 0;
                var next_path: std.ArrayList(u8) = .empty;
                errdefer next_path.deinit(allocator);
                if (parent_len > 0) {
                    try next_path.appendSlice(allocator, resolved.items[0..parent_len]);
                    try next_path.append(allocator, '/');
                }
                try next_path.appendSlice(allocator, target);
                if (rest.len > 0) {
                    try next_path.append(allocator, '/');
                    try next_path.appendSlice(allocator, rest);
                }
                current.deinit(allocator);
                current = next_path;
                restarted = true;
                break;
            } else |_| {}
        }
        if (!restarted) return;
    }
    return error.ArchivePathEscape;
}

fn verifyAllSymlinksInsideRoot(
    allocator: Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    rel_dir: []const u8,
) !void {
    var dir = if (rel_dir.len == 0)
        try root_dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false })
    else
        try root_dir.openDir(io, rel_dir, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child_rel = if (rel_dir.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_dir, entry.name });
        defer allocator.free(child_rel);
        switch (entry.kind) {
            .sym_link => try verifySymlinkChainInsideRoot(allocator, io, root_dir, child_rel),
            .directory => try verifyAllSymlinksInsideRoot(allocator, io, root_dir, child_rel),
            else => {},
        }
    }
}
