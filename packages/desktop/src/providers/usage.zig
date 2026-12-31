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
    return provider == .claude or provider == .codex or provider == .antigravity or provider == .fx or provider == .grok;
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

/// Builds Antigravity usage from `agy usage --json` (agy 1.5.22+) and optional
/// plan/tier metadata from `_meta.antigravity.tier.name`.
pub fn antigravityUsage(
    arena: std.mem.Allocator,
    usage_payload: ?[]const u8,
    tier_name: ?[]const u8,
    fetched_at_ms: i64,
) !ProviderUsage {
    var result: ProviderUsage = .{
        .provider = "antigravity",
        .label = providerLabel(.antigravity),
        .status = Status.ok,
        .fetched_at_ms = fetched_at_ms,
    };
    if (tier_name) |raw| {
        const plan = try oneLineAlloc(arena, raw);
        if (plan.len > 0) result.plan = plan;
    }

    var windows: std.ArrayList(UsageWindow) = .empty;
    if (usage_payload) |bytes| {
        if (parseLoose(arena, bytes)) |root| if (root == .object) {
            if (root.object.get("command")) |cmd| if (cmd == .object) {
                if (cmd.object.get("data")) |data| if (data == .object) {
                    if (data.object.get("groups")) |groups| if (groups == .array) {
                        for (groups.array.items, 0..) |group, g_idx| {
                            if (group != .object) continue;
                            const group_name = stringField(group, "name");
                            const buckets = group.object.get("buckets") orelse continue;
                            if (buckets != .array) continue;
                            for (buckets.array.items, 0..) |bucket, b_idx| {
                                if (windows.items.len >= MAX_WINDOWS) break;
                                if (bucket != .object) continue;
                                const remaining_raw = numberField(bucket, "remaining_fraction") orelse continue;
                                const remaining = std.math.clamp(remaining_raw, 0.0, 1.0);
                                const used_pct = @round((1.0 - remaining) * 1000.0) / 10.0;
                                const win_kind = stringField(bucket, "window") orelse "";
                                const mins: ?i64 = if (std.mem.eql(u8, win_kind, "5h"))
                                    5 * 60
                                else if (std.mem.eql(u8, win_kind, "weekly"))
                                    MINUTES_PER_WEEK
                                else if (std.mem.eql(u8, win_kind, "daily"))
                                    MINUTES_PER_DAY
                                else
                                    null;
                                const base = if (mins) |m|
                                    try windowLabelAlloc(arena, m)
                                else if (stringField(bucket, "name")) |n|
                                    try oneLineAlloc(arena, n)
                                else
                                    "Limit";
                                const label = if (group_name) |gn| blk: {
                                    const clean_gn = try oneLineAlloc(arena, gn);
                                    break :blk if (clean_gn.len > 0)
                                        try std.fmt.allocPrint(arena, "{s} · {s}", .{ base, clean_gn })
                                    else
                                        base;
                                } else base;
                                const id = if (stringField(bucket, "id")) |raw_id|
                                    try oneLineAlloc(arena, raw_id)
                                else
                                    try std.fmt.allocPrint(arena, "agy:{d}:{d}", .{ g_idx, b_idx });
                                const resets_at_ms = if (stringField(bucket, "reset_time")) |rt|
                                    parseIso8601UtcMs(rt)
                                else
                                    null;
                                try windows.append(arena, .{
                                    .id = id,
                                    .label = label,
                                    .used_percent = used_pct,
                                    .resets_at_ms = resets_at_ms,
                                    .window_minutes = mins,
                                });
                            }
                        }
                    };
                };
            };
        };
    }

    result.windows = windows.items;
    if (result.windows.len == 0) {
        if (result.plan == null) return unsupported(.antigravity);
        result.message = "Antigravity shows detailed quota limits in its own /usage view.";
    }
    return result;
}

/// Builds Grok Build plan metadata from `authenticate` `_meta.subscription_tier`.
pub fn grokUsage(arena: std.mem.Allocator, plan_tier: ?[]const u8, fetched_at_ms: i64) !ProviderUsage {
    const raw = plan_tier orelse return unsupported(.grok);
    const plan = try oneLineAlloc(arena, raw);
    if (plan.len == 0) return unsupported(.grok);
    return .{
        .provider = "grok",
        .label = providerLabel(.grok),
        .status = Status.ok,
        .plan = plan,
        .message = "Grok Build shows detailed quota limits in its own /usage view.",
        .fetched_at_ms = fetched_at_ms,
    };
}

/// Builds FX usage from `fx usage --json` and `fx credits --json` payloads.
/// Supports AI Gateway (credits, Token Pass, budget), Codex (ChatGPT plan
/// windows), and Grok (allowance, product shares, prepaid/on-demand credits).
pub fn fxUsage(arena: std.mem.Allocator, usage_payload: ?[]const u8, credits_payload: ?[]const u8, fetched_at_ms: i64) !ProviderUsage {
    var result: ProviderUsage = .{
        .provider = "fx",
        .label = providerLabel(.fx),
        .status = Status.ok,
        .fetched_at_ms = fetched_at_ms,
    };
    const usage_root = if (usage_payload) |bytes| parseLoose(arena, bytes) else null;
    const credits_root = if (credits_payload) |bytes| parseLoose(arena, bytes) else null;
    const usage_obj = if (usage_root) |val| (if (val == .object) val else null) else null;
    const credits_obj = if (credits_root) |val| (if (val == .object) val else null) else null;

    if (usage_obj == null and credits_obj == null) {
        return failure(arena, .fx, "FX did not return usage or credits.", fetched_at_ms);
    }

    var windows: std.ArrayList(UsageWindow) = .empty;
    var has_credits_data = false;

    if (credits_obj) |credits| {
        if (stringField(credits, "error") == null) {
            if (stringField(credits, "plan")) |plan_raw| {
                result.plan = try planLabelAlloc(arena, plan_raw);
            }
            const balance = numberField(credits, "balance");
            const used = numberField(credits, "used");
            var token_pass_remaining: ?f64 = null;
            var token_pass_note: ?[]const u8 = null;
            if (credits.object.get("token_pass")) |tp| if (tp == .object) {
                token_pass_remaining = numberField(tp, "remaining");
                if (stringField(tp, "resets_at")) |resets_at| {
                    const clean = try oneLineAlloc(arena, resets_at);
                    if (clean.len > 0) token_pass_note = try std.fmt.allocPrint(arena, "Token Pass resets {s}", .{clean});
                }
            };
            if (token_pass_remaining != null) {
                result.credits = .{
                    .label = "Token Pass",
                    .balance = token_pass_remaining,
                    .used = used,
                    .currency = "USD",
                    .note = token_pass_note,
                };
                has_credits_data = true;
            } else if (balance != null or used != null) {
                result.credits = .{
                    .label = "AI Gateway",
                    .balance = balance,
                    .used = used,
                    .currency = "USD",
                };
                has_credits_data = true;
            }
        }
    }

    if (usage_obj) |u| {
        const source = stringField(u, "source") orelse "ai_gateway";
        const u_status = stringField(u, "status") orelse "ready";
        const reason = stringField(u, "reason");
        if (integerField(u, "fetched_at_ms")) |ms| {
            if (ms > 0) result.fetched_at_ms = ms;
        }

        if (std.mem.eql(u8, u_status, "unavailable")) {
            if (!has_credits_data) {
                if (reason) |r| {
                    if (std.mem.eql(u8, r, "no_gateway_sign_in")) {
                        result.status = Status.not_signed_in;
                        result.message = "Sign in to FX (`fx login`) to see usage and credits.";
                        return result;
                    } else if (std.mem.eql(u8, r, "refresh_needed")) {
                        result.status = Status.not_signed_in;
                        result.message = "FX sign-in expired; run `fx login` or send a message to refresh.";
                        return result;
                    } else if (std.mem.eql(u8, r, "no_team")) {
                        result.status = Status.unavailable;
                        result.message = "Select a Vercel team (`fx teams`) to see AI Gateway usage.";
                        return result;
                    }
                }
                result.status = Status.unavailable;
                result.message = "Usage is unavailable for the active FX provider.";
                return result;
            }
        } else if (std.mem.eql(u8, u_status, "failed")) {
            if (!has_credits_data) {
                if (reason) |r| if (std.mem.eql(u8, r, "refused")) {
                    result.status = Status.not_signed_in;
                    result.message = "FX sign-in was refused; run `fx login`.";
                    return result;
                };
                return failure(arena, .fx, "Could not read FX usage.", result.fetched_at_ms);
            }
        }

        if (std.mem.eql(u8, source, "chatgpt")) {
            result.label = "ChatGPT plan via FX";
            if (u.object.get("codex")) |codex_val| if (codex_val == .object) {
                if (stringField(codex_val, "plan")) |plan_raw| {
                    result.plan = try planLabelAlloc(arena, plan_raw);
                }
                if (codex_val.object.get("limits")) |limits_val| if (limits_val == .array) {
                    for (limits_val.array.items, 0..) |limit_item, idx| {
                        if (limit_item != .object) continue;
                        const name = stringField(limit_item, "name");
                        const scope: ?[]const u8 = if (name) |n| (if (n.len > 0 and !std.ascii.eqlIgnoreCase(n, "codex")) n else null) else null;
                        const slots = [_]struct { []const u8, []const u8 }{ .{ "primary", "Primary" }, .{ "secondary", "Secondary" } };
                        for (slots) |slot| {
                            if (windows.items.len >= MAX_WINDOWS) break;
                            const win = limit_item.object.get(slot[0]) orelse continue;
                            if (win != .object) continue;
                            const used_pct = numberField(win, "used_percent") orelse continue;
                            const secs = integerField(win, "window_seconds");
                            const mins: ?i64 = if (secs) |s| (if (s > 0) @divTrunc(s, 60) else null) else null;
                            const base = if (mins) |m| try windowLabelAlloc(arena, m) else slot[1];
                            const label = if (scope) |sc| try std.fmt.allocPrint(arena, "{s} · {s}", .{ base, try oneLineAlloc(arena, sc) }) else base;
                            try windows.append(arena, .{
                                .id = try std.fmt.allocPrint(arena, "codex:{d}:{s}", .{ idx, slot[0] }),
                                .label = label,
                                .used_percent = used_pct,
                                .resets_at_ms = integerField(win, "resets_at_ms"),
                                .window_minutes = mins,
                            });
                        }
                    }
                };
                if (codex_val.object.get("credits")) |c| if (c == .object) {
                    const unlimited = boolField(c, "unlimited") orelse false;
                    const has_c = boolField(c, "has_credits") orelse false;
                    if (unlimited or has_c) {
                        result.credits = .{
                            .label = "Credits",
                            .unlimited = unlimited,
                            .balance = if (unlimited) null else numberField(c, "balance"),
                        };
                        has_credits_data = true;
                    }
                };
            };
        } else if (std.mem.eql(u8, source, "grok")) {
            if (u.object.get("grok")) |grok_val| if (grok_val == .object) {
                if (grok_val.object.get("settings")) |settings| if (settings == .object) {
                    if (stringField(settings, "plan")) |plan_raw| {
                        result.plan = try oneLineAlloc(arena, plan_raw);
                    }
                };
                if (numberField(grok_val, "used_percent")) |used_pct| {
                    const period = stringField(grok_val, "period") orelse "";
                    const label: []const u8 = if (std.mem.eql(u8, period, "weekly"))
                        "Weekly"
                    else if (std.mem.eql(u8, period, "monthly"))
                        "Monthly"
                    else
                        "Allowance";
                    try windows.append(arena, .{
                        .id = "grok:allowance",
                        .label = label,
                        .used_percent = used_pct,
                        .resets_at_ms = integerField(grok_val, "resets_at_ms"),
                        .window_minutes = if (std.mem.eql(u8, period, "weekly")) MINUTES_PER_WEEK else if (std.mem.eql(u8, period, "monthly")) 30 * MINUTES_PER_DAY else null,
                    });
                }
                if (grok_val.object.get("products")) |products| if (products == .array) {
                    for (products.array.items, 0..) |prod, idx| {
                        if (windows.items.len >= MAX_WINDOWS) break;
                        if (prod != .object) continue;
                        const name = stringField(prod, "name") orelse continue;
                        const used_pct = numberField(prod, "used_percent") orelse continue;
                        try windows.append(arena, .{
                            .id = try std.fmt.allocPrint(arena, "grok:product:{d}", .{idx}),
                            .label = try oneLineAlloc(arena, name),
                            .used_percent = used_pct,
                        });
                    }
                };
                const prepaid = integerField(grok_val, "prepaid_cents");
                const od_used = integerField(grok_val, "on_demand_used_cents");
                const od_cap = integerField(grok_val, "on_demand_cap_cents");
                if (prepaid != null or od_used != null or od_cap != null) {
                    result.credits = .{
                        .label = if (od_cap != null and od_cap.? > 0) "Pay as you go" else "Credits",
                        .balance = if (prepaid) |c| @as(f64, @floatFromInt(c)) / 100.0 else null,
                        .used = if (od_used) |c| @as(f64, @floatFromInt(c)) / 100.0 else null,
                        .limit = if (od_cap) |c| (if (c > 0) @as(f64, @floatFromInt(c)) / 100.0 else null) else null,
                        .currency = "USD",
                    };
                    has_credits_data = true;
                }
            };
        } else {
            // AI Gateway usage: optional budget window + period spend.
            if (u.object.get("budget")) |budget_val| if (budget_val == .object) {
                const limit = numberField(budget_val, "limit");
                const spent = numberField(budget_val, "spent");
                if (limit != null and spent != null and limit.? > 0) {
                    const period = stringField(budget_val, "period") orelse "monthly";
                    const label: []const u8 = if (std.mem.eql(u8, period, "daily"))
                        "Daily budget"
                    else if (std.mem.eql(u8, period, "weekly"))
                        "Weekly budget"
                    else
                        "Monthly budget";
                    try windows.append(arena, .{
                        .id = "gateway:budget",
                        .label = label,
                        .used_percent = (spent.? / limit.?) * 100.0,
                        .window_minutes = if (std.mem.eql(u8, period, "daily")) MINUTES_PER_DAY else if (std.mem.eql(u8, period, "weekly")) MINUTES_PER_WEEK else 30 * MINUTES_PER_DAY,
                    });
                }
            };
            if (!has_credits_data) {
                if (u.object.get("totals")) |totals| if (totals == .object) {
                    if (numberField(totals, "cost")) |cost| {
                        result.credits = .{
                            .label = "AI Gateway (month)",
                            .used = cost,
                            .currency = "USD",
                        };
                        has_credits_data = true;
                    }
                };
            }
        }
    }

    result.windows = windows.items;
    if (result.windows.len == 0 and result.credits == null and result.plan == null and result.message == null) {
        if (credits_obj) |credits| {
            if (stringField(credits, "error")) |err_msg| {
                return failure(arena, .fx, err_msg, result.fetched_at_ms);
            }
        }
        result.message = "FX reported no usage windows or credits for this account.";
    }
    return result;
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
    var account_id: ?[]const u8 = null;

    if (account_payload) |bytes| if (resultRoot(parseLoose(arena, bytes))) |root| {
        if (stringField(root, "accountId")) |id| if (id.len > 0) {
            account_id = id;
        };
        if (root.object.get("account")) |account| switch (account) {
            .null => {
                usage.status = Status.not_signed_in;
                usage.message = "Sign in to Codex to see plan limits.";
                return usage;
            },
            .object => {
                if (stringField(account, "accountId") orelse stringField(account, "id")) |id| if (id.len > 0) {
                    account_id = id;
                };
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

    if (stringField(rate_root, "accountId")) |id| if (id.len > 0) {
        account_id = id;
    };

    var windows: std.ArrayList(UsageWindow) = .empty;
    const main = rate_root.object.get("rateLimits") orelse .null;
    var main_id: ?[]const u8 = null;
    if (main == .object) {
        if (stringField(main, "accountId")) |id| if (id.len > 0) {
            account_id = id;
        };
        main_id = stringField(main, "limitId");
        if (usage.plan == null) if (stringField(main, "planType")) |plan| {
            usage.plan = try planLabelAlloc(arena, plan);
        };
        try appendCodexSnapshot(arena, &windows, main, null, "");
        usage.credits = codexCredits(main) orelse try codexIndividualLimit(arena, main);
    }
    if (account_id) |raw_id| {
        const trimmed = std.mem.trim(u8, raw_id, " \t\r\n");
        if (trimmed.len > 0) {
            const hashed = headless.usage_view.accountKeyHex("codex", trimmed);
            usage.account_key = try arena.dupe(u8, &hashed);
        }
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

/// Parses Codex `individualLimit` spend cap as `UsageCredits` when present.
fn codexIndividualLimit(arena: std.mem.Allocator, snapshot: std.json.Value) !?UsageCredits {
    const ind = snapshot.object.get("individualLimit") orelse return null;
    if (ind != .object) return null;
    const used_cents = numberField(ind, "usedCents") orelse numberField(ind, "used_cents");
    const limit_cents = numberField(ind, "limitCents") orelse numberField(ind, "limit_cents");
    const used = numberField(ind, "used") orelse
        numberField(ind, "usedAmount") orelse
        numberField(ind, "spent") orelse
        (if (used_cents) |c| c / 100.0 else null);
    const limit = numberField(ind, "limit") orelse
        numberField(ind, "limitAmount") orelse
        numberField(ind, "cap") orelse
        numberField(ind, "max") orelse
        (if (limit_cents) |c| c / 100.0 else null);
    const balance = numberField(ind, "balance") orelse
        numberField(ind, "remaining") orelse
        numberField(ind, "remainingAmount") orelse
        (if (limit != null and used != null) @max(0.0, limit.? - used.?) else null);
    const used_percent = numberField(ind, "usedPercent") orelse
        numberField(ind, "used_percent") orelse
        (if (limit != null and used != null and limit.? > 0.0) (used.? / limit.?) * 100.0 else null);
    if (used == null and limit == null and balance == null and used_percent == null) return null;

    const currency: ?[]const u8 = if (stringField(ind, "currency")) |cur|
        try oneLineAlloc(arena, cur)
    else if (used_cents != null or limit_cents != null)
        "USD"
    else
        null;
    const reached = boolField(ind, "reached") orelse boolField(snapshot, "spendControlReached") orelse false;
    return .{
        .label = "Spend cap",
        .enabled = boolField(ind, "enabled"),
        .used = used,
        .limit = limit,
        .balance = balance,
        .currency = currency,
        .used_percent = used_percent,
        .note = if (reached) "Spend cap reached" else null,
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
    if (stringField(value, "account_key")) |raw_key| {
        const clean = try oneLineAlloc(arena, raw_key);
        if (clean.len > 0) usage.account_key = clean;
    }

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

/// Parses RFC3339 UTC timestamps (`YYYY-MM-DDTHH:MM:SSZ` or with `.fffZ`)
/// into Unix epoch milliseconds.
fn parseIso8601UtcMs(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 20) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or s[13] != ':' or s[16] != ':') return null;
    if (s[s.len - 1] != 'Z' and s[s.len - 1] != 'z') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u32, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u32, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour < 0 or hour > 23 or minute < 0 or minute > 59 or second < 0 or second > 60) return null;
    // Howard Hinnant civil-to-days algorithm relative to 1970-01-01.
    const y: i64 = year - @as(i64, if (month <= 2) 1 else 0);
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doy: i64 = @divTrunc(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    const days: i64 = era * 146097 + doe - 719468;
    const secs: i64 = days * 86400 + hour * 3600 + minute * 60 + second;
    return secs * 1000;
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
    const long = repeatString("·", 150); // 300 bytes of two-byte sequences
    const cut = try oneLineAlloc(arena, long);
    try std.testing.expect(cut.len <= MAX_LINE_BYTES);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "fx usage reads AI Gateway Token Pass, Codex limits, Grok limits, and sign-out states" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const gw_usage =
        \\{"kind":"usage","schema_version":2,"source":"ai_gateway","period":"month","status":"ready","reason":null,"fetched_at_ms":1000,
        \\"budget":{"limit":100.0,"spent":25.0,"period":"monthly"},"totals":{"cost":25.0},"models":[],"codex":null,"grok":null}
    ;
    const gw_credits =
        \\{"kind":"credits","balance":"42.50","used":"25.00","plan":"pro","token_pass":{"remaining":"75.00","resets_at":"2026-12-31"}}
    ;
    const gw = try fxUsage(arena, gw_usage, gw_credits, 500);
    try std.testing.expectEqualStrings(Status.ok, gw.status);
    try std.testing.expectEqualStrings("Pro", gw.plan.?);
    try std.testing.expectEqual(@as(usize, 1), gw.windows.len);
    try std.testing.expectEqualStrings("Monthly budget", gw.windows[0].label);
    try std.testing.expectEqual(@as(f64, 25.0), gw.windows[0].used_percent.?);
    try std.testing.expectEqualStrings("Token Pass", gw.credits.?.label);
    try std.testing.expectEqual(@as(f64, 75.0), gw.credits.?.balance.?);
    try std.testing.expectEqualStrings("Token Pass resets 2026-12-31", gw.credits.?.note.?);

    const codex_usage_json =
        \\{"kind":"usage","schema_version":2,"source":"chatgpt","period":"month","status":"ready","reason":null,"fetched_at_ms":2000,
        \\"budget":null,"totals":{},"models":[],"codex":{"plan":"plus","limits":[{"name":"codex","primary":{"used_percent":40,"window_seconds":18000,"resets_at_ms":9000}}],"credits":{"has_credits":false,"unlimited":true,"balance":null}},"grok":null}
    ;
    const cx = try fxUsage(arena, codex_usage_json, null, 500);
    try std.testing.expectEqualStrings(Status.ok, cx.status);
    try std.testing.expectEqualStrings("ChatGPT plan via FX", cx.label);
    try std.testing.expectEqualStrings("Plus", cx.plan.?);
    try std.testing.expectEqual(@as(usize, 1), cx.windows.len);
    try std.testing.expectEqualStrings("5-hour", cx.windows[0].label);
    try std.testing.expect(cx.credits.?.unlimited);

    const grok_usage_json =
        \\{"kind":"usage","schema_version":2,"source":"grok","period":"month","status":"ready","reason":null,"fetched_at_ms":3000,
        \\"budget":null,"totals":{},"models":[],"codex":null,"grok":{"used_percent":15,"period":"weekly","resets_at_ms":8000,"products":[{"name":"grok build","used_percent":12}],"prepaid_cents":500,"on_demand_used_cents":125,"on_demand_cap_cents":2000,"settings":{"plan":"SuperGrok Heavy"}}}
    ;
    const gk = try fxUsage(arena, grok_usage_json, null, 500);
    try std.testing.expectEqualStrings(Status.ok, gk.status);
    try std.testing.expectEqualStrings("SuperGrok Heavy", gk.plan.?);
    try std.testing.expectEqual(@as(usize, 2), gk.windows.len);
    try std.testing.expectEqualStrings("Weekly", gk.windows[0].label);
    try std.testing.expectEqualStrings("grok build", gk.windows[1].label);
    try std.testing.expectEqual(@as(f64, 5.0), gk.credits.?.balance.?);
    try std.testing.expectEqual(@as(f64, 1.25), gk.credits.?.used.?);
    try std.testing.expectEqual(@as(f64, 20.0), gk.credits.?.limit.?);

    const signed_out = try fxUsage(arena, "{\"kind\":\"usage\",\"status\":\"unavailable\",\"reason\":\"no_gateway_sign_in\"}", null, 500);
    try std.testing.expectEqualStrings(Status.not_signed_in, signed_out.status);

    const unavailable_no_reason = try fxUsage(arena, "{\"kind\":\"usage\",\"status\":\"unavailable\"}", null, 500);
    try std.testing.expectEqualStrings(Status.unavailable, unavailable_no_reason.status);

    const broken = try fxUsage(arena, null, null, 500);
    try std.testing.expectEqualStrings(Status.@"error", broken.status);
}

test "antigravity usage parses agy usage --json buckets and grok usage reads plan tier" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(?i64, 0), parseIso8601UtcMs("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1709251199000), parseIso8601UtcMs("2024-02-29T23:59:59Z"));
    try std.testing.expectEqual(@as(?i64, 1797271289000), parseIso8601UtcMs("2026-12-14T18:01:29Z"));
    try std.testing.expectEqual(@as(?i64, 1796886133000), parseIso8601UtcMs("2026-12-10T07:02:13Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIso8601UtcMs("not-a-timestamp"));

    const agy_json =
        \\{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
        \\{"name":"Gemini Models","buckets":[
        \\{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.15,"reset_time":"2026-12-14T18:01:29Z"},
        \\{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.82,"reset_time":"2026-12-10T07:02:13Z"}]},
        \\{"name":"Claude and GPT models","buckets":[
        \\{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.64,"reset_time":"2026-12-16T16:25:22Z"},
        \\{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}
    ;
    const agy = try antigravityUsage(arena, agy_json, "Google AI Ultra", 77);
    try std.testing.expectEqualStrings(Status.ok, agy.status);
    try std.testing.expectEqualStrings("Google AI Ultra", agy.plan.?);
    try std.testing.expect(agy.message == null);
    try std.testing.expectEqual(@as(usize, 4), agy.windows.len);
    try std.testing.expectEqualStrings("gemini-weekly", agy.windows[0].id);
    try std.testing.expectEqualStrings("Weekly · Gemini Models", agy.windows[0].label);
    try std.testing.expectEqual(@as(f64, 85.0), agy.windows[0].used_percent.?);
    try std.testing.expectEqual(@as(i64, 1797271289000), agy.windows[0].resets_at_ms.?);
    try std.testing.expectEqual(@as(i64, MINUTES_PER_WEEK), agy.windows[0].window_minutes.?);
    try std.testing.expectEqualStrings("5-hour · Gemini Models", agy.windows[1].label);
    try std.testing.expectEqual(@as(f64, 18.0), agy.windows[1].used_percent.?);
    try std.testing.expectEqual(@as(f64, 0.0), agy.windows[3].used_percent.?);
    try std.testing.expect(agy.windows[3].resets_at_ms == null);

    // Fallback for older agy without `usage --json`: tier-only still works.
    const legacy_agy = try antigravityUsage(arena, null, "Google AI Pro", 88);
    try std.testing.expectEqualStrings(Status.ok, legacy_agy.status);
    try std.testing.expectEqualStrings("Google AI Pro", legacy_agy.plan.?);
    try std.testing.expectEqual(@as(usize, 0), legacy_agy.windows.len);
    try std.testing.expect(legacy_agy.message != null);

    // Grok plan tier from authenticate response.
    const gk = try grokUsage(arena, "SuperGrok", 99);
    try std.testing.expectEqualStrings("grok", gk.provider);
    try std.testing.expectEqualStrings("Grok Build", gk.label);
    try std.testing.expectEqualStrings(Status.ok, gk.status);
    try std.testing.expectEqualStrings("SuperGrok", gk.plan.?);

    const gk_none = try grokUsage(arena, null, 99);
    try std.testing.expectEqualStrings(Status.not_supported, gk_none.status);
}

test "codex usage hashes accountId into account_key and maps individualLimit spend cap as credits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload =
        \\{"result":{"accountId":"acct_987654","rateLimits":{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1000},
        \\"credits":{"hasCredits":false,"unlimited":false},"individualLimit":{"enabled":true,"used":40.5,"limit":100.0,"currency":"USD"},
        \\"spendControlReached":false,"planType":"team"}}}
    ;
    const usage = try codexUsage(arena, payload, null, 123);
    const expected_key = headless.usage_view.accountKeyHex("codex", "acct_987654");
    try std.testing.expectEqualStrings(&expected_key, usage.account_key.?);
    // Raw accountId must never leak into account_key.
    try std.testing.expect(!std.mem.eql(u8, "acct_987654", usage.account_key.?));

    const cap = usage.credits.?;
    try std.testing.expectEqualStrings("Spend cap", cap.label);
    try std.testing.expectEqual(true, cap.enabled.?);
    try std.testing.expectEqual(@as(f64, 40.5), cap.used.?);
    try std.testing.expectEqual(@as(f64, 100.0), cap.limit.?);
    try std.testing.expectEqual(@as(f64, 59.5), cap.balance.?);
    try std.testing.expectEqualStrings("USD", cap.currency.?);
    try std.testing.expectEqual(@as(f64, 40.5), cap.used_percent.?);
}

test "normalized usage preserves bridge hashed account_key and window_minutes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload =
        \\{"type":"result","usage":{"status":"ok","plan":"Max","account_key":"0123456789abcdef0123456789abcdef",
        \\"windows":[{"id":"weekly_all","label":"Weekly","used_percent":12.5,"resets_at_ms":1796230800000,"window_minutes":10080,"active":true}]}}
    ;
    const usage = try normalizedUsage(arena, .claude, payload, 99);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", usage.account_key.?);
    try std.testing.expectEqual(@as(?i64, 10080), usage.windows[0].window_minutes);
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}
