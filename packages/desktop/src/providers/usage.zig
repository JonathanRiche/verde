//! Provider-neutral plan usage (`providers.usage`) built from each provider's
//! own turn-free usage read. Parsers keep only what the provider reported and
//! tolerate missing, null, retyped, or renamed fields: an unfamiliar shape
//! yields fewer windows or an `error` status, never a crash. Everything is
//! allocated in the caller's arena.

const std = @import("std");
const headless = @import("headless");

const protocol = headless.providers_protocol;
pub const ProviderUsage = protocol.ProviderUsage;
pub const UsageWindow = protocol.UsageWindow;
pub const UsageCredits = protocol.UsageCredits;
pub const Status = protocol.UsageStatus;
pub const Provider = headless.provider_types.Provider;

/// Longest provider-supplied line kept for `message`, `note`, and labels.
const MAX_LINE_BYTES: usize = 200;
/// Providers list a handful of windows; a runaway payload is cut here.
const MAX_WINDOWS: usize = 16;
const MINUTES_PER_DAY: i64 = 24 * 60;
const MINUTES_PER_WEEK: i64 = 7 * MINUTES_PER_DAY;

/// Display order of the Usage view.
pub const display_order = [_]Provider{ .claude, .codex, .cursor, .opencode, .pi, .fx, .grok, .antigravity, .muse, .custom_acp };

pub fn providerLabel(provider: Provider) []const u8 {
    return switch (provider) {
        .claude => "Claude",
        .codex => "Codex",
        .cursor => "Cursor",
        .opencode => "OpenCode",
        .pi => "Pi",
        .fx => "FX",
        .grok => "Grok Build",
        .antigravity => "Antigravity",
        .muse => "Muse",
        .custom_acp => "Custom ACP agents",
    };
}

/// Providers whose limits or plan tier Verde reads without running a model turn.
pub fn supportsTurnFreeRead(provider: Provider) bool {
    return provider == .claude or provider == .codex or provider == .antigravity;
}

/// Why no limits are shown for a provider Verde cannot read turn-free.
pub fn unsupportedMessage(provider: Provider) []const u8 {
    return switch (provider) {
        .claude, .codex => "",
        .cursor => "Cursor shows plan usage only in its own /usage view.",
        .opencode => "OpenCode exposes plan limits only through an experimental API Verde does not read yet.",
        .pi => "Pi reports token and cost totals per session, not plan limits.",
        .fx => "Verde does not read FX usage yet; run `fx usage` in a terminal.",
        .grok => "Grok reports plan usage only through its background service; Verde does not read it yet.",
        .antigravity => "Antigravity shows plan usage only in its own /usage view.",
        .muse => "Verde does not read Muse usage yet; run `muse usage` in a terminal.",
        .custom_acp => "ACP agents report usage only while a turn runs.",
    };
}

/// A row for a provider with nothing to read; static strings only.
pub fn unsupported(provider: Provider) ProviderUsage {
    return .{
        .provider = @tagName(provider),
        .label = providerLabel(provider),
        .status = Status.not_supported,
        .message = unsupportedMessage(provider),
    };
}

/// Builds Antigravity plan metadata from `_meta.antigravity.tier.name`.
pub fn antigravityUsage(arena: std.mem.Allocator, tier_name: ?[]const u8, fetched_at_ms: i64) !ProviderUsage {
    const raw = tier_name orelse return unsupported(.antigravity);
    const plan = try oneLineAlloc(arena, raw);
    if (plan.len == 0) return unsupported(.antigravity);
    return .{
        .provider = "antigravity",
        .label = providerLabel(.antigravity),
        .status = Status.ok,
        .plan = plan,
        .message = "Antigravity shows detailed quota limits in its own /usage view.",
        .fetched_at_ms = fetched_at_ms,
    };
}

/// An `error` row with a one-line reason.
pub fn failure(arena: std.mem.Allocator, provider: Provider, message: []const u8, fetched_at_ms: i64) !ProviderUsage {
    return .{
        .provider = @tagName(provider),
        .label = providerLabel(provider),
        .status = Status.@"error",
        .message = try oneLineAlloc(arena, message),
        .fetched_at_ms = fetched_at_ms,
    };
}

/// One line for a failed read, without internal detail beyond the error name.
pub fn readErrorMessage(buf: []u8, provider: Provider, err: anyerror) []const u8 {
    const name = providerLabel(provider);
    return switch (err) {
        error.Timeout, error.ReadTimeout, error.WouldBlock => std.fmt.bufPrint(buf, "{s} did not answer in time.", .{name}) catch "No answer in time.",
        error.FileNotFound => std.fmt.bufPrint(buf, "The {s} CLI was not found.", .{name}) catch "CLI not found.",
        error.NotConnected, error.ConnectionRefused, error.ConnectionClosed => std.fmt.bufPrint(buf, "Could not reach {s}.", .{name}) catch "Could not reach the provider.",
        else => std.fmt.bufPrint(buf, "Could not read {s} usage ({s}).", .{ name, @errorName(err) }) catch "Could not read usage.",
    };
}

/// "5-hour", "Weekly", "Daily", "30-day": a label from a stated window length.
pub fn windowLabelAlloc(arena: std.mem.Allocator, minutes: i64) ![]const u8 {
    if (minutes == 5 * 60) return "5-hour";
    if (minutes == MINUTES_PER_DAY) return "Daily";
    if (minutes == MINUTES_PER_WEEK) return "Weekly";
    if (minutes <= 0) return "Limit";
    if (@mod(minutes, MINUTES_PER_WEEK) == 0) return std.fmt.allocPrint(arena, "{d}-week", .{@divExact(minutes, MINUTES_PER_WEEK)});
    if (@mod(minutes, MINUTES_PER_DAY) == 0) return std.fmt.allocPrint(arena, "{d}-day", .{@divExact(minutes, MINUTES_PER_DAY)});
    if (@mod(minutes, 60) == 0) return std.fmt.allocPrint(arena, "{d}-hour", .{@divExact(minutes, 60)});
    return std.fmt.allocPrint(arena, "{d}-minute", .{minutes});
}

/// The provider's plan id made readable ("prolite" -> "Pro Lite"). Unknown
/// ids keep their words, title-cased; "unknown" and empty ids are dropped.
pub fn planLabelAlloc(arena: std.mem.Allocator, raw_value: []const u8) !?[]const u8 {
    const raw = std.mem.trim(u8, raw_value, " \t\r\n");
    if (raw.len == 0 or std.ascii.eqlIgnoreCase(raw, "unknown")) return null;
    const known = [_]struct { []const u8, []const u8 }{
        .{ "free", "Free" },             .{ "go", "Go" },            .{ "plus", "Plus" },
        .{ "pro", "Pro" },               .{ "prolite", "Pro Lite" }, .{ "promax", "Pro Max" },
        .{ "max", "Max" },               .{ "team", "Team" },        .{ "business", "Business" },
        .{ "enterprise", "Enterprise" }, .{ "edu", "Edu" },
    };
    for (known) |entry| if (std.ascii.eqlIgnoreCase(raw, entry[0])) return entry[1];
    const out = try arena.alloc(u8, @min(raw.len, MAX_LINE_BYTES));
    var word_start = true;
    for (out, raw[0..out.len]) |*dst, src| {
        const byte: u8 = if (src == '_' or src == '-') ' ' else src;
        dst.* = if (word_start) std.ascii.toUpper(byte) else byte;
        word_start = byte == ' ';
    }
    return out;
}

// Codex: `account/rateLimits/read` and `account/read` on its app-server.

/// Builds Codex usage from the two app-server payloads (either may be the
/// bare result or a JSON-RPC envelope). A missing account payload is
/// tolerated; a missing rate-limit payload is an `error` row.
pub fn codexUsage(arena: std.mem.Allocator, rate_payload: ?[]const u8, account_payload: ?[]const u8, fetched_at_ms: i64) !ProviderUsage {
    var usage: ProviderUsage = .{ .provider = "codex", .label = "Codex", .status = Status.ok, .fetched_at_ms = fetched_at_ms };

    if (account_payload) |bytes| if (resultRoot(parseLoose(arena, bytes))) |root| {
        if (root.object.get("account")) |account| switch (account) {
            .null => {
                usage.status = Status.not_signed_in;
                usage.message = "Sign in to Codex to see plan limits.";
                return usage;
            },
            .object => {
                if (stringField(account, "planType")) |plan| usage.plan = try planLabelAlloc(arena, plan);
                if (stringField(account, "type")) |kind| if (std.ascii.eqlIgnoreCase(kind, "apiKey")) {
                    usage.status = Status.unavailable;
                    usage.message = "Signed in with an API key; plan limits apply to ChatGPT sign-ins.";
                    return usage;
                };
            },
            else => {},
        };
    };

    const root = if (rate_payload) |bytes| resultRoot(parseLoose(arena, bytes)) else null;
    const rate_root = root orelse {
        usage.status = Status.@"error";
        usage.message = "Codex did not return rate limits.";
        return usage;
    };

    var windows: std.ArrayList(UsageWindow) = .empty;
    const main = rate_root.object.get("rateLimits") orelse .null;
    var main_id: ?[]const u8 = null;
    if (main == .object) {
        main_id = stringField(main, "limitId");
        if (usage.plan == null) if (stringField(main, "planType")) |plan| {
            usage.plan = try planLabelAlloc(arena, plan);
        };
        try appendCodexSnapshot(arena, &windows, main, null, "");
        usage.credits = codexCredits(main);
    }
    // Extra meters (e.g. a model-specific limit) beside the default `codex` one.
    if (rate_root.object.get("rateLimitsByLimitId")) |by_id| if (by_id == .object) {
        var it = by_id.object.iterator();
        while (it.next()) |entry| {
            const snapshot = entry.value_ptr.*;
            if (snapshot != .object) continue;
            const id = stringField(snapshot, "limitId") orelse entry.key_ptr.*;
            if (std.mem.eql(u8, id, "codex")) continue;
            if (main_id) |known| if (std.mem.eql(u8, id, known)) continue;
            const scope = stringField(snapshot, "limitName") orelse id;
            const prefix = try std.fmt.allocPrint(arena, "{s}:", .{id});
            try appendCodexSnapshot(arena, &windows, snapshot, scope, prefix);
        }
    };
    usage.windows = windows.items;

    if (rate_root.object.get("rateLimitResetCredits")) |resets| if (integerField(resets, "availableCount")) |count| {
        if (count > 0) usage.message = try std.fmt.allocPrint(arena, "{d} free limit reset{s} available.", .{ count, if (count == 1) "" else "s" });
    };
    if (usage.windows.len == 0 and usage.message == null) usage.message = "Codex reported no limit windows for this account.";
    return usage;
}

fn appendCodexSnapshot(arena: std.mem.Allocator, windows: *std.ArrayList(UsageWindow), snapshot: std.json.Value, scope: ?[]const u8, id_prefix: []const u8) !void {
    const slots = [_]struct { []const u8, []const u8 }{ .{ "primary", "Primary" }, .{ "secondary", "Secondary" } };
    for (slots) |slot| {
        if (windows.items.len >= MAX_WINDOWS) return;
        const window = snapshot.object.get(slot[0]) orelse continue;
        if (window != .object) continue;
        const used = numberField(window, "usedPercent") orelse continue;
        const minutes = integerField(window, "windowDurationMins");
        // Codex resetsAt is Unix seconds (its sibling timestamps are documented so).
        const resets_at_ms: ?i64 = if (integerField(window, "resetsAt")) |seconds| std.math.mul(i64, seconds, 1000) catch null else null;
        const base = if (minutes) |value| try windowLabelAlloc(arena, value) else slot[1];
        const label = if (scope) |name| try std.fmt.allocPrint(arena, "{s} · {s}", .{ base, try oneLineAlloc(arena, name) }) else base;
        try windows.append(arena, .{
            .id = try std.fmt.allocPrint(arena, "{s}{s}", .{ id_prefix, slot[0] }),
            .label = label,
            .used_percent = used,
            .resets_at_ms = resets_at_ms,
            .window_minutes = minutes,
        });
    }
}

fn codexCredits(snapshot: std.json.Value) ?UsageCredits {
    const credits = snapshot.object.get("credits") orelse return null;
    if (credits != .object) return null;
    const unlimited = boolField(credits, "unlimited") orelse false;
    const has_credits = boolField(credits, "hasCredits") orelse false;
    if (!unlimited and !has_credits) return null;
    return .{
        .label = "Credits",
        .unlimited = unlimited,
        .balance = if (unlimited) null else numberField(credits, "balance"),
    };
}

// Claude and any future provider whose reader already emits the neutral
// shape (the provider bridge normalizes Claude's experimental SDK answer).

/// Decodes a neutral usage object, or a bridge line carrying one under
/// `usage`. Fields of the wrong type are dropped one by one; an unreadable
/// payload becomes an `error` row.
pub fn normalizedUsage(arena: std.mem.Allocator, provider: Provider, payload: []const u8, fetched_at_ms: i64) !ProviderUsage {
    const parsed = parseLoose(arena, payload) orelse return failure(arena, provider, "The usage reply was not readable.", fetched_at_ms);
    const value = if (parsed == .object) parsed.object.get("usage") orelse parsed else parsed;
    if (value != .object) return failure(arena, provider, "The usage reply was not readable.", fetched_at_ms);

    var usage: ProviderUsage = .{
        .provider = @tagName(provider),
        .label = providerLabel(provider),
        .status = knownStatus(stringField(value, "status")),
        .fetched_at_ms = fetched_at_ms,
    };
    if (stringField(value, "message")) |message| usage.message = try oneLineAlloc(arena, message);
    if (std.mem.eql(u8, usage.status, Status.@"error") and usage.message == null) usage.message = "The provider reported an unknown usage state.";
    if (stringField(value, "plan")) |plan| usage.plan = try oneLineAlloc(arena, plan);

    var windows: std.ArrayList(UsageWindow) = .empty;
    if (value.object.get("windows")) |list| if (list == .array) for (list.array.items) |item| {
        if (windows.items.len >= MAX_WINDOWS) break;
        if (item != .object) continue;
        const label = stringField(item, "label") orelse continue;
        if (std.mem.trim(u8, label, " \t").len == 0) continue;
        const used = numberField(item, "used_percent") orelse continue;
        try windows.append(arena, .{
            .id = try oneLineAlloc(arena, stringField(item, "id") orelse label),
            .label = try oneLineAlloc(arena, label),
            .used_percent = used,
            .resets_at_ms = integerField(item, "resets_at_ms"),
            .window_minutes = integerField(item, "window_minutes"),
            .severity = if (stringField(item, "severity")) |severity| try oneLineAlloc(arena, severity) else null,
            .active = boolField(item, "active") orelse false,
        });
    };
    usage.windows = windows.items;

    if (value.object.get("credits")) |credits| if (credits == .object) {
        usage.credits = .{
            .label = try oneLineAlloc(arena, stringField(credits, "label") orelse "Extra usage"),
            .enabled = boolField(credits, "enabled"),
            .used = numberField(credits, "used"),
            .limit = numberField(credits, "limit"),
            .balance = numberField(credits, "balance"),
            .currency = if (stringField(credits, "currency")) |currency| try oneLineAlloc(arena, currency) else null,
            .used_percent = numberField(credits, "used_percent"),
            .unlimited = boolField(credits, "unlimited") orelse false,
            .note = if (stringField(credits, "note")) |note| try oneLineAlloc(arena, note) else null,
        };
    };
    return usage;
}

fn knownStatus(value: ?[]const u8) []const u8 {
    const raw = value orelse return Status.@"error";
    const known = [_][]const u8{ Status.ok, Status.not_signed_in, Status.not_supported, Status.unavailable, Status.@"error" };
    for (known) |status| if (std.mem.eql(u8, raw, status)) return status;
    return Status.@"error";
}

// JSON helpers: every accessor answers null for a missing or retyped field.

fn parseLoose(arena: std.mem.Allocator, bytes: []const u8) ?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null;
}

/// The `result` of a JSON-RPC envelope, or the value itself, when an object.
fn resultRoot(maybe_value: ?std.json.Value) ?std.json.Value {
    const value = maybe_value orelse return null;
    if (value != .object) return null;
    if (value.object.get("result")) |result| return if (result == .object) result else null;
    return value;
}

fn stringField(value: std.json.Value, field: []const u8) ?[]const u8 {
    if (value != .object) return null;
    return switch (value.object.get(field) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn boolField(value: std.json.Value, field: []const u8) ?bool {
    if (value != .object) return null;
    return switch (value.object.get(field) orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

fn numberField(value: std.json.Value, field: []const u8) ?f64 {
    if (value != .object) return null;
    const number: f64 = switch (value.object.get(field) orelse return null) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        .number_string, .string => |text| std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

fn integerField(value: std.json.Value, field: []const u8) ?i64 {
    if (value != .object) return null;
    return switch (value.object.get(field) orelse return null) {
        .integer => |int| int,
        .float => |float| if (std.math.isFinite(float) and @abs(float) < 9.0e15) @intFromFloat(@round(float)) else null,
        else => null,
    };
}

/// First line, trimmed and capped at a UTF-8 boundary, copied into `arena`.
fn oneLineAlloc(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const first = std.mem.trim(u8, text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len], " \t");
    var end = @min(first.len, MAX_LINE_BYTES);
    while (end > 0 and end < first.len and (first[end] & 0xC0) == 0x80) end -= 1;
    return arena.dupe(u8, first[0..end]);
}

// Fixtures are trimmed from live turn-free reads; account ids and emails removed.

const CODEX_RATE_LIMITS_FIXTURE =
    \\{"id":2,"result":{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,
    \\"primary":{"usedPercent":1,"windowDurationMins":10080,"resetsAt":1796193923},"secondary":null,
    \\"credits":{"hasCredits":true,"unlimited":false,"balance":"62500.0000000000"},"individualLimit":null,
    \\"spendControlReached":false,"planType":"prolite","rateLimitReachedType":null},
    \\"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"primary":{"usedPercent":1,"windowDurationMins":10080,"resetsAt":1796193923},
    \\"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"62500.0000000000"},"planType":"prolite"}},
    \\"rateLimitResetCredits":{"availableCount":3,"credits":[{"resetType":"codexRateLimits","status":"available","title":"Full reset"}]},
    \\"rateLimitUpsell":null}}
;
const CODEX_ACCOUNT_FIXTURE =
    \\{"id":3,"result":{"account":{"type":"chatgpt","planType":"prolite","workspaceName":null},"requiresOpenaiAuth":true}}
;

test "codex usage reads the live rate-limit shape without inventing windows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const usage = try codexUsage(arena, CODEX_RATE_LIMITS_FIXTURE, CODEX_ACCOUNT_FIXTURE, 42);
    try std.testing.expectEqualStrings(Status.ok, usage.status);
    try std.testing.expectEqualStrings("Pro Lite", usage.plan.?);
    // Only the weekly primary window exists; no 5-hour row is made up.
    try std.testing.expectEqual(@as(usize, 1), usage.windows.len);
    try std.testing.expectEqualStrings("Weekly", usage.windows[0].label);
    try std.testing.expectEqualStrings("primary", usage.windows[0].id);
    try std.testing.expectEqual(@as(f64, 1), usage.windows[0].used_percent.?);
    try std.testing.expectEqual(@as(i64, 1796193923000), usage.windows[0].resets_at_ms.?);
    try std.testing.expectEqual(@as(i64, 10080), usage.windows[0].window_minutes.?);
    try std.testing.expectEqual(@as(f64, 62500), usage.credits.?.balance.?);
    try std.testing.expectEqualStrings("3 free limit resets available.", usage.message.?);
    try std.testing.expectEqual(@as(i64, 42), usage.fetched_at_ms);
}

test "codex usage labels both windows and extra meters from stated lengths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payload =
        \\{"rateLimits":{"limitId":"codex","primary":{"usedPercent":97.5,"windowDurationMins":300,"resetsAt":1000},
        \\"secondary":{"usedPercent":40},"credits":{"hasCredits":false,"unlimited":true},"planType":"self_serve_business_usage_based"},
        \\"rateLimitsByLimitId":{"gpt_x":{"limitId":"gpt_x","limitName":"GPT-X","primary":{"usedPercent":"12","windowDurationMins":4320}}}}
    ;
    const usage = try codexUsage(arena, payload, null, 0);
    try std.testing.expectEqual(@as(usize, 3), usage.windows.len);
    try std.testing.expectEqualStrings("5-hour", usage.windows[0].label);
    try std.testing.expectEqual(@as(i64, 1_000_000), usage.windows[0].resets_at_ms.?);
    try std.testing.expectEqualStrings("Secondary", usage.windows[1].label);
    try std.testing.expect(usage.windows[1].resets_at_ms == null);
    try std.testing.expectEqualStrings("3-day · GPT-X", usage.windows[2].label);
    try std.testing.expectEqualStrings("gpt_x:primary", usage.windows[2].id);
    try std.testing.expect(usage.credits.?.unlimited);
    try std.testing.expectEqualStrings("Self Serve Business Usage Based", usage.plan.?);
}

test "codex usage maps sign-in states and survives renamed or broken payloads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const signed_out = try codexUsage(arena, CODEX_RATE_LIMITS_FIXTURE, "{\"result\":{\"account\":null}}", 0);
    try std.testing.expectEqualStrings(Status.not_signed_in, signed_out.status);
    const api_key = try codexUsage(arena, CODEX_RATE_LIMITS_FIXTURE, "{\"account\":{\"type\":\"apiKey\"}}", 0);
    try std.testing.expectEqualStrings(Status.unavailable, api_key.status);

    const renamed = try codexUsage(arena, "{\"result\":{\"rateLimitsV9\":{}}}", null, 0);
    try std.testing.expectEqualStrings(Status.ok, renamed.status);
    try std.testing.expectEqual(@as(usize, 0), renamed.windows.len);
    try std.testing.expectEqualStrings("Codex reported no limit windows for this account.", renamed.message.?);

    const retyped = try codexUsage(arena, "{\"rateLimits\":{\"primary\":{\"usedPercent\":\"n/a\"},\"secondary\":[1],\"credits\":\"x\"}}", "not json", 0);
    try std.testing.expectEqual(@as(usize, 0), retyped.windows.len);
    try std.testing.expect(retyped.credits == null);

    const missing = try codexUsage(arena, null, CODEX_ACCOUNT_FIXTURE, 0);
    try std.testing.expectEqualStrings(Status.@"error", missing.status);
    const garbage = try codexUsage(arena, "[]", null, 0);
    try std.testing.expectEqualStrings(Status.@"error", garbage.status);
}

/// What the bridge emits for the live Claude capture (see provider_bridge.test.mjs).
const CLAUDE_BRIDGE_FIXTURE =
    \\{"type":"result","usage":{"status":"ok","plan":"Max","windows":[
    \\{"id":"weekly_all","label":"Weekly","used_percent":3,"resets_at_ms":1796230800195,"severity":"normal","active":true},
    \\{"id":"weekly_scoped:fable","label":"Weekly · Fable","used_percent":2,"resets_at_ms":1796230800196,"severity":"normal","active":false}],
    \\"credits":{"label":"Extra usage","enabled":false,"used":0,"limit":200,"currency":"CAD","used_percent":0,"note":"Out of credits"}}}
;

test "normalized usage decodes the bridge's Claude answer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const usage = try normalizedUsage(arena, .claude, CLAUDE_BRIDGE_FIXTURE, 7);
    try std.testing.expectEqualStrings("claude", usage.provider);
    try std.testing.expectEqualStrings(Status.ok, usage.status);
    try std.testing.expectEqualStrings("Max", usage.plan.?);
    try std.testing.expectEqual(@as(usize, 2), usage.windows.len);
    try std.testing.expectEqualStrings("Weekly · Fable", usage.windows[1].label);
    try std.testing.expect(usage.windows[0].active);
    try std.testing.expectEqualStrings("normal", usage.windows[0].severity.?);
    try std.testing.expectEqual(@as(f64, 200), usage.credits.?.limit.?);
    try std.testing.expectEqualStrings("CAD", usage.credits.?.currency.?);
    try std.testing.expectEqual(false, usage.credits.?.enabled.?);
}

test "normalized usage tolerates unknown states, retyped fields, and junk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const future = try normalizedUsage(arena, .claude, "{\"status\":\"throttled_v2\",\"windows\":[{\"label\":\"Weekly\",\"used_percent\":5}]}", 0);
    try std.testing.expectEqualStrings(Status.@"error", future.status);
    try std.testing.expect(future.message != null);

    const mixed = try normalizedUsage(arena, .claude,
        \\{"status":"ok","plan":7,"windows":[{"label":"","used_percent":1},{"label":"A","used_percent":"x"},{"label":"B"},7,
        \\{"label":"5-hour\nsecond line","used_percent":12.5,"resets_at_ms":"soon","active":"yes"}],"credits":[]}
    , 0);
    try std.testing.expectEqualStrings(Status.ok, mixed.status);
    try std.testing.expect(mixed.plan == null);
    try std.testing.expectEqual(@as(usize, 1), mixed.windows.len);
    try std.testing.expectEqualStrings("5-hour", mixed.windows[0].label);
    try std.testing.expect(mixed.windows[0].resets_at_ms == null);
    try std.testing.expect(!mixed.windows[0].active);
    try std.testing.expect(mixed.credits == null);

    const junk = try normalizedUsage(arena, .claude, "Traceback: boom", 0);
    try std.testing.expectEqualStrings(Status.@"error", junk.status);
    const wrong_root = try normalizedUsage(arena, .claude, "{\"usage\":[1,2]}", 0);
    try std.testing.expectEqualStrings(Status.@"error", wrong_root.status);
}

test "usage window and plan labels come from what the provider stated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("5-hour", try windowLabelAlloc(arena, 300));
    try std.testing.expectEqualStrings("Weekly", try windowLabelAlloc(arena, 10080));
    try std.testing.expectEqualStrings("Daily", try windowLabelAlloc(arena, 1440));
    try std.testing.expectEqualStrings("30-day", try windowLabelAlloc(arena, 43200));
    try std.testing.expectEqualStrings("2-week", try windowLabelAlloc(arena, 20160));
    try std.testing.expectEqualStrings("2-hour", try windowLabelAlloc(arena, 120));
    try std.testing.expectEqualStrings("90-minute", try windowLabelAlloc(arena, 90));
    try std.testing.expectEqualStrings("Max", (try planLabelAlloc(arena, "max")).?);
    try std.testing.expect((try planLabelAlloc(arena, "unknown")) == null);
    try std.testing.expectEqualStrings("Edu Plus", (try planLabelAlloc(arena, "edu_plus")).?);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Claude did not answer in time.", readErrorMessage(&buf, .claude, error.Timeout));
}

test "usage oneLineAlloc keeps the first line and never splits a UTF-8 sequence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("first", try oneLineAlloc(arena, "  first \nsecond"));
    const long = "·" ** 150; // 300 bytes of two-byte sequences
    const cut = try oneLineAlloc(arena, long);
    try std.testing.expect(cut.len <= MAX_LINE_BYTES);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}
