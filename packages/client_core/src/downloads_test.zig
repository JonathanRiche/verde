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
        tx.state.auth.need_ticket = false;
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
            f.now = @max(f.now, p.deadline);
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
        tx.state.auth.need_ticket = false;
        try downloads.pump(&tx);
        return h.parse(f.a(), try tx.commit(&f.host, f.a()));
    }
    /// verde notices a drop: the socket closed, and with `session` the host has to sign in again.
    fn drop(f: *Fixture, session: bool) !void {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        if (session) h_auth.suspendSession(&tx);
        tx.state.auth.need_ticket = true;
        try downloads.pump(&tx);
        _ = try tx.commit(&f.host, f.a());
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
    // A host that answers but never sends the file gets the rest of the budget, not a new one.
    for (3..downloads.MAX_RETRIES) |_| {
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

const PASS_BODY = "{\"pass\":\"secret-pass\",\"expires_in_ms\":3600000,\"size\":98566144,\"etag\":\"\\\"v1\\\"\"}";
const SLICE = downloads.SLICE_BYTES;

/// Starts a `system` download and returns its slices, in order.
fn slices(f: *Fixture, id: []const u8) ![]V {
    const ask = try only(try f.startWith(id, PATH, "system", null), "http_request");
    return fetches(f, try passReply(f, ask, 200, PASS_BODY));
}

/// Every slice request in a batch. Whatever the batch is about, no request for
/// the OS's downloader carries the access token, a Range or the pass in its URL.
fn fetches(f: *Fixture, batch: V) ![]V {
    var found: std.ArrayList(V) = .empty;
    for (batch.object.get("effects").?.array.items) |e| if (h.eq(str(e, "type"), "download_fetch")) {
        try eql("system", str(e, "transport"));
        for ([_][]const u8{ "Authorization", "Range", "If-Range" }) |name| try expect(header(e, name) == null);
        try expect(std.mem.indexOf(u8, str(e, "url"), "secret") == null);
        try found.append(f.a(), e);
    };
    return found.items;
}

fn sliceAnswer(f: *Fixture, fetch: V, etag: []const u8) ![]const H {
    const from = int(fetch, "offset");
    const to = int(fetch, "end");
    const headers = [_]H{
        .{ .name = "Content-Length", .value = try std.fmt.allocPrint(f.a(), "{d}", .{to - from}) },
        .{ .name = "X-Verde-Slice", .value = try std.fmt.allocPrint(f.a(), "{d}-{d}/{d}", .{ from, to, int(fetch, "total") }) },
        .{ .name = "X-Verde-File-Etag", .value = etag },
    };
    return f.a().dupe(H, &headers);
}

fn accept(f: *Fixture, fetch: V) !void {
    const write = try only(try f.respond(fetch, 200, try sliceAnswer(f, fetch, ETAG)), "download_write");
    try eql(str(fetch, "effect_id"), str(write, "request_id"));
    try expectEqual(int(fetch, "offset"), int(write, "offset"));
    try expect(!write.object.get("truncate").?.bool);
}

fn save(f: *Fixture, fetch: V) !V {
    try accept(f, fetch);
    return f.done(fetch, int(fetch, "end"), null);
}

test "a system download is cut into slices up front and finishes with the last one, in any order" {
    var f = try Fixture.init();
    defer f.deinit();
    const started = try f.startWith("s1", PATH, "system", null);
    try expectEqual(0, count(started, "download_fetch"));
    const ask = try only(started, "http_request");
    try eql("https://host.example/api/file/pass", str(ask, "url"));
    try eql("POST", str(ask, "method"));
    const parts = try fetches(&f, try passReply(&f, ask, 200, PASS_BODY));
    // 94 MB: every slice is handed over at once, and they cover the file without gaps.
    try expectEqual(12, parts.len);
    var at: i64 = 0;
    for (parts) |part| {
        try expectEqual(at, int(part, "offset"));
        at = int(part, "end");
        try expect(at - int(part, "offset") <= SLICE);
        try eql(try std.fmt.allocPrint(f.a(), "https://host.example/api/file?download=1&path=/home/u/a%20b.apk&from={d}&to={d}", .{ int(part, "offset"), at }), str(part, "url"));
        try eql("secret-pass", header(part, downloads.PASS_HEADER).?);
        // What a platform records with the OS task.
        try expectEqual(TOTAL, int(part, "total"));
        try eql(ETAG, str(part, "validator"));
    }
    try expectEqual(TOTAL, at);
    try expectEqual(.waiting, (try f.view("s1")).state);
    // The pass is in no view.
    try expect(std.mem.indexOf(u8, try f.host.query("downloads", f.a()), "secret") == null);

    _ = try save(&f, parts[11]);
    try accept(&f, parts[3]);
    _ = try f.progress(parts[3], 3 * SLICE + MB);
    // Saved plus arriving bytes. A position outside the slice is not believed.
    _ = try f.progress(parts[3], 5 * SLICE);
    const now = try f.view("s1");
    try expectEqual(.downloading, now.state);
    try expectEqual(TOTAL - 11 * SLICE + MB, now.received);
    try expectEqual(TOTAL, now.total.?);

    // Neither the background, a new network nor a shutdown stops the OS.
    try expectEqual(0, count(try f.event("background", .{ .grace_ms = 0 }), "download_stop"));
    try expectEqual(0, count(try f.event("network_changed", .{ .available = true, .network_id = "cell" }), "download_stop"));
    _ = try f.done(parts[3], 4 * SLICE, null);
    var i: usize = 10;
    while (i > 0) : (i -= 1) if (i != 3) {
        _ = try save(&f, parts[i]);
    };
    // Slice 0 is still missing, although the file already ends at its full length.
    const almost = try f.view("s1");
    try expectEqual(.downloading, almost.state);
    try expectEqual(TOTAL - SLICE, almost.received);
    try expectEqual(0, count(try save(&f, parts[0]), "download_fetch"));
    const whole = try f.view("s1");
    try expectEqual(.finished, whole.state);
    try expectEqual(TOTAL, whole.received);
}

test "big files get at most 64 slices and an empty file one" {
    for ([_]struct { i64, usize }{ .{ 0, 1 }, .{ 1, 1 }, .{ SLICE, 1 }, .{ SLICE + 1, 2 }, .{ 64 * SLICE, 64 }, .{ 64 * SLICE + 1, 64 }, .{ 5_000_000_000_001, 64 } }) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        const ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
        const parts = try fetches(&f, try passReply(&f, ask, 200, try std.fmt.allocPrint(f.a(), "{{\"pass\":\"secret-pass\",\"expires_in_ms\":3600000,\"size\":{d},\"etag\":\"\\\"v1\\\"\"}}", .{case[0]})));
        try expectEqual(case[1], parts.len);
        try expectEqual(case[0], int(parts[parts.len - 1], "end"));
        for (parts) |part| _ = try save(&f, part);
        try expectEqual(.finished, (try f.view("s1")).state);
    }
}

test "only a complete answer for exactly this slice of this version is written" {
    const Case = struct { status: u16 = 200, headers: []const H };
    const length: H = .{ .name = "content-length", .value = "8388608" };
    const place: H = .{ .name = "x-verde-slice", .value = "0-8388608/98566144" };
    const tag: H = .{ .name = "x-verde-file-etag", .value = ETAG };
    for ([_]Case{
        // The OS added a Range and something on the way honoured it.
        .{ .status = 206, .headers = &.{ .{ .name = "content-length", .value = "8388508" }, .{ .name = "content-range", .value = "bytes 100-8388607/98566144" }, place, tag } },
        .{ .headers = &.{ .{ .name = "content-length", .value = "98566144" }, place, tag } },
        .{ .headers = &.{ length, .{ .name = "x-verde-slice", .value = "8388608-16777216/98566144" }, tag } },
        .{ .headers = &.{ length, .{ .name = "x-verde-slice", .value = "0-8388608/98566145" }, tag } },
        .{ .headers = &.{ length, tag } },
        .{ .headers = &.{ length, place } },
        .{ .headers = &.{ length, place, tag, .{ .name = "content-encoding", .value = "gzip" } } },
    }) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        _ = try save(&f, parts[1]);
        const answer = try f.respond(parts[0], case.status, case.headers);
        try expectEqual(0, count(answer, "download_write"));
        try eql(str(parts[0], "effect_id"), str(try only(answer, "download_stop"), "request_id"));
        _ = try f.done(parts[0], 0, "cancelled");
        // Only this slice is asked for again; the saved one stays.
        const again = try fetches(&f, try f.fire());
        try expectEqual(1, again.len);
        try expectEqual(0, int(again[0], "offset"));
        try expectEqual(SLICE, (try f.view("s1")).received);
    }
}

test "a failed slice is retried alone, and one out of retries keeps the others for Retry" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    _ = try save(&f, parts[2]);
    var fetch = parts[5];
    // A short body without an error is no complete slice either.
    try accept(&f, fetch);
    _ = try f.progress(fetch, 5 * SLICE + MB);
    _ = try f.done(fetch, 5 * SLICE + MB, null);
    try expectEqual(SLICE, (try f.view("s1")).received);
    for (0..downloads.MAX_RETRIES - 1) |_| {
        const again = try asked(&f);
        try expectEqual(1, again.len);
        try expectEqual(5 * SLICE, int(again[0], "offset"));
        fetch = again[0];
        try accept(&f, fetch);
        _ = try f.done(fetch, 5 * SLICE, "network");
    }
    // Another slice is saved: the count starts again, and what is missing needn't wait any longer.
    const freed = try fetches(&f, try save(&f, parts[7]));
    try expectEqual(1, freed.len);
    fetch = freed[0];
    for (0..downloads.MAX_RETRIES) |_| {
        try accept(&f, fetch);
        _ = try f.done(fetch, 5 * SLICE, "cancelled");
        fetch = (try asked(&f))[0];
    }
    try accept(&f, parts[8]);
    try accept(&f, fetch);
    const gave_up = try f.done(fetch, 5 * SLICE, "network");
    try expectEqual(9, count(gave_up, "download_stop"));
    try expectEqual(0, count(gave_up, "download_delete"));
    const failed = try f.view("s1");
    try expectEqual(.failed, failed.state);
    try expect(failed.can_resume);
    try expectEqual(2 * SLICE, failed.received);
    // One that completed just before the stop still counts; the rest come back with Retry.
    _ = try f.done(parts[8], 9 * SLICE, null);
    for (parts, 0..) |part, i| if (i != 2 and i != 5 and i != 7 and i != 8) {
        _ = try f.done(part, int(part, "offset"), "cancelled");
    };
    const rest = try fetches(&f, try f.act("download_retry", "s1"));
    try expectEqual(9, rest.len);
    for (rest) |part| _ = try save(&f, part);
    try expectEqual(.finished, (try f.view("s1")).state);
}

/// How long the iOS simulator lets a request wait that gets no byte. It was seen to send it again by
/// itself then, unheard by verde. These tests are for a system that gives the slice up instead.
const OS_PATIENCE: i64 = 65_000;

fn waited(f: *Fixture, ms: i64) void {
    f.now += ms;
}

/// Fires the timer until slices are asked for again.
fn asked(f: *Fixture) ![]V {
    for (0..4) |_| {
        const again = try fetches(f, try f.fire());
        if (again.len > 0) return again;
    }
    return error.NothingAskedFor;
}

test "slices that only wait their turn cost nothing while another one slowly arrives" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    try accept(&f, parts[0]);
    var waiting: [3]V = parts[1..4].*;
    var position: i64 = 0;
    // Far more give-ups in a row than there are retries, for the same slices and all at once.
    for (0..4 * downloads.MAX_RETRIES) |round| {
        waited(&f, @divFloor(OS_PATIENCE, 2));
        // Now and then the only news is that the OS began the slow slice again, below where it was.
        const at = if (round % 7 == 3) 1000 else position + 300_000;
        position = @max(position, at);
        _ = try f.progress(parts[0], at);
        waited(&f, @divFloor(OS_PATIENCE, 2));
        const before = f.now;
        // iOS reports a timeout; a proxy that closes silent connections looks like a lost one, or a 504.
        for (waiting, 0..) |fetch, i| {
            if (i == 2) _ = try f.respond(fetch, 504, &.{});
            try expectEqual(0, count(try f.done(fetch, int(fetch, "offset"), if (i == 0) "timeout" else "network"), "download_fetch"));
        }
        const again = try asked(&f);
        // Asked for again soon, the last time like the first, but not at once.
        try expect(f.now - before >= 900 and f.now - before <= 1_600);
        var found: usize = 0;
        for (again) |fetch| for (&waiting) |*old| if (int(old.*, "offset") == int(fetch, "offset")) {
            old.* = fetch;
            found += 1;
        };
        // Three failures one after the other may take two timers.
        while (found < 3) for (try asked(&f)) |fetch| for (&waiting) |*old| if (int(old.*, "offset") == int(fetch, "offset")) {
            old.* = fetch;
            found += 1;
        };
        const item = try f.view("s1");
        try expectEqual(.downloading, item.state);
        try expectEqual(position, item.received);
    }
    // Two in flight at once are fine, in any order.
    try accept(&f, waiting[1]);
    _ = try f.progress(waiting[1], 2 * SLICE + MB);
    try expectEqual(position + MB, (try f.view("s1")).received);
    _ = try f.done(waiting[1], 3 * SLICE, null);
    _ = try f.done(parts[0], SLICE, null);
    for ([_]V{ waiting[0], waiting[2] }) |part| _ = try save(&f, part);
    for (parts[4..]) |part| _ = try save(&f, part);
    try expectEqual(.finished, (try f.view("s1")).state);
}

test "timeouts heard after a suspension cost nothing, and the slices are asked for at once" {
    var f = try Fixture.init();
    defer f.deinit();
    var parts = try slices(&f, "s1");
    _ = try f.event("background", .{ .grace_ms = 0 });
    var saved: usize = 0;
    // Each time iOS wakes verde, the running slice is whole and every waiting one was given up.
    for (0..downloads.MAX_RETRIES + 2) |_| {
        waited(&f, 5 * OS_PATIENCE);
        var next: std.ArrayList(V) = .empty;
        for (parts[1..]) |part| {
            const again = try fetches(&f, try f.done(part, int(part, "offset"), "timeout"));
            try expectEqual(1, again.len);
            try next.append(f.a(), again[0]);
        }
        _ = try save(&f, parts[0]);
        saved += 1;
        parts = next.items;
    }
    // The same without a single whole slice: verde can't tell, so it doesn't judge.
    for (0..downloads.MAX_RETRIES + 2) |_| {
        waited(&f, OS_PATIENCE);
        const again = try fetches(&f, try f.done(parts[0], int(parts[0], "offset"), "timeout"));
        parts[0] = again[0];
    }
    _ = try f.event("foreground", .{});
    const item = try f.view("s1");
    try expectEqual(.downloading, item.state);
    try expectEqual(@as(i64, @intCast(saved)) * SLICE, item.received);
    // The time away doesn't count as silence either.
    waited(&f, OS_PATIENCE);
    _ = try f.done(parts[0], int(parts[0], "offset"), "timeout");
    parts[0] = (try asked(&f))[0];
    for (parts) |part| _ = try save(&f, part);
    try expectEqual(.finished, (try f.view("s1")).state);
}

test "a gateway that sends nothing ends the download after five minutes, and Retry works" {
    var f = try Fixture.init();
    defer f.deinit();
    // With and without the OS's own timeouts: a real phone may keep silent for an hour.
    for ([_]bool{ true, false }, [_][]const u8{ "s1", "s2" }) |reports, id| {
        var parts = try slices(&f, id);
        _ = try save(&f, parts[0]);
        const since = f.now;
        parts = parts[1..];
        while ((try f.view(id)).state != .failed) {
            try expect(f.now - since < downloads.QUIET_LIMIT_MS + OS_PATIENCE);
            if (!reports) {
                _ = try f.fire();
                continue;
            }
            waited(&f, OS_PATIENCE);
            for (parts) |part| _ = try f.done(part, int(part, "offset"), "timeout");
            if ((try f.view(id)).state == .failed) break;
            var next: std.ArrayList(V) = .empty;
            while (next.items.len < parts.len) try next.appendSlice(f.a(), try asked(&f));
            parts = next.items;
        }
        try expect(f.now - since >= downloads.QUIET_LIMIT_MS);
        const failed = try f.view(id);
        try eql("timeout", failed.@"error".?.code);
        try expect(failed.@"error".?.retryable and failed.can_resume);
        try expectEqual(SLICE, failed.received);
        // What was still open is ended and reported before Retry can ask for it again.
        if (!reports) for (parts) |part| {
            _ = try f.done(part, int(part, "offset"), "cancelled");
        };
        const rest = try fetches(&f, try f.act("download_retry", id));
        try expectEqual(11, rest.len);
        for (rest) |part| _ = try save(&f, part);
        try expectEqual(.finished, (try f.view(id)).state);
    }
}

/// Refuses these requests and every later one at once, with a status or without an answer, until
/// `until` or until the download fails. Returns the requests that are open then.
fn refuse(f: *Fixture, id: []const u8, first: []V, status: ?u16, until: i64) !struct { open: []V, made: usize } {
    var open = first;
    var made: usize = 0;
    while (true) {
        // A slice may fall due during any event, not only with the timer.
        var next: std.ArrayList(V) = .empty;
        for (open) |part| {
            if (status) |code| try next.appendSlice(f.a(), try fetches(f, try f.respond(part, code, &.{})));
            try next.appendSlice(f.a(), try fetches(f, try f.done(part, int(part, "offset"), if (status == null) "network" else "cancelled")));
        }
        while (next.items.len == 0 and (try f.view(id)).state != .failed) try next.appendSlice(f.a(), try fetches(f, try f.fire()));
        open = next.items;
        if (f.now >= until or open.len == 0) return .{ .open = open, .made = made };
        made += open.len;
    }
}

/// Everything works from now on: the open requests, and those that follow, are answered in full.
fn finish(f: *Fixture, id: []const u8, first: []V) !void {
    var open: std.ArrayList(V) = .empty;
    try open.appendSlice(f.a(), first);
    var i: usize = 0;
    while (i < open.items.len) : (i += 1) {
        const part = open.items[i];
        try open.appendSlice(f.a(), try fetches(f, try f.respond(part, 200, try sliceAnswer(f, part, ETAG))));
        try open.appendSlice(f.a(), try fetches(f, try f.done(part, int(part, "end"), null)));
    }
    const whole = try f.view(id);
    try expectEqual(.finished, whole.state);
    try expectEqual(TOTAL, whole.received);
}

test "a slice that is accepted and always breaks ends the download, however it breaks" {
    for ([_]?[]const u8{ "network", "timeout", "cancelled", "server_unavailable", null }) |kind| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        var fetch = parts[0];
        var last: i64 = 0;
        for (0..downloads.MAX_RETRIES) |_| {
            waited(&f, OS_PATIENCE);
            try accept(&f, fetch);
            _ = try f.progress(fetch, 7 * MB);
            const broke = f.now;
            _ = try f.done(fetch, 0, kind);
            fetch = (try asked(&f))[0];
            // Every repeat may cost a whole slice, so they come less and less often.
            try expect(f.now - broke > last);
            last = f.now - broke;
        }
        try accept(&f, fetch);
        try expectEqual(.downloading, (try f.view("s1")).state);
        _ = try f.done(fetch, 0, kind);
        const failed = try f.view("s1");
        try expectEqual(.failed, failed.state);
        try expect(failed.@"error".?.retryable);
    }
}

test "a download waits behind another one of the same host for as long as that one receives" {
    var f = try Fixture.init();
    defer f.deinit();
    const ahead = try slices(&f, "s1");
    const behind = try slices(&f, "s2");
    _ = try save(&f, behind[0]);
    // Each slice takes longer than the whole time something may be silent. (A pass lasts an hour.)
    for (ahead[0..6]) |part| {
        try accept(&f, part);
        for (1..7) |minute| {
            waited(&f, 60_000);
            _ = try f.progress(part, int(part, "offset") + @as(i64, @intCast(minute)) * MB);
        }
        _ = try f.done(part, int(part, "end"), null);
        try expect((try f.view("s2")).state != .failed);
    }
    try finish(&f, "s1", ahead[6..]);
    // Its turn has come: only from here on is silence its own.
    const since = f.now;
    while ((try f.view("s2")).state != .failed) _ = try f.fire();
    try expect(f.now - since >= downloads.QUIET_LIMIT_MS and f.now - since < downloads.QUIET_LIMIT_MS + 1_000);
    for (behind[1..]) |part| _ = try f.done(part, int(part, "offset"), "cancelled");
    try finish(&f, "s2", try fetches(&f, try f.act("download_retry", "s2")));
}

test "slices refused at once are asked for less and less often while another one arrives" {
    for ([_]?u16{ 503, 429, null }) |status| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        try accept(&f, parts[0]);
        _ = try f.progress(parts[0], MB);
        const refused = try refuse(&f, "s1", parts[1..], status, f.now + 61_000);
        // After about 1, 3, 7, 15, 31 and 61 seconds, for each of the eleven.
        try expect(refused.made >= 11 * 4 and refused.made <= 11 * 6);
        try expectEqual(.downloading, (try f.view("s1")).state);
        // A saved slice frees its place: the others don't sit out their delay.
        var open: std.ArrayList(V) = .empty;
        try open.appendSlice(f.a(), refused.open);
        try open.appendSlice(f.a(), try fetches(&f, try f.done(parts[0], SLICE, null)));
        try expectEqual(11, open.items.len);
        try finish(&f, "s1", open.items);
    }
}

test "a drop that refuses every connection at once never fails the download" {
    for ([_]i64{ 15_000, 60_000, 240_000 }) |outage| for ([_]bool{ true, false }) |receiving| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        if (receiving) {
            try accept(&f, parts[0]);
            _ = try f.progress(parts[0], MB);
        }
        const back = f.now + outage;
        const later = try refuse(&f, "s1", parts, null, back);
        try expect((try f.view("s1")).state != .failed);
        // Asked for again soon after the link is back.
        try expect(f.now - back <= 31_000);
        try finish(&f, "s1", later.open);
    };
}

test "a host that refuses every connection ends the download after five minutes" {
    var f = try Fixture.init();
    defer f.deinit();
    const since = f.now;
    const parts = try slices(&f, "s1");
    const refused = try refuse(&f, "s1", parts, null, since + 2 * downloads.QUIET_LIMIT_MS);
    try expect(f.now - since >= downloads.QUIET_LIMIT_MS and f.now - since < downloads.QUIET_LIMIT_MS + 1_000);
    try expect(refused.made <= 12 * 15);
    const failed = try f.view("s1");
    try eql("timeout", failed.@"error".?.code);
    try expect(failed.@"error".?.retryable);
    const pass = try only(try f.act("download_retry", "s1"), "http_request");
    try finish(&f, "s1", try fetches(&f, try passReply(&f, pass, 200, PASS_BODY)));
}

/// Refuses this pass request and every later one at once until `until`. Returns the one open then,
/// or null when the download failed before.
fn refusePass(f: *Fixture, id: []const u8, first: V, until: i64) !struct { open: ?V, made: usize } {
    var ask = first;
    var made: usize = 0;
    while (f.now < until) : (made += 1) {
        // Never at once: that would be a busy loop.
        try expectEqual(0, count(try losePass(f, ask), "http_request"));
        ask = while ((try f.view(id)).state != .failed) {
            const batch = try f.fire();
            if (count(batch, "http_request") > 0) break try only(batch, "http_request");
        } else return .{ .open = null, .made = made };
    }
    return .{ .open = ask, .made = made };
}

fn losePass(f: *Fixture, ask: V) !V {
    return f.event("http_response", .{ .effect_id = str(ask, "effect_id"), .generation = str(ask, "generation"), .status = @as(?u16, null), .headers = &[_]H{}, .body_base64 = @as(?[]const u8, null), .@"error" = .{ .kind = "network", .code = "refused" } });
}

test "a drop while the pass is asked for never fails the download" {
    for ([_]i64{ 15_000, 60_000, 240_000 }) |outage| for ([_]bool{ false, true }) |renewal| for ([_]bool{ false, true }) |noticed| {
        var f = try Fixture.init();
        defer f.deinit();
        var ask: V = undefined;
        if (renewal) {
            const parts = try slices(&f, "s1");
            _ = try save(&f, parts[0]);
            f.wall += 60 * 60 * 1000;
            for (parts[1..]) |part| _ = try f.done(part, int(part, "offset"), "network");
            ask = try only(try f.fire(), "http_request");
        } else ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
        if (noticed) try f.drop(false);
        const back = f.now + outage;
        const later = try refusePass(&f, "s1", ask, back);
        // Less and less often: after about 1, 3, 7, 15, 31, 61 seconds and so on.
        try expect(later.made >= 4 and later.made <= 13);
        try expect(f.now - back <= 31_000);
        ask = later.open.?;
        if (noticed) {
            // Refused one last time, and then the host is back: no waiting for the rest of a delay.
            _ = try losePass(&f, ask);
            ask = try only(try f.connect("token-1"), "http_request");
        }
        const rest = try fetches(&f, try passReply(&f, ask, 200, PASS_BODY));
        try expect(rest.len > 0);
        // The time without a pass isn't held against the slices, which may have to wait for a turn.
        waited(&f, OS_PATIENCE);
        _ = try f.event("foreground", .{});
        try expect((try f.view("s1")).state != .failed);
        try finish(&f, "s1", rest);
    };
}

test "Retry waits for the host when the slices are gone but their pass is still valid" {
    // Tapped while the host can't be reached, or before that, without a network.
    for ([_]bool{ false, true }) |offline| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        const since = f.now;
        while ((try f.view("s1")).state != .failed) {
            try expect(f.now - since < 2 * downloads.QUIET_LIMIT_MS);
            _ = try f.fire();
        }
        for (parts) |part| _ = try f.done(part, int(part, "offset"), "cancelled");
        // Another network, and the computer is off: no session.
        _ = try f.event("network_changed", .{ .available = !offline, .network_id = "cell" });
        try expect(f.host.state.rpc.bearer == null);
        var tapped = try f.act("download_retry", "s1");
        if (offline) {
            try expectEqual(.network, (try f.view("s1")).waiting_for.?);
            tapped = try f.event("network_changed", .{ .available = true, .network_id = "wifi" });
        }
        try expectEqual(0, count(tapped, "http_request") + count(tapped, "download_fetch"));
        const waiting = try f.view("s1");
        try expectEqual(.host, waiting.waiting_for.?);
        try expect(waiting.@"error" == null);
        const pass = try only(try f.connect("token-2"), "http_request");
        try finish(&f, "s1", try fetches(&f, try passReply(&f, pass, 200, PASS_BODY)));
    }
}

test "a host that refuses every pass request ends the download after five minutes" {
    var f = try Fixture.init();
    defer f.deinit();
    const since = f.now;
    const ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
    try expect((try refusePass(&f, "s1", ask, since + 2 * downloads.QUIET_LIMIT_MS)).open == null);
    try expect(f.now - since >= downloads.QUIET_LIMIT_MS and f.now - since < downloads.QUIET_LIMIT_MS + 1_000);
    const failed = try f.view("s1");
    try eql("timeout", failed.@"error".?.code);
    try expect(failed.@"error".?.retryable);
    const pass = try only(try f.act("download_retry", "s1"), "http_request");
    try finish(&f, "s1", try fetches(&f, try passReply(&f, pass, 200, PASS_BODY)));
}

test "an answer other than a pass still ends the download after five retries" {
    var f = try Fixture.init();
    defer f.deinit();
    var ask = try only(try f.startWith("s1", PATH, "system", null), "http_request");
    for (0..downloads.MAX_RETRIES) |_| {
        _ = try passReply(&f, ask, 500, "{}");
        // A reconnect frees only what was lost, not what the host refused.
        try f.drop(false);
        try expectEqual(0, count(try f.connect("token-1"), "http_request"));
        ask = try only(try f.fire(), "http_request");
    }
    _ = try passReply(&f, ask, 500, "{}");
    try eql("server_unavailable", (try f.view("s1")).@"error".?.code);
}

/// A host with one real file behind a proxy. While `down` holds a status, that is every answer.
const Computer = struct {
    f: *Fixture,
    transport: []const u8,
    down: ?u16 = null,
    source: []u8,
    saved: []u8,
    open: std.ArrayList(V) = .empty,
    made: usize = 0,

    const SIZE: i64 = 2 * SLICE + 3 * MB;
    const PASS = std.fmt.comptimePrint("{{\"pass\":\"secret-pass\",\"expires_in_ms\":3600000,\"size\":{d},\"etag\":\"\\\"v1\\\"\"}}", .{SIZE});

    fn init(f: *Fixture, transport: []const u8) !Computer {
        const c: Computer = .{ .f = f, .transport = transport, .source = try f.a().alloc(u8, SIZE), .saved = try f.a().alloc(u8, SIZE) };
        var random = std.Random.DefaultPrng.init(7);
        random.random().bytes(c.source);
        @memset(c.saved, 0);
        return c;
    }
    /// Collects the download's own requests: passes, slices and `app` attempts.
    fn take(c: *Computer, batch: V) !void {
        for (batch.object.get("effects").?.array.items) |e| {
            const mine = h.eq(str(e, "type"), "download_fetch") or (h.eq(str(e, "type"), "http_request") and std.mem.endsWith(u8, str(e, "url"), "/api/file/pass"));
            if (!mine) continue;
            try c.open.append(c.f.a(), e);
            c.made += 1;
        }
    }
    fn answer(c: *Computer, e: V) !void {
        const f = c.f;
        const pass = h.eq(str(e, "type"), "http_request");
        if (c.down) |status| {
            if (pass) return c.take(try passReply(f, e, status, "Bad Gateway"));
            try c.take(try f.respond(e, status, &.{.{ .name = "Content-Length", .value = "11" }}));
            return c.take(try f.done(e, int(e, "offset"), "cancelled"));
        }
        if (pass) return c.take(try passReply(f, e, 200, PASS));
        return c.send(e, if (h.eq(c.transport, "system")) int(e, "end") else SIZE, null);
    }
    /// Sends the file from where the request asks up to `until`, and then ends or breaks.
    fn send(c: *Computer, e: V, until: i64, failure: ?[]const u8) !void {
        const from = int(e, "offset");
        const total = try std.fmt.allocPrint(c.f.a(), "{d}", .{SIZE});
        const reply = if (h.eq(c.transport, "system"))
            try c.f.respond(e, 200, try sliceAnswer(c.f, e, ETAG))
        else if (from == 0)
            try c.f.respond(e, 200, &.{ .{ .name = "Content-Length", .value = total }, .{ .name = "ETag", .value = ETAG } })
        else
            try c.f.partial(e, from, SIZE, ETAG);
        try expectEqual(from, int(try only(reply, "download_write"), "offset"));
        @memcpy(c.saved[@intCast(from)..@intCast(until)], c.source[@intCast(from)..@intCast(until)]);
        try c.take(reply);
        try c.take(try c.f.done(e, until, failure));
    }
    /// Answers everything until `until` or the end of the download. When verde checks the host
    /// itself, one that is `connected` signs in again at once; otherwise this returns.
    fn run(c: *Computer, until: i64, connected: bool) !void {
        while (c.f.now < until) {
            const item = try c.f.view("s1");
            if (item.state == .failed or item.state == .finished) return;
            if (c.open.items.len > 0) {
                try c.answer(c.open.orderedRemove(0));
            } else if (c.f.host.state.rpc.bearer == null) {
                try expectEqual(.host, item.waiting_for.?);
                if (!connected) return;
                try c.take(try c.f.connect("token-1"));
            } else try c.take(try c.f.fire());
        }
    }
    /// The computer is back: the download ends by itself, with the right bytes.
    fn finishes(c: *Computer) !void {
        c.down = null;
        try c.run(std.math.maxInt(i64), true);
        const item = try c.f.view("s1");
        try expectEqual(.finished, item.state);
        try expectEqual(SIZE, item.received);
        const Sha256 = std.crypto.hash.sha2.Sha256;
        var sums: [2][Sha256.digest_length]u8 = undefined;
        Sha256.hash(c.source, &sums[0], .{});
        Sha256.hash(c.saved, &sums[1], .{});
        try std.testing.expectEqualSlices(u8, &sums[0], &sums[1]);
    }
};

test "a computer behind a proxy that answers 502, 503 or 504 is waited for, at any point of a download" {
    const When = enum { start, retry, halfway, new_pass };
    for ([_]u16{ 502, 503, 504 }, [_]i64{ 240_000, 40_000, 40_000 }) |status, outage| for ([_][]const u8{ "system", "app" }) |transport| for (std.enums.values(When)) |when| {
        var f = try Fixture.init();
        defer f.deinit();
        var c = try Computer.init(&f, transport);
        const system = h.eq(transport, "system");
        if (when == .start) c.down = status;
        try c.take(try f.startWith("s1", PATH, transport, null));
        if (when == .retry) {
            c.down = status;
            try c.run(f.now + 2 * downloads.QUIET_LIMIT_MS, true);
            const failed = try f.view("s1");
            try expectEqual(.failed, failed.state);
            try expect(failed.@"error".?.retryable);
            try c.take(try f.act("download_retry", "s1"));
        } else if (when != .start) {
            // One slice, or a part of the stream, is there when the computer goes.
            if (system) try c.answer(c.open.orderedRemove(0));
            const first = c.open.orderedRemove(0);
            try c.send(first, if (system) int(first, "end") else 5 * MB, if (system) null else "network");
            c.down = status;
            if (when == .new_pass) f.wall += 60 * 60 * 1000;
        }
        const kept = (try f.view("s1")).received;
        c.made = 0;
        try c.run(f.now + outage, true);
        // Nothing given up and nothing lost, and no busy loop: about 1, 3, 7, 15, 31, 61 s and so on.
        const waiting = try f.view("s1");
        try expect(waiting.state != .failed);
        try expectEqual(kept, waiting.received);
        const files: usize = if (system) 3 else 1;
        try expect(c.made >= 3 and c.made <= 17 * files);
        try c.finishes();
    };
}

test "an app download waits without a limit while its host is away behind a proxy" {
    var f = try Fixture.init();
    defer f.deinit();
    var c = try Computer.init(&f, "app");
    try c.take(try f.startWith("s1", PATH, "app", null));
    try c.send(c.open.orderedRemove(0), 5 * MB, "network");
    c.down = 502;
    // After a few of these answers verde checks the host itself, which the proxy refuses too.
    const since = f.now;
    try c.run(since + 60_000, false);
    try expect(f.now - since < 10_000);
    try expect(f.host.state.rpc.bearer == null);
    for (0..60) |_| {
        waited(&f, 60_000);
        try c.take(try f.event("retry_connection", .{ .intent_id = try std.fmt.allocPrint(f.a(), "r-{d}", .{f.now}) }));
    }
    try expectEqual(0, c.open.items.len);
    try expectEqual(.host, (try f.view("s1")).waiting_for.?);
    try expectEqual(5 * MB, (try f.view("s1")).received);
    // That hour doesn't count: a file route that needs another minute gets it.
    try c.take(try f.connect("token-2"));
    c.down = 503;
    try c.run(f.now + 60_000, true);
    try c.finishes();
}

test "a connected host that keeps answering 503 ends an app download after five minutes" {
    var f = try Fixture.init();
    defer f.deinit();
    var c = try Computer.init(&f, "app");
    try c.take(try f.startWith("s1", PATH, "app", null));
    try c.send(c.open.orderedRemove(0), 5 * MB, "network");
    c.down = 503;
    const since = f.now;
    try c.run(since + 2 * downloads.QUIET_LIMIT_MS, true);
    try expect(f.now - since >= downloads.QUIET_LIMIT_MS and f.now - since <= downloads.QUIET_LIMIT_MS + 60_000);
    const failed = try f.view("s1");
    try expectEqual(.failed, failed.state);
    try eql("server_unavailable", failed.@"error".?.code);
    try eql("The host couldn't send this file.", failed.@"error".?.message);
    try expect(failed.@"error".?.retryable and failed.can_resume);
    try c.take(try f.act("download_retry", "s1"));
    try c.finishes();
}

test "real errors still end a download soon and with their message" {
    const Case = struct { status: u16, attempts: usize, code: []const u8, message: []const u8 };
    const broken = "The host couldn't send this file.";
    for ([_]Case{
        .{ .status = 403, .attempts = 1, .code = "forbidden", .message = "The host refused access to this file." },
        .{ .status = 404, .attempts = 1, .code = "not_found", .message = "This file no longer exists on the host." },
        .{ .status = 501, .attempts = 1, .code = "invalid_response", .message = "The host's answer couldn't be used." },
        .{ .status = 500, .attempts = 6, .code = "server_unavailable", .message = broken },
        .{ .status = 505, .attempts = 6, .code = "server_unavailable", .message = broken },
        .{ .status = 599, .attempts = 6, .code = "server_unavailable", .message = broken },
    }) |case| for ([_][]const u8{ "app", "pass", "slices" }) |kind| {
        // For a pass, a plain 404 comes from a host without passes.
        if (case.status == 404 and h.eq(kind, "pass")) continue;
        var f = try Fixture.init();
        defer f.deinit();
        var c = try Computer.init(&f, if (h.eq(kind, "app")) "app" else "system");
        try c.take(try f.startWith("s1", PATH, c.transport, null));
        if (h.eq(kind, "slices")) try c.answer(c.open.orderedRemove(0));
        c.down = case.status;
        const since = f.now;
        c.made = 0;
        try c.run(since + 60_000, true);
        try expect(f.now - since < 20_000);
        try expect(c.made + 1 >= case.attempts);
        const failed = try f.view("s1");
        try expectEqual(.failed, failed.state);
        try eql(case.code, failed.@"error".?.code);
        try eql(case.message, failed.@"error".?.message);
    };
}

test "a host that hands out tickets again and again but no files isn't flooded" {
    for ([_][]const u8{ "system", "app" }) |transport| for ([_]bool{ false, true }) |pass| {
        if (pass and h.eq(transport, "app")) continue;
        var f = try Fixture.init();
        defer f.deinit();
        var c = try Computer.init(&f, transport);
        try c.take(try f.startWith("s1", PATH, transport, null));
        if (h.eq(transport, "system") and !pass) try c.answer(c.open.orderedRemove(0));
        c.down = 503;
        c.made = 0;
        const since = f.now;
        while (f.now - since < 280_000) {
            try f.drop(false);
            try c.take(try c.f.connect("token-1"));
            while (c.open.items.len > 0) try c.answer(c.open.orderedRemove(0));
            const next = f.now + 1_000;
            while (nextRetry(&f)) |at| {
                if (at > next) break;
                try c.take(try f.fire());
                while (c.open.items.len > 0) try c.answer(c.open.orderedRemove(0));
            }
            f.now = @max(f.now, next);
        }
        try expect((try f.view("s1")).state != .failed);
        // Six times a minute at most, not once a second.
        const files: usize = if (h.eq(transport, "system") and !pass) 3 else 1;
        try expect(c.made <= 7 * 5 * files);
        try c.finishes();
    };
}

fn nextRetry(f: *Fixture) ?i64 {
    for (f.host.state.pending) |p| if (p.kind == .timer and h.eq(p.purpose, "download_retry")) return p.deadline;
    return null;
}

test "refused slices go as soon as the host is connected again, broken ones after their delay" {
    // Only the socket was lost, or the whole session.
    for ([_]bool{ false, true }) |session| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        try accept(&f, parts[0]);
        _ = try f.progress(parts[0], MB);
        try f.drop(session);
        const refused = try refuse(&f, "s1", parts[1..], null, f.now + 40_000);
        for (refused.open) |part| try expectEqual(0, count(try f.done(part, int(part, "offset"), "network"), "download_fetch"));
        // Accepted before it broke, so it may cost a whole slice of mobile data again.
        try expectEqual(0, count(try f.done(parts[0], 0, "network"), "download_fetch"));
        const back = try fetches(&f, try f.connect("token-1"));
        try expectEqual(11, back.len);
        for (back) |part| try expect(int(part, "offset") > 0);
        const broken = try asked(&f);
        try expectEqual(1, broken.len);
        try expectEqual(0, int(broken[0], "offset"));
        try finish(&f, "s1", try std.mem.concat(f.a(), V, &.{ back, broken }));
    }
}

test "in the background a refused slice is repeated at once only a few times" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    var fetch = parts[0];
    // Refused in the foreground until it waits half a minute.
    for (0..6) |_| {
        _ = try f.done(fetch, 0, "network");
        fetch = (try asked(&f))[0];
    }
    _ = try f.done(fetch, 0, "network");
    // verde may see no timer from here on, so the OS gets it now.
    const left = try fetches(&f, try f.event("background", .{ .grace_ms = 0 }));
    try expectEqual(1, left.len);
    fetch = left[0];
    for (0..downloads.BACKGROUND_REPEATS) |_| {
        const again = try fetches(&f, try f.done(fetch, 0, "network"));
        try expectEqual(1, again.len);
        fetch = again[0];
    }
    // While verde still runs, a link that is down is no reason for a busy loop.
    const before = f.now;
    try expectEqual(0, count(try f.done(fetch, 0, "network"), "download_fetch"));
    fetch = (try asked(&f))[0];
    try expect(f.now - before >= 8_000);
    // The phone sleeps, and verde's own clock with it. Whatever wakes verde next, this slice goes too.
    try expectEqual(0, count(try f.done(fetch, 0, "network"), "download_fetch"));
    f.wall += downloads.LONG_WAIT_MS;
    const woken = try fetches(&f, try f.done(parts[1], SLICE, "timeout"));
    try expectEqual(2, woken.len);
    fetch = woken[0];
    parts[1] = woken[1];
    // What the OS gave up while the phone slept waited long, though verde's own clock stood still.
    for (0..2 * downloads.MAX_RETRIES) |_| {
        f.wall += OS_PATIENCE;
        const again = try fetches(&f, try f.done(fetch, 0, "timeout"));
        try expectEqual(1, again.len);
        fetch = again[0];
    }
    _ = try save(&f, fetch);
    for (parts[1..]) |part| _ = try save(&f, part);
    try expectEqual(.finished, (try f.view("s1")).state);
}

test "silence is not held against a download that can't run" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    _ = try f.event("network_changed", .{ .available = false, .network_id = "none" });
    waited(&f, 2 * downloads.QUIET_LIMIT_MS);
    _ = try f.event("network_changed", .{ .available = true, .network_id = "wifi" });
    try expect((try f.view("s1")).state != .failed);
    _ = try f.event("background", .{ .grace_ms = 0 });
    waited(&f, 2 * downloads.QUIET_LIMIT_MS);
    _ = try f.event("foreground", .{});
    try expect((try f.view("s1")).state != .failed);
    for (parts) |part| _ = try save(&f, part);
    try expectEqual(.finished, (try f.view("s1")).state);
}

test "refusals of a slice end the whole download" {
    const Case = struct { status: u16 = 0, failure: ?[]const u8 = null, code: []const u8, keeps: bool };
    for ([_]Case{
        .{ .status = 403, .code = "forbidden", .keeps = true },
        .{ .status = 404, .code = "not_found", .keeps = false },
        .{ .status = 400, .code = "invalid_response", .keeps = true },
        .{ .failure = "tls", .code = "identity", .keeps = true },
        .{ .failure = "resource", .code = "storage_unavailable", .keeps = true },
    }) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        const parts = try slices(&f, "s1");
        _ = try save(&f, parts[0]);
        const ended = if (case.failure) |kind| try f.done(parts[1], SLICE, kind) else try f.respond(parts[1], case.status, &.{});
        try expectEqual(0, count(ended, "download_fetch") + count(ended, "set_timer"));
        const failed = try f.view("s1");
        try expectEqual(.failed, failed.state);
        try eql(case.code, failed.@"error".?.code);
        try expectEqual(case.keeps, failed.can_resume);
        if (case.keeps) try expect(count(ended, "download_stop") >= 10) else {
            // The deletion ends the tasks, and nothing is left to go on with.
            try expect(!(try only(ended, "download_delete")).object.get("restart").?.bool);
        }
    }
}

test "a file changed between slices starts over with a new pass" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    _ = try save(&f, parts[0]);
    _ = try save(&f, parts[4]);
    const changed = try f.respond(parts[1], 412, &.{});
    // The deletion ends every task of the old version, but the download goes on.
    try expect((try only(changed, "download_delete")).object.get("restart").?.bool);
    try expectEqual(0, (try f.view("s1")).received);
    const ask = try only(changed, "http_request");
    // Late reports of the old version's tasks change nothing.
    _ = try f.done(parts[2], 3 * SLICE, null);
    try expectEqual(0, (try f.view("s1")).received);
    const fresh = try fetches(&f, try passReply(&f, ask, 200, "{\"pass\":\"secret-2\",\"expires_in_ms\":3600000,\"size\":10000000,\"etag\":\"\\\"v2\\\"\"}"));
    try expectEqual(2, fresh.len);
    try eql("\"v2\"", str(fresh[0], "validator"));
    for (fresh) |part| {
        _ = try only(try f.respond(part, 200, try sliceAnswer(&f, part, "\"v2\"")), "download_write");
        _ = try f.done(part, int(part, "end"), null);
    }
    const whole = try f.view("s1");
    try expectEqual(.finished, whole.state);
    try expectEqual(10000000, whole.received);

    // The same through a renewed pass, or a slice that names another version; and not forever.
    const more = try slices(&f, "s2");
    var batch = try f.respond(more[0], 200, try sliceAnswer(&f, more[0], "\"v3\""));
    for (0..downloads.MAX_RESTARTS) |i| {
        try expect((try only(batch, "download_delete")).object.get("restart").?.bool);
        const next = try fetches(&f, try passReply(&f, try only(batch, "http_request"), 200, PASS_BODY));
        batch = try f.respond(next[i], 412, &.{});
    }
    try expectEqual(0, count(batch, "http_request"));
    try eql("file_changed", (try f.view("s2")).@"error".?.code);
}

test "a pass that expires halfway keeps the saved slices and continues when verde is next open" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    for (parts[0..6]) |part| _ = try save(&f, part);
    _ = try f.event("background", .{ .grace_ms = 0 });
    // The OS starts the rest after the hour, or the gateway restarted: every one is refused.
    for (parts[6..]) |part| {
        _ = try only(try f.respond(part, 401, &.{}), "download_stop");
        const ended = try f.done(part, int(part, "offset"), "cancelled");
        try expectEqual(0, count(ended, "download_fetch") + count(ended, "http_request"));
    }
    const paused = try f.view("s1");
    try expectEqual(.reconnecting, paused.state);
    try expectEqual(.app, paused.waiting_for.?);
    try expectEqual(6 * SLICE, paused.received);
    _ = try f.event("foreground", .{});
    const renew = try only(try f.connect("token-2"), "http_request");
    const rest = try fetches(&f, try passReply(&f, renew, 200, PASS_BODY));
    try expectEqual(6, rest.len);
    try expectEqual(6 * SLICE, int(rest[0], "offset"));
    // A fresh pass refused straight away is no expiry.
    _ = try f.respond(rest[0], 401, &.{});
    try eql("unauthorized", (try f.view("s1")).@"error".?.code);
}

test "a failed slice needs no open app while the pass lasts, and a new pass near its end" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    _ = try f.event("background", .{ .grace_ms = 0 });
    const again = try fetches(&f, try f.done(parts[0], 0, "timeout"));
    try expectEqual(1, again.len);
    try eql("secret-pass", header(again[0], downloads.PASS_HEADER).?);
    f.wall += 60 * 60 * 1000;
    try expectEqual(0, count(try f.done(again[0], 0, "timeout"), "download_fetch"));
    _ = try f.event("foreground", .{});
    const renew = try only(try f.connect("token-2"), "http_request");
    // The host changed the file meanwhile: seen before a byte of it is asked for.
    const switched = try passReply(&f, renew, 200, "{\"pass\":\"secret-2\",\"expires_in_ms\":3600000,\"size\":98566144,\"etag\":\"\\\"v2\\\"\"}");
    try expect((try only(switched, "download_delete")).object.get("restart").?.bool);
    try expectEqual(12, (try fetches(&f, switched)).len);
}

test "a relaunched app keeps saved slices, attaches to running ones and asks for the rest" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.event("background", .{ .grace_ms = 0 });
    const kept = [_]downloads.Span{ .{ .start = 2 * SLICE, .end = 3 * SLICE }, .{ .start = 0, .end = SLICE } };
    const held = [_]downloads.Span{ .{ .start = 11 * SLICE, .end = TOTAL }, .{ .start = SLICE, .end = 2 * SLICE }, .{ .start = 5 * SLICE, .end = 6 * SLICE } };
    const back = try f.startWith("s1", PATH, "system", .{ .total = TOTAL, .validator = ETAG, .saved = &kept, .attached = &held });
    // Bound to the OS's tasks at once, without a connection or a pass.
    const bound = try fetches(&f, back);
    try expectEqual(3, bound.len);
    for (bound, [_]i64{ SLICE, 5 * SLICE, 11 * SLICE }) |part, offset| {
        try expect(part.object.get("attach").?.bool);
        try expectEqual(offset, int(part, "offset"));
        try expectEqual(0, part.object.get("headers").?.array.items.len);
        try eql("", str(part, "url"));
    }
    try expectEqual(2 * SLICE, (try f.view("s1")).received);
    try expectEqual(.downloading, (try f.view("s1")).state);
    // Finished while verde was away; the OS lost another one.
    _ = try save(&f, bound[2]);
    _ = try f.done(bound[1], 5 * SLICE, "cancelled");
    _ = try f.event("foreground", .{});
    const ask = try only(try f.connect("token-2"), "http_request");
    const rest = try fetches(&f, try passReply(&f, ask, 200, PASS_BODY));
    try expectEqual(8, rest.len);
    for (rest) |part| _ = try save(&f, part);
    // An attached task whose pass expired doesn't cost the new pass.
    _ = try f.respond(bound[0], 401, &.{});
    const last = try fetches(&f, try f.done(bound[0], SLICE, "cancelled"));
    try expectEqual(1, last.len);
    _ = try save(&f, last[0]);
    try expectEqual(.finished, (try f.view("s1")).state);

    // All there already: finished without a request.
    const whole = try f.startWith("s2", PATH, "system", .{ .total = SLICE, .validator = ETAG, .saved = &.{.{ .start = 0, .end = SLICE }} });
    try expectEqual(0, count(whole, "http_request"));
    try expectEqual(.finished, (try f.view("s2")).state);

    // A record that can't be of one file is not patched up: start over.
    for ([_]downloads.Resume{
        .{ .total = TOTAL, .saved = &kept },
        .{ .validator = ETAG, .saved = &kept },
        .{ .total = TOTAL, .validator = ETAG, .saved = &kept, .attached = &.{.{ .start = SLICE - 1, .end = 2 * SLICE }} },
        .{ .total = 3 * SLICE - 1, .validator = ETAG, .saved = &kept },
        .{ .total = TOTAL, .validator = ETAG, .saved = &.{.{ .start = 5, .end = 5 }} },
    }) |record| {
        const over = try f.startWith("s3", PATH, "system", record);
        try expect((try only(over, "download_delete")).object.get("restart").?.bool);
        try expectEqual(0, count(over, "download_fetch"));
        try expectEqual(0, (try f.view("s3")).received);
        _ = try f.act("download_cancel", "s3");
        _ = try f.act("download_dismiss", "s3");
    }
}

test "a host too old for passes downloads inside the app and never hands the OS its token" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_]u16{ 404, 405 }, [_][]const u8{ "s1", "s2" }) |status, id| {
        const ask = try only(try f.startWith(id, PATH, "system", null), "http_request");
        const fetch = try only(try passReply(&f, ask, status, "{\"ok\":false,\"error\":\"not_found\"}"), "download_fetch");
        try eql("app", str(fetch, "transport"));
        try eql("Bearer token-1", header(fetch, "Authorization").?);
        try expect(fetch.object.get("end").? == .null);
        const view = try f.view(id);
        try expectEqual(.app, view.transport);
        try expectEqual(.host_too_old, view.fallback.?);
        // Its own connection watches for silence: the timer from the wait for a pass is the last one.
        _ = try f.fire();
        try std.testing.expectError(error.NoRetryTimer, f.fire());
        _ = try f.act("download_cancel", id);
    }
    const video = try only(try f.startWith("s3", "verde-attachment:ws/chat/" ++ RUNTIME ++ "/trip.mp4", "system", null), "download_fetch");
    try eql("https://host.example/api/attachment/video?download=1&workspace_id=ws&thread_id=chat&id=" ++ RUNTIME, str(video, "url"));
    try eql("app", str(video, "transport"));
    try expectEqual(.not_supported, (try f.view("s3")).fallback.?);
    // A gateway with passes that has no such file is not an old one.
    for ([_]struct { u16, []const u8, []const u8 }{ .{ 404, "file_not_found", "not_found" }, .{ 403, "path_outside_workspace", "forbidden" } }, [_][]const u8{ "s4", "s5" }) |case, id| {
        const ask = try only(try f.startWith(id, PATH, "system", null), "http_request");
        const answer = try passReply(&f, ask, case[0], try std.fmt.allocPrint(f.a(), "{{\"ok\":false,\"error\":\"{s}\"}}", .{case[1]}));
        try expectEqual(0, count(answer, "download_fetch"));
        const failed = try f.view(id);
        try eql(case[2], failed.@"error".?.code);
        try expect(failed.fallback == null);
    }
    // Slices saved before the host went back to an old version can't be joined to its stream.
    const parts = try slices(&f, "s6");
    _ = try save(&f, parts[0]);
    f.wall += 60 * 60 * 1000;
    _ = try f.done(parts[1], SLICE, "network");
    const down = try passReply(&f, try only(try f.fire(), "http_request"), 404, "not found\n");
    try expect((try only(down, "download_delete")).object.get("restart").?.bool);
    try expectEqual(0, int(try only(down, "download_fetch"), "offset"));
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

test "sign-out and cancel end every slice of a system download" {
    var f = try Fixture.init();
    defer f.deinit();
    const parts = try slices(&f, "s1");
    const cancelled = try f.act("download_cancel", "s1");
    try expect(!(try only(cancelled, "download_delete")).object.get("restart").?.bool);
    try expectEqual(0, count(try f.respond(parts[0], 200, try sliceAnswer(&f, parts[0], ETAG)), "download_write"));
    _ = try slices(&f, "s2");
    f.serial += 1;
    // The cancelled one is wiped again: its record goes with the host.
    try expectEqual(2, count(try f.event("forget_host", .{ .intent_id = "forget", .host_id = "files" }), "download_delete"));
    try expectEqual(0, f.host.state.downloads.entries.len);
}

const h_auth = @import("auth.zig");
