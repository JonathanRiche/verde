//! Resumable downloads against a scripted platform: every rule of docs/core-api.md §13.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const downloads = @import("downloads.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"files","label":"Files","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const RUNTIME = "0123456789abcdef0123456789abcdef";
const PATH = "/home/u/a b.apk";
const MB: i64 = 1024 * 1024;
const TOTAL = 94 * MB;
const ETAG = "\"v1\"";
const DATE = "Thu, 24 Dec 2026 10:00:00 GMT";
const H = struct { name: []const u8, value: []const u8 };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1,
    wall: i64 = 1790363191000,

    fn init() !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.network_id = "wifi";
        tx.state.auth_state = "paired";
        tx.state.auth.pin = .{ .origin = "https://host.example", .wss_url = "wss://host.example/ws", .spki_sha256 = "fixture-pin", .runtime_id = RUNTIME, .instance_id = RUNTIME };
        tx.state.auth.credential = .{ .runtime_id = RUNTIME, .device_id = "fixture", .device_credential = "fixture", .scopes = &.{"repository:read"} };
        try rpc.attachBearer(&tx, "token-1", RUNTIME, "fixture-pin");
        tx.state.rpc.phase = .ready;
        const output = try tx.commit(&host, std.testing.allocator);
        std.testing.allocator.free(output);
        return .{ .arena = .init(std.testing.allocator), .host = host };
    }
    fn deinit(f: *Fixture) void {
        f.host.deinit();
        f.arena.deinit();
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !V {
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        f.now += 1;
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = f.wall + f.now });
        return h.parse(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()));
    }
    fn act(f: *Fixture, tag: []const u8, id: []const u8) !V {
        defer f.serial += 1;
        return f.event(tag, .{ .intent_id = try std.fmt.allocPrint(f.a(), "i-{d}", .{f.serial}), .download_id = id });
    }
    fn startWith(f: *Fixture, id: []const u8, path: []const u8, transport: []const u8, saved: ?downloads.Resume) !V {
        defer f.serial += 1;
        return f.event("download_start", .{ .intent_id = try std.fmt.allocPrint(f.a(), "i-{d}", .{f.serial}), .download_id = id, .path = path, .transport = transport, .@"resume" = saved });
    }
    fn start(f: *Fixture, id: []const u8) !V {
        return (try only(try f.startWith(id, PATH, "app", null), "download_fetch"));
    }
    fn respond(f: *Fixture, fetch: V, status: u16, headers: []const H) !V {
        return f.event("download_response", .{ .effect_id = str(fetch, "effect_id"), .status = status, .headers = headers });
    }
    /// A complete 200 answer accepted by the core.
    fn ok(f: *Fixture, fetch: V) !void {
        const write = try only(try f.respond(fetch, 200, &.{ .{ .name = "Content-Length", .value = "98566144" }, .{ .name = "ETag", .value = ETAG }, .{ .name = "Last-Modified", .value = DATE } }), "download_write");
        try expectEqual(0, int(write, "offset"));
        try expectEqual(TOTAL, int(write, "total"));
    }
    fn partial(f: *Fixture, fetch: V, from: i64, total: i64, etag: []const u8) !V {
        const range = try std.fmt.allocPrint(f.a(), "bytes {d}-{d}/{d}", .{ from, total - 1, total });
        return f.respond(fetch, 206, &.{ .{ .name = "content-range", .value = range }, .{ .name = "etag", .value = etag } });
    }
    fn progress(f: *Fixture, fetch: V, position: i64) !V {
        f.now += downloads.PROGRESS_INTERVAL_MS;
        return f.event("download_progress", .{ .effect_id = str(fetch, "effect_id"), .position = position });
    }
    fn done(f: *Fixture, fetch: V, position: i64, failure: ?[]const u8) !V {
        return f.event("download_done", .{
            .effect_id = str(fetch, "effect_id"),
            .position = position,
            .@"error" = if (failure) |kind| @as(?struct { kind: []const u8, code: []const u8 }, .{ .kind = kind, .code = if (std.mem.eql(u8, kind, "resource")) "unavailable" else "unknown" }) else null,
        });
    }
    /// Fires the armed retry timer once its delay has passed.
    fn fire(f: *Fixture) !V {
        for (f.host.state.pending) |p| if (p.kind == .timer and h.eq(p.purpose, "download_retry")) {
            f.now = p.deadline;
            return f.event("timer_fired", .{ .timer_id = p.id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{p.generation}) });
        };
        return error.NoRetryTimer;
    }
    /// The auth engine attached a new bearer after a refresh or a reconnect.
    fn connect(f: *Fixture, token: []const u8) !V {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        try rpc.attachBearer(&tx, token, RUNTIME, "fixture-pin");
        tx.state.rpc.phase = .ready;
        try downloads.pump(&tx);
        return h.parse(f.a(), try tx.commit(&f.host, f.a()));
    }
    fn view(f: *Fixture, id: []const u8) !downloads.Download {
        const envelope = try h.parse(f.a(), try f.host.query("downloads", f.a()));
        const data = try h.decode(downloads.View, f.a(), envelope.object.get("data").?);
        for (data.items) |item| if (h.eq(item.download_id, id)) return item;
        return error.NoDownload;
    }
};

fn str(v: V, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}
fn int(v: V, key: []const u8) i64 {
    return v.object.get(key).?.integer;
}
fn count(batch: V, tag: []const u8) usize {
    var n: usize = 0;
    for (batch.object.get("effects").?.array.items) |e| n += @intFromBool(h.eq(str(e, "type"), tag));
    return n;
}
fn only(batch: V, tag: []const u8) !V {
    try expectEqual(1, count(batch, tag));
    for (batch.object.get("effects").?.array.items) |e| if (h.eq(str(e, "type"), tag)) return e;
    unreachable;
}
fn header(fetch: V, name: []const u8) ?[]const u8 {
    for (fetch.object.get("headers").?.array.items) |item| if (h.eq(str(item, "name"), name)) return str(item, "value");
    return null;
}

test "a download streams, reports progress alone and finishes only at its full size" {
    var f = try Fixture.init();
    defer f.deinit();
    const fetch = try f.start("d1");
    try eql("https://host.example/api/file?download=1&path=/home/u/a%20b.apk", str(fetch, "url"));
    try eql("Bearer token-1", header(fetch, "Authorization").?);
    try eql("identity", header(fetch, "Accept-Encoding").?);
    try expect(header(fetch, "Range") == null and header(fetch, "If-Range") == null);
    try eql("fixture-pin", str(fetch.object.get("tls").?, "spki_sha256"));
    // No total time limit, only one for silence.
    try expectEqual(30_000, int(fetch, "idle_timeout_ms"));
    try expect(fetch.object.get("timeout_ms") == null);
    try expectEqual(.waiting, (try f.view("d1")).state);
    try f.ok(fetch);

    const moved = try f.progress(fetch, 5 * MB);
    // Nothing but `downloads`: the chats and workspaces are not read again.
    const changed = try only(moved, "state_changed");
    try expectEqual(1, moved.object.get("effects").?.array.items.len);
    try expectEqual(1, changed.object.get("scopes").?.array.items.len);
    try eql("downloads", changed.object.get("scopes").?.array.items[0].string);
    // A platform that reports too often is not passed on, but its bytes count.
    try expectEqual(0, count(try f.event("download_progress", .{ .effect_id = str(fetch, "effect_id"), .position = 6 * MB }), "state_changed"));
    const now = try f.view("d1");
    try expectEqual(.downloading, now.state);
    try expectEqual(6 * MB, now.received);
    try expectEqual(TOTAL, now.total.?);
    try eql(PATH, now.path);

    // A short body that ends cleanly is not a finished file.
    _ = try f.done(fetch, 7 * MB, null);
    try expectEqual(.reconnecting, (try f.view("d1")).state);
    const again = try only(try f.fire(), "download_fetch");
    try eql("bytes=7340032-", header(again, "Range").?);
    try eql(ETAG, header(again, "If-Range").?);
    try expectEqual(7 * MB, int(again, "offset"));
    const write = try only(try f.partial(again, 7 * MB, TOTAL, ETAG), "download_write");
    try expectEqual(7 * MB, int(write, "offset"));
    try expect(write.object.get("truncate").?.bool);
    _ = try f.done(again, TOTAL, null);
    try expectEqual(.finished, (try f.view("d1")).state);
    // The platform took the file: its record and private copy go.
    try eql("d1", str(try only(try f.act("download_dismiss", "d1"), "download_delete"), "download_id"));
    try std.testing.expectError(error.NoDownload, f.view("d1"));
}

test "the last byte counts even when the connection then breaks, and an empty file finishes" {
    var f = try Fixture.init();
    defer f.deinit();
    const fetch = try f.start("d1");
    try f.ok(fetch);
    _ = try f.done(fetch, TOTAL, "network");
    try expectEqual(.finished, (try f.view("d1")).state);
    const empty = try f.start("d2");
    _ = try only(try f.respond(empty, 200, &.{.{ .name = "content-length", .value = "0" }}), "download_write");
    _ = try f.done(empty, 0, null);
    try expectEqual(.finished, (try f.view("d2")).state);
}

test "bytes of two versions are never joined" {
    const Answer = struct { status: u16, headers: []const H, write: bool };
    for ([_]Answer{
        // The file changed: the whole new version, from zero.
        .{ .status = 200, .headers = &.{ .{ .name = "content-length", .value = "2000000" }, .{ .name = "etag", .value = "\"v2\"" } }, .write = true },
        // A 206 that is not exactly the rest of this version is refused.
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048576-98566143/98566144" }, .{ .name = "etag", .value = "\"v2\"" } }, .write = false },
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048576-1999999/2000000" }, .{ .name = "etag", .value = ETAG } }, .write = false },
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048570-98566143/98566144" }, .{ .name = "etag", .value = ETAG } }, .write = false },
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048576-2000000/98566144" }, .{ .name = "etag", .value = ETAG } }, .write = false },
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048576-98566143/98566144" }, .{ .name = "last-modified", .value = DATE } }, .write = false },
        .{ .status = 206, .headers = &.{ .{ .name = "content-range", .value = "bytes 1048576-98566143/98566144" }, .{ .name = "etag", .value = ETAG }, .{ .name = "etag", .value = "\"v2\"" } }, .write = false },
        .{ .status = 206, .headers = &.{.{ .name = "etag", .value = ETAG }}, .write = false },
        .{ .status = 416, .headers = &.{ .{ .name = "content-range", .value = "bytes */500" }, .{ .name = "etag", .value = ETAG } }, .write = false },
    }) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        const first = try f.start("d1");
        try f.ok(first);
        _ = try f.done(first, MB, "network");
        const second = try only(try f.fire(), "download_fetch");
        try expectEqual(MB, int(second, "offset"));
        const answer = try f.respond(second, case.status, case.headers);
        if (case.write) {
            const write = try only(answer, "download_write");
            try expectEqual(0, int(write, "offset"));
            try expect(write.object.get("truncate").?.bool);
            try eql("\"v2\"", str(write, "validator"));
            try expectEqual(0, (try f.view("d1")).received);
            _ = try f.done(second, 2000000, null);
            try expectEqual(.finished, (try f.view("d1")).state);
            continue;
        }
        try expectEqual(0, count(answer, "download_write"));
        try eql(str(second, "effect_id"), str(try only(answer, "download_stop"), "request_id"));
        // The next attempt waits for the platform to let go of the file, then starts over.
        try expectEqual(0, count(answer, "download_fetch"));
        const third = try only(try f.done(second, MB, "cancelled"), "download_fetch");
        try expectEqual(0, int(third, "offset"));
        try expect(header(third, "Range") == null and header(third, "If-Range") == null);
    }
}

test "a file that keeps changing ends the download instead of looping" {
    var f = try Fixture.init();
    defer f.deinit();
    var fetch = try f.start("d1");
    try f.ok(fetch);
    _ = try f.done(fetch, 10 * MB, "network");
    fetch = try only(try f.fire(), "download_fetch");
    for (0..downloads.MAX_RESTARTS) |i| {
        const tag = try std.fmt.allocPrint(f.a(), "\"n{d}\"", .{i});
        _ = try only(try f.respond(fetch, 200, &.{ .{ .name = "content-length", .value = "98566144" }, .{ .name = "etag", .value = tag } }), "download_write");
        _ = try f.done(fetch, 10 * MB, "network");
        fetch = try only(try f.fire(), "download_fetch");
    }
    _ = try f.respond(fetch, 200, &.{ .{ .name = "content-length", .value = "98566144" }, .{ .name = "etag", .value = "\"last\"" } });
    _ = try f.done(fetch, 10 * MB, "cancelled");
    const failed = try f.view("d1");
    try expectEqual(.failed, failed.state);
    try eql("file_changed", failed.@"error".?.code);
}

test "older hosts resume by Last-Modified and a complete partial needs no bytes" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.start("d1");
    const write = try only(try f.respond(first, 200, &.{ .{ .name = "content-length", .value = "1000000" }, .{ .name = "last-modified", .value = DATE }, .{ .name = "etag", .value = "W/\"weak\"" } }), "download_write");
    try eql(DATE, str(write, "validator"));
    _ = try f.done(first, 400000, "timeout");
    const second = try only(try f.fire(), "download_fetch");
    try eql(DATE, header(second, "If-Range").?);
    _ = try only(try f.respond(second, 206, &.{ .{ .name = "content-range", .value = "bytes 400000-999999/1000000" }, .{ .name = "last-modified", .value = DATE }, .{ .name = "etag", .value = "\"new-gateway\"" } }), "download_write");
    _ = try f.done(second, 1000000, null);
    try expectEqual(.finished, (try f.view("d1")).state);

    // Saved from an earlier process with every byte present: finished without a request.
    const whole = try f.startWith("d2", PATH, "app", .{ .received = 1000000, .total = 1000000, .validator = DATE });
    try expectEqual(0, count(whole, "download_fetch"));
    try expectEqual(.finished, (try f.view("d2")).state);

    // 416 for exactly the saved size and version means the same.
    const rest = try only(try f.startWith("d3", PATH, "app", .{ .received = 999, .total = 1000, .validator = DATE }), "download_fetch");
    const range: []const H = &.{ .{ .name = "content-range", .value = "bytes */1000" }, .{ .name = "last-modified", .value = DATE } };
    _ = try f.respond(rest, 416, range);
    const over = try only(try f.done(rest, 999, "cancelled"), "download_fetch");
    try expectEqual(0, int(over, "offset"));

    // Without a validator nothing can be joined, so the saved bytes are not used.
    const blind = try only(try f.startWith("d4", PATH, "app", .{ .received = 999, .total = 1000 }), "download_fetch");
    try expectEqual(0, int(blind, "offset"));
}

test "bytes written without permission are discarded" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.start("d1");
    try f.ok(first);
    _ = try f.done(first, MB, "network");
    const second = try only(try f.fire(), "download_fetch");
    _ = try f.done(second, 3 * MB, "network");
    try expectEqual(0, (try f.view("d1")).received);
    const third = try only(try f.fire(), "download_fetch");
    try expectEqual(0, int(third, "offset"));
}

test "retries back off, stop after a few without progress, and real progress resets them" {
    var f = try Fixture.init();
    defer f.deinit();
    var fetch = try f.start("d1");
    try f.ok(fetch);
    var position = MB;
    _ = try f.done(fetch, position, "network");
    // Every attempt that really adds bytes earns a full new budget.
    for (0..downloads.MAX_RETRIES * 2) |_| {
        fetch = try only(try f.fire(), "download_fetch");
        _ = try f.partial(fetch, position, TOTAL, ETAG);
        position += downloads.REAL_PROGRESS;
        _ = try f.done(fetch, position, "timeout");
        try expectEqual(.reconnecting, (try f.view("d1")).state);
    }
    // A trickle does not.
    var last: i64 = 0;
    for (0..downloads.MAX_RETRIES - 1) |_| {
        const before = f.now;
        fetch = try only(try f.fire(), "download_fetch");
        try expect(f.now - before >= last);
        last = @divFloor(f.now - before, 2);
        _ = try f.partial(fetch, position, TOTAL, ETAG);
        position += 10;
        _ = try f.done(fetch, position, "timeout");
    }
    fetch = try only(try f.fire(), "download_fetch");
    _ = try f.partial(fetch, position, TOTAL, ETAG);
    const gave_up = try f.done(fetch, position, "timeout");
    try expectEqual(0, count(gave_up, "download_delete"));
    const failed = try f.view("d1");
    try expectEqual(.failed, failed.state);
    try eql("timeout", failed.@"error".?.code);
    try expect(failed.@"error".?.retryable and failed.can_resume);
    // Retry goes on from the partial file with a new budget.
    const retry = try only(try f.act("download_retry", "d1"), "download_fetch");
    try expectEqual(position, int(retry, "offset"));
    _ = try f.partial(retry, position, TOTAL, ETAG);
    _ = try f.done(retry, position, "network");
    try expectEqual(.reconnecting, (try f.view("d1")).state);
}

test "dropped connections re-check the host once and wait for it" {
    var f = try Fixture.init();
    defer f.deinit();
    var fetch = try f.start("d1");
    try f.ok(fetch);
    _ = try f.done(fetch, 5 * MB, "network");
    fetch = try only(try f.fire(), "download_fetch");
    _ = try f.done(fetch, 5 * MB, "network");
    fetch = try only(try f.fire(), "download_fetch");
    _ = try f.done(fetch, 5 * MB, "network");
    try expect(f.host.state.rpc.bearer == null);
    const waiting = try f.view("d1");
    try expectEqual(.reconnecting, waiting.state);
    try expectEqual(.host, waiting.waiting_for.?);
    fetch = try only(try f.connect("token-2"), "download_fetch");
    try expectEqual(5 * MB, int(fetch, "offset"));
    for (0..downloads.MAX_RETRIES) |_| {
        _ = try f.done(fetch, 5 * MB, "network");
        fetch = try only(try f.fire(), "download_fetch");
    }
    _ = try f.done(fetch, 5 * MB, "network");
    try eql("connection_lost", (try f.view("d1")).@"error".?.code);
}

test "a stream outlives a lost transport; a changed network resumes it without spending retries" {
    var f = try Fixture.init();
    defer f.deinit();
    var fetch = try f.start("d1");
    try f.ok(fetch);
    // A failed liveness check or reconnect replaces the transport under a running stream.
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        h_auth.suspendSession(&tx);
        try tx.invalidateTransport();
        try downloads.pump(&tx);
        tx.changed = true;
        const batch = try h.parse(f.a(), try tx.commit(&f.host, f.a()));
        try expectEqual(0, count(batch, "download_stop") + count(batch, "http_cancel"));
    }
    _ = try f.progress(fetch, 8 * MB);
    try expectEqual(.downloading, (try f.view("d1")).state);

    var position = 8 * MB;
    for (0..downloads.MAX_RETRIES + 2) |i| {
        _ = try f.connect("token-n");
        const id = try std.fmt.allocPrint(f.a(), "net-{d}", .{i});
        const switched = try f.event("network_changed", .{ .available = i % 2 == 0, .network_id = id });
        try eql(str(fetch, "effect_id"), str(try only(switched, "download_stop"), "request_id"));
        position += 10;
        try expectEqual(0, count(try f.done(fetch, position, "cancelled"), "download_fetch"));
        const waiting = try f.view("d1");
        try expectEqual(.reconnecting, waiting.state);
        try expectEqual(if (i % 2 == 0) downloads.Waiting.host else .network, waiting.waiting_for.?);
        if (i % 2 != 0) _ = try f.event("network_changed", .{ .available = true, .network_id = "back" });
        fetch = try only(try f.connect("token-3"), "download_fetch");
        try expectEqual(position, int(fetch, "offset"));
        try eql("Bearer token-3", header(fetch, "Authorization").?);
        _ = try f.partial(fetch, position, TOTAL, ETAG);
    }
}

test "the background pauses the app's own stream after the hold and the foreground continues it" {
    var f = try Fixture.init();
    defer f.deinit();
    const fetch = try f.start("d1");
    try f.ok(fetch);
    // The short hold keeps it; only the full background transition pauses it.
    try expectEqual(0, count(try f.event("background", .{}), "download_stop"));
    _ = try f.progress(fetch, 3 * MB);
    _ = try only(try f.event("background", .{ .grace_ms = 0 }), "download_stop");
    _ = try f.done(fetch, 3 * MB, "cancelled");
    const paused = try f.view("d1");
    try expectEqual(.reconnecting, paused.state);
    try expectEqual(.app, paused.waiting_for.?);
    // Started in the background: it waits rather than failing.
    try expectEqual(0, count(try f.startWith("d2", PATH, "app", null), "download_fetch"));
    try expectEqual(.waiting, (try f.view("d2")).state);
    _ = try f.event("foreground", .{});
    const back = try f.connect("token-2");
    try expectEqual(2, count(back, "download_fetch"));
}

test "a 401 gets one fresh token and resumes; refusals are not retried" {
    var f = try Fixture.init();
    defer f.deinit();
    var fetch = try f.start("d1");
    try f.ok(fetch);
    _ = try f.done(fetch, 2 * MB, "network");
    fetch = try only(try f.fire(), "download_fetch");
    _ = try f.respond(fetch, 401, &.{});
    try expect(f.host.state.rpc.bearer == null);
    try expectEqual(0, count(try f.done(fetch, 2 * MB, "cancelled"), "download_fetch"));
    fetch = try only(try f.connect("token-2"), "download_fetch");
    try expectEqual(2 * MB, int(fetch, "offset"));
    try eql("Bearer token-2", header(fetch, "Authorization").?);
    // Refreshed elsewhere while this one was asked: the new bearer is not thrown away.
    _ = try f.connect("token-3");
    _ = try f.respond(fetch, 401, &.{});
    const current = f.host.state.rpc.bearer;
    // auth_retried is still set from the first 401 without an accepted answer in between.
    try expect(current != null);
    _ = try f.done(fetch, 2 * MB, "cancelled");
    try eql("unauthorized", (try f.view("d1")).@"error".?.code);

    const Case = struct { status: u16, code: []const u8, retryable: bool, keeps: bool };
    for ([_]Case{
        .{ .status = 403, .code = "forbidden", .retryable = true, .keeps = true },
        .{ .status = 404, .code = "not_found", .retryable = false, .keeps = false },
        .{ .status = 413, .code = "host_file_too_large", .retryable = false, .keeps = true },
        .{ .status = 302, .code = "invalid_response", .retryable = true, .keeps = true },
    }) |case| {
        var g = try Fixture.init();
        defer g.deinit();
        var next = try g.start("d1");
        try g.ok(next);
        _ = try g.done(next, 2 * MB, "network");
        next = try only(try g.fire(), "download_fetch");
        _ = try g.respond(next, case.status, &.{});
        const ended = try g.done(next, 2 * MB, "cancelled");
        try expectEqual(0, count(ended, "download_fetch") + count(ended, "set_timer"));
        try expectEqual(@intFromBool(!case.keeps), count(ended, "download_delete"));
        const failed = try g.view("d1");
        try expectEqual(.failed, failed.state);
        try eql(case.code, failed.@"error".?.code);
        try expectEqual(case.retryable, failed.@"error".?.retryable);
        try expectEqual(case.keeps, failed.can_resume);
    }
    for ([_][2][]const u8{ .{ "tls", "identity" }, .{ "resource", "storage_unavailable" } }) |case| {
        var g = try Fixture.init();
        defer g.deinit();
        const next = try g.start("d1");
        try g.ok(next);
        const ended = try g.done(next, 2 * MB, case[0]);
        try expectEqual(0, count(ended, "download_fetch") + count(ended, "set_timer"));
        const failed = try g.view("d1");
        try eql(case[1], failed.@"error".?.code);
        try expect(failed.can_resume);
    }
    // A busy host is asked again.
    const busy = try f.start("d5");
    _ = try f.respond(busy, 503, &.{});
    _ = try f.done(busy, 0, "cancelled");
    _ = try only(try f.fire(), "download_fetch");
}

test "cancel, sign-out, a lost pairing and a new host identity stop the stream and delete its bytes" {
    var f = try Fixture.init();
    defer f.deinit();
    const fetch = try f.start("d1");
    try f.ok(fetch);
    try eql("d1", str(try only(try f.act("download_cancel", "d1"), "download_delete"), "download_id"));
    try expectEqual(.cancelled, (try f.view("d1")).state);
    // The cancelled attempt's own report changes nothing, and a cancel cannot be retried.
    try expectEqual(0, count(try f.done(fetch, 9 * MB, "cancelled"), "state_changed"));
    try expectEqual(0, count(try f.act("download_retry", "d1"), "download_fetch"));
    try expectEqual(.cancelled, (try f.view("d1")).state);

    const Change = enum { signing_out, repair_required, new_key, new_runtime };
    for ([_]Change{ .signing_out, .repair_required, .new_key, .new_runtime }) |change| {
        var g = try Fixture.init();
        defer g.deinit();
        const running = try g.start("run");
        try g.ok(running);
        const complete = try g.start("done");
        try g.ok(complete);
        _ = try g.done(complete, TOTAL, null);
        var tx = try h.Transaction.init(&g.host);
        defer tx.deinit();
        switch (change) {
            .signing_out => tx.state.auth_state = "signing_out",
            .repair_required => tx.state.auth_state = "repair_required",
            .new_key => tx.state.auth.pin.?.spki_sha256 = "other-pin",
            .new_runtime => tx.state.auth.pin.?.runtime_id = "ffffffffffffffffffffffffffffffff",
        }
        try downloads.pump(&tx);
        const batch = try h.parse(g.a(), try tx.commit(&g.host, g.a()));
        try expectEqual(2, count(batch, "download_delete"));
        if (change == .signing_out) {
            try expectEqual(0, g.host.state.downloads.entries.len);
        } else {
            const ended = try g.view("run");
            try expectEqual(.failed, ended.state);
            try expect(!ended.can_resume);
        }
    }
}

test "host removal deletes downloads through the real sign-out path" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.ok(try f.start("d1"));
    f.serial += 1;
    const batch = try f.event("forget_host", .{ .intent_id = "forget", .host_id = "files" });
    _ = try only(batch, "download_delete");
    try expectEqual(0, f.host.state.downloads.entries.len);
}

test "two run at once, others queue, and only settled ones make room" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.start("d0");
    _ = try f.start("d1");
    try expectEqual(0, count(try f.startWith("d2", PATH, "app", null), "download_fetch"));
    try expectEqual(.queue, (try f.view("d2")).waiting_for.?);
    try f.ok(first);
    try eql("d2", str(try only(try f.done(first, TOTAL, null), "download_fetch"), "download_id"));
    for (3..downloads.MAX_ENTRIES) |i| _ = try f.startWith(try std.fmt.allocPrint(f.a(), "d{d}", .{i}), PATH, "app", null);
    _ = try f.startWith("extra", PATH, "app", null);
    try std.testing.expectError(error.NoDownload, f.view("extra"));
    _ = try f.act("download_cancel", "d5");
    _ = try f.startWith("extra", PATH, "app", null);
    try expectEqual(.waiting, (try f.view("extra")).state);
    // The finished file was not evicted: the platform has not taken it yet.
    try expectEqual(.finished, (try f.view("d0")).state);
    for ([_][]const u8{ "relative.apk", "/a/../b", "verde-attachment:x" }) |path| {
        _ = try f.startWith("bad", path, "app", null);
        try std.testing.expectError(error.NoDownload, f.view("bad"));
    }
    try std.testing.expectError(error.InvalidArgument, f.startWith("../x", PATH, "app", null));
    try std.testing.expectError(error.InvalidArgument, f.startWith("x", PATH, "app", .{ .received = 5, .total = 4 }));
}

fn passReply(f: *Fixture, request: V, status: u16, body: []const u8) !V {
    const encoder = std.base64.standard.Encoder;
    const encoded = encoder.encode(try f.a().alloc(u8, encoder.calcSize(body.len)), body);
    return f.event("http_response", .{ .effect_id = str(request, "effect_id"), .generation = str(request, "generation"), .status = status, .headers = &[_]H{}, .body_base64 = encoded, .@"error" = null });
}

test "the system downloader gets a pass, keeps running in the background and replaces an expired pass" {
    var f = try Fixture.init();
    defer f.deinit();
    const started = try f.startWith("s1", PATH, "system", null);
    try expectEqual(0, count(started, "download_fetch"));
    const ask = try only(started, "http_request");
    try eql("https://host.example/api/file/pass", str(ask, "url"));
    try eql("POST", str(ask, "method"));
    const body = "{\"pass\":\"secret-pass\",\"expires_in_ms\":3600000}";
    const fetch = try only(try passReply(&f, ask, 200, body), "download_fetch");
    try eql("system", str(fetch, "transport"));
    try eql("secret-pass", header(fetch, downloads.PASS_HEADER).?);
    try expect(header(fetch, "Authorization") == null);
    try expect(std.mem.indexOf(u8, str(fetch, "url"), "pass") == null);
    // The pass is in no view.
    try expect(std.mem.indexOf(u8, try f.host.query("downloads", f.a()), "secret") == null);
    try f.ok(fetch);

    // Neither the background nor a new network stops the OS, and its failures resume without a bearer.
    try expectEqual(0, count(try f.event("background", .{ .grace_ms = 0 }), "download_stop"));
    try expectEqual(0, count(try f.event("network_changed", .{ .available = true, .network_id = "cell" }), "download_stop"));
    const second = try only(try f.done(fetch, 20 * MB, "network"), "download_fetch");
    try eql("bytes=20971520-", header(second, "Range").?);
    try eql("secret-pass", header(second, downloads.PASS_HEADER).?);

    // Expired or unknown to a restarted gateway: a new one, once verde is open again.
    _ = try f.respond(second, 401, &.{});
    try expectEqual(0, count(try f.done(second, 20 * MB, "cancelled"), "download_fetch"));
    try expectEqual(.app, (try f.view("s1")).waiting_for.?);
    _ = try f.event("foreground", .{});
    const renew = try only(try f.connect("token-2"), "http_request");
    const third = try only(try passReply(&f, renew, 200, body), "download_fetch");
    try expectEqual(20 * MB, int(third, "offset"));
    // Close to its expiry the pass is replaced before it is used again.
    _ = try f.partial(third, 20 * MB, TOTAL, ETAG);
    _ = try f.done(third, 30 * MB, "network");
    f.wall += 60 * 60 * 1000;
    _ = try only(try f.fire(), "http_request");
}

test "a gateway without passes, or a file without one, falls back to the app's connection" {
    var f = try Fixture.init();
    defer f.deinit();
    const ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
    const fetch = try only(try passReply(&f, ask, 404, "{\"ok\":false,\"error\":\"not_found\"}"), "download_fetch");
    try eql("app", str(fetch, "transport"));
    try eql("Bearer token-1", header(fetch, "Authorization").?);
    const view = try f.view("s1");
    try expectEqual(.app, view.transport);
    try expectEqual(.host_too_old, view.fallback.?);
    const video = try only(try f.startWith("s2", "verde-attachment:ws/chat/" ++ RUNTIME ++ "/trip.mp4", "system", null), "download_fetch");
    try eql("https://host.example/api/attachment/video?download=1&workspace_id=ws&thread_id=chat&id=" ++ RUNTIME, str(video, "url"));
    try expectEqual(.not_supported, (try f.view("s2")).fallback.?);
}

test "a pass request survives a token refresh and stops at a second refusal" {
    var f = try Fixture.init();
    defer f.deinit();
    const ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
    _ = try passReply(&f, ask, 401, "{}");
    const again = try only(try f.connect("token-2"), "http_request");
    // Lost with the transport: asked again once the host is back.
    _ = try f.event("network_changed", .{ .available = true, .network_id = "cell" });
    const third = try only(try f.connect("token-3"), "http_request");
    try expect(!h.eq(str(again, "effect_id"), str(third, "effect_id")));
    _ = try passReply(&f, third, 401, "{}");
    try eql("unauthorized", (try f.view("s1")).@"error".?.code);
}

test "a relaunched app hands a finished system transfer back without a connection" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.event("background", .{ .grace_ms = 0 });
    const attached = try only(try f.startWith("s1", PATH, "system", .{ .received = 20 * MB, .total = TOTAL, .validator = ETAG, .attach = true }), "download_fetch");
    try expect(attached.object.get("attach").?.bool);
    try expectEqual(0, attached.object.get("headers").?.array.items.len);
    const write = try only(try f.partial(attached, 20 * MB, TOTAL, ETAG), "download_write");
    try expectEqual(20 * MB, int(write, "offset"));
    _ = try f.done(attached, TOTAL, null);
    try expectEqual(.finished, (try f.view("s1")).state);
    // The OS lost it: a normal attempt follows when the app can make one.
    const lost = try only(try f.startWith("s2", PATH, "system", .{ .received = 5 * MB, .total = TOTAL, .validator = ETAG, .attach = true }), "download_fetch");
    _ = try f.done(lost, 5 * MB, "cancelled");
    _ = try f.event("foreground", .{});
    _ = try only(try f.connect("token-2"), "http_request");
}

const h_auth = @import("auth.zig");
