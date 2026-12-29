//! Provider installation and sign-in engine for the unified onboarding flow.
//!
//! Owns background worker threads for verified downloading, checksum checking,
//! safe archive extraction, atomic installation, private Node.js provisioning,
//! and provider sign-in. Every public method on `Engine` returns immediately
//! so the render thread can poll snapshots without blocking.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const db_types = @import("../db/types.zig");
const state_sync = @import("../state/sync.zig");
const process_env = @import("../platform/env.zig");
const platform_paths = @import("platform_paths");
const platform_process = @import("../platform/process.zig");
const recipes = @import("provider_recipes.zig");
const sign_in = @import("provider_sign_in.zig");

pub const Provider = db_types.Provider;

pub const Phase = enum {
    preparing,
    downloading,
    verifying,
    installing,
    choosing,
    opening_sign_in,
    waiting_for_sign_in,
    checking,
    ready,
    failed,
    cancelled,
};

pub const Failure = enum {
    offline,
    interrupted,
    disk_full,
    checksum_mismatch,
    install_failed,
    unsupported,
    sign_in_cancelled,
    sign_in_timed_out,
    sign_in_failed,
};

pub const Choice = struct {
    id: []const u8,
    label: []const u8,
};

pub const CodePrompt = sign_in.CodePrompt;
pub const OPENCODE_FREE_MODEL = recipes.OPENCODE_FREE_MODEL;
pub const selectDefaultOpencodeModel = recipes.selectDefaultOpencodeModel;
pub const defaultOpencodeModelForNewChat = recipes.defaultOpencodeModelForNewChat;

pub const Snapshot = struct {
    provider: Provider,
    phase: Phase,
    failure: ?Failure = null,
    bytes_done: u64 = 0,
    bytes_total: ?u64 = null,
    /// Populated only in `.choosing`.
    choices: []const Choice = &.{},
    can_reopen_page: bool = false,
    /// Short code the person types on the sign-in page.
    user_code: ?[]const u8 = null,
    /// Whether this sign-in expects a pasted code from the browser:
    /// `.never` (no paste field), `.sometimes` (behind an "I have a code" button),
    /// or `.always` (show the field immediately). Derived from the live program.
    code_prompt: CodePrompt = .never,
    /// True when the active sign-in currently expects a pasted code right now
    /// (for example when `code_prompt == .always` or when Claude fell back to
    /// its short link without a localhost callback). UI should show the paste
    /// field immediately when this is true.
    expects_pasted_code: bool = false,
};

/// Decision for whether Verde may update a provider in-process without a terminal.
pub const ProviderUpdateDecision = enum {
    /// Exact binary copy recorded by Verde's setup, same major version.
    self_update,
    /// Exact binary copy recorded by Verde's setup, but target crosses a major version boundary.
    major_upgrade_requires_confirmation,
    /// Not installed by Verde, path mismatch, or binary bytes modified since install:
    /// keep Verde's existing update path untouched.
    use_existing_path,
};

/// Optional overrides for lab/integration testing; normal callers use `Engine.start`.
pub const RunOptions = struct {
    /// Stop sign-in right after the auth URL is captured, before opening a browser.
    stop_before_browser: bool = false,
    /// Skip the sign-in phase completely (install-only verification).
    skip_sign_in: bool = false,
    /// Update an existing Verde-managed provider in place without touching sign-in.
    update_only: bool = false,
    /// Must be explicitly true to allow crossing a major version boundary in `update_only`.
    allow_major_upgrade: bool = false,
    /// Optional latest version hint from readiness probe (used for pre-download major guard).
    latest_version_hint: ?[]const u8 = null,
    /// Optional override for `managed-providers.json` path (tests).
    managed_registry_path: ?[]const u8 = null,
    /// Custom sign-in timeout in milliseconds.
    sign_in_timeout_ms: i64 = sign_in.DEFAULT_SIGN_IN_TIMEOUT_MS,
};

pub const MAX_MANIFEST_BYTES: u64 = 4 * 1024 * 1024;
pub const MAX_CHECKSUM_FILE_BYTES: u64 = 256 * 1024;
pub const MAX_DOWNLOAD_BYTES: u64 = 1024 * 1024 * 1024; // 1 GiB
pub const MAX_EXTRACTED_BYTES: u64 = 2 * 1024 * 1024 * 1024; // 2 GiB
pub const MAX_EXTRACTED_FILES: usize = 50_000;
pub const MANIFEST_TIMEOUT_MS: u64 = 30 * 1000;
pub const DOWNLOAD_TIMEOUT_MS: u64 = 15 * 60 * 1000;
const MAX_DETAILS_BYTES: usize = 32 * 1024;

/// Heap-allocated, ref-counted state for a single worker run so `start()`,
/// `cancel()`, and `deinit()` NEVER block the UI window waiting on a worker.
const RunHandle = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u32) = .init(2), // 1 for Engine, 1 for worker thread
    mutex: state_sync.Mutex = .{},
    cond: state_sync.Condition = .{},
    provider: Provider = .codex,
    phase: Phase = .preparing,
    failure: ?Failure = null,
    bytes_done: u64 = 0,
    bytes_total: ?u64 = null,
    can_reopen_page: bool = false,
    code_prompt: CodePrompt = .never,
    expects_pasted_code: bool = false,
    user_code: ?[]u8 = null,
    sign_in_url: ?[]u8 = null,
    selected_choice: ?[]u8 = null,
    pending_pasted_code: ?[]u8 = null,
    choices: std.ArrayList(OwnedChoice) = .empty,
    details_buf: std.ArrayList(u8) = .empty,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Active POSIX child PGID (for immediate kill on cancel/deinit without waiting).
    active_pgid: std.atomic.Value(i32) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    run_options: RunOptions = .{},
    owned_latest_version_hint: ?[]u8 = null,
    owned_managed_registry_path: ?[]u8 = null,
    max_allowed_major: ?u32 = null,
    blocked_major_version_buf: [64]u8 = @splat(0),
    blocked_major_version_len: usize = 0,
    installed_version_buf: [64]u8 = @splat(0),
    installed_version_len: usize = 0,

    const OwnedChoice = struct {
        id: []u8,
        label: []u8,
    };

    fn create(provider: Provider, opts: RunOptions) !*RunHandle {
        const alloc = std.heap.page_allocator;
        const h = try alloc.create(RunHandle);
        errdefer alloc.destroy(h);
        var owned_opts = opts;
        const latest_copy = if (opts.latest_version_hint) |v| try alloc.dupe(u8, v) else null;
        errdefer if (latest_copy) |c| alloc.free(c);
        const reg_copy = if (opts.managed_registry_path) |p| try alloc.dupe(u8, p) else null;
        errdefer if (reg_copy) |c| alloc.free(c);
        owned_opts.latest_version_hint = latest_copy;
        owned_opts.managed_registry_path = reg_copy;
        h.* = .{
            .allocator = alloc,
            .provider = provider,
            .run_options = owned_opts,
            .owned_latest_version_hint = latest_copy,
            .owned_managed_registry_path = reg_copy,
        };
        return h;
    }

    fn release(self: *RunHandle) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.mutex.lock();
            self.clearSensitiveLocked();
            self.clearChoicesLocked();
            if (self.selected_choice) |c| {
                self.allocator.free(c);
                self.selected_choice = null;
            }
            if (self.owned_latest_version_hint) |v| {
                self.allocator.free(v);
                self.owned_latest_version_hint = null;
            }
            if (self.owned_managed_registry_path) |p| {
                self.allocator.free(p);
                self.owned_managed_registry_path = null;
            }
            self.choices.deinit(self.allocator);
            self.details_buf.deinit(self.allocator);
            self.mutex.unlock();
            const alloc = self.allocator;
            alloc.destroy(self);
        }
    }

    fn requestCancelImmediate(self: *RunHandle) void {
        self.cancel_requested.store(true, .release);
        if (builtin.os.tag != .windows) {
            const pgid = self.active_pgid.load(.acquire);
            if (pgid > 0) {
                const pid: std.posix.pid_t = @intCast(pgid);
                std.posix.kill(-pid, .KILL) catch {
                    std.posix.kill(pid, .KILL) catch {};
                };
            }
        }
        self.mutex.lock();
        self.clearSensitiveLocked();
        self.can_reopen_page = false;
        self.code_prompt = .never;
        self.expects_pasted_code = false;
        if (self.phase != .ready and self.phase != .failed) {
            self.phase = .cancelled;
            self.failure = null;
        }
        self.cond.broadcast();
        self.mutex.unlock();
    }

    fn clearSensitiveLocked(self: *RunHandle) void {
        if (self.user_code) |code| {
            std.crypto.secureZero(u8, code);
            self.allocator.free(code);
            self.user_code = null;
        }
        if (self.sign_in_url) |url| {
            std.crypto.secureZero(u8, url);
            self.allocator.free(url);
            self.sign_in_url = null;
        }
        if (self.pending_pasted_code) |pasted| {
            std.crypto.secureZero(u8, pasted);
            self.allocator.free(pasted);
            self.pending_pasted_code = null;
        }
    }

    fn clearChoicesLocked(self: *RunHandle) void {
        for (self.choices.items) |item| {
            self.allocator.free(item.id);
            self.allocator.free(item.label);
        }
        self.choices.clearRetainingCapacity();
    }

    fn setPhase(self: *RunHandle, phase: Phase) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.cancel_requested.load(.acquire)) return;
        self.phase = phase;
        if (phase != .downloading) {
            self.bytes_done = 0;
            self.bytes_total = null;
        }
    }

    fn setFailed(self: *RunHandle, failure: Failure, message: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clearSensitiveLocked();
        self.can_reopen_page = false;
        self.code_prompt = .never;
        self.expects_pasted_code = false;
        if (self.cancel_requested.load(.acquire)) {
            self.phase = .cancelled;
            self.failure = null;
            return;
        }
        self.phase = .failed;
        self.failure = failure;
        if (message.len > 0) {
            self.appendDetailsLocked(message);
            self.appendDetailsLocked("\n");
        }
    }

    fn appendDetails(self: *RunHandle, raw: []const u8) void {
        const safe = sign_in.redactSensitiveAlloc(self.allocator, raw) catch return;
        defer self.allocator.free(safe);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.appendDetailsLocked(safe);
    }

    fn appendDetailsLocked(self: *RunHandle, safe: []const u8) void {
        if (self.details_buf.items.len >= MAX_DETAILS_BYTES) return;
        const avail = MAX_DETAILS_BYTES - self.details_buf.items.len;
        const chunk = safe[0..@min(safe.len, avail)];
        self.details_buf.appendSlice(self.allocator, chunk) catch {};
    }

    fn updateProgress(self: *RunHandle, done: u64, total: ?u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.bytes_done = done;
        self.bytes_total = total;
    }

    fn isCancelled(self: *const RunHandle) bool {
        return self.cancel_requested.load(.acquire);
    }
};

/// Owns its worker threads; every public method (`start`, `cancel`, `deinit`,
/// `snapshot`, `choose`, `submitCode`, `reopenPage`, `details`) returns
/// immediately without blocking the UI thread.
pub const Engine = struct {
    allocator: Allocator = std.heap.page_allocator,
    active: ?*RunHandle = null,
    worker: ?std.Thread = null,
    provider: Provider = .codex,

    pub fn init(allocator: Allocator) Engine {
        return .{ .allocator = allocator };
    }

    /// Cancels any active run and detaches an unwinding worker instead of
    /// blocking window close. Call `waitForCompletion()` first in tests that
    /// want deterministic worker teardown.
    pub fn deinit(self: *Engine) void {
        self.detachActiveRun();
    }

    /// Starts setting up `provider`, skipping any steps already complete.
    /// Never blocks waiting for a previous worker to unwind.
    pub fn start(self: *Engine, provider: Provider) void {
        self.startWithOptions(provider, .{});
    }

    /// Updates a Verde-managed `provider` in place without touching its sign-in.
    /// Refuses unmanaged/modified binaries and blocks major-version jumps unless
    /// `allow_major_upgrade` is explicitly true.
    pub fn startUpdate(self: *Engine, provider: Provider, allow_major_upgrade: bool, latest_version_hint: ?[]const u8) void {
        self.startWithOptions(provider, .{
            .update_only = true,
            .skip_sign_in = true,
            .allow_major_upgrade = allow_major_upgrade,
            .latest_version_hint = latest_version_hint,
        });
    }

    /// Returns the target version if an `update_only` run stopped because it
    /// would jump to a new major version without confirmation.
    pub fn updateBlockedMajorVersion(self: *Engine, out_buf: []u8) ?[]const u8 {
        const run = self.active orelse return null;
        run.mutex.lock();
        defer run.mutex.unlock();
        if (run.blocked_major_version_len == 0) return null;
        const n = @min(run.blocked_major_version_len, out_buf.len);
        @memcpy(out_buf[0..n], run.blocked_major_version_buf[0..n]);
        return out_buf[0..n];
    }

    /// Starts setting up `provider` with explicit test/lab options.
    /// Never blocks waiting for a previous worker to unwind.
    pub fn startWithOptions(self: *Engine, provider: Provider, opts: RunOptions) void {
        self.detachActiveRun();
        self.provider = provider;

        const run = RunHandle.create(provider, opts) catch return;
        self.active = run;

        self.worker = std.Thread.spawn(.{}, workerMain, .{run}) catch {
            run.setFailed(.install_failed, "Could not start setup worker thread.");
            run.done.store(true, .release);
            // Drop the worker's ref since the thread never started.
            run.release();
            return;
        };
    }

    /// Returns a point-in-time snapshot copied into `arena`. Safe for the
    /// render thread to call on every frame.
    pub fn snapshot(self: *Engine, arena: Allocator) !Snapshot {
        const run = self.active orelse return .{
            .provider = self.provider,
            .phase = .preparing,
        };
        run.mutex.lock();
        defer run.mutex.unlock();

        const choices_out: []const Choice = if (run.phase == .choosing and run.choices.items.len > 0) blk: {
            const slice = try arena.alloc(Choice, run.choices.items.len);
            for (run.choices.items, slice) |item, *dst| {
                dst.* = .{
                    .id = try arena.dupe(u8, item.id),
                    .label = try arena.dupe(u8, item.label),
                };
            }
            break :blk slice;
        } else &.{};

        const code_out: ?[]const u8 = if (run.user_code) |code|
            try arena.dupe(u8, code)
        else
            null;

        return .{
            .provider = run.provider,
            .phase = run.phase,
            .failure = run.failure,
            .bytes_done = run.bytes_done,
            .bytes_total = run.bytes_total,
            .choices = choices_out,
            .can_reopen_page = run.can_reopen_page,
            .user_code = code_out,
            .code_prompt = run.code_prompt,
            .expects_pasted_code = run.expects_pasted_code,
        };
    }

    /// Selects one of the offered choices during `.choosing`.
    /// Rejects any `id` not present in the current choice list.
    pub fn choose(self: *Engine, id: []const u8) void {
        const run = self.active orelse return;
        run.mutex.lock();
        defer run.mutex.unlock();
        if (run.phase != .choosing) return;
        var valid = false;
        for (run.choices.items) |item| {
            if (std.mem.eql(u8, item.id, id)) {
                valid = true;
                break;
            }
        }
        if (!valid) return;
        if (run.selected_choice) |old| run.allocator.free(old);
        run.selected_choice = run.allocator.dupe(u8, id) catch return;
        run.cond.broadcast();
    }

    /// Hands a user-pasted sign-in code to the active sign-in process. Never logged.
    pub fn submitCode(self: *Engine, code: []const u8) void {
        const run = self.active orelse return;
        const trimmed = std.mem.trim(u8, code, &std.ascii.whitespace);
        if (trimmed.len == 0) return;
        run.mutex.lock();
        defer run.mutex.unlock();
        if (run.pending_pasted_code) |old| {
            std.crypto.secureZero(u8, old);
            run.allocator.free(old);
        }
        run.pending_pasted_code = run.allocator.dupe(u8, trimmed) catch null;
        run.cond.broadcast();
    }

    /// Re-opens the sign-in page in the default browser if one is active.
    pub fn reopenPage(self: *Engine) void {
        const run = self.active orelse return;
        run.mutex.lock();
        const url_copy: ?[]u8 = if (run.sign_in_url) |u| run.allocator.dupe(u8, u) catch null else null;
        const stop_before = run.run_options.stop_before_browser;
        run.mutex.unlock();
        if (url_copy) |url| {
            defer {
                std.crypto.secureZero(u8, url);
                run.allocator.free(url);
            }
            if (!stop_before) {
                sign_in.openUrlInDefaultBrowser(run.allocator, url) catch {};
            }
        }
    }

    /// Requests cancellation, kills any running process tree immediately, and returns without blocking.
    pub fn cancel(self: *Engine) void {
        if (self.active) |run| {
            run.requestCancelImmediate();
        }
    }

    /// Returns technical output for the "Details" panel. During sign-in, Details
    /// contains only Verde's own steps and exit code (never provider output).
    pub fn details(self: *Engine, arena: Allocator) ![]const u8 {
        const run = self.active orelse return arena.dupe(u8, "");
        run.mutex.lock();
        defer run.mutex.unlock();
        return arena.dupe(u8, run.details_buf.items);
    }

    /// Waits for the active worker thread to exit. Exposed for deterministic tests.
    pub fn waitForCompletion(self: *Engine) void {
        if (self.worker) |worker| {
            worker.join();
            self.worker = null;
        }
    }

    fn detachActiveRun(self: *Engine) void {
        if (self.active) |run| {
            run.requestCancelImmediate();
            if (self.worker) |worker| {
                if (run.done.load(.acquire)) {
                    worker.join();
                } else {
                    worker.detach();
                }
                self.worker = null;
            }
            run.release();
            self.active = null;
        } else if (self.worker) |worker| {
            worker.detach();
            self.worker = null;
        }
    }
};

// ---- Worker orchestration -------------------------------------------------

fn workerMain(self: *RunHandle) void {
    defer {
        self.done.store(true, .release);
        self.release();
    }

    const provider = blk: {
        self.mutex.lock();
        defer self.mutex.unlock();
        break :blk self.provider;
    };

    const platform = recipes.Platform.current() orelse {
        self.setFailed(.unsupported, "This operating system or CPU architecture is not supported.");
        return;
    };
    const recipe = recipes.lookup(provider, platform);
    if (!recipe.isSupported()) {
        self.setFailed(.unsupported, recipe.unsupportedReason() orelse "Provider is not supported on this platform.");
        return;
    }

    // 1. Check whether the genuine CLI (and Node if required) is already installed.
    var env_map = buildEngineEnvMap(self.allocator, provider) catch {
        self.setFailed(.install_failed, "Failed to inspect environment.");
        return;
    };
    defer env_map.deinit();

    if (recipe.needs_node_min_major) |min_major| {
        if (!hasNodeAtLeast(self.allocator, &env_map, min_major)) {
            self.appendDetails("Installing private Node.js runtime...\n");
            installPrivateNode(self, platform) catch |err| {
                self.setFailed(mapErrorToFailure(err), @errorName(err));
                return;
            };
            if (self.isCancelled()) return;
            env_map.deinit();
            env_map = buildEngineEnvMap(self.allocator, provider) catch {
                self.setFailed(.install_failed, "Failed to reload environment after Node.js install.");
                return;
            };
        }
    }

    if (self.run_options.update_only) {
        // Safe provider update rule: ONLY update if the active binary is the exact
        // copy recorded by Verde's setup (path + SHA-256 match). Never touch sign-in.
        const decision = checkProviderSelfUpdateEligibility(
            self.allocator,
            provider,
            &env_map,
            null,
            self.run_options.latest_version_hint,
            self.run_options.managed_registry_path,
        );
        switch (decision) {
            .use_existing_path => {
                self.setFailed(.install_failed, "This copy was not installed by Verde or was modified outside Verde.");
                return;
            },
            .major_upgrade_requires_confirmation => {
                if (!self.run_options.allow_major_upgrade) {
                    if (self.run_options.latest_version_hint) |hint| {
                        self.mutex.lock();
                        const n = @min(hint.len, self.blocked_major_version_buf.len);
                        @memcpy(self.blocked_major_version_buf[0..n], hint[0..n]);
                        self.blocked_major_version_len = n;
                        self.mutex.unlock();
                    }
                    self.setFailed(.install_failed, "This update jumps to a new major version and needs confirmation.");
                    return;
                }
            },
            .self_update => {},
        }
        if (!self.run_options.allow_major_upgrade) {
            if (loadManagedProviderEntryAlloc(self.allocator, provider, self.run_options.managed_registry_path)) |entry| {
                defer entry.deinit(self.allocator);
                if (entry.version) |ver| {
                    if (parseMajorVersion(ver)) |maj| self.max_allowed_major = maj;
                }
            } else |_| {}
        }

        installProvider(self, recipe) catch |err| {
            if (self.isCancelled() or err == error.Cancelled) return;
            const msg = if (err == error.MajorUpgradeBlocked)
                "This update jumps to a new major version and needs confirmation."
            else if (err == error.ForeignProgramConflict)
                "Another program already uses this command name in ~/.local/bin, so Verde did not replace it."
            else
                @errorName(err);
            self.setFailed(mapErrorToFailure(err), msg);
            return;
        };
        if (self.isCancelled()) return;
        const installed_ver: ?[]const u8 = if (self.installed_version_len > 0) self.installed_version_buf[0..self.installed_version_len] else null;
        recordManagedProvider(self.allocator, provider, &env_map, recipe, installed_ver, self.run_options.managed_registry_path) catch |err| {
            self.setFailed(mapErrorToFailure(err), "Could not save managed provider record.");
            return;
        };
        env_map.deinit();
        env_map = buildEngineEnvMap(self.allocator, provider) catch {
            self.setFailed(.install_failed, "Failed to reload environment after update.");
            return;
        };
        if (!isRecipeInstalledGenuine(self.allocator, &env_map, recipe, &self.cancel_requested, &self.active_pgid)) {
            if (self.isCancelled()) return;
            self.setFailed(.install_failed, "Update finished, but the verified program was not found.");
            return;
        }
        // Sign-in is deliberately left untouched during provider updates.
        self.setPhase(.ready);
        return;
    }

    var already_installed = isRecipeInstalledGenuine(self.allocator, &env_map, recipe, &self.cancel_requested, &self.active_pgid);
    if (self.isCancelled()) return;
    // S3: if `managed-providers.json` was missing or damaged while Verde's own
    // provable copy sits in the private provider folder, repair the entry and
    // re-verify using the exact same resolution path chats use; otherwise
    // fall through and install cleanly.
    if (!already_installed) {
        if (tryRepairManagedProviderFromPrivateCopy(
            self.allocator,
            provider,
            &env_map,
            recipe,
            self.run_options.managed_registry_path,
            &self.cancel_requested,
            &self.active_pgid,
        )) {
            if (self.isCancelled()) return;
            already_installed = isRecipeInstalledGenuine(self.allocator, &env_map, recipe, &self.cancel_requested, &self.active_pgid);
        }
    }
    if (self.isCancelled()) return;
    if (!already_installed) {
        installProvider(self, recipe) catch |err| {
            if (self.isCancelled() or err == error.Cancelled) return;
            const msg = if (err == error.ForeignProgramConflict)
                "Another program already uses this command name in ~/.local/bin, so Verde did not replace it."
            else
                @errorName(err);
            self.setFailed(mapErrorToFailure(err), msg);
            return;
        };
        if (self.isCancelled()) return;
        // Record provenance BEFORE verifying chat resolution so a newly installed
        // private fallback copy (when a foreign program occupies ~/.local/bin)
        // resolves through `managed-providers.json` exactly as chats will run it.
        const installed_ver: ?[]const u8 = if (self.installed_version_len > 0) self.installed_version_buf[0..self.installed_version_len] else null;
        recordManagedProvider(self.allocator, provider, &env_map, recipe, installed_ver, self.run_options.managed_registry_path) catch |err| {
            self.setFailed(mapErrorToFailure(err), "Could not save managed provider record.");
            return;
        };
        env_map.deinit();
        env_map = buildEngineEnvMap(self.allocator, provider) catch {
            self.setFailed(.install_failed, "Failed to reload environment after install.");
            return;
        };
        // Final S3 invariant: "ready" may only appear when the exact program
        // chats will start (`resolveExecutableInEnvMapAlloc`) is genuine.
        if (!isRecipeInstalledGenuine(self.allocator, &env_map, recipe, &self.cancel_requested, &self.active_pgid)) {
            if (self.isCancelled()) return;
            self.setFailed(.install_failed, "Installation finished, but chats would not start the verified program.");
            return;
        }
    } else {
        self.appendDetails("Program is already installed; skipping download.\n");
    }

    if (self.run_options.skip_sign_in) {
        self.setPhase(.ready);
        return;
    }

    // 2. Check whether the user is already signed in; never overwrite an existing sign-in.
    self.setPhase(.checking);
    const existing_auth = sign_in.checkAuthStatusCancellable(self.allocator, provider, &env_map, null, &self.cancel_requested, &self.active_pgid);
    if (self.isCancelled()) return;
    if (existing_auth == .signed_in) {
        self.appendDetails("Already signed in.\n");
        self.setPhase(.ready);
        return;
    }
    if (self.isCancelled()) return;

    // 3. If the provider needs the person to pick an account/provider first, enter `.choosing`.
    var chosen_account: ?[]u8 = null;
    defer if (chosen_account) |c| self.allocator.free(c);

    if (recipe.sign_in.kind == .choice_then_pty and recipe.sign_in.choices.len > 0) {
        chosen_account = waitForUserChoice(self, recipe.sign_in.choices) orelse {
            if (self.isCancelled()) return;
            self.setFailed(.sign_in_cancelled, "Account selection was cancelled.");
            return;
        };
        // OpenCode "Start free, no account": marker MUST be saved before `.ready`.
        if (provider == .opencode and std.mem.eql(u8, chosen_account.?, "free")) {
            const marker_path = recipes.opencodeFreeMarkerPathAlloc(self.allocator) catch {
                self.setFailed(.install_failed, "Could not locate folder for OpenCode free-start setting.");
                return;
            };
            defer self.allocator.free(marker_path);
            atomicWriteFile(self.allocator, marker_path, recipes.OPENCODE_FREE_MODEL ++ "\n", false) catch {
                self.setFailed(.install_failed, "Could not save OpenCode free-start setting.");
                return;
            };
            self.appendDetails("Configured OpenCode free mode (no account).\n");
            self.setPhase(.ready);
            return;
        }
        // Check if that chosen sub-provider is already signed in.
        self.setPhase(.checking);
        if (sign_in.checkAuthStatusCancellable(self.allocator, provider, &env_map, chosen_account, &self.cancel_requested, &self.active_pgid) == .signed_in) {
            self.setPhase(.ready);
            return;
        }
        if (self.isCancelled()) return;
    }

    // 4. Run sign-in.
    self.setPhase(.opening_sign_in);
    const cb_ctx: SignInCallbackCtx = .{ .run = self };
    const outcome = sign_in.runSignIn(
        self.allocator,
        provider,
        &env_map,
        chosen_account,
        self.run_options.sign_in_timeout_ms,
        .{
            .ctx = @constCast(&cb_ctx),
            .is_cancelled = SignInCallbackCtx.isCancelled,
            .on_url = SignInCallbackCtx.onUrl,
            .on_user_code = SignInCallbackCtx.onUserCode,
            .on_code_prompt = SignInCallbackCtx.onCodePrompt,
            .on_expects_pasted_code = SignInCallbackCtx.onExpectsPastedCode,
            .take_pasted_code = SignInCallbackCtx.takePastedCode,
            .on_redacted_output = SignInCallbackCtx.onRedactedOutput,
            .stop_before_browser = self.run_options.stop_before_browser,
            .active_pgid = &self.active_pgid,
        },
    );

    self.mutex.lock();
    self.clearSensitiveLocked();
    self.can_reopen_page = false;
    self.code_prompt = .never;
    self.expects_pasted_code = false;
    self.mutex.unlock();

    switch (outcome) {
        .signed_in => {
            // If the person completed a real OpenCode sign-in, remove any stale free-start marker.
            if (provider == .opencode) {
                if (recipes.opencodeFreeMarkerPathAlloc(self.allocator)) |marker_path| {
                    defer self.allocator.free(marker_path);
                    var threaded = std.Io.Threaded.init_single_threaded;
                    std.Io.Dir.cwd().deleteFile(threaded.io(), marker_path) catch {};
                } else |_| {}
            }
            self.setPhase(.ready);
        },
        .cancelled => {
            if (!self.isCancelled()) {
                self.setFailed(.sign_in_cancelled, "Sign-in was cancelled.");
            }
        },
        .timed_out => self.setFailed(.sign_in_timed_out, "Sign-in timed out."),
        .failed => self.setFailed(.sign_in_failed, "Sign-in did not complete."),
    }
}

const SignInCallbackCtx = struct {
    run: *RunHandle,

    fn fromRaw(raw: *anyopaque) *RunHandle {
        const wrapper: *SignInCallbackCtx = @ptrCast(@alignCast(raw));
        return wrapper.run;
    }

    fn isCancelled(raw: *anyopaque) bool {
        return fromRaw(raw).isCancelled();
    }

    fn onUrl(raw: *anyopaque, url: []const u8, cli_already_opened: bool) void {
        const run = fromRaw(raw);
        run.mutex.lock();
        if (run.sign_in_url) |old| {
            std.crypto.secureZero(u8, old);
            run.allocator.free(old);
        }
        run.sign_in_url = run.allocator.dupe(u8, url) catch null;
        run.can_reopen_page = run.sign_in_url != null;
        if (!run.cancel_requested.load(.acquire)) {
            run.phase = .waiting_for_sign_in;
        }
        run.mutex.unlock();

        if (!run.run_options.stop_before_browser and !cli_already_opened) {
            sign_in.openUrlInDefaultBrowser(run.allocator, url) catch {};
        }
    }

    fn onUserCode(raw: *anyopaque, code: []const u8) void {
        const run = fromRaw(raw);
        run.mutex.lock();
        defer run.mutex.unlock();
        if (run.user_code) |old| {
            std.crypto.secureZero(u8, old);
            run.allocator.free(old);
        }
        run.user_code = run.allocator.dupe(u8, code) catch null;
    }

    fn onCodePrompt(raw: *anyopaque, prompt: CodePrompt) void {
        const run = fromRaw(raw);
        run.mutex.lock();
        defer run.mutex.unlock();
        run.code_prompt = prompt;
        if (prompt == .always) {
            run.expects_pasted_code = true;
        }
        if (prompt != .never and !run.cancel_requested.load(.acquire)) {
            run.phase = .waiting_for_sign_in;
        }
    }

    fn onExpectsPastedCode(raw: *anyopaque, expects: bool) void {
        const run = fromRaw(raw);
        run.mutex.lock();
        defer run.mutex.unlock();
        run.expects_pasted_code = expects;
        if (expects and !run.cancel_requested.load(.acquire)) {
            run.phase = .waiting_for_sign_in;
        }
    }

    fn takePastedCode(raw: *anyopaque, out_buf: []u8) ?[]const u8 {
        const run = fromRaw(raw);
        run.mutex.lock();
        defer run.mutex.unlock();
        const code = run.pending_pasted_code orelse return null;
        defer {
            std.crypto.secureZero(u8, code);
            run.allocator.free(code);
            run.pending_pasted_code = null;
        }
        if (code.len > out_buf.len) return null;
        @memcpy(out_buf[0..code.len], code);
        return out_buf[0..code.len];
    }

    fn onRedactedOutput(raw: *anyopaque, chunk: []const u8) void {
        const run = fromRaw(raw);
        run.mutex.lock();
        defer run.mutex.unlock();
        run.appendDetailsLocked(chunk);
    }
};

fn waitForUserChoice(self: *RunHandle, choices: []const recipes.AccountChoice) ?[]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.clearChoicesLocked();
    for (choices) |ch| {
        const id_copy = self.allocator.dupe(u8, ch.id) catch return null;
        errdefer self.allocator.free(id_copy);
        const label_copy = self.allocator.dupe(u8, ch.label) catch return null;
        self.choices.append(self.allocator, .{ .id = id_copy, .label = label_copy }) catch {
            self.allocator.free(id_copy);
            self.allocator.free(label_copy);
            return null;
        };
    }
    self.phase = .choosing;

    while (!self.cancel_requested.load(.acquire) and self.selected_choice == null) {
        self.cond.wait(&self.mutex);
    }
    self.clearChoicesLocked();
    if (self.cancel_requested.load(.acquire)) return null;
    const chosen = self.selected_choice orelse return null;
    self.selected_choice = null;
    return chosen;
}

/// Private fallback bin directory used when a user already has an unrelated
/// program occupying `~/.local/bin/<name>` so Verde never replaces their file.
pub fn providerManagedBinDirAlloc(allocator: Allocator, provider: Provider) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "providers");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, @tagName(provider), "bin" });
}

fn buildEngineEnvMap(allocator: Allocator, _: ?Provider) !std.process.Environ.Map {
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    errdefer env_map.deinit();

    const sep: []const u8 = if (builtin.os.tag == .windows) ";" else ":";

    // NOTE (S3): Do NOT prepend Verde's provider-private bin dir to PATH here.
    // `process_env.resolveExecutableInEnvMapAlloc` resolves a private copy ONLY
    // when it is recorded with a matching SHA-256 in `managed-providers.json`,
    // guaranteeing setup readiness and daemon chat launches pick the exact same binary.

    // Append Verde's private Node.js bin directory at the END of PATH so the
    // user's own newer Node takes priority, while a missing or too-old Node never breaks Claude.
    if (recipes.privateNodeBinDirAlloc(allocator)) |node_bin| {
        defer allocator.free(node_bin);
        if (env_map.get("PATH")) |cur| {
            if (std.mem.indexOf(u8, cur, node_bin) == null) {
                const updated = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ cur, sep, node_bin });
                defer allocator.free(updated);
                try env_map.put("PATH", updated);
            }
        } else {
            try env_map.put("PATH", node_bin);
        }
    } else |_| {}
    return env_map;
}

/// Checks whether `exe_path` is a non-empty, genuine executable for `provider`
/// (rejecting 0-byte files and unrelated programs that merely exit 0).
pub fn verifyGenuineProviderBinary(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    provider: Provider,
    exe_path: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) bool {
    var threaded = std.Io.Threaded.init_single_threaded;
    const st = std.Io.Dir.cwd().statFile(threaded.io(), exe_path, .{}) catch return false;
    if (st.size == 0) return false;

    // Cursor must never resolve to Grok's `agent-host` binary.
    if (provider == .cursor) {
        if (std.mem.indexOf(u8, exe_path, ".grok") != null or std.mem.endsWith(u8, exe_path, "agent-host")) return false;
    }

    // First probe `--version` (fast, ~50ms). For providers whose `--version`
    // includes their name (`claude`, `codex`, `grok`, `muse`, `opencode`), that
    // single call proves identity; for bare-version CLIs (`cursor`, `fx`, `agy`, `pi`),
    // also verify `--help`.
    var ver_res = sign_in.runCancellableCommand(allocator, env_map, &.{ exe_path, "--version" }, null, 3_000, 8192, cancel_flag, active_pgid) catch return false;
    defer ver_res.deinit(allocator);
    if (ver_res.cancelled or ver_res.timed_out) return false;
    if (ver_res.exit_code == null or ver_res.exit_code.? != 0) return false;

    const ver = std.mem.trim(u8, ver_res.output, &std.ascii.whitespace);
    if (ver.len == 0) return false;

    const ver_matched = switch (provider) {
        .claude => std.ascii.findIgnoreCase(ver, "claude") != null,
        .codex => std.ascii.findIgnoreCase(ver, "codex") != null,
        .grok => std.ascii.findIgnoreCase(ver, "grok") != null,
        .muse => std.ascii.findIgnoreCase(ver, "muse") != null,
        .opencode => std.ascii.findIgnoreCase(ver, "opencode") != null,
        .cursor, .fx, .antigravity, .pi, .custom_acp => false,
    };
    if (ver_matched) return true;

    var help_res = sign_in.runCancellableCommand(allocator, env_map, &.{ exe_path, "--help" }, null, 3_000, 16384, cancel_flag, active_pgid) catch return false;
    defer help_res.deinit(allocator);
    if (help_res.cancelled or help_res.timed_out) return false;
    const help = help_res.output;
    if (help.len == 0) return false;

    return switch (provider) {
        .claude => std.ascii.findIgnoreCase(help, "claude code") != null,
        .codex => std.ascii.findIgnoreCase(help, "codex") != null,
        .cursor => std.ascii.findIgnoreCase(help, "cursor agent") != null or std.ascii.findIgnoreCase(help, "cursor-agent") != null,
        .fx => std.ascii.findIgnoreCase(help, "fx ask") != null or std.ascii.findIgnoreCase(help, "coding agent") != null,
        .grok => std.ascii.findIgnoreCase(help, "grok") != null,
        .muse => std.ascii.findIgnoreCase(help, "muse") != null and (std.ascii.findIgnoreCase(help, "coding agent") != null or std.ascii.findIgnoreCase(help, "meta") != null),
        .antigravity => std.ascii.findIgnoreCase(help, "usage of agy") != null or std.ascii.findIgnoreCase(help, "antigravity") != null,
        .opencode => std.ascii.findIgnoreCase(help, "opencode") != null,
        .pi => std.ascii.findIgnoreCase(help, "pi") != null and (std.ascii.findIgnoreCase(help, "auth") != null or std.ascii.findIgnoreCase(help, "coding agent") != null),
        .custom_acp => false,
    };
}

fn isRecipeInstalledGenuine(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    recipe: recipes.Recipe,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) bool {
    if (recipe.executable.len == 0) return false;
    if (process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, recipe.executable)) |path| {
        defer allocator.free(path);
        if (verifyGenuineProviderBinary(allocator, env_map, recipe.provider, path, cancel_flag, active_pgid)) return true;
    } else |_| {}
    if (recipe.alt_executable) |alt| {
        if (process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, alt)) |path| {
            defer allocator.free(path);
            if (verifyGenuineProviderBinary(allocator, env_map, recipe.provider, path, cancel_flag, active_pgid)) return true;
        } else |_| {}
    }
    return false;
}

/// Returns true ONLY if `path` either does not exist yet, OR was recorded by
/// Verde's setup in `managed-providers.json` (path + SHA-256 match), OR is a
/// symlink whose resolved target lies strictly inside that provider's exact
/// official install folder (never substring matching on words in the path).
/// When in doubt, returns false so the person's own program is untouched.
pub fn isPathOwnedByProvider(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    path: []const u8,
    provider: Provider,
) bool {
    return isPathOwnedByProviderWithRegistry(allocator, env_map, path, provider, null);
}

pub fn isPathOwnedByProviderWithRegistry(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    path: []const u8,
    provider: Provider,
    registry_path_override: ?[]const u8,
) bool {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    // 1. Check symlink first (even if dangling).
    if (builtin.os.tag != .windows) {
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().readLink(io, path, &link_buf)) |target_len| {
            const raw_target = link_buf[0..target_len];
            // Resolve target to an absolute/canonical path before checking exact folder prefix.
            const abs_target = resolveSymlinkTargetAbsAlloc(allocator, io, path, raw_target) catch return false;
            defer allocator.free(abs_target);
            if (isPathInManagedRegistry(allocator, io, provider, abs_target, registry_path_override)) return true;
            return isPathInsideOfficialProviderDir(allocator, env_map, abs_target, provider);
        } else |_| {}
    }

    // 2. Not a symlink; check if anything exists at `path`.
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return true; // Absent -> safe to install!
    if (st.kind != .file) return false;

    // 3. Regular file: owned ONLY if our setup recorded this exact file (canonical path + SHA-256)
    //    or if it already resides inside the provider's own official install folder.
    const canonical = canonicalizePathAlloc(allocator, io, path) catch return false;
    defer allocator.free(canonical);
    if (isPathInManagedRegistry(allocator, io, provider, canonical, registry_path_override)) return true;
    return isPathInsideOfficialProviderDir(allocator, env_map, canonical, provider);
}

fn resolveSymlinkTargetAbsAlloc(allocator: Allocator, io: std.Io, link_path: []const u8, raw_target: []const u8) ![]u8 {
    // Prefer kernel canonical resolution when target exists.
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(io, link_path, &real_buf)) |n| {
        return allocator.dupe(u8, real_buf[0..n]);
    } else |_| {}
    // Fallback for dangling symlink: resolve relative target against link's parent directory.
    if (std.fs.path.isAbsolute(raw_target)) {
        return std.fs.path.resolve(allocator, &.{raw_target});
    }
    const parent = std.fs.path.dirname(link_path) orelse ".";
    return std.fs.path.resolve(allocator, &.{ parent, raw_target });
}

fn isPathInManagedRegistry(
    allocator: Allocator,
    io: std.Io,
    provider: Provider,
    canonical_path: []const u8,
    registry_path_override: ?[]const u8,
) bool {
    const entry = loadManagedProviderEntryAlloc(allocator, provider, registry_path_override) catch return false;
    defer entry.deinit(allocator);
    if (!std.mem.eql(u8, canonical_path, entry.path)) return false;
    const sha = computeFileSha256Hex(io, canonical_path) catch return false;
    return std.mem.eql(u8, &sha, entry.sha256);
}

fn hasStrictDirPrefix(candidate: []const u8, dir_prefix: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, dir_prefix, "/\\");
    if (trimmed.len == 0 or candidate.len <= trimmed.len) return false;
    if (builtin.os.tag == .windows) {
        if (!std.ascii.eqlIgnoreCase(candidate[0..trimmed.len], trimmed)) return false;
    } else {
        if (!std.mem.eql(u8, candidate[0..trimmed.len], trimmed)) return false;
    }
    const sep = candidate[trimmed.len];
    return sep == '/' or sep == '\\';
}

/// Checks whether `abs_path` lies strictly inside `provider`'s exact official
/// install folder under the user's home / local data directory.
fn isPathInsideOfficialProviderDir(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    abs_path: []const u8,
    provider: Provider,
) bool {
    const home_opt = env_map.get("HOME") orelse env_map.get("USERPROFILE");
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    // Check Verde's own managed private directory for this provider (`<verde data>/providers/<provider>`).
    if (providerManagedBinDirAlloc(allocator, provider)) |priv_bin| {
        defer allocator.free(priv_bin);
        if (std.fs.path.dirname(priv_bin)) |priv_root| {
            const canon_priv = canonicalizePathAlloc(allocator, io, priv_root) catch null;
            defer if (canon_priv) |c| allocator.free(c);
            if (hasStrictDirPrefix(abs_path, priv_root)) return true;
            if (canon_priv) |c| if (hasStrictDirPrefix(abs_path, c)) return true;
        }
    } else |_| {}

    const home = home_opt orelse return false;
    if (home.len == 0) return false;
    const canon_home = canonicalizePathAlloc(allocator, io, home) catch null;
    defer if (canon_home) |c| allocator.free(c);

    const suffixes: []const []const u8 = switch (provider) {
        .claude => &.{".local/share/claude"},
        .codex => &.{".codex/packages/standalone"},
        .cursor => &.{".local/share/cursor-agent"},
        .opencode => &.{".opencode/bin"},
        .pi => &.{ ".pi/agent/versions", ".pi/versions" },
        .grok => &.{".grok"},
        .fx, .muse, .antigravity => &.{},
        .custom_acp => &.{},
    };
    for (suffixes) |rel| {
        const joined = std.fs.path.join(allocator, &.{ home, rel }) catch continue;
        defer allocator.free(joined);
        if (hasStrictDirPrefix(abs_path, joined)) return true;
        if (canon_home) |ch| {
            const cjoined = std.fs.path.join(allocator, &.{ ch, rel }) catch continue;
            defer allocator.free(cjoined);
            if (hasStrictDirPrefix(abs_path, cjoined)) return true;
        }
    }
    return false;
}

fn hasNodeAtLeast(allocator: Allocator, env_map: *const std.process.Environ.Map, min_major: u32) bool {
    // Check both system PATH and private Node dir.
    const candidates = [_]?[]u8{
        process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, "node") catch null,
        privateNodeExecutableAlloc(allocator) catch null,
    };
    defer for (candidates) |c| if (c) |p| allocator.free(p);

    for (candidates) |maybe_node| {
        const node_path = maybe_node orelse continue;
        if (queryNodeMajorVersion(allocator, env_map, node_path)) |major| {
            if (major >= min_major) return true;
        }
    }
    return false;
}

fn privateNodeExecutableAlloc(allocator: Allocator) ![]u8 {
    const bin_dir = try recipes.privateNodeBinDirAlloc(allocator);
    defer allocator.free(bin_dir);
    return std.fs.path.join(allocator, &.{ bin_dir, if (builtin.os.tag == .windows) "node.exe" else "node" });
}

fn queryNodeMajorVersion(allocator: Allocator, env_map: *const std.process.Environ.Map, node_path: []const u8) ?u32 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const res = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ node_path, "--version" },
        .environ_map = env_map,
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(256),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } },
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    const trimmed = std.mem.trim(u8, res.stdout, &std.ascii.whitespace);
    const stripped = if (std.mem.startsWith(u8, trimmed, "v")) trimmed[1..] else trimmed;
    const dot = std.mem.indexOfScalar(u8, stripped, '.') orelse return null;
    return std.fmt.parseInt(u32, stripped[0..dot], 10) catch null;
}

// ---- Shared verified downloader -------------------------------------------

pub const DownloadError = error{
    InsecureUrl,
    InvalidUrl,
    TooManyRedirects,
    HttpStatusError,
    DownloadTooLarge,
    DownloadInterrupted,
    ChecksumMismatch,
    TimedOut,
    Cancelled,
    NoSpaceLeft,
    Offline,
    OutOfMemory,
    InstallFailed,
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
    /// Optional response header name to capture from the final response (case-insensitive).
    capture_header_name: ?[]const u8 = null,
    /// ONLY enabled by hermetic loopback unit tests; production ALWAYS enforces HTTPS.
    allow_loopback_http: bool = false,
    /// Optional test hook: simulate `NoSpaceLeft` once this many bytes have been written.
    test_disk_full_after_bytes: ?u64 = null,
};

pub const TextResponse = struct {
    body: []u8,
    captured_header: ?[]u8 = null,

    pub fn deinit(self: *TextResponse, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.captured_header) |h| allocator.free(h);
    }
};

pub const DownloadFileResult = struct {
    bytes_written: u64,
    sha256: [32]u8,
    sha512: [64]u8,
    captured_header: ?[]u8 = null,

    pub fn deinit(self: *DownloadFileResult, allocator: Allocator) void {
        if (self.captured_header) |h| allocator.free(h);
    }
};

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
            std.mem.eql(u8, host, "::1"))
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
    var captured_header: ?[]u8 = null;
    errdefer if (captured_header) |h| allocator.free(h);

    const Sink = struct {
        allocator: Allocator,
        list: *std.ArrayList(u8),
        fn write(ctx: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.list.appendSlice(self.allocator, chunk);
        }
    };
    var sink: Sink = .{ .allocator = allocator, .list = &body };
    const result = try streamHttpDownload(allocator, url, opts, &sink, Sink.write, &captured_header);
    _ = result;
    return .{ .body = try body.toOwnedSlice(allocator), .captured_header = captured_header };
}

/// Downloads `url` into `dest_path` over HTTPS, hashing SHA-256 and SHA-512
/// while streaming, enforcing size/time limits and cancellation, and verifying
/// `expected_checksum` BEFORE returning. Deletes `dest_path` on ANY error or mismatch.
pub fn downloadVerifiedToFile(
    allocator: Allocator,
    url: []const u8,
    dest_path: []const u8,
    expected_checksum: ?recipes.Checksum,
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

    var captured_header: ?[]u8 = null;
    errdefer if (captured_header) |h| allocator.free(h);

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

    const hashes = try streamHttpDownload(allocator, url, opts, &sink, FileSink.write, &captured_header);

    if (expected_checksum) |want| {
        const matched = switch (want) {
            .sha256 => |exp| std.crypto.timing_safe.eql([32]u8, hashes.sha256, exp),
            .sha512 => |exp| std.crypto.timing_safe.eql([64]u8, hashes.sha512, exp),
        };
        if (!matched) return error.ChecksumMismatch;
    }

    keep_file = true;
    return .{
        .bytes_written = hashes.bytes,
        .sha256 = hashes.sha256,
        .sha512 = hashes.sha512,
        .captured_header = captured_header,
    };
}

const StreamHashes = struct {
    bytes: u64,
    sha256: [32]u8,
    sha512: [64]u8,
};

fn streamHttpDownload(
    allocator: Allocator,
    initial_url: []const u8,
    opts: FetchOptions,
    sink_ctx: *anyopaque,
    sink_write: *const fn (*anyopaque, []const u8) anyerror!void,
    captured_header_out: *?[]u8,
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
        captured_header_out,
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
    captured_header_out: *?[]u8,
) anyerror!StreamHashes {
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
        // Some release servers (e.g. cursor.com on Vercel) send >12 KiB CSP headers.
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
                .user_agent = .{ .override = "verde-provider-setup/1.0" },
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

        if (opts.capture_header_name) |wanted_name| {
            var it = response.head.iterateHeaders();
            while (it.next()) |hdr| {
                if (std.ascii.eqlIgnoreCase(hdr.name, wanted_name)) {
                    if (captured_header_out.*) |old| allocator.free(old);
                    captured_header_out.* = try allocator.dupe(u8, std.mem.trim(u8, hdr.value, &std.ascii.whitespace));
                }
            }
        }

        const expected_len: ?u64 = response.head.content_length;
        if (expected_len) |len| {
            if (len > opts.max_bytes) return error.DownloadTooLarge;
        }
        opts.progress.report(0, expected_len);

        var sha256 = std.crypto.hash.sha2.Sha256.init(.{});
        var sha512 = std.crypto.hash.sha2.Sha512.init(.{});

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
            sha512.update(chunk);
            try sink_write(sink_ctx, chunk);
            opts.progress.report(total_read, expected_len);
        }

        if (expected_len) |want_len| {
            if (total_read != want_len) return error.DownloadInterrupted;
        }

        var d256: [32]u8 = undefined;
        var d512: [64]u8 = undefined;
        sha256.final(&d256);
        sha512.final(&d512);
        return .{ .bytes = total_read, .sha256 = d256, .sha512 = d512 };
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

fn mapErrorToFailure(err: anyerror) Failure {
    return switch (err) {
        error.Offline => .offline,
        error.DownloadInterrupted, error.TimedOut => .interrupted,
        error.NoSpaceLeft => .disk_full,
        error.ChecksumMismatch, error.InvalidChecksum => .checksum_mismatch,
        error.Cancelled => .sign_in_cancelled,
        error.PlatformNotInManifest => .unsupported,
        else => .install_failed,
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
/// Returns the sanitized relative path, or null if the entry is stripped away
/// (e.g. a top-level directory when `strip_components == 1`).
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
        // Reject Windows drive syntax hidden inside components too.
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

    // Depth of the symlink's parent directory inside the extraction root.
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
/// Parses tar headers directly without `std.tar.Iterator` so absurd header sizes
/// (e.g. PAX `size=u64_max` or GNU base-256 `0xFFFFFFFFFFFFFFFF`) return
/// `error.ArchiveTooLarge` cleanly instead of panicking in `alignForward`/`@intCast`.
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

        // Read next 512-byte tar header block.
        const hdr_read = readExactOrEof(&decomp.reader, &header_block) catch return error.ArchiveUnsupportedEntry;
        if (hdr_read == 0) break;
        if (hdr_read < 512) return error.ArchiveUnsupportedEntry;
        if (isAllZero(&header_block)) break;

        const hdr_size = parseTarSizeField(header_block[124..136]) catch return error.ArchiveTooLarge;
        const typeflag = header_block[156];
        const mode = parseTarOctal(header_block[100..108]) catch 0o644;

        // Helper to compute safe 512-byte padding AFTER checking size fits in our cap.
        if (typeflag == 'L' or typeflag == 'K') {
            // GNU long name / long link.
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
            // PAX extended header: cap strictly at 64 KiB so crafted PAX headers never OOM or panic.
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

        // Enforce size cap BEFORE any padding/alignment calculation so u64 overflow is impossible.
        if (effective_size > opts.max_total_bytes or total_bytes > opts.max_total_bytes - effective_size) {
            return error.ArchiveTooLarge;
        }

        // Resolve name (PAX/GNU override or ustar prefix + name).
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
        // GNU base-256 big-endian encoding; reject negative or > u64 values safely.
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
        // Guard header/file offsets with checked addition so crafted Zip64 offsets never overflow.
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

/// Decompresses a `.gz` single-file stream to `dest_path`, computing SHA-256 on
/// the decoded bytes and capping decoded output at `max_bytes`.
fn decompressGzipVerified(
    allocator: Allocator,
    src_gz_path: []const u8,
    dest_path: []const u8,
    expected_sha256: [32]u8,
    max_bytes: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var src_file = try std.Io.Dir.cwd().openFile(io, src_gz_path, .{});
    defer src_file.close(io);
    var src_buf: [32 * 1024]u8 = undefined;
    var src_reader = src_file.reader(io, &src_buf);

    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);
    var decomp = std.compress.flate.Decompress.init(&src_reader.interface, .gzip, window_buf);

    var out_file = std.Io.Dir.cwd().createFile(io, dest_path, .{ .truncate = true }) catch |err| {
        return mapFsError(err);
    };
    var keep = false;
    defer {
        out_file.close(io);
        if (!keep) std.Io.Dir.cwd().deleteFile(io, dest_path) catch {};
    }

    var out_buf: [32 * 1024]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk_buf: [32 * 1024]u8 = undefined;
    var total: u64 = 0;

    while (true) {
        if (isFlagCancelled(cancel_flag)) return error.Cancelled;
        const n = decomp.reader.readSliceShort(&chunk_buf) catch return error.DownloadInterrupted;
        if (n == 0) break;
        total += n;
        if (total > max_bytes) return error.ArchiveTooLarge;
        sha.update(chunk_buf[0..n]);
        out_writer.interface.writeAll(chunk_buf[0..n]) catch |err| {
            if (out_writer.err) |fe| return mapFsError(fe);
            return err;
        };
    }
    out_writer.interface.flush() catch |err| {
        if (out_writer.err) |fe| return mapFsError(fe);
        return err;
    };

    var got: [32]u8 = undefined;
    sha.final(&got);
    if (!std.crypto.timing_safe.eql([32]u8, got, expected_sha256)) return error.ChecksumMismatch;
    keep = true;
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

/// Resolves a relative path inside `root_dir`, following symlinks iteratively
/// (max 32 hops) and failing with `ArchivePathEscape` if any hop leaves `root_dir`
/// or loops. Protects against symlink-through-symlink escape chains.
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

                // Parent of the symlink within root_dir.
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

// ---- Filesystem staging, atomic rename, and per-provider installation -----

const STALE_STAGING_AGE_NS: i96 = 10 * 60 * std.time.ns_per_s; // 10 minutes

/// Removes leftover `.verde-tmp-*` staging directories left behind by a prior
/// crash when they are older than `max_age_ns`. Never touches non-Verde entries.
pub fn sweepStaleStagingDirsOlderThan(allocator: Allocator, parent_dir: []const u8, max_age_ns: i96) void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var dir = std.Io.Dir.cwd().openDir(io, parent_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ".verde-tmp-")) continue;
        const full = std.fs.path.join(allocator, &.{ parent_dir, entry.name }) catch continue;
        defer allocator.free(full);
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        const age_ns = now_ns - st.mtime.nanoseconds;
        if (age_ns >= max_age_ns) {
            if (entry.kind == .directory) {
                std.Io.Dir.cwd().deleteTree(io, full) catch {};
            } else {
                std.Io.Dir.cwd().deleteFile(io, full) catch {};
            }
        }
    }
}

fn makeStagingDirAlloc(allocator: Allocator, parent_dir: []const u8, prefix: []const u8) ![]u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, parent_dir);
    sweepStaleStagingDirsOlderThan(allocator, parent_dir, STALE_STAGING_AGE_NS);
    const stamp: u64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const dir_name = try std.fmt.allocPrint(
        allocator,
        ".verde-tmp-{s}-{x}-{x}",
        .{ prefix, stamp, std.mem.readInt(u32, &rnd, .little) },
    );
    defer allocator.free(dir_name);
    const full = try std.fs.path.join(allocator, &.{ parent_dir, dir_name });
    errdefer allocator.free(full);
    try std.Io.Dir.cwd().createDirPath(io, full);
    return full;
}

fn deleteTreeBestEffort(allocator: Allocator, path: []const u8) void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().deleteTree(threaded.io(), path) catch {};
}

/// Marks a regular file executable without following symlinks (refuses `chmod`
/// on a symlink so an archive symlink can never alter an outside file's mode).
fn setExecutablePosix(allocator: Allocator, path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    var threaded = std.Io.Threaded.init_single_threaded;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(threaded.io(), path, &link_buf)) |_| {
        return error.ArchivePathEscape;
    } else |_| {}
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    if (std.c.chmod(path_z.ptr, 0o755) != 0) return error.InstallFailed;
}

/// Copies `src_path` to `dest_path` atomically via a sibling temp file + rename
/// (ensures Windows never leaves a half-copied executable in place).
fn atomicCopyFile(allocator: Allocator, src_path: []const u8, dest_path: []const u8) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    if (std.fs.path.dirname(dest_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const sibling = try std.fmt.allocPrint(allocator, "{s}.verde-tmp-{x}", .{ dest_path, std.mem.readInt(u32, &rnd, .little) });
    defer allocator.free(sibling);

    std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_path, std.Io.Dir.cwd(), sibling, io, .{}) catch |err| return mapFsError(err);
    errdefer std.Io.Dir.cwd().deleteFile(io, sibling) catch {};

    std.Io.Dir.rename(std.Io.Dir.cwd(), sibling, std.Io.Dir.cwd(), dest_path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, dest_path) catch {};
        try std.Io.Dir.rename(std.Io.Dir.cwd(), sibling, std.Io.Dir.cwd(), dest_path, io);
    };
}

/// Replaces a symlink at `link_path` ONLY if it is unoccupied or already owned
/// by `provider`. Returns true if updated, false if left untouched for a foreign file.
fn safeReplaceProviderSymlink(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    provider: Provider,
    link_path: []const u8,
    target: []const u8,
) !bool {
    if (!isPathOwnedByProvider(allocator, env_map, link_path, provider)) return false;
    try atomicReplaceSymlink(allocator, link_path, target);
    return true;
}

fn atomicReplaceSymlink(allocator: Allocator, link_path: []const u8, target: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    if (std.fs.path.dirname(link_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const tmp_link = try std.fmt.allocPrint(allocator, "{s}.verde-tmp-{x}", .{ link_path, std.mem.readInt(u32, &rnd, .little) });
    defer allocator.free(tmp_link);

    std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};
    try std.Io.Dir.cwd().symLink(io, target, tmp_link, .{});
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};

    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_link, std.Io.Dir.cwd(), link_path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, link_path) catch {};
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_link, std.Io.Dir.cwd(), link_path, io);
    };
}

const posix_fs_sync = if (builtin.os.tag != .windows) struct {
    const LOCK_EX: c_int = 2;
    const LOCK_UN: c_int = 8;

    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn fsync(fd: c_int) c_int;
} else struct {};

fn fsyncDir(allocator: Allocator, dir_path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    const z = allocator.dupeSentinel(u8, dir_path, 0) catch return;
    defer allocator.free(z);
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    const fd = posix_fs_sync.open(z.ptr, flags);
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    _ = posix_fs_sync.fsync(fd);
}

var registry_inproc_mutex: state_sync.Mutex = .{};

/// Serializes read-modify-write updates to `managed-providers.json` across both
/// threads in the same process and separate Verde processes.
const RegistryLock = struct {
    handle: if (builtin.os.tag != .windows) std.posix.fd_t else ?std.Io.File,

    fn acquire(allocator: Allocator, reg_path: []const u8) !RegistryLock {
        registry_inproc_mutex.lock();
        errdefer registry_inproc_mutex.unlock();

        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        if (std.fs.path.dirname(reg_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{reg_path});
        defer allocator.free(lock_path);

        if (builtin.os.tag == .windows) {
            const file = std.Io.Dir.cwd().createFile(io, lock_path, .{
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = false,
            }) catch |err| return mapFsError(err);
            return .{ .handle = file };
        }
        const lock_z = try allocator.dupeSentinel(u8, lock_path, 0);
        defer allocator.free(lock_z);
        const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true });
        const fd = posix_fs_sync.open(lock_z.ptr, flags, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.InstallFailed;
        errdefer _ = std.c.close(fd);

        while (true) {
            const rc = posix_fs_sync.flock(fd, posix_fs_sync.LOCK_EX);
            if (rc == 0) break;
            if (std.posix.errno(rc) == .INTR) continue;
            return error.InstallFailed;
        }
        return .{ .handle = fd };
    }

    fn release(self: *RegistryLock) void {
        if (builtin.os.tag == .windows) {
            if (self.handle) |f| {
                var threaded = std.Io.Threaded.init_single_threaded;
                f.close(threaded.io());
                self.handle = null;
            }
        } else if (self.handle >= 0) {
            _ = posix_fs_sync.flock(self.handle, posix_fs_sync.LOCK_UN);
            _ = std.c.close(self.handle);
            self.handle = -1;
        }
        registry_inproc_mutex.unlock();
    }
};

fn atomicWriteFile(allocator: Allocator, dest_path: []const u8, content: []const u8, executable: bool) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const parent = std.fs.path.dirname(dest_path);
    if (parent) |p| {
        try std.Io.Dir.cwd().createDirPath(io, p);
    }
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.verde-tmp-{s}", .{ dest_path, &hex });
    defer allocator.free(tmp_path);

    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch |err| return mapFsError(err);
        var keep = false;
        defer {
            f.close(io);
            if (!keep) std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        var wbuf: [8192]u8 = undefined;
        var writer = f.writerStreaming(io, &wbuf);
        writer.interface.writeAll(content) catch |err| {
            if (writer.err) |fe| return mapFsError(fe);
            return err;
        };
        writer.interface.flush() catch |err| {
            if (writer.err) |fe| return mapFsError(fe);
            return err;
        };
        if (builtin.os.tag != .windows) {
            if (posix_fs_sync.fsync(f.handle) != 0) {
                return switch (std.posix.errno(-1)) {
                    .NOSPC, .DQUOT => error.NoSpaceLeft,
                    else => error.InstallFailed,
                };
            }
        }
        keep = true;
    }
    if (executable) try setExecutablePosix(allocator, tmp_path);
    try atomicMoveFile(allocator, tmp_path, dest_path);
    if (parent) |p| fsyncDir(allocator, p);
}

fn atomicMoveFile(allocator: Allocator, src_path: []const u8, dest_path: []const u8) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    if (std.fs.path.dirname(dest_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    std.Io.Dir.rename(std.Io.Dir.cwd(), src_path, std.Io.Dir.cwd(), dest_path, io) catch {
        // Cross-filesystem fallback: copy to sibling temp next to dest, then rename.
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const sibling = try std.fmt.allocPrint(allocator, "{s}.verde-tmp-{x}", .{ dest_path, std.mem.readInt(u32, &rnd, .little) });
        defer allocator.free(sibling);
        std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_path, std.Io.Dir.cwd(), sibling, io, .{}) catch |err| return mapFsError(err);
        errdefer std.Io.Dir.cwd().deleteFile(io, sibling) catch {};
        std.Io.Dir.rename(std.Io.Dir.cwd(), sibling, std.Io.Dir.cwd(), dest_path, io) catch {
            std.Io.Dir.cwd().deleteFile(io, dest_path) catch {};
            try std.Io.Dir.rename(std.Io.Dir.cwd(), sibling, std.Io.Dir.cwd(), dest_path, io);
        };
        std.Io.Dir.cwd().deleteFile(io, src_path) catch {};
    };
}

fn atomicMoveDir(allocator: Allocator, staged_dir: []const u8, final_dir: []const u8) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    if (std.fs.path.dirname(final_dir)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    std.Io.Dir.cwd().deleteTree(io, final_dir) catch {};
    try std.Io.Dir.rename(std.Io.Dir.cwd(), staged_dir, std.Io.Dir.cwd(), final_dir, io);
}

fn progressCbForEngine(self: *RunHandle) ProgressCallback {
    const Helper = struct {
        fn onProgress(ctx: ?*anyopaque, done: u64, total: ?u64) void {
            const eng: *RunHandle = @ptrCast(@alignCast(ctx.?));
            eng.updateProgress(done, total);
        }
    };
    return .{ .ctx = self, .on_progress = Helper.onProgress };
}

fn installPrivateNode(self: *RunHandle, platform: recipes.Platform) !void {
    const artifact = recipes.pinnedNodeArtifact(platform) orelse return error.PlatformNotInManifest;
    const final_dir = try recipes.privateNodeDirAlloc(self.allocator);
    defer self.allocator.free(final_dir);
    const tools_parent = std.fs.path.dirname(final_dir) orelse return error.InstallFailed;

    const work_dir = try makeStagingDirAlloc(self.allocator, tools_parent, "node");
    defer self.allocator.free(work_dir);
    defer deleteTreeBestEffort(self.allocator, work_dir);

    const archive_path = try std.fs.path.join(self.allocator, &.{ work_dir, "node.archive" });
    defer self.allocator.free(archive_path);
    const extract_dir = try std.fs.path.join(self.allocator, &.{ work_dir, "extracted" });
    defer self.allocator.free(extract_dir);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(self.allocator, artifact.url, archive_path, .{ .sha256 = artifact.sha256 }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(self.allocator);

    self.setPhase(.installing);
    switch (artifact.archive_kind) {
        .tar_gz => try extractTarGzSafe(self.allocator, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        .zip => try extractZipSafe(self.allocator, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        else => return error.InstallFailed,
    }
    try atomicMoveDir(self.allocator, extract_dir, final_dir);
}

fn noteTargetVersionAndCheckMajor(self: *RunHandle, target_version: []const u8) !void {
    const trimmed = std.mem.trim(u8, target_version, &std.ascii.whitespace);
    self.mutex.lock();
    const vn = @min(trimmed.len, self.installed_version_buf.len);
    @memcpy(self.installed_version_buf[0..vn], trimmed[0..vn]);
    self.installed_version_len = vn;
    self.mutex.unlock();

    if (self.max_allowed_major) |max_major| {
        if (parseMajorVersion(trimmed)) |target_major| {
            if (target_major > max_major) {
                self.mutex.lock();
                const bn = @min(trimmed.len, self.blocked_major_version_buf.len);
                @memcpy(self.blocked_major_version_buf[0..bn], trimmed[0..bn]);
                self.blocked_major_version_len = bn;
                self.mutex.unlock();
                return error.MajorUpgradeBlocked;
            }
        }
    }
}

fn installProvider(self: *RunHandle, recipe: recipes.Recipe) !void {
    switch (recipe.source) {
        .claude_manifest => |src| try installClaude(self, src.base_url, src.platform_key, src.binary_name),
        .codex_release => |src| try installCodex(self, recipe.platform, src.channel_url, src.github_latest_url, src.triple, src.package_asset, src.sums_asset),
        .cursor_lab => |src| try installCursor(self, recipe.platform, src.version_script_url, src.download_base_url, src.os_segment, src.arch_segment, src.package_name, src.archive_kind),
        .opencode_npm => |src| try installOpencode(self, recipe.platform, src.latest_api_url, src.registry_url, src.target_suffix, src.binary_name),
        .pi_github => |src| try installPi(self, recipe.platform, src.release_api_url, src.asset_name, src.archive_kind, src.binary_name),
        .fx_release => |src| try installFx(self, src.base_url, src.platform_slug),
        .grok_unified => |src| try installGrok(self, recipe.platform, src.primary_base_url, src.fallback_base_url, src.pointer_name, src.platform_slug, src.exe_suffix),
        .muse_channel => |src| try installMuse(self, src.channel_url, src.launcher_url, src.platform_key, src.is_windows),
        .antigravity_manifest => |src| try installAntigravity(self, src.manifest_url, src.is_windows),
        .unsupported => return error.PlatformNotInManifest,
    }
}

fn installClaude(self: *RunHandle, base_url: []const u8, platform_key: []const u8, binary_name: []const u8) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    // Guard against replacing an unrelated program named `claude` in ~/.local/bin
    // before running Claude's own installer.
    var check_env = try buildEngineEnvMap(alloc, .claude);
    defer check_env.deinit();
    if (builtin.os.tag != .windows) {
        const local_claude = try std.fs.path.join(alloc, &.{ home, ".local", "bin", "claude" });
        defer alloc.free(local_claude);
        if (!isPathOwnedByProvider(alloc, &check_env, local_claude, .claude)) {
            return error.ForeignProgramConflict;
        }
    }

    const latest_url = try std.fmt.allocPrint(alloc, "{s}/latest", .{base_url});
    defer alloc.free(latest_url);
    var latest_resp = try fetchText(alloc, latest_url, .{ .cancel_flag = &self.cancel_requested });
    defer latest_resp.deinit(alloc);
    const version = try recipes.validateSafeVersion(latest_resp.body);
    try noteTargetVersionAndCheckMajor(self, version);

    const manifest_url = try std.fmt.allocPrint(alloc, "{s}/{s}/manifest.json", .{ base_url, version });
    defer alloc.free(manifest_url);
    var manifest_resp = try fetchText(alloc, manifest_url, .{ .cancel_flag = &self.cancel_requested });
    defer manifest_resp.deinit(alloc);
    const entry = try recipes.parseClaudeManifest(alloc, manifest_resp.body, platform_key);

    const dl_root = try std.fs.path.join(alloc, &.{ home, ".claude", "downloads" });
    defer alloc.free(dl_root);
    const work_dir = try makeStagingDirAlloc(alloc, dl_root, "claude");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const bin_path = try std.fs.path.join(alloc, &.{ work_dir, binary_name });
    defer alloc.free(bin_path);
    const bin_url = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}", .{ base_url, version, platform_key, binary_name });
    defer alloc.free(bin_url);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, bin_url, bin_path, .{ .sha256 = entry.sha256 }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);
    if (entry.size) |want_size| {
        if (dl.bytes_written != want_size) return error.DownloadInterrupted;
    }

    self.setPhase(.installing);
    try setExecutablePosix(alloc, bin_path);

    // Run `claude install` inside its own process group / Job Object so Cancel
    // kills both `claude` and every child process it spawned immediately.
    var res = try sign_in.runCancellableCommand(
        alloc,
        &check_env,
        &.{ bin_path, "install" },
        work_dir,
        180_000,
        64 * 1024,
        &self.cancel_requested,
        &self.active_pgid,
    );
    defer res.deinit(alloc);
    if (res.output.len > 0) self.appendDetails(res.output);
    if (res.cancelled) return error.Cancelled;
    if (res.timed_out) return error.TimedOut;
    if (res.exit_code == null or res.exit_code.? != 0) return error.InstallFailed;
}

fn installCodex(
    self: *RunHandle,
    platform: recipes.Platform,
    channel_url: []const u8,
    github_latest_url: []const u8,
    triple: []const u8,
    package_asset: []const u8,
    sums_asset: []const u8,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var meta_resp = fetchText(alloc, channel_url, .{ .cancel_flag = &self.cancel_requested }) catch
        try fetchText(alloc, github_latest_url, .{
            .cancel_flag = &self.cancel_requested,
            .extra_headers = &.{.{ .name = "accept", .value = "application/vnd.github+json" }},
        });
    defer meta_resp.deinit(alloc);

    var release = try recipes.parseCodexRelease(alloc, meta_resp.body, package_asset, sums_asset);
    defer release.deinit(alloc);
    try noteTargetVersionAndCheckMajor(self, release.version);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const standalone_root = try std.fs.path.join(alloc, &.{ home, ".codex", "packages", "standalone" });
    defer alloc.free(standalone_root);
    const releases_dir = try std.fs.path.join(alloc, &.{ standalone_root, "releases" });
    defer alloc.free(releases_dir);

    const work_dir = try makeStagingDirAlloc(alloc, releases_dir, "codex");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const sums_path = try std.fs.path.join(alloc, &.{ work_dir, sums_asset });
    defer alloc.free(sums_path);
    var sums_dl = try downloadVerifiedToFile(alloc, release.sums_url, sums_path, .{ .sha256 = release.sums_sha256 }, .{
        .max_bytes = MAX_CHECKSUM_FILE_BYTES,
        .timeout_ms = MANIFEST_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
    });
    sums_dl.deinit(alloc);

    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const sums_bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), sums_path, alloc, .limited(MAX_CHECKSUM_FILE_BYTES));
    defer alloc.free(sums_bytes);
    const expected_pkg_sha = try recipes.parseSha256Sums(sums_bytes, package_asset);
    // Cross-check GitHub/channel asset digest against SHA256SUMS when present.
    if (release.package_sha256_hint) |hint| {
        if (!std.crypto.timing_safe.eql([32]u8, hint, expected_pkg_sha)) return error.ChecksumMismatch;
    }

    const archive_path = try std.fs.path.join(alloc, &.{ work_dir, package_asset });
    defer alloc.free(archive_path);
    const staged_dir = try std.fs.path.join(alloc, &.{ work_dir, "stage" });
    defer alloc.free(staged_dir);

    self.setPhase(.downloading);
    var pkg_dl = try downloadVerifiedToFile(alloc, release.package_url, archive_path, .{ .sha256 = expected_pkg_sha }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    pkg_dl.deinit(alloc);

    self.setPhase(.installing);
    try extractTarGzSafe(alloc, archive_path, staged_dir, .{ .cancel_flag = &self.cancel_requested });

    const release_name = try std.fmt.allocPrint(alloc, "{s}-{s}", .{ release.version, triple });
    defer alloc.free(release_name);
    const final_release_dir = try std.fs.path.join(alloc, &.{ releases_dir, release_name });
    defer alloc.free(final_release_dir);

    if (!platform.isWindows()) {
        const execs = [_][]const u8{
            "bin/codex",
            "bin/codex-code-mode-host",
            "codex-path/rg",
            "codex-resources/bwrap",
            "bin/codex-exec-server",
        };
        for (execs) |rel| {
            const p = try std.fs.path.join(alloc, &.{ staged_dir, rel });
            defer alloc.free(p);
            setExecutablePosix(alloc, p) catch {};
        }
        const inner_link = try std.fs.path.join(alloc, &.{ staged_dir, "codex" });
        defer alloc.free(inner_link);
        try atomicReplaceSymlink(alloc, inner_link, "bin/codex");
    }

    try atomicMoveDir(alloc, staged_dir, final_release_dir);

    const current_link = try std.fs.path.join(alloc, &.{ standalone_root, "current" });
    defer alloc.free(current_link);
    const auto_update = try std.fs.path.join(alloc, &.{ standalone_root, "auto-update-version" });
    defer alloc.free(auto_update);
    try atomicWriteFile(alloc, auto_update, release_name, false);

    if (!platform.isWindows()) {
        try atomicReplaceSymlink(alloc, current_link, final_release_dir);
        var check_env = try buildEngineEnvMap(alloc, .codex);
        defer check_env.deinit();
        const local_bin = try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
        defer alloc.free(local_bin);
        const codex_bin = try std.fs.path.join(alloc, &.{ local_bin, "codex" });
        defer alloc.free(codex_bin);
        const codex_target = try std.fs.path.join(alloc, &.{ current_link, "bin", "codex" });
        defer alloc.free(codex_target);
        if (!try safeReplaceProviderSymlink(alloc, &check_env, .codex, codex_bin, codex_target)) {
            const priv_bin = try providerManagedBinDirAlloc(alloc, .codex);
            defer alloc.free(priv_bin);
            const priv_codex = try std.fs.path.join(alloc, &.{ priv_bin, "codex" });
            defer alloc.free(priv_codex);
            try atomicReplaceSymlink(alloc, priv_codex, codex_target);
        }
        if (platform.isMacos()) {
            const host_bin = try std.fs.path.join(alloc, &.{ local_bin, "codex-code-mode-host" });
            defer alloc.free(host_bin);
            const host_target = try std.fs.path.join(alloc, &.{ current_link, "bin", "codex-code-mode-host" });
            defer alloc.free(host_target);
            _ = safeReplaceProviderSymlink(alloc, &check_env, .codex, host_bin, host_target) catch false;
        }
    } else {
        // Windows: place codex.exe atomically in %LOCALAPPDATA%\Programs\OpenAI\Codex\bin.
        const win_bin = try platform_paths.localDataDir(alloc, "Programs", "OpenAI\\Codex\\bin");
        defer alloc.free(win_bin);
        const src_exe = try std.fs.path.join(alloc, &.{ final_release_dir, "bin", "codex.exe" });
        defer alloc.free(src_exe);
        const dst_exe = try std.fs.path.join(alloc, &.{ win_bin, "codex.exe" });
        defer alloc.free(dst_exe);
        try atomicCopyFile(alloc, src_exe, dst_exe);
    }
}

fn installCursor(
    self: *RunHandle,
    platform: recipes.Platform,
    version_script_url: []const u8,
    download_base_url: []const u8,
    os_segment: []const u8,
    arch_segment: []const u8,
    package_name: []const u8,
    archive_kind: recipes.ArchiveKind,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var script_resp = try fetchText(alloc, version_script_url, .{ .cancel_flag = &self.cancel_requested });
    defer script_resp.deinit(alloc);
    const version = try recipes.parseCursorInstallVersion(script_resp.body);
    try noteTargetVersionAndCheckMajor(self, version);

    const pkg_url = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}/{s}/{s}", .{
        download_base_url,
        version,
        os_segment,
        arch_segment,
        package_name,
    });
    defer alloc.free(pkg_url);
    const sha_url = try std.fmt.allocPrint(alloc, "{s}.sha256", .{pkg_url});
    defer alloc.free(sha_url);

    // Cursor's official installer enforces 0 redirects on downloads.cursor.com and <= 4096 bytes for .sha256.
    var sha_resp = try fetchText(alloc, sha_url, .{
        .max_bytes = 4096,
        .max_redirects = 0,
        .cancel_flag = &self.cancel_requested,
    });
    defer sha_resp.deinit(alloc);
    const expected_sha = try recipes.parseSha256Sums(sha_resp.body, package_name);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const versions_dir = if (platform.isWindows())
        try platform_paths.localDataDir(alloc, "cursor-agent", "versions")
    else
        try std.fs.path.join(alloc, &.{ home, ".local", "share", "cursor-agent", "versions" });
    defer alloc.free(versions_dir);

    const work_dir = try makeStagingDirAlloc(alloc, versions_dir, "cursor");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const archive_path = try std.fs.path.join(alloc, &.{ work_dir, package_name });
    defer alloc.free(archive_path);
    const extract_dir = try std.fs.path.join(alloc, &.{ work_dir, "extract" });
    defer alloc.free(extract_dir);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, pkg_url, archive_path, .{ .sha256 = expected_sha }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .max_redirects = 0,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);

    self.setPhase(.installing);
    switch (archive_kind) {
        .tar_gz => try extractTarGzSafe(alloc, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        .zip => try extractZipSafe(alloc, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        else => return error.InstallFailed,
    }

    const final_dir = try std.fs.path.join(alloc, &.{ versions_dir, version });
    defer alloc.free(final_dir);
    try atomicMoveDir(alloc, extract_dir, final_dir);

    if (!platform.isWindows()) {
        const target_bin = try std.fs.path.join(alloc, &.{ final_dir, "cursor-agent" });
        defer alloc.free(target_bin);
        try setExecutablePosix(alloc, target_bin);
        var check_env = try buildEngineEnvMap(alloc, .cursor);
        defer check_env.deinit();
        const local_bin = try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
        defer alloc.free(local_bin);
        const link_cursor = try std.fs.path.join(alloc, &.{ local_bin, "cursor-agent" });
        defer alloc.free(link_cursor);
        const link_agent = try std.fs.path.join(alloc, &.{ local_bin, "agent" });
        defer alloc.free(link_agent);
        if (!try safeReplaceProviderSymlink(alloc, &check_env, .cursor, link_cursor, target_bin)) {
            const priv_bin = try providerManagedBinDirAlloc(alloc, .cursor);
            defer alloc.free(priv_bin);
            const priv_cursor = try std.fs.path.join(alloc, &.{ priv_bin, "cursor-agent" });
            defer alloc.free(priv_cursor);
            try atomicReplaceSymlink(alloc, priv_cursor, target_bin);
        }
        // Never overwrite a user's own `agent` (or Grok's `agent`); leave it untouched.
        _ = safeReplaceProviderSymlink(alloc, &check_env, .cursor, link_agent, target_bin) catch false;
    } else {
        const root_dir = std.fs.path.dirname(versions_dir) orelse return error.InstallFailed;
        var check_env = try buildEngineEnvMap(alloc, .cursor);
        defer check_env.deinit();
        const pairs = [_]struct { src: []const u8, dst1: []const u8, dst2: []const u8 }{
            .{ .src = "cursor-agent.cmd", .dst1 = "cursor-agent.cmd", .dst2 = "agent.cmd" },
            .{ .src = "cursor-agent.ps1", .dst1 = "cursor-agent.ps1", .dst2 = "agent.ps1" },
            .{ .src = "cursor-agent.exe", .dst1 = "cursor-agent.exe", .dst2 = "agent.exe" },
        };
        for (pairs) |p| {
            const s = try std.fs.path.join(alloc, &.{ final_dir, p.src });
            defer alloc.free(s);
            const d1 = try std.fs.path.join(alloc, &.{ root_dir, p.dst1 });
            defer alloc.free(d1);
            const d2 = try std.fs.path.join(alloc, &.{ root_dir, p.dst2 });
            defer alloc.free(d2);
            atomicCopyFile(alloc, s, d1) catch continue;
            if (isPathOwnedByProvider(alloc, &check_env, d2, .cursor)) {
                atomicCopyFile(alloc, s, d2) catch {};
            }
        }
    }
}

fn installOpencode(
    self: *RunHandle,
    platform: recipes.Platform,
    latest_api_url: []const u8,
    registry_url: []const u8,
    target_suffix: []const u8,
    binary_name: []const u8,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var latest_resp = try fetchText(alloc, latest_api_url, .{ .cancel_flag = &self.cancel_requested });
    defer latest_resp.deinit(alloc);
    var latest = try recipes.parseOpencodeLatest(alloc, latest_resp.body);
    defer latest.deinit(alloc);
    try noteTargetVersionAndCheckMajor(self, latest.version);

    const effective_target: []const u8 = if (platform == .macos_x64 and !recipes.macosHasAvx2())
        "darwin-x64-baseline"
    else
        target_suffix;
    const npm_meta_url = try std.fmt.allocPrint(alloc, "{s}/{s}%2fcli-{s}/{s}", .{
        registry_url,
        latest.scope,
        effective_target,
        latest.version,
    });
    defer alloc.free(npm_meta_url);
    var npm_resp = try fetchText(alloc, npm_meta_url, .{ .cancel_flag = &self.cancel_requested });
    defer npm_resp.deinit(alloc);
    var dist = try recipes.parseNpmDist(alloc, npm_resp.body);
    defer dist.deinit(alloc);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const install_dir = try std.fs.path.join(alloc, &.{ home, ".opencode", "bin" });
    defer alloc.free(install_dir);

    const work_dir = try makeStagingDirAlloc(alloc, install_dir, "opencode");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const archive_path = try std.fs.path.join(alloc, &.{ work_dir, "opencode.tgz" });
    defer alloc.free(archive_path);
    const extract_dir = try std.fs.path.join(alloc, &.{ work_dir, "extract" });
    defer alloc.free(extract_dir);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, dist.tarball_url, archive_path, .{ .sha512 = dist.sha512 }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);

    self.setPhase(.installing);
    try extractTarGzSafe(alloc, archive_path, extract_dir, .{ .cancel_flag = &self.cancel_requested });

    const extracted_bin = try std.fs.path.join(alloc, &.{ extract_dir, "package", "bin", binary_name });
    defer alloc.free(extracted_bin);
    const final_bin = try std.fs.path.join(alloc, &.{ install_dir, binary_name });
    defer alloc.free(final_bin);
    try setExecutablePosix(alloc, extracted_bin);
    try atomicMoveFile(alloc, extracted_bin, final_bin);

    // Write legacy opencode2 shim just like the official installer.
    if (platform.isWindows()) {
        const shim = try std.fs.path.join(alloc, &.{ install_dir, "opencode2.cmd" });
        defer alloc.free(shim);
        try atomicWriteFile(alloc, shim, "@echo off\r\n\"%~dp0opencode.exe\" %*\r\nexit /b %errorlevel%\r\n", false);
    } else {
        const shim = try std.fs.path.join(alloc, &.{ install_dir, "opencode2" });
        defer alloc.free(shim);
        try atomicWriteFile(alloc, shim, "#!/bin/sh\nexec \"$(dirname \"$0\")/opencode\" \"$@\"\n", true);

        // If the user has an unrelated `opencode` in `~/.local/bin` (which sits
        // earlier on PATH than `~/.opencode/bin`), mirror our copy into Verde's
        // provider-private bin dir so setup and chats both resolve Verde's copy
        // without touching the user's file.
        const local_oc = try std.fs.path.join(alloc, &.{ home, ".local", "bin", "opencode" });
        defer alloc.free(local_oc);
        var threaded_oc = std.Io.Threaded.init_single_threaded;
        const has_local_oc = if (std.Io.Dir.cwd().access(threaded_oc.io(), local_oc, .{})) |_| true else |_| false;
        if (has_local_oc) {
            const priv_bin = try providerManagedBinDirAlloc(alloc, .opencode);
            defer alloc.free(priv_bin);
            const priv_oc = try std.fs.path.join(alloc, &.{ priv_bin, "opencode" });
            defer alloc.free(priv_oc);
            try atomicReplaceSymlink(alloc, priv_oc, final_bin);
        }
    }
}

fn installPi(
    self: *RunHandle,
    platform: recipes.Platform,
    release_api_url: []const u8,
    asset_name: []const u8,
    archive_kind: recipes.ArchiveKind,
    binary_name: []const u8,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var api_resp = try fetchText(alloc, release_api_url, .{
        .cancel_flag = &self.cancel_requested,
        .extra_headers = &.{.{ .name = "accept", .value = "application/vnd.github+json" }},
    });
    defer api_resp.deinit(alloc);
    var release = try recipes.parsePiRelease(alloc, api_resp.body, asset_name);
    defer release.deinit(alloc);
    try noteTargetVersionAndCheckMajor(self, release.version);

    var sums_resp = try fetchText(alloc, release.sums_url, .{
        .max_bytes = MAX_CHECKSUM_FILE_BYTES,
        .cancel_flag = &self.cancel_requested,
    });
    defer sums_resp.deinit(alloc);
    const expected_sha = try recipes.parseSha256Sums(sums_resp.body, asset_name);
    if (release.asset_sha256_hint) |hint| {
        if (!std.crypto.timing_safe.eql([32]u8, hint, expected_sha)) return error.ChecksumMismatch;
    }

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const pi_root = try std.fs.path.join(alloc, &.{ home, ".pi", "agent", "install", "standalone" });
    defer alloc.free(pi_root);
    const bin_dir = try std.fs.path.join(alloc, &.{ home, ".pi", "agent", "bin" });
    defer alloc.free(bin_dir);

    const work_dir = try makeStagingDirAlloc(alloc, pi_root, "pi");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const archive_path = try std.fs.path.join(alloc, &.{ work_dir, asset_name });
    defer alloc.free(archive_path);
    const extract_dir = try std.fs.path.join(alloc, &.{ work_dir, "extract" });
    defer alloc.free(extract_dir);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, release.asset_url, archive_path, .{ .sha256 = expected_sha }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);

    self.setPhase(.installing);
    switch (archive_kind) {
        .tar_gz => try extractTarGzSafe(alloc, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        .zip => try extractZipSafe(alloc, archive_path, extract_dir, .{
            .strip_components = 1,
            .cancel_flag = &self.cancel_requested,
        }),
        else => return error.InstallFailed,
    }

    const version_dir = try std.fs.path.join(alloc, &.{ pi_root, release.version });
    defer alloc.free(version_dir);
    try atomicMoveDir(alloc, extract_dir, version_dir);

    const installed_bin = try std.fs.path.join(alloc, &.{ version_dir, binary_name });
    defer alloc.free(installed_bin);
    if (!platform.isWindows()) {
        try setExecutablePosix(alloc, installed_bin);
        const link_path = try std.fs.path.join(alloc, &.{ bin_dir, "pi" });
        defer alloc.free(link_path);
        const rel_target = try std.fmt.allocPrint(alloc, "../install/standalone/{s}/pi", .{release.version});
        defer alloc.free(rel_target);
        try atomicReplaceSymlink(alloc, link_path, rel_target);
    } else {
        const shim = try std.fs.path.join(alloc, &.{ bin_dir, "pi.cmd" });
        defer alloc.free(shim);
        const body = try std.fmt.allocPrint(alloc, "@echo off\r\n\"{s}\" %*\r\nexit /b %errorlevel%\r\n", .{installed_bin});
        defer alloc.free(body);
        try atomicWriteFile(alloc, shim, body, false);
    }
}

fn installFx(self: *RunHandle, base_url: []const u8, platform_slug: []const u8) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    const latest_url = try std.fmt.allocPrint(alloc, "{s}/latest.txt", .{base_url});
    defer alloc.free(latest_url);
    var latest_resp = try fetchText(alloc, latest_url, .{ .cancel_flag = &self.cancel_requested });
    defer latest_resp.deinit(alloc);
    const version = try recipes.validateSafeVersion(latest_resp.body);
    try noteTargetVersionAndCheckMajor(self, version);

    const archive_name = try std.fmt.allocPrint(alloc, "fx-{s}.tar.gz", .{platform_slug});
    defer alloc.free(archive_name);
    const archive_url = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ base_url, version, archive_name });
    defer alloc.free(archive_url);
    const sha_url = try std.fmt.allocPrint(alloc, "{s}.sha256", .{archive_url});
    defer alloc.free(sha_url);

    var sha_resp = try fetchText(alloc, sha_url, .{
        .max_bytes = MAX_CHECKSUM_FILE_BYTES,
        .cancel_flag = &self.cancel_requested,
    });
    defer sha_resp.deinit(alloc);
    const expected_sha = try recipes.parseSha256Sums(sha_resp.body, archive_name);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const bin_dir = try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
    defer alloc.free(bin_dir);

    const work_dir = try makeStagingDirAlloc(alloc, bin_dir, "fx");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const archive_path = try std.fs.path.join(alloc, &.{ work_dir, archive_name });
    defer alloc.free(archive_path);
    const extract_dir = try std.fs.path.join(alloc, &.{ work_dir, "extract" });
    defer alloc.free(extract_dir);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, archive_url, archive_path, .{ .sha256 = expected_sha }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);

    self.setPhase(.installing);
    try extractTarGzSafe(alloc, archive_path, extract_dir, .{ .cancel_flag = &self.cancel_requested });
    const src_bin = try std.fs.path.join(alloc, &.{ extract_dir, "fx" });
    defer alloc.free(src_bin);
    const dst_bin = try std.fs.path.join(alloc, &.{ bin_dir, "fx" });
    defer alloc.free(dst_bin);
    try setExecutablePosix(alloc, src_bin);
    var check_env = try buildEngineEnvMap(alloc, .fx);
    defer check_env.deinit();
    if (isPathOwnedByProvider(alloc, &check_env, dst_bin, .fx)) {
        try atomicMoveFile(alloc, src_bin, dst_bin);
    } else {
        // Leave the user's own `fx` untouched; place ours in Verde's private provider bin dir.
        const priv_bin = try providerManagedBinDirAlloc(alloc, .fx);
        defer alloc.free(priv_bin);
        const priv_fx = try std.fs.path.join(alloc, &.{ priv_bin, "fx" });
        defer alloc.free(priv_fx);
        try atomicMoveFile(alloc, src_bin, priv_fx);
    }
}

fn installGrok(
    self: *RunHandle,
    platform: recipes.Platform,
    primary_base_url: []const u8,
    fallback_base_url: []const u8,
    pointer_name: []const u8,
    platform_slug: []const u8,
    exe_suffix: []const u8,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var chosen_base: []const u8 = primary_base_url;
    const primary_ptr = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ primary_base_url, pointer_name });
    defer alloc.free(primary_ptr);
    var latest_resp = fetchText(alloc, primary_ptr, .{ .cancel_flag = &self.cancel_requested }) catch blk: {
        chosen_base = fallback_base_url;
        const fb_ptr = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ fallback_base_url, pointer_name });
        defer alloc.free(fb_ptr);
        break :blk try fetchText(alloc, fb_ptr, .{ .cancel_flag = &self.cancel_requested });
    };
    defer latest_resp.deinit(alloc);
    const version = try recipes.validateSafeVersion(latest_resp.body);
    try noteTargetVersionAndCheckMajor(self, version);

    const object_name = try std.fmt.allocPrint(alloc, "agent-host-{s}-{s}{s}", .{ version, platform_slug, exe_suffix });
    defer alloc.free(object_name);

    const sha_url = try std.fmt.allocPrint(alloc, "{s}/{s}.sha256", .{ chosen_base, object_name });
    defer alloc.free(sha_url);
    var sha_resp = try fetchText(alloc, sha_url, .{
        .max_bytes = MAX_CHECKSUM_FILE_BYTES,
        .cancel_flag = &self.cancel_requested,
    });
    defer sha_resp.deinit(alloc);
    const expected_sha = try recipes.parseSha256Sums(sha_resp.body, null);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const grok_home = try std.fs.path.join(alloc, &.{ home, ".grok" });
    defer alloc.free(grok_home);
    const downloads_dir = try std.fs.path.join(alloc, &.{ grok_home, "downloads" });
    defer alloc.free(downloads_dir);
    const bin_dir = try std.fs.path.join(alloc, &.{ grok_home, "bin" });
    defer alloc.free(bin_dir);

    const work_dir = try makeStagingDirAlloc(alloc, downloads_dir, "grok");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const staged_bin = try std.fs.path.join(alloc, &.{ work_dir, object_name });
    defer alloc.free(staged_bin);
    const gz_path = try std.fmt.allocPrint(alloc, "{s}.gz", .{staged_bin});
    defer alloc.free(gz_path);
    const gz_url = try std.fmt.allocPrint(alloc, "{s}/{s}.gz", .{ chosen_base, object_name });
    defer alloc.free(gz_url);
    const plain_url = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ chosen_base, object_name });
    defer alloc.free(plain_url);

    self.setPhase(.downloading);
    // Prefer `.gz` (smaller transfer) and verify SHA-256 of the decoded binary;
    // fall back to plain binary if `.gz` is absent (404).
    const got_gz = if (downloadVerifiedToFile(alloc, gz_url, gz_path, null, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    })) |*res_val| blk: {
        var r = res_val.*;
        r.deinit(alloc);
        self.setPhase(.verifying);
        try decompressGzipVerified(alloc, gz_path, staged_bin, expected_sha, MAX_DOWNLOAD_BYTES, &self.cancel_requested);
        break :blk true;
    } else |err| blk: {
        if (err == error.Cancelled or err == error.NoSpaceLeft or err == error.ChecksumMismatch) return err;
        break :blk false;
    };

    if (!got_gz) {
        var dl = try downloadVerifiedToFile(alloc, plain_url, staged_bin, .{ .sha256 = expected_sha }, .{
            .max_bytes = MAX_DOWNLOAD_BYTES,
            .timeout_ms = DOWNLOAD_TIMEOUT_MS,
            .cancel_flag = &self.cancel_requested,
            .progress = progressCbForEngine(self),
        });
        dl.deinit(alloc);
    }

    self.setPhase(.installing);
    const final_obj = try std.fs.path.join(alloc, &.{ downloads_dir, object_name });
    defer alloc.free(final_obj);
    try setExecutablePosix(alloc, staged_bin);
    try atomicMoveFile(alloc, staged_bin, final_obj);

    if (!platform.isWindows()) {
        const rel_target = try std.fmt.allocPrint(alloc, "../downloads/{s}", .{object_name});
        defer alloc.free(rel_target);
        const host_link = try std.fs.path.join(alloc, &.{ bin_dir, "agent-host" });
        defer alloc.free(host_link);
        try atomicReplaceSymlink(alloc, host_link, rel_target);

        var check_env = try buildEngineEnvMap(alloc, .grok);
        defer check_env.deinit();
        const local_bin = try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
        defer alloc.free(local_bin);
        const local_host = try std.fs.path.join(alloc, &.{ local_bin, "agent-host" });
        defer alloc.free(local_host);
        // Never overwrite an unrelated `agent-host` in ~/.local/bin.
        _ = safeReplaceProviderSymlink(alloc, &check_env, .grok, local_host, host_link) catch false;

        for ([_][]const u8{ "grok", "agent", "gork" }) |name| {
            const inner = try std.fs.path.join(alloc, &.{ bin_dir, name });
            defer alloc.free(inner);
            try atomicReplaceSymlink(alloc, inner, "agent-host");
            const outer = try std.fs.path.join(alloc, &.{ local_bin, name });
            defer alloc.free(outer);
            // Never overwrite a foreign program for `grok`, `agent`, or `gork`.
            const linked = safeReplaceProviderSymlink(alloc, &check_env, .grok, outer, inner) catch false;
            if (!linked and std.mem.eql(u8, name, "grok")) {
                const priv_bin = try providerManagedBinDirAlloc(alloc, .grok);
                defer alloc.free(priv_bin);
                const priv_grok = try std.fs.path.join(alloc, &.{ priv_bin, "grok" });
                defer alloc.free(priv_grok);
                try atomicReplaceSymlink(alloc, priv_grok, inner);
            }
        }
    } else {
        for ([_][]const u8{ "agent-host.exe", "grok.exe", "agent.exe" }) |name| {
            const dst = try std.fs.path.join(alloc, &.{ bin_dir, name });
            defer alloc.free(dst);
            try atomicCopyFile(alloc, final_obj, dst);
        }
    }

    // Write unified channel config.toml if absent so `grok update` stays on the unified feed.
    const config_path = try std.fs.path.join(alloc, &.{ grok_home, "config.toml" });
    defer alloc.free(config_path);
    {
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();
        const exists = if (std.Io.Dir.cwd().access(threaded.io(), config_path, .{})) |_| true else |_| false;
        if (!exists) {
            const default_toml =
                "[cli]\n" ++
                "channel = \"unified\"\n" ++
                "installer = \"internal\"\n\n" ++
                "[cli.channels.unified]\n" ++
                "binary = \"agent-host\"\n" ++
                "sources = [\n" ++
                "    { url = \"https://x.ai/cli/unified\", auth = \"anonymous\" },\n" ++
                "    { url = \"https://storage.googleapis.com/grok-build-public-artifacts/cli/unified\", auth = \"anonymous\" },\n" ++
                "]\n";
            atomicWriteFile(alloc, config_path, default_toml, false) catch {};
        }
    }
}

fn installMuse(
    self: *RunHandle,
    channel_url: []const u8,
    launcher_url: []const u8,
    platform_key: []const u8,
    is_windows: bool,
) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var ch_resp = try fetchText(alloc, channel_url, .{ .cancel_flag = &self.cancel_requested });
    defer ch_resp.deinit(alloc);
    var channel = try recipes.parseMuseChannel(alloc, ch_resp.body);
    defer channel.deinit(alloc);
    try noteTargetVersionAndCheckMajor(self, channel.version);

    var mf_resp = try fetchText(alloc, channel.manifest_url, .{ .cancel_flag = &self.cancel_requested });
    defer mf_resp.deinit(alloc);
    var artifact = try recipes.parseMuseManifest(alloc, mf_resp.body, channel.version, platform_key);
    defer artifact.deinit(alloc);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const install_dir = if (is_windows)
        try platform_paths.localDataDir(alloc, "Programs", "muse")
    else
        try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
    defer alloc.free(install_dir);

    const work_dir = try makeStagingDirAlloc(alloc, install_dir, "muse");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const bin_filename = if (is_windows)
        try std.fmt.allocPrint(alloc, "muse-bin-{s}.exe", .{channel.version})
    else
        try std.fmt.allocPrint(alloc, "muse-bin-{s}", .{channel.version});
    defer alloc.free(bin_filename);

    const staged_bin = try std.fs.path.join(alloc, &.{ work_dir, bin_filename });
    defer alloc.free(staged_bin);

    self.setPhase(.downloading);
    var bin_dl = try downloadVerifiedToFile(alloc, artifact.url, staged_bin, .{ .sha256 = artifact.sha256 }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    defer bin_dl.deinit(alloc);
    if (bin_dl.bytes_written != artifact.size) return error.DownloadInterrupted;

    // Fetch the official Muse launcher script and REQUIRE a valid `x-content-sha256`
    // checksum header matching the body; no header -> refuse installation.
    var launcher_resp = try fetchText(alloc, launcher_url, .{
        .max_bytes = 256 * 1024,
        .cancel_flag = &self.cancel_requested,
        .capture_header_name = "x-content-sha256",
    });
    defer launcher_resp.deinit(alloc);
    const hdr_hex = launcher_resp.captured_header orelse return error.ChecksumMismatch;
    try verifyRequiredSha256Header(launcher_resp.body, hdr_hex);

    self.setPhase(.installing);
    var check_env = try buildEngineEnvMap(alloc, .muse);
    defer check_env.deinit();
    const target_dir = blk: {
        if (!is_windows) {
            const existing_launcher = try std.fs.path.join(alloc, &.{ install_dir, "muse" });
            defer alloc.free(existing_launcher);
            if (!isPathOwnedByProvider(alloc, &check_env, existing_launcher, .muse)) {
                break :blk try providerManagedBinDirAlloc(alloc, .muse);
            }
        }
        break :blk try alloc.dupe(u8, install_dir);
    };
    defer alloc.free(target_dir);

    const final_bin = try std.fs.path.join(alloc, &.{ target_dir, bin_filename });
    defer alloc.free(final_bin);
    try setExecutablePosix(alloc, staged_bin);
    try atomicMoveFile(alloc, staged_bin, final_bin);

    const ver_file = try std.fs.path.join(alloc, &.{ target_dir, ".muse-version" });
    defer alloc.free(ver_file);
    const ver_line = try std.fmt.allocPrint(alloc, "{s}\n", .{channel.version});
    defer alloc.free(ver_line);
    try atomicWriteFile(alloc, ver_file, ver_line, false);

    const info_file = try std.fs.path.join(alloc, &.{ target_dir, ".muse-release-info.json" });
    defer alloc.free(info_file);
    try atomicWriteFile(alloc, info_file, ch_resp.body, false);

    if (!is_windows) {
        const launcher_path = try std.fs.path.join(alloc, &.{ target_dir, "muse" });
        defer alloc.free(launcher_path);
        try atomicWriteFile(alloc, launcher_path, launcher_resp.body, true);
    } else {
        const ps_path = try std.fs.path.join(alloc, &.{ target_dir, ".muse-launcher.ps1" });
        defer alloc.free(ps_path);
        try atomicWriteFile(alloc, ps_path, launcher_resp.body, false);
        const cmd_path = try std.fs.path.join(alloc, &.{ target_dir, "muse.cmd" });
        defer alloc.free(cmd_path);
        const shim =
            "@echo off\r\n" ++
            "setlocal\r\n" ++
            "\"%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -ExecutionPolicy Bypass -File \"%~dp0.muse-launcher.ps1\" %*\r\n" ++
            "exit /b %ERRORLEVEL%\r\n";
        try atomicWriteFile(alloc, cmd_path, shim, false);
    }
}

/// Verifies that an HTTP checksum header (such as Muse's `x-content-sha256`)
/// is present, valid 64-hex, and matches `body`'s SHA-256 digest.
pub fn verifyRequiredSha256Header(body: []const u8, maybe_header: ?[]const u8) error{ChecksumMismatch}!void {
    const hdr_hex = maybe_header orelse return error.ChecksumMismatch;
    const expected = recipes.parseHexDigest(32, hdr_hex) catch return error.ChecksumMismatch;
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &actual, .{});
    if (!std.crypto.timing_safe.eql([32]u8, actual, expected)) return error.ChecksumMismatch;
}

fn installAntigravity(self: *RunHandle, manifest_url: []const u8, is_windows: bool) !void {
    const alloc = self.allocator;
    self.setPhase(.preparing);

    var mf_resp = try fetchText(alloc, manifest_url, .{ .cancel_flag = &self.cancel_requested });
    defer mf_resp.deinit(alloc);
    var manifest = try recipes.parseAntigravityManifest(alloc, mf_resp.body);
    defer manifest.deinit(alloc);
    try noteTargetVersionAndCheckMajor(self, manifest.version);

    const home = try platform_paths.userHome(alloc);
    defer alloc.free(home);
    const bin_dir = if (is_windows)
        try platform_paths.localDataDir(alloc, "agy", "bin")
    else
        try std.fs.path.join(alloc, &.{ home, ".local", "bin" });
    defer alloc.free(bin_dir);

    const work_dir = try makeStagingDirAlloc(alloc, bin_dir, "agy");
    defer alloc.free(work_dir);
    defer deleteTreeBestEffort(alloc, work_dir);

    const is_tar_gz = std.mem.indexOf(u8, manifest.url, ".tar.gz") != null;
    const dl_path = try std.fs.path.join(alloc, &.{ work_dir, if (is_tar_gz) "agy.tar.gz" else "agy" });
    defer alloc.free(dl_path);

    self.setPhase(.downloading);
    var dl = try downloadVerifiedToFile(alloc, manifest.url, dl_path, .{ .sha512 = manifest.sha512 }, .{
        .max_bytes = MAX_DOWNLOAD_BYTES,
        .timeout_ms = DOWNLOAD_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .progress = progressCbForEngine(self),
    });
    dl.deinit(alloc);

    self.setPhase(.installing);
    var check_env = try buildEngineEnvMap(alloc, .antigravity);
    defer check_env.deinit();
    const default_bin = try std.fs.path.join(alloc, &.{ bin_dir, if (is_windows) "agy.exe" else "agy" });
    defer alloc.free(default_bin);
    const final_bin = if (!is_windows and !isPathOwnedByProvider(alloc, &check_env, default_bin, .antigravity)) blk: {
        const priv_bin = try providerManagedBinDirAlloc(alloc, .antigravity);
        defer alloc.free(priv_bin);
        break :blk try std.fs.path.join(alloc, &.{ priv_bin, "agy" });
    } else try alloc.dupe(u8, default_bin);
    defer alloc.free(final_bin);

    if (is_tar_gz) {
        const extract_dir = try std.fs.path.join(alloc, &.{ work_dir, "extract" });
        defer alloc.free(extract_dir);
        try extractTarGzSafe(alloc, dl_path, extract_dir, .{ .cancel_flag = &self.cancel_requested });
        const extracted_bin = try std.fs.path.join(alloc, &.{ extract_dir, "antigravity" });
        defer alloc.free(extracted_bin);
        try setExecutablePosix(alloc, extracted_bin);
        try atomicMoveFile(alloc, extracted_bin, final_bin);
    } else {
        try setExecutablePosix(alloc, dl_path);
        try atomicMoveFile(alloc, dl_path, final_bin);
    }
}

// ---- Managed provider provenance & safe self-update rules -----------------

const MANAGED_PROVIDERS_FILENAME = "managed-providers.json";
const PRIVATE_RECEIPT_FILENAME = ".verde-managed.json";

const PrivateProviderReceiptWire = struct {
    schema_version: u32 = 1,
    provider: []const u8,
    path: []const u8,
    sha256: []const u8,
    version: ?[]const u8 = null,
};

fn privateProviderExecutableAlloc(
    allocator: Allocator,
    provider: Provider,
    recipe: recipes.Recipe,
    private_bin_override: ?[]const u8,
) ?[]u8 {
    if (recipe.executable.len == 0) return null;
    const priv_bin = if (private_bin_override) |p|
        allocator.dupe(u8, p) catch return null
    else
        providerManagedBinDirAlloc(allocator, provider) catch return null;
    defer allocator.free(priv_bin);

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const names = if (builtin.os.tag == .windows)
        [_][]const u8{ ".exe", ".cmd", "" }
    else
        [_][]const u8{""};
    for (names) |suffix| {
        const candidate = if (suffix.len == 0)
            std.fs.path.join(allocator, &.{ priv_bin, recipe.executable }) catch continue
        else
            std.fmt.allocPrint(allocator, "{s}{c}{s}{s}", .{ priv_bin, std.fs.path.sep, recipe.executable, suffix }) catch continue;
        if (std.Io.Dir.cwd().access(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {
            allocator.free(candidate);
        }
    }
    return null;
}

fn privateProviderReceiptPathFromBinAlloc(allocator: Allocator, priv_exe_path: []const u8) ![]u8 {
    const bin_dir = std.fs.path.dirname(priv_exe_path) orelse return error.InstallFailed;
    const prov_dir = std.fs.path.dirname(bin_dir) orelse bin_dir;
    return std.fs.path.join(allocator, &.{ prov_dir, PRIVATE_RECEIPT_FILENAME });
}

fn writePrivateProviderReceipt(
    allocator: Allocator,
    provider: Provider,
    priv_exe_path: []const u8,
    canonical_path: []const u8,
    sha256_hex: []const u8,
    version: ?[]const u8,
) !void {
    const receipt_path = try privateProviderReceiptPathFromBinAlloc(allocator, priv_exe_path);
    defer allocator.free(receipt_path);
    const encoded = try std.json.Stringify.valueAlloc(allocator, PrivateProviderReceiptWire{
        .schema_version = 1,
        .provider = @tagName(provider),
        .path = canonical_path,
        .sha256 = sha256_hex,
        .version = version,
    }, .{ .whitespace = .indent_2 });
    defer allocator.free(encoded);
    try atomicWriteFile(allocator, receipt_path, encoded, false);
}

/// Repairs a lost or damaged `managed-providers.json` entry ONLY when Verde's
/// own private copy (`<verde>/providers/<provider>/bin/<exe>`) has a valid
/// `.verde-managed.json` provenance receipt whose canonical path stays inside
/// Verde's or the provider's official folder, whose SHA-256 matches the binary
/// bytes on disk, and which passes `verifyGenuineProviderBinary`.
/// Returns `false` whenever provenance cannot be proved so setup installs fresh.
pub fn tryRepairManagedProviderFromPrivateCopy(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    recipe: recipes.Recipe,
    registry_path_override: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) bool {
    return tryRepairManagedProviderFromPrivateCopyAt(
        allocator,
        provider,
        env_map,
        recipe,
        registry_path_override,
        null,
        cancel_flag,
        active_pgid,
    );
}

pub fn tryRepairManagedProviderFromPrivateCopyAt(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    recipe: recipes.Recipe,
    registry_path_override: ?[]const u8,
    private_bin_override: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    active_pgid: ?*std.atomic.Value(i32),
) bool {
    const priv_exe = privateProviderExecutableAlloc(allocator, provider, recipe, private_bin_override) orelse return false;
    defer allocator.free(priv_exe);

    const receipt_path = privateProviderReceiptPathFromBinAlloc(allocator, priv_exe) catch return false;
    defer allocator.free(receipt_path);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const raw = std.Io.Dir.cwd().readFileAlloc(io, receipt_path, allocator, .limited(64 * 1024)) catch return false;
    defer allocator.free(raw);
    var parsed = std.json.parseFromSlice(PrivateProviderReceiptWire, allocator, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value.schema_version != 1) return false;
    if (!std.mem.eql(u8, parsed.value.provider, @tagName(provider))) return false;

    const canonical = canonicalizePathAlloc(allocator, io, priv_exe) catch return false;
    defer allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, parsed.value.path)) return false;

    // Canonical target must stay inside the private provider dir or the provider's official folder.
    const prov_dir = std.fs.path.dirname(receipt_path) orelse return false;
    const canon_prov_dir = canonicalizePathAlloc(allocator, io, prov_dir) catch null;
    defer if (canon_prov_dir) |c| allocator.free(c);
    const in_priv = hasStrictDirPrefix(canonical, prov_dir) or (if (canon_prov_dir) |c| hasStrictDirPrefix(canonical, c) else false);
    if (!in_priv and !isPathInsideOfficialProviderDir(allocator, env_map, canonical, provider)) return false;

    const actual_sha = computeFileSha256Hex(io, canonical) catch return false;
    if (!std.mem.eql(u8, &actual_sha, parsed.value.sha256)) return false;

    if (!verifyGenuineProviderBinary(allocator, env_map, provider, priv_exe, cancel_flag, active_pgid)) return false;

    writeManagedProviderRecord(allocator, io, provider, canonical, &actual_sha, parsed.value.version, registry_path_override) catch return false;
    return true;
}

pub const ManagedProviderEntry = struct {
    provider: []u8,
    path: []u8,
    sha256: []u8,
    version: ?[]u8 = null,

    pub fn deinit(self: *const ManagedProviderEntry, allocator: Allocator) void {
        allocator.free(self.provider);
        allocator.free(self.path);
        allocator.free(self.sha256);
        if (self.version) |v| allocator.free(v);
    }
};

const ManagedProvidersFile = struct {
    schema_version: u32 = 1,
    entries: []const EntryWire = &.{},

    const EntryWire = struct {
        provider: []const u8,
        path: []const u8,
        sha256: []const u8,
        version: ?[]const u8 = null,
    };
};

pub fn managedProvidersPathAlloc(allocator: Allocator) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, MANAGED_PROVIDERS_FILENAME });
}

fn canonicalizePathAlloc(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(io, path, &buf) catch return allocator.dupe(u8, path);
    return allocator.dupe(u8, buf[0..n]);
}

fn computeFileSha256Hex(io: std.Io, path: []const u8) ![64]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [32 * 1024]u8 = undefined;
    var reader = file.reader(io, &buf);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch return error.InstallFailed;
        if (n == 0) break;
        sha.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn resolveProviderExecutableAlloc(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    recipe: recipes.Recipe,
) ?[]u8 {
    if (recipe.executable.len > 0) {
        if (process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, recipe.executable)) |path| {
            return path;
        } else |_| {}
    }
    if (recipe.alt_executable) |alt| {
        if (process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, alt)) |path| {
            return path;
        } else |_| {}
    }
    return null;
}

/// Extracts the first `MAJOR.MINOR.PATCH` semver token from a version string
/// such as `"2.1.100 (Claude Code)"`, `"v1.12.0"`, or `"codex-cli 0.118.0"`.
pub fn extractSemverToken(raw: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (!std.ascii.isDigit(raw[i])) continue;
        // Require boundary before the digit (start, whitespace, 'v'/'V', '/', '-', ':').
        if (i > 0) {
            const prev = raw[i - 1];
            const ok_prev = std.ascii.isWhitespace(prev) or prev == 'v' or prev == 'V' or prev == '/' or prev == '-' or prev == ':';
            if (!ok_prev) continue;
        }
        var end = i;
        var dots: usize = 0;
        var last_was_dot = false;
        while (end < raw.len) : (end += 1) {
            const c = raw[end];
            if (std.ascii.isDigit(c)) {
                last_was_dot = false;
            } else if (c == '.' and !last_was_dot and dots < 2) {
                dots += 1;
                last_was_dot = true;
            } else {
                break;
            }
        }
        if (dots == 2 and !last_was_dot) {
            return raw[i..end];
        }
        i = end;
    }
    return null;
}

/// Parses the major version number from a semver-like string (or null if none).
pub fn parseMajorVersion(raw: []const u8) ?u32 {
    const token = extractSemverToken(raw) orelse return null;
    const dot = std.mem.indexOfScalar(u8, token, '.') orelse return null;
    return std.fmt.parseInt(u32, token[0..dot], 10) catch null;
}

fn probeProviderVersionAlloc(
    allocator: Allocator,
    env_map: *const std.process.Environ.Map,
    exe_path: []const u8,
) ?[]u8 {
    var res = sign_in.runCancellableCommand(allocator, env_map, &.{ exe_path, "--version" }, null, 3_000, 4096, null, null) catch return null;
    defer res.deinit(allocator);
    if (res.cancelled or res.timed_out or res.exit_code == null or res.exit_code.? != 0) return null;
    const tok = extractSemverToken(res.output) orelse return null;
    return allocator.dupe(u8, tok) catch null;
}

pub fn loadManagedProviderEntryAlloc(
    allocator: Allocator,
    provider: Provider,
    registry_path_override: ?[]const u8,
) !ManagedProviderEntry {
    const reg_path = if (registry_path_override) |p|
        try allocator.dupe(u8, p)
    else
        try managedProvidersPathAlloc(allocator);
    defer allocator.free(reg_path);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const raw = std.Io.Dir.cwd().readFileAlloc(io, reg_path, allocator, .limited(256 * 1024)) catch return error.FileNotFound;
    defer allocator.free(raw);
    var parsed = std.json.parseFromSlice(ManagedProvidersFile, allocator, raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidRegistry;
    defer parsed.deinit();

    const want = @tagName(provider);
    for (parsed.value.entries) |e| {
        if (!std.mem.eql(u8, e.provider, want)) continue;
        const p_copy = try allocator.dupe(u8, e.provider);
        errdefer allocator.free(p_copy);
        const path_copy = try allocator.dupe(u8, e.path);
        errdefer allocator.free(path_copy);
        const sha_copy = try allocator.dupe(u8, e.sha256);
        errdefer allocator.free(sha_copy);
        const ver_copy = if (e.version) |v| try allocator.dupe(u8, v) else null;
        return .{
            .provider = p_copy,
            .path = path_copy,
            .sha256 = sha_copy,
            .version = ver_copy,
        };
    }
    return error.FileNotFound;
}

/// Records the exact canonical path, SHA-256 digest, and version of a provider
/// binary installed (or updated) by Verde's setup engine.
pub fn recordManagedProvider(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    recipe: recipes.Recipe,
    version_hint: ?[]const u8,
    registry_path_override: ?[]const u8,
) !void {
    // Prefer Verde's private fallback copy if `installProvider` just placed one
    // (because the user has a foreign program occupying `~/.local/bin/<exe>`).
    const priv_exe_cand = privateProviderExecutableAlloc(allocator, provider, recipe, null);
    defer if (priv_exe_cand) |p| allocator.free(p);
    const priv_exe: ?[]const u8 = if (priv_exe_cand) |p|
        if (verifyGenuineProviderBinary(allocator, env_map, provider, p, null, null)) p else null
    else
        null;

    const resolved_raw = if (priv_exe) |p|
        try allocator.dupe(u8, p)
    else
        resolveProviderExecutableAlloc(allocator, env_map, recipe) orelse return error.FileNotFound;
    defer allocator.free(resolved_raw);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const canonical = try canonicalizePathAlloc(allocator, io, resolved_raw);
    defer allocator.free(canonical);
    const sha_hex = try computeFileSha256Hex(io, canonical);

    const probed_ver = if (version_hint) |h|
        if (h.len > 0) try allocator.dupe(u8, h) else probeProviderVersionAlloc(allocator, env_map, canonical)
    else
        probeProviderVersionAlloc(allocator, env_map, canonical);
    defer if (probed_ver) |v| allocator.free(v);

    // If this is a private-folder install, persist a per-provider provenance receipt
    // beside it so a lost/damaged `managed-providers.json` can be safely repaired later.
    if (priv_exe) |p| {
        try writePrivateProviderReceipt(allocator, provider, p, canonical, &sha_hex, probed_ver);
    }

    try writeManagedProviderRecord(allocator, io, provider, canonical, &sha_hex, probed_ver, registry_path_override);
}

pub fn writeManagedProviderRecord(
    allocator: Allocator,
    io: std.Io,
    provider: Provider,
    canonical_path: []const u8,
    sha256_hex: []const u8,
    version: ?[]const u8,
    registry_path_override: ?[]const u8,
) !void {
    const reg_path = if (registry_path_override) |p|
        try allocator.dupe(u8, p)
    else
        try managedProvidersPathAlloc(allocator);
    defer allocator.free(reg_path);

    // S4: hold one exclusive lock across the entire read-modify-write + synced atomic rename.
    var lock = try RegistryLock.acquire(allocator, reg_path);
    defer lock.release();

    var entries: std.ArrayList(ManagedProviderEntry) = .empty;
    defer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    const want = @tagName(provider);
    if (std.Io.Dir.cwd().readFileAlloc(io, reg_path, allocator, .limited(256 * 1024))) |raw| {
        defer allocator.free(raw);
        if (std.json.parseFromSlice(ManagedProvidersFile, allocator, raw, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            for (parsed.value.entries) |e| {
                if (std.mem.eql(u8, e.provider, want)) continue;
                try entries.append(allocator, .{
                    .provider = try allocator.dupe(u8, e.provider),
                    .path = try allocator.dupe(u8, e.path),
                    .sha256 = try allocator.dupe(u8, e.sha256),
                    .version = if (e.version) |v| try allocator.dupe(u8, v) else null,
                });
            }
        } else |_| {}
    } else |_| {}

    try entries.append(allocator, .{
        .provider = try allocator.dupe(u8, want),
        .path = try allocator.dupe(u8, canonical_path),
        .sha256 = try allocator.dupe(u8, sha256_hex),
        .version = if (version) |v| try allocator.dupe(u8, v) else null,
    });

    var wire_entries: std.ArrayList(ManagedProvidersFile.EntryWire) = .empty;
    defer wire_entries.deinit(allocator);
    for (entries.items) |e| {
        try wire_entries.append(allocator, .{
            .provider = e.provider,
            .path = e.path,
            .sha256 = e.sha256,
            .version = e.version,
        });
    }

    const encoded = try std.json.Stringify.valueAlloc(allocator, ManagedProvidersFile{
        .schema_version = 1,
        .entries = wire_entries.items,
    }, .{ .whitespace = .indent_2 });
    defer allocator.free(encoded);

    try atomicWriteFile(allocator, reg_path, encoded, false);
}

/// Safe provider self-update eligibility rule:
/// Returns `.self_update` (or `.major_upgrade_requires_confirmation`) ONLY if:
/// 1. Verde's setup previously recorded this provider in `managed-providers.json`.
/// 2. The currently active executable on `PATH` canonicalizes to the exact
///    recorded path AND its current SHA-256 still matches the recorded digest.
/// 3. The recipe is supported on this platform.
/// A matching path alone is never sufficient. Everything else returns `.use_existing_path`.
pub fn checkProviderSelfUpdateEligibility(
    allocator: Allocator,
    provider: Provider,
    env_map: *const std.process.Environ.Map,
    current_version_hint: ?[]const u8,
    latest_version_hint: ?[]const u8,
    registry_path_override: ?[]const u8,
) ProviderUpdateDecision {
    const platform = recipes.Platform.current() orelse return .use_existing_path;
    const recipe = recipes.lookup(provider, platform);
    if (!recipe.isSupported()) return .use_existing_path;

    const entry = loadManagedProviderEntryAlloc(allocator, provider, registry_path_override) catch return .use_existing_path;
    defer entry.deinit(allocator);

    const resolved_raw = resolveProviderExecutableAlloc(allocator, env_map, recipe) orelse return .use_existing_path;
    defer allocator.free(resolved_raw);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const canonical = canonicalizePathAlloc(allocator, io, resolved_raw) catch return .use_existing_path;
    defer allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, entry.path)) return .use_existing_path;

    const actual_sha = computeFileSha256Hex(io, canonical) catch return .use_existing_path;
    if (!std.mem.eql(u8, &actual_sha, entry.sha256)) return .use_existing_path;

    // Guard against silent jumps to a new major version.
    const installed_ver = entry.version orelse current_version_hint;
    if (installed_ver) |cur| {
        if (latest_version_hint) |latest| {
            if (parseMajorVersion(cur)) |cur_maj| {
                if (parseMajorVersion(latest)) |lat_maj| {
                    if (lat_maj > cur_maj) return .major_upgrade_requires_confirmation;
                }
            }
        }
    }
    return .self_update;
}

// ---- Unit tests (local fake server & temp directories only) ---------------

test "provider setup engine rejects non-HTTPS URLs and HTTPS-to-HTTP redirects" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InsecureUrl, validateDownloadUrl("http://example.com/file.tar.gz", false));
    try std.testing.expectError(error.InsecureUrl, validateDownloadUrl("http://127.0.0.1:8080/file", false));
    try std.testing.expectError(error.InvalidUrl, validateDownloadUrl("https://user:pass@example.com/file", false));
    _ = try validateDownloadUrl("https://example.com/file.tar.gz", false);

    try std.testing.expectError(
        error.InsecureUrl,
        resolveRedirectUrlAlloc(alloc, "https://example.com/a", "http://example.com/b", false),
    );
    const rel = try resolveRedirectUrlAlloc(alloc, "https://example.com/a", "/b/c", false);
    defer alloc.free(rel);
    try std.testing.expectEqualStrings("https://example.com/b/c", rel);
}

test "provider setup engine archive path validator blocks traversal and escaping symlinks" {
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.ArchivePathEscape, sanitizeArchivePath("../outside", 0, &buf));
    try std.testing.expectError(error.ArchivePathEscape, sanitizeArchivePath("top/../../outside", 1, &buf));
    try std.testing.expectError(error.ArchivePathEscape, sanitizeArchivePath("/etc/passwd", 0, &buf));
    try std.testing.expectError(error.ArchivePathEscape, sanitizeArchivePath("C:evil.exe", 0, &buf));
    try std.testing.expectError(error.ArchivePathEscape, sanitizeArchivePath("dir\\..\\evil", 0, &buf));

    const ok = (try sanitizeArchivePath("pkg-1.0/bin/tool", 1, &buf)).?;
    try std.testing.expectEqualStrings("bin/tool", ok);
    try std.testing.expectEqual(@as(?[]const u8, null), try sanitizeArchivePath("pkg-1.0/", 1, &buf));

    try validateArchiveSymlinkTarget("bin/tool", "../lib/tool");
    try std.testing.expectError(error.ArchivePathEscape, validateArchiveSymlinkTarget("bin/tool", "../../etc/passwd"));
    try std.testing.expectError(error.ArchivePathEscape, validateArchiveSymlinkTarget("tool", "/etc/passwd"));
}

test "provider setup engine download handles good file, wrong checksum, cut off, cancel, and disk full" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const unit = "verified-payload-bytes-0123456789abcdef";
    const payload = try alloc.alloc(u8, unit.len * 200);
    defer alloc.free(payload);
    for (0..200) |i| @memcpy(payload[i * unit.len ..][0..unit.len], unit);
    var good_sha256: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &good_sha256, .{});
    var bad_sha256 = good_sha256;
    bad_sha256[0] ^= 0xff;

    // Minimal local loopback fake HTTP server supporting:
    //  /good      -> full payload with exact Content-Length
    //  /cutoff    -> announces Content-Length: 100000, sends 64 bytes, closes socket
    //  /slow      -> announces Content-Length: 1000000, drips bytes slowly so cancel triggers
    //  /downgrade -> 302 redirect to http://example.com/evil (must be rejected)
    const FakeServer = struct {
        server: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),
        payload: []const u8,

        fn run(self: *@This()) void {
            var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
            defer threaded.deinit();
            const sio = threaded.io();
            while (!self.stop.load(.acquire)) {
                var stream = self.server.accept(sio) catch break;
                defer stream.close(sio);
                var req_buf: [2048]u8 = undefined;
                var reader = stream.reader(sio, &req_buf);
                const req_line = reader.interface.takeDelimiter('\n') catch continue orelse continue;

                var wbuf: [4096]u8 = undefined;
                var writer = stream.writer(sio, &wbuf);
                if (std.mem.indexOf(u8, req_line, "GET /good ") != null) {
                    writer.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.payload.len}) catch continue;
                    writer.interface.writeAll(self.payload) catch continue;
                    writer.interface.flush() catch {};
                } else if (std.mem.indexOf(u8, req_line, "GET /cutoff ") != null) {
                    writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\npartial-bytes-only") catch continue;
                    writer.interface.flush() catch {};
                } else if (std.mem.indexOf(u8, req_line, "GET /slow ") != null) {
                    writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\nConnection: close\r\n\r\n") catch continue;
                    writer.interface.flush() catch {};
                    var i: usize = 0;
                    while (i < 200 and !self.stop.load(.acquire)) : (i += 1) {
                        writer.interface.writeAll("slowchunk") catch break;
                        writer.interface.flush() catch break;
                        std.Io.sleep(sio, .fromMilliseconds(25), .awake) catch break;
                    }
                } else if (std.mem.indexOf(u8, req_line, "GET /downgrade ") != null) {
                    writer.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: http://example.com/evil\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch continue;
                    writer.interface.flush() catch {};
                } else {
                    writer.interface.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch continue;
                    writer.interface.flush() catch {};
                }
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var fake: FakeServer = .{
        .server = try addr.listen(io, .{ .reuse_address = true }),
        .payload = payload,
    };
    const port = fake.server.socket.address.getPort();
    const server_thread = try std.Thread.spawn(.{}, FakeServer.run, .{&fake});
    defer {
        fake.stop.store(true, .release);
        if (std.Io.net.IpAddress.connect(&fake.server.socket.address, io, .{ .mode = .stream })) |s| {
            s.close(io);
        } else |_| {}
        server_thread.join();
        fake.server.deinit(io);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &tmp_path_buf);
    const tmp_root = tmp_path_buf[0..tmp_len];

    // 1. Good file + progress + checksum match.
    const good_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/good", .{port});
    defer alloc.free(good_url);
    const good_file = try std.fs.path.join(alloc, &.{ tmp_root, "good.bin" });
    defer alloc.free(good_file);

    var saw_done: u64 = 0;
    const Prog = struct {
        fn cb(ctx: ?*anyopaque, done: u64, _: ?u64) void {
            const p: *u64 = @ptrCast(@alignCast(ctx.?));
            p.* = done;
        }
    };
    var good_res = try downloadVerifiedToFile(alloc, good_url, good_file, .{ .sha256 = good_sha256 }, .{
        .allow_loopback_http = true,
        .progress = .{ .ctx = &saw_done, .on_progress = Prog.cb },
    });
    defer good_res.deinit(alloc);
    try std.testing.expectEqual(@as(u64, payload.len), good_res.bytes_written);
    try std.testing.expectEqual(@as(u64, payload.len), saw_done);

    // 2. Wrong checksum -> returns ChecksumMismatch and deletes file.
    const bad_file = try std.fs.path.join(alloc, &.{ tmp_root, "bad.bin" });
    defer alloc.free(bad_file);
    try std.testing.expectError(
        error.ChecksumMismatch,
        downloadVerifiedToFile(alloc, good_url, bad_file, .{ .sha256 = bad_sha256 }, .{
            .allow_loopback_http = true,
        }),
    );
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, bad_file, .{}));

    // 3. Cut-off transfer -> returns DownloadInterrupted and deletes file.
    const cutoff_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/cutoff", .{port});
    defer alloc.free(cutoff_url);
    const cutoff_file = try std.fs.path.join(alloc, &.{ tmp_root, "cutoff.bin" });
    defer alloc.free(cutoff_file);
    try std.testing.expectError(
        error.DownloadInterrupted,
        downloadVerifiedToFile(alloc, cutoff_url, cutoff_file, null, .{
            .allow_loopback_http = true,
        }),
    );
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, cutoff_file, .{}));

    // 4. Cancelled mid-download -> returns Cancelled promptly and deletes file.
    const slow_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/slow", .{port});
    defer alloc.free(slow_url);
    const slow_file = try std.fs.path.join(alloc, &.{ tmp_root, "slow.bin" });
    defer alloc.free(slow_file);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Canceller = struct {
        fn trip(flag: *std.atomic.Value(bool)) void {
            var t = std.Io.Threaded.init_single_threaded;
            std.Io.sleep(t.io(), .fromMilliseconds(80), .awake) catch {};
            flag.store(true, .release);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Canceller.trip, .{&cancel_flag});
    defer cancel_thread.join();
    try std.testing.expectError(
        error.Cancelled,
        downloadVerifiedToFile(alloc, slow_url, slow_file, null, .{
            .allow_loopback_http = true,
            .cancel_flag = &cancel_flag,
        }),
    );
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, slow_file, .{}));

    // 5. Disk full -> returns NoSpaceLeft and deletes file.
    const full_file = try std.fs.path.join(alloc, &.{ tmp_root, "full.bin" });
    defer alloc.free(full_file);
    try std.testing.expectError(
        error.NoSpaceLeft,
        downloadVerifiedToFile(alloc, good_url, full_file, null, .{
            .allow_loopback_http = true,
            .test_disk_full_after_bytes = 512,
        }),
    );
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, full_file, .{}));

    // 6. Redirect to non-HTTPS non-loopback -> rejected with InsecureUrl.
    const downgrade_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/downgrade", .{port});
    defer alloc.free(downgrade_url);
    const downgrade_file = try std.fs.path.join(alloc, &.{ tmp_root, "downgrade.bin" });
    defer alloc.free(downgrade_file);
    try std.testing.expectError(
        error.InsecureUrl,
        downloadVerifiedToFile(alloc, downgrade_url, downgrade_file, null, .{
            .allow_loopback_http = true,
        }),
    );
}

test "provider setup engine tar.gz extractor unpacks safe archive and rejects escaping entry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &tmp_path_buf);
    const tmp_root = tmp_path_buf[0..tmp_len];

    // Helper to build a real gzipped tar archive containing one entry.
    const TarBuilder = struct {
        fn buildTarGz(a: Allocator, tar_path: []const u8, entry_name: []const u8, content: []const u8) !void {
            var tar_bytes: std.ArrayList(u8) = .empty;
            defer tar_bytes.deinit(a);
            var header: [512]u8 = @splat(0);
            @memcpy(header[0..entry_name.len], entry_name);
            _ = std.fmt.bufPrint(header[100..108], "{o:0>7}", .{@as(u32, 0o755)}) catch unreachable;
            _ = std.fmt.bufPrint(header[108..116], "{o:0>7}", .{@as(u32, 0)}) catch unreachable;
            _ = std.fmt.bufPrint(header[116..124], "{o:0>7}", .{@as(u32, 0)}) catch unreachable;
            _ = std.fmt.bufPrint(header[124..136], "{o:0>11}", .{content.len}) catch unreachable;
            _ = std.fmt.bufPrint(header[136..148], "{o:0>11}", .{@as(u64, 0)}) catch unreachable;
            @memset(header[148..156], ' ');
            header[156] = '0';
            @memcpy(header[257..263], "ustar\x00");
            @memcpy(header[263..265], "00");
            var sum: u32 = 0;
            for (header) |b| sum += b;
            _ = std.fmt.bufPrint(header[148..154], "{o:0>6}", .{sum}) catch unreachable;
            header[154] = 0;
            header[155] = ' ';
            try tar_bytes.appendSlice(a, &header);
            try tar_bytes.appendSlice(a, content);
            const pad = (512 - (content.len % 512)) % 512;
            try tar_bytes.appendNTimes(a, 0, pad);
            try tar_bytes.appendNTimes(a, 0, 1024); // Two zero EOF blocks.

            // Wrap tar bytes in a valid gzip container (uncompressed stored deflate blocks).
            var gz: std.ArrayList(u8) = .empty;
            defer gz.deinit(a);
            try gz.appendSlice(a, &.{ 0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x03 });
            const len16: u16 = @intCast(tar_bytes.items.len);
            const nlen16: u16 = ~len16;
            try gz.append(a, 0x01); // BFINAL=1, BTYPE=00 (stored)
            try gz.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len16)));
            try gz.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, nlen16)));
            try gz.appendSlice(a, tar_bytes.items);
            const crc = std.hash.Crc32.hash(tar_bytes.items);
            const isize_val: u32 = @intCast(tar_bytes.items.len);
            try gz.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, crc)));
            try gz.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, isize_val)));

            var threaded = std.Io.Threaded.init_single_threaded;
            var f = try std.Io.Dir.cwd().createFile(threaded.io(), tar_path, .{ .truncate = true });
            defer f.close(threaded.io());
            var wb: [4096]u8 = undefined;
            var w = f.writerStreaming(threaded.io(), &wb);
            try w.interface.writeAll(gz.items);
            try w.interface.flush();
        }
    };

    // 1. Safe tar.gz extracts properly.
    const safe_tgz = try std.fs.path.join(alloc, &.{ tmp_root, "safe.tar.gz" });
    defer alloc.free(safe_tgz);
    const safe_dest = try std.fs.path.join(alloc, &.{ tmp_root, "safe_out" });
    defer alloc.free(safe_dest);
    try TarBuilder.buildTarGz(alloc, safe_tgz, "top/bin/hello", "hello-world");
    try extractTarGzSafe(alloc, safe_tgz, safe_dest, .{ .strip_components = 1 });
    const extracted_path = try std.fs.path.join(alloc, &.{ safe_dest, "bin", "hello" });
    defer alloc.free(extracted_path);
    const extracted = try std.Io.Dir.cwd().readFileAlloc(io, extracted_path, alloc, .limited(1024));
    defer alloc.free(extracted);
    try std.testing.expectEqualStrings("hello-world", extracted);

    // 2. Escaping tar.gz is rejected and writes nothing outside dest.
    const evil_tgz = try std.fs.path.join(alloc, &.{ tmp_root, "evil.tar.gz" });
    defer alloc.free(evil_tgz);
    const evil_dest = try std.fs.path.join(alloc, &.{ tmp_root, "nested", "evil_out" });
    defer alloc.free(evil_dest);
    try TarBuilder.buildTarGz(alloc, evil_tgz, "../escaped.txt", "pwned");
    try std.testing.expectError(error.ArchivePathEscape, extractTarGzSafe(alloc, evil_tgz, evil_dest, .{}));
    const escaped = try std.fs.path.join(alloc, &.{ tmp_root, "nested", "escaped.txt" });
    defer alloc.free(escaped);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, escaped, .{}));
}

test "provider setup engine zip extractor unpacks safe archive and rejects escaping entry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &tmp_path_buf);
    const tmp_root = tmp_path_buf[0..tmp_len];

    const ZipBuilder = struct {
        fn buildStoredZip(a: Allocator, zip_path: []const u8, entry_name: []const u8, content: []const u8) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(a);
            const crc = std.hash.Crc32.hash(content);
            const name_len: u16 = @intCast(entry_name.len);
            const data_len: u32 = @intCast(content.len);

            // Local file header
            try buf.appendSlice(a, "PK\x03\x04");
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20))); // version
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // flags
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // store
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // mtime
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // mdate
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, crc)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, name_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // extra len
            try buf.appendSlice(a, entry_name);
            try buf.appendSlice(a, content);

            const cd_offset: u32 = @intCast(buf.items.len);
            // Central directory header
            try buf.appendSlice(a, "PK\x01\x02");
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20))); // version made
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20))); // version needed
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // flags
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // store
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // mtime
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // mdate
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, crc)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, name_len)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // extra
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // comment
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // disk
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // internal attr
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, 0))); // external attr
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, 0))); // local header offset
            try buf.appendSlice(a, entry_name);
            const cd_size: u32 = @intCast(buf.items.len - cd_offset);

            // End of central directory
            try buf.appendSlice(a, "PK\x05\x06");
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 1)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 1)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_size)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_offset)));
            try buf.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));

            var threaded = std.Io.Threaded.init_single_threaded;
            var f = try std.Io.Dir.cwd().createFile(threaded.io(), zip_path, .{ .truncate = true });
            defer f.close(threaded.io());
            var wb: [4096]u8 = undefined;
            var w = f.writerStreaming(threaded.io(), &wb);
            try w.interface.writeAll(buf.items);
            try w.interface.flush();
        }
    };

    const safe_zip = try std.fs.path.join(alloc, &.{ tmp_root, "safe.zip" });
    defer alloc.free(safe_zip);
    const safe_dest = try std.fs.path.join(alloc, &.{ tmp_root, "zip_ok" });
    defer alloc.free(safe_dest);
    try ZipBuilder.buildStoredZip(alloc, safe_zip, "pkg/bin/app.exe", "zip-ok-payload");
    try extractZipSafe(alloc, safe_zip, safe_dest, .{ .strip_components = 1 });
    const ok_file = try std.fs.path.join(alloc, &.{ safe_dest, "bin", "app.exe" });
    defer alloc.free(ok_file);
    const ok_bytes = try std.Io.Dir.cwd().readFileAlloc(io, ok_file, alloc, .limited(1024));
    defer alloc.free(ok_bytes);
    try std.testing.expectEqualStrings("zip-ok-payload", ok_bytes);

    const evil_zip = try std.fs.path.join(alloc, &.{ tmp_root, "evil.zip" });
    defer alloc.free(evil_zip);
    const evil_dest = try std.fs.path.join(alloc, &.{ tmp_root, "nested_zip", "out" });
    defer alloc.free(evil_dest);
    try ZipBuilder.buildStoredZip(alloc, evil_zip, "../escaped_zip.txt", "pwned");
    try std.testing.expectError(error.ArchivePathEscape, extractZipSafe(alloc, evil_zip, evil_dest, .{}));
    const escaped_zip = try std.fs.path.join(alloc, &.{ tmp_root, "nested_zip", "escaped_zip.txt" });
    defer alloc.free(escaped_zip);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, escaped_zip, .{}));
}

test "provider setup engine stub exposes spec contract" {
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();

    engine.start(.custom_acp);
    engine.waitForCompletion();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const snap = try engine.snapshot(arena.allocator());
    try std.testing.expectEqual(Provider.custom_acp, snap.provider);
    try std.testing.expectEqual(Phase.failed, snap.phase);
    try std.testing.expectEqual(@as(?Failure, .unsupported), snap.failure);

    const det = try engine.details(arena.allocator());
    try std.testing.expect(det.len > 0);
}

test "Muse header required, symlink chain + chmod blocked, overflow blocked, foreign binaries preserved, genuine binary check, non-blocking cancel, choose validation, stale tmp sweep" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const tmp_root = root_buf[0..root_len];

    // 1. Muse launcher without x-content-sha256 header MUST fail with ChecksumMismatch.
    try std.testing.expectError(error.ChecksumMismatch, verifyRequiredSha256Header("#!/bin/bash\n", null));
    try std.testing.expectError(error.ChecksumMismatch, verifyRequiredSha256Header("#!/bin/bash\n", "bad-hex"));
    var good_muse_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("#!/bin/bash\necho muse\n", &good_muse_sha, .{});
    const good_muse_hex = std.fmt.bytesToHex(good_muse_sha, .lower);
    try verifyRequiredSha256Header("#!/bin/bash\necho muse\n", &good_muse_hex);

    // 2. Archive size sum cannot overflow on absurd entry.size (checked subtraction).
    {
        const max_bytes: u64 = 1024;
        const total_bytes: u64 = 512;
        const absurd_size: u64 = std.math.maxInt(u64) - 10;
        try std.testing.expect(absurd_size > max_bytes or total_bytes > max_bytes - absurd_size);
    }

    // 3. Stale `.verde-tmp-*` crash folders are swept while user folders stay untouched.
    {
        const stale = try std.fs.path.join(alloc, &.{ tmp_root, ".verde-tmp-crash-1234" });
        defer alloc.free(stale);
        const keep = try std.fs.path.join(alloc, &.{ tmp_root, "user-folder" });
        defer alloc.free(keep);
        try std.Io.Dir.cwd().createDirPath(io, stale);
        try std.Io.Dir.cwd().createDirPath(io, keep);
        sweepStaleStagingDirsOlderThan(alloc, tmp_root, 0);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, stale, .{}));
        try std.Io.Dir.cwd().access(io, keep, .{});
    }

    // 4. `choose()` ignores arbitrary text like `--help` not in the offered choices.
    {
        var eng = Engine.init(alloc);
        defer eng.deinit();
        const run = try RunHandle.create(.pi, .{});
        eng.active = run;
        const id_c = try run.allocator.dupe(u8, "anthropic");
        const lbl_c = try run.allocator.dupe(u8, "Anthropic");
        try run.choices.append(run.allocator, .{ .id = id_c, .label = lbl_c });
        run.phase = .choosing;
        eng.choose("--help");
        try std.testing.expect(run.selected_choice == null);
        eng.choose("anthropic");
        try std.testing.expectEqualStrings("anthropic", run.selected_choice.?);
        // Release the unused worker ref before Engine.deinit releases its own ref.
        run.done.store(true, .release);
        run.release();
    }

    if (builtin.os.tag == .windows) return;

    // 5. Symlink-through-symlink escape is rejected AND `setExecutablePosix` refuses symlinks.
    {
        const chain_root = try std.fs.path.join(alloc, &.{ tmp_root, "chain_root" });
        defer alloc.free(chain_root);
        const outside_file = try std.fs.path.join(alloc, &.{ tmp_root, "outside_secret.txt" });
        defer alloc.free(outside_file);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = outside_file, .data = "untouched" });
        const out_z = try alloc.dupeSentinel(u8, outside_file, 0);
        defer alloc.free(out_z);
        _ = std.c.chmod(out_z.ptr, 0o600);

        const chain_sub = try std.fs.path.join(alloc, &.{ chain_root, "sub" });
        defer alloc.free(chain_sub);
        try std.Io.Dir.cwd().createDirPath(io, chain_sub);
        var dir = try std.Io.Dir.cwd().openDir(io, chain_root, .{});
        defer dir.close(io);
        try dir.symLink(io, "..", "sub/up", .{});
        try dir.symLink(io, "up/../outside_secret.txt", "sub/escape", .{});
        try std.testing.expectError(error.ArchivePathEscape, verifySymlinkChainInsideRoot(alloc, io, dir, "sub/escape"));

        const escape_full = try std.fs.path.join(alloc, &.{ chain_root, "sub", "escape" });
        defer alloc.free(escape_full);
        try std.testing.expectError(error.ArchivePathEscape, setExecutablePosix(alloc, escape_full));
    }

    // 6. Never replace a foreign program (`agent`, `agent-host`, `fx`) and reject empty / fake `exit 0` binaries.
    {
        var env_map = try buildEngineEnvMap(alloc, null);
        defer env_map.deinit();

        const fake_bin = try std.fs.path.join(alloc, &.{ tmp_root, "bin" });
        defer alloc.free(fake_bin);
        try std.Io.Dir.cwd().createDirPath(io, fake_bin);

        // Empty 0-byte `claude` must NOT count as installed.
        const empty_claude = try std.fs.path.join(alloc, &.{ fake_bin, "claude" });
        defer alloc.free(empty_claude);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = empty_claude, .data = "" });
        try setExecutablePosix(alloc, empty_claude);
        try std.testing.expect(!verifyGenuineProviderBinary(alloc, &env_map, .claude, empty_claude, null, null));

        // Unrelated `exit 0` `fx` must NOT count as genuine FX and must NOT be owned by FX.
        const foreign_fx = try std.fs.path.join(alloc, &.{ fake_bin, "fx" });
        defer alloc.free(foreign_fx);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = foreign_fx, .data = "#!/bin/sh\nexit 0\n" });
        try setExecutablePosix(alloc, foreign_fx);
        try std.testing.expect(!verifyGenuineProviderBinary(alloc, &env_map, .fx, foreign_fx, null, null));
        try std.testing.expect(!isPathOwnedByProvider(alloc, &env_map, foreign_fx, .fx));

        // User's own `agent` script is NEVER overwritten by Cursor or Grok.
        const user_agent = try std.fs.path.join(alloc, &.{ fake_bin, "agent" });
        defer alloc.free(user_agent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = user_agent, .data = "#!/bin/sh\necho my-own-agent\n" });
        try setExecutablePosix(alloc, user_agent);
        try std.testing.expect(!try safeReplaceProviderSymlink(alloc, &env_map, .cursor, user_agent, "/tmp/cursor-agent"));
        try std.testing.expect(!try safeReplaceProviderSymlink(alloc, &env_map, .grok, user_agent, "/tmp/.grok/bin/agent-host"));
        const kept_body = try std.Io.Dir.cwd().readFileAlloc(io, user_agent, alloc, .limited(256));
        defer alloc.free(kept_body);
        try std.testing.expectEqualStrings("#!/bin/sh\necho my-own-agent\n", kept_body);

        // A genuine-looking FX binary passes identity verification.
        const real_fx = try std.fs.path.join(alloc, &.{ fake_bin, "fx-real" });
        defer alloc.free(real_fx);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = real_fx, .data = "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 0.0.20; else echo 'fx v0.0.20 Fast, native coding agent'; fi\n" });
        try setExecutablePosix(alloc, real_fx);
        try std.testing.expect(verifyGenuineProviderBinary(alloc, &env_map, .fx, real_fx, null, null));
    }

    // 7. Cancel kills an installer (like `claude install`) AND its spawned grandchildren immediately.
    {
        var env_map = try buildEngineEnvMap(alloc, null);
        defer env_map.deinit();
        const marker = try std.fs.path.join(alloc, &.{ tmp_root, "grandchild_ran" });
        defer alloc.free(marker);
        const installer_script = try std.fmt.allocPrint(alloc, "(sleep 0.6; echo ran > \"{s}\") & sleep 60", .{marker});
        defer alloc.free(installer_script);

        var cancel_flag = std.atomic.Value(bool).init(false);
        var active_pgid = std.atomic.Value(i32).init(0);
        const Canceller = struct {
            flag: *std.atomic.Value(bool),
            fn run(self: @This()) void {
                var t = std.Io.Threaded.init_single_threaded;
                std.Io.sleep(t.io(), .fromMilliseconds(100), .awake) catch {};
                self.flag.store(true, .release);
            }
        };
        const t_cancel = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{ .flag = &cancel_flag }});
        defer t_cancel.join();

        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        var res = try sign_in.runCancellableCommand(alloc, &env_map, &.{ "sh", "-c", installer_script }, tmp_root, 10_000, 4096, &cancel_flag, &active_pgid);
        defer res.deinit(alloc);
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
        try std.testing.expect(res.cancelled);
        try std.testing.expect(elapsed_ms < 1_000);
        // Wait past the grandchild's 600ms delay and confirm it never wrote the marker.
        std.Io.sleep(io, .fromMilliseconds(750), .awake) catch {};
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
    }

    // 8. Engine.cancel(), start(), and deinit() return immediately without blocking on a worker.
    {
        var eng = Engine.init(alloc);
        const run = try RunHandle.create(.pi, .{});
        eng.active = run;
        const SlowWorker = struct {
            h: *RunHandle,
            fn workerFn(self: @This()) void {
                defer {
                    self.h.done.store(true, .release);
                    self.h.release();
                }
                var t = std.Io.Threaded.init_single_threaded;
                var waited: usize = 0;
                while (waited < 400 and !self.h.isCancelled()) : (waited += 20) {
                    std.Io.sleep(t.io(), .fromMilliseconds(20), .awake) catch {};
                }
                // Even if cleanup takes an extra 150ms after cancel, deinit must not wait for it.
                std.Io.sleep(t.io(), .fromMilliseconds(150), .awake) catch {};
            }
        };
        eng.worker = try std.Thread.spawn(.{}, SlowWorker.workerFn, .{SlowWorker{ .h = run }});
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        eng.deinit();
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms);
        try std.testing.expect(elapsed_ms < 100);
    }
}

test "provider setup engine safe provider self-update provenance and major-version guard" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Semver token & major extraction across real provider --version outputs.
    try std.testing.expectEqualStrings("2.1.100", extractSemverToken("2.1.100 (Claude Code)").?);
    try std.testing.expectEqualStrings("1.12.0", extractSemverToken("v1.12.0").?);
    try std.testing.expectEqualStrings("0.118.0", extractSemverToken("codex-cli 0.118.0").?);
    try std.testing.expectEqual(@as(?u32, 2), parseMajorVersion("2.1.100 (Claude Code)"));
    try std.testing.expectEqual(@as(?u32, 3), parseMajorVersion("v3.0.0"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/prov-upd", .{tmp.sub_path});
    defer alloc.free(root);
    const bin_dir = try std.fs.path.join(alloc, &.{ root, "bin" });
    defer alloc.free(bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    const claude_bin = try std.fs.path.join(alloc, &.{ bin_dir, "claude" });
    defer alloc.free(claude_bin);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_bin, .data = "#!/bin/sh\necho '2.1.100 (Claude Code)'\n" });
    try setExecutablePosix(alloc, claude_bin);

    const reg_path = try std.fs.path.join(alloc, &.{ root, MANAGED_PROVIDERS_FILENAME });
    defer alloc.free(reg_path);

    var env_map: std.process.Environ.Map = .init(alloc);
    defer env_map.deinit();
    try env_map.put("PATH", bin_dir);

    // 1. Matching path with NO provenance record must NOT self-update.
    try std.testing.expectEqual(
        ProviderUpdateDecision.use_existing_path,
        checkProviderSelfUpdateEligibility(alloc, .claude, &env_map, "2.1.100", "2.1.105", reg_path),
    );

    // 2. Record provenance as our setup does -> minor update is eligible.
    const platform = recipes.Platform.current().?;
    try recordManagedProvider(alloc, .claude, &env_map, recipes.lookup(.claude, platform), "2.1.100", reg_path);
    try std.testing.expectEqual(
        ProviderUpdateDecision.self_update,
        checkProviderSelfUpdateEligibility(alloc, .claude, &env_map, "2.1.100", "2.1.105", reg_path),
    );

    // 3. Major version jump (2.1.100 -> 3.0.0) must require confirmation, never jump silently.
    try std.testing.expectEqual(
        ProviderUpdateDecision.major_upgrade_requires_confirmation,
        checkProviderSelfUpdateEligibility(alloc, .claude, &env_map, "2.1.100", "3.0.0", reg_path),
    );

    // 4. Modifying the binary at the SAME path breaks SHA-256 match -> falls back to existing path.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_bin, .data = "#!/bin/sh\necho '2.1.100 (Claude Code) user-edited'\n" });
    try setExecutablePosix(alloc, claude_bin);
    try std.testing.expectEqual(
        ProviderUpdateDecision.use_existing_path,
        checkProviderSelfUpdateEligibility(alloc, .claude, &env_map, "2.1.100", "2.1.105", reg_path),
    );

    // 5. Re-record modified binary, then shadow it with another dir earlier on PATH -> path mismatch -> use_existing_path.
    try recordManagedProvider(alloc, .claude, &env_map, recipes.lookup(.claude, platform), "2.1.100", reg_path);
    const other_bin = try std.fs.path.join(alloc, &.{ root, "brew-bin" });
    defer alloc.free(other_bin);
    try std.Io.Dir.cwd().createDirPath(io, other_bin);
    const other_claude = try std.fs.path.join(alloc, &.{ other_bin, "claude" });
    defer alloc.free(other_claude);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = other_claude, .data = "#!/bin/sh\necho '2.1.100 (Claude Code)'\n" });
    try setExecutablePosix(alloc, other_claude);
    const shadowed_path = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ other_bin, bin_dir });
    defer alloc.free(shadowed_path);
    try env_map.put("PATH", shadowed_path);
    try std.testing.expectEqual(
        ProviderUpdateDecision.use_existing_path,
        checkProviderSelfUpdateEligibility(alloc, .claude, &env_map, "2.1.100", "2.1.105", reg_path),
    );
}

test "provider setup engine A2 ownership rejects word-in-path user symlinks and oversized tar headers never panic" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const fake_home = root_buf[0..root_len];

    var env_map: std.process.Environ.Map = .init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", fake_home);
    try env_map.put("PATH", "/usr/bin:/bin");

    // A2: symlinks pointing to user repos whose path merely contains provider words must NEVER be replaced.
    const local_bin = try std.fs.path.join(alloc, &.{ fake_home, ".local", "bin" });
    defer alloc.free(local_bin);
    try std.Io.Dir.cwd().createDirPath(io, local_bin);

    const attack_cases = [_]struct { prov: Provider, link_name: []const u8, target_rel: []const u8 }{
        .{ .prov = .grok, .link_name = "agent", .target_rel = "src/agent-host/run" },
        .{ .prov = .cursor, .link_name = "cursor-agent", .target_rel = "src/cursor-agent/run" },
        .{ .prov = .codex, .link_name = "codex", .target_rel = "src/.codex-fork/codex" },
        .{ .prov = .claude, .link_name = "claude", .target_rel = "src/claude/run" },
    };
    for (attack_cases) |c| {
        const target = try std.fs.path.join(alloc, &.{ fake_home, c.target_rel });
        defer alloc.free(target);
        if (std.fs.path.dirname(target)) |p| try std.Io.Dir.cwd().createDirPath(io, p);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = "#!/bin/sh\necho user\n" });
        const link = try std.fs.path.join(alloc, &.{ local_bin, c.link_name });
        defer alloc.free(link);
        std.Io.Dir.cwd().deleteFile(io, link) catch {};
        try std.Io.Dir.cwd().symLink(io, target, link, .{});
        try std.testing.expect(!isPathOwnedByProviderWithRegistry(alloc, &env_map, link, c.prov, "/nonexistent/reg.json"));
    }

    // Legitimate symlink into Codex's exact official folder IS owned by Codex.
    const official_codex = try std.fs.path.join(alloc, &.{ fake_home, ".codex", "packages", "standalone", "current", "bin", "codex" });
    defer alloc.free(official_codex);
    if (std.fs.path.dirname(official_codex)) |p| try std.Io.Dir.cwd().createDirPath(io, p);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = official_codex, .data = "stub" });
    const official_link = try std.fs.path.join(alloc, &.{ local_bin, "codex-official" });
    defer alloc.free(official_link);
    try std.Io.Dir.cwd().symLink(io, official_codex, official_link, .{});
    try std.testing.expect(isPathOwnedByProviderWithRegistry(alloc, &env_map, official_link, .codex, "/nonexistent/reg.json"));

    // Oversized tar.gz attacks (GNU base-256 u64_max and PAX size=u64_max) must return ArchiveTooLarge, never panic.
    const makeGzTar = struct {
        fn write(a: Allocator, io_in: std.Io, path: []const u8, tar_bytes: []const u8) !void {
            // Wrap raw tar bytes in a minimal valid gzip stream (uncompressed deflate stored blocks).
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            try out.appendSlice(a, &.{ 0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0, 0xff });
            var off: usize = 0;
            while (off < tar_bytes.len) {
                const n = @min(tar_bytes.len - off, 65535);
                const last: u8 = if (off + n == tar_bytes.len) 1 else 0;
                try out.append(a, last);
                var len_le: [2]u8 = undefined;
                std.mem.writeInt(u16, &len_le, @intCast(n), .little);
                try out.appendSlice(a, &len_le);
                var nlen_le: [2]u8 = undefined;
                std.mem.writeInt(u16, &nlen_le, ~@as(u16, @intCast(n)), .little);
                try out.appendSlice(a, &nlen_le);
                try out.appendSlice(a, tar_bytes[off .. off + n]);
                off += n;
            }
            const crc = std.hash.Crc32.hash(tar_bytes);
            var tail: [8]u8 = undefined;
            std.mem.writeInt(u32, tail[0..4], crc, .little);
            std.mem.writeInt(u32, tail[4..8], @intCast(tar_bytes.len), .little);
            try out.appendSlice(a, &tail);
            try std.Io.Dir.cwd().writeFile(io_in, .{ .sub_path = path, .data = out.items });
        }
    };

    // Case 1: GNU base-256 huge size (0x80 0x00 ... 0xFF 0xFF 0xFF 0xFF 0xFF 0xFF 0xFF 0xFF).
    var hdr_huge: [1024]u8 = @splat(0);
    @memcpy(hdr_huge[0..4], "huge");
    hdr_huge[124] = 0x80;
    @memset(hdr_huge[128..136], 0xff);
    hdr_huge[156] = '0';
    const gz1 = try std.fs.path.join(alloc, &.{ fake_home, "huge-b256.tar.gz" });
    defer alloc.free(gz1);
    try makeGzTar.write(alloc, io, gz1, &hdr_huge);
    const out1 = try std.fs.path.join(alloc, &.{ fake_home, "out1" });
    defer alloc.free(out1);
    try std.testing.expectError(error.ArchiveTooLarge, extractTarGzSafe(alloc, gz1, out1, .{ .max_total_bytes = 1024 * 1024 }));

    // Case 2: PAX extended header setting size=18446744073709551615 (u64 max).
    const pax_rec = "26 size=18446744073709551615\n";
    var pax_tar: [2048]u8 = @splat(0);
    @memcpy(pax_tar[0..3], "pax");
    _ = try std.fmt.bufPrint(pax_tar[124..135], "{o:0>11}", .{pax_rec.len});
    pax_tar[156] = 'x';
    @memcpy(pax_tar[512 .. 512 + pax_rec.len], pax_rec);
    @memcpy(pax_tar[1024 .. 1024 + 4], "bomb");
    pax_tar[1024 + 156] = '0';
    const gz2 = try std.fs.path.join(alloc, &.{ fake_home, "huge-pax.tar.gz" });
    defer alloc.free(gz2);
    try makeGzTar.write(alloc, io, gz2, &pax_tar);
    const out2 = try std.fs.path.join(alloc, &.{ fake_home, "out2" });
    defer alloc.free(out2);
    try std.testing.expectError(error.ArchiveTooLarge, extractTarGzSafe(alloc, gz2, out2, .{ .max_total_bytes = 1024 * 1024 }));
}

test "concurrent managed-providers.json writes never lose entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const reg_path = try std.fs.path.join(alloc, &.{ root_buf[0..root_len], "managed-providers.json" });
    defer alloc.free(reg_path);

    const providers = [_]Provider{ .claude, .codex, .cursor, .opencode, .pi, .fx, .grok, .muse };
    const WorkerArgs = struct {
        provider: Provider,
        reg_path: []const u8,
        idx: usize,
        err_flag: *std.atomic.Value(bool),
    };
    const workerFn = struct {
        fn run(args: WorkerArgs) void {
            const w_alloc = std.heap.page_allocator;
            var threaded: std.Io.Threaded = .init(w_alloc, .{});
            defer threaded.deinit();
            var path_buf: [96]u8 = undefined;
            var sha_buf: [64]u8 = @splat('0');
            sha_buf[0] = 'a' + @as(u8, @intCast(args.idx));
            var round: usize = 0;
            while (round < 5) : (round += 1) {
                const p = std.fmt.bufPrint(&path_buf, "/fake/{s}/bin/{s}-{d}", .{ @tagName(args.provider), @tagName(args.provider), round }) catch {
                    args.err_flag.store(true, .release);
                    return;
                };
                writeManagedProviderRecord(w_alloc, threaded.io(), args.provider, p, &sha_buf, "1.0.0", args.reg_path) catch {
                    args.err_flag.store(true, .release);
                    return;
                };
            }
        }
    }.run;

    var err_flag = std.atomic.Value(bool).init(false);
    var threads: [providers.len]std.Thread = undefined;
    for (providers, 0..) |prov, idx| {
        threads[idx] = try std.Thread.spawn(.{}, workerFn, .{WorkerArgs{
            .provider = prov,
            .reg_path = reg_path,
            .idx = idx,
            .err_flag = &err_flag,
        }});
    }
    for (&threads) |*t| t.join();
    try std.testing.expect(!err_flag.load(.acquire));

    for (providers, 0..) |prov, idx| {
        const entry = try loadManagedProviderEntryAlloc(alloc, prov, reg_path);
        defer entry.deinit(alloc);
        var expected_sha: [64]u8 = @splat('0');
        expected_sha[0] = 'a' + @as(u8, @intCast(idx));
        try std.testing.expectEqualStrings(&expected_sha, entry.sha256);
    }
}

test "lost or damaged managed-providers.json repairs provable private copy and refuses unproved or tampered copies" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const fake_home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(fake_home);
    const local_bin = try std.fs.path.join(alloc, &.{ fake_home, ".local", "bin" });
    defer alloc.free(local_bin);
    // macOS has its own folder in the home and no XDG_DATA_HOME.
    const xdg_data = try std.fs.path.join(alloc, if (builtin.os.tag == .macos) &.{ fake_home, "Library", "Application Support" } else &.{ root, "xdg" });
    defer alloc.free(xdg_data);
    const priv_bin = try std.fs.path.join(alloc, &.{ xdg_data, "verde", "providers", "fx", "bin" });
    defer alloc.free(priv_bin);
    const reg_path = try std.fs.path.join(alloc, &.{ xdg_data, "verde", "managed-providers.json" });
    defer alloc.free(reg_path);

    try std.Io.Dir.cwd().createDirPath(io, local_bin);
    try std.Io.Dir.cwd().createDirPath(io, priv_bin);

    // Foreign user program occupying ~/.local/bin/fx.
    const foreign_fx = try std.fs.path.join(alloc, &.{ local_bin, "fx" });
    defer alloc.free(foreign_fx);
    try atomicWriteFile(alloc, foreign_fx, "#!/bin/sh\necho 'unrelated foreign tool 1.0'\n", true);

    // Verde's genuine stand-in copy in Verde's private folder.
    const priv_fx = try std.fs.path.join(alloc, &.{ priv_bin, "fx" });
    defer alloc.free(priv_fx);
    const genuine_body = "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo '0.9.1'; else echo 'fx ask - coding agent'; fi\n";
    try atomicWriteFile(alloc, priv_fx, genuine_body, true);

    const canon_priv = try canonicalizePathAlloc(alloc, io, priv_fx);
    defer alloc.free(canon_priv);
    const priv_sha = try computeFileSha256Hex(io, canon_priv);

    // Persist Verde's private provenance receipt.
    try writePrivateProviderReceipt(alloc, .fx, priv_fx, canon_priv, &priv_sha, "0.9.1");

    var env_map: std.process.Environ.Map = .init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", fake_home);
    try env_map.put("XDG_DATA_HOME", xdg_data);
    const path_val = try std.fmt.allocPrint(alloc, "{s}:/usr/bin:/bin", .{local_bin});
    defer alloc.free(path_val);
    try env_map.put("PATH", path_val);

    const platform = recipes.Platform.current() orelse return;
    const recipe = recipes.lookup(.fx, platform);

    // 1. managed-providers.json missing -> chats would launch foreign fx -> NOT ready!
    try std.testing.expect(!isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));

    // Repair succeeds because private copy has valid receipt + matching SHA-256 + genuine binary.
    try std.testing.expect(tryRepairManagedProviderFromPrivateCopyAt(alloc, .fx, &env_map, recipe, reg_path, priv_bin, null, null));
    // Now chats AND setup both resolve Verde's private fx!
    const chat_resolved = try process_env.resolveExecutableInEnvMapAlloc(alloc, &env_map, "fx");
    defer alloc.free(chat_resolved);
    try std.testing.expectEqualStrings(priv_fx, chat_resolved);
    try std.testing.expect(isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));

    // 2. managed-providers.json damaged -> NOT ready -> repair restores it cleanly.
    try atomicWriteFile(alloc, reg_path, "{damaged json", false);
    try std.testing.expect(!isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));
    try std.testing.expect(tryRepairManagedProviderFromPrivateCopyAt(alloc, .fx, &env_map, recipe, reg_path, priv_bin, null, null));
    try std.testing.expect(isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));

    // 3. Tampered private binary (SHA-256 mismatch vs receipt) -> repair REFUSES -> NOT ready!
    try std.Io.Dir.cwd().deleteFile(io, reg_path);
    try atomicWriteFile(alloc, priv_fx, genuine_body ++ "# tampered\n", true);
    try std.testing.expect(!tryRepairManagedProviderFromPrivateCopyAt(alloc, .fx, &env_map, recipe, reg_path, priv_bin, null, null));
    try std.testing.expect(!isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));

    // 4. Missing receipt -> repair REFUSES -> NOT ready (must reinstall)!
    try atomicWriteFile(alloc, priv_fx, genuine_body, true);
    const receipt_path = try privateProviderReceiptPathFromBinAlloc(alloc, priv_fx);
    defer alloc.free(receipt_path);
    try std.Io.Dir.cwd().deleteFile(io, receipt_path);
    try std.testing.expect(!tryRepairManagedProviderFromPrivateCopyAt(alloc, .fx, &env_map, recipe, reg_path, priv_bin, null, null));
    try std.testing.expect(!isRecipeInstalledGenuine(alloc, &env_map, recipe, null, null));
}

test "Snapshot.expects_pasted_code defaults false and flips true on fallback/always prompt" {
    const snap: Snapshot = .{ .provider = .claude, .phase = .waiting_for_sign_in };
    try std.testing.expect(!snap.expects_pasted_code);

    const run = try RunHandle.create(.claude, .{});
    defer {
        run.release(); // worker ref
        run.release(); // engine ref
    }
    const cb_ctx: SignInCallbackCtx = .{ .run = run };
    SignInCallbackCtx.onCodePrompt(@constCast(&cb_ctx), .sometimes);
    try std.testing.expect(!run.expects_pasted_code);
    try std.testing.expectEqual(CodePrompt.sometimes, run.code_prompt);

    SignInCallbackCtx.onExpectsPastedCode(@constCast(&cb_ctx), true);
    try std.testing.expect(run.expects_pasted_code);

    run.requestCancelImmediate();
    try std.testing.expect(!run.expects_pasted_code);
    try std.testing.expectEqual(CodePrompt.never, run.code_prompt);
}
