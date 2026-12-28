//! Bounded-memory HTTP responses from an already-authorized descriptor.
const std = @import("std");

const slice_queue = @import("slice_queue.zig");

pub const ByteRange = struct { start: u64, length: u64 };

/// A single byte range only. Malformed, multipart and unsatisfiable ranges fail.
pub fn parseRange(value: []const u8, size: u64) !ByteRange {
    if (!std.mem.startsWith(u8, value, "bytes=") or size == 0) return error.InvalidRange;
    const spec = value[6..];
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return error.InvalidRange;
    const left = spec[0..dash];
    const right = spec[dash + 1 ..];
    if (left.len == 0) {
        const suffix = try decimal(right);
        if (suffix == 0) return error.InvalidRange;
        const length = @min(suffix, size);
        return .{ .start = size - length, .length = length };
    }
    const start = try decimal(left);
    if (start >= size) return error.InvalidRange;
    const end = if (right.len == 0) size - 1 else @min(try decimal(right), size - 1);
    if (end < start) return error.InvalidRange;
    return .{ .start = start, .length = end - start + 1 };
}

fn decimal(value: []const u8) !u64 {
    if (value.len == 0) return error.InvalidRange;
    for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidRange;
    return std.fmt.parseInt(u64, value, 10) catch error.InvalidRange;
}

/// IMF-fixdate, at whole-second resolution. Clamp dates outside HTTP's calendar.
pub fn lastModified(buffer: *[64]u8, timestamp: std.Io.Timestamp) []const u8 {
    const seconds: u64 = @intCast(std.math.clamp(timestamp.toSeconds(), 0, 253402300799));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.bufPrint(buffer, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[day.day % 7],       month_day.day_index + @as(u8, 1), months[month_day.month.numeric() - 1],
        year_day.year,               time.getHoursIntoDay(),           time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Strong: names one state of one file. Whole seconds are too coarse for a file
/// that is rebuilt in place, and the change time also moves when a copy
/// restores an older modification time.
pub fn entityTag(buffer: *[128]u8, stat: std.Io.File.Stat) []const u8 {
    return std.fmt.bufPrint(buffer, "\"{x}-{x}-{x}-{x}\"", .{
        stat.size,
        @as(u96, @bitCast(stat.mtime.nanoseconds)),
        @as(u96, @bitCast(stat.ctime.nanoseconds)),
        stat.inode,
    }) catch unreachable;
}

/// `one_version` (saved files): a file edited during the response never ends as
/// a complete one. Views leave it off, so a log that still grows can be read.
pub const Options = struct { one_version: bool = false };

/// Send only from the confined file, never reopen a path. Memory is 64 KiB
/// regardless of file size; a truncated file/failed read aborts the connection.
pub fn respond(io: std.Io, request: *std.http.Server.Request, file: std.Io.File, stat: std.Io.File.Stat, extra_headers: []const std.http.Header, options: Options) !void {
    var range_value: ?[]const u8 = null;
    var invalid = false;
    var if_range: ?[]const u8 = null;
    var duplicate_if_range = false;
    var date_buffer: [64]u8 = undefined;
    const modified = lastModified(&date_buffer, stat.mtime);
    var tag_buffer: [128]u8 = undefined;
    const tag = entityTag(&tag_buffer, stat);
    var headers_it = request.iterateHeaders();
    while (headers_it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "if-range")) {
            if (if_range != null) duplicate_if_range = true;
            if_range = header.value;
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(header.name, "range")) continue;
        if (range_value != null) invalid = true;
        range_value = header.value;
    }
    // RFC 9110: Range applies to GET; HEAD describes the complete representation.
    var range: ByteRange = .{ .start = 0, .length = stat.size };
    const validator_matches = !duplicate_if_range and (if (if_range) |value| std.mem.eql(u8, value, tag) or std.mem.eql(u8, value, modified) else true);
    const partial = request.head.method == .GET and range_value != null and validator_matches;
    if (partial and !invalid) range = parseRange(range_value.?, stat.size) catch blk: {
        invalid = true;
        break :blk range;
    };
    var headers: [32]std.http.Header = undefined;
    std.debug.assert(extra_headers.len + 4 <= headers.len);
    @memcpy(headers[0..extra_headers.len], extra_headers);
    var count = extra_headers.len;
    headers[count] = .{ .name = "accept-ranges", .value = "bytes" };
    count += 1;
    headers[count] = .{ .name = "last-modified", .value = modified };
    count += 1;
    headers[count] = .{ .name = "etag", .value = tag };
    count += 1;
    var range_buffer: [96]u8 = undefined;
    if (partial) {
        headers[count] = .{ .name = "content-range", .value = if (invalid)
            try std.fmt.bufPrint(&range_buffer, "bytes */{d}", .{stat.size})
        else
            try std.fmt.bufPrint(&range_buffer, "bytes {d}-{d}/{d}", .{ range.start, range.start + range.length - 1, stat.size }) };
        count += 1;
    }
    if (partial and invalid) {
        // Replace the file's MIME type for the short error response.
        for (headers[0..count]) |*header| if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
            header.value = "text/plain; charset=utf-8";
        };
        settleBody(request);
        return request.respond("invalid_range\n", .{ .status = .range_not_satisfiable, .extra_headers = headers[0..count] });
    }
    try stream(io, request, file, stat, range, if (partial) .partial_content else .ok, headers[0..count], options.one_version, null);
}

/// Call before every response. Keeps the connection for another request only when
/// the whole request body is accounted for. Never waits for the client: a body that
/// isn't fully buffered yet closes the connection, see `hasUnreadBody`.
/// Invalidates `head` strings.
pub fn settleBody(request: *std.http.Server.Request) void {
    const reader = &request.server.reader;
    if (reader.state == .received_head) {
        const has_body = request.head.transfer_encoding != .none or request.head.content_length != null;
        if (!has_body) return;
        // A HEAD request has no body to read.
        if (request.head.method != .HEAD) {
            // Don't invite a body nobody will read.
            request.head.expect = null;
            const buffered = if (request.head.transfer_encoding == .none) request.head.content_length.? <= reader.in.bufferedLen() else false;
            const body = request.readerExpectNone(&.{});
            if (buffered) _ = body.discardRemaining() catch {};
        }
    }
    if (reader.state != .ready) request.head.keep_alive = false;
}

/// Whether the client may still be sending a body that nobody read.
pub fn hasUnreadBody(server: *const std.http.Server) bool {
    return switch (server.reader.state) {
        .body_remaining_content_length, .body_remaining_chunk_len => true,
        else => false,
    };
}

/// `from..to` of a file, `to` exclusive. An empty file has the one slice 0..0.
pub const Slice = struct {
    from: u64,
    to: u64,

    pub fn parse(from: ?[]const u8, to: ?[]const u8) !Slice {
        const slice: Slice = .{ .from = try decimal(from orelse return error.InvalidRange), .to = try decimal(to orelse return error.InvalidRange) };
        if (slice.to < slice.from) return error.InvalidRange;
        return slice;
    }
};

/// One slice as a complete 200 response for a phone's system downloader. That
/// downloader may resume a broken transfer with a Range of its own, so nothing
/// here offers one: Range is ignored, and no Accept-Ranges, ETag or Last-Modified
/// is sent. The slice, total and version are in Verde's headers instead. With a
/// `turn` it ends as `SliceReplaced` after the headers if it was asked for again.
pub fn respondSlice(io: std.Io, request: *std.http.Server.Request, file: std.Io.File, stat: std.Io.File.Stat, slice: Slice, extra_headers: []const std.http.Header, turn: ?slice_queue.Turn) !void {
    std.debug.assert(slice.from <= slice.to and slice.to <= stat.size);
    var slice_buffer: [96]u8 = undefined;
    var tag_buffer: [128]u8 = undefined;
    var headers: [32]std.http.Header = undefined;
    std.debug.assert(extra_headers.len + 2 <= headers.len);
    @memcpy(headers[0..extra_headers.len], extra_headers);
    headers[extra_headers.len] = .{ .name = "x-verde-slice", .value = std.fmt.bufPrint(&slice_buffer, "{d}-{d}/{d}", .{ slice.from, slice.to, stat.size }) catch unreachable };
    headers[extra_headers.len + 1] = .{ .name = "x-verde-file-etag", .value = entityTag(&tag_buffer, stat) };
    try stream(io, request, file, stat, .{ .start = slice.from, .length = slice.to - slice.from }, .ok, headers[0 .. extra_headers.len + 2], true, turn);
}

/// Whether the open file is still the version `stat` describes.
fn sameVersion(io: std.Io, file: std.Io.File, stat: std.Io.File.Stat) bool {
    var before: [128]u8 = undefined;
    var after: [128]u8 = undefined;
    const now = file.stat(io) catch return false;
    return std.mem.eql(u8, entityTag(&before, stat), entityTag(&after, now));
}

fn stream(io: std.Io, request: *std.http.Server.Request, file: std.Io.File, stat: std.Io.File.Stat, range: ByteRange, status: std.http.Status, headers: []const std.http.Header, one_version: bool, turn: ?slice_queue.Turn) !void {
    var buffer: [64 * 1024]u8 = undefined;
    // Discover an initial I/O failure before committing the success headers.
    // Once streaming starts, later failures must close the connection instead.
    const first_n = if (request.head.method != .HEAD and range.length != 0)
        file.readPositional(io, &.{buffer[0..@intCast(@min(range.length, buffer.len))]}, range.start) catch |err| {
            if (err == error.Canceled) return err;
            settleBody(request);
            return request.respond("file_read_failed\n", .{
                .status = .internal_server_error,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                    .{ .name = "x-content-type-options", .value = "nosniff" },
                },
            });
        }
    else
        0;
    if (request.head.method != .HEAD and ((range.length != 0 and first_n == 0) or
        (one_version and first_n == range.length and !sameVersion(io, file, stat))))
    {
        settleBody(request);
        return request.respond("file_changed\n", .{ .status = .internal_server_error });
    }
    settleBody(request);
    var response = try request.respondStreaming(&.{}, .{
        .content_length = range.length,
        .respond_options = .{ .status = status, .extra_headers = headers },
    });
    if (request.head.method == .HEAD) return response.flush();
    if (turn) |t| {
        try response.flush();
        if (!t.begin()) return error.SliceReplaced;
    }
    try response.writer.writeAll(buffer[0..first_n]);
    if (turn) |t| t.wrote(first_n);
    var offset = range.start + first_n;
    var remaining = range.length - first_n;
    while (remaining > 0) {
        const chunk = buffer[0..@intCast(@min(remaining, buffer.len))];
        const n = try file.readPositional(io, &.{chunk}, offset);
        if (n == 0) return error.UnexpectedEndOfFile;
        // Every byte has been read by now. Hold back the last ones if the file
        // changed meanwhile: the short body can't be taken for a complete one.
        if (one_version and n == remaining and !sameVersion(io, file, stat)) return error.FileChanged;
        try response.writer.writeAll(chunk[0..n]);
        if (turn) |t| t.wrote(n);
        offset += n;
        remaining -= n;
    }
    try response.end();
}

test "file ranges handle starts middles suffixes and invalid input" {
    const t = std.testing;
    try t.expectEqual(ByteRange{ .start = 0, .length = 10 }, try parseRange("bytes=0-9", 100));
    try t.expectEqual(ByteRange{ .start = 40, .length = 10 }, try parseRange("bytes=40-49", 100));
    try t.expectEqual(ByteRange{ .start = 90, .length = 10 }, try parseRange("bytes=-10", 100));
    try t.expectEqual(ByteRange{ .start = 90, .length = 10 }, try parseRange("bytes=90-", 100));
    try t.expectEqual(ByteRange{ .start = 90, .length = 10 }, try parseRange("bytes=90-999", 100));
    for ([_][]const u8{ "bytes=100-", "bytes=9-1", "bytes=-0", "bytes=", "bytes=1-2,4-5", "bytes=+1-2", "items=1-2", "bytes=18446744073709551616-" }) |value|
        try t.expectError(error.InvalidRange, parseRange(value, 100));
    try t.expectError(error.InvalidRange, parseRange("bytes=0-", 0));
    var date: [64]u8 = undefined;
    try t.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", lastModified(&date, .zero));
}

fn testResponse(file: std.Io.File, method: []const u8, range: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    const wire = try std.fmt.allocPrint(allocator, "{s} /api/file HTTP/1.1\r\nHost: localhost\r\n{s}\r\n", .{ method, range });
    defer allocator.free(wire);
    var input = std.Io.Reader.fixed(wire);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var server = std.http.Server.init(&input, &output.writer);
    var request = try server.receiveHead();
    try respond(std.testing.io, &request, file, try file.stat(std.testing.io), &.{
        .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        .{ .name = "content-disposition", .value = "inline" },
    }, .{});
    return output.toOwnedSlice();
}

test "a file edited while it is sent never ends as a complete copy" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const size = 1024 * 1024;
    const file = try tmp.dir.createFile(io, "app.apk", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, size);
    // Rewrites one byte in place once the response is under way.
    const Editing = struct {
        file: std.Io.File,
        writer: std.Io.Writer,
        sent: usize = 0,
        edited: bool = false,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| n += bytes.len;
            n += data[data.len - 1].len * splat;
            self.sent += w.end + n;
            w.end = 0;
            if (!self.edited and self.sent > 100_000) {
                self.edited = true;
                self.file.writePositionalAll(std.testing.io, "x", size / 2) catch return error.WriteFailed;
            }
            return n;
        }
    };
    const Case = struct { mode: enum { save, view, slice }, whole: bool };
    for ([_]Case{ .{ .mode = .save, .whole = false }, .{ .mode = .slice, .whole = false }, .{ .mode = .view, .whole = true } }) |case| {
        var input = std.Io.Reader.fixed("GET /api/file HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var out_buffer: [4096]u8 = undefined;
        var out: Editing = .{ .file = file, .writer = .{ .vtable = &.{ .drain = Editing.drain }, .buffer = &out_buffer } };
        var server = std.http.Server.init(&input, &out.writer);
        var request = try server.receiveHead();
        const stat = try file.stat(io);
        const result = switch (case.mode) {
            .save => respond(io, &request, file, stat, &.{}, .{ .one_version = true }),
            .view => respond(io, &request, file, stat, &.{}, .{}),
            // The last slice of the file is no exception.
            .slice => respondSlice(io, &request, file, stat, .{ .from = 1024, .to = size }, &.{}, null),
        };
        try t.expect(out.edited);
        if (case.whole) {
            try result;
            try t.expect(out.sent > size);
        } else {
            try t.expectError(error.FileChanged, result);
            try t.expect(out.sent < size - 1024);
        }
    }
}

test "a slice is a complete response that offers nothing to resume" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });
    const Case = struct { file: []const u8 = "text.txt", method: []const u8 = "GET", from: u64, to: u64, slice: []const u8, length: []const u8, body: []const u8 };
    for ([_]Case{
        .{ .from = 0, .to = 4, .slice = "x-verde-slice: 0-4/10\r\n", .length = "content-length: 4\r\n", .body = "0123" },
        .{ .from = 4, .to = 10, .slice = "x-verde-slice: 4-10/10\r\n", .length = "content-length: 6\r\n", .body = "456789" },
        .{ .method = "HEAD", .from = 4, .to = 10, .slice = "x-verde-slice: 4-10/10\r\n", .length = "content-length: 6\r\n", .body = "" },
        .{ .file = "empty", .from = 0, .to = 0, .slice = "x-verde-slice: 0-0/0\r\n", .length = "content-length: 0\r\n", .body = "" },
    }) |case| {
        const file = try tmp.dir.openFile(io, case.file, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        var tag_buffer: [128]u8 = undefined;
        const tag = entityTag(&tag_buffer, stat);
        // A downloader that adds a Range of its own still gets the whole slice.
        const wire = try std.fmt.allocPrint(t.allocator, "{s} /api/file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=2-\r\nIf-Range: {s}\r\n\r\n", .{ case.method, tag });
        defer t.allocator.free(wire);
        var input = std.Io.Reader.fixed(wire);
        var output: std.Io.Writer.Allocating = .init(t.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var request = try server.receiveHead();
        try respondSlice(io, &request, file, stat, .{ .from = case.from, .to = case.to }, &.{}, null);
        const response = output.written();
        const body_start = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
        const head = response[0..body_start];
        try t.expect(std.mem.indexOf(u8, head, "200 OK") != null);
        try t.expect(std.mem.indexOf(u8, head, case.slice) != null);
        try t.expect(std.mem.indexOf(u8, head, case.length) != null);
        try t.expect(std.mem.indexOf(u8, head, "x-verde-file-etag: \"") != null and std.mem.indexOf(u8, head, tag) != null);
        for ([_][]const u8{ "\r\netag:", "last-modified:", "accept-ranges:", "content-range:" }) |name| try t.expect(std.mem.indexOf(u8, head, name) == null);
        try t.expectEqualStrings(case.body, response[body_start..]);
    }
    try t.expectEqual(Slice{ .from = 3, .to = 9 }, try Slice.parse("3", "9"));
    for ([_][2]?[]const u8{ .{ null, "9" }, .{ "3", null }, .{ "9", "3" }, .{ "-1", "3" }, .{ "", "3" }, .{ "0", "18446744073709551616" } }) |bad|
        try t.expectError(error.InvalidRange, Slice.parse(bad[0], bad[1]));
}

test "a slice only counts as sent once its headers are out" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "0123456789" });
    const file = try tmp.dir.openFile(io, "text.txt", .{});
    defer file.close(io);
    var queue: slice_queue.Queue = .{ .allocator = t.allocator, .sender = undefined };
    // Notes what has gone out by the time the slice counts as being sent.
    const Wire = struct {
        place: *slice_queue.Place,
        writer: std.Io.Writer,
        sent: [4096]u8 = undefined,
        len: usize = 0,
        len_before_begin: usize = 0,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            var n: usize = 0;
            self.put(w.buffered());
            w.end = 0;
            for (data, 0..) |bytes, index| for (0..if (index + 1 == data.len) splat else 1) |_| {
                self.put(bytes);
                n += bytes.len;
            };
            if (self.place.state != .sending) self.len_before_begin = self.len;
            return n;
        }
        fn put(self: *@This(), bytes: []const u8) void {
            @memcpy(self.sent[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
        }
    };
    for ([_]bool{ false, true }) |replaced| {
        var place: slice_queue.Place = .{ .request = undefined, .state = .checking, .replaced = replaced };
        var buffer: [2048]u8 = undefined;
        var wire: Wire = .{ .place = &place, .writer = .{ .vtable = &.{ .drain = Wire.drain }, .buffer = &buffer } };
        var input = std.Io.Reader.fixed("GET /api/file HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var server = std.http.Server.init(&input, &wire.writer);
        var request = try server.receiveHead();
        const result = respondSlice(io, &request, file, try file.stat(io), .{ .from = 2, .to = 6 }, &.{}, .{ .queue = &queue, .io = io, .place = &place });
        if (replaced) try t.expectError(error.SliceReplaced, result) else try result;
        const head = wire.sent[0..wire.len_before_begin];
        try t.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200 OK") and std.mem.endsWith(u8, head, "\r\n\r\n"));
        try t.expectEqualStrings(if (replaced) "" else "2345", wire.sent[wire.len_before_begin..wire.len]);
        try t.expectEqual(@as(u64, if (replaced) 0 else 4), place.written.load(.monotonic));
    }
}

test "file HTTP responses preserve small text and implement range and HEAD headers" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "0123456789" });
    const file = try tmp.dir.openFile(io, "text.txt", .{});
    defer file.close(io);
    const cases = .{
        .{ "GET", "", "200 OK", "0123456789", "content-length: 10" },
        .{ "GET", "Range: bytes=0-2\r\n", "206 Partial Content", "012", "content-range: bytes 0-2/10" },
        .{ "GET", "Range: bytes=4-6\r\n", "206 Partial Content", "456", "content-range: bytes 4-6/10" },
        .{ "GET", "Range: bytes=-3\r\n", "206 Partial Content", "789", "content-range: bytes 7-9/10" },
        .{ "GET", "Range: bytes=10-\r\n", "416 Range Not Satisfiable", "invalid_range\n", "content-range: bytes */10" },
        .{ "GET", "Range: bytes=1-2\r\nRange: bytes=3-4\r\n", "416 Range Not Satisfiable", "invalid_range\n", "content-range: bytes */10" },
        .{ "GET", "Range: bytes=1-2\r\nIf-Range: Thu, 01 Jan 1970 00:00:00 GMT\r\n", "200 OK", "0123456789", "content-length: 10" },
        .{ "HEAD", "Range: bytes=1-2\r\n", "200 OK", "", "content-length: 10" },
    };
    inline for (cases) |case| {
        const response = try testResponse(file, case[0], case[1]);
        defer t.allocator.free(response);
        try t.expect(std.mem.indexOf(u8, response, case[2]) != null);
        try t.expect(std.mem.indexOf(u8, response, case[4]) != null);
        try t.expect(std.mem.indexOf(u8, response, "accept-ranges: bytes\r\n") != null);
        try t.expect(std.mem.indexOf(u8, response, "last-modified: ") != null);
        try t.expect(std.mem.indexOf(u8, response, "etag: \"") != null);
        try t.expect(std.mem.indexOf(u8, response, "content-disposition: inline\r\n") != null);
        const body_start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.MissingHeaders) + 4;
        try t.expectEqualStrings(case[3], response[body_start..]);
    }
    var modified_buffer: [64]u8 = undefined;
    const validator = lastModified(&modified_buffer, (try file.stat(io)).mtime);
    const range_headers = try std.fmt.allocPrint(t.allocator, "Range: bytes=2-4\r\nIf-Range: {s}\r\n", .{validator});
    defer t.allocator.free(range_headers);
    const conditional = try testResponse(file, "GET", range_headers);
    defer t.allocator.free(conditional);
    try t.expect(std.mem.indexOf(u8, conditional, "206 Partial Content") != null);
    try t.expect(std.mem.endsWith(u8, conditional, "\r\n\r\n234"));
}

test "an entity tag resumes the same file and never a changed one" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.apk", .data = "0123456789" });
    var before_buffer: [128]u8 = undefined;
    var date_buffer: [64]u8 = undefined;
    const original = try tmp.dir.openFile(io, "app.apk", .{ .mode = .read_write });
    defer original.close(io);
    const first = try original.stat(io);
    const tag = entityTag(&before_buffer, first);
    const resume_headers = try std.fmt.allocPrint(t.allocator, "Range: bytes=4-\r\nIf-Range: {s}\r\n", .{tag});
    defer t.allocator.free(resume_headers);
    const same = try testResponse(original, "GET", resume_headers);
    defer t.allocator.free(same);
    try t.expect(std.mem.indexOf(u8, same, "206 Partial Content") != null);
    try t.expect(std.mem.indexOf(u8, same, tag) != null);
    try t.expect(std.mem.endsWith(u8, same, "\r\n\r\n456789"));
    // HEAD names the same version.
    const head = try testResponse(original, "HEAD", "");
    defer t.allocator.free(head);
    try t.expect(std.mem.indexOf(u8, head, tag) != null);

    // Another file of the same size put in its place within the same second.
    try tmp.dir.writeFile(io, .{ .sub_path = "next.apk", .data = "abcdefghij" });
    const next = try tmp.dir.openFile(io, "next.apk", .{ .mode = .read_write });
    defer next.close(io);
    try next.setTimestamps(io, .{ .modify_timestamp = .{ .new = first.mtime } });
    var next_date: [64]u8 = undefined;
    try t.expectEqualStrings(lastModified(&date_buffer, first.mtime), lastModified(&next_date, (try next.stat(io)).mtime));
    const replaced = try testResponse(next, "GET", resume_headers);
    defer t.allocator.free(replaced);
    try t.expect(std.mem.indexOf(u8, replaced, "200 OK") != null);
    try t.expect(std.mem.endsWith(u8, replaced, "\r\n\r\nabcdefghij"));

    // Rewritten in place: same inode and size, one nanosecond apart.
    var other: std.Io.File.Stat = first;
    other.mtime.nanoseconds += 1;
    var other_buffer: [128]u8 = undefined;
    try t.expect(!std.mem.eql(u8, tag, entityTag(&other_buffer, other)));
    // A weak or duplicated validator proves nothing.
    for ([_][]const u8{ "W/", "" }, [_]bool{ false, true }) |prefix, twice| {
        const line = try std.fmt.allocPrint(t.allocator, "If-Range: {s}{s}\r\n", .{ prefix, tag });
        defer t.allocator.free(line);
        const wire = try std.fmt.allocPrint(t.allocator, "Range: bytes=4-\r\n{s}{s}", .{ line, if (twice) line else "" });
        defer t.allocator.free(wire);
        const whole = try testResponse(original, "GET", wire);
        defer t.allocator.free(whole);
        try t.expect(std.mem.indexOf(u8, whole, "200 OK") != null);
    }
}

test "file HTTP streams a complete file larger than 32 MiB from its held descriptor" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "large.bin", .{ .read = true });
    defer file.close(io);
    const size = 33 * 1024 * 1024 + 19;
    // Sparse fixture plus boundary markers: compare every byte in the response.
    try file.setLength(io, size);
    try file.writePositionalAll(io, "start", 0);
    try file.writePositionalAll(io, "end", size - 3);
    try tmp.dir.deleteFile(io, "large.bin");
    const response = try testResponse(file, "GET", "");
    defer t.allocator.free(response);
    const body_start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.MissingHeaders) + 4;
    const body = response[body_start..];
    try t.expectEqual(size, body.len);
    try t.expectEqualStrings("start", body[0..5]);
    try t.expectEqualStrings("end", body[size - 3 ..]);
    try t.expect(std.mem.allEqual(u8, body[5 .. size - 3], 0));
}
