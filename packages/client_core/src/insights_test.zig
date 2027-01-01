//! Machines & Usage insights fixture harness and stateless `insights_merge` tests.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const insights = @import("insights.zig");
const rendering = @import("rendering.zig");
const headless = @import("headless");
const usage_view = headless.usage_view;
const ip = headless.insights_protocol;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;

const config =
    \\{"api_version":1,"host_id":"studio","label":"Studio","https_url":"https://studio.example","wss_url":"wss://studio.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":9}
;

const all_caps: []const []const u8 = &.{
    ip.HOST_METRICS_CAPABILITY,
    headless.protocol.PROVIDERS_USAGE_CAPABILITY,
    ip.USAGE_SUMMARY_CAPABILITY,
};

const read_scopes: []const []const u8 = &.{"runtime:read"};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1,

    fn init(scopes: []const []const u8, caps: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.auth.profile_loaded = false;
        tx.state.auth.credential = .{
            .runtime_id = "0123456789abcdef0123456789abcdef",
            .device_id = "fixture",
            .device_credential = "fixture",
            .scopes = scopes,
        };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        tx.state.rpc.runtime_capabilities = caps;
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
        var v = try h.parseLimit(f.a(), try h.encode(f.a(), payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1_790_000_000_000 + f.now });
        return h.parseLimit(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()), h.MAX_HTTP_INPUT);
    }

    fn intent(f: *Fixture, tag: []const u8, payload: anytype) ![]const u8 {
        var v = try h.parseLimit(f.a(), try h.encode(f.a(), payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        const id = try std.fmt.allocPrint(f.a(), "intent-{d}", .{f.serial});
        f.serial += 1;
        try v.object.put(f.a(), "intent_id", .{ .string = id });
        _ = try f.event(tag, v);
        return id;
    }

    fn pending(f: *Fixture, method: []const u8) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) {
            n += 1;
        };
        return n;
    }

    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return call;
        return error.MissingRequest;
    }

    fn params(f: *Fixture, method: []const u8) !V {
        const call = try f.find(method);
        const bytes = try @import("auth.zig").decode64(f.a(), call.body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }

    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !V {
        return f.event("http_response", .{
            .effect_id = call.effect_id,
            .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}),
            .status = 200,
            .headers = .{},
            .body_base64 = try rpc.encodeBase64(f.a(), body),
            .@"error" = @as(?u8, null),
        });
    }

    fn reply(f: *Fixture, method: []const u8, result: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result }));
    }

    fn reject(f: *Fixture, method: []const u8, code: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = "rejected" } }));
    }

    fn view(f: *Fixture) !V {
        const q = try h.parse(f.a(), try f.host.query("insights", f.a()));
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
    }

    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }

    fn failed(f: *Fixture, id: []const u8) ![]const u8 {
        const op = try f.receipt(id);
        try eql("failed", op.state);
        return op.@"error".?.code;
    }
};

const metrics_json =
    \\{"runtime_id":"rt-studio","sampled_at_ms":1790000100000,"os":"linux","arch":"x86_64","server_version":"0.4.2",
    \\ "cpu":{"used_percent":23.5,"cores":16},
    \\ "memory":{"used_bytes":12800000000,"total_bytes":24000000000,"limited":false},
    \\ "disks":[{"id":"home","label":"Home","available_bytes":51300000000,"total_bytes":500000000000}],
    \\ "agents":{"working":2,"waiting":1,"queued":0,"terminal_known":true}}
;

const limits_json =
    \\{"runtime_id":"rt-studio","generated_at_ms":1790000101000,"providers":[
    \\  {"provider":"codex","label":"Codex","status":"ok","plan":"Plus","account_key":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    \\   "fetched_at_ms":1790000101000,"stale":false,
    \\   "windows":[{"id":"primary","label":"5-hour","used_percent":28,"resets_at_ms":1790009101000,"window_minutes":300}]}
    \\]}
;

const measured_json =
    \\{"runtime_id":"rt-studio","generated_at_ms":1790000102000,"since_ms":1789000000000,"from_ms":1789395302000,"to_ms":1790000102000,
    \\ "totals":{"turns":10,"turns_measured":9,"turns_partial":1,"turns_with_cost":4,"input":10000,"output":2500,"cache_read":4000,"cache_write":500,"reasoning":800,
    \\   "cost":[{"basis":"estimated","currency":"USD","micros":1250000}]},
    \\ "models":[{"provider":"claude","model":"opus","totals":{"turns":4,"turns_measured":4,"turns_partial":0,"turns_with_cost":4,"input":6000,"output":1500,"cache_read":4000,"cache_write":500,"reasoning":0,"cost":[{"basis":"estimated","currency":"USD","micros":1250000}]}}],
    \\ "series":[{"start_ms":1789900000000,"provider":"claude","tokens":12000,"cost_estimated_micros":1250000,"cost_reported_micros":0}]}
;

test "insights_refresh fans out all three per-host RPCs with exact timeouts and decodes InsightsView" {
    var f = try Fixture.init(read_scopes, all_caps);
    defer f.deinit();

    const id = try f.intent("insights_refresh", .{
        .parts = "all",
        .range = "7d",
        .tz_offset_min = -300,
        .refresh = true,
    });
    try eql("pending", (try f.receipt(id)).state);

    // Verify exact per-RPC timeouts and parameters.
    const m_call = try f.find("host.metrics");
    const l_call = try f.find("providers.usage");
    const s_call = try f.find("usage.summary");
    try expect(m_call.timeout_ms == insights.METRICS_TIMEOUT_MS);
    try expect(l_call.timeout_ms == insights.LIMITS_TIMEOUT_MS);
    try expect(s_call.timeout_ms == insights.SUMMARY_TIMEOUT_MS);

    try expect(p.yes(p.get(try f.params("providers.usage"), "refresh")));
    const sp = try f.params("usage.summary");
    try eql("7d", p.s(sp, "range"));
    try expect(p.num(p.get(sp, "tz_offset_min")).? == -300);

    var v = try f.view();
    try expect(p.yes(p.get(v, "metrics_pending")));
    try expect(p.yes(p.get(v, "limits_pending")));
    try expect(p.yes(p.get(v, "measured_pending")));
    try expect(p.yes(p.get(v, "can_read")));
    const sup = p.get(v, "supported");
    try expect(p.yes(p.get(sup, "metrics")));
    try expect(p.yes(p.get(sup, "limits")));
    try expect(p.yes(p.get(sup, "measured")));

    // Duplicate identical refresh coalesces without sending extra RPCs.
    const dup = try f.intent("insights_refresh", .{ .parts = "all", .range = "7d", .tz_offset_min = -300, .refresh = true });
    try eql("succeeded", (try f.receipt(dup)).state);
    try expect(f.pending("host.metrics") == 1);
    try expect(f.pending("providers.usage") == 1);
    try expect(f.pending("usage.summary") == 1);

    _ = try f.reply("host.metrics", metrics_json);
    try eql("pending", (try f.receipt(id)).state);
    _ = try f.reply("providers.usage", limits_json);
    try eql("pending", (try f.receipt(id)).state);
    _ = try f.reply("usage.summary", measured_json);
    try eql("succeeded", (try f.receipt(id)).state);

    v = try f.view();
    try expect(!p.yes(p.get(v, "metrics_pending")));
    try expect(!p.yes(p.get(v, "limits_pending")));
    try expect(!p.yes(p.get(v, "measured_pending")));
    try expect(!p.yes(p.get(v, "metrics_stale")));
    try expect(!p.yes(p.get(v, "limits_stale")));
    try expect(!p.yes(p.get(v, "measured_stale")));
    try expect(p.get(v, "metrics_failure") == .null);
    try expect(p.get(v, "limits_failure") == .null);
    try expect(p.get(v, "measured_failure") == .null);
    try expect(p.num(p.get(v, "metrics_fetched_at_ms")).? == 1_790_000_100_000);
    try expect(p.num(p.get(v, "limits_fetched_at_ms")).? == 1_790_000_101_000);
    try expect(p.num(p.get(v, "measured_fetched_at_ms")).? == 1_790_000_102_000);
    try eql("rt-studio", p.s(p.get(v, "metrics"), "runtime_id"));
    try expect(p.rows(p.get(v, "limits")).len == 1);
    try expect(p.num(p.get(p.get(p.get(v, "measured"), "totals"), "turns")).? == 10);
}

test "older hosts omit unsupported capabilities without firing unsupported RPCs" {
    // Only providers.usage.v1 supported: metrics & measured stay false and never fire.
    var partial = try Fixture.init(read_scopes, &.{headless.protocol.PROVIDERS_USAGE_CAPABILITY});
    defer partial.deinit();

    const v0 = try partial.view();
    const sup = p.get(v0, "supported");
    try expect(!p.yes(p.get(sup, "metrics")));
    try expect(p.yes(p.get(sup, "limits")));
    try expect(!p.yes(p.get(sup, "measured")));

    const id = try partial.intent("insights_refresh", .{ .parts = "all" });
    try eql("pending", (try partial.receipt(id)).state);
    try expect(partial.pending("host.metrics") == 0);
    try expect(partial.pending("providers.usage") == 1);
    try expect(partial.pending("usage.summary") == 0);

    _ = try partial.reply("providers.usage", limits_json);
    try eql("succeeded", (try partial.receipt(id)).state);
    try expect(p.rows(p.get(try partial.view(), "limits")).len == 1);

    // Asking specifically for an unsupported part fails locally with unsupported and no RPC.
    const metrics_only = try partial.intent("insights_refresh", .{ .parts = "metrics" });
    try eql("unsupported", try partial.failed(metrics_only));
    try expect(partial.pending("host.metrics") == 0);

    // Host with zero insights capabilities fails all cleanly with no RPCs.
    var legacy = try Fixture.init(read_scopes, &.{"core.snapshot.v1"});
    defer legacy.deinit();
    const all_id = try legacy.intent("insights_refresh", .{ .parts = "all" });
    try eql("unsupported", try legacy.failed(all_id));
    try expect(legacy.host.state.rpc.calls.len == 0);
}

test "offline hosts preserve last good view as stale and sign-out clears data" {
    var f = try Fixture.init(read_scopes, all_caps);
    defer f.deinit();

    _ = try f.intent("insights_refresh", .{ .parts = "all" });
    _ = try f.reply("host.metrics", metrics_json);
    _ = try f.reply("providers.usage", limits_json);
    _ = try f.reply("usage.summary", measured_json);

    // Network drops -> cached values remain intact with stale=true and fetched_at_ms preserved.
    _ = try f.event("network_changed", .{ .available = false, .network_id = "" });
    const v_off = try f.view();
    try expect(p.yes(p.get(v_off, "metrics_stale")));
    try expect(p.yes(p.get(v_off, "limits_stale")));
    try expect(p.yes(p.get(v_off, "measured_stale")));
    try expect(p.num(p.get(v_off, "metrics_fetched_at_ms")).? == 1_790_000_100_000);
    try expect(p.num(p.get(v_off, "limits_fetched_at_ms")).? == 1_790_000_101_000);
    try expect(p.num(p.get(v_off, "measured_fetched_at_ms")).? == 1_790_000_102_000);
    try eql("rt-studio", p.s(p.get(v_off, "metrics"), "runtime_id"));
    try expect(p.rows(p.get(v_off, "limits")).len == 1);

    // Refresh while offline fails cleanly without losing data.
    const off_id = try f.intent("insights_refresh", .{ .parts = "all" });
    try eql("offline", try f.failed(off_id));
    try eql("rt-studio", p.s(p.get(try f.view(), "metrics"), "runtime_id"));

    // Sign-out wipes cached state.
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.auth.credential = null;
    insights.observe(&tx);
    try expect(tx.state.insights.view.metrics == null);
    try expect(tx.state.insights.view.limits.len == 0);
    try expect(tx.state.insights.view.measured == null);
}

test "scope enforcement, validation, partial failure, and filter superseding" {
    // Missing runtime:read scope denies locally without RPC.
    var no_scope = try Fixture.init(&.{"chat:read"}, all_caps);
    defer no_scope.deinit();
    try expect(!p.yes(p.get(try no_scope.view(), "can_read")));
    const denied = try no_scope.intent("insights_refresh", .{ .parts = "all" });
    try eql("insufficient_scope", try no_scope.failed(denied));
    try expect(no_scope.host.state.rpc.calls.len == 0);

    // Invalid parameters fail locally without RPC.
    var f = try Fixture.init(read_scopes, all_caps);
    defer f.deinit();
    try eql("invalid_parts", try f.failed(try f.intent("insights_refresh", .{ .parts = "bogus" })));
    try eql("invalid_range", try f.failed(try f.intent("insights_refresh", .{ .parts = "measured", .range = "99d" })));
    try eql("invalid_tz_offset", try f.failed(try f.intent("insights_refresh", .{ .parts = "measured", .tz_offset_min = 999 })));
    try expect(f.host.state.rpc.calls.len == 0);

    // Filter change supersedes an in-flight usage.summary call.
    const r1 = try f.intent("insights_refresh", .{ .parts = "measured", .range = "7d" });
    try eql("7d", p.s(try f.params("usage.summary"), "range"));
    const r2 = try f.intent("insights_refresh", .{ .parts = "measured", .range = "30d", .provider = "claude" });
    try eql("succeeded", (try f.receipt(r1)).state);
    try eql("pending", (try f.receipt(r2)).state);
    try expect(f.pending("usage.summary") == 1);
    const sp = try f.params("usage.summary");
    try eql("30d", p.s(sp, "range"));
    try eql("claude", p.s(sp, "provider"));
    _ = try f.reply("usage.summary", measured_json);
    try eql("succeeded", (try f.receipt(r2)).state);

    // Partial failure with the same filter preserves previous data as stale and surfaces failure on that part.
    const mix = try f.intent("insights_refresh", .{ .parts = "all", .range = "30d", .provider = "claude" });
    _ = try f.reply("host.metrics", metrics_json);
    _ = try f.reject("providers.usage", "timeout");
    _ = try f.reply("usage.summary", "{\"broken\":true}");
    try eql("succeeded", (try f.receipt(mix)).state);
    const v = try f.view();
    try expect(p.get(v, "metrics_failure") == .null);
    try eql("timeout", p.s(p.get(v, "limits_failure"), "code"));
    try eql("invalid_measured", p.s(p.get(v, "measured_failure"), "code"));
    try expect(p.yes(p.get(v, "measured_stale")));
    try expect(p.num(p.get(p.get(p.get(v, "measured"), "totals"), "turns")).? == 10);
}

test "vc_render_query insights_merge deduplicates shared accounts, flags null keys, collapses duplicate runtimes, separates costs, and computes pace" {
    const a = std.testing.allocator;
    const now: i64 = 1_790_000_000_000;
    const w5h_ms: i64 = 300 * 60_000;
    const shared_key = usage_view.accountKeyHex("codex", "acct-shared");

    const req = try std.fmt.allocPrint(a,
        \\{{
        \\  "utility": "insights_merge",
        \\  "now_ms": {d},
        \\  "range": "7d",
        \\  "hosts": [
        \\    {{
        \\      "runtime_id": "rt-a",
        \\      "profile_id": "p-a",
        \\      "label": "Studio",
        \\      "limits_state": "ok",
        \\      "measured_state": "ok",
        \\      "last_ok_ms": {d},
        \\      "limits": [
        \\        {{"provider": "codex", "label": "Codex", "status": "ok", "plan": "Plus", "account_key": "{s}", "fetched_at_ms": {d}, "stale": false,
        \\          "windows": [{{"id": "primary", "label": "5-hour", "used_percent": 30.0, "resets_at_ms": {d}, "window_minutes": 300}}]}},
        \\        {{"provider": "antigravity", "label": "Antigravity", "status": "ok", "account_key": null, "fetched_at_ms": {d}, "stale": false,
        \\          "windows": [{{"id": "w1", "label": "5-hour", "used_percent": 80.0, "resets_at_ms": {d}, "window_minutes": 300}}]}}
        \\      ],
        \\      "measured": {{
        \\        "runtime_id": "rt-a", "generated_at_ms": {d}, "since_ms": {d}, "to_ms": {d},
        \\        "totals": {{"turns": 5, "turns_measured": 5, "turns_partial": 0, "turns_with_cost": 2, "input": 1000, "output": 500, "cache_read": 0, "cache_write": 0, "reasoning": 0,
        \\          "cost": [{{"basis": "estimated", "currency": "USD", "micros": 250000}}]}},
        \\        "models": [{{"provider": "claude", "model": "opus", "totals": {{"turns": 5, "turns_measured": 5, "turns_partial": 0, "turns_with_cost": 2, "input": 1000, "output": 500, "cache_read": 0, "cache_write": 0, "reasoning": 0,
        \\          "cost": [{{"basis": "estimated", "currency": "USD", "micros": 250000}}]}}}}],
        \\        "series": [{{"start_ms": {d}, "provider": "claude", "tokens": 1500, "cost_estimated_micros": 250000, "cost_reported_micros": 0}}]
        \\      }}
        \\    }},
        \\    {{
        \\      "runtime_id": "rt-a",
        \\      "profile_id": "p-a-dup",
        \\      "label": "Studio duplicate",
        \\      "limits_state": "ok",
        \\      "measured_state": "ok",
        \\      "last_ok_ms": {d},
        \\      "limits": [],
        \\      "measured": {{
        \\        "runtime_id": "rt-a", "generated_at_ms": {d}, "since_ms": {d}, "to_ms": {d},
        \\        "totals": {{"turns": 5, "turns_measured": 5, "turns_partial": 0, "turns_with_cost": 2, "input": 1000, "output": 500, "cache_read": 0, "cache_write": 0, "reasoning": 0,
        \\          "cost": [{{"basis": "estimated", "currency": "USD", "micros": 250000}}]}},
        \\        "models": [], "series": []
        \\      }}
        \\    }},
        \\    {{
        \\      "runtime_id": "rt-b",
        \\      "profile_id": "p-b",
        \\      "label": "Build box",
        \\      "limits_state": "ok",
        \\      "measured_state": "ok",
        \\      "last_ok_ms": {d},
        \\      "limits": [
        \\        {{"provider": "codex", "label": "Codex", "status": "ok", "plan": "Plus", "account_key": "{s}", "fetched_at_ms": {d}, "stale": false,
        \\          "windows": [{{"id": "primary", "label": "5-hour", "used_percent": 20.0, "resets_at_ms": {d}, "window_minutes": 300}},
        \\                      {{"id": "monthly", "label": "Monthly", "used_percent": 40.0, "resets_at_ms": {d}, "window_minutes": 43200}}]}},
        \\        {{"provider": "antigravity", "label": "Antigravity", "status": "ok", "account_key": null, "fetched_at_ms": {d}, "stale": false,
        \\          "windows": [{{"id": "w1", "label": "5-hour", "used_percent": 95.0, "resets_at_ms": {d}, "window_minutes": 300}}]}}
        \\      ],
        \\      "measured": {{
        \\        "runtime_id": "rt-b", "generated_at_ms": {d}, "since_ms": {d}, "to_ms": {d},
        \\        "totals": {{"turns": 3, "turns_measured": 3, "turns_partial": 0, "turns_with_cost": 3, "input": 2000, "output": 1000, "cache_read": 0, "cache_write": 0, "reasoning": 0,
        \\          "cost": [{{"basis": "reported", "currency": "USD", "micros": 500000}}]}},
        \\        "models": [{{"provider": "claude", "model": "opus", "totals": {{"turns": 3, "turns_measured": 3, "turns_partial": 0, "turns_with_cost": 3, "input": 2000, "output": 1000, "cache_read": 0, "cache_write": 0, "reasoning": 0,
        \\          "cost": [{{"basis": "reported", "currency": "USD", "micros": 500000}}]}}}}],
        \\        "series": [{{"start_ms": {d}, "provider": "claude", "tokens": 3000, "cost_estimated_micros": 0, "cost_reported_micros": 500000}}]
        \\      }}
        \\    }}
        \\  ]
        \\}}
    , .{
        now,
        now - 1_000,
        shared_key,
        now - 5_000,
        now + @divTrunc(w5h_ms, 2),
        now - 4_000,
        now + @divTrunc(w5h_ms, 2),
        now,
        now - 86_400_000,
        now,
        now - 3_600_000,
        // Duplicate rt-a (older)
        now - 9_000,
        now,
        now - 86_400_000,
        now,
        // rt-b (fresher codex read)
        now - 500,
        shared_key,
        now - 1_000,
        now + @divTrunc(w5h_ms, 2),
        now + 10 * 86_400_000,
        now - 1_000,
        now - 1_000, // reset passed -> reset_due
        now,
        now - 172_800_000,
        now,
        now - 3_600_000,
    });
    defer a.free(req);

    const raw = try rendering.renderQueryJson(a, req);
    defer a.free(raw);

    // Raw account_key hash must never appear in the merged output.
    try expect(std.mem.indexOf(u8, raw, &shared_key) == null);

    var parsed = try std.json.parseFromSlice(struct {
        api_version: u32,
        data: ip.UsageOverviewResult,
        @"error": ?h.LocalError,
    }, a, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try expect(parsed.value.@"error" == null);
    const overview = parsed.value.data;

    // Duplicate rt-a collapsed -> 2 unique hosts, not 3.
    try expect(overview.hosts.len == 2);
    try expect(overview.measured.hosts_total == 2);
    try expect(overview.measured.hosts_reporting == 2);

    // Measured totals summed across rt-a and rt-b only once each (1000+2000 input, 500+1000 output).
    try expect(overview.measured.totals.turns == 8);
    try expect(overview.measured.totals.input == 3000);
    try expect(overview.measured.totals.output == 1500);

    // Reported and estimated costs stay strictly separated.
    try expect(overview.measured.totals.cost.len == 2);
    try eql("estimated", overview.measured.totals.cost[0].basis);
    try expect(overview.measured.totals.cost[0].micros == 250_000);
    try eql("reported", overview.measured.totals.cost[1].basis);
    try expect(overview.measured.totals.cost[1].micros == 500_000);

    // Shared Codex account merged to 1 row using fresher rt-b read (20% used, under pace; monthly has null pace).
    // Two null-key Antigravity accounts kept separate with shared_uncertain = true.
    try expect(overview.limits.len == 3);
    const codex = overview.limits[0];
    try eql("codex-1", codex.account_id);
    try expect(!codex.shared_uncertain);
    try expect(codex.machines.len == 2);
    try expect(codex.windows.len == 2);
    try expect(codex.windows[0].used_percent.? == 20.0);
    try eql(ip.PaceStatus.under, codex.windows[0].pace.?);
    try expect(codex.windows[1].pace == null);

    const ag1 = overview.limits[1];
    const ag2 = overview.limits[2];
    try expect(ag1.shared_uncertain and ag2.shared_uncertain);
    try expect(ag1.machines.len == 1 and ag2.machines.len == 1);
    try eql(ip.PaceStatus.ahead, ag1.windows[0].pace.?);
    try eql(ip.PaceStatus.reset_due, ag2.windows[0].pace.?);
}

test "non-finite floats are nulled and CPU percent is clamped at ingest" {
    var f = try Fixture.init(read_scopes, all_caps);
    defer f.deinit();

    // Non-finite CPU used_percent (1e400 -> +inf) nulls cpu instead of breaking JSON encoding.
    _ = try f.intent("insights_refresh", .{ .parts = "metrics" });
    _ = try f.reply("host.metrics",
        \\{"runtime_id":"rt-studio","sampled_at_ms":1790000100000,"os":"linux","arch":"x86_64",
        \\ "cpu":{"used_percent":1e400,"cores":8}}
    );
    var v = try f.view();
    try expect(p.get(p.get(v, "metrics"), "cpu") == .null);

    // Out-of-range finite CPU used_percent is clamped to 0..100.
    _ = try f.intent("insights_refresh", .{ .parts = "metrics" });
    _ = try f.reply("host.metrics",
        \\{"runtime_id":"rt-studio","sampled_at_ms":1790000100001,"os":"linux","arch":"x86_64",
        \\ "cpu":{"used_percent":185.5,"cores":8}}
    );
    v = try f.view();
    const cpu_hi = p.get(p.get(v, "metrics"), "cpu");
    try expect(cpu_hi != .null);
    const hi_val = p.get(cpu_hi, "used_percent");
    try expect((if (hi_val == .float) hi_val.float else @as(f64, @floatFromInt(hi_val.integer))) == 100.0);

    _ = try f.intent("insights_refresh", .{ .parts = "metrics" });
    _ = try f.reply("host.metrics",
        \\{"runtime_id":"rt-studio","sampled_at_ms":1790000100002,"os":"linux","arch":"x86_64",
        \\ "cpu":{"used_percent":-12.5,"cores":8}}
    );
    v = try f.view();
    const cpu_lo = p.get(p.get(v, "metrics"), "cpu");
    const lo_val = p.get(cpu_lo, "used_percent");
    try expect((if (lo_val == .float) lo_val.float else @as(f64, @floatFromInt(lo_val.integer))) == 0.0);

    // Non-finite floats in provider limits and credits are nulled cleanly.
    _ = try f.intent("insights_refresh", .{ .parts = "limits" });
    _ = try f.reply("providers.usage",
        \\{"runtime_id":"rt-studio","generated_at_ms":1790000101000,"providers":[
        \\  {"provider":"codex","label":"Codex","status":"ok","fetched_at_ms":1790000101000,
        \\   "windows":[{"id":"primary","label":"5-hour","used_percent":1e400,"elapsed_percent":-1e400}],
        \\   "credits":{"label":"Extra","used":1e400,"limit":-1e400,"balance":1e400,"used_percent":1e400,"currency":"USD"}}
        \\]}
    );
    v = try f.view();
    const lims = p.rows(p.get(v, "limits"));
    try expect(lims.len == 1);
    const win = p.rows(p.get(lims[0], "windows"))[0];
    try expect(p.get(win, "used_percent") == .null);
    try expect(p.get(win, "elapsed_percent") == .null);
    const cred = p.get(lims[0], "credits");
    try expect(p.get(cred, "used") == .null);
    try expect(p.get(cred, "limit") == .null);
    try expect(p.get(cred, "balance") == .null);
    try expect(p.get(cred, "used_percent") == .null);
}

test "changing measured range or filter clears old cached measured totals immediately" {
    var f = try Fixture.init(read_scopes, all_caps);
    defer f.deinit();

    // Load 7d measured totals first.
    _ = try f.intent("insights_refresh", .{ .parts = "measured", .range = "7d" });
    _ = try f.reply("usage.summary", measured_json);
    var v = try f.view();
    try eql("7d", p.s(v, "measured_range"));
    try expect(p.get(v, "measured") != .null);
    try expect(p.num(p.get(v, "measured_fetched_at_ms")).? == 1_790_000_102_000);

    // Switch to 30d: old 7d totals and timestamp must clear immediately while 30d is pending.
    const r30 = try f.intent("insights_refresh", .{ .parts = "measured", .range = "30d" });
    v = try f.view();
    try eql("30d", p.s(v, "measured_range"));
    try expect(p.yes(p.get(v, "measured_pending")));
    try expect(p.get(v, "measured") == .null);
    try expect(p.num(p.get(v, "measured_fetched_at_ms")).? == 0);
    try expect(!p.yes(p.get(v, "measured_stale")));
    try expect(p.get(v, "measured_failure") == .null);

    // Even if 30d fails, old 7d totals must not reappear.
    _ = try f.reject("usage.summary", "timeout");
    try eql("timeout", try f.failed(r30));
    v = try f.view();
    try expect(p.get(v, "measured") == .null);
    try expect(!p.yes(p.get(v, "measured_stale")));
    try eql("timeout", p.s(p.get(v, "measured_failure"), "code"));

    // Load 30d, then switch provider filter -> clears unfiltered 30d totals immediately.
    _ = try f.intent("insights_refresh", .{ .parts = "measured", .range = "30d" });
    _ = try f.reply("usage.summary", measured_json);
    try expect(p.get(try f.view(), "measured") != .null);

    _ = try f.intent("insights_refresh", .{ .parts = "measured", .range = "30d", .provider = "claude" });
    v = try f.view();
    try eql("claude", p.s(v, "measured_provider"));
    try expect(p.get(v, "measured") == .null);
    try expect(p.num(p.get(v, "measured_fetched_at_ms")).? == 0);
}
