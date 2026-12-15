//! OSC 7577 Program Resume observer for daemon-owned PTYs.
//! https://www.superlogical.com/rex/docs/build/program-resume
//! Authentication establishes token possession only. The session owner
//! decides whether the pid and user are eligible for persistence and restore.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const PREFIX = "\x1b]7577;";
const MAX_SEQUENCE_BYTES = 2048;
const MAX_ARGS = 64;
const WINDOW_SECONDS = 60;
const MAX_HISTORY = 64;
const MAX_PENDING = 16;

/// Generate a fresh token for each local PTY.
pub fn generateToken(io: std.Io) ![64]u8 {
    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

/// Caller owns this envp entry. Never log it or forward it to remote hosts.
pub fn formatEnv(allocator: Allocator, token: []const u8) ![:0]u8 {
    return allocator.printSentinel("OSC7577_TOKEN={s}", .{token}, 0);
}

pub const Record = struct {
    pid: u32,
    time: i64,
    argv: [][]u8,
    cwd: ?[]u8,

    pub fn deinit(self: *Record, allocator: Allocator) void {
        for (self.argv) |arg| allocator.free(arg);
        allocator.free(self.argv);
        if (self.cwd) |cwd| allocator.free(cwd);
        self.* = undefined;
    }

    /// Returns caller-owned JSON. The token and MAC are never persisted.
    pub fn serialize(self: Record, allocator: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{
            .v = 1,
            .pid = self.pid,
            .time = self.time,
            .argv = self.argv,
            .cwd = self.cwd,
        }, .{});
    }

    /// Validate stored data independently of the live report time window.
    pub fn deserialize(allocator: Allocator, bytes: []const u8) !Record {
        if (bytes.len > MAX_SEQUENCE_BYTES * 3) return error.InvalidRecord;
        const parsed = try std.json.parseFromSlice(struct {
            v: u8,
            pid: u32,
            time: i64,
            argv: []const []const u8,
            cwd: ?[]const u8 = null,
        }, allocator, bytes, .{});
        defer parsed.deinit();
        const value = parsed.value;
        if (value.v != 1 or value.pid == 0 or value.time <= 0) return error.InvalidRecord;
        return copyValidated(allocator, value.pid, value.time, value.argv, value.cwd);
    }

    /// Recheck a record decoded inside a larger persistence envelope.
    pub fn validate(self: Record) !void {
        if (self.pid == 0 or self.time <= 0) return error.InvalidRecord;
        try validateCommand(self.argv, self.cwd);
    }

    fn validateCommand(args: []const []const u8, cwd: ?[]const u8) !void {
        if (args.len == 0 or args.len > MAX_ARGS or !validCommand(args[0])) return error.InvalidRecord;
        var size: usize = 0;
        if (cwd) |path| {
            if (!absolute(path) or !validText(path)) return error.InvalidRecord;
            size += path.len;
        }
        for (args) |arg| {
            if (!validText(arg)) return error.InvalidRecord;
            size += arg.len;
        }
        if (size > MAX_SEQUENCE_BYTES) return error.InvalidRecord;
    }

    fn copyValidated(allocator: Allocator, pid: u32, time: i64, args: []const []const u8, cwd: ?[]const u8) !Record {
        try validateCommand(args, cwd);
        const argv = try allocator.alloc([]u8, args.len);
        errdefer allocator.free(argv);
        var copied: usize = 0;
        errdefer for (argv[0..copied]) |arg| allocator.free(arg);
        for (args) |arg| {
            argv[copied] = try allocator.dupe(u8, arg);
            copied += 1;
        }
        return .{ .pid = pid, .time = time, .argv = argv, .cwd = if (cwd) |path| try allocator.dupe(u8, path) else null };
    }
};

pub const Clear = struct { pid: u32, time: i64 };

pub const Report = union(enum) {
    record: Record,
    /// Also emitted on authenticated rejection. Remove only this pid's record.
    clear: Clear,

    pub fn deinit(self: *Report, allocator: Allocator) void {
        if (self.* == .record) self.record.deinit(allocator);
    }
};

const Seen = struct { pid: u32, time: i64, digest: [32]u8 };

/// One tracker per pane. Always feed the same initial environment token.
pub const Tracker = struct {
    matched: usize = 0,
    body: [MAX_SEQUENCE_BYTES - PREFIX.len - 1]u8 = undefined,
    len: usize = 0,
    escaped: bool = false,
    history: std.ArrayList(Seen) = .empty,
    pending: std.ArrayList(Report) = .empty,

    pub fn deinit(self: *Tracker, allocator: Allocator) void {
        for (self.pending.items) |*report| report.deinit(allocator);
        self.pending.deinit(allocator);
        self.history.deinit(allocator);
        self.* = .{};
    }

    /// Observe unchanged PTY output. now is Unix time in seconds.
    pub fn feed(self: *Tracker, allocator: Allocator, bytes: []const u8, token: []const u8, now: i64) void {
        for (bytes) |byte| {
            if (self.matched < PREFIX.len) {
                self.matched = if (byte == PREFIX[self.matched]) self.matched + 1 else @intFromBool(byte == 0x1b);
                continue;
            }
            if (self.escaped or byte == 7) {
                const st = self.escaped and byte == '\\';
                if ((!self.escaped or st) and (!st or self.len < self.body.len)) {
                    self.accept(allocator, token, now) catch {};
                }
                // A non-ST escape can itself start a fresh OSC.
                self.matched = if (self.escaped and byte == ']') 2 else @intFromBool(byte == 0x1b);
                self.escaped = false;
                self.len = 0;
            } else if (byte == 0x1b) {
                self.escaped = true;
            } else if (byte == 0x18 or byte == 0x1a or self.len == self.body.len) {
                self.matched = 0;
                self.len = 0;
            } else {
                self.body[self.len] = byte;
                self.len += 1;
            }
        }
    }

    /// Transfer the oldest pending update to the caller. Drain after each feed.
    pub fn takeReport(self: *Tracker) ?Report {
        if (self.pending.items.len == 0) return null;
        return self.pending.orderedRemove(0);
    }

    fn accept(self: *Tracker, allocator: Allocator, token: []const u8, now: i64) !void {
        const body = self.body[0..self.len];
        const suffix = ":mac=";
        if (body.len <= suffix.len + 64 or token.len < 22 or token.len > 64) return;
        for (token) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return;
        const raw = body[0 .. body.len - suffix.len - 64];
        if (!std.mem.startsWith(u8, body[raw.len..], suffix)) return;
        var hash = Sha256.init(.{});
        hash.update(raw);
        hash.update(":");
        hash.update(token);
        const digest = hash.finalResult();
        const expected = std.fmt.bytesToHex(digest, .lower);
        if (!std.crypto.timing_safe.eql([64]u8, expected, body[body.len - 64 ..][0..64].*)) return;

        const time = uniqueNumber(i64, raw, "time=") orelse return;
        if (time < now -| WINDOW_SECONDS or time > now +| WINDOW_SECONDS) return;
        const pid = uniqueNumber(u32, raw, "pid=") orelse return;

        // Distinct changes (including clear) can arrive in the same second.
        // Keep every current-second digest, even after draining the queue.
        for (self.history.items) |seen| {
            if (seen.pid != pid) continue;
            if (time < seen.time or (time == seen.time and std.mem.eql(u8, &digest, &seen.digest))) return;
        }
        // Finish all fallible work before retiring any replay protection.
        try self.history.ensureUnusedCapacity(allocator, 1);
        try self.pending.ensureUnusedCapacity(allocator, 1);
        const owner: Clear = .{ .pid = pid, .time = time };
        var report = parse(allocator, raw, owner) catch |err| switch (err) {
            error.InvalidRecord => Report{ .clear = owner },
            error.OutOfMemory => return err,
        };
        var i: usize = 0;
        while (i < self.history.items.len) {
            const seen = self.history.items[i];
            if (seen.time < now -| WINDOW_SECONDS or (seen.pid == pid and seen.time < time)) {
                _ = self.history.swapRemove(i);
            } else i += 1;
        }
        if (self.history.items.len == MAX_HISTORY) {
            report.deinit(allocator);
            return;
        }
        if (self.pending.items.len == MAX_PENDING) {
            var oldest = self.pending.orderedRemove(0);
            oldest.deinit(allocator);
        }
        self.pending.appendAssumeCapacity(report);
        self.history.appendAssumeCapacity(.{ .pid = pid, .time = time, .digest = digest });
    }
};

fn uniqueNumber(comptime T: type, raw: []const u8, prefix: []const u8) ?T {
    var result: ?T = null;
    var pairs = std.mem.splitScalar(u8, raw, ':');
    while (pairs.next()) |pair| {
        if (!std.mem.startsWith(u8, pair, prefix)) continue;
        const digits = pair[prefix.len..];
        if (result != null or digits.len == 0 or digits[0] == '0') return null;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        result = std.fmt.parseInt(T, digits, 10) catch return null;
    }
    return result;
}

const Key = enum { pid, time, argv, cwd, clear, need, mac };

fn parse(allocator: Allocator, raw: []const u8, owner: Clear) !Report {
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    defer keys.deinit(allocator);
    var argv: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var clear = false;
    var pairs = std.mem.splitScalar(u8, raw, ':');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidRecord;
        const name = pair[0..eq];
        const value = pair[eq + 1 ..];
        if (name.len == 0) return error.InvalidRecord;
        for (name) |c| if (!std.ascii.isLower(c)) return error.InvalidRecord;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_.,+/=-", c) == null) return error.InvalidRecord;
        if ((try keys.getOrPut(allocator, name)).found_existing) return error.InvalidRecord;
        switch (std.meta.stringToEnum(Key, name) orelse continue) {
            .pid, .time => {},
            .mac => return error.InvalidRecord,
            .argv => argv = value,
            .cwd => cwd = value,
            .clear => {
                if (!std.mem.eql(u8, value, "1")) return error.InvalidRecord;
                clear = true;
            },
            .need => {
                var required = std.mem.splitScalar(u8, value, ',');
                while (required.next()) |key| {
                    _ = std.meta.stringToEnum(Key, key) orelse return error.InvalidRecord;
                }
            },
        }
    }
    if (clear == (argv != null)) return error.InvalidRecord;
    var scratch: [MAX_SEQUENCE_BYTES]u8 = undefined;
    var remaining: []u8 = &scratch;
    const path = if (cwd) |encoded| try decode(encoded, &remaining) else null;
    if (clear) {
        if (path) |p| if (!absolute(p) or !validText(p)) return error.InvalidRecord;
        return .{ .clear = owner };
    }
    var args: [MAX_ARGS][]const u8 = undefined;
    var count: usize = 0;
    var elements = std.mem.splitScalar(u8, argv.?, ',');
    while (elements.next()) |element| {
        if (count == MAX_ARGS) return error.InvalidRecord;
        args[count] = try decode(element, &remaining);
        count += 1;
    }
    return .{ .record = try Record.copyValidated(allocator, owner.pid, owner.time, args[0..count], path) };
}

fn decode(encoded: []const u8, remaining: *[]u8) ![]const u8 {
    const data = std.mem.trimEnd(u8, encoded, "=");
    if (encoded.len != data.len and (encoded.len % 4 != 0 or encoded.len - data.len > 2)) return error.InvalidRecord;
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(data) catch return error.InvalidRecord;
    if (size > remaining.len) return error.InvalidRecord;
    const result = remaining.*[0..size];
    decoder.decode(result, data) catch return error.InvalidRecord;
    remaining.* = remaining.*[size..];
    return result;
}

fn validText(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

fn drive(path: []const u8) bool {
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

fn absolute(path: []const u8) bool {
    if (builtin.target.os.tag != .windows) return std.fs.path.isAbsolutePosix(path);
    if (drive(path)) return path.len >= 3 and (path[2] == '/' or path[2] == '\\');
    if (!std.mem.startsWith(u8, path, "\\\\")) return false;
    var parts = std.mem.splitAny(u8, path[2..], "/\\");
    const server = parts.next().?;
    return server.len != 0 and !std.mem.eql(u8, server, "?") and !std.mem.eql(u8, server, ".") and (parts.next() orelse return false).len != 0;
}

fn validCommand(cmd: []const u8) bool {
    if (cmd.len == 0) return false;
    return absolute(cmd) or (cmd[0] != '-' and !drive(cmd) and std.mem.indexOfAny(u8, cmd, "/\\") == null);
}

const testing = std.testing;
const alloc = testing.allocator;
const TOKEN = "dummy-token-replace-me";

test "program_resume captured Codex 0.177.3 report with disposable probe token" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const token = "aNZNON7m9xMtJzrAnJ3qz4ankuBXHtqB";
    const sequence = "\x1b]7577;pid=1830881:time=1797352866:argv=L2hvbWUvdm9sdC8uY29kZXgvcGFja2FnZXMvc3RhbmRhbG9uZS9yZWxlYXNlcy8wLjE3Ny4zLXg4Nl82NC11bmtub3duLWxpbnV4LW11c2wvYmluL2NvZGV4,cmVzdW1l,MDFhMjdhOTQtMzk5Mi03OTgzLWEwMDUtNjM3ZDk5YzkxNDBl:cwd=L2hvbWUvdm9sdC9kZXZlbG9wbWVudC92ZXJkZV93b3Jrc3BhY2UvdmVyZGUvdG1wL29zYzc1NzctcHJvYmUvcHJvamVjdA==:mac=afb872631b86f1d0cad9782af0c035058182b583d323ed570eeba2acc2068db7\x1b\\";
    var tracker: Tracker = .{};
    defer tracker.deinit(alloc);
    for (sequence) |byte| tracker.feed(alloc, &.{byte}, token, 1797352866);
    var report = tracker.takeReport() orelse return error.MissingReport;
    defer report.deinit(alloc);
    try testing.expect(report == .record);
    try testing.expectEqual(1830881, report.record.pid);
    try testing.expectEqualStrings("resume", report.record.argv[1]);
    try testing.expect(std.mem.endsWith(u8, report.record.cwd.?, "/project"));
    const json = try report.record.serialize(alloc);
    defer alloc.free(json);
    var restored = try Record.deserialize(alloc, json);
    defer restored.deinit(alloc);
    try testing.expectEqualDeep(report.record, restored);
}

fn signed(buf: []u8, raw: []const u8, end: []const u8) ![]u8 {
    var hash = Sha256.init(.{});
    hash.update(raw);
    hash.update(":" ++ TOKEN);
    return std.fmt.bufPrint(buf, PREFIX ++ "{s}:mac={s}{s}", .{ raw, std.fmt.bytesToHex(hash.finalResult(), .lower), end });
}

const SAMPLE = "time=100:argv=Y21k,,YQ==,Yg:pid=7:extra=._-+=/:need=argv,cwd";
const CLEAR = "pid=7:time=100:clear=1";

test "program_resume split at every byte, unknown extensions, empty arguments and clear" {
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "\x07", "\x1b\\" }) |end| {
        const sequence = try signed(&buf, SAMPLE, end);
        for (0..sequence.len + 1) |i| {
            var tracker: Tracker = .{};
            defer tracker.deinit(alloc);
            tracker.feed(alloc, "text\x1b]0;title\x07\x1b]7577;?\x07\x1b]7577;broken", TOKEN, 100);
            tracker.feed(alloc, sequence[0..i], TOKEN, 100);
            tracker.feed(alloc, sequence[i..], TOKEN, 100);
            tracker.feed(alloc, "plain\x1b[0m" ++ PREFIX ++ CLEAR ++ ":mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x07", TOKEN, 100);
            var other: [256]u8 = undefined;
            tracker.feed(alloc, try signed(&other, CLEAR, end), TOKEN, 100);
            var report = tracker.takeReport() orelse return error.MissingReport;
            defer report.deinit(alloc);
            try testing.expect(report == .record);
            try testing.expect(report.record.cwd == null);
            try testing.expectEqual(4, report.record.argv.len);
            for (report.record.argv, [_][]const u8{ "cmd", "", "a", "b" }) |arg, want| try testing.expectEqualStrings(want, arg);
            try testing.expectEqualDeep(Report{ .clear = .{ .pid = 7, .time = 100 } }, tracker.takeReport().?);
            try testing.expect(tracker.takeReport() == null);
        }
    }
}

test "program_resume MAC, freshness, replay and per-pid ordering" {
    var tracker: Tracker = .{};
    defer tracker.deinit(alloc);
    var buf: [512]u8 = undefined;
    const sequence = try signed(&buf, SAMPLE, "\x07");
    tracker.feed(alloc, sequence, "wrong-token-replace-me", 100);
    tracker.feed(alloc, sequence, TOKEN, 39);
    tracker.feed(alloc, sequence, TOKEN, 161);
    sequence[sequence.len - 2] = 'F';
    tracker.feed(alloc, sequence, TOKEN, 100);
    for ([_][]const u8{
        "pid=7:time=0:clear=1",                    "time=0100:pid=7:clear=1",         "time=100:time=100:pid=7:clear=1",
        "pid=7:pid=8:time=100:clear=1",            "pid=07:time=100:clear=1",         "pid=+7:time=100:clear=1",
        "pid=7:time=99999999999999999999:clear=1", "pid=4294967296:time=100:clear=1",
    }) |raw| tracker.feed(alloc, try signed(&buf, raw, "\x07"), TOKEN, 100);
    try testing.expect(tracker.takeReport() == null);
    tracker.feed(alloc, try signed(&buf, SAMPLE, "\x07"), TOKEN, 40);
    var first = tracker.takeReport().?;
    defer first.deinit(alloc);
    try testing.expect(first == .record);
    tracker.feed(alloc, try signed(&buf, CLEAR, "\x07"), TOKEN, 160);
    tracker.feed(alloc, try signed(&buf, SAMPLE, "\x1b\\"), TOKEN, 100);
    tracker.feed(alloc, try signed(&buf, CLEAR, "\x07"), TOKEN, 100);
    tracker.feed(alloc, try signed(&buf, "pid=7:time=99:clear=1", "\x07"), TOKEN, 100);
    tracker.feed(alloc, try signed(&buf, "pid=8:time=99:clear=1", "\x07"), TOKEN, 100);
    try testing.expectEqual(7, tracker.takeReport().?.clear.pid);
    try testing.expectEqual(8, tracker.takeReport().?.clear.pid);
    try testing.expect(tracker.takeReport() == null);
}

test "program_resume authenticated malformed updates invalidate the owner's record" {
    for ([_][]const u8{
        "argv=",              "argv=,YQ",    "argv=YQ=",      "argv=YQ===",  "argv=Y==Q",       "argv=Y_",          "argv=A",
        "argv=/w==",          "argv=AA==",   "argv=YQ,Cg",    "argv=YQ,fw",  "argv=YQ,woA",     "argv=YQ:cwd=LwA=", "argv=YQ:cwd=Lg==",
        "argv=YQ:cwd=",       "argv=Li94",   "argv=LXg=",     "argv=Qzp4",   "argv=YQ:argv=Yg", "argv=YQ:x=:x=",    "argv=YQ:need=xyz",
        "argv=YQ:need=argv,", "argv=YQ:bad", "argv=YQ:mac=a", "argv=YQ:X=v", "argv=YQ:x=!",     "argv=YQ:",         "argv=YQ:clear=1",
        "clear=0",            "need=argv",
    }) |fields| {
        var tracker: Tracker = .{};
        defer tracker.deinit(alloc);
        var raw: [256]u8 = undefined;
        var buf: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&raw, "pid=7:time=100:{s}", .{fields});
        tracker.feed(alloc, try signed(&buf, body, "\x07"), TOKEN, 100);
        var report = tracker.takeReport() orelse return error.MissingReport;
        defer report.deinit(alloc);
        try testing.expect(report == .clear and report.clear.pid == 7);
    }
}

test "program_resume exact sequence and argv limits, overflow recovery" {
    var tracker: Tracker = .{};
    defer tracker.deinit(alloc);
    var buf: [MAX_SEQUENCE_BYTES + 16]u8 = undefined;
    var raw: [MAX_SEQUENCE_BYTES]u8 = @splat('a');
    const start = "pid=7:time=100:argv=YQ:x=";
    @memcpy(raw[0..start.len], start);
    const max = MAX_SEQUENCE_BYTES - PREFIX.len - ":mac=".len - 64 - 1;
    tracker.feed(alloc, try signed(&buf, raw[0..max], "\x1b\\"), TOKEN, 100);
    tracker.feed(alloc, try signed(&buf, raw[0 .. max + 1], "\x07"), TOKEN, 100);
    try testing.expect(tracker.takeReport() == null);
    tracker.feed(alloc, try signed(&buf, raw[0..max], "\x07"), TOKEN, 100);
    var report = tracker.takeReport().?;
    defer report.deinit(alloc);
    try testing.expect(report == .record);

    const args = "pid=7:time=101:argv=YQ";
    @memcpy(raw[0..args.len], args);
    @memset(raw[args.len..], ',');
    tracker.feed(alloc, try signed(&buf, raw[0 .. args.len + 63], "\x07"), TOKEN, 101);
    tracker.feed(alloc, try signed(&buf, raw[0 .. args.len + 64], "\x07"), TOKEN, 101);
    var full = tracker.takeReport().?;
    defer full.deinit(alloc);
    try testing.expectEqual(64, full.record.argv.len);
    try testing.expect(tracker.takeReport().? == .clear);
}

test "program_resume bounded backlog and history under bursts" {
    var tracker: Tracker = .{};
    defer tracker.deinit(alloc);
    var buf: [256]u8 = undefined;
    var raw: [128]u8 = undefined;
    for (1..MAX_HISTORY + 2) |pid| {
        const body = try std.fmt.bufPrint(&raw, "pid={d}:time=100:argv=YQ", .{pid});
        tracker.feed(alloc, try signed(&buf, body, "\x07"), TOKEN, 100);
    }
    try testing.expectEqual(MAX_HISTORY, tracker.history.items.len);
    try testing.expectEqual(MAX_PENDING, tracker.pending.items.len);
    while (tracker.takeReport()) |value| {
        var report = value;
        report.deinit(alloc);
    }
    tracker.feed(alloc, try signed(&buf, "pid=99:time=161:clear=1", "\x07"), TOKEN, 161);
    try testing.expectEqual(99, tracker.takeReport().?.clear.pid);
}

test "program_resume token and persisted validation" {
    const token = try generateToken(testing.io);
    const entry = try formatEnv(alloc, &token);
    defer alloc.free(entry);
    try testing.expect(std.mem.startsWith(u8, entry, "OSC7577_TOKEN="));
    try testing.expect(std.mem.endsWith(u8, entry, &token));
    for ([_][]const u8{
        \\{"v":2,"pid":1,"time":1,"argv":["cmd"]}
        ,
        \\{"v":1,"pid":1,"time":1,"argv":["cmd","\u0000"]}
        ,
        \\{"v":1,"pid":1,"time":1,"argv":["./cmd"]}
        ,
        \\{"v":1,"pid":1,"time":1,"argv":[]}
        ,
        \\{"v":1,"pid":1,"time":1,"argv":["cmd"],"cwd":"."}
        ,
    }) |json| try testing.expectError(error.InvalidRecord, Record.deserialize(alloc, json));
}

test "program_resume captured clear and rejection are distinct during validation" {
    const token = "rCON2TcaGT_y6VzEPLVtVjcqWSS8JU3C";
    const sequence = "\x1b]7577;pid=1834553:time=1797352932:clear=1:mac=6f3e393e37bb2743224b54851b8028ffe1aa3e494e70118ac0e1efcbcf7ed9c4\x1b\\";
    const owner: Clear = .{ .pid = 1834553, .time = 1797352932 };
    const raw = sequence[PREFIX.len .. sequence.len - 2 - 64 - ":mac=".len];
    try testing.expectEqualDeep(Report{ .clear = owner }, try parse(alloc, raw, owner));
    try testing.expectError(error.InvalidRecord, parse(alloc, "clear=0", owner));
    var tracker: Tracker = .{};
    defer tracker.deinit(alloc);
    tracker.feed(alloc, sequence, token, owner.time);
    try testing.expectEqualDeep(Report{ .clear = owner }, tracker.takeReport().?);
}
