//! Durable measured-usage ledger for daemon-executed chat turns (`turn_usage`,
//! `turn_usage_baseline`, `turn_usage_meta`).
//!
//! Tables are created at store open with no `PRAGMA user_version` bump so older
//! daemons can still open the database. Rows are kept separate from `chat_turns`
//! because snapshot deletion removes workspace/turn rows while spent tokens
//! remain spent.
//!
//! Accounting invariants:
//! - Every provider run writes at least one row (with `tokens_state = 'unavailable'`
//!   when nothing was reported) so the UI can show coverage ("38 of 41 turns").
//! - `querySummary` counts only rows whose `origin_runtime_id` equals this
//!   host's `runtime_id`, so restored/copied databases never double-count.
//! - Zero cost with non-zero tokens becomes `cost_basis = 'unavailable'` and
//!   `cost_micros = null` (subscription and unknown-price turns are indistinguishable).
//! - Negative or impossible values (e.g. `reasoning > output`) become `null`,
//!   never clamped to look plausible.
//! - Reported and estimated costs stay separate, and distinct currencies stay
//!   separate; they are never added together.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const platform_runtime = @import("platform_runtime");

const insights = headless.insights_protocol;
const provider_types = headless.provider_types;

const log = std.log.scoped(.daemon_turn_usage);

pub const TurnUsage = provider_types.TurnUsage;
pub const CostBasis = provider_types.TurnCostBasis;

/// Slack applied to Claude's pre-turn session `lastModified` timestamp when
/// checking whether a resumed session was used outside Verde since the last
/// recorded baseline.
pub const USED_ELSEWHERE_SLACK_MS: i64 = 10_000;

/// Retention window for per-thread cumulative baselines.
pub const BASELINE_RETENTION_MS: i64 = 90 * std.time.ms_per_day;

pub const TokensState = enum {
    measured,
    partial,
    unavailable,

    pub fn asText(self: TokensState) []const u8 {
        return switch (self) {
            .measured => "measured",
            .partial => "partial",
            .unavailable => "unavailable",
        };
    }

    pub fn fromText(text: []const u8) TokensState {
        if (std.mem.eql(u8, text, "measured")) return .measured;
        if (std.mem.eql(u8, text, "partial")) return .partial;
        return .unavailable;
    }
};

pub fn costBasisText(basis: CostBasis) []const u8 {
    return switch (basis) {
        .reported => insights.CostBasis.reported,
        .estimated => insights.CostBasis.estimated,
        .unavailable => insights.CostBasis.unavailable,
    };
}

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists turn_usage (
    \\  turn_id text not null,
    \\  run integer not null,
    \\  model text not null default '',
    \\  origin_runtime_id text not null,
    \\  provider text not null,
    \\  workspace_id text not null,
    \\  local_thread_id text not null,
    \\  started_at_ms integer not null,
    \\  finished_at_ms integer not null,
    \\  status text not null,
    \\  tokens_state text not null check (tokens_state in ('measured','partial','unavailable')),
    \\  input_tokens integer, output_tokens integer,
    \\  cache_read_tokens integer, cache_write_tokens integer, reasoning_tokens integer,
    \\  cost_micros integer, currency text,
    \\  cost_basis text not null check (cost_basis in ('reported','estimated','unavailable')),
    \\  primary key (turn_id, run, model)
    \\);
    \\create index if not exists turn_usage_time_idx on turn_usage(finished_at_ms, provider);
    \\create table if not exists turn_usage_baseline (
    \\  provider text not null, provider_thread_id text not null, model text not null,
    \\  input_tokens integer, output_tokens integer,
    \\  cache_read_tokens integer, cache_write_tokens integer, cost_micros integer,
    \\  recorded_at_ms integer not null,
    \\  primary key (provider, provider_thread_id, model)
    \\);
    \\create table if not exists turn_usage_meta (id integer primary key check (id=1), since_ms integer not null);
;

/// Creates the side ledger tables and seeds `turn_usage_meta.since_ms` once.
/// Never bumps `PRAGMA user_version`.
pub fn initialize(conn: zqlite.Conn) !void {
    try initializeAt(conn, platform_runtime.unixTimestampMs());
}

/// Deterministic variant of `initialize` for unit tests.
pub fn initializeAt(conn: zqlite.Conn, now_ms: i64) !void {
    try conn.execNoArgs(SCHEMA_SQL);
    try conn.exec(
        "insert or ignore into turn_usage_meta (id, since_ms) values (1, ?1)",
        .{now_ms},
    );
}

/// Returns the persisted `since_ms` timestamp (0 when not initialized).
pub fn readSinceMs(conn: zqlite.Conn) i64 {
    const row = (conn.row("select since_ms from turn_usage_meta where id = 1", .{}) catch return 0) orelse return 0;
    defer row.deinit();
    return row.int(0);
}

const Mutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *Mutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

const Entry = struct {
    model: []u8,
    input: ?i64 = null,
    output: ?i64 = null,
    cache_read: ?i64 = null,
    cache_write: ?i64 = null,
    reasoning: ?i64 = null,
    cost_micros: ?i64 = null,
    currency: []u8,
    cost_basis: CostBasis = .unavailable,
    coverage: TurnUsage.Coverage = .all_models,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.model);
        allocator.free(self.currency);
    }

    fn totalTokens(self: Entry) i64 {
        var total: i64 = 0;
        if (self.input) |v| if (v > 0) {
            total +|= v;
        };
        if (self.output) |v| if (v > 0) {
            total +|= v;
        };
        if (self.cache_read) |v| if (v > 0) {
            total +|= v;
        };
        if (self.cache_write) |v| if (v > 0) {
            total +|= v;
        };
        return total;
    }

    fn hasAnyTokenField(self: Entry) bool {
        return self.input != null or
            self.output != null or
            self.cache_read != null or
            self.cache_write != null;
    }

    fn isAllZero(self: Entry) bool {
        const zeroOrNull = struct {
            fn f(v: ?i64) bool {
                return if (v) |x| x <= 0 else true;
            }
        }.f;
        return zeroOrNull(self.input) and
            zeroOrNull(self.output) and
            zeroOrNull(self.cache_read) and
            zeroOrNull(self.cache_write) and
            zeroOrNull(self.reasoning) and
            zeroOrNull(self.cost_micros);
    }
};

/// Lock-safe accumulator attached to an in-flight `ChatTurn` run.
///
/// Providers feed `TurnUsage` events via `on_usage`; `recordTurnRun` resolves
/// and persists the accumulated usage once when the provider call returns.
pub const TurnUsageAccumulator = struct {
    mutex: Mutex = .{},
    /// Deduplicated `.add` entries accumulated per model.
    add_entries: std.ArrayListUnmanaged(Entry) = .empty,
    /// Dedup keys already applied for `.add` mode.
    add_keys: std.StringHashMapUnmanaged(void) = .empty,
    /// Latest `.turn_total` entries with `coverage == .all_models` (e.g. Codex).
    turn_total_all: std.ArrayListUnmanaged(Entry) = .empty,
    /// Latest `.turn_total` entries with `coverage == .main_only` (e.g. Claude `result.usage` fallback).
    turn_total_main: std.ArrayListUnmanaged(Entry) = .empty,
    turn_total_main_batch_key: ?[]u8 = null,
    /// Latest `.session_total` snapshot per model (e.g. Claude `result.modelUsage`).
    session_total_entries: std.ArrayListUnmanaged(Entry) = .empty,
    session_total_batch_key: ?[]u8 = null,
    /// Pre-turn session modification time (Unix ms) reported via `setSessionLastModifiedMs`
    /// or encoded as `;lm=<ms>` in `TurnUsage.key`.
    session_last_modified_ms: ?i64 = null,
    /// Set when a provider process was SIGKILLed on Stop before saving session totals.
    session_unsaved: bool = false,

    pub fn deinit(self: *TurnUsageAccumulator, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearLocked(allocator);
    }

    pub fn reset(self: *TurnUsageAccumulator, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearLocked(allocator);
    }

    fn clearLocked(self: *TurnUsageAccumulator, allocator: std.mem.Allocator) void {
        freeEntries(allocator, &self.add_entries);
        var key_it = self.add_keys.keyIterator();
        while (key_it.next()) |key| allocator.free(key.*);
        self.add_keys.deinit(allocator);
        self.add_keys = .empty;

        freeEntries(allocator, &self.turn_total_all);
        freeEntries(allocator, &self.turn_total_main);
        if (self.turn_total_main_batch_key) |k| allocator.free(k);
        self.turn_total_main_batch_key = null;

        freeEntries(allocator, &self.session_total_entries);
        if (self.session_total_batch_key) |k| allocator.free(k);
        self.session_total_batch_key = null;
        self.session_last_modified_ms = null;
        self.session_unsaved = false;
    }

    /// Explicitly sets the pre-turn session `lastModified` timestamp (Unix ms).
    pub fn setSessionLastModifiedMs(self: *TurnUsageAccumulator, ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.session_last_modified_ms = ms;
    }

    /// Best-effort callback entry point matching `on_usage` (`void` return).
    pub fn record(self: *TurnUsageAccumulator, allocator: std.mem.Allocator, usage: TurnUsage) void {
        self.recordTry(allocator, usage) catch |err| {
            log.warn("turn usage record dropped: {s}", .{@errorName(err)});
        };
    }

    /// Fallible variant of `record` for callers and tests that check OOM.
    pub fn recordTry(self: *TurnUsageAccumulator, allocator: std.mem.Allocator, usage: TurnUsage) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const parsed_key = parseKeyMetadata(usage.key);
        if (parsed_key.last_modified_ms) |lm| {
            self.session_last_modified_ms = lm;
        }
        if (parsed_key.session_unsaved) {
            self.session_unsaved = true;
            if (usage.model.len == 0 and usage.input == null and usage.output == null and
                usage.cache_read == null and usage.cache_write == null and usage.cost_micros == null)
            {
                return;
            }
        }

        const sanitized = sanitizeTurnUsage(usage);

        switch (usage.mode) {
            .add => {
                if (parsed_key.base_key.len > 0) {
                    if (self.add_keys.contains(parsed_key.base_key)) return;
                    const owned_key = try allocator.dupe(u8, parsed_key.base_key);
                    errdefer allocator.free(owned_key);
                    try self.add_keys.put(allocator, owned_key, {});
                }
                try addEntry(allocator, &self.add_entries, sanitized);
            },
            .turn_total => {
                if (sanitized.coverage == .main_only) {
                    try replaceBatchIfNeeded(
                        allocator,
                        &self.turn_total_main,
                        &self.turn_total_main_batch_key,
                        parsed_key.base_key,
                    );
                    try upsertEntry(allocator, &self.turn_total_main, sanitized);
                } else {
                    try upsertEntry(allocator, &self.turn_total_all, sanitized);
                }
            },
            .session_total => {
                try replaceBatchIfNeeded(
                    allocator,
                    &self.session_total_entries,
                    &self.session_total_batch_key,
                    parsed_key.base_key,
                );
                try upsertEntry(allocator, &self.session_total_entries, sanitized);
            },
        }
    }
};

/// Context for persisting one completed/stopped/failed/suspended provider run.
pub const TurnRunContext = struct {
    turn_id: []const u8,
    run: i64 = 1,
    origin_runtime_id: []const u8,
    provider: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// Provider's thread/session id after the run (used for cumulative baselines).
    provider_thread_id: ?[]const u8 = null,
    /// True when this run resumed an existing provider thread (`request.provider_thread_id != null`).
    was_resumed: bool = false,
    /// Fallback model name when a provider omits per-row model or reports unavailable.
    default_model: []const u8 = "",
    started_at_ms: i64,
    finished_at_ms: i64,
    /// Turn status string ("completed", "failed", "aborted", "interrupted", "suspended").
    status: []const u8,
    /// Optional explicit pre-turn session `lastModified` (Unix ms); overrides accumulator value when set.
    session_last_modified_ms: ?i64 = null,
};

/// Best-effort wrapper around `recordTurnRun`: logs failures and never fails a turn.
pub fn recordTurnRunBestEffort(
    conn: zqlite.Conn,
    allocator: std.mem.Allocator,
    accumulator: *TurnUsageAccumulator,
    ctx: TurnRunContext,
) void {
    recordTurnRun(conn, allocator, accumulator, ctx) catch |err| {
        log.warn("turn usage write failed turn_id={s} run={d}: {s}", .{ ctx.turn_id, ctx.run, @errorName(err) });
    };
}

/// Resolves accumulated callbacks against any stored baseline, upserts rows into
/// `turn_usage`, updates `turn_usage_baseline`, and prunes baselines older than 90 days.
/// Always records at least one row (using `tokens_state = 'unavailable'` when
/// nothing was reported).
pub fn recordTurnRun(
    conn: zqlite.Conn,
    allocator: std.mem.Allocator,
    accumulator: *TurnUsageAccumulator,
    ctx: TurnRunContext,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Snapshot accumulator state under its lock, then release before SQLite I/O.
    const Snapshot = struct {
        add_entries: []const Entry,
        turn_total_all: []const Entry,
        turn_total_main: []const Entry,
        session_total_entries: []const Entry,
        session_last_modified_ms: ?i64,
        session_unsaved: bool,
    };
    const snap: Snapshot = blk: {
        accumulator.mutex.lock();
        defer accumulator.mutex.unlock();
        break :blk .{
            .add_entries = try cloneEntries(arena, accumulator.add_entries.items),
            .turn_total_all = try cloneEntries(arena, accumulator.turn_total_all.items),
            .turn_total_main = try cloneEntries(arena, accumulator.turn_total_main.items),
            .session_total_entries = try cloneEntries(arena, accumulator.session_total_entries.items),
            .session_last_modified_ms = ctx.session_last_modified_ms orelse accumulator.session_last_modified_ms,
            .session_unsaved = accumulator.session_unsaved,
        };
    };

    try conn.execNoArgs("savepoint turn_usage_record");
    var released = false;
    errdefer if (!released) {
        conn.execNoArgs("rollback to savepoint turn_usage_record") catch {};
        conn.execNoArgs("release savepoint turn_usage_record") catch {};
    };

    if (snap.session_total_entries.len > 0) {
        try recordSessionTotalRun(
            conn,
            arena,
            ctx,
            snap.session_total_entries,
            snap.turn_total_main,
            snap.session_last_modified_ms,
            snap.session_unsaved,
        );
    } else if (snap.turn_total_all.len > 0) {
        try recordDirectRows(conn, ctx, snap.turn_total_all, false);
    } else if (snap.add_entries.len > 0) {
        try recordDirectRows(conn, ctx, snap.add_entries, false);
    } else if (snap.turn_total_main.len > 0) {
        try recordDirectRows(conn, ctx, snap.turn_total_main, true);
    } else {
        try upsertTurnUsageRow(conn, ctx, ctx.default_model, .unavailable, null, null, null, null, null, null, null, .unavailable);
    }

    // Prune baselines not touched for 90 days.
    const prune_before = ctx.finished_at_ms -| BASELINE_RETENTION_MS;
    try conn.exec("delete from turn_usage_baseline where recorded_at_ms < ?1", .{prune_before});

    try conn.execNoArgs("release savepoint turn_usage_record");
    released = true;
}

const BaselineRow = struct {
    model: []const u8,
    input: ?i64,
    output: ?i64,
    cache_read: ?i64,
    cache_write: ?i64,
    cost_micros: ?i64,
    recorded_at_ms: i64,
};

fn recordSessionTotalRun(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    ctx: TurnRunContext,
    session_entries: []const Entry,
    fallback_main: []const Entry,
    session_last_modified_ms: ?i64,
    session_unsaved: bool,
) !void {
    // §4.3 step 4: All-zero cumulative (crash result) = unreported; keep old baseline.
    var all_zero = true;
    for (session_entries) |entry| {
        if (!entry.isAllZero()) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) {
        try upsertTurnUsageRow(conn, ctx, ctx.default_model, .unavailable, null, null, null, null, null, null, null, .unavailable);
        return;
    }

    // Load stored baselines for resumed threads.
    var baselines: std.ArrayList(BaselineRow) = .empty;
    var max_recorded_at_ms: i64 = std.math.minInt(i64);
    if (ctx.was_resumed) {
        if (ctx.provider_thread_id) |ptid| if (ptid.len > 0) {
            var rows = try conn.rows(
                \\select model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost_micros, recorded_at_ms
                \\from turn_usage_baseline
                \\where provider = ?1 and provider_thread_id = ?2
            , .{ ctx.provider, ptid });
            defer rows.deinit();
            while (rows.next()) |row| {
                const rec_ms = row.int(6);
                if (rec_ms > max_recorded_at_ms) max_recorded_at_ms = rec_ms;
                try baselines.append(arena, .{
                    .model = try arena.dupe(u8, row.text(0)),
                    .input = row.nullableInt(1),
                    .output = row.nullableInt(2),
                    .cache_read = row.nullableInt(3),
                    .cache_write = row.nullableInt(4),
                    .cost_micros = row.nullableInt(5),
                    .recorded_at_ms = rec_ms,
                });
            }
            if (rows.err) |err| return err;
        };
    }

    const used_elsewhere = blk: {
        if (!ctx.was_resumed or baselines.items.len == 0) break :blk false;
        const lm = session_last_modified_ms orelse break :blk false;
        break :blk lm > (max_recorded_at_ms +| USED_ELSEWHERE_SLACK_MS);
    };

    const can_diff = !ctx.was_resumed or (baselines.items.len > 0 and !used_elsewhere);

    if (can_diff) {
        // Detect counter reset (/clear): any cumulative field below its stored baseline.
        const counter_reset = blk: {
            if (!ctx.was_resumed) break :blk false;
            for (session_entries) |cur| {
                const base = findBaseline(baselines.items, cur.model) orelse continue;
                if (isBelowBaseline(cur, base)) break :blk true;
            }
            break :blk false;
        };

        const ResolvedRow = struct {
            model: []const u8,
            input: ?i64,
            output: ?i64,
            cache_read: ?i64,
            cache_write: ?i64,
            reasoning: ?i64,
            cost_micros: ?i64,
            currency: ?[]const u8,
            cost_basis: CostBasis,
            tokens_state: TokensState,
            nonzero: bool,
        };
        var resolved: std.ArrayList(ResolvedRow) = .empty;
        var any_nonzero = false;

        for (session_entries) |cur| {
            const base: ?BaselineRow = if (!ctx.was_resumed or counter_reset) null else findBaseline(baselines.items, cur.model);
            const d_in = if (base) |b| diffNonNeg(cur.input, b.input) else cur.input;
            const d_out = if (base) |b| diffNonNeg(cur.output, b.output) else cur.output;
            const d_cr = if (base) |b| diffNonNeg(cur.cache_read, b.cache_read) else cur.cache_read;
            const d_cw = if (base) |b| diffNonNeg(cur.cache_write, b.cache_write) else cur.cache_write;
            const d_reas = sanitizeReasoning(cur.reasoning, d_out);
            const d_cost_raw = if (base) |b| diffNonNeg(cur.cost_micros, b.cost_micros) else cur.cost_micros;

            const total_tok = sumPos(d_in, d_out, d_cr, d_cw);
            const norm_cost = normalizeCost(d_cost_raw, cur.cost_basis, cur.currency, total_tok);
            const has_tokens = d_in != null or d_out != null or d_cr != null or d_cw != null;
            const nonzero = total_tok > 0 or (norm_cost.micros != null and norm_cost.micros.? > 0);
            if (nonzero) any_nonzero = true;

            try resolved.append(arena, .{
                .model = if (cur.model.len > 0) cur.model else ctx.default_model,
                .input = d_in,
                .output = d_out,
                .cache_read = d_cr,
                .cache_write = d_cw,
                .reasoning = d_reas,
                .cost_micros = norm_cost.micros,
                .currency = norm_cost.currency,
                .cost_basis = norm_cost.basis,
                .tokens_state = if (has_tokens) .measured else .unavailable,
                .nonzero = nonzero,
            });
        }

        if (any_nonzero) {
            for (resolved.items) |row| {
                // Skip untouched historical models from earlier turns in the same session.
                if (!row.nonzero) continue;
                try upsertTurnUsageRow(
                    conn,
                    ctx,
                    row.model,
                    row.tokens_state,
                    row.input,
                    row.output,
                    row.cache_read,
                    row.cache_write,
                    row.reasoning,
                    row.cost_micros,
                    row.currency,
                    row.cost_basis,
                );
            }
        } else {
            // Cumulative matched baseline with zero delta: still record a row for this run.
            try upsertTurnUsageRow(conn, ctx, ctx.default_model, .unavailable, null, null, null, null, null, null, null, .unavailable);
        }
    } else {
        // §4.3 step 3: First turn after upgrade, imported, forked, or used elsewhere ->
        // tokens from per-turn `result.usage` fallback as `partial`, cost unavailable.
        var wrote_partial = false;
        for (fallback_main) |entry| {
            if (!entry.hasAnyTokenField()) continue;
            const model_name = if (entry.model.len > 0)
                entry.model
            else if (session_entries.len == 1 and session_entries[0].model.len > 0)
                session_entries[0].model
            else
                ctx.default_model;
            try upsertTurnUsageRow(
                conn,
                ctx,
                model_name,
                .partial,
                entry.input,
                entry.output,
                entry.cache_read,
                entry.cache_write,
                sanitizeReasoning(entry.reasoning, entry.output),
                null,
                null,
                .unavailable,
            );
            wrote_partial = true;
        }
        if (!wrote_partial) {
            try upsertTurnUsageRow(conn, ctx, ctx.default_model, .unavailable, null, null, null, null, null, null, null, .unavailable);
        }
    }

    // Store or reconcile baseline for subsequent turns.
    if (ctx.provider_thread_id) |ptid| if (ptid.len > 0) {
        if (session_unsaved) {
            // Stop SIGKILLed Claude before it wrote its running totals to disk:
            // - valid prior baseline: keep its values, bump recorded_at_ms so next turn diffs cleanly;
            // - fresh session: store zeros so the next turn starts from 0;
            // - otherwise: delete baseline so the next turn falls back to partial.
            if (ctx.was_resumed and baselines.items.len > 0 and !used_elsewhere) {
                try conn.exec(
                    "update turn_usage_baseline set recorded_at_ms = ?1 where provider = ?2 and provider_thread_id = ?3",
                    .{ ctx.finished_at_ms, ctx.provider, ptid },
                );
            } else if (!ctx.was_resumed) {
                try conn.exec(
                    "delete from turn_usage_baseline where provider = ?1 and provider_thread_id = ?2",
                    .{ ctx.provider, ptid },
                );
                for (session_entries) |cur| {
                    try conn.exec(
                        \\insert or replace into turn_usage_baseline (
                        \\  provider, provider_thread_id, model,
                        \\  input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost_micros,
                        \\  recorded_at_ms
                        \\) values (?1, ?2, ?3, 0, 0, 0, 0, 0, ?4)
                    , .{ ctx.provider, ptid, cur.model, ctx.finished_at_ms });
                }
            } else {
                try conn.exec(
                    "delete from turn_usage_baseline where provider = ?1 and provider_thread_id = ?2",
                    .{ ctx.provider, ptid },
                );
            }
        } else {
            try conn.exec(
                "delete from turn_usage_baseline where provider = ?1 and provider_thread_id = ?2",
                .{ ctx.provider, ptid },
            );
            for (session_entries) |cur| {
                try conn.exec(
                    \\insert or replace into turn_usage_baseline (
                    \\  provider, provider_thread_id, model,
                    \\  input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost_micros,
                    \\  recorded_at_ms
                    \\) values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                , .{
                    ctx.provider,
                    ptid,
                    cur.model,
                    cur.input,
                    cur.output,
                    cur.cache_read,
                    cur.cache_write,
                    cur.cost_micros,
                    ctx.finished_at_ms,
                });
            }
        }
    };
}

fn recordDirectRows(
    conn: zqlite.Conn,
    ctx: TurnRunContext,
    entries: []const Entry,
    force_partial_no_cost: bool,
) !void {
    var wrote = false;
    for (entries) |entry| {
        const model = if (entry.model.len > 0) entry.model else ctx.default_model;
        const has_tokens = entry.hasAnyTokenField();
        const tokens_state: TokensState = if (!has_tokens)
            .unavailable
        else if (force_partial_no_cost or entry.coverage == .main_only)
            .partial
        else
            .measured;
        const total_tok = entry.totalTokens();
        const norm_cost = if (force_partial_no_cost)
            NormalizedCost{ .micros = null, .currency = null, .basis = .unavailable }
        else
            normalizeCost(entry.cost_micros, entry.cost_basis, entry.currency, total_tok);

        try upsertTurnUsageRow(
            conn,
            ctx,
            model,
            tokens_state,
            entry.input,
            entry.output,
            entry.cache_read,
            entry.cache_write,
            sanitizeReasoning(entry.reasoning, entry.output),
            norm_cost.micros,
            norm_cost.currency,
            norm_cost.basis,
        );
        wrote = true;
    }
    if (!wrote) {
        try upsertTurnUsageRow(conn, ctx, ctx.default_model, .unavailable, null, null, null, null, null, null, null, .unavailable);
    }
}

fn upsertTurnUsageRow(
    conn: zqlite.Conn,
    ctx: TurnRunContext,
    model: []const u8,
    tokens_state: TokensState,
    input: ?i64,
    output: ?i64,
    cache_read: ?i64,
    cache_write: ?i64,
    reasoning: ?i64,
    cost_micros: ?i64,
    currency: ?[]const u8,
    cost_basis: CostBasis,
) !void {
    try conn.exec(
        \\insert or replace into turn_usage (
        \\  turn_id, run, model, origin_runtime_id, provider, workspace_id, local_thread_id,
        \\  started_at_ms, finished_at_ms, status, tokens_state,
        \\  input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
        \\  cost_micros, currency, cost_basis
        \\) values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)
    , .{
        ctx.turn_id,
        ctx.run,
        model,
        ctx.origin_runtime_id,
        ctx.provider,
        ctx.workspace_id,
        ctx.local_thread_id,
        ctx.started_at_ms,
        ctx.finished_at_ms,
        ctx.status,
        tokens_state.asText(),
        input,
        output,
        cache_read,
        cache_write,
        reasoning,
        cost_micros,
        currency,
        costBasisText(cost_basis),
    });
}

// ---- Query -----------------------------------------------------------------------

const BucketKind = enum { hourly, daily, monthly };

const CostAccum = struct {
    basis: []const u8,
    currency: []const u8,
    micros: i64,
};

const TotalsAccum = struct {
    turns: u64 = 0,
    turns_measured: u64 = 0,
    turns_partial: u64 = 0,
    turns_with_cost: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    reasoning: u64 = 0,
    costs: std.ArrayList(CostAccum) = .empty,

    fn addTokensAndCost(
        self: *TotalsAccum,
        arena: std.mem.Allocator,
        input: u64,
        output: u64,
        cache_read: u64,
        cache_write: u64,
        reasoning: u64,
        cost_basis: []const u8,
        currency: []const u8,
        cost_micros: i64,
    ) !void {
        self.input +|= input;
        self.output +|= output;
        self.cache_read +|= cache_read;
        self.cache_write +|= cache_write;
        self.reasoning +|= reasoning;
        if (cost_micros > 0 and !std.mem.eql(u8, cost_basis, insights.CostBasis.unavailable)) {
            const eff_currency = if (currency.len > 0) currency else "USD";
            for (self.costs.items) |*existing| {
                if (std.mem.eql(u8, existing.basis, cost_basis) and std.mem.eql(u8, existing.currency, eff_currency)) {
                    existing.micros +|= cost_micros;
                    return;
                }
            }
            try self.costs.append(arena, .{
                .basis = try arena.dupe(u8, cost_basis),
                .currency = try arena.dupe(u8, eff_currency),
                .micros = cost_micros,
            });
        }
    }

    fn addTotals(self: *TotalsAccum, arena: std.mem.Allocator, src: insights.UsageTotals) !void {
        self.turns +|= src.turns;
        self.turns_measured +|= src.turns_measured;
        self.turns_partial +|= src.turns_partial;
        self.turns_with_cost +|= src.turns_with_cost;
        self.input +|= src.input;
        self.output +|= src.output;
        self.cache_read +|= src.cache_read;
        self.cache_write +|= src.cache_write;
        self.reasoning +|= src.reasoning;
        for (src.cost) |c| {
            var found = false;
            for (self.costs.items) |*existing| {
                if (std.mem.eql(u8, existing.basis, c.basis) and std.mem.eql(u8, existing.currency, c.currency)) {
                    existing.micros +|= c.micros;
                    found = true;
                    break;
                }
            }
            if (!found) {
                try self.costs.append(arena, .{
                    .basis = try arena.dupe(u8, c.basis),
                    .currency = try arena.dupe(u8, c.currency),
                    .micros = c.micros,
                });
            }
        }
    }

    fn totalTokens(self: TotalsAccum) u64 {
        return self.input +| self.output +| self.cache_read +| self.cache_write;
    }

    fn finish(self: *TotalsAccum, arena: std.mem.Allocator) !insights.UsageTotals {
        std.mem.sort(CostAccum, self.costs.items, {}, struct {
            fn lessThan(_: void, a: CostAccum, b: CostAccum) bool {
                const cmp = std.mem.order(u8, a.basis, b.basis);
                if (cmp != .eq) return cmp == .lt;
                return std.mem.order(u8, a.currency, b.currency) == .lt;
            }
        }.lessThan);
        const costs = try arena.alloc(insights.CostAmount, self.costs.items.len);
        for (self.costs.items, costs) |src, *dst| {
            dst.* = .{ .basis = src.basis, .currency = src.currency, .micros = src.micros };
        }
        return .{
            .turns = self.turns,
            .turns_measured = self.turns_measured,
            .turns_partial = self.turns_partial,
            .turns_with_cost = self.turns_with_cost,
            .input = self.input,
            .output = self.output,
            .cache_read = self.cache_read,
            .cache_write = self.cache_write,
            .reasoning = self.reasoning,
            .cost = costs,
        };
    }
};

/// Queries local measured usage for `own_runtime_id`, allocated entirely in `arena`.
///
/// `req.tz_offset_min` uses standard UTC offset minutes (east positive, e.g.
/// UTC-5 = -300, UTC+2 = +120) so local time = UTC + `tz_offset_min` minutes.
pub fn querySummary(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    own_runtime_id: []const u8,
    req: insights.UsageSummaryRequest,
    now_ms: i64,
) !insights.UsageSummaryResult {
    const range_info = resolveRange(req.range, now_ms);
    const since_ms = readSinceMs(conn);

    const TurnRollup = struct {
        state: TokensState = .unavailable,
        has_cost: bool = false,
    };
    const ProviderEntry = struct {
        provider: []const u8,
        acc: TotalsAccum = .{},
    };
    const ModelEntry = struct {
        provider: []const u8,
        model: []const u8,
        acc: TotalsAccum = .{},
    };

    var overall: TotalsAccum = .{};
    var turn_rollups: std.StringHashMapUnmanaged(TurnRollup) = .empty;
    var provider_turn_rollups: std.StringHashMapUnmanaged(TurnRollup) = .empty;
    var providers_list: std.ArrayList(ProviderEntry) = .empty;
    var models: std.ArrayList(ModelEntry) = .empty;
    var series: std.ArrayList(insights.UsageSeriesPoint) = .empty;

    var rows = try conn.rows(
        \\select turn_id, run, model, provider, finished_at_ms, tokens_state,
        \\       input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
        \\       cost_micros, currency, cost_basis
        \\from turn_usage
        \\where origin_runtime_id = ?1
        \\  and (?2 is null or finished_at_ms >= ?2)
    , .{ own_runtime_id, range_info.from_ms });
    defer rows.deinit();

    while (rows.next()) |row| {
        const turn_id = row.text(0);
        const run = row.int(1);
        const model = row.text(2);
        const provider = row.text(3);
        const finished_at_ms = row.int(4);
        const state = TokensState.fromText(row.text(5));

        if (req.provider) |pf| {
            if (pf.len > 0 and !std.ascii.eqlIgnoreCase(pf, provider)) continue;
        }
        if (req.model) |mf| {
            if (mf.len > 0 and !std.ascii.eqlIgnoreCase(mf, model)) continue;
        }

        const in_tok = posU64(row.nullableInt(6));
        const out_tok = posU64(row.nullableInt(7));
        const cr_tok = posU64(row.nullableInt(8));
        const cw_tok = posU64(row.nullableInt(9));
        const reas_tok = posU64(row.nullableInt(10));
        const cost_micros_raw = row.nullableInt(11) orelse 0;
        const currency = row.nullableText(12) orelse "USD";
        const cost_basis = row.text(13);
        const has_cost = cost_micros_raw > 0 and !std.mem.eql(u8, cost_basis, insights.CostBasis.unavailable);
        const eff_cost: i64 = if (has_cost) cost_micros_raw else 0;

        // Deduplicate turn counts across multi-model rows of the same (turn_id, run).
        const run_key = try std.fmt.allocPrint(arena, "{s}\x00{d}", .{ turn_id, run });
        const gop = try turn_rollups.getOrPut(arena, run_key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (state == .partial) {
            gop.value_ptr.state = .partial;
        } else if (state == .measured and gop.value_ptr.state == .unavailable) {
            gop.value_ptr.state = .measured;
        }
        if (has_cost) gop.value_ptr.has_cost = true;

        try overall.addTokensAndCost(arena, in_tok, out_tok, cr_tok, cw_tok, reas_tok, cost_basis, currency, eff_cost);

        // Per-provider deduplicated turn rollup + tokens/cost.
        const prov_run_key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{d}", .{ provider, turn_id, run });
        const pgop = try provider_turn_rollups.getOrPut(arena, prov_run_key);
        if (!pgop.found_existing) pgop.value_ptr.* = .{};
        if (state == .partial) {
            pgop.value_ptr.state = .partial;
        } else if (state == .measured and pgop.value_ptr.state == .unavailable) {
            pgop.value_ptr.state = .measured;
        }
        if (has_cost) pgop.value_ptr.has_cost = true;

        var prov_entry: ?*ProviderEntry = null;
        for (providers_list.items) |*entry| {
            if (std.mem.eql(u8, entry.provider, provider)) {
                prov_entry = entry;
                break;
            }
        }
        if (prov_entry == null) {
            try providers_list.append(arena, .{ .provider = try arena.dupe(u8, provider) });
            prov_entry = &providers_list.items[providers_list.items.len - 1];
        }
        try prov_entry.?.acc.addTokensAndCost(arena, in_tok, out_tok, cr_tok, cw_tok, reas_tok, cost_basis, currency, eff_cost);

        // Per-model breakdown.
        var model_entry: ?*ModelEntry = null;
        for (models.items) |*entry| {
            if (std.mem.eql(u8, entry.provider, provider) and std.mem.eql(u8, entry.model, model)) {
                model_entry = entry;
                break;
            }
        }
        if (model_entry == null) {
            try models.append(arena, .{
                .provider = try arena.dupe(u8, provider),
                .model = try arena.dupe(u8, model),
            });
            model_entry = &models.items[models.items.len - 1];
        }
        model_entry.?.acc.turns += 1;
        if (state == .measured) model_entry.?.acc.turns_measured += 1;
        if (state == .partial) model_entry.?.acc.turns_partial += 1;
        if (has_cost) model_entry.?.acc.turns_with_cost += 1;
        try model_entry.?.acc.addTokensAndCost(arena, in_tok, out_tok, cr_tok, cw_tok, reas_tok, cost_basis, currency, eff_cost);

        // Time series point.
        const row_tokens = in_tok +| out_tok +| cr_tok +| cw_tok;
        const is_usd = currency.len == 0 or std.ascii.eqlIgnoreCase(currency, "USD");
        const est_micros: i64 = if (has_cost and is_usd and std.mem.eql(u8, cost_basis, insights.CostBasis.estimated)) eff_cost else 0;
        const rep_micros: i64 = if (has_cost and is_usd and std.mem.eql(u8, cost_basis, insights.CostBasis.reported)) eff_cost else 0;
        if (row_tokens > 0 or est_micros > 0 or rep_micros > 0) {
            const start_ms = bucketStartMs(finished_at_ms, range_info.bucket, req.tz_offset_min);
            var found_pt = false;
            for (series.items) |*pt| {
                if (pt.start_ms == start_ms and std.mem.eql(u8, pt.provider, provider)) {
                    pt.tokens +|= row_tokens;
                    pt.cost_estimated_micros +|= est_micros;
                    pt.cost_reported_micros +|= rep_micros;
                    found_pt = true;
                    break;
                }
            }
            if (!found_pt) {
                try series.append(arena, .{
                    .start_ms = start_ms,
                    .provider = try arena.dupe(u8, provider),
                    .tokens = row_tokens,
                    .cost_estimated_micros = est_micros,
                    .cost_reported_micros = rep_micros,
                });
            }
        }
    }
    if (rows.err) |err| return err;

    var rollup_it = turn_rollups.valueIterator();
    while (rollup_it.next()) |rollup| {
        overall.turns += 1;
        switch (rollup.state) {
            .measured => overall.turns_measured += 1,
            .partial => overall.turns_partial += 1,
            .unavailable => {},
        }
        if (rollup.has_cost) overall.turns_with_cost += 1;
    }

    var prov_rollup_it = provider_turn_rollups.iterator();
    while (prov_rollup_it.next()) |entry| {
        const sep = std.mem.indexOfScalar(u8, entry.key_ptr.*, 0) orelse continue;
        const prov_name = entry.key_ptr.*[0..sep];
        for (providers_list.items) |*p| {
            if (std.mem.eql(u8, p.provider, prov_name)) {
                p.acc.turns += 1;
                switch (entry.value_ptr.state) {
                    .measured => p.acc.turns_measured += 1,
                    .partial => p.acc.turns_partial += 1,
                    .unavailable => {},
                }
                if (entry.value_ptr.has_cost) p.acc.turns_with_cost += 1;
                break;
            }
        }
    }

    std.mem.sort(ProviderEntry, providers_list.items, {}, struct {
        fn lessThan(_: void, a: ProviderEntry, b: ProviderEntry) bool {
            const ta = a.acc.totalTokens();
            const tb = b.acc.totalTokens();
            if (ta != tb) return ta > tb;
            return std.mem.order(u8, a.provider, b.provider) == .lt;
        }
    }.lessThan);
    const providers_out = try arena.alloc(insights.ProviderUsageRow, providers_list.items.len);
    for (providers_list.items, providers_out) |*src, *dst| {
        dst.* = .{ .provider = src.provider, .totals = try src.acc.finish(arena) };
    }

    // Sort models by total tokens descending, then provider, then model.
    std.mem.sort(ModelEntry, models.items, {}, struct {
        fn lessThan(_: void, a: ModelEntry, b: ModelEntry) bool {
            const ta = a.acc.totalTokens();
            const tb = b.acc.totalTokens();
            if (ta != tb) return ta > tb;
            const pcmp = std.mem.order(u8, a.provider, b.provider);
            if (pcmp != .eq) return pcmp == .lt;
            return std.mem.order(u8, a.model, b.model) == .lt;
        }
    }.lessThan);

    // Cap models at MAX_MODEL_ROWS (50) + "other".
    const models_out = blk: {
        if (models.items.len <= insights.MAX_MODEL_ROWS) {
            const out = try arena.alloc(insights.ModelUsageRow, models.items.len);
            for (models.items, out) |*src, *dst| {
                dst.* = .{ .provider = src.provider, .model = src.model, .totals = try src.acc.finish(arena) };
            }
            break :blk out;
        }
        const out = try arena.alloc(insights.ModelUsageRow, insights.MAX_MODEL_ROWS + 1);
        for (models.items[0..insights.MAX_MODEL_ROWS], out[0..insights.MAX_MODEL_ROWS]) |*src, *dst| {
            dst.* = .{ .provider = src.provider, .model = src.model, .totals = try src.acc.finish(arena) };
        }
        var other_acc: TotalsAccum = .{};
        for (models.items[insights.MAX_MODEL_ROWS..]) |*src| {
            try other_acc.addTotals(arena, try src.acc.finish(arena));
        }
        out[insights.MAX_MODEL_ROWS] = .{
            .provider = "other",
            .model = "other",
            .totals = try other_acc.finish(arena),
        };
        break :blk out;
    };

    std.mem.sort(insights.UsageSeriesPoint, series.items, {}, struct {
        fn lessThan(_: void, a: insights.UsageSeriesPoint, b: insights.UsageSeriesPoint) bool {
            if (a.start_ms != b.start_ms) return a.start_ms < b.start_ms;
            return std.mem.order(u8, a.provider, b.provider) == .lt;
        }
    }.lessThan);

    return .{
        .runtime_id = try arena.dupe(u8, own_runtime_id),
        .generated_at_ms = now_ms,
        .since_ms = since_ms,
        .from_ms = range_info.from_ms,
        .to_ms = now_ms,
        .totals = try overall.finish(arena),
        .by_provider = providers_out,
        .models = models_out,
        .series = series.items,
    };
}

// ---- Helpers ---------------------------------------------------------------------

const KeyMetadata = struct {
    base_key: []const u8,
    last_modified_ms: ?i64 = null,
    session_unsaved: bool = false,
};

/// Parses optional `;lm=<unix_ms>` and `;unsaved=1` suffixes carried in
/// `TurnUsage.key` by the Claude provider without widening `TurnUsage`.
fn parseKeyMetadata(key: []const u8) KeyMetadata {
    const first_semi = std.mem.indexOfScalar(u8, key, ';') orelse return .{ .base_key = key };
    var meta: KeyMetadata = .{ .base_key = key[0..first_semi] };
    var rest = key[first_semi + 1 ..];
    var it = std.mem.splitScalar(u8, rest, ';');
    while (it.next()) |part| {
        if (std.mem.startsWith(u8, part, "lm=")) {
            const lm = std.fmt.parseInt(i64, part["lm=".len..], 10) catch continue;
            if (lm > 0) meta.last_modified_ms = lm;
        } else if (std.mem.eql(u8, part, "unsaved=1")) {
            meta.session_unsaved = true;
        }
    }
    _ = &rest;
    return meta;
}

fn sanitizeCount(v: ?i64) ?i64 {
    const x = v orelse return null;
    return if (x >= 0) x else null;
}

fn sanitizeReasoning(reasoning: ?i64, output: ?i64) ?i64 {
    const r = sanitizeCount(reasoning) orelse return null;
    if (output) |o| {
        if (o < 0 or r > o) return null;
    }
    return r;
}

fn sanitizeTurnUsage(usage: TurnUsage) TurnUsage {
    const out = sanitizeCount(usage.output);
    const reas = sanitizeReasoning(usage.reasoning, out);
    const cost_raw = sanitizeCount(usage.cost_micros);
    return .{
        .mode = usage.mode,
        .key = usage.key,
        .model = usage.model,
        .input = sanitizeCount(usage.input),
        .output = out,
        .cache_read = sanitizeCount(usage.cache_read),
        .cache_write = sanitizeCount(usage.cache_write),
        .reasoning = reas,
        .cost_micros = cost_raw,
        .currency = if (usage.currency.len > 0) usage.currency else "USD",
        .cost_basis = if (cost_raw == null) .unavailable else usage.cost_basis,
        .coverage = usage.coverage,
    };
}

const NormalizedCost = struct {
    micros: ?i64,
    currency: ?[]const u8,
    basis: CostBasis,
};

fn normalizeCost(cost_micros: ?i64, basis: CostBasis, currency: []const u8, total_tokens: i64) NormalizedCost {
    _ = total_tokens;
    if (basis == .unavailable) return .{ .micros = null, .currency = null, .basis = .unavailable };
    const micros = cost_micros orelse return .{ .micros = null, .currency = null, .basis = .unavailable };
    // Zero cost with non-zero tokens (or negative/zero cost) -> unavailable.
    if (micros <= 0) return .{ .micros = null, .currency = null, .basis = .unavailable };
    return .{
        .micros = micros,
        .currency = if (currency.len > 0) currency else "USD",
        .basis = basis,
    };
}

fn addNullable(a: ?i64, b: ?i64) ?i64 {
    if (a == null) return b;
    if (b == null) return a;
    return a.? +| b.?;
}

fn diffNonNeg(cur: ?i64, base: ?i64) ?i64 {
    const c = sanitizeCount(cur) orelse return null;
    const b = sanitizeCount(base) orelse 0;
    if (c < b) return null;
    return c - b;
}

fn sumPos(a: ?i64, b: ?i64, c: ?i64, d: ?i64) i64 {
    var total: i64 = 0;
    for ([_]?i64{ a, b, c, d }) |maybe| {
        if (maybe) |v| if (v > 0) {
            total +|= v;
        };
    }
    return total;
}

fn posU64(v: ?i64) u64 {
    const x = v orelse return 0;
    return if (x > 0) @intCast(x) else 0;
}

fn findBaseline(baselines: []const BaselineRow, model: []const u8) ?BaselineRow {
    for (baselines) |row| {
        if (std.mem.eql(u8, row.model, model)) return row;
    }
    return null;
}

fn isBelowBaseline(cur: Entry, base: BaselineRow) bool {
    if (cur.input != null and base.input != null and cur.input.? < base.input.?) return true;
    if (cur.output != null and base.output != null and cur.output.? < base.output.?) return true;
    if (cur.cache_read != null and base.cache_read != null and cur.cache_read.? < base.cache_read.?) return true;
    if (cur.cache_write != null and base.cache_write != null and cur.cache_write.? < base.cache_write.?) return true;
    return false;
}

fn freeEntries(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(Entry)) void {
    for (list.items) |*entry| entry.deinit(allocator);
    list.deinit(allocator);
    list.* = .empty;
}

fn cloneEntries(arena: std.mem.Allocator, src: []const Entry) ![]const Entry {
    const out = try arena.alloc(Entry, src.len);
    for (src, out) |item, *dst| {
        dst.* = .{
            .model = try arena.dupe(u8, item.model),
            .input = item.input,
            .output = item.output,
            .cache_read = item.cache_read,
            .cache_write = item.cache_write,
            .reasoning = item.reasoning,
            .cost_micros = item.cost_micros,
            .currency = try arena.dupe(u8, item.currency),
            .cost_basis = item.cost_basis,
            .coverage = item.coverage,
        };
    }
    return out;
}

fn replaceBatchIfNeeded(
    allocator: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged(Entry),
    current_key: *?[]u8,
    new_key: []const u8,
) !void {
    if (new_key.len == 0) return;
    if (current_key.*) |existing| {
        if (std.mem.eql(u8, existing, new_key)) return;
        freeEntries(allocator, entries);
        allocator.free(existing);
        current_key.* = null;
    }
    current_key.* = try allocator.dupe(u8, new_key);
}

fn makeEntry(allocator: std.mem.Allocator, usage: TurnUsage) !Entry {
    const model = try allocator.dupe(u8, usage.model);
    errdefer allocator.free(model);
    const currency = try allocator.dupe(u8, if (usage.currency.len > 0) usage.currency else "USD");
    errdefer allocator.free(currency);
    return .{
        .model = model,
        .input = usage.input,
        .output = usage.output,
        .cache_read = usage.cache_read,
        .cache_write = usage.cache_write,
        .reasoning = usage.reasoning,
        .cost_micros = usage.cost_micros,
        .currency = currency,
        .cost_basis = usage.cost_basis,
        .coverage = usage.coverage,
    };
}

fn upsertEntry(allocator: std.mem.Allocator, entries: *std.ArrayListUnmanaged(Entry), usage: TurnUsage) !void {
    for (entries.items) |*existing| {
        if (std.mem.eql(u8, existing.model, usage.model)) {
            const new_currency = try allocator.dupe(u8, if (usage.currency.len > 0) usage.currency else "USD");
            allocator.free(existing.currency);
            existing.currency = new_currency;
            existing.input = usage.input;
            existing.output = usage.output;
            existing.cache_read = usage.cache_read;
            existing.cache_write = usage.cache_write;
            existing.reasoning = usage.reasoning;
            existing.cost_micros = usage.cost_micros;
            existing.cost_basis = usage.cost_basis;
            existing.coverage = usage.coverage;
            return;
        }
    }
    try entries.append(allocator, try makeEntry(allocator, usage));
}

fn addEntry(allocator: std.mem.Allocator, entries: *std.ArrayListUnmanaged(Entry), usage: TurnUsage) !void {
    for (entries.items) |*existing| {
        if (std.mem.eql(u8, existing.model, usage.model)) {
            existing.input = addNullable(existing.input, usage.input);
            existing.output = addNullable(existing.output, usage.output);
            existing.cache_read = addNullable(existing.cache_read, usage.cache_read);
            existing.cache_write = addNullable(existing.cache_write, usage.cache_write);
            existing.reasoning = sanitizeReasoning(addNullable(existing.reasoning, usage.reasoning), existing.output);
            if (usage.cost_basis != .unavailable and usage.cost_micros != null and usage.cost_micros.? > 0) {
                if (existing.cost_basis == .unavailable) {
                    existing.cost_basis = usage.cost_basis;
                    existing.cost_micros = usage.cost_micros;
                    const new_currency = try allocator.dupe(u8, if (usage.currency.len > 0) usage.currency else "USD");
                    allocator.free(existing.currency);
                    existing.currency = new_currency;
                } else if (std.mem.eql(u8, existing.currency, usage.currency)) {
                    existing.cost_micros = addNullable(existing.cost_micros, usage.cost_micros);
                    // Mixing reported and estimated downgrades to estimated.
                    if (usage.cost_basis == .estimated) existing.cost_basis = .estimated;
                }
            }
            if (usage.coverage == .main_only) existing.coverage = .main_only;
            return;
        }
    }
    try entries.append(allocator, try makeEntry(allocator, usage));
}

const RangeInfo = struct {
    from_ms: ?i64,
    bucket: BucketKind,
};

fn resolveRange(range: []const u8, now_ms: i64) RangeInfo {
    if (std.mem.eql(u8, range, insights.UsageRange.h24)) {
        return .{ .from_ms = now_ms -| (24 * std.time.ms_per_hour), .bucket = .hourly };
    }
    if (std.mem.eql(u8, range, insights.UsageRange.d30)) {
        return .{ .from_ms = now_ms -| (30 * std.time.ms_per_day), .bucket = .daily };
    }
    if (std.mem.eql(u8, range, insights.UsageRange.all)) {
        return .{ .from_ms = null, .bucket = .monthly };
    }
    return .{ .from_ms = now_ms -| (7 * std.time.ms_per_day), .bucket = .daily };
}

/// Aligns a UTC millisecond timestamp to the start of its local-time bucket,
/// returning the bucket start as Unix UTC milliseconds.
pub fn bucketStartMs(utc_ms: i64, bucket: BucketKind, tz_offset_min: i32) i64 {
    const clamped_tz: i64 = std.math.clamp(tz_offset_min, -14 * 60, 14 * 60);
    const tz_ms: i64 = clamped_tz * std.time.ms_per_min;
    const local_ms: i64 = utc_ms +| tz_ms;
    const bucket_local_ms: i64 = switch (bucket) {
        .hourly => @divFloor(local_ms, std.time.ms_per_hour) * std.time.ms_per_hour,
        .daily => @divFloor(local_ms, std.time.ms_per_day) * std.time.ms_per_day,
        .monthly => blk: {
            const local_days = @divFloor(local_ms, std.time.ms_per_day);
            const civil = civilFromDays(local_days);
            const month_start_days = daysFromCivil(civil.year, civil.month, 1);
            break :blk month_start_days * std.time.ms_per_day;
        },
    };
    return bucket_local_ms -| tz_ms;
}

const CivilDate = struct { year: i64, month: u32, day: u32 };

/// Howard Hinnant civil-from-days algorithm (days since 1970-01-01).
fn civilFromDays(days_since_epoch: i64) CivilDate {
    const z = days_since_epoch + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u32 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = y + @as(i64, if (m <= 2) 1 else 0),
        .month = m,
        .day = d,
    };
}

/// Howard Hinnant days-from-civil algorithm (days since 1970-01-01).
fn daysFromCivil(year: i64, month: u32, day: u32) i64 {
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doy = @divTrunc(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// ---- Tests -----------------------------------------------------------------------

const testing = std.testing;

fn openMemoryDb(since_ms: i64) !zqlite.Conn {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    errdefer conn.close();
    try initializeAt(conn, since_ms);
    return conn;
}

test "turn_usage initialize is idempotent, preserves since_ms, and does not bump user_version" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();

    try initializeAt(conn, 1_700_000_000_000);
    try initializeAt(conn, 1_800_000_000_000);
    try testing.expectEqual(@as(i64, 1_700_000_000_000), readSinceMs(conn));

    var uv = (try conn.row("pragma user_version", .{})).?;
    defer uv.deinit();
    try testing.expectEqual(@as(i64, 0), uv.int(0));
}

test "Claude baseline differencing: resumed turns do not multiply history, steer keeps latest, /clear resets, crash keeps baseline" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // Turn 1: fresh session, two models (Opus + Haiku).
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1",
            .model = "claude-opus-5-6",
            .input = 1000,
            .output = 200,
            .cache_read = 500,
            .cache_write = 100,
            .cost_micros = 50_000,
            .cost_basis = .estimated,
        });
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1",
            .model = "claude-haiku-4-5",
            .input = 300,
            .output = 50,
            .cost_micros = 5_000,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t1",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-1",
            .was_resumed = false,
            .started_at_ms = t0 + 1_000,
            .finished_at_ms = t0 + 5_000,
            .status = "completed",
        });
    }

    // Turn 2: resumed session with a steer producing TWO results (claude:1 then claude:2).
    // Only the latest result (claude:2) counts, and baseline differencing subtracts Turn 1.
    // Haiku stayed identical to baseline so it produces no row for Turn 2.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        // Intermediate result before steer finished.
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1;lm=1700000006000",
            .model = "claude-opus-5-6",
            .input = 1200,
            .output = 260,
            .cache_read = 600,
            .cache_write = 100,
            .cost_micros = 60_000,
            .cost_basis = .estimated,
        });
        // Final result after steer.
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:2;lm=1700000006000", // within 10s of t0+5_000
            .model = "claude-opus-5-6",
            .input = 1600,
            .output = 350,
            .cache_read = 900,
            .cache_write = 100,
            .cost_micros = 80_000,
            .cost_basis = .estimated,
        });
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:2;lm=1700000006000",
            .model = "claude-haiku-4-5",
            .input = 300,
            .output = 50,
            .cost_micros = 5_000,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t2",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-1",
            .was_resumed = true,
            .started_at_ms = t0 + 60_000,
            .finished_at_ms = t0 + 65_000,
            .status = "completed",
        });
    }

    // Turn 3: crash result (all-zero cumulative) -> unavailable, MUST keep Turn 2's baseline.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1",
            .model = "claude-opus-5-6",
            .input = 0,
            .output = 0,
            .cache_read = 0,
            .cache_write = 0,
            .cost_micros = 0,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t3",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-1",
            .was_resumed = true,
            .default_model = "claude-opus-5-6",
            .started_at_ms = t0 + 70_000,
            .finished_at_ms = t0 + 72_000,
            .status = "failed",
        });
    }

    // Turn 4: stopped turn after /clear (cumulative below Turn 2 baseline) -> use cumulative directly.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1",
            .model = "claude-opus-5-6",
            .input = 400,
            .output = 100,
            .cost_micros = 12_000,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t4",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-1",
            .was_resumed = true,
            .started_at_ms = t0 + 80_000,
            .finished_at_ms = t0 + 82_000,
            .status = "aborted",
        });
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const summary = try querySummary(conn, arena_state.allocator(), "rt-1", .{ .range = "24h" }, t0 + 90_000);

    // 4 distinct turn runs: t1 (measured, 2 models), t2 (measured, 1 model delta),
    // t3 (unavailable crash), t4 (measured after /clear).
    try testing.expectEqual(@as(u64, 4), summary.totals.turns);
    try testing.expectEqual(@as(u64, 3), summary.totals.turns_measured);
    try testing.expectEqual(@as(u64, 0), summary.totals.turns_partial);
    try testing.expectEqual(@as(u64, 3), summary.totals.turns_with_cost);
    // Input: t1(1000+300) + t2(600) + t4(400) = 2300 (never multiplied!).
    try testing.expectEqual(@as(u64, 2300), summary.totals.input);
    // Output: t1(200+50) + t2(150) + t4(100) = 500.
    try testing.expectEqual(@as(u64, 500), summary.totals.output);
    // Cache read: t1(500) + t2(400) = 900.
    try testing.expectEqual(@as(u64, 900), summary.totals.cache_read);
    // Cost: t1(50000+5000) + t2(30000) + t4(12000) = 97000.
    try testing.expectEqual(@as(usize, 1), summary.totals.cost.len);
    try testing.expectEqualStrings("estimated", summary.totals.cost[0].basis);
    try testing.expectEqual(@as(i64, 97_000), summary.totals.cost[0].micros);
}

test "Claude used-elsewhere (>10s lastModified) and missing-baseline fall back to partial without cost and seed baseline" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // First resumed turn after upgrade (no stored baseline): uses main_only fallback -> partial, no cost,
    // AND stores cumulative as baseline for the next turn.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1",
            .model = "claude-opus-5-6",
            .input = 5000,
            .output = 1000,
            .cost_micros = 250_000,
            .cost_basis = .estimated,
        });
        try acc.recordTry(allocator, .{
            .mode = .turn_total,
            .coverage = .main_only,
            .key = "claude:1",
            .model = "claude-opus-5-6",
            .input = 200,
            .output = 50,
            .cost_basis = .unavailable,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t1",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-old",
            .was_resumed = true,
            .started_at_ms = t0 + 1_000,
            .finished_at_ms = t0 + 5_000,
            .status = "completed",
        });
    }

    // Second turn: session was used in a terminal 30s later (lastModified = t0 + 35_000 > t0 + 5_000 + 10_000).
    // Falls back to partial (main_only), no cost, and updates baseline to 9000/1800.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1;lm=1700000035000",
            .model = "claude-opus-5-6",
            .input = 9000,
            .output = 1800,
            .cost_micros = 450_000,
            .cost_basis = .estimated,
        });
        try acc.recordTry(allocator, .{
            .mode = .turn_total,
            .coverage = .main_only,
            .key = "claude:1;lm=1700000035000",
            .model = "claude-opus-5-6",
            .input = 300,
            .output = 80,
            .cost_basis = .unavailable,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t2",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-old",
            .was_resumed = true,
            .started_at_ms = t0 + 40_000,
            .finished_at_ms = t0 + 45_000,
            .status = "completed",
        });
    }

    // Third turn: NOT used elsewhere (lastModified = t0 + 46_000 <= t0 + 45_000 + 10_000) -> clean diff!
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:1;lm=1700000046000",
            .model = "claude-opus-5-6",
            .input = 9500,
            .output = 1900,
            .cost_micros = 475_000,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t3",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-old",
            .was_resumed = true,
            .started_at_ms = t0 + 50_000,
            .finished_at_ms = t0 + 55_000,
            .status = "completed",
        });
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const summary = try querySummary(conn, arena_state.allocator(), "rt-1", .{ .range = "24h" }, t0 + 60_000);

    try testing.expectEqual(@as(u64, 3), summary.totals.turns);
    try testing.expectEqual(@as(u64, 1), summary.totals.turns_measured);
    try testing.expectEqual(@as(u64, 2), summary.totals.turns_partial);
    try testing.expectEqual(@as(u64, 1), summary.totals.turns_with_cost);
    try testing.expectEqual(@as(u64, 200 + 300 + 500), summary.totals.input);
    try testing.expectEqual(@as(u64, 50 + 80 + 100), summary.totals.output);
    try testing.expectEqual(@as(i64, 25_000), summary.totals.cost[0].micros);
}

test "add mode dedupes keys, zero cost becomes unavailable, negative/impossible fields become null, and unavailable runs still write rows" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // OpenCode-like .add steps with duplicate key, zero cost with non-zero tokens, and impossible reasoning > output.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .add,
            .key = "msg1:evt1",
            .model = "opencode/model-a",
            .input = 100,
            .output = 40,
            .reasoning = 90, // impossible (> output) -> null
            .cache_read = -5, // negative -> null
            .cost_micros = 0, // zero cost with non-zero tokens -> unavailable
            .cost_basis = .estimated,
        });
        // Duplicate key must be ignored.
        try acc.recordTry(allocator, .{
            .mode = .add,
            .key = "msg1:evt1",
            .model = "opencode/model-a",
            .input = 100,
            .output = 40,
            .cost_micros = 5_000,
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-oc",
            .origin_runtime_id = "rt-1",
            .provider = "opencode",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .started_at_ms = t0 + 1_000,
            .finished_at_ms = t0 + 2_000,
            .status = "completed",
        });
    }

    // Cursor-like run with no usage reported -> still gets an unavailable row.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-cursor",
            .origin_runtime_id = "rt-1",
            .provider = "cursor",
            .workspace_id = "ws-1",
            .local_thread_id = "th-2",
            .default_model = "cursor-default",
            .started_at_ms = t0 + 3_000,
            .finished_at_ms = t0 + 4_000,
            .status = "completed",
        });
    }

    // Inspect raw row for t-oc to verify NULL columns and unavailable cost_basis.
    {
        var row = (try conn.row(
            "select tokens_state, input_tokens, output_tokens, cache_read_tokens, reasoning_tokens, cost_micros, cost_basis from turn_usage where turn_id = 't-oc'",
            .{},
        )).?;
        defer row.deinit();
        try testing.expectEqualStrings("measured", row.text(0));
        try testing.expectEqual(@as(?i64, 100), row.nullableInt(1));
        try testing.expectEqual(@as(?i64, 40), row.nullableInt(2));
        try testing.expectEqual(@as(?i64, null), row.nullableInt(3));
        try testing.expectEqual(@as(?i64, null), row.nullableInt(4));
        try testing.expectEqual(@as(?i64, null), row.nullableInt(5));
        try testing.expectEqualStrings("unavailable", row.text(6));
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const summary = try querySummary(conn, arena_state.allocator(), "rt-1", .{ .range = "24h" }, t0 + 10_000);
    try testing.expectEqual(@as(u64, 2), summary.totals.turns);
    try testing.expectEqual(@as(u64, 1), summary.totals.turns_measured);
    try testing.expectEqual(@as(u64, 0), summary.totals.turns_with_cost);
    try testing.expectEqual(@as(usize, 0), summary.totals.cost.len);
}

test "querySummary isolates origin_runtime_id, separates cost bases/currencies, aligns buckets by tz_offset_min, and caps models at 50 + other" {
    const allocator = testing.allocator;
    // 2026-03-01T00:00:00Z
    const mar1_utc_ms: i64 = daysFromCivil(2026, 3, 1) * std.time.ms_per_day;
    var conn = try openMemoryDb(mar1_utc_ms - 10 * std.time.ms_per_day);
    defer conn.close();

    // Foreign runtime row: must NEVER be counted for rt-own.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{ .mode = .turn_total, .model = "m-foreign", .input = 999_999, .cost_micros = 999_999, .cost_basis = .reported });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-foreign",
            .origin_runtime_id = "rt-other",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .started_at_ms = mar1_utc_ms + 1_000,
            .finished_at_ms = mar1_utc_ms + 2_000,
            .status = "completed",
        });
    }

    // Two turns straddling midnight in UTC-5 (tz_offset_min = -300):
    // - 2026-03-01T04:30:00Z is 2026-02-28 23:30 local -> Feb bucket (all) / Feb 28 bucket (7d).
    // - 2026-03-01T05:30:00Z is 2026-03-01 00:30 local -> Mar bucket (all) / Mar 01 bucket (7d).
    const before_local_midnight = mar1_utc_ms + 4 * std.time.ms_per_hour + 30 * std.time.ms_per_min;
    const after_local_midnight = mar1_utc_ms + 5 * std.time.ms_per_hour + 30 * std.time.ms_per_min;

    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .turn_total,
            .model = "m-est",
            .input = 100,
            .output = 20,
            .cost_micros = 10_000,
            .currency = "USD",
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-feb",
            .origin_runtime_id = "rt-own",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .started_at_ms = before_local_midnight - 1000,
            .finished_at_ms = before_local_midnight,
            .status = "completed",
        });
    }
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .turn_total,
            .model = "m-rep",
            .input = 200,
            .output = 30,
            .cost_micros = 25_000,
            .currency = "USD",
            .cost_basis = .reported,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-mar",
            .origin_runtime_id = "rt-own",
            .provider = "pi",
            .workspace_id = "ws-1",
            .local_thread_id = "th-2",
            .started_at_ms = after_local_midnight - 1000,
            .finished_at_ms = after_local_midnight,
            .status = "completed",
        });
    }
    // Distinct currency row (EUR estimated) must stay separate from USD estimated.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .turn_total,
            .model = "m-eur",
            .input = 50,
            .cost_micros = 7_000,
            .currency = "EUR",
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-eur",
            .origin_runtime_id = "rt-own",
            .provider = "opencode",
            .workspace_id = "ws-1",
            .local_thread_id = "th-3",
            .started_at_ms = after_local_midnight + 1000,
            .finished_at_ms = after_local_midnight + 2000,
            .status = "completed",
        });
    }

    // Check tz-aligned daily (7d) and monthly (all) buckets.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const daily = try querySummary(conn, arena_state.allocator(), "rt-own", .{
            .range = "7d",
            .tz_offset_min = -300,
        }, mar1_utc_ms + 12 * std.time.ms_per_hour);

        // Foreign runtime excluded.
        try testing.expectEqual(@as(u64, 3), daily.totals.turns);
        try testing.expectEqual(@as(u64, 350), daily.totals.input);
        // Three separate cost entries: (estimated, EUR), (estimated, USD), (reported, USD).
        try testing.expectEqual(@as(usize, 3), daily.totals.cost.len);
        try testing.expectEqualStrings("estimated", daily.totals.cost[0].basis);
        try testing.expectEqualStrings("EUR", daily.totals.cost[0].currency);
        try testing.expectEqual(@as(i64, 7_000), daily.totals.cost[0].micros);
        try testing.expectEqualStrings("estimated", daily.totals.cost[1].basis);
        try testing.expectEqualStrings("USD", daily.totals.cost[1].currency);
        try testing.expectEqual(@as(i64, 10_000), daily.totals.cost[1].micros);
        try testing.expectEqualStrings("reported", daily.totals.cost[2].basis);
        try testing.expectEqualStrings("USD", daily.totals.cost[2].currency);
        try testing.expectEqual(@as(i64, 25_000), daily.totals.cost[2].micros);

        const feb28_local_start_utc = daysFromCivil(2026, 2, 28) * std.time.ms_per_day + 5 * std.time.ms_per_hour;
        const mar1_local_start_utc = mar1_utc_ms + 5 * std.time.ms_per_hour;
        try testing.expectEqual(@as(usize, 3), daily.series.len);
        try testing.expectEqual(feb28_local_start_utc, daily.series[0].start_ms);
        try testing.expectEqualStrings("claude", daily.series[0].provider);
        try testing.expectEqual(mar1_local_start_utc, daily.series[1].start_ms);
        try testing.expectEqual(mar1_local_start_utc, daily.series[2].start_ms);
    }
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const monthly = try querySummary(conn, arena_state.allocator(), "rt-own", .{
            .range = "all",
            .tz_offset_min = -300,
        }, mar1_utc_ms + 12 * std.time.ms_per_hour);
        const feb1_local_start_utc = daysFromCivil(2026, 2, 1) * std.time.ms_per_day + 5 * std.time.ms_per_hour;
        const mar1_local_start_utc = mar1_utc_ms + 5 * std.time.ms_per_hour;
        try testing.expectEqual(feb1_local_start_utc, monthly.series[0].start_ms);
        try testing.expectEqual(mar1_local_start_utc, monthly.series[1].start_ms);
    }

    // Add 52 distinct models to verify the 50 + "other" cap.
    var i: usize = 0;
    while (i < 52) : (i += 1) {
        var name_buf: [32]u8 = undefined;
        const mname = try std.fmt.bufPrint(&name_buf, "bulk-model-{d:0>2}", .{i});
        var tid_buf: [32]u8 = undefined;
        const tid = try std.fmt.bufPrint(&tid_buf, "t-bulk-{d}", .{i});
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{ .mode = .turn_total, .model = mname, .input = 10 });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = tid,
            .origin_runtime_id = "rt-own",
            .provider = "codex",
            .workspace_id = "ws-1",
            .local_thread_id = "th-bulk",
            .started_at_ms = after_local_midnight + 10_000,
            .finished_at_ms = after_local_midnight + 11_000,
            .status = "completed",
        });
    }
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const capped = try querySummary(conn, arena_state.allocator(), "rt-own", .{
            .range = "7d",
            .provider = "codex",
        }, mar1_utc_ms + 12 * std.time.ms_per_hour);
        try testing.expectEqual(@as(usize, insights.MAX_MODEL_ROWS + 1), capped.models.len);
        try testing.expectEqualStrings("other", capped.models[insights.MAX_MODEL_ROWS].model);
        try testing.expectEqual(@as(u64, 20), capped.models[insights.MAX_MODEL_ROWS].totals.input);
    }
}

test "turn_usage prunes baselines older than 90 days" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // Seed an old baseline at t0.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{ .mode = .session_total, .key = "r1", .model = "opus", .input = 100 });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-old",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-ancient",
            .started_at_ms = t0,
            .finished_at_ms = t0,
            .status = "completed",
        });
    }
    // 91 days later, another turn runs -> ancient baseline is pruned, recent baseline stays.
    const t_later = t0 + 91 * std.time.ms_per_day;
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{ .mode = .session_total, .key = "r1", .model = "opus", .input = 200 });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-new",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-2",
            .provider_thread_id = "ses-fresh",
            .started_at_ms = t_later,
            .finished_at_ms = t_later,
            .status = "completed",
        });
    }

    var count = (try conn.row("select count(*) from turn_usage_baseline", .{})).?;
    defer count.deinit();
    try testing.expectEqual(@as(i64, 1), count.int(0));
    var kept = (try conn.row("select provider_thread_id from turn_usage_baseline", .{})).?;
    defer kept.deinit();
    try testing.expectEqualStrings("ses-fresh", kept.text(0));
}

test "turn_usage preserves baseline on Claude interrupted unsaved turn (P1 #1)" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // Turn 1: saved cumulative total = 1000 in / 200 out.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "r1",
            .model = "claude-opus-4-7",
            .input = 1000,
            .output = 200,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-1",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-stop",
            .started_at_ms = t0,
            .finished_at_ms = t0 + 1000,
            .status = "completed",
        });
    }

    // Turn 2: interrupted (SIGKILL) -> Claude emitted cumulative 1500/300 in memory,
    // marked unsaved=1 because Claude did not flush its session totals to disk.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "claude:unsaved;unsaved=1",
            .model = "claude-opus-4-7",
            .input = 1500,
            .output = 300,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-2",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-stop",
            .was_resumed = true,
            .started_at_ms = t0 + 2000,
            .finished_at_ms = t0 + 3000,
            .status = "interrupted",
        });
    }

    // Turn 3: resumes from disk (where totals were still 1000/200) and does a short
    // turn adding 100/20 -> reports cumulative 1100/220 (< Turn 2's 1500/300).
    // Must delta against Turn 1's preserved baseline (1000/200) -> 100/20, NOT re-book 1100/220!
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "r3",
            .model = "claude-opus-4-7",
            .input = 1100,
            .output = 220,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-3",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-stop",
            .was_resumed = true,
            .started_at_ms = t0 + 4000,
            .finished_at_ms = t0 + 5000,
            .status = "completed",
        });
    }

    var r2 = (try conn.row("select input_tokens, output_tokens, tokens_state from turn_usage where turn_id = 't-2'", .{})).?;
    defer r2.deinit();
    try testing.expectEqual(@as(i64, 500), r2.int(0));
    try testing.expectEqual(@as(i64, 100), r2.int(1));
    try testing.expectEqualStrings("measured", r2.text(2));

    var r3 = (try conn.row("select input_tokens, output_tokens, tokens_state from turn_usage where turn_id = 't-3'", .{})).?;
    defer r3.deinit();
    try testing.expectEqual(@as(i64, 100), r3.int(0));
    try testing.expectEqual(@as(i64, 20), r3.int(1));
    try testing.expectEqualStrings("measured", r3.text(2));
}

test "turn_usage preserves raw baseline cost across unknown costBasis turns (P1 #2)" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    // Turn 1: unknown costBasis with cumulative cost $1.00 -> stored row has unavailable cost,
    // but baseline keeps 1_000_000 micros so Turn 2 doesn't double-count Turn 1's $1.00.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "r1",
            .model = "claude-opus-4-7",
            .input = 500,
            .output = 100,
            .cost_micros = 1_000_000,
            .currency = "USD",
            .cost_basis = .unavailable,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-1",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-cost",
            .started_at_ms = t0,
            .finished_at_ms = t0 + 1000,
            .status = "completed",
        });
    }

    // Turn 2: known estimated costBasis with cumulative cost $1.25 -> delta must be $0.25.
    {
        var acc: TurnUsageAccumulator = .{};
        defer acc.deinit(allocator);
        try acc.recordTry(allocator, .{
            .mode = .session_total,
            .key = "r2",
            .model = "claude-opus-4-7",
            .input = 700,
            .output = 150,
            .cost_micros = 1_250_000,
            .currency = "USD",
            .cost_basis = .estimated,
        });
        try recordTurnRun(conn, allocator, &acc, .{
            .turn_id = "t-2",
            .origin_runtime_id = "rt-1",
            .provider = "claude",
            .workspace_id = "ws-1",
            .local_thread_id = "th-1",
            .provider_thread_id = "ses-cost",
            .was_resumed = true,
            .started_at_ms = t0 + 2000,
            .finished_at_ms = t0 + 3000,
            .status = "completed",
        });
    }

    var r1 = (try conn.row("select cost_micros, cost_basis from turn_usage where turn_id = 't-1'", .{})).?;
    defer r1.deinit();
    try testing.expect(r1.nullableInt(0) == null);
    try testing.expectEqualStrings("unavailable", r1.text(1));

    var r2 = (try conn.row("select cost_micros, cost_basis from turn_usage where turn_id = 't-2'", .{})).?;
    defer r2.deinit();
    try testing.expectEqual(@as(i64, 250_000), r2.int(0));
    try testing.expectEqualStrings("estimated", r2.text(1));
}

test "querySummary deduplicates multi-model single turn in by_provider (P1 #3)" {
    const allocator = testing.allocator;
    const t0: i64 = 1_700_000_000_000;
    var conn = try openMemoryDb(t0);
    defer conn.close();

    var acc: TurnUsageAccumulator = .{};
    defer acc.deinit(allocator);
    try acc.recordTry(allocator, .{ .mode = .turn_total, .model = "claude-opus-4-7", .input = 100, .output = 20 });
    try acc.recordTry(allocator, .{ .mode = .turn_total, .model = "claude-haiku-4-5", .input = 50, .output = 10 });
    try recordTurnRun(conn, allocator, &acc, .{
        .turn_id = "t-multi",
        .origin_runtime_id = "rt-1",
        .provider = "claude",
        .workspace_id = "ws-1",
        .local_thread_id = "th-1",
        .started_at_ms = t0,
        .finished_at_ms = t0 + 1000,
        .status = "completed",
    });

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const summary = try querySummary(conn, arena_state.allocator(), "rt-1", .{ .range = "7d" }, t0 + 2000);
    try testing.expectEqual(@as(u64, 1), summary.totals.turns);
    try testing.expectEqual(@as(usize, 1), summary.by_provider.len);
    try testing.expectEqualStrings("claude", summary.by_provider[0].provider);
    try testing.expectEqual(@as(u64, 1), summary.by_provider[0].totals.turns);
    try testing.expectEqual(@as(u64, 150), summary.by_provider[0].totals.input);
    try testing.expectEqual(@as(usize, 2), summary.models.len);
}
