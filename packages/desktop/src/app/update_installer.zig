//! Shared update execution, package-manager detection, and atomic in-process
//! self-updates (Linux & macOS) for Verde desktop and CLI.
//!
//! Safety guarantees on Linux & macOS:
//! - Strict forward-only version check (`target > installed`, verified both
//!   before download and against the extracted release's own version stamp).
//! - HTTPS-only download (loopback HTTP allowed strictly in tests/sealed lab)
//!   with SHA-256 verification against `SHA256SUMS.txt` before unpacking.
//! - Pure-Zig `.tar.gz`/`.zip` extraction rejecting traversal/symlink escapes.
//! - Cross-process advisory lock (`flock`) on `<install_root>/.verde-update.lock`
//!   so two Verde windows updating at once cannot collide, while a second Verde
//!   in another install root / data folder updates independently.
//! - Single-syscall atomic exchange (`renamex_np(RENAME_SWAP)` on macOS,
//!   `renameat2(RENAME_EXCHANGE)` for directories on Linux) plus a journaled
//!   transaction (`share/verde/.verde-update-tx.json`) and startup recovery so
//!   even a power cut mid-exchange still leaves a runnable Verde and the next
//!   start cleanly finishes or rolls back the update.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const platform_paths = @import("platform_paths");
const platform_runtime = @import("platform_runtime");
const process_env = @import("../platform/env.zig");
const state_sync = @import("../state/sync.zig");
const update_download = @import("update_download.zig");

const log = std.log.scoped(.native_update_installer);

/// In-process macOS self-update stays switched off until verified on a real
/// Mac. With this false, macOS keeps the released update path (`install.sh` / `.dmg`).
pub const ENABLE_MACOS_SELF_UPDATE = false;

/// In-process Windows self-update stays switched off until verified on a real
/// Windows machine. With this false, Windows behaves identically to the
/// released version (launch / download page).
pub const ENABLE_WINDOWS_SELF_UPDATE = false;

pub fn isSelfUpdateEnabledForOs(os_tag: std.Target.Os.Tag) bool {
    return switch (os_tag) {
        .linux => true,
        .macos => ENABLE_MACOS_SELF_UPDATE,
        .windows => ENABLE_WINDOWS_SELF_UPDATE,
        else => false,
    };
}

pub const Launch = enum {
    started_and_exit_required,
};

pub const InstallEligibility = enum(u8) {
    unknown = 0,
    self_updatable = 1,
    package_managed = 2,
    read_only = 3,
    unsupported = 4,
    build_folder = 5,
};

pub const Phase = enum(u8) {
    idle,
    downloading,
    verifying,
    staging,
    /// Point of no return: atomic swap in progress; Cancel is hidden.
    exchanging,
    ready_to_restart,
    failed,
    cancelled,

    pub fn isRunning(self: Phase) bool {
        return switch (self) {
            .downloading, .verifying, .staging, .exchanging => true,
            else => false,
        };
    }

    pub fn canCancel(self: Phase) bool {
        return switch (self) {
            .downloading, .verifying, .staging => true,
            else => false,
        };
    }
};

pub const Failure = enum(u8) {
    offline,
    interrupted,
    disk_full,
    checksum_mismatch,
    signature_invalid,
    downgrade_rejected,
    permission_denied,
    already_updating,
    install_failed,
    mixed_install_needs_reinstall,
    unsupported,

    pub fn plainSentence(self: Failure) []const u8 {
        return switch (self) {
            .offline => "Could not reach the update server. Check your connection and try again.",
            .interrupted => "The download was interrupted. Your current version was not changed.",
            .disk_full => "Not enough free disk space to install the update.",
            .checksum_mismatch => "The downloaded update failed verification. Your current version was not changed.",
            .signature_invalid => "The downloaded update could not be verified. Your current version was not changed.",
            .downgrade_rejected => "This update is not newer than your current version.",
            .permission_denied => "Verde doesn't have permission to update this folder.",
            .already_updating => "Another Verde window is already installing this update.",
            .install_failed => "The update could not be installed. Your current version was not changed.",
            .mixed_install_needs_reinstall => "Verde's files are from two versions after an interrupted update. Reinstall cleanly in a terminal: " ++ REINSTALL_COMMAND,
            .unsupported => "Automatic updates aren't available for this installation.",
        };
    }
};

pub const REINSTALL_COMMAND = "curl -fsSL https://verdeai.dev/install.sh | sh";

pub const UpdateRequest = struct {
    current_version: []const u8,
    target_version: []const u8,
    asset_name: []const u8,
    asset_url: []const u8,
    checksums_url: []const u8,
    /// Optional explicit install root override (used by hermetic tests).
    /// On Linux: prefix directory containing `bin/` and `share/verde/`.
    /// On macOS: parent directory containing `Verde.app`.
    install_root_override: ?[]const u8 = null,
    /// Optional explicit relaunch path override (tests).
    relaunch_path_override: ?[]const u8 = null,
    /// Allow `http://127.0.0.1` / `http://[::1]` for hermetic tests & sealed lab.
    allow_loopback_http: bool = false,
    /// Skip `codesign` verification in synthetic macOS unit tests.
    skip_codesign_check: bool = false,
    /// Test hook: stop Linux exchange after `stop_after_step` steps to simulate a power cut.
    stop_after_exchange_step: ?usize = null,
    /// Test hook: simulate `NoSpaceLeft` after writing this many bytes during download.
    test_disk_full_after_bytes: ?u64 = null,
    /// Test hook: simulate `NoSpaceLeft` after copying this many bytes during backup/swap.
    test_copy_disk_full_after_bytes: ?u64 = null,
    /// Test hook: override minimum required free bytes before download (e.g. `maxInt(u64)` to force preflight failure).
    test_min_free_bytes_override: ?u64 = null,
    /// Test hook: inject a non-ENOSPC failure (`error.PermissionDenied`) after this swap step.
    test_fail_swap_after_step: ?usize = null,
    /// Test hook: inject a non-ENOSPC failure during rollback to verify U5 preservation.
    test_fail_rollback: bool = false,
};

pub const UpdateSnapshot = struct {
    phase: Phase = .idle,
    failure: ?Failure = null,
    bytes_done: u64 = 0,
    bytes_total: ?u64 = null,
    target_version: []const u8 = "",
    details: []const u8 = "",
    /// Optional plain-language error loaded from disk at startup (e.g. after a
    /// rolled-back Windows update swap). Shown instead of `failure.plainSentence()`.
    saved_error: []const u8 = "",
};

const MAX_UPDATE_ARCHIVE_BYTES: u64 = 512 * 1024 * 1024;
const MAX_UPDATE_EXTRACTED_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_CHECKSUMS_BYTES: u64 = 256 * 1024;
const UPDATE_TIMEOUT_MS: u64 = 15 * 60 * 1000;
const TX_FILENAME = ".verde-update-tx.json";
const LOCK_FILENAME = ".verde-update.lock";
const MACOS_LOCK_FILENAME = ".Verde.app.update.lock";
const STAGE_DIR_NAME = ".verde-update-stage";
const BACKUP_DIR_NAME = ".verde-update-backup";
pub const WINDOWS_OLD_PREFIX = ".verde-old-";
pub const WINDOWS_LAST_ERROR_FILENAME = "update-last-error.txt";

/// Small, self-contained PowerShell swap helper written into the staged folder
/// on Windows. Runs only after Verde has already downloaded, SHA-256 verified,
/// and unpacked the release while open. Moves existing entries aside into a
/// sibling `.verde-old-<ts>` folder (NTFS allows renaming running
/// `verde-daemon.exe` and DLLs), moves staged entries in, rolls back on any
/// error while saving one plain sentence to `$ErrorFile`, and ALWAYS restarts
/// `app\Verde.exe` in `finally`.
pub const WINDOWS_SWAP_SCRIPT =
    \\param(
    \\  [int]$WaitPid,
    \\  [string]$InstallRoot,
    \\  [string]$StagedRoot,
    \\  [string]$ErrorFile
    \\)
    \\$ErrorActionPreference = 'Stop'
    \\$OldRoot = Join-Path $InstallRoot ('.verde-old-' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    \\$Moved = @()
    \\$Installed = @()
    \\$AppExe = Join-Path $InstallRoot 'app\Verde.exe'
    \\try {
    \\  if ($WaitPid -gt 0) {
    \\    try { Wait-Process -Id $WaitPid -Timeout 30 -ErrorAction SilentlyContinue } catch {}
    \\  }
    \\  New-Item -ItemType Directory -Force -Path $OldRoot | Out-Null
    \\  $Entries = Get-ChildItem -LiteralPath $StagedRoot -Force
    \\  foreach ($Entry in $Entries) {
    \\    $Live = Join-Path $InstallRoot $Entry.Name
    \\    if (Test-Path -LiteralPath $Live) {
    \\      Move-Item -LiteralPath $Live -Destination (Join-Path $OldRoot $Entry.Name) -Force
    \\      $Moved += $Entry.Name
    \\    }
    \\  }
    \\  foreach ($Entry in $Entries) {
    \\    Move-Item -LiteralPath $Entry.FullName -Destination (Join-Path $InstallRoot $Entry.Name) -Force
    \\    $Installed += $Entry.Name
    \\  }
    \\  Remove-Item -LiteralPath (Join-Path $InstallRoot '.verde-update-stage') -Recurse -Force -ErrorAction SilentlyContinue
    \\  Remove-Item -LiteralPath $OldRoot -Recurse -Force -ErrorAction SilentlyContinue
    \\} catch {
    \\  $Reason = $_.Exception.Message
    \\  try {
    \\    foreach ($Name in $Installed) {
    \\      $Live = Join-Path $InstallRoot $Name
    \\      if (Test-Path -LiteralPath $Live) {
    \\        Remove-Item -LiteralPath $Live -Recurse -Force -ErrorAction SilentlyContinue
    \\      }
    \\    }
    \\    foreach ($Name in $Moved) {
    \\      $Backup = Join-Path $OldRoot $Name
    \\      if (Test-Path -LiteralPath $Backup) {
    \\        Move-Item -LiteralPath $Backup -Destination (Join-Path $InstallRoot $Name) -Force
    \\      }
    \\    }
    \\  } catch {}
    \\  try {
    \\    $ErrDir = Split-Path -Parent $ErrorFile
    \\    if ($ErrDir) { New-Item -ItemType Directory -Force -Path $ErrDir | Out-Null }
    \\    Set-Content -LiteralPath $ErrorFile -Value ("The update could not be installed. Your previous version was restored. (" + $Reason + ")") -Encoding UTF8
    \\  } catch {}
    \\} finally {
    \\  if (Test-Path -LiteralPath $AppExe) {
    \\    Start-Process -FilePath $AppExe -WorkingDirectory (Split-Path -Parent $AppExe) | Out-Null
    \\  }
    \\}
    \\
;

pub const WindowsSwapPlan = struct {
    script_path: []const u8,
    install_root: []const u8,
    staged_pkg_dir: []const u8,
    error_file: []const u8,
};

/// Background in-process self-updater owned by `updater.State`.
pub const SelfUpdate = struct {
    mutex: state_sync.Mutex = .{},
    phase: Phase = .idle,
    failure: ?Failure = null,
    bytes_done: u64 = 0,
    bytes_total: ?u64 = null,
    target_version_buf: [64]u8 = @splat(0),
    target_version_len: usize = 0,
    details_buf: [512]u8 = @splat(0),
    details_len: usize = 0,
    saved_error_buf: [512]u8 = @splat(0),
    saved_error_len: usize = 0,
    relaunch_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    relaunch_path_len: usize = 0,
    win_script_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    win_script_len: usize = 0,
    win_root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    win_root_len: usize = 0,
    win_stage_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    win_stage_len: usize = 0,
    win_error_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    win_error_len: usize = 0,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    worker_done: std.atomic.Value(bool) = .init(false),

    const WorkerArgs = struct {
        self: *SelfUpdate,
        allocator: std.mem.Allocator,
        current_version: []u8,
        target_version: []u8,
        asset_name: []u8,
        asset_url: []u8,
        checksums_url: []u8,
        install_root_override: ?[]u8,
        relaunch_path_override: ?[]u8,
        allow_loopback_http: bool,
        skip_codesign_check: bool,
        stop_after_exchange_step: ?usize,
        test_disk_full_after_bytes: ?u64,
        test_copy_disk_full_after_bytes: ?u64,
        test_min_free_bytes_override: ?u64,
        test_fail_swap_after_step: ?usize,
        test_fail_rollback: bool,

        fn deinit(self: *WorkerArgs) void {
            self.allocator.free(self.current_version);
            self.allocator.free(self.target_version);
            self.allocator.free(self.asset_name);
            self.allocator.free(self.asset_url);
            self.allocator.free(self.checksums_url);
            if (self.install_root_override) |p| self.allocator.free(p);
            if (self.relaunch_path_override) |p| self.allocator.free(p);
            self.allocator.destroy(self);
        }
    };

    pub fn start(self: *SelfUpdate, allocator: std.mem.Allocator, req: UpdateRequest) !void {
        self.joinFinishedWorker();
        self.mutex.lock();
        if (self.phase.isRunning()) {
            self.mutex.unlock();
            return;
        }
        self.phase = .downloading;
        self.failure = null;
        self.bytes_done = 0;
        self.bytes_total = null;
        self.details_len = 0;
        self.saved_error_len = 0;
        self.relaunch_path_len = 0;
        self.win_script_len = 0;
        self.win_root_len = 0;
        self.win_stage_len = 0;
        self.win_error_len = 0;
        const ver_n = @min(req.target_version.len, self.target_version_buf.len);
        @memcpy(self.target_version_buf[0..ver_n], req.target_version[0..ver_n]);
        self.target_version_len = ver_n;
        self.cancel_requested.store(false, .release);
        self.worker_done.store(false, .release);
        self.mutex.unlock();

        const args = try allocator.create(WorkerArgs);
        errdefer allocator.destroy(args);
        args.* = .{
            .self = self,
            .allocator = allocator,
            .current_version = try allocator.dupe(u8, req.current_version),
            .target_version = try allocator.dupe(u8, req.target_version),
            .asset_name = try allocator.dupe(u8, req.asset_name),
            .asset_url = try allocator.dupe(u8, req.asset_url),
            .checksums_url = try allocator.dupe(u8, req.checksums_url),
            .install_root_override = if (req.install_root_override) |p| try allocator.dupe(u8, p) else null,
            .relaunch_path_override = if (req.relaunch_path_override) |p| try allocator.dupe(u8, p) else null,
            .allow_loopback_http = req.allow_loopback_http,
            .skip_codesign_check = req.skip_codesign_check,
            .stop_after_exchange_step = req.stop_after_exchange_step,
            .test_disk_full_after_bytes = req.test_disk_full_after_bytes,
            .test_copy_disk_full_after_bytes = req.test_copy_disk_full_after_bytes,
            .test_min_free_bytes_override = req.test_min_free_bytes_override,
            .test_fail_swap_after_step = req.test_fail_swap_after_step,
            .test_fail_rollback = req.test_fail_rollback,
        };
        errdefer args.deinit();

        self.worker = std.Thread.spawn(.{}, workerMain, .{args}) catch |err| {
            self.setFailed(.install_failed, @errorName(err));
            return err;
        };
    }

    /// Requests cancellation if the update has not yet reached `.exchanging`.
    pub fn cancel(self: *SelfUpdate) void {
        self.mutex.lock();
        const cancellable = self.phase.canCancel();
        if (cancellable) {
            self.cancel_requested.store(true, .release);
        }
        self.mutex.unlock();
    }

    /// Joins a finished worker thread without blocking an active download.
    /// Returns true if the worker just finished on this poll.
    pub fn poll(self: *SelfUpdate) bool {
        if (!self.worker_done.load(.acquire)) return false;
        self.joinFinishedWorker();
        return true;
    }

    pub fn snapshot(self: *SelfUpdate) UpdateSnapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .phase = self.phase,
            .failure = self.failure,
            .bytes_done = self.bytes_done,
            .bytes_total = self.bytes_total,
            .target_version = self.target_version_buf[0..self.target_version_len],
            .details = self.details_buf[0..self.details_len],
            .saved_error = self.saved_error_buf[0..self.saved_error_len],
        };
    }

    pub fn setSavedStartupFailure(self: *SelfUpdate, message: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.phase.isRunning()) return;
        self.phase = .failed;
        self.failure = .install_failed;
        const n = @min(message.len, self.saved_error_buf.len);
        @memcpy(self.saved_error_buf[0..n], message[0..n]);
        self.saved_error_len = n;
    }

    pub fn windowsSwapPlan(self: *SelfUpdate) ?WindowsSwapPlan {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.win_script_len == 0 or self.win_root_len == 0 or self.win_stage_len == 0) return null;
        return .{
            .script_path = self.win_script_buf[0..self.win_script_len],
            .install_root = self.win_root_buf[0..self.win_root_len],
            .staged_pkg_dir = self.win_stage_buf[0..self.win_stage_len],
            .error_file = self.win_error_buf[0..self.win_error_len],
        };
    }

    fn setWindowsSwapPlan(self: *SelfUpdate, script_path: []const u8, install_root: []const u8, staged_pkg_dir: []const u8, error_file: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const sn = @min(script_path.len, self.win_script_buf.len);
        @memcpy(self.win_script_buf[0..sn], script_path[0..sn]);
        self.win_script_len = sn;
        const rn = @min(install_root.len, self.win_root_buf.len);
        @memcpy(self.win_root_buf[0..rn], install_root[0..rn]);
        self.win_root_len = rn;
        const pn = @min(staged_pkg_dir.len, self.win_stage_buf.len);
        @memcpy(self.win_stage_buf[0..pn], staged_pkg_dir[0..pn]);
        self.win_stage_len = pn;
        const en = @min(error_file.len, self.win_error_buf.len);
        @memcpy(self.win_error_buf[0..en], error_file[0..en]);
        self.win_error_len = en;
    }

    pub fn relaunchPath(self: *SelfUpdate) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.relaunch_path_len == 0) return null;
        return self.relaunch_path_buf[0..self.relaunch_path_len];
    }

    pub fn resetIdle(self: *SelfUpdate) void {
        self.joinFinishedWorker();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.phase.isRunning()) return;
        self.phase = .idle;
        self.failure = null;
        self.bytes_done = 0;
        self.bytes_total = null;
        self.details_len = 0;
        self.saved_error_len = 0;
        self.relaunch_path_len = 0;
        self.win_script_len = 0;
        self.win_root_len = 0;
        self.win_stage_len = 0;
        self.win_error_len = 0;
    }

    pub fn waitForCompletion(self: *SelfUpdate) void {
        if (self.worker) |w| {
            w.join();
            self.worker = null;
        }
    }

    pub fn deinit(self: *SelfUpdate) void {
        self.cancel();
        if (self.worker) |w| {
            w.join();
            self.worker = null;
        }
        self.* = .{};
    }

    fn joinFinishedWorker(self: *SelfUpdate) void {
        if (self.worker_done.load(.acquire)) {
            if (self.worker) |w| {
                w.join();
                self.worker = null;
            }
            self.worker_done.store(false, .release);
        }
    }

    fn setPhase(self: *SelfUpdate, next: Phase) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.phase = next;
    }

    fn setProgress(self: *SelfUpdate, done: u64, total: ?u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.bytes_done = done;
        self.bytes_total = total;
    }

    fn setRelaunchPath(self: *SelfUpdate, path: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(path.len, self.relaunch_path_buf.len);
        @memcpy(self.relaunch_path_buf[0..n], path[0..n]);
        self.relaunch_path_len = n;
    }

    fn setFailed(self: *SelfUpdate, failure: Failure, detail: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.phase = .failed;
        self.failure = failure;
        const n = @min(detail.len, self.details_buf.len);
        @memcpy(self.details_buf[0..n], detail[0..n]);
        self.details_len = n;
    }

    fn setCancelled(self: *SelfUpdate) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.phase = .cancelled;
        self.failure = null;
    }

    fn isCancelled(self: *const SelfUpdate) bool {
        return self.cancel_requested.load(.acquire);
    }

    fn workerMain(args: *WorkerArgs) void {
        const self = args.self;
        defer {
            args.deinit();
            self.worker_done.store(true, .release);
        }

        const req: UpdateRequest = .{
            .current_version = args.current_version,
            .target_version = args.target_version,
            .asset_name = args.asset_name,
            .asset_url = args.asset_url,
            .checksums_url = args.checksums_url,
            .install_root_override = args.install_root_override,
            .relaunch_path_override = args.relaunch_path_override,
            .allow_loopback_http = args.allow_loopback_http,
            .skip_codesign_check = args.skip_codesign_check,
            .stop_after_exchange_step = args.stop_after_exchange_step,
            .test_disk_full_after_bytes = args.test_disk_full_after_bytes,
            .test_copy_disk_full_after_bytes = args.test_copy_disk_full_after_bytes,
            .test_min_free_bytes_override = args.test_min_free_bytes_override,
            .test_fail_swap_after_step = args.test_fail_swap_after_step,
            .test_fail_rollback = args.test_fail_rollback,
        };

        executeSelfUpdate(self, args.allocator, req) catch |err| {
            if (err == error.Cancelled or self.isCancelled()) {
                self.setCancelled();
                return;
            }
            const failure = mapUpdateError(err);
            log.warn("self-update failed ({s}): {s}", .{ @tagName(failure), @errorName(err) });
            self.setFailed(failure, @errorName(err));
            return;
        };

        self.setPhase(.ready_to_restart);
    }
};

fn mapUpdateError(err: anyerror) Failure {
    return switch (err) {
        error.DowngradeRejected => .downgrade_rejected,
        error.AlreadyUpdating => .already_updating,
        error.AccessDenied, error.ReadOnlyFileSystem, error.PermissionDenied => .permission_denied,
        error.NoSpaceLeft => .disk_full,
        error.ChecksumMismatch, error.InvalidChecksum => .checksum_mismatch,
        error.SignatureInvalid => .signature_invalid,
        error.MixedInstallNeedsReinstall => .mixed_install_needs_reinstall,
        error.UnsupportedOperatingSystem => .unsupported,
        error.Offline,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.UnknownHostName,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        => .offline,
        error.DownloadInterrupted,
        error.TimedOut,
        error.EndOfStream,
        error.HttpStatusError,
        error.ResponseTooLarge,
        => .interrupted,
        else => .install_failed,
    };
}

/// Strictly compares `installed < target` (rejecting equal or older versions).
pub fn isStrictUpgrade(installed_raw: []const u8, target_raw: []const u8) bool {
    const installed = parseReleaseSemver(installed_raw) orelse return false;
    const target = parseReleaseSemver(target_raw) orelse return false;
    return installed.order(target) == .lt;
}

fn parseReleaseSemver(raw: []const u8) ?std.SemanticVersion {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    const bare = if (trimmed.len > 1 and (trimmed[0] == 'v' or trimmed[0] == 'V')) trimmed[1..] else trimmed;
    return std.SemanticVersion.parse(bare) catch null;
}

/// Cross-process non-blocking file lock (`flock` on POSIX, exclusive file lock on Windows).
const UpdateLock = struct {
    handle: if (builtin.os.tag != .windows) std.posix.fd_t else ?std.Io.File,

    fn acquire(allocator: std.mem.Allocator, lock_path: []const u8) !UpdateLock {
        if (builtin.os.tag == .windows) {
            var threaded = std.Io.Threaded.init_single_threaded;
            const file = std.Io.Dir.cwd().createFile(threaded.io(), lock_path, .{
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }) catch |err| switch (err) {
                error.WouldBlock => return error.AlreadyUpdating,
                error.AccessDenied, error.ReadOnlyFileSystem => return error.PermissionDenied,
                error.NoSpaceLeft => return error.NoSpaceLeft,
                else => return error.InstallFailed,
            };
            return .{ .handle = file };
        }
        const path_z = try allocator.dupeSentinel(u8, lock_path, 0);
        defer allocator.free(path_z);
        const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true });
        const fd = posix_fs.open(path_z.ptr, flags, @as(std.c.mode_t, 0o600));
        if (fd < 0) {
            return switch (std.posix.errno(fd)) {
                .ACCES, .PERM, .ROFS => error.PermissionDenied,
                .NOSPC => error.NoSpaceLeft,
                else => error.InstallFailed,
            };
        }
        errdefer _ = std.c.close(fd);
        const rc = posix_fs.flock(fd, posix_fs.LOCK_EX | posix_fs.LOCK_NB);
        if (rc != 0) {
            return switch (std.posix.errno(rc)) {
                .AGAIN => error.AlreadyUpdating,
                else => error.InstallFailed,
            };
        }
        return .{ .handle = fd };
    }

    fn release(self: *UpdateLock) void {
        if (builtin.os.tag == .windows) {
            if (self.handle) |f| {
                var threaded = std.Io.Threaded.init_single_threaded;
                f.close(threaded.io());
                self.handle = null;
            }
            return;
        }
        if (self.handle >= 0) {
            _ = posix_fs.flock(self.handle, posix_fs.LOCK_UN);
            _ = std.c.close(self.handle);
            self.handle = -1;
        }
    }
};

const posix_fs = if (builtin.os.tag != .windows) struct {
    const LOCK_EX: c_int = 2;
    const LOCK_NB: c_int = 4;
    const LOCK_UN: c_int = 8;
    const RENAME_SWAP: c_uint = 0x00000002; // macOS <stdio.h>
    const RENAME_EXCHANGE: u32 = 2; // Linux <linux/fs.h>
    const MACOS_F_FULLFSYNC: c_int = 51; // macOS <sys/fcntl.h>

    const Statvfs = if (builtin.os.tag == .macos) extern struct {
        f_bsize: c_ulong = 0,
        f_frsize: c_ulong = 0,
        f_blocks: u32 = 0,
        f_bfree: u32 = 0,
        f_bavail: u32 = 0,
        f_files: u32 = 0,
        f_ffree: u32 = 0,
        f_favail: u32 = 0,
        f_fsid: c_ulong = 0,
        f_flag: c_ulong = 0,
        f_namemax: c_ulong = 0,
        _pad: [16]u64 = @splat(0),
    } else extern struct {
        f_bsize: c_ulong = 0,
        f_frsize: c_ulong = 0,
        f_blocks: u64 = 0,
        f_bfree: u64 = 0,
        f_bavail: u64 = 0,
        f_files: u64 = 0,
        f_ffree: u64 = 0,
        f_favail: u64 = 0,
        f_fsid: c_ulong = 0,
        f_flag: c_ulong = 0,
        f_namemax: c_ulong = 0,
        _pad: [16]u64 = @splat(0),
    };

    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn fsync(fd: c_int) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;
    extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
} else struct {
    extern "kernel32" fn GetDiskFreeSpaceExW(
        lpDirectoryName: ?[*:0]const u16,
        lpFreeBytesAvailableToCaller: ?*u64,
        lpTotalNumberOfBytes: ?*u64,
        lpTotalNumberOfFreeBytes: ?*u64,
    ) callconv(.winapi) std.os.windows.BOOL;
};

const MIN_UPDATE_FREE_BYTES: u64 = 64 * 1024 * 1024; // 64 MiB minimum headroom

/// Returns available free bytes for unprivileged writes in `dir_path`, or null if unavailable.
pub fn availableDiskBytes(allocator: std.mem.Allocator, dir_path: []const u8) ?u64 {
    if (builtin.os.tag == .windows) {
        const path_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, dir_path) catch return null;
        defer allocator.free(path_w);
        var avail: u64 = 0;
        if (posix_fs.GetDiskFreeSpaceExW(path_w.ptr, &avail, null, null) == .FALSE) return null;
        return avail;
    }
    const path_z = allocator.dupeSentinel(u8, dir_path, 0) catch return null;
    defer allocator.free(path_z);
    var st: posix_fs.Statvfs = .{};
    if (posix_fs.statvfs(path_z.ptr, &st) != 0) return null;
    const block_size: u64 = if (st.f_frsize > 0) @intCast(st.f_frsize) else @intCast(st.f_bsize);
    return std.math.mul(u64, @as(u64, st.f_bavail), block_size) catch std.math.maxInt(u64);
}

/// Validates that a release archive filename is a plain basename with no path separators or traversal.
pub fn validateAssetFileName(name: []const u8) !void {
    if (name.len == 0 or name.len > 255) return error.InstallFailed;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InstallFailed;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20) return error.InstallFailed;
    }
}

/// Reads the live installed version directly from disk (independent of the running
/// window's in-memory `build_options.version`, preventing B4 stale-window downgrades).
pub fn readInstalledVersionFromDiskAlloc(allocator: std.mem.Allocator, io: std.Io, install_root: []const u8) ?[]u8 {
    if (builtin.os.tag == .macos) {
        const plist_path = std.fs.path.join(allocator, &.{ install_root, "Verde.app", "Contents", "Info.plist" }) catch return null;
        defer allocator.free(plist_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, plist_path, allocator, .limited(128 * 1024)) catch return null;
        defer allocator.free(bytes);
        const ver = parseInfoPlistVersion(bytes) orelse return null;
        return allocator.dupe(u8, ver) catch null;
    }
    const ver_path = std.fs.path.join(allocator, &.{ install_root, "share", "verde", "VERSION" }) catch return null;
    defer allocator.free(ver_path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, ver_path, allocator, .limited(256)) catch return null;
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

/// Flushes an open file or directory descriptor durably to disk on POSIX.
/// On macOS uses `F_FULLFSYNC` (falling back to `fsync` on volumes without it).
fn syncFd(fd: std.posix.fd_t) !void {
    if (builtin.os.tag == .windows) return;
    if (builtin.os.tag == .macos) {
        if (posix_fs.fcntl(fd, posix_fs.MACOS_F_FULLFSYNC) == 0) return;
        const ferr = std.posix.errno(-1);
        if (ferr != .OPNOTSUPP and ferr != .INVAL and ferr != .NOTTY) {
            return switch (ferr) {
                .NOSPC, .DQUOT => error.NoSpaceLeft,
                .ACCES, .PERM, .ROFS => error.PermissionDenied,
                else => error.InstallFailed,
            };
        }
    }
    if (posix_fs.fsync(fd) != 0) {
        return switch (std.posix.errno(-1)) {
            .NOSPC, .DQUOT => error.NoSpaceLeft,
            .ACCES, .PERM, .ROFS => error.PermissionDenied,
            else => error.InstallFailed,
        };
    }
}

/// Flushes a directory's metadata entries to disk on POSIX, propagating errors.
fn fsyncDirStrict(allocator: std.mem.Allocator, dir_path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    const z = try allocator.dupeSentinel(u8, dir_path, 0);
    defer allocator.free(z);
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    const fd = posix_fs.open(z.ptr, flags);
    if (fd < 0) {
        return switch (std.posix.errno(fd)) {
            .ACCES, .PERM, .ROFS => error.PermissionDenied,
            .NOSPC, .DQUOT => error.NoSpaceLeft,
            else => error.InstallFailed,
        };
    }
    defer _ = std.c.close(fd);
    try syncFd(fd);
}

/// Flushes a directory's metadata entries to disk on POSIX (best-effort).
fn fsyncDir(allocator: std.mem.Allocator, dir_path: []const u8) void {
    fsyncDirStrict(allocator, dir_path) catch {};
}

/// Recursively flushes every regular file and directory under `root_dir` to disk
/// bottom-up without following symlinks.
fn fsyncTreeStrict(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    hooks: MacosSwapHooks,
) !void {
    if (builtin.os.tag == .windows) return;
    var dir = std.Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true, .follow_symlinks = false }) catch |err| return mapFsErr(err);
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fs.path.join(allocator, &.{ root_dir, entry.name });
        defer allocator.free(child);
        switch (entry.kind) {
            .directory => try fsyncTreeStrict(allocator, io, child, hooks),
            .file => {
                var f = std.Io.Dir.cwd().openFile(io, child, .{}) catch |err| return mapFsErr(err);
                defer f.close(io);
                try syncFd(f.handle);
                try hooks.emit(.sync_staged_file);
            },
            else => {},
        }
    }
    try fsyncDirStrict(allocator, root_dir);
    try hooks.emit(.sync_staged_dir);
}

/// Panic-free file copy that returns `error.NoSpaceLeft` cleanly on a full disk
/// (never calling Zig's `std.Io.Dir.copyFile`, which can panic on short write / ENOSPC),
/// deletes any partial output on failure, and optionally `fsync`s the destination.
pub fn copyFileSafe(
    io: std.Io,
    src_path: []const u8,
    dst_path: []const u8,
    fsync_file: bool,
    test_disk_full_after_bytes: ?u64,
) !void {
    var src = std.Io.Dir.cwd().openFile(io, src_path, .{}) catch |err| return mapFsErr(err);
    defer src.close(io);

    var dst = std.Io.Dir.cwd().createFile(io, dst_path, .{ .truncate = true }) catch |err| return mapFsErr(err);
    var keep = false;
    defer {
        dst.close(io);
        if (!keep) std.Io.Dir.cwd().deleteFile(io, dst_path) catch {};
    }

    var rbuf: [32 * 1024]u8 = undefined;
    var reader = src.reader(io, &rbuf);
    var wbuf: [32 * 1024]u8 = undefined;
    var writer = dst.writerStreaming(io, &wbuf);
    var chunk: [16 * 1024]u8 = undefined;
    var written: u64 = 0;

    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch |err| {
            if (reader.err) |re| return mapFsErr(re);
            return mapFsErr(err);
        };
        if (n == 0) break;
        if (test_disk_full_after_bytes) |limit| {
            if (written + n > limit) return error.NoSpaceLeft;
        }
        writer.interface.writeAll(chunk[0..n]) catch |err| {
            if (writer.err) |we| return mapFsErr(we);
            return mapFsErr(err);
        };
        written += n;
    }
    writer.interface.flush() catch |err| {
        if (writer.err) |we| return mapFsErr(we);
        return mapFsErr(err);
    };
    if (fsync_file and builtin.os.tag != .windows) {
        if (posix_fs.fsync(dst.handle) != 0) {
            return switch (std.posix.errno(-1)) {
                .NOSPC, .DQUOT => error.NoSpaceLeft,
                else => error.InstallFailed,
            };
        }
    }
    keep = true;
}

/// Writes `content` to `dst_path` atomically (temp sibling + fsync + chmod + rename + dir fsync)
/// without ever panicking on ENOSPC.
fn writeFileAtomicSafe(
    allocator: std.mem.Allocator,
    io: std.Io,
    dst_path: []const u8,
    content: []const u8,
    executable: bool,
) !void {
    if (std.fs.path.dirname(dst_path)) |parent| {
        try ensureDirPath(io, parent);
    }
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.verde-new-{x}", .{ dst_path, std.mem.readInt(u32, &rnd, .little) });
    defer allocator.free(tmp_path);
    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch |err| return mapFsErr(err);
        var keep = false;
        defer {
            f.close(io);
            if (!keep) std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        var wbuf: [4096]u8 = undefined;
        var writer = f.writerStreaming(io, &wbuf);
        writer.interface.writeAll(content) catch |err| {
            if (writer.err) |we| return mapFsErr(we);
            return mapFsErr(err);
        };
        writer.interface.flush() catch |err| {
            if (writer.err) |we| return mapFsErr(we);
            return mapFsErr(err);
        };
        if (builtin.os.tag != .windows) {
            _ = posix_fs.fsync(f.handle);
        }
        keep = true;
    }
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    if (builtin.os.tag != .windows) {
        const tmp_z = try allocator.dupeSentinel(u8, tmp_path, 0);
        defer allocator.free(tmp_z);
        _ = std.c.chmod(tmp_z.ptr, if (executable) 0o755 else 0o644);
    }
    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), dst_path, io) catch |err| return mapFsErr(err);
    if (std.fs.path.dirname(dst_path)) |parent| fsyncDir(allocator, parent);
}

/// Exchanges two paths in a single kernel syscall where the OS supports it:
/// - macOS: `renamex_np(a, b, RENAME_SWAP)`
/// - Linux: `renameat2(AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE)`
/// Falls back to a two-step sibling swap only when the filesystem reports `ENOSYS`/`EINVAL`/`ENOTSUP`.
pub fn atomicExchangePaths(allocator: std.mem.Allocator, path_a: []const u8, path_b: []const u8) !void {
    if (builtin.os.tag == .windows) return error.UnsupportedOperatingSystem;
    const a_z = try allocator.dupeSentinel(u8, path_a, 0);
    defer allocator.free(a_z);
    const b_z = try allocator.dupeSentinel(u8, path_b, 0);
    defer allocator.free(b_z);

    if (builtin.os.tag == .macos) {
        const rc = posix_fs.renamex_np(a_z.ptr, b_z.ptr, posix_fs.RENAME_SWAP);
        if (rc == 0) return;
        const err = std.posix.errno(rc);
        if (err == .ACCES or err == .PERM or err == .ROFS) return error.PermissionDenied;
        if (err != .OPNOTSUPP and err != .INVAL and err != .NOSYS) return error.InstallFailed;
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.syscall5(
            .renameat2,
            @bitCast(@as(isize, linux.AT.FDCWD)),
            @intFromPtr(a_z.ptr),
            @bitCast(@as(isize, linux.AT.FDCWD)),
            @intFromPtr(b_z.ptr),
            posix_fs.RENAME_EXCHANGE,
        );
        const err = linux.errno(rc);
        if (err == .SUCCESS) return;
        if (err == .ACCES or err == .PERM or err == .ROFS) return error.PermissionDenied;
        if (err != .NOSYS and err != .INVAL and err != .OPNOTSUPP) return error.InstallFailed;
    }

    // Fallback for filesystems without atomic exchange (e.g., unusual FUSE mounts).
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const tmp = try std.fmt.allocPrint(allocator, "{s}.verde-swap-tmp", .{path_b});
    defer allocator.free(tmp);
    std.Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try std.Io.Dir.rename(std.Io.Dir.cwd(), path_b, std.Io.Dir.cwd(), tmp, io);
    std.Io.Dir.rename(std.Io.Dir.cwd(), path_a, std.Io.Dir.cwd(), path_b, io) catch |err| {
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path_b, io) catch {};
        return err;
    };
    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path_a, io) catch {};
}

fn executeSelfUpdate(self: *SelfUpdate, allocator: std.mem.Allocator, req: UpdateRequest) !void {
    if (!isSelfUpdateEnabledForOs(builtin.os.tag)) {
        return error.UnsupportedOperatingSystem;
    }

    // 0. Refuse any download asset filename containing a path separator or traversal.
    try validateAssetFileName(req.asset_name);

    // 1. Strict forward-only version guard before touching network or disk.
    if (!isStrictUpgrade(req.current_version, req.target_version)) {
        return error.DowngradeRejected;
    }

    // 1b. Never overwrite installations Verde didn't make itself (package manager,
    // npm, Homebrew, build folder, or ad-hoc copy without Verde's install stamp).
    if (req.install_root_override == null) {
        const ownership = probeCurrentInstall(allocator) catch return error.UnsupportedOperatingSystem;
        switch (ownership.eligibility) {
            .self_updatable => {},
            .read_only => return error.PermissionDenied,
            .package_managed, .build_folder, .unsupported, .unknown => return error.UnsupportedOperatingSystem,
        }
    }

    // 2. Resolve install root and verify writability + free space BEFORE downloading.
    const install_root = if (req.install_root_override) |override|
        try allocator.dupe(u8, override)
    else
        try detectInstallRootAlloc(allocator);
    defer allocator.free(install_root);

    if (!isDirWritable(allocator, install_root)) {
        return error.PermissionDenied;
    }

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const abs_root = try canonicalizePrefixAlloc(allocator, io, install_root);
    defer allocator.free(abs_root);

    // 3. Acquire cross-process lock inside the install root BEFORE checking free
    // space or touching any stage/backup/journal directory.
    const lock_name = if (builtin.os.tag == .macos) MACOS_LOCK_FILENAME else LOCK_FILENAME;
    const lock_path = try std.fs.path.join(allocator, &.{ abs_root, lock_name });
    defer allocator.free(lock_path);
    var lock = try UpdateLock.acquire(allocator, lock_path);
    defer lock.release();

    // 3b. Under the lock, finish or undo any interrupted previous Linux update
    // BEFORE deleting any stage or backup directory. If recovery fails, stop
    // immediately and keep journal, backup, and stage untouched.
    if (builtin.os.tag == .linux) {
        const rec = recoverPendingLinuxLocked(allocator, io, abs_root, req.test_copy_disk_full_after_bytes);
        if (rec.err) |rec_err| return rec_err;
        if (rec.outcome == .finished_forward) {
            if (readInstalledVersionFromDiskAlloc(allocator, io, abs_root)) |disk_ver| {
                defer allocator.free(disk_ver);
                if (versionsEqual(disk_ver, req.target_version)) {
                    const default_relaunch = try std.fs.path.join(allocator, &.{ abs_root, "bin", "verde" });
                    defer allocator.free(default_relaunch);
                    self.setRelaunchPath(req.relaunch_path_override orelse default_relaunch);
                    return;
                }
            }
        }
    }

    const min_free = req.test_min_free_bytes_override orelse MIN_UPDATE_FREE_BYTES;
    if (availableDiskBytes(allocator, abs_root)) |free_bytes| {
        if (free_bytes < min_free) return error.NoSpaceLeft;
    }

    // B4: While holding the lock, compare target against the ACTUAL installed
    // version on disk (never let an older open window overwrite a newer install).
    if (readInstalledVersionFromDiskAlloc(allocator, io, abs_root)) |disk_ver| {
        defer allocator.free(disk_ver);
        if (!isStrictUpgrade(disk_ver, req.target_version)) {
            return error.DowngradeRejected;
        }
    }

    if (self.isCancelled()) return error.Cancelled;

    // 4. Fetch SHA256SUMS.txt and resolve the expected digest for this asset.
    self.setPhase(.downloading);
    var sums_resp = try update_download.fetchText(allocator, req.checksums_url, .{
        .max_bytes = MAX_CHECKSUMS_BYTES,
        .cancel_flag = &self.cancel_requested,
        .allow_loopback_http = req.allow_loopback_http,
    });
    defer sums_resp.deinit(allocator);
    const expected_sha = try update_download.parseSha256Sums(sums_resp.body, req.asset_name);

    if (self.isCancelled()) return error.Cancelled;

    // 5. Stage temp workspace inside install_root (same filesystem for atomic exchange / NTFS move).
    // On Linux, resolve `share/verde` to its real path so a symlinked `~/.local/share`
    // or `~/.local/share/verde` always uses consistent canonical paths.
    const stage_parent = if (builtin.os.tag == .macos or builtin.os.tag == .windows)
        try allocator.dupe(u8, abs_root)
    else
        try resolveLinuxShareVerdeAlloc(allocator, io, abs_root, true);
    defer allocator.free(stage_parent);

    // Defense in depth: never delete `work_dir` while a transaction journal still exists.
    if (builtin.os.tag == .linux) {
        const tx_guard = try std.fs.path.join(allocator, &.{ stage_parent, TX_FILENAME });
        defer allocator.free(tx_guard);
        if (fileExists(io, tx_guard)) return error.InstallFailed;
    }

    const work_dir = try std.fs.path.join(allocator, &.{ stage_parent, STAGE_DIR_NAME });
    defer allocator.free(work_dir);
    if (isSymlinkPath(io, work_dir)) return error.InstallFailed;
    std.Io.Dir.cwd().deleteTree(io, work_dir) catch {};
    try ensureDirPath(io, work_dir);
    var keep_stage = false;
    defer if (!keep_stage) {
        if (!isSymlinkPath(io, work_dir)) std.Io.Dir.cwd().deleteTree(io, work_dir) catch {};
    };

    const archive_path = try std.fs.path.join(allocator, &.{ work_dir, req.asset_name });
    defer allocator.free(archive_path);

    const progress_cb: update_download.ProgressCallback = .{
        .ctx = self,
        .on_progress = struct {
            fn cb(ctx: ?*anyopaque, done: u64, total: ?u64) void {
                const su: *SelfUpdate = @ptrCast(@alignCast(ctx.?));
                su.setProgress(done, total);
            }
        }.cb,
    };

    // 6. Download archive and verify SHA-256 BEFORE unpacking.
    var dl = try update_download.downloadVerifiedToFile(allocator, req.asset_url, archive_path, .{ .sha256 = expected_sha }, .{
        .max_bytes = MAX_UPDATE_ARCHIVE_BYTES,
        .timeout_ms = UPDATE_TIMEOUT_MS,
        .cancel_flag = &self.cancel_requested,
        .allow_loopback_http = req.allow_loopback_http,
        .progress = progress_cb,
        .test_disk_full_after_bytes = req.test_disk_full_after_bytes,
    });
    dl.deinit(allocator);

    if (self.isCancelled()) return error.Cancelled;
    self.setPhase(.staging);

    const extract_dir = try std.fs.path.join(allocator, &.{ work_dir, "unpacked" });
    defer allocator.free(extract_dir);

    if (builtin.os.tag == .macos) {
        try update_download.extractZipSafe(allocator, archive_path, extract_dir, .{
            .max_total_bytes = MAX_UPDATE_EXTRACTED_BYTES,
            .cancel_flag = &self.cancel_requested,
        });
        std.Io.Dir.cwd().deleteFile(io, archive_path) catch {};
        if (self.isCancelled()) return error.Cancelled;

        try executeMacosExchange(self, allocator, io, abs_root, extract_dir, req, .{});
    } else if (builtin.os.tag == .windows) {
        // Load, verify, and unpack completely while Verde is open; the small
        // PowerShell helper only performs the folder swap after Verde exits.
        try update_download.extractZipSafe(allocator, archive_path, extract_dir, .{
            .max_total_bytes = MAX_UPDATE_EXTRACTED_BYTES,
            .cancel_flag = &self.cancel_requested,
        });
        std.Io.Dir.cwd().deleteFile(io, archive_path) catch {};
        if (self.isCancelled()) return error.Cancelled;

        self.setPhase(.verifying);
        const staged_pkg = try validateWindowsStageAlloc(allocator, io, extract_dir, req.current_version, req.target_version);
        defer allocator.free(staged_pkg);
        if (self.isCancelled()) return error.Cancelled;

        const script_path = try std.fs.path.join(allocator, &.{ work_dir, "swap.ps1" });
        defer allocator.free(script_path);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = WINDOWS_SWAP_SCRIPT }) catch |err| return mapFsErr(err);

        const error_file = windowsLastErrorFilePathAlloc(allocator) catch try std.fs.path.join(allocator, &.{ abs_root, WINDOWS_LAST_ERROR_FILENAME });
        defer allocator.free(error_file);
        // Clear any stale error from a prior run before arming the swap.
        std.Io.Dir.cwd().deleteFile(io, error_file) catch {};

        self.setWindowsSwapPlan(script_path, abs_root, staged_pkg, error_file);
        const default_relaunch = try std.fs.path.join(allocator, &.{ abs_root, "app", "Verde.exe" });
        defer allocator.free(default_relaunch);
        self.setRelaunchPath(req.relaunch_path_override orelse default_relaunch);
        keep_stage = true;
    } else {
        try update_download.extractTarGzSafe(allocator, archive_path, extract_dir, .{
            .max_total_bytes = MAX_UPDATE_EXTRACTED_BYTES,
            .cancel_flag = &self.cancel_requested,
        });
        std.Io.Dir.cwd().deleteFile(io, archive_path) catch {};
        if (self.isCancelled()) return error.Cancelled;

        const stopped_mid_tx = try executeLinuxExchange(self, allocator, io, abs_root, stage_parent, work_dir, extract_dir, req, &keep_stage);
        if (stopped_mid_tx) {
            keep_stage = true;
            return error.InterruptedForTest;
        }
    }
}

/// Validates an extracted Windows release archive and returns its package root.
/// Verifies `app/Verde.exe`, `bin/verde.exe`, `bin/verde-daemon.exe`, and that
/// `share/verde/VERSION` matches `target_version` and is strictly newer than `current_version`.
pub fn validateWindowsStageAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    extract_dir: []const u8,
    current_version: []const u8,
    target_version: []const u8,
) ![]u8 {
    const pkg_dir = try findWindowsPackageDirAlloc(allocator, io, extract_dir);
    errdefer allocator.free(pkg_dir);

    for ([_][]const u8{ "app/Verde.exe", "bin/verde.exe", "bin/verde-daemon.exe" }) |rel| {
        const p = try std.fs.path.join(allocator, &.{ pkg_dir, rel });
        defer allocator.free(p);
        if (!nonEmptyFileExists(io, p)) return error.InstallFailed;
    }

    const ver_path = try std.fs.path.join(allocator, &.{ pkg_dir, "share", "verde", "VERSION" });
    defer allocator.free(ver_path);
    const ver_raw = std.Io.Dir.cwd().readFileAlloc(io, ver_path, allocator, .limited(256)) catch return error.InstallFailed;
    defer allocator.free(ver_raw);
    const staged_ver = std.mem.trim(u8, ver_raw, &std.ascii.whitespace);
    if (!versionsEqual(staged_ver, target_version) or !isStrictUpgrade(current_version, staged_ver)) {
        return error.DowngradeRejected;
    }
    return pkg_dir;
}

fn findWindowsPackageDirAlloc(allocator: std.mem.Allocator, io: std.Io, extract_dir: []const u8) ![]u8 {
    const direct_exe = try std.fs.path.join(allocator, &.{ extract_dir, "app", "Verde.exe" });
    defer allocator.free(direct_exe);
    if (fileExists(io, direct_exe)) return allocator.dupe(u8, extract_dir);

    var dir = try std.Io.Dir.cwd().openDir(io, extract_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const candidate = try std.fs.path.join(allocator, &.{ extract_dir, entry.name });
        errdefer allocator.free(candidate);
        const exe = try std.fs.path.join(allocator, &.{ candidate, "app", "Verde.exe" });
        defer allocator.free(exe);
        if (fileExists(io, exe)) return candidate;
        allocator.free(candidate);
    }
    return error.InstallFailed;
}

pub fn windowsLastErrorFilePathAlloc(allocator: std.mem.Allocator) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, WINDOWS_LAST_ERROR_FILENAME });
}

/// Reads and deletes any saved Windows swap failure message written before the
/// previous relaunch. Returns `null` when no saved error exists.
pub fn consumeSavedUpdateErrorAlloc(allocator: std.mem.Allocator, path_override: ?[]const u8) ?[]u8 {
    if (path_override == null and builtin.os.tag == .windows and !ENABLE_WINDOWS_SELF_UPDATE) {
        return null;
    }
    const path = if (path_override) |p|
        allocator.dupe(u8, p) catch return null
    else
        windowsLastErrorFilePathAlloc(allocator) catch return null;
    defer allocator.free(path);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096)) catch return null;
    defer allocator.free(raw);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    // Strip UTF-8 BOM (PowerShell 5.1 Set-Content -Encoding UTF8 writes one) and whitespace.
    const no_bom = if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) raw[3..] else raw;
    const trimmed = std.mem.trim(u8, no_bom, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

/// Best-effort cleanup of leftover `.verde-old-*` backup folders and stale
/// `.verde-update-stage` on Windows startup once the previous daemon has exited.
pub fn cleanupStaleWindowsUpdateDirs(allocator: std.mem.Allocator, io: std.Io, install_root: []const u8) usize {
    var dir = std.Io.Dir.cwd().openDir(io, install_root, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var removed: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const is_old = std.mem.startsWith(u8, entry.name, WINDOWS_OLD_PREFIX);
        const is_stage = std.mem.eql(u8, entry.name, STAGE_DIR_NAME);
        if (!is_old and !is_stage) continue;
        const full = std.fs.path.join(allocator, &.{ install_root, entry.name }) catch continue;
        defer allocator.free(full);
        if (std.Io.Dir.cwd().deleteTree(io, full)) |_| {
            removed += 1;
        } else |_| {}
    }
    return removed;
}

/// Spawns the small Windows PowerShell swap helper right before Verde exits.
pub fn spawnWindowsSwapHelper(allocator: std.mem.Allocator, plan: WindowsSwapPlan) !void {
    if (builtin.os.tag != .windows or !ENABLE_WINDOWS_SELF_UPDATE) return error.UnsupportedOperatingSystem;
    var pid_buf: [32]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{platform_runtime.processId()});
    try spawnDetached(allocator, &.{
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-WindowStyle",
        "Hidden",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        plan.script_path,
        "-WaitPid",
        pid_str,
        "-InstallRoot",
        plan.install_root,
        "-StagedRoot",
        plan.staged_pkg_dir,
        "-ErrorFile",
        plan.error_file,
    });
}

const MacosSwapHooks = struct {
    ctx: ?*anyopaque = null,
    on_event: ?*const fn (ctx: ?*anyopaque, event: Event) anyerror!void = null,

    const Event = enum {
        sync_staged_file,
        sync_staged_dir,
        sync_parent_pre_swap,
        exchange,
        sync_parent_post_swap,
        delete_old,
    };

    fn emit(self: MacosSwapHooks, event: Event) !void {
        if (self.on_event) |cb| try cb(self.ctx, event);
    }
};

fn swapMacosAppBundle(
    allocator: std.mem.Allocator,
    io: std.Io,
    app_dir: []const u8,
    sibling_new: []const u8,
    live_app: []const u8,
    exchanged: *bool,
    hooks: MacosSwapHooks,
) !void {
    // U1: Flush every file and folder of the staged new app and its parent dir
    // to disk BEFORE swapping, so a power cut cannot leave zeroed/missing files
    // in the new `Verde.app`.
    try fsyncTreeStrict(allocator, io, sibling_new, hooks);
    try fsyncDirStrict(allocator, app_dir);
    try hooks.emit(.sync_parent_pre_swap);

    try hooks.emit(.exchange);
    try atomicExchangePaths(allocator, sibling_new, live_app);
    exchanged.* = true;

    // Flush the swapped directory entry to disk BEFORE removing the old app;
    // if syncing fails, leave the old app backup in place rather than deleting it.
    try fsyncDirStrict(allocator, app_dir);
    try hooks.emit(.sync_parent_post_swap);

    // `sibling_new` now holds the complete old app; clean it up only after
    // both the new app tree and the swap itself are durable on disk.
    try hooks.emit(.delete_old);
    std.Io.Dir.cwd().deleteTree(io, sibling_new) catch {};
}

fn executeMacosExchange(
    self: *SelfUpdate,
    allocator: std.mem.Allocator,
    io: std.Io,
    app_dir: []const u8,
    extract_dir: []const u8,
    req: UpdateRequest,
    hooks: MacosSwapHooks,
) !void {
    const extracted_app = try findMacosAppBundleAlloc(allocator, io, extract_dir);
    defer allocator.free(extracted_app);

    // Verify staged app's Info.plist version matches target_version and is strictly newer.
    self.setPhase(.verifying);
    const plist_path = try std.fs.path.join(allocator, &.{ extracted_app, "Contents", "Info.plist" });
    defer allocator.free(plist_path);
    const plist_bytes = std.Io.Dir.cwd().readFileAlloc(io, plist_path, allocator, .limited(128 * 1024)) catch return error.InstallFailed;
    defer allocator.free(plist_bytes);
    const staged_version = parseInfoPlistVersion(plist_bytes) orelse return error.InstallFailed;
    if (!versionsEqual(staged_version, req.target_version) or !isStrictUpgrade(req.current_version, staged_version)) {
        return error.DowngradeRejected;
    }

    const live_app = try std.fs.path.join(allocator, &.{ app_dir, "Verde.app" });
    defer allocator.free(live_app);

    if (!req.skip_codesign_check) {
        try verifyMacosAppSignature(allocator, live_app, extracted_app);
    }

    if (self.isCancelled()) return error.Cancelled;

    // Move staged app to sibling `.Verde.app.new` inside `app_dir` (same volume).
    const sibling_new = try std.fs.path.join(allocator, &.{ app_dir, ".Verde.app.new" });
    defer allocator.free(sibling_new);
    std.Io.Dir.cwd().deleteTree(io, sibling_new) catch {};
    try std.Io.Dir.rename(std.Io.Dir.cwd(), extracted_app, std.Io.Dir.cwd(), sibling_new, io);
    var exchanged = false;
    errdefer if (!exchanged) std.Io.Dir.cwd().deleteTree(io, sibling_new) catch {};

    // B4: Re-check on-disk app version right before RENAME_SWAP (lock held).
    if (readInstalledVersionFromDiskAlloc(allocator, io, app_dir)) |disk_ver| {
        defer allocator.free(disk_ver);
        if (!isStrictUpgrade(disk_ver, staged_version)) {
            return error.DowngradeRejected;
        }
    }

    // Point of no return: Cancel disappears; single-syscall RENAME_SWAP.
    self.setPhase(.exchanging);
    try swapMacosAppBundle(allocator, io, app_dir, sibling_new, live_app, &exchanged, hooks);

    // Refresh `~/.local/bin/verde` symlink if it exists or home is writable (best-effort).
    refreshMacosCliSymlinkBestEffort(allocator, io, live_app);

    const relaunch = req.relaunch_path_override orelse live_app;
    self.setRelaunchPath(relaunch);
}

const FileDigest = struct {
    rel: []const u8,
    size: u64,
    sha256: []const u8,
};

const OwnedFileDigest = struct {
    rel: []u8,
    size: u64,
    sha256: [64]u8,

    fn deinit(self: *OwnedFileDigest, allocator: std.mem.Allocator) void {
        allocator.free(self.rel);
    }
};

const LinuxTx = struct {
    schema_version: u32 = 2,
    old_version: []const u8,
    new_version: []const u8,
    stage_pkg_dir: []const u8,
    backup_dir: []const u8,
    stage_pkg_name: ?[]const u8 = null,
    stage_files: []const FileDigest = &.{},
    backup_files: []const FileDigest = &.{},
    /// Program files newly added by this release (not present before the swap);
    /// rollback removes them so undoing leaves no orphaned files.
    added_files: []const []const u8 = &.{},
};

const LINUX_ALL_TRACKED_FILES = [_][]const u8{
    "share/verde/provider_bridge.mjs",
    "share/verde/VERSION",
    "bin/libfff_c.so",
    "bin/verde-browser-linux",
    "bin/verde-web",
    "bin/verde-server",
    "bin/verde-daemon",
    "bin/verde-gui",
    "bin/verde",
    "bin/verde-launch",
    "share/pixmaps/verde.png",
    "share/icons/hicolor/256x256/apps/verde.png",
    "share/applications/verde.desktop",
    "share/applications/verde-url-handler.desktop",
};

/// Returns true only for safe relative file paths under the program folders
/// that Verde's Linux installer populates (`bin/`, `lib/`, `share/verde/`,
/// `share/applications/`, `share/pixmaps/`, `share/icons/`), excluding user
/// data (`share/verde/Native/...`) and dot-hidden updater state directly under
/// `share/verde/`.
fn isAllowedPackageProgramRelPath(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, rel, 0) != null or std.mem.indexOfScalar(u8, rel, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    if (std.mem.startsWith(u8, rel, "bin/") and rel.len > 4) return true;
    if (std.mem.startsWith(u8, rel, "lib/") and rel.len > 4) return true;
    if (std.mem.startsWith(u8, rel, "share/applications/") and rel.len > 19) return true;
    if (std.mem.startsWith(u8, rel, "share/pixmaps/") and rel.len > 14) return true;
    if (std.mem.startsWith(u8, rel, "share/icons/") and rel.len > 12) return true;
    if (std.mem.startsWith(u8, rel, "share/verde/") and rel.len > 12) {
        const sub = rel[12..];
        if (sub[0] == '.') return false;
        if (std.mem.eql(u8, sub, "Native") or std.mem.startsWith(u8, sub, "Native/")) return false;
        return true;
    }
    return false;
}

fn isSharedLibraryRelPath(rel: []const u8) bool {
    if (std.mem.startsWith(u8, rel, "lib/")) return true;
    if (std.mem.startsWith(u8, rel, "bin/")) {
        const base = std.fs.path.basename(rel);
        return std.mem.endsWith(u8, base, ".so") or std.mem.indexOf(u8, base, ".so.") != null;
    }
    return false;
}

fn isFileExecutable(io: std.Io, path: []const u8) bool {
    if (builtin.os.tag == .windows) return false;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return (st.permissions.toMode() & 0o111) != 0;
}

/// Validates a staged Linux package directory before swapping: refuses symlinks
/// anywhere under its program folders (`bin`, `lib`, `share`), refuses 0-byte
/// binaries/libraries under `bin/` or `lib/`, and refuses files outside the
/// allowed program folders under `share/`.
fn validateLinuxPackageTreeRecursive(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg_dir: []const u8,
    rel_prefix: []const u8,
) !void {
    const dir_path = if (rel_prefix.len == 0)
        try allocator.dupe(u8, pkg_dir)
    else
        try std.fs.path.join(allocator, &.{ pkg_dir, rel_prefix });
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| return mapFsErr(err);
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const rel = if (rel_prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, entry.name });
        defer allocator.free(rel);

        // Top-level installer metadata files (install-local.sh, README.md) are not installed.
        if (rel_prefix.len == 0 and entry.kind == .file) continue;

        switch (entry.kind) {
            .sym_link => return error.InstallFailed,
            .directory => {
                if (rel_prefix.len == 0 and
                    !std.mem.eql(u8, entry.name, "bin") and
                    !std.mem.eql(u8, entry.name, "lib") and
                    !std.mem.eql(u8, entry.name, "share"))
                {
                    return error.InstallFailed;
                }
                try validateLinuxPackageTreeRecursive(allocator, io, pkg_dir, rel);
            },
            .file => {
                if (!isAllowedPackageProgramRelPath(rel)) return error.InstallFailed;
                if (std.mem.startsWith(u8, rel, "bin/") or std.mem.startsWith(u8, rel, "lib/")) {
                    const full = try std.fs.path.join(allocator, &.{ pkg_dir, rel });
                    defer allocator.free(full);
                    if (!nonEmptyFileExists(io, full)) return error.InstallFailed;
                }
            },
            else => return error.InstallFailed,
        }
    }
}

fn collectAllowedProgramFilesAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    const Helper = struct {
        fn walk(alloc: std.mem.Allocator, walk_io: std.Io, base: []const u8, rel_prefix: []const u8, list: *std.ArrayList([]u8)) !void {
            const dp = if (rel_prefix.len == 0)
                try alloc.dupe(u8, base)
            else
                try std.fs.path.join(alloc, &.{ base, rel_prefix });
            defer alloc.free(dp);
            var d = std.Io.Dir.cwd().openDir(walk_io, dp, .{ .iterate = true, .follow_symlinks = false }) catch return;
            defer d.close(walk_io);
            var it = d.iterate();
            while (try it.next(walk_io)) |entry| {
                const rel = if (rel_prefix.len == 0)
                    try alloc.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel_prefix, entry.name });
                errdefer alloc.free(rel);
                switch (entry.kind) {
                    .directory => {
                        defer alloc.free(rel);
                        if (rel_prefix.len == 0 and
                            !std.mem.eql(u8, entry.name, "bin") and
                            !std.mem.eql(u8, entry.name, "lib") and
                            !std.mem.eql(u8, entry.name, "share"))
                        {
                            continue;
                        }
                        try walk(alloc, walk_io, base, rel, list);
                    },
                    .file => {
                        if (isAllowedPackageProgramRelPath(rel)) {
                            try list.append(alloc, rel);
                        } else {
                            alloc.free(rel);
                        }
                    },
                    else => alloc.free(rel),
                }
            }
        }
    };
    try Helper.walk(allocator, io, root_dir, "", &out);
    std.mem.sort([]u8, out.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return out;
}

fn freeStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit(allocator);
}

/// Removes files newly introduced by an interrupted update during rollback.
/// Validates every path against `isAllowedPackageProgramRelPath` and never
/// follows or removes symlinks.
fn removeAddedFilesOnRollback(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_prefix: []const u8,
    added_files: []const []const u8,
) void {
    for (added_files) |rel| {
        if (!isAllowedPackageProgramRelPath(rel)) continue;
        if (std.mem.startsWith(u8, rel, "share/verde/web/")) continue;
        const dst = std.fs.path.join(allocator, &.{ abs_prefix, rel }) catch continue;
        defer allocator.free(dst);
        if (isSymlinkPath(io, dst)) continue;
        std.Io.Dir.cwd().deleteFile(io, dst) catch {};
        if (std.fs.path.dirname(dst)) |parent| {
            fsyncDir(allocator, parent);
            // Best-effort remove newly created empty subdirectory (e.g. `lib/`).
            if (std.mem.startsWith(u8, rel, "lib/")) {
                std.Io.Dir.cwd().deleteDir(io, parent) catch {};
            }
        }
    }
}

/// Returns true only when `req.stop_after_exchange_step` intentionally halted
/// mid-exchange to test power-cut resilience.
fn executeLinuxExchange(
    self: *SelfUpdate,
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_prefix: []const u8,
    real_share_verde: []const u8,
    work_dir: []const u8,
    extract_dir: []const u8,
    req: UpdateRequest,
    keep_stage: *bool,
) !bool {
    const pkg_dir_raw = try findLinuxPackageDirAlloc(allocator, io, extract_dir);
    defer allocator.free(pkg_dir_raw);
    const pkg_dir = try canonicalizePrefixAlloc(allocator, io, pkg_dir_raw);
    defer allocator.free(pkg_dir);

    // Verify extracted VERSION matches target_version and is strictly newer than
    // BOTH the caller's version AND the live version currently on disk (B4).
    self.setPhase(.verifying);
    const staged_ver_path = try std.fs.path.join(allocator, &.{ pkg_dir, "share", "verde", "VERSION" });
    defer allocator.free(staged_ver_path);
    const staged_ver_raw = std.Io.Dir.cwd().readFileAlloc(io, staged_ver_path, allocator, .limited(256)) catch return error.InstallFailed;
    defer allocator.free(staged_ver_raw);
    const staged_ver = std.mem.trim(u8, staged_ver_raw, &std.ascii.whitespace);
    if (!versionsEqual(staged_ver, req.target_version) or !isStrictUpgrade(req.current_version, staged_ver)) {
        return error.DowngradeRejected;
    }

    const disk_old_version = readInstalledVersionFromDiskAlloc(allocator, io, abs_prefix);
    defer if (disk_old_version) |v| allocator.free(v);
    if (disk_old_version) |dv| {
        if (!isStrictUpgrade(dv, staged_ver)) return error.DowngradeRejected;
    }

    // Verify required binaries exist AND validate every file/folder in the package
    // (refusing symlinks, escaping/disallowed paths, and 0-byte binaries/libraries).
    for ([_][]const u8{ "bin/verde", "bin/verde-gui" }) |rel| {
        const p = try std.fs.path.join(allocator, &.{ pkg_dir, rel });
        defer allocator.free(p);
        if (!nonEmptyFileExists(io, p)) return error.InstallFailed;
    }
    try validateLinuxPackageTreeRecursive(allocator, io, pkg_dir, "");

    if (self.isCancelled()) return error.Cancelled;

    // B2: Flush every staged file and directory to disk BEFORE recording the journal,
    // and collect exact per-file size + SHA-256 digests.
    var stage_manifest = try fsyncAndDigestTreeAlloc(allocator, io, pkg_dir);
    defer freeOwnedManifest(allocator, &stage_manifest);

    // Prepare complete backup of existing live files (including any file present in
    // the new package that already exists in `abs_prefix`), and record files newly
    // introduced by this release so rollback removes them cleanly.
    const tx_path = try std.fs.path.join(allocator, &.{ real_share_verde, TX_FILENAME });
    defer allocator.free(tx_path);
    // Defense in depth: never replace an existing backup while a journal is present.
    if (fileExists(io, tx_path)) {
        keep_stage.* = true;
        return error.InstallFailed;
    }

    const backup_dir = try std.fs.path.join(allocator, &.{ real_share_verde, BACKUP_DIR_NAME });
    defer allocator.free(backup_dir);
    if (isSymlinkPath(io, backup_dir)) return error.InstallFailed;
    std.Io.Dir.cwd().deleteTree(io, backup_dir) catch {};
    try ensureDirPath(io, backup_dir);
    var tx_written = false;
    errdefer if (!tx_written and !isSymlinkPath(io, backup_dir)) {
        std.Io.Dir.cwd().deleteTree(io, backup_dir) catch {};
    };

    var stage_program_files = try collectAllowedProgramFilesAlloc(allocator, io, pkg_dir);
    defer freeStringList(allocator, &stage_program_files);

    var added_files: std.ArrayList([]const u8) = .empty;
    defer added_files.deinit(allocator);
    for (stage_program_files.items) |rel| {
        if (std.mem.startsWith(u8, rel, "share/verde/web/")) continue;
        const live_p = try std.fs.path.join(allocator, &.{ abs_prefix, rel });
        defer allocator.free(live_p);
        if (!fileExists(io, live_p)) {
            try added_files.append(allocator, rel);
        }
    }

    try snapshotLiveLinuxFiles(allocator, io, abs_prefix, backup_dir, stage_program_files.items, req.test_copy_disk_full_after_bytes);
    var backup_manifest = try fsyncAndDigestTreeAlloc(allocator, io, backup_dir);
    defer freeOwnedManifest(allocator, &backup_manifest);

    if (self.isCancelled()) return error.Cancelled;

    var stage_wire: std.ArrayList(FileDigest) = .empty;
    defer stage_wire.deinit(allocator);
    for (stage_manifest.items) |*item| {
        try stage_wire.append(allocator, .{ .rel = item.rel, .size = item.size, .sha256 = &item.sha256 });
    }
    var backup_wire: std.ArrayList(FileDigest) = .empty;
    defer backup_wire.deinit(allocator);
    for (backup_manifest.items) |*item| {
        try backup_wire.append(allocator, .{ .rel = item.rel, .size = item.size, .sha256 = &item.sha256 });
    }

    const stage_unpacked_dir = try std.fs.path.join(allocator, &.{ real_share_verde, STAGE_DIR_NAME, "unpacked" });
    defer allocator.free(stage_unpacked_dir);
    const stage_pkg_name: ?[]const u8 = if (pkg_dir.len > stage_unpacked_dir.len + 1 and
        std.mem.startsWith(u8, pkg_dir, stage_unpacked_dir) and
        pkg_dir[stage_unpacked_dir.len] == '/')
        pkg_dir[stage_unpacked_dir.len + 1 ..]
    else
        null;

    // Write transaction journal atomically (with fsync of file + parent dir) before `.exchanging`.
    const tx: LinuxTx = .{
        .schema_version = 2,
        .old_version = disk_old_version orelse req.current_version,
        .new_version = req.target_version,
        .stage_pkg_dir = pkg_dir,
        .backup_dir = backup_dir,
        .stage_pkg_name = stage_pkg_name,
        .stage_files = stage_wire.items,
        .backup_files = backup_wire.items,
        .added_files = added_files.items,
    };
    try writeTxFileAtomic(allocator, io, tx_path, tx);
    tx_written = true;

    // Point of no return: Cancel disappears!
    self.setPhase(.exchanging);

    const stopped = applyLinuxSwapSteps(allocator, io, abs_prefix, pkg_dir, req.stop_after_exchange_step, req.test_copy_disk_full_after_bytes, req.test_fail_swap_after_step) catch |err| {
        // U5: Attempt immediate rollback from verified backup_dir so old Verde stays runnable.
        // Only remove journal, backup, and stage if rollback completely succeeds; on ANY
        // rollback failure keep all three so startup recovery can recover cleanly later.
        var rolled_back = false;
        if (!req.test_fail_rollback and verifyManifestFiles(allocator, io, backup_dir, backup_wire.items)) {
            if (applyLinuxSwapSteps(allocator, io, abs_prefix, backup_dir, null, null, null)) |_| {
                removeAddedFilesOnRollback(allocator, io, abs_prefix, added_files.items);
                rolled_back = true;
            } else |_| {}
        }
        if (rolled_back) {
            std.Io.Dir.cwd().deleteFile(io, tx_path) catch {};
            fsyncDir(allocator, real_share_verde);
            if (!isSymlinkPath(io, backup_dir)) std.Io.Dir.cwd().deleteTree(io, backup_dir) catch {};
        } else {
            keep_stage.* = true;
        }
        return err;
    };
    if (stopped) {
        _ = work_dir;
        keep_stage.* = true;
        return true;
    }

    // Commit: remove transaction journal, flush its removal, then remove backup and stage.
    std.Io.Dir.cwd().deleteFile(io, tx_path) catch {};
    fsyncDir(allocator, real_share_verde);
    if (!isSymlinkPath(io, backup_dir)) std.Io.Dir.cwd().deleteTree(io, backup_dir) catch {};

    const default_relaunch = try std.fs.path.join(allocator, &.{ abs_prefix, "bin", "verde" });
    defer allocator.free(default_relaunch);
    self.setRelaunchPath(req.relaunch_path_override orelse default_relaunch);
    return false;
}

/// Quotes a value as one single-quoted POSIX shell word (matching `install-local.sh`).
pub fn shSingleQuoteAlloc(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Quotes one XDG Desktop Entry `Exec=` argument (matching `install-local.sh`'s `desktop_exec_arg`).
pub fn desktopExecArgAlloc(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (value) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\\\\\"),
            '"', '`', '$' => {
                try out.appendSlice(allocator, "\\\\");
                try out.append(allocator, c);
            },
            '%' => try out.appendSlice(allocator, "%%"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

fn canonicalizePrefixAlloc(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(io, prefix, &buf) catch return allocator.dupe(u8, prefix);
    return allocator.dupe(u8, buf[0..n]);
}

/// Installs `bin/verde-launch` with `script_dir` set to the full absolute `<prefix>/bin`
/// path (matching `install-local.sh`), so desktop launches work even when `<prefix>/bin`
/// is not on `PATH`.
fn installLinuxLauncherWithPrefix(
    allocator: std.mem.Allocator,
    io: std.Io,
    src_pkg_dir: []const u8,
    abs_prefix: []const u8,
) !void {
    const src = try std.fs.path.join(allocator, &.{ src_pkg_dir, "bin", "verde-launch" });
    defer allocator.free(src);
    if (!fileExists(io, src)) return;

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src, allocator, .limited(64 * 1024)) catch |err| return mapFsErr(err);
    defer allocator.free(raw);

    const bin_dir = try std.fs.path.join(allocator, &.{ abs_prefix, "bin" });
    defer allocator.free(bin_dir);
    const quoted_bin = try shSingleQuoteAlloc(allocator, bin_dir);
    defer allocator.free(quoted_bin);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var replaced = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        if (!replaced and std.mem.startsWith(u8, line, "script_dir=")) {
            try out.appendSlice(allocator, "script_dir=");
            try out.appendSlice(allocator, quoted_bin);
            replaced = true;
        } else {
            try out.appendSlice(allocator, line);
        }
    }
    const dst = try std.fs.path.join(allocator, &.{ abs_prefix, "bin", "verde-launch" });
    defer allocator.free(dst);
    try writeFileAtomicSafe(allocator, io, dst, out.items, true);
}

/// Installs a `.desktop` file replacing its `Exec=` line with the full escaped
/// prefix path (B5: matches `install-local.sh`, works when `<prefix>/bin` is not in PATH).
fn installLinuxDesktopEntryWithPrefix(
    allocator: std.mem.Allocator,
    io: std.Io,
    src_pkg_dir: []const u8,
    abs_prefix: []const u8,
    rel_desktop: []const u8,
    exec_bin_name: []const u8,
    exec_suffix: []const u8,
) !void {
    const src = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel_desktop });
    defer allocator.free(src);
    if (!fileExists(io, src)) return;

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src, allocator, .limited(64 * 1024)) catch |err| return mapFsErr(err);
    defer allocator.free(raw);

    const bin_path = try std.fs.path.join(allocator, &.{ abs_prefix, "bin", exec_bin_name });
    defer allocator.free(bin_path);
    const exec_arg = try desktopExecArgAlloc(allocator, bin_path);
    defer allocator.free(exec_arg);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var replaced = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        if (!replaced and std.mem.startsWith(u8, line, "Exec=")) {
            try out.appendSlice(allocator, "Exec=");
            try out.appendSlice(allocator, exec_arg);
            try out.appendSlice(allocator, exec_suffix);
            replaced = true;
        } else {
            try out.appendSlice(allocator, line);
        }
    }
    const dst = try std.fs.path.join(allocator, &.{ abs_prefix, rel_desktop });
    defer allocator.free(dst);
    try writeFileAtomicSafe(allocator, io, dst, out.items, false);
}

/// Applies the staged Linux package into `prefix` in a power-cut-safe order
/// (assets & libraries first, auxiliary binaries next, `verde-gui`, then public
/// launcher `verde`, and `VERSION` last). Every file replacement uses `copyFileSafe`
/// + `fsync` + atomic `rename`; `share/verde/web` uses `renameat2(RENAME_EXCHANGE)`.
/// Returns true if halted early by `stop_after_step` (power-cut test hook).
fn applyLinuxSwapSteps(
    allocator: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    src_pkg_dir: []const u8,
    stop_after_step: ?usize,
    test_copy_disk_full_after_bytes: ?u64,
    test_fail_after_step: ?usize,
) !bool {
    if (stop_after_step) |s| if (s == 0) return true;
    if (test_fail_after_step) |s| if (s == 0) return error.PermissionDenied;

    const abs_prefix = try canonicalizePrefixAlloc(allocator, io, prefix);
    defer allocator.free(abs_prefix);

    var pkg_files = try collectAllowedProgramFilesAlloc(allocator, io, src_pkg_dir);
    defer freeStringList(allocator, &pkg_files);

    // Step 1: `share/verde/web` (single-syscall directory exchange) + every other
    // regular file under `share/verde/` except `share/verde/VERSION`.
    {
        const src_web = try std.fs.path.join(allocator, &.{ src_pkg_dir, "share", "verde", "web" });
        defer allocator.free(src_web);
        if (dirExists(io, src_web)) {
            const real_share_verde = try resolveLinuxShareVerdeAlloc(allocator, io, abs_prefix, true);
            defer allocator.free(real_share_verde);
            const dst_web = try std.fs.path.join(allocator, &.{ real_share_verde, "web" });
            defer allocator.free(dst_web);
            const staging_web = try std.fs.path.join(allocator, &.{ real_share_verde, ".web.verde-new" });
            defer allocator.free(staging_web);
            if (!isSymlinkPath(io, staging_web)) std.Io.Dir.cwd().deleteTree(io, staging_web) catch {};
            try copyDirRecursiveSafe(allocator, io, src_web, staging_web, true, test_copy_disk_full_after_bytes);
            if (dirExists(io, dst_web)) {
                try atomicExchangePaths(allocator, staging_web, dst_web);
                fsyncDir(allocator, real_share_verde);
                if (!isSymlinkPath(io, staging_web)) std.Io.Dir.cwd().deleteTree(io, staging_web) catch {};
            } else {
                try std.Io.Dir.rename(std.Io.Dir.cwd(), staging_web, std.Io.Dir.cwd(), dst_web, io);
                fsyncDir(allocator, real_share_verde);
            }
        }
        for (pkg_files.items) |rel| {
            if (!std.mem.startsWith(u8, rel, "share/verde/")) continue;
            if (std.mem.startsWith(u8, rel, "share/verde/web/")) continue;
            if (std.mem.eql(u8, rel, "share/verde/VERSION")) continue;
            const src_full = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel });
            defer allocator.free(src_full);
            try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, rel, isFileExecutable(io, src_full), test_copy_disk_full_after_bytes);
        }
    }
    if (stop_after_step) |s| if (s == 1) return true;
    if (test_fail_after_step) |s| if (s == 1) return error.PermissionDenied;

    // Step 2: shared libraries (`bin/*.so*`, `lib/...`) — keeps running inodes mapped.
    for (pkg_files.items) |rel| {
        if (!isSharedLibraryRelPath(rel)) continue;
        const src_full = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel });
        defer allocator.free(src_full);
        try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, rel, isFileExecutable(io, src_full), test_copy_disk_full_after_bytes);
    }
    if (stop_after_step) |s| if (s == 2) return true;
    if (test_fail_after_step) |s| if (s == 2) return error.PermissionDenied;

    // Step 3: auxiliary binaries and extra program files in `bin/` (everything
    // except shared libraries, `bin/verde`, `bin/verde-gui`, and `bin/verde-launch`).
    for (pkg_files.items) |rel| {
        if (!std.mem.startsWith(u8, rel, "bin/")) continue;
        if (isSharedLibraryRelPath(rel)) continue;
        if (std.mem.eql(u8, rel, "bin/verde") or
            std.mem.eql(u8, rel, "bin/verde-gui") or
            std.mem.eql(u8, rel, "bin/verde-launch")) continue;
        const src_full = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel });
        defer allocator.free(src_full);
        try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, rel, isFileExecutable(io, src_full), test_copy_disk_full_after_bytes);
    }
    if (stop_after_step) |s| if (s == 3) return true;
    if (test_fail_after_step) |s| if (s == 3) return error.PermissionDenied;

    // Step 4: GUI executable `bin/verde-gui`.
    try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, "bin/verde-gui", true, test_copy_disk_full_after_bytes);
    if (stop_after_step) |s| if (s == 4) return true;
    if (test_fail_after_step) |s| if (s == 4) return error.PermissionDenied;

    // Step 5: public launcher `bin/verde`, `bin/verde-launch` (full script_dir),
    // icons (`share/pixmaps/`, `share/icons/`), and `.desktop` entries preserving
    // full absolute Exec paths (B5).
    try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, "bin/verde", true, test_copy_disk_full_after_bytes);
    try installLinuxLauncherWithPrefix(allocator, io, src_pkg_dir, abs_prefix);
    for (pkg_files.items) |rel| {
        if (std.mem.startsWith(u8, rel, "share/pixmaps/") or std.mem.startsWith(u8, rel, "share/icons/")) {
            const src_full = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel });
            defer allocator.free(src_full);
            try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, rel, isFileExecutable(io, src_full), test_copy_disk_full_after_bytes);
        } else if (std.mem.startsWith(u8, rel, "share/applications/")) {
            if (std.mem.eql(u8, rel, "share/applications/verde.desktop")) {
                try installLinuxDesktopEntryWithPrefix(allocator, io, src_pkg_dir, abs_prefix, rel, "verde-launch", "");
            } else if (std.mem.eql(u8, rel, "share/applications/verde-url-handler.desktop")) {
                try installLinuxDesktopEntryWithPrefix(allocator, io, src_pkg_dir, abs_prefix, rel, "verde", " links open %u");
            } else {
                const src_full = try std.fs.path.join(allocator, &.{ src_pkg_dir, rel });
                defer allocator.free(src_full);
                try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, rel, isFileExecutable(io, src_full), test_copy_disk_full_after_bytes);
            }
        }
    }
    if (stop_after_step) |s| if (s == 5) return true;

    // Step 6: `share/verde/VERSION` marker written last.
    try atomicInstallFileIfPresent(allocator, io, src_pkg_dir, abs_prefix, "share/verde/VERSION", false, test_copy_disk_full_after_bytes);
    return false;
}

fn snapshotOneLiveFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    backup_dir: []const u8,
    rel: []const u8,
    test_copy_disk_full_after_bytes: ?u64,
) !void {
    const src = try std.fs.path.join(allocator, &.{ prefix, rel });
    defer allocator.free(src);
    if (!fileExists(io, src)) return;
    const dst = try std.fs.path.join(allocator, &.{ backup_dir, rel });
    defer allocator.free(dst);
    if (fileExists(io, dst)) return;
    if (std.fs.path.dirname(dst)) |parent| {
        try ensureDirPath(io, parent);
    }
    try copyFileSafe(io, src, dst, true, test_copy_disk_full_after_bytes);
    if (builtin.os.tag != .windows) {
        const dst_z = try allocator.dupeSentinel(u8, dst, 0);
        defer allocator.free(dst_z);
        _ = std.c.chmod(dst_z.ptr, if (isFileExecutable(io, src)) 0o755 else 0o644);
    }
}

fn snapshotLiveLinuxFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    backup_dir: []const u8,
    extra_program_files: []const []u8,
    test_copy_disk_full_after_bytes: ?u64,
) !void {
    for (LINUX_ALL_TRACKED_FILES) |rel| {
        try snapshotOneLiveFile(allocator, io, prefix, backup_dir, rel, test_copy_disk_full_after_bytes);
    }
    for (extra_program_files) |rel| {
        if (std.mem.startsWith(u8, rel, "share/verde/web/")) continue;
        try snapshotOneLiveFile(allocator, io, prefix, backup_dir, rel, test_copy_disk_full_after_bytes);
    }
    const live_web = try std.fs.path.join(allocator, &.{ prefix, "share", "verde", "web" });
    defer allocator.free(live_web);
    if (dirExists(io, live_web)) {
        const backup_web = try std.fs.path.join(allocator, &.{ backup_dir, "share", "verde", "web" });
        defer allocator.free(backup_web);
        try copyDirRecursiveSafe(allocator, io, live_web, backup_web, true, test_copy_disk_full_after_bytes);
    }
}

fn freeOwnedManifest(allocator: std.mem.Allocator, list: *std.ArrayList(OwnedFileDigest)) void {
    for (list.items) |*item| item.deinit(allocator);
    list.deinit(allocator);
}

fn fsyncAndDigestFile(io: std.Io, path: []const u8) !struct { size: u64, sha256: [64]u8 } {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return mapFsErr(err);
    defer file.close(io);
    if (builtin.os.tag != .windows) {
        _ = posix_fs.fsync(file.handle);
    }
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var rbuf: [32 * 1024]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    var chunk: [16 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch |err| {
            if (reader.err) |re| return mapFsErr(re);
            return mapFsErr(err);
        };
        if (n == 0) break;
        sha.update(chunk[0..n]);
        total += n;
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    return .{ .size = total, .sha256 = std.fmt.bytesToHex(digest, .lower) };
}

fn collectManifestRecursive(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    rel_prefix: []const u8,
    out: *std.ArrayList(OwnedFileDigest),
) !void {
    const dir_path = if (rel_prefix.len == 0)
        try allocator.dupe(u8, root_dir)
    else
        try std.fs.path.join(allocator, &.{ root_dir, rel_prefix });
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const rel = if (rel_prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, entry.name });
        errdefer allocator.free(rel);

        switch (entry.kind) {
            .directory => {
                defer allocator.free(rel);
                try collectManifestRecursive(allocator, io, root_dir, rel, out);
            },
            .file => {
                const full = try std.fs.path.join(allocator, &.{ root_dir, rel });
                defer allocator.free(full);
                const info = try fsyncAndDigestFile(io, full);
                try out.append(allocator, .{ .rel = rel, .size = info.size, .sha256 = info.sha256 });
            },
            else => allocator.free(rel),
        }
    }
    fsyncDir(allocator, dir_path);
}

fn fsyncAndDigestTreeAlloc(allocator: std.mem.Allocator, io: std.Io, root_dir: []const u8) !std.ArrayList(OwnedFileDigest) {
    var out: std.ArrayList(OwnedFileDigest) = .empty;
    errdefer freeOwnedManifest(allocator, &out);
    try collectManifestRecursive(allocator, io, root_dir, "", &out);
    return out;
}

/// Verifies every file listed in `manifest` exists under `root_dir` with exact
/// size and SHA-256 digest, and that required executables are non-empty.
fn verifyManifestFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    manifest: []const FileDigest,
) bool {
    if (!dirExists(io, root_dir) or manifest.len == 0) return false;
    var saw_verde = false;
    var saw_gui = false;
    for (manifest) |entry| {
        if (entry.rel.len == 0 or std.mem.indexOf(u8, entry.rel, "..") != null or entry.rel[0] == '/') return false;
        const full = std.fs.path.join(allocator, &.{ root_dir, entry.rel }) catch return false;
        defer allocator.free(full);
        const info = fsyncAndDigestFile(io, full) catch return false;
        if (info.size != entry.size) return false;
        if (!std.mem.eql(u8, &info.sha256, entry.sha256)) return false;
        if (std.mem.eql(u8, entry.rel, "bin/verde")) {
            if (info.size == 0) return false;
            saw_verde = true;
        } else if (std.mem.eql(u8, entry.rel, "bin/verde-gui")) {
            if (info.size == 0) return false;
            saw_gui = true;
        }
    }
    return saw_verde and saw_gui;
}

pub const RecoveryOutcome = enum {
    none,
    finished_forward,
    rolled_back,
    discarded_stale,
    abandoned_incomplete,
    invalid_journal,
    locked_busy,
};

fn ensureDirPath(io: std.Io, path: []const u8) !void {
    if (dirExists(io, path)) return;
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| return mapFsErr(err);
}

/// Resolves `<abs_root>/share/verde` to its canonical real path (following any
/// user-configured symlinks on `share` or `share/verde`, such as moving
/// `~/.local/share` onto another disk).
fn resolveLinuxShareVerdeAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_root: []const u8,
    create_if_missing: bool,
) ![]u8 {
    const share_verde = try std.fs.path.join(allocator, &.{ abs_root, "share", "verde" });
    defer allocator.free(share_verde);
    if (create_if_missing) {
        try ensureDirPath(io, share_verde);
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(io, share_verde, &buf) catch |err| return mapFsErr(err);
    return allocator.dupe(u8, buf[0..n]);
}

fn isSymlinkPath(io: std.Io, path: []const u8) bool {
    if (builtin.os.tag == .windows) return false;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(io, path, &link_buf)) |_| {
        return true;
    } else |_| {
        return false;
    }
}

fn pathHasDotDotSegment(path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return true;
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// Extracts the first SemVer token (`X.Y.Z[...]` optionally prefixed by `v`,
/// `verde-`, `gui-`, etc.) from CLI `--version` output.
fn extractSemverFromOutput(raw: []const u8) ?std.SemanticVersion {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (!std.ascii.isDigit(raw[i])) continue;
        if (i > 0 and std.ascii.isDigit(raw[i - 1])) continue;
        var end = i;
        while (end < raw.len and (std.ascii.isAlphanumeric(raw[end]) or raw[end] == '.' or raw[end] == '-' or raw[end] == '+')) : (end += 1) {}
        if (std.SemanticVersion.parse(raw[i..end])) |ver| return ver else |_| {}
    }
    return null;
}

/// Checks whether the live Linux install under `abs_root` cleanly belongs to
/// ONE single version (using `share/verde/VERSION`, `--version` on the CLI /
/// daemon / server binaries that safely support it, and SHA-256 cross-checks
/// against any leftover `.verde-update-backup` / `.verde-update-stage` beside
/// the journal so Step-1/Step-2/Step-4 partial swaps are also caught).
fn isInstalledLinuxCleanSingleVersion(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_root: []const u8,
    real_share_verde: []const u8,
) bool {
    const installed_raw = readInstalledVersionFromDiskAlloc(allocator, io, abs_root) orelse return false;
    defer allocator.free(installed_raw);
    const installed_ver = parseReleaseSemver(installed_raw) orelse return false;

    for ([_][]const u8{ "bin/verde", "bin/verde-gui", "share/verde/VERSION" }) |req_rel| {
        const p = std.fs.path.join(allocator, &.{ abs_root, req_rel }) catch return false;
        defer allocator.free(p);
        if (!nonEmptyFileExists(io, p)) return false;
    }

    // Check `--version` on binaries that safely support `--version` (never spawn `verde-gui` or `verde-web`).
    for ([_][]const u8{ "bin/verde", "bin/verde-daemon", "bin/verde-server" }) |bin_rel| {
        const bin_path = std.fs.path.join(allocator, &.{ abs_root, bin_rel }) catch return false;
        defer allocator.free(bin_path);
        if (!fileExists(io, bin_path)) continue;
        const res = std.process.run(allocator, io, .{
            .argv = &.{ bin_path, "--version" },
            .stdout_limit = .limited(512),
            .stderr_limit = .limited(512),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }) catch return false;
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) return false;
        const bin_ver = extractSemverFromOutput(res.stdout) orelse return false;
        if (bin_ver.order(installed_ver) != .eq) return false;
    }

    // Cross-check against `.verde-update-backup` beside the journal (if present
    // and from the same version as `VERSION`, every backed-up file must match live).
    const owned_backup = std.fs.path.join(allocator, &.{ real_share_verde, BACKUP_DIR_NAME }) catch return false;
    defer allocator.free(owned_backup);
    if (!isSymlinkPath(io, owned_backup) and dirExists(io, owned_backup)) {
        if (readInstalledVersionFromDiskAlloc(allocator, io, owned_backup)) |backup_ver_raw| {
            defer allocator.free(backup_ver_raw);
            if (parseReleaseSemver(backup_ver_raw)) |backup_ver| {
                if (backup_ver.order(installed_ver) == .eq) {
                    var backup_files = collectAllowedProgramFilesAlloc(allocator, io, owned_backup) catch return false;
                    defer freeStringList(allocator, &backup_files);
                    for (backup_files.items) |rel| {
                        const b_path = std.fs.path.join(allocator, &.{ owned_backup, rel }) catch return false;
                        defer allocator.free(b_path);
                        const l_path = std.fs.path.join(allocator, &.{ abs_root, rel }) catch return false;
                        defer allocator.free(l_path);
                        const b_info = fsyncAndDigestFile(io, b_path) catch return false;
                        const l_info = fsyncAndDigestFile(io, l_path) catch return false;
                        if (b_info.size != l_info.size or !std.mem.eql(u8, &b_info.sha256, &l_info.sha256)) {
                            return false;
                        }
                    }
                }
            }
        }
    }

    // Cross-check against `.verde-update-stage/unpacked` beside the journal (if present
    // and from a DIFFERENT version than `VERSION`, live `bin/verde-gui`, `bin/libfff_c.so`,
    // `share/verde/provider_bridge.mjs`, or `share/verde/web/*` must not match the staged version
    // unless identical to backup too).
    const stage_unpacked = std.fs.path.join(allocator, &.{ real_share_verde, STAGE_DIR_NAME, "unpacked" }) catch return false;
    defer allocator.free(stage_unpacked);
    if (!isSymlinkPath(io, stage_unpacked) and dirExists(io, stage_unpacked)) {
        if (findLinuxPackageDirAlloc(allocator, io, stage_unpacked)) |staged_pkg| {
            defer allocator.free(staged_pkg);
            if (readInstalledVersionFromDiskAlloc(allocator, io, staged_pkg)) |staged_ver_raw| {
                defer allocator.free(staged_ver_raw);
                if (parseReleaseSemver(staged_ver_raw)) |staged_ver| {
                    if (staged_ver.order(installed_ver) != .eq) {
                        var staged_files = collectAllowedProgramFilesAlloc(allocator, io, staged_pkg) catch return false;
                        defer freeStringList(allocator, &staged_files);
                        for (staged_files.items) |rel| {
                            if (std.mem.eql(u8, rel, "share/verde/VERSION")) continue;
                            if (!std.mem.startsWith(u8, rel, "bin/") and
                                !std.mem.startsWith(u8, rel, "lib/") and
                                !std.mem.startsWith(u8, rel, "share/verde/")) continue;
                            const s_path = std.fs.path.join(allocator, &.{ staged_pkg, rel }) catch return false;
                            defer allocator.free(s_path);
                            const l_path = std.fs.path.join(allocator, &.{ abs_root, rel }) catch return false;
                            defer allocator.free(l_path);
                            const s_info = fsyncAndDigestFile(io, s_path) catch continue;
                            const l_info = fsyncAndDigestFile(io, l_path) catch continue;
                            if (s_info.size == l_info.size and std.mem.eql(u8, &s_info.sha256, &l_info.sha256)) {
                                // Only treat as mixed if backup either doesn't match or is absent
                                // (unchanged identical assets like an unchanged icon won't trigger).
                                const b_path = std.fs.path.join(allocator, &.{ owned_backup, rel }) catch return false;
                                defer allocator.free(b_path);
                                if (fsyncAndDigestFile(io, b_path)) |b_info| {
                                    if (b_info.size == s_info.size and std.mem.eql(u8, &b_info.sha256, &s_info.sha256)) {
                                        continue;
                                    }
                                } else |_| {}
                                return false;
                            }
                        }
                    }
                }
            }
        } else |_| {}
    }

    return true;
}

/// Renames an unrecoverable/obsolete journal aside (never deletes it) once the
/// live installation has been verified as one clean version, and cleans up
/// non-symlink owned staging/backup folders beside it so future updates succeed.
fn putJournalAsideOnCleanInstall(
    allocator: std.mem.Allocator,
    io: std.Io,
    real_share_verde: []const u8,
    tx_path: []const u8,
) void {
    if (isSymlinkPath(io, tx_path)) return;
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const ts = std.Io.Clock.real.now(io).toSeconds();
    const aside_name = std.fmt.allocPrint(allocator, "{s}.aside-{d}-{x}", .{
        TX_FILENAME,
        ts,
        std.mem.readInt(u32, &rnd, .little),
    }) catch return;
    defer allocator.free(aside_name);
    const aside_path = std.fs.path.join(allocator, &.{ real_share_verde, aside_name }) catch return;
    defer allocator.free(aside_path);

    std.Io.Dir.rename(std.Io.Dir.cwd(), tx_path, std.Io.Dir.cwd(), aside_path, io) catch return;
    fsyncDir(allocator, real_share_verde);

    const owned_stage_root = std.fs.path.join(allocator, &.{ real_share_verde, STAGE_DIR_NAME }) catch return;
    defer allocator.free(owned_stage_root);
    const owned_backup_dir = std.fs.path.join(allocator, &.{ real_share_verde, BACKUP_DIR_NAME }) catch return;
    defer allocator.free(owned_backup_dir);
    if (!isSymlinkPath(io, owned_stage_root)) std.Io.Dir.cwd().deleteTree(io, owned_stage_root) catch {};
    if (!isSymlinkPath(io, owned_backup_dir)) std.Io.Dir.cwd().deleteTree(io, owned_backup_dir) catch {};
}

/// Resolves Verde's own stage package directory beside the journal when `tx`
/// names a Verde-created update layout (even if the install folder or symlink
/// target was moved/renamed). Rejects foreign paths (e.g. `~/Documents`) and
/// symlinks on `.verde-update-backup` / `.verde-update-stage` / `unpacked`.
fn resolveOwnedJournalStagePkgAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    real_share_verde: []const u8,
    tx: LinuxTx,
) ?[]u8 {
    if (tx.backup_dir.len == 0 or tx.stage_pkg_dir.len == 0) return null;
    if (pathHasDotDotSegment(tx.backup_dir) or pathHasDotDotSegment(tx.stage_pkg_dir)) return null;

    // Must name Verde's own backup folder basename (rejects tampered foreign paths).
    const trimmed_backup = std.mem.trimEnd(u8, tx.backup_dir, "/");
    if (!std.mem.eql(u8, std.fs.path.basename(trimmed_backup), BACKUP_DIR_NAME)) return null;

    const owned_backup = std.fs.path.join(allocator, &.{ real_share_verde, BACKUP_DIR_NAME }) catch return null;
    defer allocator.free(owned_backup);
    const owned_stage_root = std.fs.path.join(allocator, &.{ real_share_verde, STAGE_DIR_NAME }) catch return null;
    defer allocator.free(owned_stage_root);
    const owned_unpacked = std.fs.path.join(allocator, &.{ owned_stage_root, "unpacked" }) catch return null;
    defer allocator.free(owned_unpacked);
    if (isSymlinkPath(io, owned_backup) or isSymlinkPath(io, owned_stage_root) or isSymlinkPath(io, owned_unpacked)) {
        return null;
    }

    // Must name Verde's own `.verde-update-stage/unpacked` or one safe direct child of it.
    const trimmed_stage = std.mem.trimEnd(u8, tx.stage_pkg_dir, "/");
    const marker = "/" ++ STAGE_DIR_NAME ++ "/unpacked";
    const marker_pos = std.mem.lastIndexOf(u8, trimmed_stage, marker) orelse return null;
    const after_marker = trimmed_stage[marker_pos + marker.len ..];

    const child_name: ?[]const u8 = if (after_marker.len == 0)
        null
    else if (after_marker[0] == '/') blk: {
        const c = after_marker[1..];
        if (c.len == 0 or std.mem.indexOfScalar(u8, c, '/') != null) return null;
        validateAssetFileName(c) catch return null;
        break :blk c;
    } else return null;

    if (tx.stage_pkg_name) |explicit_name| {
        validateAssetFileName(explicit_name) catch return null;
        if (child_name) |c| {
            if (!std.mem.eql(u8, c, explicit_name)) return null;
        }
    }

    const owned_stage_pkg = if (child_name) |c|
        std.fs.path.join(allocator, &.{ owned_unpacked, c }) catch return null
    else
        allocator.dupe(u8, owned_unpacked) catch return null;
    errdefer allocator.free(owned_stage_pkg);

    if (isSymlinkPath(io, owned_stage_pkg)) {
        allocator.free(owned_stage_pkg);
        return null;
    }
    return owned_stage_pkg;
}

const LockedRecoveryResult = struct {
    outcome: RecoveryOutcome,
    err: ?anyerror = null,
};

/// Performs Linux journal recovery while `UpdateLock` is ALREADY held.
/// Finds stage/backup beside the journal so moved folders still recover;
/// if a journal is damaged or invalid, checks whether the live install belongs
/// to one clean version (putting the old journal aside by renaming, not
/// deleting) or returns `error.MixedInstallNeedsReinstall` with plain reinstall
/// guidance when files are truly mixed.
fn recoverPendingLinuxLocked(
    allocator: std.mem.Allocator,
    io: std.Io,
    abs_root: []const u8,
    test_copy_disk_full_after_bytes: ?u64,
) LockedRecoveryResult {
    const real_share_verde = resolveLinuxShareVerdeAlloc(allocator, io, abs_root, false) catch return .{ .outcome = .none };
    defer allocator.free(real_share_verde);
    const tx_path = std.fs.path.join(allocator, &.{ real_share_verde, TX_FILENAME }) catch return .{ .outcome = .none };
    defer allocator.free(tx_path);
    if (!fileExists(io, tx_path)) return .{ .outcome = .none };

    // Generous 4 MiB cap so installs with thousands of web assets remain recoverable.
    const raw = std.Io.Dir.cwd().readFileAlloc(io, tx_path, allocator, .limited(4 * 1024 * 1024)) catch |err| {
        return .{ .outcome = .none, .err = mapFsErr(err) };
    };
    defer allocator.free(raw);
    var parsed = std.json.parseFromSlice(LinuxTx, allocator, raw, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return .{ .outcome = .none, .err = error.OutOfMemory };
        if (isInstalledLinuxCleanSingleVersion(allocator, io, abs_root, real_share_verde)) {
            putJournalAsideOnCleanInstall(allocator, io, real_share_verde, tx_path);
            return .{ .outcome = .discarded_stale };
        }
        return .{ .outcome = .invalid_journal, .err = error.MixedInstallNeedsReinstall };
    };
    defer parsed.deinit();
    const tx = parsed.value;

    const owned_stage_root = std.fs.path.join(allocator, &.{ real_share_verde, STAGE_DIR_NAME }) catch return .{ .outcome = .none, .err = error.OutOfMemory };
    defer allocator.free(owned_stage_root);
    const owned_backup_dir = std.fs.path.join(allocator, &.{ real_share_verde, BACKUP_DIR_NAME }) catch return .{ .outcome = .none, .err = error.OutOfMemory };
    defer allocator.free(owned_backup_dir);

    // U5 + N2: Resolve stage/backup exclusively beside the journal inside
    // `real_share_verde` (works even after moving the install folder or changing
    // a symlink target, while rejecting tampered foreign paths and symlinks).
    const stage_pkg_real = resolveOwnedJournalStagePkgAlloc(allocator, io, real_share_verde, tx) orelse {
        if (isInstalledLinuxCleanSingleVersion(allocator, io, abs_root, real_share_verde)) {
            putJournalAsideOnCleanInstall(allocator, io, real_share_verde, tx_path);
            return .{ .outcome = .discarded_stale };
        }
        return .{ .outcome = .invalid_journal, .err = error.MixedInstallNeedsReinstall };
    };
    defer allocator.free(stage_pkg_real);

    // B3: Compare currently installed on-disk VERSION against tx.old_version / tx.new_version.
    // If another clean version was installed externally (e.g. curl script put 0.3.0 over
    // a stale 0.1.0 -> 0.2.0 journal), discard/put aside the old journal without touching live files.
    if (readInstalledVersionFromDiskAlloc(allocator, io, abs_root)) |installed_ver| {
        defer allocator.free(installed_ver);
        const matches_old = versionsEqual(installed_ver, tx.old_version);
        const matches_new = versionsEqual(installed_ver, tx.new_version);
        if (!matches_old and !matches_new) {
            std.Io.Dir.cwd().deleteFile(io, tx_path) catch {};
            fsyncDir(allocator, real_share_verde);
            if (!isSymlinkPath(io, owned_stage_root)) std.Io.Dir.cwd().deleteTree(io, owned_stage_root) catch {};
            if (!isSymlinkPath(io, owned_backup_dir)) std.Io.Dir.cwd().deleteTree(io, owned_backup_dir) catch {};
            return .{ .outcome = .discarded_stale };
        }
    }

    // B2: Verify EVERY file's size and SHA-256 against the journal manifests.
    const stage_ok = verifyManifestFiles(allocator, io, stage_pkg_real, tx.stage_files);
    const backup_ok = verifyManifestFiles(allocator, io, owned_backup_dir, tx.backup_files);

    var outcome: RecoveryOutcome = .abandoned_incomplete;
    if (stage_ok) {
        if (applyLinuxSwapSteps(allocator, io, abs_root, stage_pkg_real, null, test_copy_disk_full_after_bytes, null)) |_| {
            outcome = .finished_forward;
        } else |fwd_err| {
            // Disk full or any other error during forward recovery: try verified backup,
            // and if rollback also fails, keep journal, backup, and stage untouched.
            if (backup_ok) {
                if (applyLinuxSwapSteps(allocator, io, abs_root, owned_backup_dir, null, test_copy_disk_full_after_bytes, null)) |_| {
                    removeAddedFilesOnRollback(allocator, io, abs_root, tx.added_files);
                    outcome = .rolled_back;
                } else |rb_err| {
                    return .{
                        .outcome = .none,
                        .err = if (fwd_err == error.NoSpaceLeft or rb_err == error.NoSpaceLeft) error.NoSpaceLeft else rb_err,
                    };
                }
            } else {
                return .{ .outcome = .none, .err = fwd_err };
            }
        }
    } else if (backup_ok) {
        if (applyLinuxSwapSteps(allocator, io, abs_root, owned_backup_dir, null, test_copy_disk_full_after_bytes, null)) |_| {
            removeAddedFilesOnRollback(allocator, io, abs_root, tx.added_files);
            outcome = .rolled_back;
        } else |rb_err| {
            return .{ .outcome = .none, .err = rb_err };
        }
    } else {
        // Neither stage nor backup is intact: if the live install is cleanly one
        // single version, put the journal aside (renamed, not deleted) so updates
        // are never stuck; otherwise leave the live install untouched.
        if (isInstalledLinuxCleanSingleVersion(allocator, io, abs_root, real_share_verde)) {
            putJournalAsideOnCleanInstall(allocator, io, real_share_verde, tx_path);
            return .{ .outcome = .abandoned_incomplete };
        }
        return .{ .outcome = .abandoned_incomplete, .err = error.MixedInstallNeedsReinstall };
    }

    std.Io.Dir.cwd().deleteFile(io, tx_path) catch {};
    fsyncDir(allocator, real_share_verde);
    if (!isSymlinkPath(io, owned_stage_root)) std.Io.Dir.cwd().deleteTree(io, owned_stage_root) catch {};
    if (!isSymlinkPath(io, owned_backup_dir)) std.Io.Dir.cwd().deleteTree(io, owned_backup_dir) catch {};
    return .{ .outcome = outcome };
}

/// Startup recovery for an interrupted update (e.g. power cut mid-exchange).
/// Fast path when no transaction file exists is a single `access` check.
/// Never crashes on a full disk (B1), discards stale journals when the on-disk
/// installed version is neither `old_version` nor `new_version` (B3), verifies
/// per-file size + SHA-256 before copying (B2), compares canonical real paths
/// when `~/.local/share` is behind a symlink, and never throws away a journal
/// because a path/parse check failed.
pub fn recoverPendingUpdate(allocator: std.mem.Allocator, install_root: []const u8) RecoveryOutcome {
    if (!isSelfUpdateEnabledForOs(builtin.os.tag)) {
        return .none;
    }

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    if (builtin.os.tag == .windows) {
        const lock_path = std.fs.path.join(allocator, &.{ install_root, LOCK_FILENAME }) catch return .none;
        defer allocator.free(lock_path);
        var lock = UpdateLock.acquire(allocator, lock_path) catch return .locked_busy;
        defer lock.release();
        const removed = cleanupStaleWindowsUpdateDirs(allocator, io, install_root);
        return if (removed > 0) .finished_forward else .none;
    }

    if (builtin.os.tag == .macos) {
        const stale_new = std.fs.path.join(allocator, &.{ install_root, ".Verde.app.new" }) catch return .none;
        defer allocator.free(stale_new);
        if (!dirExists(io, stale_new)) return .none;
        const lock_path = std.fs.path.join(allocator, &.{ install_root, MACOS_LOCK_FILENAME }) catch return .none;
        defer allocator.free(lock_path);
        var lock = UpdateLock.acquire(allocator, lock_path) catch return .locked_busy;
        defer lock.release();
        if (!isSymlinkPath(io, stale_new)) {
            std.Io.Dir.cwd().deleteTree(io, stale_new) catch {};
        }
        return .finished_forward;
    }

    const abs_root = canonicalizePrefixAlloc(allocator, io, install_root) catch return .none;
    defer allocator.free(abs_root);
    const real_share_verde = resolveLinuxShareVerdeAlloc(allocator, io, abs_root, false) catch return .none;
    defer allocator.free(real_share_verde);
    const tx_path = std.fs.path.join(allocator, &.{ real_share_verde, TX_FILENAME }) catch return .none;
    defer allocator.free(tx_path);
    if (!fileExists(io, tx_path)) return .none;

    const lock_path = std.fs.path.join(allocator, &.{ abs_root, LOCK_FILENAME }) catch return .none;
    defer allocator.free(lock_path);
    var lock = UpdateLock.acquire(allocator, lock_path) catch return .locked_busy;
    defer lock.release();

    return recoverPendingLinuxLocked(allocator, io, abs_root, null).outcome;
}

pub fn recoverPendingUpdateForCurrentExecutable(allocator: std.mem.Allocator) void {
    const root = detectInstallRootAlloc(allocator) catch return;
    defer allocator.free(root);
    const outcome = recoverPendingUpdate(allocator, root);
    if (outcome != .none) {
        log.info("startup update recovery completed: {s}", .{@tagName(outcome)});
    }
}

fn atomicInstallFileIfPresent(
    allocator: std.mem.Allocator,
    io: std.Io,
    src_root: []const u8,
    dst_root: []const u8,
    rel: []const u8,
    executable: bool,
    test_copy_disk_full_after_bytes: ?u64,
) !void {
    const src = try std.fs.path.join(allocator, &.{ src_root, rel });
    defer allocator.free(src);
    if (!fileExists(io, src)) return;

    const dst = try std.fs.path.join(allocator, &.{ dst_root, rel });
    defer allocator.free(dst);
    if (std.fs.path.dirname(dst)) |parent| {
        try ensureDirPath(io, parent);
    }
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const sibling = try std.fmt.allocPrint(allocator, "{s}.verde-new-{x}", .{ dst, std.mem.readInt(u32, &rnd, .little) });
    defer allocator.free(sibling);

    try copyFileSafe(io, src, sibling, true, test_copy_disk_full_after_bytes);
    errdefer std.Io.Dir.cwd().deleteFile(io, sibling) catch {};

    if (builtin.os.tag != .windows) {
        const sib_z = try allocator.dupeSentinel(u8, sibling, 0);
        defer allocator.free(sib_z);
        _ = std.c.chmod(sib_z.ptr, if (executable) 0o755 else 0o644);
    }
    std.Io.Dir.rename(std.Io.Dir.cwd(), sibling, std.Io.Dir.cwd(), dst, io) catch |err| return mapFsErr(err);
    if (std.fs.path.dirname(dst)) |parent| fsyncDir(allocator, parent);
}

fn writeTxFileAtomic(allocator: std.mem.Allocator, io: std.Io, tx_path: []const u8, tx: LinuxTx) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, tx, .{});
    defer allocator.free(encoded);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{tx_path});
    defer allocator.free(tmp_path);
    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch |err| return mapFsErr(err);
        var keep = false;
        defer {
            f.close(io);
            if (!keep) std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        var wbuf: [4096]u8 = undefined;
        var writer = f.writerStreaming(io, &wbuf);
        writer.interface.writeAll(encoded) catch |err| {
            if (writer.err) |we| return mapFsErr(we);
            return mapFsErr(err);
        };
        writer.interface.flush() catch |err| {
            if (writer.err) |we| return mapFsErr(we);
            return mapFsErr(err);
        };
        if (builtin.os.tag != .windows) _ = posix_fs.fsync(f.handle);
        keep = true;
    }
    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), tx_path, io) catch |err| return mapFsErr(err);
    if (std.fs.path.dirname(tx_path)) |parent| fsyncDir(allocator, parent);
}

fn copyDirRecursiveSafe(
    allocator: std.mem.Allocator,
    io: std.Io,
    src_path: []const u8,
    dst_path: []const u8,
    fsync_files: bool,
    test_copy_disk_full_after_bytes: ?u64,
) !void {
    try ensureDirPath(io, dst_path);
    var dir = std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true }) catch |err| return mapFsErr(err);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const s = try std.fs.path.join(allocator, &.{ src_path, entry.name });
        defer allocator.free(s);
        const d = try std.fs.path.join(allocator, &.{ dst_path, entry.name });
        defer allocator.free(d);
        switch (entry.kind) {
            .directory => try copyDirRecursiveSafe(allocator, io, s, d, fsync_files, test_copy_disk_full_after_bytes),
            .file => try copyFileSafe(io, s, d, fsync_files, test_copy_disk_full_after_bytes),
            else => {},
        }
    }
    if (fsync_files) fsyncDir(allocator, dst_path);
}

fn findLinuxPackageDirAlloc(allocator: std.mem.Allocator, io: std.Io, extract_dir: []const u8) ![]u8 {
    // Either `extract_dir` itself contains `bin/verde`, or a single top-level `verde-*` child does.
    const direct_bin = try std.fs.path.join(allocator, &.{ extract_dir, "bin", "verde" });
    defer allocator.free(direct_bin);
    if (fileExists(io, direct_bin)) return allocator.dupe(u8, extract_dir);

    var dir = try std.Io.Dir.cwd().openDir(io, extract_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const candidate = try std.fs.path.join(allocator, &.{ extract_dir, entry.name });
        errdefer allocator.free(candidate);
        const bin = try std.fs.path.join(allocator, &.{ candidate, "bin", "verde" });
        defer allocator.free(bin);
        if (fileExists(io, bin)) return candidate;
        allocator.free(candidate);
    }
    return error.InstallFailed;
}

fn findMacosAppBundleAlloc(allocator: std.mem.Allocator, io: std.Io, extract_dir: []const u8) ![]u8 {
    const direct = try std.fs.path.join(allocator, &.{ extract_dir, "Verde.app" });
    if (dirExists(io, direct)) return direct;
    allocator.free(direct);

    var dir = try std.Io.Dir.cwd().openDir(io, extract_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const nested = try std.fs.path.join(allocator, &.{ extract_dir, entry.name, "Verde.app" });
        if (dirExists(io, nested)) return nested;
        allocator.free(nested);
    }
    return error.InstallFailed;
}

pub fn parseInfoPlistVersion(plist: []const u8) ?[]const u8 {
    const key = "<key>CFBundleShortVersionString</key>";
    const key_pos = std.mem.indexOf(u8, plist, key) orelse return null;
    const after_key = plist[key_pos + key.len ..];
    const open_tag = "<string>";
    const close_tag = "</string>";
    const open_pos = std.mem.indexOf(u8, after_key, open_tag) orelse return null;
    const value_start = open_pos + open_tag.len;
    const close_pos = std.mem.indexOfPos(u8, after_key, value_start, close_tag) orelse return null;
    const val = std.mem.trim(u8, after_key[value_start..close_pos], &std.ascii.whitespace);
    return if (val.len > 0) val else null;
}

fn versionsEqual(a_raw: []const u8, b_raw: []const u8) bool {
    const a = parseReleaseSemver(a_raw) orelse return false;
    const b = parseReleaseSemver(b_raw) orelse return false;
    return a.order(b) == .eq;
}

fn verifyMacosAppSignature(allocator: std.mem.Allocator, live_app: []const u8, staged_app: []const u8) !void {
    if (builtin.os.tag != .macos) return;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const verify = std.process.run(allocator, io, .{
        .argv = &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", staged_app },
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    }) catch return error.SignatureInvalid;
    defer allocator.free(verify.stdout);
    defer allocator.free(verify.stderr);
    switch (verify.term) {
        .exited => |code| if (code != 0) return error.SignatureInvalid,
        else => return error.SignatureInvalid,
    }

    // If the currently installed app has a Developer ID TeamIdentifier, require
    // the staged app to carry the exact same TeamIdentifier (prevents ad-hoc downgrade).
    const live_team = readMacosTeamIdAlloc(allocator, io, live_app) orelse return;
    defer allocator.free(live_team);
    const staged_team = readMacosTeamIdAlloc(allocator, io, staged_app) orelse return error.SignatureInvalid;
    defer allocator.free(staged_team);
    if (!std.mem.eql(u8, live_team, staged_team)) return error.SignatureInvalid;
}

fn readMacosTeamIdAlloc(allocator: std.mem.Allocator, io: std.Io, app_path: []const u8) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "/usr/bin/codesign", "-dv", app_path },
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    var lines = std.mem.splitScalar(u8, res.stderr, '\n');
    while (lines.next()) |line| {
        const prefix = "TeamIdentifier=";
        if (std.mem.startsWith(u8, line, prefix)) {
            const val = std.mem.trim(u8, line[prefix.len..], &std.ascii.whitespace);
            if (val.len == 0 or std.mem.eql(u8, val, "not set")) return null;
            return allocator.dupe(u8, val) catch null;
        }
    }
    return null;
}

fn refreshMacosCliSymlinkBestEffort(allocator: std.mem.Allocator, io: std.Io, live_app: []const u8) void {
    const home_z = std.c.getenv("HOME") orelse return;
    const home = std.mem.sliceTo(home_z, 0);
    if (home.len == 0) return;
    const bin_dir = std.fs.path.join(allocator, &.{ home, ".local", "bin" }) catch return;
    defer allocator.free(bin_dir);
    std.Io.Dir.cwd().createDirPath(io, bin_dir) catch return;
    const link_path = std.fs.path.join(allocator, &.{ bin_dir, "verde" }) catch return;
    defer allocator.free(link_path);
    const tmp_link = std.fs.path.join(allocator, &.{ bin_dir, ".verde.tmp-link" }) catch return;
    defer allocator.free(tmp_link);
    const target = std.fs.path.join(allocator, &.{ live_app, "Contents", "MacOS", "verde" }) catch return;
    defer allocator.free(target);
    std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};
    std.Io.Dir.cwd().symLink(io, target, tmp_link, .{}) catch return;
    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_link, std.Io.Dir.cwd(), link_path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};
    };
}

/// Spawns the newly installed Verde detached right before the old process exits.
pub fn spawnRelaunch(allocator: std.mem.Allocator, relaunch_path: ?[]const u8) !void {
    if (builtin.os.tag == .macos) {
        const target = if (relaunch_path) |p|
            try allocator.dupe(u8, p)
        else blk: {
            const app_dir = try detectInstallRootAlloc(allocator);
            defer allocator.free(app_dir);
            break :blk try std.fs.path.join(allocator, &.{ app_dir, "Verde.app" });
        };
        defer allocator.free(target);
        // If custom VERDE_CONFIG/VERDE_DATA_DIR is set (e.g. second isolated instance),
        // launch the binary inside the bundle directly so env vars survive LaunchServices.
        if (std.c.getenv("VERDE_CONFIG") != null or std.c.getenv("VERDE_DATA_DIR") != null) {
            const bin = try std.fs.path.join(allocator, &.{ target, "Contents", "MacOS", "verde" });
            defer allocator.free(bin);
            try spawnDetached(allocator, &.{bin});
        } else {
            try spawnDetached(allocator, &.{ "/usr/bin/open", "-n", target });
        }
        return;
    }
    if (builtin.os.tag == .linux) {
        const target = if (relaunch_path) |p|
            try allocator.dupe(u8, p)
        else
            try launcherPathAlloc(allocator);
        defer allocator.free(target);
        try spawnDetached(allocator, &.{target});
        return;
    }
    return error.UnsupportedOperatingSystem;
}

pub fn detectInstallRootAlloc(allocator: std.mem.Allocator) ![]u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const exe = try std.process.executablePathAlloc(threaded.io(), allocator);
    defer allocator.free(exe);
    return installRootFromExecutableAlloc(allocator, exe);
}

pub fn installRootFromExecutableAlloc(allocator: std.mem.Allocator, exe_path: []const u8) ![]u8 {
    if (builtin.os.tag == .macos) {
        // Expect `.../Verde.app/Contents/MacOS/verde[-gui]` -> parent of `Verde.app`.
        const marker = "/Verde.app/Contents/MacOS/";
        if (std.mem.indexOf(u8, exe_path, marker)) |idx| {
            if (idx == 0) return allocator.dupe(u8, "/");
            return allocator.dupe(u8, exe_path[0..idx]);
        }
        return error.UnsupportedOperatingSystem;
    }
    // Linux: `<prefix>/bin/verde[-gui]` -> `<prefix>`.
    const bin_dir = std.fs.path.dirname(exe_path) orelse return error.UnsupportedOperatingSystem;
    const prefix = std.fs.path.dirname(bin_dir) orelse return error.UnsupportedOperatingSystem;
    return allocator.dupe(u8, prefix);
}

fn isDirWritable(allocator: std.mem.Allocator, path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        const probe = std.fmt.allocPrint(allocator, "{s}\\.verde-write-probe-{x}", .{ path, std.mem.readInt(u32, &rnd, .little) }) catch return false;
        defer allocator.free(probe);
        var f = std.Io.Dir.cwd().createFile(io, probe, .{ .truncate = true }) catch return false;
        f.close(io);
        std.Io.Dir.cwd().deleteFile(io, probe) catch {};
        return true;
    }
    const z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(z);
    return std.c.access(z.ptr, std.c.W_OK | std.c.X_OK) == 0;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file or st.kind == .sym_link;
}

fn nonEmptyFileExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return (st.kind == .file or st.kind == .sym_link) and st.size > 0;
}

fn dirExists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn mapFsErr(err: anyerror) anyerror {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => error.NoSpaceLeft,
        error.AccessDenied, error.ReadOnlyFileSystem => error.PermissionDenied,
        else => err,
    };
}

/// Windows replaces in-use executables after the caller exits.
/// Unix callers use run() and report the installer's actual result.
pub fn launch(allocator: std.mem.Allocator) !Launch {
    if (builtin.os.tag != .windows) return error.UnsupportedOperatingSystem;
    const command = try std.fmt.allocPrint(
        allocator,
        "$env:VERDE_INSTALL_NO_LAUNCH='0'; Wait-Process -Id {d} -ErrorAction SilentlyContinue; irm https://verdeai.dev/install.ps1 | iex",
        .{platform_runtime.processId()},
    );
    defer allocator.free(command);
    try spawnDetached(allocator, &.{
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command,
    });
    return .started_and_exit_required;
}

/// Runs the public installer in the foreground and preserves its exit status.
/// JSON callers keep stdout exclusively for the final structured result.
pub fn run(allocator: std.mem.Allocator, json: bool) !u8 {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedOperatingSystem;
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();
    const shell = try process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, "sh");
    defer allocator.free(shell);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const executable = try std.process.executablePathAlloc(threaded.io(), allocator);
    defer allocator.free(executable);
    var child = try std.process.spawn(threaded.io(), .{
        .argv = &.{ shell, "-c", TERMINAL_INSTALL_SCRIPT, "verde-update", executable },
        .environ_map = &env_map,
        .stdout = if (json) .{ .file = .stderr() } else .inherit,
    });
    return switch (try child.wait(threaded.io())) {
        .exited => |code| code,
        else => error.InstallerTerminated,
    };
}

/// Settings invokes the sibling public CLI so both entry points share the updater.
pub fn launcherPathAlloc(allocator: std.mem.Allocator) ![]u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const directory = try std.process.executableDirPathAlloc(threaded.io(), allocator);
    defer allocator.free(directory);
    return std.fs.path.join(allocator, &.{ directory, if (builtin.os.tag == .windows) "verde.exe" else "verde" });
}

/// Runs the same public installer as a manual install, with visible terminal output.
/// Download separately so curl failures cannot be mistaken for a successful install.
pub const TERMINAL_INSTALL_SCRIPT =
    \\set -eu
    \\case "$(uname -s)" in
    \\  Darwin)
    \\    case "$1" in
    \\      */Verde.app/Contents/MacOS/*) export VERDE_MACOS_APP_DIR="$(dirname "$(dirname "$(dirname "$(dirname "$1")")")")" ;;
    \\    esac
    \\    ;;
    \\  Linux) export VERDE_INSTALL_PREFIX="$(dirname "$(dirname "$1")")" ;;
    \\esac
    \\installer=$(mktemp)
    \\trap 'rm -f "$installer"' EXIT HUP INT TERM
    \\curl -fSL --retry 3 https://verdeai.dev/install.sh -o "$installer"
    \\sh "$installer"
    \\printf '\nUpdate complete. Restart Verde to use the installed version.\n'
;

/// Resolves package ownership and install-directory writability once per process
/// on a worker thread. Package-manager queries can take seconds on a cold cache,
/// so they must never run on the UI thread.
pub const PackageUpdateProbe = struct {
    status_value: std.atomic.Value(u8) = .init(@backingInt(Status.idle)),
    eligibility_value: std.atomic.Value(u8) = .init(@backingInt(InstallEligibility.unknown)),
    worker: ?std.Thread = null,
    /// Static string written by the worker before it publishes `.done`.
    command: ?[]const u8 = null,

    pub const Status = enum(u8) { idle, running, done, failed };

    pub fn start(self: *PackageUpdateProbe) void {
        if (self.status() != .idle) return;
        self.status_value.store(@backingInt(Status.running), .release);
        self.worker = std.Thread.spawn(.{}, probeWorker, .{self}) catch {
            self.status_value.store(@backingInt(Status.failed), .release);
            return;
        };
    }

    pub fn status(self: *const PackageUpdateProbe) Status {
        return @fromBackingInt(@intCast(self.status_value.load(.acquire)));
    }

    pub fn eligibility(self: *const PackageUpdateProbe) InstallEligibility {
        return @fromBackingInt(@intCast(self.eligibility_value.load(.acquire)));
    }

    pub fn deinit(self: *PackageUpdateProbe) void {
        if (self.worker) |worker| worker.join();
        self.worker = null;
    }

    fn probeWorker(self: *PackageUpdateProbe) void {
        const alloc = std.heap.page_allocator;
        const result = probeCurrentInstall(alloc) catch {
            self.status_value.store(@backingInt(Status.failed), .release);
            return;
        };
        self.command = result.command;
        self.eligibility_value.store(@backingInt(result.eligibility), .release);
        self.status_value.store(@backingInt(Status.done), .release);
    }
};

pub const InstallProbeResult = struct {
    eligibility: InstallEligibility,
    command: ?[]const u8 = null,
};

/// Detects externally-managed installations from the executable path alone
/// (npm, Homebrew Cask/Formula) on any OS.
pub fn externalInstallCommandForPath(exe_path: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, exe_path, "/node_modules/") != null or
        std.mem.indexOf(u8, exe_path, "\\node_modules\\") != null)
    {
        return "npm install -g verde-app@latest";
    }
    if (std.mem.indexOf(u8, exe_path, "/Caskroom/") != null) {
        return "brew upgrade --cask verde";
    }
    if (std.mem.indexOf(u8, exe_path, "/Cellar/") != null or
        std.mem.indexOf(u8, exe_path, "/homebrew/") != null or
        std.mem.indexOf(u8, exe_path, "/linuxbrew/") != null)
    {
        return "brew upgrade verde";
    }
    return null;
}

/// Returns true when `exe_path` points into a local build tree (e.g. `zig-out`).
pub fn isBuildFolderPath(exe_path: []const u8) bool {
    return std.mem.indexOf(u8, exe_path, "/zig-out/") != null or
        std.mem.indexOf(u8, exe_path, "\\zig-out\\") != null or
        std.mem.indexOf(u8, exe_path, "/zig-cache/") != null or
        std.mem.indexOf(u8, exe_path, "\\zig-cache\\") != null or
        std.mem.indexOf(u8, exe_path, "/target/debug/") != null or
        std.mem.indexOf(u8, exe_path, "/target/release/") != null;
}

/// Classifies an executable path + disk layout without querying external OS package managers.
pub fn classifyInstallLayout(
    allocator: std.mem.Allocator,
    io: std.Io,
    os_tag: std.Target.Os.Tag,
    exe_path: []const u8,
    external_pkg_command: ?[]const u8,
) InstallProbeResult {
    if (external_pkg_command) |cmd| {
        return .{ .eligibility = .package_managed, .command = cmd };
    }
    if (externalInstallCommandForPath(exe_path)) |cmd| {
        return .{ .eligibility = .package_managed, .command = cmd };
    }
    if (!isSelfUpdateEnabledForOs(os_tag)) {
        return .{ .eligibility = .unsupported, .command = null };
    }
    if (isBuildFolderPath(exe_path)) {
        return .{ .eligibility = .build_folder, .command = null };
    }
    if (os_tag == .linux) {
        if (std.mem.startsWith(u8, exe_path, "/nix/store/") or
            std.mem.startsWith(u8, exe_path, "/snap/") or
            std.mem.startsWith(u8, exe_path, "/app/"))
        {
            return .{ .eligibility = .unsupported, .command = null };
        }
        const bin_dir = std.fs.path.dirname(exe_path) orelse return .{ .eligibility = .unsupported };
        const prefix = std.fs.path.dirname(bin_dir) orelse return .{ .eligibility = .unsupported };
        // Every installation created by Verde's Linux installer writes `share/verde/VERSION`.
        const ver_path = std.fs.path.join(allocator, &.{ prefix, "share", "verde", "VERSION" }) catch return .{ .eligibility = .unsupported };
        defer allocator.free(ver_path);
        if (!nonEmptyFileExists(io, ver_path)) {
            return .{ .eligibility = .unsupported, .command = null };
        }
        return .{ .eligibility = if (isDirWritable(allocator, prefix)) .self_updatable else .read_only };
    }
    if (os_tag == .macos) {
        if (std.mem.startsWith(u8, exe_path, "/Volumes/")) {
            return .{ .eligibility = .read_only, .command = null };
        }
        const marker = "/Verde.app/Contents/MacOS/";
        const idx = std.mem.indexOf(u8, exe_path, marker) orelse return .{ .eligibility = .unsupported };
        const app_dir = if (idx == 0) "/" else exe_path[0..idx];
        const live_app = std.fs.path.join(allocator, &.{ app_dir, "Verde.app" }) catch return .{ .eligibility = .unsupported };
        defer allocator.free(live_app);
        const plist = std.fs.path.join(allocator, &.{ live_app, "Contents", "Info.plist" }) catch return .{ .eligibility = .unsupported };
        defer allocator.free(plist);
        if (!nonEmptyFileExists(io, plist)) {
            return .{ .eligibility = .unsupported, .command = null };
        }
        const writable = isDirWritable(allocator, app_dir) and isDirWritable(allocator, live_app);
        return .{ .eligibility = if (writable) .self_updatable else .read_only };
    }
    if (os_tag == .windows) {
        const root = installRootFromExecutableAlloc(allocator, exe_path) catch return .{ .eligibility = .unsupported };
        defer allocator.free(root);
        return .{ .eligibility = if (isDirWritable(allocator, root)) .self_updatable else .read_only };
    }
    return .{ .eligibility = .unsupported, .command = null };
}

/// Probes the current executable to determine whether Verde owns this installation
/// and may update it in place, or whether it belongs to a package manager, npm,
/// Homebrew, build folder, or read-only directory.
pub fn probeCurrentInstall(allocator: std.mem.Allocator) !InstallProbeResult {
    const pkg_cmd = try packageUpdateCommand(allocator);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const exe = std.process.executablePathAlloc(threaded.io(), allocator) catch {
        return .{ .eligibility = if (pkg_cmd != null) .package_managed else .unsupported, .command = pkg_cmd };
    };
    defer allocator.free(exe);
    return classifyInstallLayout(allocator, threaded.io(), builtin.os.tag, exe, pkg_cmd);
}

/// A package-owned executable must be updated through its package manager.
/// Checks npm/Homebrew path markers on all platforms plus `pacman` (Arch/AUR),
/// `dpkg` (Debian/Ubuntu), and `rpm` (Fedora/openSUSE) on Linux.
pub fn packageUpdateCommand(allocator: std.mem.Allocator) !?[]const u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const path = try std.process.executablePathAlloc(threaded.io(), allocator);
    defer allocator.free(path);

    if (externalInstallCommandForPath(path)) |cmd| return cmd;
    if (builtin.os.tag != .linux) return null;

    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();

    if (process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, "pacman")) |pacman| {
        defer allocator.free(pacman);
        const owner = try std.process.run(allocator, threaded.io(), .{
            .argv = &.{ pacman, "-Qoq", path },
            .environ_map = &env_map,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        });
        defer allocator.free(owner.stdout);
        defer allocator.free(owner.stderr);
        switch (owner.term) {
            .exited => |code| if (code == 0) {
                const package = std.mem.trim(u8, owner.stdout, &std.ascii.whitespace);
                if (package.len == 0) return error.PackageOwnershipCheckFailed;
                if (resolveAndFree(allocator, &env_map, "yay")) return "yay -Syu";
                if (resolveAndFree(allocator, &env_map, "paru")) return "paru -Syu";
                const foreign = try std.process.run(allocator, threaded.io(), .{
                    .argv = &.{ pacman, "-Qm", package },
                    .environ_map = &env_map,
                    .stdout_limit = .limited(1024),
                    .stderr_limit = .limited(1024),
                });
                defer allocator.free(foreign.stdout);
                defer allocator.free(foreign.stderr);
                return switch (foreign.term) {
                    .exited => |fc| if (fc == 0) "yay -Syu" else "sudo pacman -Syu",
                    else => error.PackageOwnershipCheckFailed,
                };
            },
            else => return error.PackageOwnershipCheckFailed,
        }
    } else |_| {}

    if (process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, "dpkg")) |dpkg| {
        defer allocator.free(dpkg);
        if (std.process.run(allocator, threaded.io(), .{
            .argv = &.{ dpkg, "-S", path },
            .environ_map = &env_map,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        })) |res| {
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0) return "sudo apt update && sudo apt upgrade verde";
        } else |_| {}
    } else |_| {}

    if (process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, "rpm")) |rpm| {
        defer allocator.free(rpm);
        if (std.process.run(allocator, threaded.io(), .{
            .argv = &.{ rpm, "-qf", path },
            .environ_map = &env_map,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        })) |res| {
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0) return "sudo dnf upgrade verde";
        } else |_| {}
    } else |_| {}

    return null;
}

fn resolveAndFree(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    executable: []const u8,
) bool {
    const path = process_env.resolveExecutableInEnvMapAlloc(allocator, env_map, executable) catch return false;
    allocator.free(path);
    return true;
}

fn spawnDetached(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();

    const executable = try process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, argv[0]);
    defer allocator.free(executable);
    const resolved_argv = try allocator.alloc([]const u8, argv.len);
    defer allocator.free(resolved_argv);
    @memcpy(resolved_argv, argv);
    resolved_argv[0] = executable;

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var child = try std.process.spawn(threaded.io(), .{
        .argv = resolved_argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = &env_map,
        .create_no_window = builtin.os.tag == .windows,
    });
    if (builtin.os.tag == .windows) {
        std.os.windows.CloseHandle(child.thread_handle);
        if (child.id) |process| std.os.windows.CloseHandle(process);
        child.id = null;
    } else if (child.id) |pid| {
        process_env.reapDetachedChild(pid);
    }
}

// ---- Tests ----------------------------------------------------------------

const FakeReleaseServer = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    archive_bytes: []const u8,
    sums_bytes: []const u8,
    truncate_archive: bool = false,
    slow_ms: u64 = 0,

    fn start(self: *FakeReleaseServer) !void {
        const io = self.threaded.io();
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try addr.listen(io, .{});
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    fn stop(self: *FakeReleaseServer) void {
        const io = self.threaded.io();
        self.stopping.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        } else |_| {}
        if (self.thread) |t| t.join();
        self.server.deinit(io);
        self.threaded.deinit();
    }

    fn serveLoop(self: *FakeReleaseServer) void {
        const io = self.threaded.io();
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;
            self.handleOne(io, stream) catch {};
        }
    }

    fn handleOne(self: *FakeReleaseServer, io: std.Io, stream: std.Io.net.Stream) !void {
        var rbuf: [4096]u8 = undefined;
        var wbuf: [4096]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try http_server.receiveHead();
        const target = req.head.target;

        if (std.mem.endsWith(u8, target, "/SHA256SUMS.txt")) {
            try req.respond(self.sums_bytes, .{ .status = .ok });
            return;
        }
        if (self.truncate_archive) {
            // Advertise full Content-Length but cut off early.
            var resp = try req.respondStreaming(&.{}, .{
                .content_length = self.archive_bytes.len + 512,
                .respond_options = .{ .status = .ok },
            });
            try resp.writer.writeAll(self.archive_bytes[0..@min(self.archive_bytes.len, 64)]);
            try resp.writer.flush();
            return;
        }
        if (self.slow_ms > 0) {
            var resp = try req.respondStreaming(&.{}, .{
                .content_length = self.archive_bytes.len,
                .respond_options = .{ .status = .ok },
            });
            const chunk = @max(@as(usize, 1), self.archive_bytes.len / 20);
            var off: usize = 0;
            while (off < self.archive_bytes.len and !self.stopping.load(.acquire)) {
                const n = @min(chunk, self.archive_bytes.len - off);
                try resp.writer.writeAll(self.archive_bytes[off .. off + n]);
                try resp.writer.flush();
                off += n;
                std.Io.sleep(io, .fromMilliseconds(@intCast(self.slow_ms)), .awake) catch {};
            }
            return;
        }
        try req.respond(self.archive_bytes, .{ .status = .ok });
    }
};

fn buildTestLinuxPrefix(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8, version: []const u8) !void {
    const bin_dir = try std.fs.path.join(allocator, &.{ prefix, "bin" });
    defer allocator.free(bin_dir);
    const web_dir = try std.fs.path.join(allocator, &.{ prefix, "share", "verde", "web" });
    defer allocator.free(web_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, web_dir);

    const verde_script = try std.fmt.allocPrint(allocator, "#!/bin/sh\necho verde-{s}\n", .{version});
    defer allocator.free(verde_script);
    const gui_script = try std.fmt.allocPrint(allocator, "#!/bin/sh\necho gui-{s}\n", .{version});
    defer allocator.free(gui_script);
    const ver_line = try std.fmt.allocPrint(allocator, "{s}\n", .{version});
    defer allocator.free(ver_line);

    const files = [_]struct { rel: []const u8, body: []const u8, exec: bool }{
        .{ .rel = "bin/verde", .body = verde_script, .exec = true },
        .{ .rel = "bin/verde-gui", .body = gui_script, .exec = true },
        .{ .rel = "bin/verde-daemon", .body = gui_script, .exec = true },
        .{ .rel = "bin/libfff_c.so", .body = version, .exec = true },
        .{ .rel = "share/verde/VERSION", .body = ver_line, .exec = false },
        .{ .rel = "share/verde/provider_bridge.mjs", .body = version, .exec = false },
        .{ .rel = "share/verde/web/index.html", .body = version, .exec = false },
    };
    for (files) |item| {
        const p = try std.fs.path.join(allocator, &.{ prefix, item.rel });
        defer allocator.free(p);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = item.body });
        if (item.exec and builtin.os.tag != .windows) {
            const z = try allocator.dupeSentinel(u8, p, 0);
            defer allocator.free(z);
            _ = std.c.chmod(z.ptr, 0o755);
        }
    }
}

fn buildTestTarGzBytesAlloc(allocator: std.mem.Allocator, io: std.Io, version: []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(tmp_root);
    const pkg_name = try std.fmt.allocPrint(allocator, "verde-v{s}-linux-x86_64", .{version});
    defer allocator.free(pkg_name);
    const pkg_dir = try std.fs.path.join(allocator, &.{ tmp_root, pkg_name });
    defer allocator.free(pkg_dir);
    try buildTestLinuxPrefix(allocator, io, pkg_dir, version);

    const out_tgz = try std.fs.path.join(allocator, &.{ tmp_root, "pkg.tar.gz" });
    defer allocator.free(out_tgz);
    const res = try std.process.run(allocator, io, .{
        .argv = &.{ "tar", "-czf", out_tgz, "-C", tmp_root, pkg_name },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.TestUnexpectedResult;
    return std.Io.Dir.cwd().readFileAlloc(io, out_tgz, allocator, .limited(8 * 1024 * 1024));
}

fn runStubVerdeAlloc(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]u8 {
    const exe = try std.fs.path.join(allocator, &.{ prefix, "bin", "verde" });
    defer allocator.free(exe);
    const res = try std.process.run(allocator, io, .{
        .argv = &.{ "/bin/sh", exe },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(256),
    });
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        allocator.free(res.stdout);
        return error.TestUnexpectedResult;
    }
    return res.stdout;
}

test "self-update verifies checksum, rejects downgrades, handles cancel/cut-off/read-only, and isolates separate installs" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(base);

    const prefix_a = try std.fs.path.join(alloc, &.{ base, "install-a" });
    defer alloc.free(prefix_a);
    const prefix_b = try std.fs.path.join(alloc, &.{ base, "install-b" });
    defer alloc.free(prefix_b);
    try buildTestLinuxPrefix(alloc, io, prefix_a, "0.1.0");
    try buildTestLinuxPrefix(alloc, io, prefix_b, "0.1.0");

    const tgz = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
    defer alloc.free(tgz);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    const good_sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
    defer alloc.free(good_sums);
    const bad_hex: [64]u8 = @splat('0');
    const bad_sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &bad_hex, asset_name });
    defer alloc.free(bad_sums);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz,
        .sums_bytes = good_sums,
    };
    try srv.start();
    defer srv.stop();

    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // 1. Downgrade rejected before any network or disk change.
    {
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.2.0",
            .target_version = "0.1.9",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .downgrade_rejected), su.snapshot().failure);
    }

    // 2. Wrong checksum fails and leaves old version runnable.
    {
        srv.sums_bytes = bad_sums;
        defer srv.sums_bytes = good_sums;
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .checksum_mismatch), su.snapshot().failure);
        const out = try runStubVerdeAlloc(alloc, io, prefix_a);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.1.0\n", out);
    }

    // 3. Cut-off transfer fails cleanly and leaves old version intact.
    {
        srv.truncate_archive = true;
        defer srv.truncate_archive = false;
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        const out = try runStubVerdeAlloc(alloc, io, prefix_a);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.1.0\n", out);
    }

    // 4. Cancel mid-download stops cleanly and leaves old version intact.
    {
        srv.slow_ms = 40;
        defer srv.slow_ms = 0;
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        std.Io.sleep(io, .fromMilliseconds(60), .awake) catch {};
        try std.testing.expect(su.snapshot().phase.canCancel());
        su.cancel();
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.cancelled, su.snapshot().phase);
    }

    // 5. Two concurrent updaters targeting the same install root: second gets `.already_updating`.
    {
        const lock_path = try std.fs.path.join(alloc, &.{ prefix_a, LOCK_FILENAME });
        defer alloc.free(lock_path);
        var held = try UpdateLock.acquire(alloc, lock_path);
        defer held.release();

        var su2: SelfUpdate = .{};
        defer su2.deinit();
        try su2.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        su2.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su2.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .already_updating), su2.snapshot().failure);
    }

    // 5b. Disk full mid-download fails cleanly and leaves old version intact.
    {
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
            .test_disk_full_after_bytes = 32,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .disk_full), su.snapshot().failure);
        const out = try runStubVerdeAlloc(alloc, io, prefix_a);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.1.0\n", out);
    }

    // 5c. Read-only install root fails before download with `.permission_denied`.
    {
        const prefix_ro = try std.fs.path.join(alloc, &.{ base, "install-ro" });
        defer alloc.free(prefix_ro);
        try buildTestLinuxPrefix(alloc, io, prefix_ro, "0.1.0");
        const ro_z = try alloc.dupeSentinel(u8, prefix_ro, 0);
        defer alloc.free(ro_z);
        _ = std.c.chmod(ro_z.ptr, 0o555);
        defer _ = std.c.chmod(ro_z.ptr, 0o755);

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_ro,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .permission_denied), su.snapshot().failure);
    }

    // 6. Happy-path update on install-a leaves separate install-b (other data folder) untouched.
    {
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix_a,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.ready_to_restart, su.snapshot().phase);
        const out_a = try runStubVerdeAlloc(alloc, io, prefix_a);
        defer alloc.free(out_a);
        try std.testing.expectEqualStrings("verde-0.2.0\n", out_a);
        const out_b = try runStubVerdeAlloc(alloc, io, prefix_b);
        defer alloc.free(out_b);
        try std.testing.expectEqualStrings("verde-0.1.0\n", out_b);
    }
}

test "self-update power cut at every exchange step still starts and next start finishes or rolls back" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tgz = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
    defer alloc.free(tgz);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    const good_sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
    defer alloc.free(good_sums);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz,
        .sums_bytes = good_sums,
    };
    try srv.start();
    defer srv.stop();

    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // Cut power at every step 0..=5 of the exchange.
    for (0..6) |cut_step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/cut-{d}", .{ tmp.sub_path, cut_step });
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = cut_step,
        });
        su.waitForCompletion();

        // Even mid-exchange, `bin/verde` MUST still start cleanly (either 0.1.0 or 0.2.0).
        const mid_out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(mid_out);
        try std.testing.expect(std.mem.eql(u8, mid_out, "verde-0.1.0\n") or std.mem.eql(u8, mid_out, "verde-0.2.0\n"));

        // Next start finishes the interrupted update forward to 0.2.0.
        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix));
        const final_out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(final_out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", final_out);

        const ver_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", "VERSION" });
        defer alloc.free(ver_path);
        const ver_data = try std.Io.Dir.cwd().readFileAlloc(io, ver_path, alloc, .limited(64));
        defer alloc.free(ver_data);
        try std.testing.expectEqualStrings("0.2.0\n", ver_data);
    }

    // If stage dir is lost after a power cut at step 4, recovery rolls back cleanly to 0.1.0.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/rollback", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 4,
        });
        su.waitForCompletion();

        const stage_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", STAGE_DIR_NAME });
        defer alloc.free(stage_dir);
        try std.Io.Dir.cwd().deleteTree(io, stage_dir);

        try std.testing.expectEqual(RecoveryOutcome.rolled_back, recoverPendingUpdate(alloc, prefix));
        const rolled_out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(rolled_out);
        try std.testing.expectEqualStrings("verde-0.1.0\n", rolled_out);
    }
}

test "Info.plist version parser and atomic directory exchange work" {
    const plist =
        \\<dict>
        \\  <key>CFBundleShortVersionString</key>
        \\  <string>0.2.5</string>
        \\</dict>
    ;
    try std.testing.expectEqualStrings("0.2.5", parseInfoPlistVersion(plist).?);

    if (builtin.os.tag == .linux) {
        const alloc = std.testing.allocator;
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_a = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/a", .{tmp.sub_path});
        defer alloc.free(dir_a);
        const dir_b = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b", .{tmp.sub_path});
        defer alloc.free(dir_b);
        try std.Io.Dir.cwd().createDirPath(io, dir_a);
        try std.Io.Dir.cwd().createDirPath(io, dir_b);
        const fa = try std.fs.path.join(alloc, &.{ dir_a, "mark" });
        defer alloc.free(fa);
        const fb = try std.fs.path.join(alloc, &.{ dir_b, "mark" });
        defer alloc.free(fb);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fa, .data = "A" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fb, .data = "B" });

        try atomicExchangePaths(alloc, dir_a, dir_b);
        const got_a = try std.Io.Dir.cwd().readFileAlloc(io, fa, alloc, .limited(16));
        defer alloc.free(got_a);
        const got_b = try std.Io.Dir.cwd().readFileAlloc(io, fb, alloc, .limited(16));
        defer alloc.free(got_b);
        try std.testing.expectEqualStrings("B", got_a);
        try std.testing.expectEqualStrings("A", got_b);
    }
}

test "Windows stage validation, saved error consumption, stale dir cleanup, and swap script" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 1. Swap script invariants: waits for PID, moves aside into .verde-old-, rolls back, writes error, ALWAYS starts Verde.exe.
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, "Wait-Process -Id $WaitPid") != null);
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, ".verde-old-") != null);
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, "catch {") != null);
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, "Set-Content -LiteralPath $ErrorFile") != null);
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, "finally {") != null);
    try std.testing.expect(std.mem.indexOf(u8, WINDOWS_SWAP_SCRIPT, "Start-Process -FilePath $AppExe") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/win", .{tmp.sub_path});
    defer alloc.free(base);

    // 2. Valid nested Windows release layout passes; downgrade is rejected; missing binary is rejected.
    const pkg = try std.fs.path.join(alloc, &.{ base, "extract", "verde-v0.2.0-windows-x86_64" });
    defer alloc.free(pkg);
    const app_dir = try std.fs.path.join(alloc, &.{ pkg, "app" });
    defer alloc.free(app_dir);
    const bin_dir = try std.fs.path.join(alloc, &.{ pkg, "bin" });
    defer alloc.free(bin_dir);
    const share_dir = try std.fs.path.join(alloc, &.{ pkg, "share", "verde" });
    defer alloc.free(share_dir);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, share_dir);

    for ([_][]const u8{ "app/Verde.exe", "bin/verde.exe", "bin/verde-daemon.exe" }) |rel| {
        const p = try std.fs.path.join(alloc, &.{ pkg, rel });
        defer alloc.free(p);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "MZstub" });
    }
    const ver_path = try std.fs.path.join(alloc, &.{ share_dir, "VERSION" });
    defer alloc.free(ver_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ver_path, .data = "0.2.0\n" });

    const extract_root = try std.fs.path.join(alloc, &.{ base, "extract" });
    defer alloc.free(extract_root);
    const validated = try validateWindowsStageAlloc(alloc, io, extract_root, "0.1.0", "0.2.0");
    defer alloc.free(validated);
    try std.testing.expectEqualStrings(pkg, validated);

    try std.testing.expectError(error.DowngradeRejected, validateWindowsStageAlloc(alloc, io, extract_root, "0.2.0", "0.2.0"));
    try std.testing.expectError(error.DowngradeRejected, validateWindowsStageAlloc(alloc, io, extract_root, "0.1.0", "0.3.0"));

    // 3. Saved update error file (with UTF-8 BOM from Windows PowerShell) is read once and deleted.
    const err_path = try std.fs.path.join(alloc, &.{ base, WINDOWS_LAST_ERROR_FILENAME });
    defer alloc.free(err_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = err_path,
        .data = "\xEF\xBB\xBFThe update could not be installed. Your previous version was restored. (Access denied)\r\n",
    });
    const first_read = consumeSavedUpdateErrorAlloc(alloc, err_path) orelse return error.TestUnexpectedResult;
    defer alloc.free(first_read);
    try std.testing.expectEqualStrings("The update could not be installed. Your previous version was restored. (Access denied)", first_read);
    try std.testing.expect(consumeSavedUpdateErrorAlloc(alloc, err_path) == null);

    // 4. Stale `.verde-old-*` and `.verde-update-stage` dirs are cleaned up without touching `app/`.
    const inst = try std.fs.path.join(alloc, &.{ base, "install" });
    defer alloc.free(inst);
    const keep_app = try std.fs.path.join(alloc, &.{ inst, "app" });
    defer alloc.free(keep_app);
    const stale_old = try std.fs.path.join(alloc, &.{ inst, ".verde-old-1700000000" });
    defer alloc.free(stale_old);
    const stale_stage = try std.fs.path.join(alloc, &.{ inst, STAGE_DIR_NAME });
    defer alloc.free(stale_stage);
    try std.Io.Dir.cwd().createDirPath(io, keep_app);
    try std.Io.Dir.cwd().createDirPath(io, stale_old);
    try std.Io.Dir.cwd().createDirPath(io, stale_stage);
    try std.testing.expectEqual(@as(usize, 2), cleanupStaleWindowsUpdateDirs(alloc, io, inst));
    try std.testing.expect(dirExists(io, keep_app));
    try std.testing.expect(!dirExists(io, stale_old));
    try std.testing.expect(!dirExists(io, stale_stage));
}

test "self-update security re-check: B1 full-disk copy, B2 emptied files, B3 stale journal, B4 on-disk downgrade, B5 full desktop Exec paths, asset path and empty binary" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Free space probe returns a sane non-zero value on Linux.
    const free_now = availableDiskBytes(alloc, ".") orelse return error.TestUnexpectedResult;
    try std.testing.expect(free_now > 0);

    // Download asset name with path traversal/separators must be rejected.
    try std.testing.expectError(error.InstallFailed, validateAssetFileName("../evil.tar.gz"));
    try std.testing.expectError(error.InstallFailed, validateAssetFileName("a/b.tar.gz"));
    try std.testing.expectError(error.InstallFailed, validateAssetFileName("a\\b.tar.gz"));
    try validateAssetFileName("verde-v0.2.0-linux-x86_64.tar.gz");

    // Build a valid 0.2.0 tarball containing verde-launch + both .desktop files.
    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    var tmp_pkg = std.testing.tmpDir(.{});
    defer tmp_pkg.cleanup();
    const pkg_root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/verde-v0.2.0-linux-x86_64", .{tmp_pkg.sub_path});
    defer alloc.free(pkg_root);
    try buildTestLinuxPrefix(alloc, io, pkg_root, "0.2.0");
    // Add launcher and both desktop entries with relative Exec= (as shipped inside real release tarballs).
    const app_dir = try std.fs.path.join(alloc, &.{ pkg_root, "share", "applications" });
    defer alloc.free(app_dir);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    const launch_src = try std.fs.path.join(alloc, &.{ pkg_root, "bin", "verde-launch" });
    defer alloc.free(launch_src);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = launch_src,
        .data = "#!/usr/bin/env sh\nscript_dir=\"$(dirname \"$0\")\"\nexec \"$script_dir/verde\" \"$@\"\n",
    });
    const d1 = try std.fs.path.join(alloc, &.{ app_dir, "verde.desktop" });
    defer alloc.free(d1);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = d1, .data = "[Desktop Entry]\nName=Verde\nExec=verde-launch\n" });
    const d2 = try std.fs.path.join(alloc, &.{ app_dir, "verde-url-handler.desktop" });
    defer alloc.free(d2);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = d2, .data = "[Desktop Entry]\nName=Open in Verde\nExec=verde links open %u\n" });

    const tar_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/{s}", .{ tmp_pkg.sub_path, asset_name });
    defer alloc.free(tar_path);
    const tar_parent = std.fs.path.dirname(pkg_root).?;
    const tar_res = try std.process.run(alloc, io, .{
        .argv = &.{ "tar", "-czf", tar_path, "-C", tar_parent, "verde-v0.2.0-linux-x86_64" },
    });
    defer alloc.free(tar_res.stdout);
    defer alloc.free(tar_res.stderr);
    try std.testing.expect(tar_res.term == .exited and tar_res.term.exited == 0);
    const tar_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tar_path, alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(tar_bytes);
    var sha_buf: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tar_bytes, &sha_buf, .{});
    const sums_text = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ std.fmt.bytesToHex(sha_buf, .lower), asset_name });
    defer alloc.free(sums_text);

    var server: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tar_bytes,
        .sums_bytes = sums_text,
    };
    try server.start();
    defer server.stop();
    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/asset.tar.gz", .{server.port});
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{server.port});
    defer alloc.free(sums_url);

    // B1: Pre-flight free space check fails cleanly with `.disk_full`, and copy-phase ENOSPC returns error without crashing.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b1", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su1: SelfUpdate = .{};
        defer su1.deinit();
        try su1.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_min_free_bytes_override = std.math.maxInt(u64),
        });
        su1.waitForCompletion();
        try std.testing.expectEqual(Failure.disk_full, su1.snapshot().failure.?);

        var su2: SelfUpdate = .{};
        defer su2.deinit();
        try su2.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_copy_disk_full_after_bytes = 4,
        });
        su2.waitForCompletion();
        try std.testing.expectEqual(Failure.disk_full, su2.snapshot().failure.?);
        const still_old = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(still_old);
        try std.testing.expectEqualStrings("verde-0.1.0\n", still_old);
    }

    // B2: Emptied staged files after a power cut MUST NOT be copied over a working install!
    // When staged files are emptied, recovery falls back to verified backup; if BOTH stage and
    // backup are emptied, recovery abandons the journal and leaves the working install untouched.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b2", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 3,
        });
        su.waitForCompletion();

        // Empty staged `bin/verde` -> SHA-256 mismatch -> must roll back to 0.1.0, never copy 0-byte file!
        const staged_verde = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", STAGE_DIR_NAME, "unpacked", "verde-v0.2.0-linux-x86_64", "bin", "verde" });
        defer alloc.free(staged_verde);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged_verde, .data = "" });
        try std.testing.expectEqual(RecoveryOutcome.rolled_back, recoverPendingUpdate(alloc, prefix));
        const rolled = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(rolled);
        try std.testing.expectEqualStrings("verde-0.1.0\n", rolled);

        // Now interrupt again and empty BOTH stage and backup -> must abandon journal and leave working 0.1.0 alone!
        var su_both: SelfUpdate = .{};
        defer su_both.deinit();
        try su_both.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 1,
        });
        su_both.waitForCompletion();
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged_verde, .data = "" });
        const backup_verde = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", BACKUP_DIR_NAME, "bin", "verde" });
        defer alloc.free(backup_verde);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = backup_verde, .data = "" });
        try std.testing.expectEqual(RecoveryOutcome.abandoned_incomplete, recoverPendingUpdate(alloc, prefix));
        const untouched = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(untouched);
        try std.testing.expectEqualStrings("verde-0.1.0\n", untouched);
    }

    // B3: Stale journal (0.1.0 -> 0.2.0) when 0.3.0 is now installed MUST be discarded without undoing 0.3.0.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b3", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 2,
        });
        su.waitForCompletion();

        // Simulate user installing 0.3.0 externally while the old 0.1.0->0.2.0 journal remains.
        try buildTestLinuxPrefix(alloc, io, prefix, "0.3.0");
        try std.testing.expectEqual(RecoveryOutcome.discarded_stale, recoverPendingUpdate(alloc, prefix));
        const still_030 = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(still_030);
        try std.testing.expectEqualStrings("verde-0.3.0\n", still_030);
    }

    // B4: Open window claiming current_version=0.1.0 offering 0.2.0 MUST refuse when disk already has 0.3.0.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b4", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.3.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Failure.downgrade_rejected, su.snapshot().failure.?);
        const still_030 = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(still_030);
        try std.testing.expectEqualStrings("verde-0.3.0\n", still_030);
    }

    // B5: Updated `.desktop` entries and `verde-launch` keep full absolute paths (work when prefix/bin is NOT in PATH).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/b5-not-in-path", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.ready_to_restart, su.snapshot().phase);

        const abs_prefix = try canonicalizePrefixAlloc(alloc, io, prefix);
        defer alloc.free(abs_prefix);
        const expected_launch = try std.fmt.allocPrint(alloc, "Exec=\"{s}/bin/verde-launch\"", .{abs_prefix});
        defer alloc.free(expected_launch);
        const expected_url = try std.fmt.allocPrint(alloc, "Exec=\"{s}/bin/verde\" links open %u", .{abs_prefix});
        defer alloc.free(expected_url);

        const desk1_path = try std.fs.path.join(alloc, &.{ abs_prefix, "share", "applications", "verde.desktop" });
        defer alloc.free(desk1_path);
        const desk1 = try std.Io.Dir.cwd().readFileAlloc(io, desk1_path, alloc, .limited(4096));
        defer alloc.free(desk1);
        try std.testing.expect(std.mem.indexOf(u8, desk1, expected_launch) != null);

        const desk2_path = try std.fs.path.join(alloc, &.{ abs_prefix, "share", "applications", "verde-url-handler.desktop" });
        defer alloc.free(desk2_path);
        const desk2 = try std.Io.Dir.cwd().readFileAlloc(io, desk2_path, alloc, .limited(4096));
        defer alloc.free(desk2);
        try std.testing.expect(std.mem.indexOf(u8, desk2, expected_url) != null);

        // Execute `verde-launch` with minimal PATH=/usr/bin:/bin (prefix/bin NOT on PATH).
        const launcher_abs = try std.fs.path.join(alloc, &.{ abs_prefix, "bin", "verde-launch" });
        defer alloc.free(launcher_abs);
        var min_env: std.process.Environ.Map = .init(alloc);
        defer min_env.deinit();
        try min_env.put("PATH", "/usr/bin:/bin");
        const run_res = try std.process.run(alloc, io, .{
            .argv = &.{launcher_abs},
            .environ_map = &min_env,
        });
        defer alloc.free(run_res.stdout);
        defer alloc.free(run_res.stderr);
        try std.testing.expectEqualStrings("verde-0.2.0\n", run_res.stdout);
    }

    // Small item: empty `bin/verde` in a release archive must be rejected.
    {
        var tmp_empty = std.testing.tmpDir(.{});
        defer tmp_empty.cleanup();
        const epkg = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/verde-v0.2.0-linux-x86_64", .{tmp_empty.sub_path});
        defer alloc.free(epkg);
        try buildTestLinuxPrefix(alloc, io, epkg, "0.2.0");
        const empty_bin = try std.fs.path.join(alloc, &.{ epkg, "bin", "verde" });
        defer alloc.free(empty_bin);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = empty_bin, .data = "" });

        const etar_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/{s}", .{ tmp_empty.sub_path, asset_name });
        defer alloc.free(etar_path);
        const eres = try std.process.run(alloc, io, .{
            .argv = &.{ "tar", "-czf", etar_path, "-C", std.fs.path.dirname(epkg).?, "verde-v0.2.0-linux-x86_64" },
        });
        defer alloc.free(eres.stdout);
        defer alloc.free(eres.stderr);
        const etar_bytes = try std.Io.Dir.cwd().readFileAlloc(io, etar_path, alloc, .limited(4 * 1024 * 1024));
        defer alloc.free(etar_bytes);
        var esha_buf: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(etar_bytes, &esha_buf, .{});
        const esums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ std.fmt.bytesToHex(esha_buf, .lower), asset_name });
        defer alloc.free(esums);
        var esrv: FakeReleaseServer = .{
            .allocator = alloc,
            .threaded = .init(alloc, .{}),
            .archive_bytes = etar_bytes,
            .sums_bytes = esums,
        };
        try esrv.start();
        defer esrv.stop();
        const e_asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/asset.tar.gz", .{esrv.port});
        defer alloc.free(e_asset_url);
        const e_sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{esrv.port});
        defer alloc.free(e_sums_url);

        const eprefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/eprefix", .{tmp_empty.sub_path});
        defer alloc.free(eprefix);
        try buildTestLinuxPrefix(alloc, io, eprefix, "0.1.0");

        var su_e: SelfUpdate = .{};
        defer su_e.deinit();
        try su_e.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = e_asset_url,
            .checksums_url = e_sums_url,
            .install_root_override = eprefix,
            .allow_loopback_http = true,
        });
        su_e.waitForCompletion();
        try std.testing.expectEqual(Failure.install_failed, su_e.snapshot().failure.?);
    }
}

test "U1: macOS bundle swap flushes new app files and dirs before exchange and deletes old app only after post-swap sync" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const app_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/apps", .{tmp.sub_path});
    defer alloc.free(app_dir);
    const live_app = try std.fs.path.join(alloc, &.{ app_dir, "Verde.app" });
    defer alloc.free(live_app);
    const sibling_new = try std.fs.path.join(alloc, &.{ app_dir, ".Verde.app.new" });
    defer alloc.free(sibling_new);

    const live_macos = try std.fs.path.join(alloc, &.{ live_app, "Contents", "MacOS" });
    defer alloc.free(live_macos);
    const new_macos = try std.fs.path.join(alloc, &.{ sibling_new, "Contents", "MacOS" });
    defer alloc.free(new_macos);
    try std.Io.Dir.cwd().createDirPath(io, live_macos);
    try std.Io.Dir.cwd().createDirPath(io, new_macos);

    const live_bin = try std.fs.path.join(alloc, &.{ live_macos, "verde" });
    defer alloc.free(live_bin);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = live_bin, .data = "old-app" });
    const new_bin = try std.fs.path.join(alloc, &.{ new_macos, "verde" });
    defer alloc.free(new_bin);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = new_bin, .data = "new-app" });

    const Recorder = struct {
        events: std.ArrayList(MacosSwapHooks.Event) = .empty,
        alloc: std.mem.Allocator,
        fn onEvent(ctx: ?*anyopaque, ev: MacosSwapHooks.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try self.events.append(self.alloc, ev);
        }
    };
    var rec: Recorder = .{ .alloc = alloc };
    defer rec.events.deinit(alloc);

    var exchanged_ok = false;
    try swapMacosAppBundle(alloc, io, app_dir, sibling_new, live_app, &exchanged_ok, .{
        .ctx = &rec,
        .on_event = Recorder.onEvent,
    });
    try std.testing.expect(exchanged_ok);

    // Must flush staged files, staged dirs, and app_dir BEFORE exchange,
    // and flush app_dir AFTER exchange BEFORE deleting the old app.
    var exchange_idx: ?usize = null;
    var post_sync_idx: ?usize = null;
    var delete_idx: ?usize = null;
    var synced_files_before: usize = 0;
    var synced_dirs_before: usize = 0;
    var synced_parent_before: usize = 0;
    for (rec.events.items, 0..) |ev, i| {
        switch (ev) {
            .sync_staged_file => if (exchange_idx == null) {
                synced_files_before += 1;
            },
            .sync_staged_dir => if (exchange_idx == null) {
                synced_dirs_before += 1;
            },
            .sync_parent_pre_swap => if (exchange_idx == null) {
                synced_parent_before += 1;
            },
            .exchange => exchange_idx = i,
            .sync_parent_post_swap => post_sync_idx = i,
            .delete_old => delete_idx = i,
        }
    }
    try std.testing.expect(synced_files_before >= 1);
    try std.testing.expect(synced_dirs_before >= 1);
    try std.testing.expect(synced_parent_before >= 1);
    try std.testing.expect(exchange_idx != null and post_sync_idx != null and delete_idx != null);
    try std.testing.expect(exchange_idx.? < post_sync_idx.?);
    try std.testing.expect(post_sync_idx.? < delete_idx.?);
    try std.testing.expect(!dirExists(io, sibling_new));
    const after_bin = try std.Io.Dir.cwd().readFileAlloc(io, live_bin, alloc, .limited(64));
    defer alloc.free(after_bin);
    try std.testing.expectEqualStrings("new-app", after_bin);

    // If post-swap parent dir sync fails, the old app backup MUST NOT be deleted.
    {
        try std.Io.Dir.cwd().createDirPath(io, new_macos);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = new_bin, .data = "newer-app" });
        const FailPostSync = struct {
            fn onEvent(_: ?*anyopaque, ev: MacosSwapHooks.Event) anyerror!void {
                if (ev == .sync_parent_post_swap) return error.InstallFailed;
            }
        };
        var exchanged_fail = false;
        try std.testing.expectError(error.InstallFailed, swapMacosAppBundle(alloc, io, app_dir, sibling_new, live_app, &exchanged_fail, .{
            .on_event = FailPostSync.onEvent,
        }));
        try std.testing.expect(exchanged_fail);
        // `sibling_new` now holds the previous app and MUST still be present on disk.
        try std.testing.expect(dirExists(io, sibling_new));
        const old_still_there = try std.Io.Dir.cwd().readFileAlloc(io, new_bin, alloc, .limited(64));
        defer alloc.free(old_still_there);
        try std.testing.expectEqualStrings("new-app", old_still_there);
    }

    // Through `executeMacosExchange` (real caller): if post-swap sync fails, its
    // `errdefer` MUST NOT delete `.Verde.app.new` (which now holds the old app).
    {
        var tmp2 = std.testing.tmpDir(.{});
        defer tmp2.cleanup();
        const apps2 = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/apps2", .{tmp2.sub_path});
        defer alloc.free(apps2);
        const ex2 = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/unpacked2", .{tmp2.sub_path});
        defer alloc.free(ex2);
        for ([_][]const u8{ apps2, ex2 }, [_][]const u8{ "0.1.0", "0.2.0" }) |d, v| {
            const c = try std.fs.path.join(alloc, &.{ d, "Verde.app", "Contents" });
            defer alloc.free(c);
            try std.Io.Dir.cwd().createDirPath(io, c);
            const p = try std.fs.path.join(alloc, &.{ c, "Info.plist" });
            defer alloc.free(p);
            const body = try std.fmt.allocPrint(alloc, "<key>CFBundleShortVersionString</key><string>{s}</string>", .{v});
            defer alloc.free(body);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = body });
        }
        const FailPost = struct {
            fn ev(_: ?*anyopaque, e: MacosSwapHooks.Event) anyerror!void {
                if (e == .sync_parent_post_swap) return error.InstallFailed;
            }
        };
        var su: SelfUpdate = .{};
        defer su.deinit();
        try std.testing.expectError(error.InstallFailed, executeMacosExchange(&su, alloc, io, apps2, ex2, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = "verde-v0.2.0-macos-arm64.zip",
            .asset_url = "https://example.invalid/a.zip",
            .checksums_url = "https://example.invalid/SHA256SUMS.txt",
            .skip_codesign_check = true,
        }, .{ .on_event = FailPost.ev }));
        const kept_old = try std.fs.path.join(alloc, &.{ apps2, ".Verde.app.new", "Contents", "Info.plist" });
        defer alloc.free(kept_old);
        try std.testing.expect(fileExists(io, kept_old));
    }
}

test "U5: rollback failure keeps journal and backup, and journal rejects foreign paths" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Part A: When swap fails with a non-disk-full error AND rollback also fails,
    // tx journal, backup, and stage MUST be preserved so startup recovery can recover.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/u5-rollback", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");
        // Also place user data under `share/verde/Native` to verify it is never touched.
        const user_data_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", "Native" });
        defer alloc.free(user_data_dir);
        try std.Io.Dir.cwd().createDirPath(io, user_data_dir);
        const user_db = try std.fs.path.join(alloc, &.{ user_data_dir, "chats.db" });
        defer alloc.free(user_db);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = user_db, .data = "user-chats-preserved" });

        const tgz = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
        defer alloc.free(tgz);
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
        const hex = std.fmt.bytesToHex(sha, .lower);
        const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
        const sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
        defer alloc.free(sums);

        var srv: FakeReleaseServer = .{
            .allocator = alloc,
            .threaded = .init(alloc, .{}),
            .archive_bytes = tgz,
            .sums_bytes = sums,
        };
        try srv.start();
        defer srv.stop();
        const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
        defer alloc.free(asset_url);
        const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
        defer alloc.free(sums_url);

        // Force swap to fail after step 2 with PermissionDenied (not ENOSPC) AND rollback to fail.
        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_fail_swap_after_step = 2,
            .test_fail_rollback = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su.snapshot().phase);
        try std.testing.expectEqual(@as(?Failure, .permission_denied), su.snapshot().failure);

        const tx_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", TX_FILENAME });
        defer alloc.free(tx_path);
        const backup_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", BACKUP_DIR_NAME });
        defer alloc.free(backup_dir);
        const stage_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", STAGE_DIR_NAME });
        defer alloc.free(stage_dir);
        try std.testing.expect(fileExists(io, tx_path));
        try std.testing.expect(dirExists(io, backup_dir));
        try std.testing.expect(dirExists(io, stage_dir));

        // Startup recovery can now finish forward cleanly, and user data is untouched.
        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix));
        const final_out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(final_out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", final_out);
        const db_after = try std.Io.Dir.cwd().readFileAlloc(io, user_db, alloc, .limited(64));
        defer alloc.free(db_after);
        try std.testing.expectEqualStrings("user-chats-preserved", db_after);
    }

    // Part B: A tampered journal naming a foreign folder MUST NEVER delete or copy from it.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/u5-foreign", .{tmp.sub_path});
        defer alloc.free(base);
        const prefix = try std.fs.path.join(alloc, &.{ base, "install" });
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.3.0");

        const foreign_dir = try std.fs.path.join(alloc, &.{ base, "user-documents" });
        defer alloc.free(foreign_dir);
        try std.Io.Dir.cwd().createDirPath(io, foreign_dir);
        const precious = try std.fs.path.join(alloc, &.{ foreign_dir, "important.txt" });
        defer alloc.free(precious);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = precious, .data = "keep-me" });

        // Case 1: stale journal naming foreign_dir as backup_dir.
        const tx_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", TX_FILENAME });
        defer alloc.free(tx_path);
        const tx_stale: LinuxTx = .{
            .schema_version = 2,
            .old_version = "0.1.0",
            .new_version = "0.2.0",
            .stage_pkg_dir = foreign_dir,
            .backup_dir = foreign_dir,
        };
        try writeTxFileAtomic(alloc, io, tx_path, tx_stale);
        // Clean 0.3.0 install puts the invalid foreign journal aside (renamed, never deleting foreign_dir).
        try std.testing.expectEqual(RecoveryOutcome.discarded_stale, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(fileExists(io, precious));

        // Case 2: matching-version journal naming foreign_dir with a real manifest of fake binaries.
        const foreign_pkg = try std.fs.path.join(alloc, &.{ base, "evil-pkg" });
        defer alloc.free(foreign_pkg);
        try buildTestLinuxPrefix(alloc, io, foreign_pkg, "9.9.9");
        var evil_manifest = try fsyncAndDigestTreeAlloc(alloc, io, foreign_pkg);
        defer freeOwnedManifest(alloc, &evil_manifest);
        var evil_wire: std.ArrayList(FileDigest) = .empty;
        defer evil_wire.deinit(alloc);
        for (evil_manifest.items) |*item| {
            try evil_wire.append(alloc, .{ .rel = item.rel, .size = item.size, .sha256 = &item.sha256 });
        }
        const tx_match: LinuxTx = .{
            .schema_version = 2,
            .old_version = "0.3.0",
            .new_version = "9.9.9",
            .stage_pkg_dir = foreign_pkg,
            .backup_dir = foreign_dir,
            .stage_files = evil_wire.items,
            .backup_files = evil_wire.items,
        };
        try writeTxFileAtomic(alloc, io, tx_path, tx_match);
        try std.testing.expectEqual(RecoveryOutcome.discarded_stale, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(fileExists(io, precious));
        // Live install MUST still be 0.3.0 (never copied from foreign_pkg!).
        const still_030 = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(still_030);
        try std.testing.expectEqualStrings("verde-0.3.0\n", still_030);

        // Case 3: `.verde-update-backup` replaced by a symlink to foreign_dir MUST NOT delete foreign_dir.
        const backup_link = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", BACKUP_DIR_NAME });
        defer alloc.free(backup_link);
        const abs_foreign = try canonicalizePrefixAlloc(alloc, io, foreign_dir);
        defer alloc.free(abs_foreign);
        try std.Io.Dir.cwd().symLink(io, abs_foreign, backup_link, .{});
        defer std.Io.Dir.cwd().deleteFile(io, backup_link) catch {};
        const tx_symlink: LinuxTx = .{
            .schema_version = 2,
            .old_version = "0.3.0",
            .new_version = "0.4.0",
            .stage_pkg_dir = backup_link,
            .backup_dir = backup_link,
        };
        try writeTxFileAtomic(alloc, io, tx_path, tx_symlink);
        try std.testing.expectEqual(RecoveryOutcome.discarded_stale, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(fileExists(io, precious));
    }
}

test "U7 and install ownership: Mac and Windows stay switched off, and npm/Homebrew/build/unowned installs are never overwritten" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // U7 + Mac gate: both macOS and Windows self-update stay off behind one constant each.
    try std.testing.expect(!ENABLE_MACOS_SELF_UPDATE);
    try std.testing.expect(!ENABLE_WINDOWS_SELF_UPDATE);
    try std.testing.expect(isSelfUpdateEnabledForOs(.linux));
    try std.testing.expect(!isSelfUpdateEnabledForOs(.macos));
    try std.testing.expect(!isSelfUpdateEnabledForOs(.windows));
    const win_probe = classifyInstallLayout(alloc, io, .windows, "C:\\Users\\alice\\AppData\\Local\\Programs\\Verde\\app\\Verde.exe", null);
    try std.testing.expectEqual(InstallEligibility.unsupported, win_probe.eligibility);
    const mac_probe = classifyInstallLayout(alloc, io, .macos, "/Applications/Verde.app/Contents/MacOS/verde-gui", null);
    try std.testing.expectEqual(InstallEligibility.unsupported, mac_probe.eligibility);

    // npm & Homebrew installs return copyable commands and are never self-updatable.
    const npm_probe = classifyInstallLayout(alloc, io, .linux, "/home/alice/.nvm/versions/node/v22/lib/node_modules/verde-app-linux-x64/bin/verde-gui", null);
    try std.testing.expectEqual(InstallEligibility.package_managed, npm_probe.eligibility);
    try std.testing.expectEqualStrings("npm install -g verde-app@latest", npm_probe.command.?);

    const brew_cask = classifyInstallLayout(alloc, io, .macos, "/opt/homebrew/Caskroom/verde/0.1.140/Verde.app/Contents/MacOS/verde-gui", null);
    try std.testing.expectEqual(InstallEligibility.package_managed, brew_cask.eligibility);
    try std.testing.expectEqualStrings("brew upgrade --cask verde", brew_cask.command.?);

    const brew_formula = classifyInstallLayout(alloc, io, .linux, "/home/linuxbrew/.linuxbrew/Cellar/verde/0.1.140/bin/verde-gui", null);
    try std.testing.expectEqual(InstallEligibility.package_managed, brew_formula.eligibility);
    try std.testing.expectEqualStrings("brew upgrade verde", brew_formula.command.?);

    // Build folders (`zig-out`) are never self-updatable.
    const build_probe = classifyInstallLayout(alloc, io, .linux, "/home/alice/dev/verde/zig-out/bin/verde-gui", null);
    try std.testing.expectEqual(InstallEligibility.build_folder, build_probe.eligibility);

    // Nix/Snap/Flatpak are never self-updatable.
    try std.testing.expectEqual(InstallEligibility.unsupported, classifyInstallLayout(alloc, io, .linux, "/nix/store/abc-verde/bin/verde-gui", null).eligibility);
    try std.testing.expectEqual(InstallEligibility.unsupported, classifyInstallLayout(alloc, io, .linux, "/snap/verde/current/bin/verde-gui", null).eligibility);

    // Linux prefix without `share/verde/VERSION` is refused; with `share/verde/VERSION` is `.self_updatable`.
    if (builtin.os.tag == .linux) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/own", .{tmp.sub_path});
        defer alloc.free(base);

        const no_stamp_bin = try std.fs.path.join(alloc, &.{ base, "custom", "bin" });
        defer alloc.free(no_stamp_bin);
        try std.Io.Dir.cwd().createDirPath(io, no_stamp_bin);
        const no_stamp_exe = try std.fs.path.join(alloc, &.{ no_stamp_bin, "verde-gui" });
        defer alloc.free(no_stamp_exe);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = no_stamp_exe, .data = "stub" });
        try std.testing.expectEqual(InstallEligibility.unsupported, classifyInstallLayout(alloc, io, .linux, no_stamp_exe, null).eligibility);

        const valid_prefix = try std.fs.path.join(alloc, &.{ base, "valid" });
        defer alloc.free(valid_prefix);
        try buildTestLinuxPrefix(alloc, io, valid_prefix, "0.1.0");
        const valid_exe = try std.fs.path.join(alloc, &.{ valid_prefix, "bin", "verde-gui" });
        defer alloc.free(valid_exe);
        try std.testing.expectEqual(InstallEligibility.self_updatable, classifyInstallLayout(alloc, io, .linux, valid_exe, null).eligibility);
    }
}

test "R2: Try again under lock recovers interrupted update first and keeps journal/backup/stage on failure" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tgz = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
    defer alloc.free(tgz);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    const sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
    defer alloc.free(sums);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz,
        .sums_bytes = sums,
    };
    try srv.start();
    defer srv.stop();
    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // Case 1: Swap fails at step 3 + rollback fails, then Try again hits disk full.
    // Try again MUST NOT wipe stage/backup/journal; once space returns, recovery finishes cleanly.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/r2-full", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su1: SelfUpdate = .{};
        defer su1.deinit();
        try su1.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_fail_swap_after_step = 3,
            .test_fail_rollback = true,
        });
        su1.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su1.snapshot().phase);

        // Try again while disk is still full (copy fails after 1 byte).
        var su2: SelfUpdate = .{};
        defer su2.deinit();
        try su2.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_copy_disk_full_after_bytes = 1,
        });
        su2.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su2.snapshot().phase);

        const tx_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", TX_FILENAME });
        defer alloc.free(tx_path);
        const backup_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", BACKUP_DIR_NAME });
        defer alloc.free(backup_dir);
        const stage_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", STAGE_DIR_NAME });
        defer alloc.free(stage_dir);
        try std.testing.expect(fileExists(io, tx_path));
        try std.testing.expect(dirExists(io, backup_dir));
        try std.testing.expect(dirExists(io, stage_dir));

        // Space is back: next startup recovers cleanly with zero mixed files.
        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix));
        const out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", out);
    }

    // Case 2: Swap fails at step 3 + rollback fails, then Try again succeeds cleanly.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/r2-ok", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su1: SelfUpdate = .{};
        defer su1.deinit();
        try su1.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .test_fail_swap_after_step = 3,
            .test_fail_rollback = true,
        });
        su1.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su1.snapshot().phase);

        // Try again with space available finishes the pending 0.2.0 update cleanly.
        var su2: SelfUpdate = .{};
        defer su2.deinit();
        try su2.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su2.waitForCompletion();
        try std.testing.expectEqual(Phase.ready_to_restart, su2.snapshot().phase);
        const out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", out);
    }
}

test "R3: interrupted update recovers when share or share/verde is a symlink and path check failure keeps journal" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tgz = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
    defer alloc.free(tgz);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    const sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
    defer alloc.free(sums);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz,
        .sums_bytes = sums,
    };
    try srv.start();
    defer srv.stop();
    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // 1. `~/.local/share` symlinked to another directory/disk.
    for ([_][]const u8{ "share-link", "verde-link" }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const rel_base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer alloc.free(rel_base);
        const base = try canonicalizePrefixAlloc(alloc, io, rel_base);
        defer alloc.free(base);
        const prefix = try std.fs.path.join(alloc, &.{ base, "local" });
        defer alloc.free(prefix);
        const disk = try std.fs.path.join(alloc, &.{ base, "disk" });
        defer alloc.free(disk);
        try std.Io.Dir.cwd().createDirPath(io, disk);
        if (std.mem.eql(u8, kind, "share-link")) {
            try std.Io.Dir.cwd().createDirPath(io, prefix);
            const share_link = try std.fs.path.join(alloc, &.{ prefix, "share" });
            defer alloc.free(share_link);
            try std.Io.Dir.cwd().symLink(io, disk, share_link, .{});
        } else {
            const share_dir = try std.fs.path.join(alloc, &.{ prefix, "share" });
            defer alloc.free(share_dir);
            try std.Io.Dir.cwd().createDirPath(io, share_dir);
            const verde_link = try std.fs.path.join(alloc, &.{ share_dir, "verde" });
            defer alloc.free(verde_link);
            try std.Io.Dir.cwd().symLink(io, disk, verde_link, .{});
        }
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 3,
        });
        su.waitForCompletion();

        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix));
        const out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", out);
    }

    // 2. When a journal fails path validation on a MIXED install, never delete the journal file or touch the foreign dir.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/keep-tx", .{tmp.sub_path});
        defer alloc.free(base);
        const prefix = try std.fs.path.join(alloc, &.{ base, "local" });
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");
        // Make the install genuinely mixed (`bin/verde-daemon` reports 0.2.0 while VERSION is 0.1.0).
        const daemon_bin = try std.fs.path.join(alloc, &.{ prefix, "bin", "verde-daemon" });
        defer alloc.free(daemon_bin);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = daemon_bin, .data = "#!/bin/sh\necho gui-0.2.0\n" });
        const foreign = try std.fs.path.join(alloc, &.{ base, "foreign" });
        defer alloc.free(foreign);
        try std.Io.Dir.cwd().createDirPath(io, foreign);

        const tx_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", TX_FILENAME });
        defer alloc.free(tx_path);
        const tx: LinuxTx = .{
            .schema_version = 2,
            .old_version = "0.1.0",
            .new_version = "0.2.0",
            .stage_pkg_dir = foreign,
            .backup_dir = foreign,
        };
        try writeTxFileAtomic(alloc, io, tx_path, tx);
        try std.testing.expectEqual(RecoveryOutcome.invalid_journal, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(fileExists(io, tx_path));
        try std.testing.expect(dirExists(io, foreign));
    }
}

test "N1: package with extra file in bin/ and extra library installs, survives cuts at every step, and removes new files on rollback" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Build a 0.2.0 tarball containing extra `bin/verde-helper`, `bin/libextra.so`, and `lib/libsidecar.so`.
    var tmp_pkg = std.testing.tmpDir(.{});
    defer tmp_pkg.cleanup();
    const pkg_parent = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp_pkg.sub_path});
    defer alloc.free(pkg_parent);
    const pkg_name = "verde-v0.2.0-linux-x86_64";
    const pkg_dir = try std.fs.path.join(alloc, &.{ pkg_parent, pkg_name });
    defer alloc.free(pkg_dir);
    try buildTestLinuxPrefix(alloc, io, pkg_dir, "0.2.0");

    const extra_files = [_]struct { rel: []const u8, body: []const u8, mode: std.c.mode_t }{
        .{ .rel = "bin/verde-helper", .body = "#!/bin/sh\necho helper-0.2.0\n", .mode = 0o755 },
        .{ .rel = "bin/libextra.so", .body = "ELF-extra-lib-0.2.0", .mode = 0o755 },
        .{ .rel = "lib/libsidecar.so", .body = "ELF-sidecar-lib-0.2.0", .mode = 0o755 },
    };
    for (extra_files) |ef| {
        const p = try std.fs.path.join(alloc, &.{ pkg_dir, ef.rel });
        defer alloc.free(p);
        if (std.fs.path.dirname(p)) |par| try std.Io.Dir.cwd().createDirPath(io, par);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = ef.body });
        const pz = try alloc.dupeSentinel(u8, p, 0);
        defer alloc.free(pz);
        _ = std.c.chmod(pz.ptr, ef.mode);
    }

    const asset_name = "verde-v0.2.0-linux-x86_64.tar.gz";
    const tar_path = try std.fs.path.join(alloc, &.{ pkg_parent, asset_name });
    defer alloc.free(tar_path);
    const tar_res = try std.process.run(alloc, io, .{
        .argv = &.{ "tar", "-czf", tar_path, "-C", pkg_parent, pkg_name },
    });
    defer alloc.free(tar_res.stdout);
    defer alloc.free(tar_res.stderr);
    try std.testing.expect(tar_res.term == .exited and tar_res.term.exited == 0);
    const tgz = try std.Io.Dir.cwd().readFileAlloc(io, tar_path, alloc, .limited(8 * 1024 * 1024));
    defer alloc.free(tgz);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz, &sha, .{});
    const hex = std.fmt.bytesToHex(sha, .lower);
    const sums = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex, asset_name });
    defer alloc.free(sums);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz,
        .sums_bytes = sums,
    };
    try srv.start();
    defer srv.stop();
    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_name });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // 1. Normal update installs all extra files with expected content & executable mode.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/n1-ok", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su.waitForCompletion();
        try std.testing.expectEqual(Phase.ready_to_restart, su.snapshot().phase);

        for (extra_files) |ef| {
            const dst = try std.fs.path.join(alloc, &.{ prefix, ef.rel });
            defer alloc.free(dst);
            const got = try std.Io.Dir.cwd().readFileAlloc(io, dst, alloc, .limited(256));
            defer alloc.free(got);
            try std.testing.expectEqualStrings(ef.body, got);
        }
    }

    // 2. Cut at every step 0..=5 -> mid-cut bin/verde starts, next start finishes forward with all extra files.
    for (0..6) |cut_step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/n1-cut-{d}", .{ tmp.sub_path, cut_step });
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = cut_step,
        });
        su.waitForCompletion();

        const mid = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(mid);
        try std.testing.expect(std.mem.eql(u8, mid, "verde-0.1.0\n") or std.mem.eql(u8, mid, "verde-0.2.0\n"));

        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix));
        for (extra_files) |ef| {
            const dst = try std.fs.path.join(alloc, &.{ prefix, ef.rel });
            defer alloc.free(dst);
            try std.testing.expect(fileExists(io, dst));
        }
    }

    // 3. Rollback (cut after step 4 + stage lost) restores 0.1.0 AND removes all newly added files.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/n1-rb", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 4,
        });
        su.waitForCompletion();

        const stage_dir = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", STAGE_DIR_NAME });
        defer alloc.free(stage_dir);
        try std.Io.Dir.cwd().deleteTree(io, stage_dir);

        try std.testing.expectEqual(RecoveryOutcome.rolled_back, recoverPendingUpdate(alloc, prefix));
        const out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.1.0\n", out);
        for (extra_files) |ef| {
            const dst = try std.fs.path.join(alloc, &.{ prefix, ef.rel });
            defer alloc.free(dst);
            try std.testing.expect(!fileExists(io, dst));
        }
    }

    // 4. Package containing a symlink inside `bin/` is refused cleanly.
    {
        var tmp_sym = std.testing.tmpDir(.{});
        defer tmp_sym.cleanup();
        const sym_pkg = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/sym-pkg", .{tmp_sym.sub_path});
        defer alloc.free(sym_pkg);
        try buildTestLinuxPrefix(alloc, io, sym_pkg, "0.2.0");
        const bad_link = try std.fs.path.join(alloc, &.{ sym_pkg, "bin", "sneaky-link" });
        defer alloc.free(bad_link);
        try std.Io.Dir.cwd().symLink(io, "verde", bad_link, .{});
        try std.testing.expectError(error.InstallFailed, validateLinuxPackageTreeRecursive(alloc, io, sym_pkg, ""));
    }
}

test "N2: moved install folder recovers beside journal, damaged journal with mixed files gives install command, and clean reinstall puts journal aside" {
    if (builtin.os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tgz_020 = try buildTestTarGzBytesAlloc(alloc, io, "0.2.0");
    defer alloc.free(tgz_020);
    var sha2: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tgz_020, &sha2, .{});
    const hex2 = std.fmt.bytesToHex(sha2, .lower);
    const asset_020 = "verde-v0.2.0-linux-x86_64.tar.gz";
    const sums_020 = try std.fmt.allocPrint(alloc, "{s}  {s}\n", .{ &hex2, asset_020 });
    defer alloc.free(sums_020);

    var srv: FakeReleaseServer = .{
        .allocator = alloc,
        .threaded = .init(alloc, .{}),
        .archive_bytes = tgz_020,
        .sums_bytes = sums_020,
    };
    try srv.start();
    defer srv.stop();
    const asset_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/{s}", .{ srv.port, asset_020 });
    defer alloc.free(asset_url);
    const sums_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/SHA256SUMS.txt", .{srv.port});
    defer alloc.free(sums_url);

    // Case A: Whole install folder renamed mid-swap -> recovery finds stage/backup beside journal and finishes cleanly.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const rel_base = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer alloc.free(rel_base);
        const base = try canonicalizePrefixAlloc(alloc, io, rel_base);
        defer alloc.free(base);
        const prefix1 = try std.fs.path.join(alloc, &.{ base, "local1" });
        defer alloc.free(prefix1);
        const prefix2 = try std.fs.path.join(alloc, &.{ base, "local2" });
        defer alloc.free(prefix2);
        try buildTestLinuxPrefix(alloc, io, prefix1, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_020,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix1,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 3,
        });
        su.waitForCompletion();

        try std.Io.Dir.rename(std.Io.Dir.cwd(), prefix1, std.Io.Dir.cwd(), prefix2, io);
        try std.testing.expectEqual(RecoveryOutcome.finished_forward, recoverPendingUpdate(alloc, prefix2));
        const out = try runStubVerdeAlloc(alloc, io, prefix2);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", out);
    }

    // Case B + C: Damaged journal with MIXED files -> plain reinstall message with command;
    // then clean reinstall puts damaged journal aside (renamed, not deleted) and update proceeds.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const prefix = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/n2-damaged", .{tmp.sub_path});
        defer alloc.free(prefix);
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.0");

        var su: SelfUpdate = .{};
        defer su.deinit();
        try su.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_020,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
            .stop_after_exchange_step = 3,
        });
        su.waitForCompletion();

        // Corrupt journal (cut in half) while files are mixed (daemon=0.2.0, verde=0.1.0, VERSION=0.1.0).
        const tx_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde", TX_FILENAME });
        defer alloc.free(tx_path);
        const raw_tx = try std.Io.Dir.cwd().readFileAlloc(io, tx_path, alloc, .limited(4 * 1024 * 1024));
        defer alloc.free(raw_tx);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tx_path, .data = raw_tx[0 .. raw_tx.len / 2] });

        // Recovery sees mixed files + damaged journal -> refuses to discard journal.
        try std.testing.expectEqual(RecoveryOutcome.invalid_journal, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(fileExists(io, tx_path));

        // Update attempt tells user plainly how to reinstall with the copyable command.
        var su_mixed: SelfUpdate = .{};
        defer su_mixed.deinit();
        try su_mixed.start(alloc, .{
            .current_version = "0.1.0",
            .target_version = "0.2.0",
            .asset_name = asset_020,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su_mixed.waitForCompletion();
        try std.testing.expectEqual(Phase.failed, su_mixed.snapshot().phase);
        const plain = su_mixed.snapshot().failure.?.plainSentence();
        try std.testing.expect(std.mem.indexOf(u8, plain, "https://verdeai.dev/install.sh") != null);

        // Now install a clean 0.1.5 version (simulating the user running install.sh).
        try buildTestLinuxPrefix(alloc, io, prefix, "0.1.5");
        // Recovery sees every program file belongs to clean 0.1.5 -> renames old journal aside (NOT deleted!).
        try std.testing.expectEqual(RecoveryOutcome.discarded_stale, recoverPendingUpdate(alloc, prefix));
        try std.testing.expect(!fileExists(io, tx_path));
        // Confirm an `.aside-` copy of the old journal exists in `share/verde`.
        const sv_path = try std.fs.path.join(alloc, &.{ prefix, "share", "verde" });
        defer alloc.free(sv_path);
        var sv_dir = try std.Io.Dir.cwd().openDir(io, sv_path, .{ .iterate = true });
        defer sv_dir.close(io);
        var found_aside = false;
        var it = sv_dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, TX_FILENAME ++ ".aside-")) found_aside = true;
        }
        try std.testing.expect(found_aside);

        // And now updating 0.1.5 -> 0.2.0 succeeds!
        var su_ok: SelfUpdate = .{};
        defer su_ok.deinit();
        try su_ok.start(alloc, .{
            .current_version = "0.1.5",
            .target_version = "0.2.0",
            .asset_name = asset_020,
            .asset_url = asset_url,
            .checksums_url = sums_url,
            .install_root_override = prefix,
            .allow_loopback_http = true,
        });
        su_ok.waitForCompletion();
        try std.testing.expectEqual(Phase.ready_to_restart, su_ok.snapshot().phase);
        const final_out = try runStubVerdeAlloc(alloc, io, prefix);
        defer alloc.free(final_out);
        try std.testing.expectEqualStrings("verde-0.2.0\n", final_out);
    }
}
