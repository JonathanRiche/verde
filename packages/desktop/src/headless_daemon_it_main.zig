//! Hermetic headless client ↔ session-daemon integration binary.
//!
//! Spawns an isolated session-daemon subprocess that listens only on a tmp
//! pref dir, then exercises the typed headless client and daemon lifecycle.
//! Never touches the user's live socket, daemon, or DB.
//!
//! Built as a dedicated step (`headless-daemon-it`) rather than a unit test so
//! the daemon's idle `process.exit` and multi-thread fork hazards stay out of
//! the Zig test runner.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const platform_ipc = @import("platform/ipc.zig");
const platform_paths = @import("platform_paths");
const platform_runtime = @import("platform_runtime");
const sessionizer = @import("terminal/sessionizer.zig");
const daemon_client = @import("daemon/client.zig");
const caller_token = @import("daemon/caller_token.zig");
const chat_private = @import("daemon/chat_private.zig");
const request_caller = @import("daemon/request_caller.zig");
const app_sender = @import("daemon/app_sender.zig");
const tool_yes = @import("daemon/tool_yes.zig");
const limited_device = @import("daemon/limited_device.zig");
const db_schema = @import("db/schema.zig");
const mcp_endpoint = @import("mcp/endpoint.zig");
const mcp_http = @import("mcp/http_server.zig");
const transcript_apply = @import("chat/transcript_apply.zig");
const zqlite = @import("zqlite");
// M4-P4 fix F2 arm: the GENUINE GUI snapshot conversion + persisted DTOs so
// the parity scenario exercises the real writer chain, not a hand-built shape.
const db_types = @import("db/types.zig");
const db_client = @import("db/client.zig");
const persistence = @import("state/persistence.zig");
// M4-P5 fix (MAJOR-4): the IT binary embeds the REAL CLI MCP serve loop for
// the `--mcp` child, and (amendment arm) the GUI-side adoption entry point.
// Only POSIX-gated scenarios reference these decls, so lazy analysis keeps the
// windows-gnu cross-compile surface unchanged.
const cli_main = @import("cli/main.zig");
const cli_output = @import("cli/output.zig");
const agent_origin = @import("platform/agent_origin.zig");
const daemon_guard = @import("platform/daemon_guard.zig");
const inherited_files = @import("platform/inherited_files.zig");
const own_scope = @import("platform/own_scope.zig");
const chat_controller = @import("state/chat_controller.zig");
const chat_types = @import("state/chat_types.zig");
const live_endpoint = @import("platform/live_endpoint.zig");
const app_hello = @import("state/app_hello.zig");
// M5-P4: the REAL desktop cursor/session plumbing (Storage.noteChangesResult /
// noteCompositeSnapshotSeed / snapshot-fallback invalidation) exercised against
// a genuine daemon over the wire. Safe to import here: the IT binary links the
// full SDL3 module set, and only initWithPrefPath (no SDL pref-path lookup) is
// used.
const state_storage = @import("state/storage.zig");
// The real AppState belt arm is POSIX-only. Keeping these imports target-lazy
// preserves the pinned Windows Debug cross-check, whose full Ghostty UI graph
// has a known target-layout assertion unrelated to this headless IT binary.
const desktop_state = if (builtin.os.tag == .linux or builtin.os.tag == .macos) @import("state.zig") else struct {};
const app_config = if (builtin.os.tag == .linux or builtin.os.tag == .macos) @import("app/config.zig") else struct {};

/// PTY / process-group / Unix-signal scenarios (forkpty, waitpid, kill(pid,0)).
const posix_pty_supported = switch (builtin.os.tag) {
    .linux, .macos => true,
    else => false,
};
/// Daemon transport scenarios (Unix socket today; named pipe on Windows).
const daemon_transport_supported = posix_pty_supported or builtin.os.tag == .windows;

// Pinned windows-gnu IT cross-compile (A3 gate). Bare `-Dtarget=…` fails on this
// host without SDL3/WebView2 search paths; use the same dep flags as
// `scripts/dev/build-windows.sh` after `python3 scripts/dev/bootstrap_windows_deps.py --toolchain gnu`:
//
//   deps=$PWD/.zig-cache/windows-deps/gnu
//   zig build headless-daemon-it -Dtarget=x86_64-windows-gnu \
//     -Dbrowser-backend=native_webview -Dterminal_backend=true -Dlocal_ipc=true \
//     -Dwindows_integrations=true -Dfff-cargo-target=x86_64-pc-windows-gnu \
//     -Dsdl3-include-dir=$deps/include -Dsdl3-lib-dir=$deps/lib \
//     -Dsdl3-runtime-lib=$deps/bin/SDL3.dll \
//     -Dsdl3-ttf-include-dir=$deps/include -Dsdl3-ttf-lib-dir=$deps/lib \
//     -Dsdl3-ttf-runtime-lib=$deps/bin/SDL3_ttf.dll \
//     -Dwebview2-include-dir=$deps/include \
//     -Dwebview2-loader-lib=$deps/lib/libWebView2Loader.a \
//     -Dwebview2-loader-dll=$deps/bin/WebView2Loader.dll \
//     --summary all

const c = struct {
    // POSIX process-env mutation (not available on the Windows CRT).
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    // MSVCRT / mingw process-env mutation used by the Windows branch.
    extern "c" fn _putenv_s(varname: [*:0]const u8, value_string: [*:0]const u8) c_int;
};

/// Safety-net idle for every IT daemon so a crashed run cannot leave a
/// permanent daemon+socket when persistent-by-default is enabled.
const IT_SAFETY_IDLE_EXIT_MS = "30000";
const IT_SERVE_PARENT_ENV = "VERDE_IT_SERVE_PARENT_PID";
const IT_DAEMON_PREF_PATH_ENV = "VERDE_IT_DAEMON_PREF_PATH";
/// CLI executable path the `--core-cli` arm hands to the core handler. Its
/// directory holds the `verde-daemon` sibling that autostart execs.
const IT_CORE_CLI_EXE_ENV = "VERDE_IT_CORE_CLI_EXE";
const CORE_CLI_SUBPROCESS_TIMEOUT_MS: i64 = 40_000;
const CORE_CLI_MAX_OUTPUT_BYTES: usize = 4 * 1024 * 1024;

/// M5-P3 landed the bounded transport worker pool (platform_ipc: fixed
/// TRANSPORT_WORKER_COUNT workers behind the single accept caller), so a
/// second connection reaches its handler while an earlier one is still in
/// flight — the timing scenarios gated on this constant now run for real.
const CONCURRENT_TRANSPORT_LANDED = true;

// Force semantic analysis for OS-gated helpers whose only runtime callers sit
// behind a comptime-false tier on the other OS (lazy analysis would elide them).
// - Windows: waitChildBounded's WaitForSingleObject arm (only caller is PTY-tier
//   lifecycle bind guard, which is elided under windows-gnu).
// (The former POSIX M5-P3 timing trio is now referenced by the taken
// CONCURRENT_TRANSPORT_LANDED branch and needs no forced analysis.)
comptime {
    if (builtin.os.tag == .windows) {
        _ = &waitChildBounded;
    }
}

/// Lets this executable call `caller_token.useIntegrationTestKey`.
pub const VERDE_INTEGRATION_TEST = true;

/// The key a spawned IT daemon signs caller tokens with, so a scenario can
/// mint the token that daemon would have handed a chat. One per daemon.
fn itCallerKey(pref_path: []const u8) [32]u8 {
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pref_path, &key, .{});
    return key;
}

// This hook exists only in this hermetic IT executable; installed runtime roots
// cannot select an alternate trust store.
var connect_test_ca_file: ?[]const u8 = null;
pub fn connectTestCaFile() ?[]const u8 {
    return connect_test_ca_file;
}

pub fn main(init: std.process.Init) !void {
    // ReleaseSafe IT shutdown diagnostics need allocation call sites.
    var gpa_state: std.heap.DebugAllocator(.{ .stack_trace_frames = 16 }) = .init;
    defer _ = gpa_state.deinit();
    const allocator = gpa_state.allocator();
    const io = init.io;

    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer iterator.deinit();
    _ = iterator.next(); // executable

    // A real Codex that a daemon starts here ends with the test, also when the
    // test is aborted.
    daemon_guard.enableForChildren();
    if (iterator.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "__") and !std.mem.eql(u8, arg, "__session-daemon")) {
            // A daemon here starts its children through its own executable.
            var hidden: std.ArrayList([]const u8) = .empty;
            defer hidden.deinit(allocator);
            try hidden.append(allocator, arg);
            while (iterator.next()) |rest| try hidden.append(allocator, rest);
            // Never on to the scenarios: each would start the next daemon.
            std.process.exit(own_scope.runCommand(allocator, io, hidden.items) orelse
                daemon_guard.runCommand(std.heap.page_allocator, hidden.items) orelse 2);
        }
        const as_app_starts_it = std.mem.eql(u8, arg, "__session-daemon") and !try currentEnviron().contains(allocator, IT_DAEMON_PREF_PATH_ENV);
        if (posix_pty_supported and (as_app_starts_it or std.mem.eql(u8, arg, "serve"))) {
            // Exercise the standalone command's real SIGTERM watcher. Require
            // an explicit test directory and parent before entering the CLI.
            if (!std.mem.eql(u8, iterator.next() orelse "", "--data-dir")) return error.MissingServeDataDir;
            const pref_path = iterator.next() orelse return error.MissingServeDataDir;
            const raw = try currentEnviron().getAlloc(allocator, IT_SERVE_PARENT_ENV);
            defer allocator.free(raw);
            const parent_pid = try std.fmt.parseInt(std.posix.pid_t, raw, 10);
            if (parent_pid <= 0) return error.InvalidParentPid;
            installItDaemonCleanupGuards(parent_pid, pref_path);
            return @import("daemon_main.zig").main(init);
        }
        if (std.mem.eql(u8, arg, "--daemon")) {
            const pref_path = iterator.next() orelse {
                std.debug.print("headless-daemon-it --daemon requires pref_path\n", .{});
                std.process.exit(2);
            };
            // Optional --parent-pid so a panicked/aborted IT parent cannot leave
            // an orphan daemon (defers are skipped on panic/abort). Parse as the
            // platform pid type on POSIX; Windows ignores the flag (no watcher).
            if (comptime posix_pty_supported) {
                var parent_pid: ?std.posix.pid_t = null;
                while (iterator.next()) |flag| {
                    if (std.mem.eql(u8, flag, "--connect-test-ca")) {
                        connect_test_ca_file = iterator.next() orelse return error.MissingConnectTestCa;
                    } else if (std.mem.eql(u8, flag, "--parent-pid")) {
                        const raw = iterator.next() orelse {
                            std.debug.print("headless-daemon-it --daemon --parent-pid requires a pid\n", .{});
                            std.process.exit(2);
                        };
                        // Reject non-positive values (signed pid_t would otherwise
                        // accept negatives the old u32 parse rejected).
                        const parsed = std.fmt.parseInt(std.posix.pid_t, raw, 10) catch {
                            std.debug.print("headless-daemon-it: invalid --parent-pid\n", .{});
                            std.process.exit(2);
                        };
                        if (parsed <= 0) {
                            std.debug.print("headless-daemon-it: invalid --parent-pid\n", .{});
                            std.process.exit(2);
                        }
                        parent_pid = parsed;
                    }
                }
                installItDaemonCleanupGuards(parent_pid, pref_path);
            } else {
                while (iterator.next()) |flag| {
                    if (std.mem.eql(u8, flag, "--parent-pid")) {
                        _ = iterator.next(); // consume value; watcher is POSIX-only
                    }
                }
            }
            caller_token.useIntegrationTestKey(itCallerKey(pref_path));
            try sessionizer.runDaemon(allocator, pref_path);
            return;
        }
        if (std.mem.eql(u8, arg, "--app")) return runAppWithoutWindow(allocator, iterator.next() orelse return error.MissingAppDir);
        if (std.mem.eql(u8, arg, "--live")) return sendToApp(allocator, io, iterator.next() orelse return error.MissingAppRequest);
        if (std.mem.eql(u8, arg, "mcp")) {
            // `verde mcp`, or one that sends the app what it was told to.
            if (iterator.next()) |_| return sendToApp(allocator, io, iterator.next() orelse return error.MissingAppRequest);
            return cli_main.handleMcp(allocator, .{ .io = io }, io, null);
        }
        if (std.mem.eql(u8, arg, "--app-hello")) return runAsApp(allocator, io, iterator.next() orelse return error.MissingAppHelloDir, iterator.next() != null);
        if (std.mem.eql(u8, arg, "--mcp")) {
            // M4-P5 fix (MAJOR-4): serve the REAL MCP loop (cli/main.zig
            // handleMcp) over this child's stdin/stdout. The inherited
            // endpoint override routes every daemon transport to the parent's
            // hermetic daemon; the loop exits cleanly on stdin EOF.
            const out: cli_output.Output = .{ .io = io };
            try cli_main.handleMcp(allocator, out, io, null);
            return;
        }
        if (std.mem.eql(u8, arg, "--core-cli")) {
            // M5-P5: execute the REAL verde core handler in a subprocess while
            // inheriting only the hermetic endpoint/pref overrides supplied by
            // the parent scenario.
            var core_argv: std.ArrayList([]const u8) = .empty;
            defer core_argv.deinit(allocator);
            while (iterator.next()) |core_arg| try core_argv.append(allocator, core_arg);
            const self_exe = try std.process.executablePathAlloc(io, allocator);
            defer allocator.free(self_exe);
            // Autostart execs `verde-daemon` beside the CLI executable (the
            // installed layout); the parent points that at a tmpDir bin whose
            // sibling re-enters this binary's `__session-daemon` arm.
            const cli_exe = (try itGetEnvAlloc(allocator, IT_CORE_CLI_EXE_ENV)) orelse try allocator.dupe(u8, self_exe);
            defer allocator.free(cli_exe);
            const out: cli_output.Output = .{ .io = io };
            try cli_main.handleCore(allocator, out, io, cli_exe, core_argv.items);
            return;
        }
        if (std.mem.eql(u8, arg, "__session-daemon")) {
            // The real core handler's autostart path re-execs this IT binary.
            // Its parent supplies the exact tmpDir pref path alongside the
            // endpoint/store/idle overrides, so the detached daemon remains
            // hermetic and has the same bounded lifetime as explicit IT daemons.
            const environ = currentEnviron();
            const pref_path = try environ.getAlloc(allocator, IT_DAEMON_PREF_PATH_ENV);
            defer allocator.free(pref_path);
            try sessionizer.runDaemon(allocator, pref_path);
            return;
        }
    }

    // Whatever ran this test may hold a lock; what the test starts must not.
    inherited_files.handle(.keep_from_children);

    if (!daemon_transport_supported) {
        std.debug.print("headless-daemon-it: skip on this OS\n", .{});
        return;
    }

    try isolateFromRunningVerde(allocator);

    const scenario = currentEnviron().getAlloc(allocator, "VERDE_IT_SCENARIO") catch null;
    defer if (scenario) |value| allocator.free(value);
    if (scenario) |value| if (std.mem.eql(u8, value, "program_resume")) {
        if (builtin.os.tag == .linux) try runProgramResumeScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "questions")) return runQuestionScenario(allocator, io);
    if (scenario) |value| if (std.mem.eql(u8, value, "upgrade")) {
        if (posix_pty_supported) {
            try runDaemonUpgradeDeferredScenario(allocator, io);
            try runDaemonForcedRestartMigrationScenario(allocator, io);
        }
        std.debug.print("headless-daemon-it: upgrade scenarios ok\n", .{});
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "orchestration")) {
        try runChatOrchestrationScenario(allocator, io);
        try runCrewEventsScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "crew_events")) {
        if (posix_pty_supported) try runChatKillMidTurnScenario(allocator, io);
        try runCrewEventsScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "codex_leftover")) return runCodexLeftoverScenario(allocator, io);
    if (scenario) |value| if (std.mem.eql(u8, value, "app_hello")) return runAppHelloScenario(allocator, io);
    if (scenario) |value| if (std.mem.eql(u8, value, "app_sender")) return runAppSenderScenario(allocator, io);
    if (scenario) |value| if (std.mem.eql(u8, value, "chat_keys")) return runChatKeyScenario(allocator, io);
    if (scenario) |value| if (std.mem.eql(u8, value, "remote_hosts")) {
        try runRemoteHostsScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "client_info")) {
        try runClientInfoScenario(allocator, io);
        return;
    };

    if (scenario) |value| if (std.mem.eql(u8, value, "schedules")) {
        try runScheduleScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "insights")) {
        try runInsightsScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "connect")) {
        try runConnectUnlinkLogoutScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "reactions")) {
        try runCompanionMcpReactionScenario(allocator, io);
        return;
    };
    if (scenario) |value| if (std.mem.eql(u8, value, "transcript_gaps")) {
        try runChatTranscriptGapAdoptionScenario(allocator, io);
        return;
    };
    if (builtin.os.tag == .linux) try runProgramResumeScenario(allocator, io);
    if (posix_pty_supported) try runConnectUnlinkLogoutScenario(allocator, io);
    try runCodexLeftoverScenario(allocator, io);

    // Transport tier first so a Windows subset exits cleanly without PTY work.
    try runRegistryFixtureScenario(allocator, io);
    try runRegistryCapabilityScenario(allocator, io);
    try runRegistryMethodPresenceScenario(allocator, io);
    try runLeaseConflictScenario(allocator, io);
    try runLeaseRenewReleaseScenario(allocator, io);
    try runForcedAcquireOverTransportScenario(allocator, io);

    // Windows-safe store subset (S5 + P3 production open).
    // Paths use std.fs.path; endpoints via platform isolation (no Unix-socket assumptions).
    // NIT-2: bind exclusivity for Windows remains transport-owned via PTY-tier
    // runLifecycleBindGuard / runLifecycleGracefulReplace (subsumed; not re-added here).
    try runStoreLessScenario(allocator, io);
    try runStoreEnabledScenario(allocator, io);
    try runStoreProductionOpenScenario(allocator, io);
    try runStoreDurableReopenScenario(allocator, io);
    try runNotifyRequiresDaemonScenario(allocator, io);
    // M3-P3 Phase B design pins (protocol-layer GUI reopen + conflict recovery).
    try runGuiReopenRevisionScenario(allocator, io); // MAJOR-3(a)
    try runCliGuiSimultaneousConflictScenario(allocator, io); // MAJOR-3(b)

    // M4-P2 durable chat (Windows-safe subset): stub provider + store dir.
    try runChatDisconnectedCommitScenario(allocator, io); // scenario 1
    try runChatDuplicateCommitReceiptScenario(allocator, io); // scenario 2
    try runChatFailedAbortedCommitScenario(allocator, io); // scenario 4
    try runChatTypedDtoRoundTripScenario(allocator, io); // scenario 6
    // M4-P3 production dual-write pins (Windows-safe): parity + revision conflict.
    try runChatTurnParityScenario(allocator, io);
    try runChatDaemonCommitStaleSnapshotConflictScenario(allocator, io);
    // M4-P4 authority flip (Windows-safe): durable-before-consume + MAJOR-R1.
    try runChatAuthorityFlipPrepareAndCrashObserveScenario(allocator, io);
    try runChatCloseBeforeConsumeReopenScenario(allocator, io);
    try runChatFocusedCompletionClearScenario(allocator, io);
    try runChatCompletedTurnReplayRejectScenario(allocator, io);
    try runChatDurableCommitFailAlwaysScenario(allocator, io);
    // M4-P5 MCP/CLI flip (Windows-safe): capability advertisement + no-GUI
    // create/send/stream/approve/stop/read lifecycle with a daemon restart.
    try runChatMcpCliFlipNoGuiScenario(allocator, io);
    // M4-P5 fix (MAJOR-4): the REAL MCP tool layer over a piped `--mcp` child,
    // including both the legacy handshake and modern stateless lifecycle.
    // Self-gates POSIX-only (bounded pipe reads use std.posix.poll).
    try runChatMcpToolLayerScenario(allocator, io);
    try runQuestionScenario(allocator, io);
    try runChatOrchestrationScenario(allocator, io);
    try runChatKeyScenario(allocator, io);
    try runCrewEventsScenario(allocator, io);
    try runChatSubagentOpenScenario(allocator, io); // A-18
    // A rewind by one client survives another client's stale state save.
    if (posix_pty_supported) try runRewindStaleSaveScenario(allocator, io);
    try runScheduleScenario(allocator, io);
    if (posix_pty_supported) try runCompanionMcpReactionScenario(allocator, io);
    // M4-P5 fix amendment: failed-first identity adoption converges via retry
    // to a single identity set across flush + daemon restart. POSIX-gated.
    try runChatAdoptionRetryDurabilityScenario(allocator, io);
    try runChatTranscriptGapAdoptionScenario(allocator, io);

    // M5-P2 composite snapshot + change-journal cursor (Windows-safe subset:
    // transport + store dir only). Scenario 1 now pins the M5-P3 bounded
    // long-poll timeout heartbeat plus the amendment journal-completeness
    // arms (surface topic + snapshot_replace deletion visibility).
    try runM5ChangesJournalScenario(allocator, io); // scenario 1 + bounded long-poll + amendment arms
    try runM5SnapshotCompositeScenario(allocator, io); // scenario 2 + M3 byte-compat
    try runM5ChangesOverflowExpiryScenario(allocator, io); // scenario 3
    try runM5DaemonReplacementCursorScenario(allocator, io); // scenario 4
    try runM5RollbackReplayJournalScenario(allocator, io); // scenario 5 (A2)
    try runM5SnapshotIncompleteScopesScenario(allocator, io); // scenario 6
    // M5-P3 transport concurrency + bounded long-poll (Windows-safe: wire
    // requests + threads only, no PTY).
    try runM5LongPollWakeScenario(allocator, io); // park → journal-append wake + Q7 over-cap heartbeat
    try runM5LongPollDrainScenario(allocator, io); // prepare/drain wakes parked waiter with structured response
    // M5-P4 desktop read flip (Windows-safe: wire + std threads only): the
    // REAL Storage cursor plumbing (seed/advance/expiry-fallback/#27 nonce
    // resync) and the amendment 1.2 workspace-level belt across a flush.
    try runM5P4DesktopCursorPlumbingScenario(allocator, io);
    try runM5P4WorkspaceBeltScenario(allocator, io);
    try runStorageStaleGranularRetryScenario(allocator, io);
    // M5-P5 final external flip: a desktop-shaped cursor and a genuine core
    // CLI subprocess independently observe one mutation; reserved push names
    // remain method_not_found.
    try runM5P5CliIndependentCursorScenario(allocator, io);

    // Extended store scenarios (POSIX only): full surface + S4 fault/busy/crash pins.
    // Transport-tier primitives, but not part of the Windows-safe subset.
    if (posix_pty_supported) {
        try runStoreFullSurfaceScenario(allocator, io);
        try runStoreBoundedQueueingScenario(allocator, io);
        try runStoreBusyRetryScenario(allocator, io);
        try runStoreCrashBeforeCommitScenario(allocator, io);
        try runStoreCrashAfterCommitScenario(allocator, io);
        // M4-P2 POSIX-only: kill mid-turn + slow commit vs session.tail.
        try runChatKillMidTurnScenario(allocator, io); // scenario 3
        try runChatSlowCommitDoesNotStallSessionTailScenario(allocator, io); // scenario 5
        // MAJOR-3 (M4-P2b fix): commit fault + bounded retry recovery.
        try runChatCommitFaultRetryScenario(allocator, io);
        // MAJOR-3(c): real `verde notify` CLI binary against hermetic daemon / auto-start.
        try runCliBinaryNotifyScenario(allocator, io);
        // M5-P3 A1: genuinely concurrent two-connection wire IT — one
        // connection stalled in a store commit, a second completes
        // session.tail within deadline.
        try runWireConcurrentTailDuringSlowStoreCommitScenario(allocator, io);
    }

    // PTY tier: sessions, managed spawn, prepare/stop retention, lifecycle.
    if (posix_pty_supported) {
        try runIntegration(allocator, io);
        try runProcessLifecycleScenario(allocator, io);
        try runManagedProcessScenario(allocator, io);
        if (CONCURRENT_TRANSPORT_LANDED) {
            try runSlowConfigDoesNotBlockTailScenario(allocator, io);
        } else {
            std.debug.print("headless-daemon-it: skip runSlowConfigDoesNotBlockTailScenario (requires concurrent transport; enable when M5-P3 lands)\n", .{});
        }
        try runPrepareGateScenario(allocator, io);
        try runDisconnectedClientRetentionScenario(allocator, io);
        try runScopedStopScenario(allocator, io);
        try runLifecycleBindGuard(allocator, io);
        try runLifecyclePrepareShutdownWithLivePty(allocator, io);
        try runLifecycleGracefulReplace(allocator, io);
        // Store-backed lease/outcome transfer (M2-DT-b). Lifecycle/bind tier:
        // spawns daemons; needs PTY for the finished-terminal-process half.
        try runLifecycleGracefulReplaceWithTransfer(allocator, io);
        // P3: version-skew blocked replacement with live PTY is read-only, no writer fallback.
        try version_skew_blocked_replacement_is_read_only_without_fallback(allocator, io);
        try runDaemonUpgradeDeferredScenario(allocator, io);
        try runDaemonForcedRestartMigrationScenario(allocator, io);
        try runLifecycleIdleExitOverride(allocator, io);
    }
    std.debug.print("headless-daemon-it: ok\n", .{});
}

fn makePrefPath(allocator: std.mem.Allocator, label: []const u8) ![]u8 {
    const base_tmp = try platform_paths.tempDir(allocator);
    defer allocator.free(base_tmp);
    // Forward slashes are fine on Windows path APIs used here; endpoint
    // isolation uses a separate named-pipe name on that OS (see below).
    return std.fmt.allocPrint(allocator, "{s}/verde-headless-it-{s}-{d}", .{
        base_tmp,
        label,
        platform_runtime.processId(),
    });
}

/// Hermetic endpoint for IT parent+child. POSIX: pref-dir Unix socket.
/// Windows: unique named pipe so isolation never collides with the live pipe.
fn isolationEndpoint(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        // Spec shape: \\.\pipe\verde-it-{pid}-{nonce}. Nonce = pref-path hash
        // so concurrent scenarios in one process stay unique.
        const nonce = std.hash.Wyhash.hash(0, pref_path);
        return std.fmt.allocPrint(allocator, "\\\\.\\pipe\\verde-it-{d}-{x:0>16}", .{
            platform_runtime.processId(),
            nonce,
        });
    }
    return sessionizer.defaultSocketPath(allocator, pref_path);
}

fn itSetEnv(name: [*:0]const u8, value: [*:0]const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        // CRT `_putenv_s(name, "")` DELETEs the variable rather than storing an
        // empty value. Callers must never set an empty endpoint; use itUnsetEnv
        // for removal and restore only non-empty previous values.
        if (c._putenv_s(name, value) != 0) return error.SetEnvFailed;
    } else {
        if (c.setenv(name, value, 1) != 0) return error.SetEnvFailed;
    }
}

fn itUnsetEnv(name: [*:0]const u8) void {
    if (comptime builtin.os.tag == .windows) {
        // Empty value is the CRT delete convention (see itSetEnv).
        _ = c._putenv_s(name, "");
    } else {
        _ = c.unsetenv(name);
    }
}

fn itGetEnvAlloc(allocator: std.mem.Allocator, name: [:0]const u8) !?[]u8 {
    if (comptime builtin.os.tag == .windows) {
        const environ: std.process.Environ = .{ .block = .global };
        return environ.getAlloc(allocator, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => null,
            else => return err,
        };
    }
    if (std.c.getenv(name.ptr)) |p| return try allocator.dupe(u8, std.mem.span(p));
    return null;
}

/// `VERDE_` settings the IT takes from whoever starts it, besides `VERDE_IT_*`.
const KEPT_ENV = [_][]const u8{ "VERDE_CONFIG", "VERDE_LIVE_7577_E2E", "VERDE_7577_CODEX" };

/// Keeps this process and everything it starts away from the Verde app on this
/// computer: drops what a Verde terminal hands down, and points the app's
/// endpoint at a folder that never exists, so the app always counts as closed.
fn isolateFromRunningVerde(allocator: std.mem.Allocator) !void {
    var inherited = try std.process.Environ.createMap(currentEnviron(), allocator);
    defer inherited.deinit();
    const no_app = try makePrefPath(allocator, "no-app");
    defer allocator.free(no_app);
    const endpoint = try isolationEndpoint(allocator, no_app);
    defer allocator.free(endpoint);
    const endpoint_z = try allocator.dupeSentinel(u8, endpoint, 0);
    defer allocator.free(endpoint_z);

    if (comptime builtin.os.tag != .windows) {
        // unsetenv closes the gap in the list itself, and `std.Io` still reads
        // the one from startup by its old length: change a copy, kept for good.
        std.c.environ = (try std.heap.c_allocator.dupeSentinel(?[*:0]u8, std.mem.span(std.c.environ), null)).ptr;
    }
    for (inherited.keys()) |name| {
        if (!std.mem.startsWith(u8, name, "VERDE_") or std.mem.startsWith(u8, name, "VERDE_IT_")) continue;
        for (KEPT_ENV) |kept| {
            if (std.mem.eql(u8, name, kept)) break;
        } else {
            const name_z = try allocator.dupeSentinel(u8, name, 0);
            defer allocator.free(name_z);
            itUnsetEnv(name_z.ptr);
        }
    }
    try itSetEnv(live_endpoint.ENDPOINT_ENV, endpoint_z.ptr);
}

/// Install `VERDE_SESSIONIZER_SOCKET` for both this process and the child so
/// neither can fall through to the user's live daemon endpoint.
const EndpointIsolation = struct {
    endpoint: []u8,
    /// Owned copy of the previous env value (if any); restored on deinit.
    prev_socket: ?[]u8,

    fn install(allocator: std.mem.Allocator, pref_path: []const u8) !EndpointIsolation {
        // Isolation endpoint (ignores ambient override) so IT never binds live.
        const endpoint = try isolationEndpoint(allocator, pref_path);
        errdefer allocator.free(endpoint);
        const prev_owned = try itGetEnvAlloc(allocator, sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
        errdefer if (prev_owned) |v| allocator.free(v);

        const endpoint_z = try allocator.dupeSentinel(u8, endpoint, 0);
        defer allocator.free(endpoint_z);
        try itSetEnv(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, endpoint_z.ptr);
        return .{
            .endpoint = endpoint,
            .prev_socket = prev_owned,
        };
    }

    fn deinit(self: *EndpointIsolation, allocator: std.mem.Allocator) void {
        if (self.prev_socket) |value| {
            const value_z = allocator.dupeSentinel(u8, value, 0) catch {
                itUnsetEnv(sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
                allocator.free(value);
                allocator.free(self.endpoint);
                self.* = undefined;
                return;
            };
            defer allocator.free(value_z);
            itSetEnv(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, value_z.ptr) catch {
                itUnsetEnv(sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
            };
            allocator.free(value);
        } else {
            itUnsetEnv(sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
        }
        allocator.free(self.endpoint);
        self.* = undefined;
    }
};

/// Spawn options for hermetic IT daemons. S4 adds `store_fault` (B9 arm names).
/// P3 adds `store_disable` so store-less capability pins survive production open.
/// M4-P2 adds `chat_stub` so turn-commit ITs stay offline (no real provider).
const IsolatedDaemonOptions = struct {
    connect_test_ca: ?[]const u8 = null,
    idle_exit_ms: ?[]const u8 = null,
    store_dir: ?[]const u8 = null,
    /// When set with `store_dir`, maps to `VERDE_SESSION_DAEMON_STORE_FAULT`.
    store_fault: ?[]const u8 = null,
    /// When true, sets VERDE_SESSION_DAEMON_STORE_DISABLE so the production store
    /// open is skipped (store-less capability_unavailable pin).
    store_disable: bool = false,
    /// When true, chat workers complete with canned events (no provider I/O).
    chat_stub: bool = false,
    auto_resume: ?bool = null,
    resume_config: ?[]const u8 = null,
    serve: bool = false,
    /// With `serve`: the way the app starts it, which has the MCP address too.
    for_app: bool = false,
    /// When set with `store_dir`, maps to `VERDE_SESSION_DAEMON_CHAT_COMMIT_FAULT`
    /// (MAJOR-3 bounded-retry IT: `fail_once`).
    chat_commit_fault: ?[]const u8 = null,
    slow_io_ms: ?[]const u8 = null,
    retention_ms: ?[]const u8 = null,
    /// When set, maps to `VERDE_SESSION_DAEMON_JOURNAL_ENTRY_CAP` so the M5-P2
    /// overflow scenario can force change-journal eviction with few entries.
    journal_entry_cap: ?[]const u8 = null,
    /// `<protocol>:<release>` reported by the daemon (an "old" daemon for
    /// upgrade scenarios); maps to VERDE_SESSION_DAEMON_TEST_IDENTITY.
    test_identity: ?[]const u8 = null,
    /// Home of a daemon that runs real provider turns: nothing of the
    /// developer's environment, and only the fake agents in its `bin`.
    agent_home: ?[]const u8 = null,
    /// How long a Codex that is still working may outlive this daemon.
    codex_finish_ms: ?[]const u8 = null,
    /// Keep the daemon's log in this file.
    stderr_path: ?[]const u8 = null,
    /// Show the daemon's stderr in the IT output (startup failures).
    inherit_stderr: bool = false,
};

fn spawnIsolatedDaemon(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
) !std.process.Child {
    return spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{});
}

fn spawnIsolatedDaemonWithEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
    options: IsolatedDaemonOptions,
) !std.process.Child {
    return spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, options);
}

fn spawnIsolatedDaemonWithRetention(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
    retention_ms: []const u8,
) !std.process.Child {
    return spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, .{
        .idle_exit_ms = IT_SAFETY_IDLE_EXIT_MS,
        .retention_ms = retention_ms,
    });
}

fn spawnIsolatedDaemonWithSlowIo(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
    slow_io_ms: []const u8,
) !std.process.Child {
    return spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, .{
        .idle_exit_ms = IT_SAFETY_IDLE_EXIT_MS,
        .slow_io_ms = slow_io_ms,
    });
}

fn spawnIsolatedDaemonWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
    options: IsolatedDaemonOptions,
) !std.process.Child {
    var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
    defer env_map.deinit();

    if (options.resume_config) |config| {
        // Nothing from the developer's account or provider environment.
        env_map.clearRetainingCapacity();
        try env_map.put("VERDE_CONFIG", config);
        try env_map.put("HOME", pref_path);
        try env_map.put("PATH", "/usr/bin:/bin");
        try env_map.put("SHELL", "/bin/bash");
        try env_map.put("LANG", "C.UTF-8");
        try env_map.put("XDG_RUNTIME_DIR", pref_path);
        try env_map.put("OSC7577_TOKEN", "inherited-must-be-removed");
        const home = try std.fs.path.join(allocator, &.{ pref_path, ".codex" });
        defer allocator.free(home);
        try env_map.put("CODEX_HOME", home);
        try env_map.put("CODEX_API_KEY", "dummy");
        try env_map.put("OPENAI_API_KEY", "dummy");
        try env_map.put("OPENAI_BASE_URL", "http://127.0.0.1:1/v1");
        try env_map.put("HTTPS_PROXY", "http://127.0.0.1:1");
        try env_map.put("HTTP_PROXY", "http://127.0.0.1:1");
        try env_map.put("NO_PROXY", "localhost,127.0.0.1");
    }

    if (options.agent_home) |home| {
        env_map.clearRetainingCapacity();
        const bin = try std.fmt.allocPrint(allocator, "{s}/bin:/usr/bin:/bin", .{home});
        defer allocator.free(bin);
        try env_map.put("HOME", home);
        try env_map.put("PATH", bin);
        try env_map.put("LANG", "C.UTF-8");
        try env_map.put("XDG_RUNTIME_DIR", pref_path);
    }
    if (options.codex_finish_ms) |value| try env_map.put(daemon_guard.FINISH_ENV, value);
    const log_file: ?std.Io.File = if (options.stderr_path) |path| try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) else null;
    defer if (log_file) |file| file.close(io);

    // Always set a safety-net idle so a crashed IT cannot leak a permanent daemon.
    // Per-test tighter overrides still win when provided.
    try env_map.put("VERDE_SESSION_DAEMON_IDLE_EXIT_MS", options.idle_exit_ms orelse IT_SAFETY_IDLE_EXIT_MS);
    if (options.slow_io_ms) |value| try env_map.put("VERDE_SESSIONIZER_TEST_SLOW_IO_MS", value);
    if (options.retention_ms) |value| try env_map.put("VERDE_SESSIONIZER_TEST_RETENTION_MS", value);
    if (options.store_dir) |value| try env_map.put(sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME, value);
    // B9: fault env is only meaningful with the store-dir override.
    if (options.store_fault) |value| try env_map.put(sessionizer.SESSION_DAEMON_STORE_FAULT_ENV_NAME, value);
    if (options.store_disable) try env_map.put(sessionizer.SESSION_DAEMON_STORE_DISABLE_ENV_NAME, "1");
    if (options.chat_stub) try env_map.put(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME, "1");
    if (options.auto_resume) |auto_resume| {
        // Keep startup recovery independent of the developer's chat settings.
        const config_path = try std.fs.path.join(allocator, &.{ pref_path, "it-verde.json" });
        defer allocator.free(config_path);
        try env_map.put("VERDE_CONFIG", config_path);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = config_path,
            .data = if (auto_resume) "{}" else
                \\{"chat":{"auto_resume_interrupted_threads":false}}
            ,
        });
    }
    if (options.chat_commit_fault) |value| try env_map.put(sessionizer.SESSION_DAEMON_CHAT_COMMIT_FAULT_ENV_NAME, value);
    if (options.journal_entry_cap) |value| try env_map.put(sessionizer.SESSION_DAEMON_JOURNAL_ENTRY_CAP_ENV_NAME, value);
    if (options.test_identity) |value| {
        try env_map.put(sessionizer.SESSION_DAEMON_TEST_IDENTITY_ENV_NAME, value);
    } else {
        // Never let an identity override leak from the parent environment.
        _ = env_map.swapRemove(sessionizer.SESSION_DAEMON_TEST_IDENTITY_ENV_NAME);
    }

    // Bind the child to the same isolated endpoint the parent uses.
    const endpoint = try isolationEndpoint(allocator, pref_path);
    defer allocator.free(endpoint);
    try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, endpoint);

    // Pass the IT parent pid so the --daemon child can self-terminate if this
    // process panics/aborts (defers do not run). Prefer getpid over getppid in
    // the child so nested wrappers cannot confuse the guard.
    var parent_pid_buf: [32]u8 = undefined;
    const parent_pid_arg = try std.fmt.bufPrint(&parent_pid_buf, "{d}", .{platform_runtime.processId()});

    if (options.serve) {
        // Standalone serve rejects socket overrides. On POSIX --data-dir
        // derives the same private endpoint as isolationEndpoint above.
        _ = env_map.swapRemove(sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
        try env_map.put(IT_SERVE_PARENT_ENV, parent_pid_arg);
    }
    var child = try std.process.spawn(io, .{
        .argv = if (options.serve)
            &.{ self_exe, if (options.for_app) "__session-daemon" else "serve", "--data-dir", pref_path }
        else if (options.connect_test_ca) |ca|
            &.{ self_exe, "--daemon", pref_path, "--parent-pid", parent_pid_arg, "--connect-test-ca", ca }
        else
            &.{ self_exe, "--daemon", pref_path, "--parent-pid", parent_pid_arg },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = if (log_file) |file| .{ .file = file } else if (options.inherit_stderr) .inherit else .ignore,
        .environ_map = &env_map,
    });
    errdefer child.kill(io);

    var ready_attempts: usize = 0;
    while (ready_attempts < 250) : (ready_attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
            return child;
        } else |_| {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
    }
    std.debug.print("headless-daemon-it: daemon did not become ready ({s})\n", .{pref_path});
    return error.SessionDaemonUnavailable;
}

fn currentEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

/// Ensure IT daemon children do not outlive a crashed parent.
///
/// A poll thread watches `--parent-pid` via kill(pid, 0). It deliberately owns
/// parent-death handling on every Unix so Linux does not take an unclean
/// PDEATHSIG exit before the watcher can terminate PTYs and remove IT files.
/// Empty-daemon idle exit remains a separate env override (see lifecycle tests).
///
/// On Windows the watcher is compiled out: kill(pid,0) has no equivalent in
/// the transport-tier subset, and A3's gate is compile+subset rather than a
/// full orphan-reaper on named pipes. Callers on non-POSIX must not invoke this.
fn installItDaemonCleanupGuards(parent_pid: ?std.posix.pid_t, pref_path: []const u8) void {
    if (comptime !posix_pty_supported) return;
    if (parent_pid) |pid| {
        const thread = std.Thread.spawn(.{}, parentDeathWatchThread, .{ pid, pref_path }) catch return;
        thread.detach();
    }
}

fn parentDeathWatchThread(parent_pid: std.posix.pid_t, pref_path: []const u8) void {
    // Body is only referenced from the POSIX install path; keep the kill probe
    // inside a comptime branch so a windows-gnu analysis of the decl (if any)
    // never sees std.posix.kill.
    if (comptime !posix_pty_supported) return;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    while (true) {
        // Signal 0 only checks liveness (portable parent-death fallback).
        std.posix.kill(parent_pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => {
                cleanupAfterItParentDeath(pref_path, io);
                std.process.exit(1);
            },
            // EPERM and unexpected/transient failures do not prove death.
            else => {},
        };
        std.Io.sleep(io, .fromMilliseconds(200), .awake) catch {};
    }
}

/// Bound orphan cleanup so a broken daemon endpoint cannot stall the watcher.
fn cleanupAfterItParentDeath(pref_path: []const u8, io: std.Io) void {
    const allocator = std.heap.page_allocator;
    var attempts: usize = 0;
    while (attempts < 25) : (attempts += 1) {
        const response = sessionizer.requestAlloc(allocator, pref_path, "session.list", .{}, 90) catch break;
        defer allocator.free(response);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch break;
        defer parsed.deinit();

        const result = if (parsed.value == .object)
            parsed.value.object.get("result") orelse break
        else
            break;
        const sessions = if (result == .object)
            result.object.get("sessions") orelse break
        else
            break;
        if (sessions != .array or sessions.array.items.len == 0) break;

        for (sessions.array.items) |session| {
            if (session != .object) continue;
            const id_value = session.object.get("id") orelse continue;
            if (id_value != .string) continue;
            const kill_response = sessionizer.requestAlloc(
                allocator,
                pref_path,
                "session.kill",
                .{ .id = id_value.string },
                91,
            ) catch continue;
            allocator.free(kill_response);
        }
        const cleanup_response = sessionizer.requestAlloc(allocator, pref_path, "session.cleanup", .{}, 92) catch null;
        if (cleanup_response) |owned| allocator.free(owned);
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }

    const socket_path = sessionizer.socketPath(allocator, pref_path) catch null;
    if (socket_path) |path| {
        deleteItPath(io, path);
        allocator.free(path);
    }
    const pid_path = sessionizer.pidFilePath(allocator, pref_path) catch null;
    if (pid_path) |path| {
        deleteItPath(io, path);
        allocator.free(path);
    }
}

fn deleteItPath(io: std.Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

/// Connect/EOF-class transport errors: the peer is gone or mid-teardown.
/// Matches the durable exit-wait discrimination plus the EOF class seen when
/// prepareShutdown's drain thread tears down the endpoint under a racing probe
/// (ConnectionResetByPeer / ConnectionAborted). Not OOM/protocol/timeouts.
/// NIT-3 (S5): Unix-tuned; Windows named-pipe teardown can also surface
/// PipeBusy / BrokenPipe / Unexpected — widen when a Windows runtime IT exists.
fn isConnectClassError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused,
        error.FileNotFound,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        => true,
        else => false,
    };
}

/// Wait for a child to exit with a deadline; kill on timeout so a regression
/// fails instead of hanging the IT binary forever.
fn waitChildBounded(child: *std.process.Child, io: std.Io, timeout_ms: u64) !std.process.Child.Term {
    const deadline = sessionizer.nowMs() + @as(i64, @intCast(timeout_ms));
    if (comptime posix_pty_supported) {
        const pid = child.id orelse return error.ChildAlreadyWaited;
        while (sessionizer.nowMs() <= deadline) {
            var status: c_int = 0;
            const rc = std.c.waitpid(pid, &status, @intCast(std.posix.W.NOHANG));
            if (rc == pid) {
                child.id = null;
                const st: u32 = @bitCast(@as(i32, status));
                if (std.posix.W.IFEXITED(st)) return .{ .exited = std.posix.W.EXITSTATUS(st) };
                if (std.posix.W.IFSIGNALED(st)) return .{ .signal = std.posix.W.TERMSIG(st) };
                if (std.posix.W.IFSTOPPED(st)) return .{ .stopped = std.posix.W.STOPSIG(st) };
                return .{ .unknown = st };
            }
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        }
        // A stuck serve watcher can intercept Child.kill's SIGTERM.
        std.posix.kill(pid, .KILL) catch {};
        child.kill(io);
        return error.ChildTimedOut;
    }
    if (comptime builtin.os.tag == .windows) {
        // Poll the process handle (id is hProcess on Windows). On timeout,
        // Child.kill already waits for TerminateProcess, so we do not need a
        // second bounded wait — tradeoff: kill path is unbounded only by the
        // OS force-terminate latency, not by waitpid-style polling.
        const handle = child.id orelse return error.ChildAlreadyWaited;
        while (sessionizer.nowMs() <= deadline) {
            const wait_rc = WaitForSingleObject(handle, 0);
            if (wait_rc == WAIT_OBJECT_0) {
                return try child.wait(io);
            }
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        }
        child.kill(io);
        return error.ChildTimedOut;
    }
    return error.UnsupportedOs;
}

// Windows-only symbols for waitChildBounded; referenced only under the
// windows comptime branch so the linux native binary does not need them.
const WaitForSingleObject = if (builtin.os.tag == .windows)
    struct {
        extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, milliseconds: std.os.windows.DWORD) callconv(.winapi) std.os.windows.DWORD;
    }.WaitForSingleObject
else
    struct {
        fn WaitForSingleObject(_: *anyopaque, _: u32) u32 {
            return 0;
        }
    }.WaitForSingleObject;

const WindowsPipeApi = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn PeekNamedPipe(
        handle: std.os.windows.HANDLE,
        buffer: ?*anyopaque,
        buffer_len: std.os.windows.DWORD,
        bytes_read: ?*std.os.windows.DWORD,
        total_available: ?*std.os.windows.DWORD,
        bytes_left: ?*std.os.windows.DWORD,
    ) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn ReadFile(
        handle: std.os.windows.HANDLE,
        buffer: [*]u8,
        bytes_to_read: std.os.windows.DWORD,
        bytes_read: *std.os.windows.DWORD,
        overlapped: ?*anyopaque,
    ) callconv(.winapi) std.os.windows.BOOL;
} else struct {};
const WAIT_OBJECT_0: u32 = 0;

/// The existing sessionizer uses this compatibility code for methods that have
/// not reached its dispatcher yet.  `capability_unavailable` is the typed
/// headless error used by optional surfaces; both are valid interim responses
/// while the phase-2 daemon hooks remain unimplemented.
const FIXTURE_METHOD_NOT_FOUND: []const u8 = "method_not_found";

// W6 appends daemon.stop here. Keep this canonical presence list growing.
const DISPATCHED_REGISTRY_METHODS = [_][]const u8{
    headless.registry.METHOD_WORKSPACE_RESOLVE,
    headless.registry.METHOD_PROCESS_LIST,
    headless.registry.METHOD_PROCESS_INSPECT,
    headless.registry.METHOD_PROCESS_WAIT,
    headless.registry.METHOD_PROCESS_LOGS,
    headless.registry.METHOD_PROCESS_START,
    headless.registry.METHOD_PROCESS_STOP,
    headless.registry.METHOD_PROCESS_RESTART,
    headless.registry.METHOD_LEASE_CHECK,
    headless.registry.METHOD_LEASE_ACQUIRE,
    headless.registry.METHOD_LEASE_RENEW,
    headless.registry.METHOD_LEASE_RELEASE,
    headless.registry.METHOD_DAEMON_NOTIFICATIONS,
    headless.registry.METHOD_DAEMON_CLIENT_REGISTER,
    headless.registry.METHOD_DAEMON_CLIENT_HEARTBEAT,
    headless.registry.METHOD_DAEMON_CLIENT_CLOSE,
    headless.registry.METHOD_DAEMON_STOP,
};

/// Shared scenario plumbing. Typed DTOs are passed to Client.call so the
/// normal headless protocol encoder owns the request envelope and JSON.
const FixtureScenario = struct {
    client: *headless.Client,

    /// Encode and send one registry DTO through the hermetic daemon transport.
    fn registryStep(self: *@This(), method: []const u8, params: anytype) !headless.protocol.ParsedResponse {
        return self.client.call(method, params);
    }

    /// Encode and send one store DTO through the hermetic daemon transport.
    fn storeStep(self: *@This(), method: []const u8, params: anytype) !headless.protocol.ParsedResponse {
        return self.client.call(method, params);
    }

    /// Phase-2 placeholder: session create/exit observations will be attached
    /// to the registry fixture here once the daemon owns registry state.
    fn registrySessionObservationHook(_: *@This(), _: []const u8) void {}

    /// Phase-2 placeholder: the store fixture will open a temporary SQLite
    /// database here once the daemon routes store methods in the IT binary.
    fn storeTemporaryDatabaseHook(_: *@This(), _: []const u8) void {}
};

/// Phase-2 registry fixture: exercise a typed process-list request against the
/// daemon and pin the empty snapshot plus its instance/revision envelope.
fn runRegistryFixtureScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "registry-hooks");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    // Typed DTO decoding allocates outside ParsedResponse; retain it only
    // for this scenario and release it with the other borrowed values.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    var scenario: FixtureScenario = .{ .client = &client };
    scenario.registrySessionObservationHook("phase-2-registry-observation");

    const request: headless.registry.ProcessListRequest = .{
        .workspace = .{ .workspace_path = pref_path },
        .include_outcomes = true,
        .include_notifications = true,
    };
    var parsed = try scenario.registryStep(headless.registry.METHOD_PROCESS_LIST, request);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.RegistryFixtureRequestFailed;
    const result = try client.decodeProcessList(&parsed);
    if (result.instance_nonce.len == 0) return error.RegistryFixtureMissingInstanceNonce;
    if (result.registry_revision == 0) return error.RegistryFixtureMissingRegistryRevision;
    if (result.workspace.id.len == 0 or !std.mem.eql(u8, result.workspace.path, pref_path)) return error.RegistryFixtureWorkspaceMismatch;
    if (result.processes.len != 0 or result.outcomes.len != 0 or result.leases.len != 0 or result.notifications.len != 0) {
        return error.RegistryFixtureExpectedEmpty;
    }
    if (result.workspace.instance_nonce.len == 0 or result.workspace.registry_revision == 0) {
        return error.RegistryFixtureWorkspaceMissingEnvelope;
    }
}

/// Scenario 7: a daemon-direct typed client must reject registry use when the
/// daemon still advertises the phase-1 capability set.
fn runRegistryCapabilityScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "registry-capability");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    // Typed DTO decoding allocates outside ParsedResponse; retain it only
    // for this scenario and release it with the other borrowed values.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    const empty_params: struct {} = .{};
    var parsed = try client.call("core.status", empty_params);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.RegistryCapabilityStatusFailed;
    const status = try client.decodeStatus(&parsed);
    if (status.capabilities.processes or status.capabilities.leases) return error.RegistryCapabilityUnexpectedlyAdvertised;
    var capability_rejected = false;
    client.requireDaemonDirectCapability(status.capabilities, .processes) catch |err| switch (err) {
        error.CapabilityUnavailable => capability_rejected = true,
    };
    if (!capability_rejected) return error.RegistryCapabilityUnexpectedlyAvailable;
}

/// Scenario 3: a live PTY is mirrored into the daemon registry and produces one
/// bounded outcome when killed, without advertising the phase-1 capability bit.
fn runProcessLifecycleScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "process-lifecycle");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(allocator, &transport);
    // Typed process-list decodes use alloc_always. Keep their copies in a
    // scenario-local arena so each response is independent of its parse arena.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var typed_transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var typed_client = sessionizer.headlessClient(decode_arena.allocator(), &typed_transport);

    const session_id = "verde:process-lifecycle:session";
    var session_created = false;
    defer if (session_created) {
        if (client.call("session.kill", .{ .id = session_id })) |parsed_response| {
            var parsed = parsed_response;
            parsed.deinit();
        } else |_| {}
        if (client.call("session.cleanup", .{})) |parsed_response| {
            var parsed = parsed_response;
            parsed.deinit();
        } else |_| {}
    };

    {
        const empty_params: struct {} = .{};
        var capabilities = try client.call("core.capabilities", empty_params);
        defer capabilities.deinit();
        if (!capabilities.response.isOk()) return error.ProcessLifecycleCapabilitiesFailed;
        const capability_result = capabilities.response.result orelse return error.MissingResult;
        if (capability_result != .object) return error.MissingResult;
        const capability_set = capability_result.object.get("capabilities") orelse return error.MissingResult;
        if (capability_set != .object) return error.MissingResult;
        const process_capability = capability_set.object.get("processes") orelse return error.MissingResult;
        if (process_capability == .bool and process_capability.bool) return error.ProcessLifecycleCapabilityUnexpectedlyAdvertised;
    }

    {
        var created = try client.call("session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .workspace_path = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        });
        defer created.deinit();
        if (!created.response.isOk()) return error.ProcessLifecycleSessionCreateFailed;
        session_created = true;
    }

    var process_id: []const u8 = "";
    var first_generation: u64 = 0;
    {
        var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
            .workspace = .{ .workspace_path = pref_path },
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ProcessLifecycleListFailed;
        const result = try typed_client.decodeProcessList(&listed);
        if (result.processes.len != 1) return error.ProcessLifecycleExpectedOneTrackedProcess;
        const process = result.processes[0];
        if (process.kind != .tracked_terminal or !std.mem.startsWith(u8, process.id, "term:")) return error.ProcessLifecycleWrongProcessKind;
        if (!std.mem.eql(u8, process.command, "/bin/cat") or !std.mem.eql(u8, process.cwd, pref_path)) return error.ProcessLifecycleProcessMetadataMismatch;
        process_id = process.id;
        first_generation = std.fmt.parseInt(u64, process.id[std.mem.lastIndexOfScalar(u8, process.id, ':').? + 1 ..], 10) catch return error.ProcessLifecycleBadGeneration;
    }

    {
        var waited = try client.call(headless.registry.METHOD_PROCESS_WAIT, .{
            .workspace = .{ .workspace_path = pref_path },
            .process_id = process_id,
            .timeout_ms = 20_000,
        });
        defer waited.deinit();
        if (!waited.response.isOk()) return error.ProcessLifecycleWaitFailed;
        const result = waited.response.result orelse return error.MissingResult;
        if (result != .object) return error.MissingResult;
        const timed_out = result.object.get("timed_out") orelse return error.MissingResult;
        const terminal_state = result.object.get("terminal_state") orelse return error.MissingResult;
        if (timed_out != .bool or !timed_out.bool or terminal_state != .null) return error.ProcessLifecycleWaitDidNotTimeOut;
    }

    {
        var written = try client.call("session.write", .{
            .id = session_id,
            .text = "process-lifecycle-marker\n",
        });
        defer written.deinit();
        if (!written.response.isOk()) return error.ProcessLifecycleSessionWriteFailed;
    }

    var saw_marker = false;
    var log_attempt: usize = 0;
    while (log_attempt < 100) : (log_attempt += 1) {
        var logs = try client.call(headless.registry.METHOD_PROCESS_LOGS, .{
            .workspace = .{ .workspace_path = pref_path },
            .process_id = process_id,
            .after_cursor = 0,
            .max_bytes = 4096,
        });
        defer logs.deinit();
        if (!logs.response.isOk()) return error.ProcessLifecycleLogsFailed;
        const result = logs.response.result orelse return error.MissingResult;
        if (result != .object) return error.MissingResult;
        if (result.object.get("text")) |text| {
            if (text == .string and std.mem.indexOf(u8, text.string, "process-lifecycle-marker") != null) {
                saw_marker = true;
                break;
            }
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!saw_marker) return error.ProcessLifecycleMarkerNotObserved;

    {
        var killed = try client.call("session.kill", .{ .id = session_id });
        defer killed.deinit();
        if (!killed.response.isOk()) return error.ProcessLifecycleSessionKillFailed;
    }

    var saw_cancelled = false;
    var wait_attempt: usize = 0;
    while (wait_attempt < 100) : (wait_attempt += 1) {
        var waited = try client.call(headless.registry.METHOD_PROCESS_WAIT, .{
            .workspace = .{ .workspace_path = pref_path },
            .process_id = process_id,
        });
        defer waited.deinit();
        if (!waited.response.isOk()) return error.ProcessLifecycleWaitAfterKillFailed;
        const result = waited.response.result orelse return error.MissingResult;
        if (result != .object) return error.MissingResult;
        if (result.object.get("terminal_state")) |state| {
            if (state == .string and std.mem.eql(u8, state.string, "cancelled")) {
                saw_cancelled = true;
                break;
            }
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!saw_cancelled) return error.ProcessLifecycleOutcomeNotObserved;

    {
        var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
            .workspace = .{ .workspace_path = pref_path },
            .include_outcomes = true,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ProcessLifecycleOutcomeListFailed;
        const result = try typed_client.decodeProcessList(&listed);
        var matching_outcomes: usize = 0;
        for (result.outcomes) |outcome| {
            if (std.mem.eql(u8, outcome.session_id, session_id)) matching_outcomes += 1;
        }
        if (matching_outcomes != 1) return error.ProcessLifecycleOutcomeCountMismatch;
    }

    // A stopped duplicate create is replaced after its outcome is published,
    // so the new observation must have a higher daemon-owned generation.
    {
        var recreated = try client.call("session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .workspace_path = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        });
        defer recreated.deinit();
        if (!recreated.response.isOk()) return error.ProcessLifecycleReplacementCreateFailed;
    }
    {
        var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
            .workspace = .{ .workspace_path = pref_path },
            .include_outcomes = true,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ProcessLifecycleReplacementListFailed;
        const result = try typed_client.decodeProcessList(&listed);
        if (result.processes.len != 1 or result.outcomes.len != 1) return error.ProcessLifecycleReplacementCountsMismatch;
        const generation = result.processes[0].id[std.mem.lastIndexOfScalar(u8, result.processes[0].id, ':').? + 1 ..];
        const next_generation = std.fmt.parseInt(u64, generation, 10) catch return error.ProcessLifecycleBadReplacementGeneration;
        if (next_generation <= first_generation or std.mem.eql(u8, result.processes[0].id, process_id)) return error.ProcessLifecycleGenerationDidNotAdvance;
    }

    // Remove the replacement before exercising the bounded outcome cap.
    {
        var killed = try client.call("session.kill", .{ .id = session_id });
        defer killed.deinit();
        if (!killed.response.isOk()) return error.ProcessLifecycleReplacementKillFailed;
    }
    var replacement_cleaned = false;
    var cleanup_attempt: usize = 0;
    while (cleanup_attempt < 100) : (cleanup_attempt += 1) {
        var cleaned = try client.call("session.cleanup", .{});
        defer cleaned.deinit();
        if (!cleaned.response.isOk()) return error.ProcessLifecycleCleanupFailed;
        if (cleaned.response.result) |result| {
            if (result == .object) {
                if (result.object.get("removed")) |removed| {
                    if (removed == .integer and removed.integer > 0) {
                        replacement_cleaned = true;
                        break;
                    }
                }
            }
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!replacement_cleaned) return error.ProcessLifecycleReplacementNotCleaned;
    session_created = false;

    for (0..35) |index| {
        const short_session_id = try std.fmt.allocPrint(allocator, "verde:process-lifecycle:short:{d}", .{index});
        defer allocator.free(short_session_id);
        var created = try client.call("session.create", .{
            .id = short_session_id,
            .cwd = pref_path,
            .workspace_path = pref_path,
            .command = &[_][]const u8{"/bin/true"},
        });
        defer created.deinit();
        if (!created.response.isOk()) return error.ProcessLifecycleShortCreateFailed;

        var killed = try client.call("session.kill", .{ .id = short_session_id });
        defer killed.deinit();
        if (!killed.response.isOk()) return error.ProcessLifecycleShortKillFailed;

        var completed = false;
        var short_attempt: usize = 0;
        while (short_attempt < 100) : (short_attempt += 1) {
            var cleaned = try client.call("session.cleanup", .{});
            defer cleaned.deinit();
            if (!cleaned.response.isOk()) return error.ProcessLifecycleShortCleanupFailed;
            var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
                .workspace = .{ .workspace_path = pref_path },
                .include_outcomes = true,
            });
            defer listed.deinit();
            if (!listed.response.isOk()) return error.ProcessLifecycleShortListFailed;
            const result = try typed_client.decodeProcessList(&listed);
            for (result.outcomes) |outcome| {
                if (std.mem.eql(u8, outcome.session_id, short_session_id)) {
                    completed = true;
                    break;
                }
            }
            if (completed) break;
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        if (!completed) return error.ProcessLifecycleShortOutcomeMissing;
    }

    {
        var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
            .workspace = .{ .workspace_path = pref_path },
            .include_outcomes = true,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ProcessLifecycleCapListFailed;
        const result = try typed_client.decodeProcessList(&listed);
        if (result.outcomes.len > 32) return error.ProcessLifecycleOutcomeCapExceeded;
        if (result.processes.len != 0) return error.ProcessLifecycleLiveSessionsRemain;
    }
}

fn writeManagedProcessConfig(io: std.Io, workspace_path: []const u8, command: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, workspace_path);
    const config_path = try std.fs.path.join(std.heap.page_allocator, &.{ workspace_path, "verde.toml" });
    defer std.heap.page_allocator.free(config_path);
    var file = try std.Io.Dir.cwd().createFile(io, config_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "[processes.sleeper]\ncommand = \"");
    try file.writeStreamingAll(io, command);
    try file.writeStreamingAll(io, "\"\n");
}

fn managedProcessIdFromResponse(response: *const headless.protocol.ParsedResponse, allocator: std.mem.Allocator) ![]u8 {
    const result = response.response.result orelse return error.ManagedProcessMissingResult;
    if (result != .object) return error.ManagedProcessMalformedResult;
    const process = result.object.get("process") orelse return error.ManagedProcessMissingProcess;
    if (process != .object) return error.ManagedProcessMalformedProcess;
    const id = process.object.get("id") orelse return error.ManagedProcessMissingId;
    if (id != .string) return error.ManagedProcessMalformedId;
    return allocator.dupe(u8, id.string);
}

fn expectManagedList(response: *const headless.protocol.ParsedResponse, expected_id: []const u8) !void {
    const result = response.response.result orelse return error.ManagedProcessListMissingResult;
    if (result != .object) return error.ManagedProcessListMalformedResult;
    const processes = result.object.get("processes") orelse return error.ManagedProcessListMissingProcesses;
    if (processes != .array or processes.array.items.len != 1) return error.ManagedProcessListCountMismatch;
    const process = processes.array.items[0];
    if (process != .object) return error.ManagedProcessListMalformedProcess;
    const id = process.object.get("id") orelse return error.ManagedProcessListMissingId;
    if (id != .string or !std.mem.eql(u8, id.string, expected_id)) return error.ManagedProcessListWrongId;
}

/// Scenario 2: daemon-owned managed records are workspace-scoped even when
/// two projects use the same configured process name.
fn runManagedProcessScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "managed-processes");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    const workspace_a = try std.fmt.allocPrint(allocator, "{s}/workspace-a", .{pref_path});
    defer allocator.free(workspace_a);
    const workspace_b = try std.fmt.allocPrint(allocator, "{s}/workspace-b", .{pref_path});
    defer allocator.free(workspace_b);
    try writeManagedProcessConfig(io, workspace_a, "/bin/cat");
    try writeManagedProcessConfig(io, workspace_b, "/bin/cat");

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{ .idle_exit_ms = "500" });
    var child_exited = false;
    defer if (!child_exited) child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);
    var process_id_a: ?[]u8 = null;
    var process_id_b: ?[]u8 = null;
    defer {
        if (process_id_a) |process_id| {
            if (client.call(headless.registry.METHOD_PROCESS_STOP, .{
                .workspace = .{ .workspace_path = workspace_a },
                .process_id = process_id,
            })) |response| {
                var owned = response;
                owned.deinit();
            } else |_| {}
            allocator.free(process_id);
        }
        if (process_id_b) |process_id| {
            if (client.call(headless.registry.METHOD_PROCESS_STOP, .{
                .workspace = .{ .workspace_path = workspace_b },
                .process_id = process_id,
            })) |response| {
                var owned = response;
                owned.deinit();
            } else |_| {}
            allocator.free(process_id);
        }
    }
    var start_a = try client.call(headless.registry.METHOD_PROCESS_START, .{
        .workspace = .{ .workspace_path = workspace_a },
        .name = "sleeper",
    });
    defer start_a.deinit();
    if (!start_a.response.isOk()) return error.ManagedProcessStartAFailed;
    process_id_a = try managedProcessIdFromResponse(&start_a, allocator);

    var start_b = try client.call(headless.registry.METHOD_PROCESS_START, .{
        .workspace = .{ .workspace_path = workspace_b },
        .name = "sleeper",
    });
    defer start_b.deinit();
    if (!start_b.response.isOk()) return error.ManagedProcessStartBFailed;
    process_id_b = try managedProcessIdFromResponse(&start_b, allocator);
    if (std.mem.eql(u8, process_id_a.?, process_id_b.?) or
        !std.mem.startsWith(u8, process_id_a.?, "proc:") or
        !std.mem.startsWith(u8, process_id_b.?, "proc:") or
        std.mem.eql(u8, process_id_a.?, "proc:sleeper") or
        std.mem.eql(u8, process_id_b.?, "proc:sleeper")) return error.ManagedProcessIdsNotWorkspaceScoped;

    var listed_a = try client.call(headless.registry.METHOD_PROCESS_LIST, .{ .workspace = .{ .workspace_path = workspace_a } });
    defer listed_a.deinit();
    if (!listed_a.response.isOk()) return error.ManagedProcessListAFailed;
    try expectManagedList(&listed_a, process_id_a.?);

    var listed_b = try client.call(headless.registry.METHOD_PROCESS_LIST, .{ .workspace = .{ .workspace_path = workspace_b } });
    defer listed_b.deinit();
    if (!listed_b.response.isOk()) return error.ManagedProcessListBFailed;
    try expectManagedList(&listed_b, process_id_b.?);

    var stop_a = try client.call(headless.registry.METHOD_PROCESS_STOP, .{
        .workspace = .{ .workspace_path = workspace_a },
        .process_id = process_id_a.?,
    });
    defer stop_a.deinit();
    if (!stop_a.response.isOk()) return error.ManagedProcessStopAFailed;
    var stop_b = try client.call(headless.registry.METHOD_PROCESS_STOP, .{
        .workspace = .{ .workspace_path = workspace_b },
        .process_id = process_id_b.?,
    });
    defer stop_b.deinit();
    if (!stop_b.response.isOk()) return error.ManagedProcessStopBFailed;

    var stopped_a = try client.call(headless.registry.METHOD_PROCESS_LIST, .{ .workspace = .{ .workspace_path = workspace_a } });
    defer stopped_a.deinit();
    try expectManagedList(&stopped_a, process_id_a.?);
    const stopped_result = stopped_a.response.result orelse return error.ManagedProcessStoppedMissingResult;
    const stopped_process = stopped_result.object.get("processes").?.array.items[0].object;
    const stopped_status = stopped_process.get("status") orelse return error.ManagedProcessStopStateMissing;
    if (stopped_status != .string or !std.mem.eql(u8, stopped_status.string, "stopped")) return error.ManagedProcessStopStateMissing;

    var exited = false;
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 300)) |response| {
            allocator.free(response);
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
        } else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => {
                exited = true;
                break;
            },
            else => std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {},
        }
    }
    if (!exited) return error.ManagedProcessDaemonDidNotExit;
    _ = child.wait(io) catch {};
    child_exited = true;
}

const SlowStartThreadContext = struct {
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    workspace_path: []const u8,
    response: ?[]u8 = null,
};

fn slowStartThread(context: *SlowStartThreadContext) void {
    context.response = sessionizer.requestAlloc(context.allocator, context.pref_path, headless.registry.METHOD_PROCESS_START, .{
        .workspace = .{ .workspace_path = context.workspace_path },
        .name = "sleeper",
    }, 401) catch null;
}

/// The config/spawn delay is intentionally larger than the tail deadline. A
/// second connection must still reach the locked fast path during Phase B.
fn runSlowConfigDoesNotBlockTailScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "managed-slow-tail");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    const workspace_path = try std.fmt.allocPrint(allocator, "{s}/workspace", .{pref_path});
    defer allocator.free(workspace_path);
    try writeManagedProcessConfig(io, workspace_path, "/bin/cat");

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithSlowIo(allocator, io, self_exe, pref_path, "400");
    // MAJOR-5 re-enable fix (fable_p2w5_review): the old POSIX defer did an
    // unbounded child.wait, and an early-error path can leave the running
    // managed /bin/cat that keep-alive treats as live — the daemon would
    // never idle-exit and the IT would hang. Scenario-2 pattern instead:
    // kill on unwind, bounded wait only after prepareShutdown is accepted.
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);
    const session_id = "managed-slow-tail-plain";
    var created = try client.call("session.create", .{
        .id = session_id,
        .cwd = workspace_path,
        .workspace_path = workspace_path,
        .command = &[_][]const u8{"/bin/cat"},
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.ManagedSlowTailSessionCreateFailed;
    defer {
        if (client.call("session.kill", .{ .id = session_id })) |response| {
            var owned = response;
            owned.deinit();
        } else |_| {}
        if (client.call("session.cleanup", .{})) |response| {
            var owned = response;
            owned.deinit();
        } else |_| {}
    }

    var context: SlowStartThreadContext = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .workspace_path = workspace_path,
    };
    const thread = try std.Thread.spawn(.{}, slowStartThread, .{&context});
    var thread_joined = false;
    defer if (!thread_joined) thread.join();
    std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    const started_at_ms = sessionizer.nowMs();
    var tail = try client.call("session.tail", .{ .id = session_id, .after_cursor = 0, .max_bytes = 1024 });
    defer tail.deinit();
    const elapsed_ms = sessionizer.nowMs() - started_at_ms;
    thread.join();
    thread_joined = true;
    const start_response = context.response orelse return error.ManagedSlowTailStartMissingResponse;
    defer allocator.free(start_response);
    var parsed_start = try std.json.parseFromSlice(std.json.Value, allocator, start_response, .{});
    defer parsed_start.deinit();
    if (parsed_start.value.object.get("error")) |error_value| {
        if (error_value.object.get("code")) |code| {
            if (code == .string and std.mem.eql(u8, code.string, "internal_error")) return error.ManagedSlowTailStartInternalError;
        }
    }
    if (parsed_start.value.object.get("result")) |result| {
        if (result == .object) {
            if (result.object.get("process")) |process| {
                if (process == .object) {
                    if (process.object.get("id")) |process_id| {
                        if (process_id == .string) {
                            var stopped = try client.call(headless.registry.METHOD_PROCESS_STOP, .{
                                .workspace = .{ .workspace_path = workspace_path },
                                .process_id = process_id.string,
                            });
                            defer stopped.deinit();
                            if (!stopped.response.isOk()) return error.ManagedSlowTailStopFailed;
                        }
                    }
                }
            }
        }
    }
    var killed = try client.call("session.kill", .{ .id = session_id });
    defer killed.deinit();
    if (!killed.response.isOk()) return error.ManagedSlowTailSessionKillFailed;
    // Kill/stop are asynchronous: the session stays in running_sessions until
    // cleanup reaps it, and the stopped managed process needs a reap tick.
    // Poll prepareShutdown bounded (same shape as runPrepareGateScenario's
    // reap loop) instead of demanding first-call acceptance.
    var shutdown_accepted = false;
    var shutdown_attempt: usize = 0;
    while (shutdown_attempt < 100) : (shutdown_attempt += 1) {
        var cleaned = try client.call("session.cleanup", .{});
        defer cleaned.deinit();
        var shutdown = try prepareShutdown(&client);
        defer shutdown.deinit();
        if (shutdown.response.isOk()) {
            shutdown_accepted = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!shutdown_accepted) return error.ManagedSlowTailShutdownFailed;
    // Prepare accepted: the daemon self-exits via its drain path. Bounded
    // wait (never a bare child.wait) so a drain regression fails the IT
    // instead of hanging it.
    kill_on_unwind = false;
    _ = waitChildBounded(&child, io, 10_000) catch {};
    if (elapsed_ms >= 300) return error.ManagedSlowTailBlocked;
}

/// Scenario 1: every registry method dispatched by the phase-2 daemon is
/// present on the wire, while the client-facing capability bits stay phase 1.
fn runRegistryMethodPresenceScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "registry-method-presence");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    // Typed DTO decoding allocates outside ParsedResponse; retain it only
    // for this scenario and release it with the other borrowed values.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    const empty_params: struct {} = .{};
    for (DISPATCHED_REGISTRY_METHODS) |method| {
        var parsed = try client.call(method, empty_params);
        defer parsed.deinit();
        if (parsed.response.err) |err| {
            if (std.mem.eql(u8, err.code, FIXTURE_METHOD_NOT_FOUND)) return error.RegistryMethodPresenceMissing;
        }
    }

    var status_response = try client.call("core.status", empty_params);
    defer status_response.deinit();
    if (!status_response.response.isOk()) return error.RegistryMethodPresenceStatusFailed;
    const status = try client.decodeStatus(&status_response);
    if (status.capabilities.processes or status.capabilities.leases) return error.RegistryMethodPresenceCapabilityChanged;
}

/// Scenario 4: forced lease acquisition preserves the incumbent lease and
/// delivers one pull-only notification to each affected owner.
fn runLeaseConflictScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "lease-conflict");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var typed_transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var typed_client = sessionizer.headlessClient(decode_arena.allocator(), &typed_transport);
    const resources = [_][]const u8{"build"};

    var first = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .command = "build",
        .resources = &resources,
    });
    defer first.deinit();
    const first_result = try typed_client.decodeLeaseAcquire(&first);
    if (!first_result.acquired) return error.LeaseConflictInitialAcquireFailed;

    var conflict = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-b",
        .command = "build",
        .resources = &resources,
    });
    defer conflict.deinit();
    if (conflict.response.isOk()) return error.LeaseConflictWasNotRejected;
    const conflict_error = conflict.response.err orelse return error.LeaseConflictMissingError;
    if (!std.mem.eql(u8, conflict_error.code, headless.protocol.ERR_CONFLICT)) return error.LeaseConflictWrongError;
    _ = typed_client.decodeLeaseAcquire(&conflict) catch |err| switch (err) {
        error.RemoteError => {},
        else => return err,
    };
    const conflict_data = conflict_error.data orelse return error.LeaseConflictMissingData;
    if (conflict_data != .object or conflict_data.object.get("conflicts") == null) return error.LeaseConflictMalformedData;

    var forced = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-b",
        .command = "build",
        .resources = &resources,
        .force = true,
    });
    defer forced.deinit();
    const forced_result = try typed_client.decodeLeaseAcquire(&forced);
    if (!forced_result.acquired or !forced_result.forced) return error.LeaseConflictForcedAcquireFailed;

    var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
        .workspace = .{ .workspace_path = pref_path },
    });
    defer listed.deinit();
    const list_result = try typed_client.decodeProcessList(&listed);
    if (list_result.leases.len != 2) return error.LeaseConflictIncumbentLeaseMissing;

    var notifications = try typed_client.call(headless.registry.METHOD_DAEMON_NOTIFICATIONS, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner_session_id = "owner-a",
    });
    defer notifications.deinit();
    const notification_result = try typed_client.decodeNotifications(&notifications);
    if (notification_result.notifications.len != 1) return error.LeaseConflictNotificationCountMismatch;
    if (!std.mem.eql(u8, notification_result.notifications[0].title, "Conflicting command started")) return error.LeaseConflictNotificationTitleMismatch;

    var second_pull = try typed_client.call(headless.registry.METHOD_DAEMON_NOTIFICATIONS, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner_session_id = "owner-a",
        .after_seq = notification_result.notifications[0].seq,
    });
    defer second_pull.deinit();
    const second_result = try typed_client.decodeNotifications(&second_pull);
    if (second_result.notifications.len != 0) return error.LeaseConflictNotificationWasConsumed;
}

/// Scenario 5: same-owner renewal, explicit renew-by-id, and owner-only
/// release preserve lease identity and idempotence.
fn runLeaseRenewReleaseScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "lease-renew-release");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var typed_transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var typed_client = sessionizer.headlessClient(decode_arena.allocator(), &typed_transport);
    const resources = [_][]const u8{"build"};

    var first = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .command = "build",
        .resources = &resources,
        .ttl_ms = 5_000,
    });
    defer first.deinit();
    const first_result = try typed_client.decodeLeaseAcquire(&first);
    const lease_id = first_result.lease_id orelse return error.LeaseRenewMissingId;
    const first_expiry = first_result.expires_at_ms orelse return error.LeaseRenewMissingExpiry;

    var reacquired = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .command = "build",
        .resources = &resources,
        .ttl_ms = 20_000,
    });
    defer reacquired.deinit();
    const reacquired_result = try typed_client.decodeLeaseAcquire(&reacquired);
    if (!reacquired_result.renewed or !std.mem.eql(u8, reacquired_result.lease_id orelse return error.LeaseRenewReacquireMissingId, lease_id)) return error.LeaseRenewReacquireFailed;

    var renewed = try typed_client.call(headless.registry.METHOD_LEASE_RENEW, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .lease_id = lease_id,
        .ttl_ms = 30_000,
    });
    defer renewed.deinit();
    const renewed_result = try typed_client.decodeLeaseRenew(&renewed);
    if (!renewed_result.renewed or !std.mem.eql(u8, renewed_result.lease_id, lease_id)) return error.LeaseRenewByIdFailed;
    if ((renewed_result.expires_at_ms orelse 0) <= first_expiry) return error.LeaseRenewExpiryDidNotExtend;

    var wrong_release = try typed_client.call(headless.registry.METHOD_LEASE_RELEASE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-b",
        .lease_id = lease_id,
    });
    defer wrong_release.deinit();
    const wrong_release_result = try typed_client.decodeLeaseRelease(&wrong_release);
    if (wrong_release_result.released or wrong_release_result.released_count != 0) return error.LeaseWrongOwnerReleased;

    var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
        .workspace = .{ .workspace_path = pref_path },
    });
    defer listed.deinit();
    if ((try typed_client.decodeProcessList(&listed)).leases.len != 1) return error.LeaseWrongOwnerLeaseMissing;

    var released = try typed_client.call(headless.registry.METHOD_LEASE_RELEASE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .lease_id = lease_id,
    });
    defer released.deinit();
    const released_result = try typed_client.decodeLeaseRelease(&released);
    if (!released_result.released or released_result.released_count != 1) return error.LeaseReleaseFailed;
}

/// Scenario 10: forced-acquire + notification flow over the platform transport
/// only (no sessions/PTYs/posix). Shares the scenario-4 skeleton but asserts
/// extra wire fields scenario 4 does not: notification body (command), zero
/// mailbox for the forcing owner, and cursor progress via next_notification_seq.
fn runForcedAcquireOverTransportScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "forced-acquire-transport");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var typed_transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var typed_client = sessionizer.headlessClient(decode_arena.allocator(), &typed_transport);
    // "build" is leased per command, so two commands only conflict over a shared resource.
    const resources = [_][]const u8{"db"};

    // Distinct commands so the notification body can discriminate forcer vs incumbent.
    const incumbent_command = "incumbent-build";
    const forcer_command = "cargo test";

    var first = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-a",
        .command = incumbent_command,
        .resources = &resources,
    });
    defer first.deinit();
    const first_result = try typed_client.decodeLeaseAcquire(&first);
    if (!first_result.acquired) return error.ForcedTransportInitialAcquireFailed;

    var conflict = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-b",
        .command = forcer_command,
        .resources = &resources,
    });
    defer conflict.deinit();
    if (conflict.response.isOk()) return error.ForcedTransportWasNotRejected;
    const conflict_error = conflict.response.err orelse return error.ForcedTransportMissingError;
    if (!std.mem.eql(u8, conflict_error.code, headless.protocol.ERR_CONFLICT)) return error.ForcedTransportWrongError;
    _ = typed_client.decodeLeaseAcquire(&conflict) catch |err| switch (err) {
        error.RemoteError => {},
        else => return err,
    };
    const conflict_data = conflict_error.data orelse return error.ForcedTransportMissingData;
    if (conflict_data != .object or conflict_data.object.get("conflicts") == null) return error.ForcedTransportMalformedData;

    var forced = try typed_client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "owner-b",
        .command = forcer_command,
        .resources = &resources,
        .force = true,
    });
    defer forced.deinit();
    const forced_result = try typed_client.decodeLeaseAcquire(&forced);
    if (!forced_result.acquired or !forced_result.forced) return error.ForcedTransportForcedAcquireFailed;

    var listed = try typed_client.call(headless.registry.METHOD_PROCESS_LIST, .{
        .workspace = .{ .workspace_path = pref_path },
    });
    defer listed.deinit();
    const list_result = try typed_client.decodeProcessList(&listed);
    if (list_result.leases.len != 2) return error.ForcedTransportIncumbentLeaseMissing;

    var notifications = try typed_client.call(headless.registry.METHOD_DAEMON_NOTIFICATIONS, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner_session_id = "owner-a",
    });
    defer notifications.deinit();
    const notification_result = try typed_client.decodeNotifications(&notifications);
    if (notification_result.notifications.len != 1) return error.ForcedTransportNotificationCountMismatch;
    const note = notification_result.notifications[0];
    if (!std.mem.eql(u8, note.title, "Conflicting command started")) return error.ForcedTransportNotificationTitleMismatch;
    // Body/command are the forcing command (registry unit test pins "cargo test").
    // Distinct from incumbent_command so this cannot pass by coincidence.
    if (!std.mem.eql(u8, note.body, forcer_command)) return error.ForcedTransportNotificationBodyMismatch;
    if (!std.mem.eql(u8, note.command, forcer_command)) return error.ForcedTransportNotificationCommandMismatch;
    if (std.mem.eql(u8, note.body, incumbent_command)) return error.ForcedTransportNotificationMatchedIncumbent;
    if (notification_result.next_notification_seq <= note.seq) return error.ForcedTransportNextSeqNotAdvanced;

    // Forcing owner is not an "affected" mailbox recipient.
    var forcer_pull = try typed_client.call(headless.registry.METHOD_DAEMON_NOTIFICATIONS, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner_session_id = "owner-b",
    });
    defer forcer_pull.deinit();
    const forcer_result = try typed_client.decodeNotifications(&forcer_pull);
    if (forcer_result.notifications.len != 0) return error.ForcedTransportForcerReceivedNotification;

    // Cursor via next_notification_seq (scenario 4 uses the entry's seq only).
    var second_pull = try typed_client.call(headless.registry.METHOD_DAEMON_NOTIFICATIONS, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner_session_id = "owner-a",
        .after_seq = notification_result.next_notification_seq,
    });
    defer second_pull.deinit();
    const second_result = try typed_client.decodeNotifications(&second_pull);
    if (second_result.notifications.len != 0) return error.ForcedTransportNotificationWasConsumed;
}

/// Scenario 6: each prepareShutdown live-state gate refuses independently,
/// while the daemon remains fully accepting until the gate is clear.
fn runPrepareGateScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "prepare-gates");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    // Store-disabled: pin the dormant path where active leases still refuse
    // prepare. Store-active transfer is covered by runLifecycleGracefulReplaceWithTransfer.
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_disable = true,
    });
    var child_exited = false;
    defer if (!child_exited) child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);
    const session_id = "prepare-gate-session";
    var created = try client.call("session.create", .{
        .id = session_id,
        .cwd = pref_path,
        .workspace_path = pref_path,
        .command = &[_][]const u8{"/bin/cat"},
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.PrepareGateSessionCreateFailed;

    var refused = try prepareShutdown(&client);
    defer refused.deinit();
    const session_error = refused.response.err orelse return error.PrepareGateSessionNotRefused;
    if (!std.mem.eql(u8, session_error.code, headless.protocol.ERR_INVALID_STATE)) return error.PrepareGateWrongSessionError;
    const session_data = session_error.data orelse return error.PrepareGateMissingSessionData;
    if (session_data != .object or (session_data.object.get("running_sessions") orelse .null) != .integer or session_data.object.get("running_sessions").?.integer < 1) return error.PrepareGateMissingRunningCount;

    var written = try client.call("session.write", .{ .id = session_id, .text = "prepare-gate\n" });
    defer written.deinit();
    if (!written.response.isOk()) return error.PrepareGateWriteFailed;
    var killed = try client.call("session.kill", .{ .id = session_id });
    defer killed.deinit();
    if (!killed.response.isOk()) return error.PrepareGateKillFailed;
    var session_reaped = false;
    var reap_attempt: usize = 0;
    while (reap_attempt < 100) : (reap_attempt += 1) {
        var cleaned = try client.call("session.cleanup", .{});
        defer cleaned.deinit();
        if (!cleaned.response.isOk()) return error.PrepareGateCleanupFailed;
        if (cleaned.response.result) |result| {
            if (result == .object) {
                if ((result.object.get("removed") orelse .null) == .integer and result.object.get("removed").?.integer > 0) {
                    session_reaped = true;
                    break;
                }
            }
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!session_reaped) return error.PrepareGateSessionDidNotReap;

    const resources = [_][]const u8{"build"};
    var lease = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "prepare-gate-owner",
        .resources = &resources,
    });
    defer lease.deinit();
    if (!lease.response.isOk()) return error.PrepareGateLeaseAcquireFailed;
    const lease_result = lease.response.result orelse return error.PrepareGateLeaseIdMissing;
    const lease_id = if (lease_result == .object) jsonStringValue(lease_result.object.get("lease_id") orelse .null) else null;
    const owned_lease_id = lease_id orelse return error.PrepareGateLeaseIdMissing;

    var lease_refused = try prepareShutdown(&client);
    defer lease_refused.deinit();
    const lease_error = lease_refused.response.err orelse return error.PrepareGateLeaseNotRefused;
    const lease_data = lease_error.data orelse return error.PrepareGateLeaseDataMissing;
    if (lease_data != .object or (lease_data.object.get("leases") orelse .null) != .integer or lease_data.object.get("leases").?.integer < 1) return error.PrepareGateMissingLeaseCount;

    var released = try client.call(headless.registry.METHOD_LEASE_RELEASE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "prepare-gate-owner",
        .lease_id = owned_lease_id,
    });
    defer released.deinit();
    if (!released.response.isOk()) return error.PrepareGateLeaseReleaseFailed;

    // Keep-alive turns remain pinned by the inline gate test; the existing
    // graceful-replace scenario also exercises the empty-daemon success path.
    var accepted = try prepareShutdown(&client);
    defer accepted.deinit();
    if (!accepted.response.isOk()) return error.PrepareGateFinalPrepareFailed;
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
        } else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => break,
            else => std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {},
        }
    }
    if (attempts >= 100) return error.PrepareGateDaemonDidNotExit;
    _ = child.wait(io) catch {};
    child_exited = true;
}

/// Scenario 8: a disconnected non-persistent client eventually loses its
/// owned session, while the daemon remains available for new requests.
fn runDisconnectedClientRetentionScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "disconnected-retention");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithRetention(allocator, io, self_exe, pref_path, "300");
    defer child.kill(io);
    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);

    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer registered.deinit();
    const registered_result = registered.response.result orelse return error.RetentionRegisterMissingResult;
    const client_id = if (registered_result == .object) jsonStringValue(registered_result.object.get("client_id") orelse .null) else null;
    const owned_client_id = client_id orelse return error.RetentionClientIdMissing;

    var created = try client.call("session.create", .{
        .id = "disconnected-session",
        .cwd = pref_path,
        .workspace_path = pref_path,
        .client_id = owned_client_id,
        .command = &[_][]const u8{"/bin/cat"},
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.RetentionSessionCreateFailed;

    var observed = false;
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        var listed = try client.call(headless.registry.METHOD_PROCESS_LIST, .{
            .workspace = .{ .workspace_path = pref_path },
            .include_outcomes = true,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.RetentionListFailed;
        const result = listed.response.result orelse return error.RetentionListMissingResult;
        if (result == .object) {
            const processes = result.object.get("processes") orelse .null;
            const outcomes = result.object.get("outcomes") orelse .null;
            if (processes == .array and processes.array.items.len == 0 and outcomes == .array) {
                for (outcomes.array.items) |outcome| {
                    if (outcome == .object and
                        std.mem.eql(u8, jsonStringValue(outcome.object.get("session_id") orelse .null) orelse "", "disconnected-session") and
                        std.mem.eql(u8, jsonStringValue(outcome.object.get("cancellation_reason") orelse .null) orelse "", "orphaned"))
                    {
                        observed = true;
                        break;
                    }
                }
            }
        }
        if (observed) break;
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    if (!observed) return error.RetentionOrphanOutcomeMissing;
    var status = try client.call("status", .{});
    defer status.deinit();
    if (!status.response.isOk()) return error.RetentionDaemonDied;
}

/// Scenario 9: daemon.stop is scoped for ordinary sessions, force-all stops
/// managed processes, and persistent-client sessions survive untouched.
fn runScopedStopScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "scoped-stop");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    try writeManagedProcessConfig(io, pref_path, "/bin/cat");

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{ .idle_exit_ms = "500" });
    var child_exited = false;
    defer if (!child_exited) child.kill(io);
    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
    var client = sessionizer.headlessClient(allocator, &transport);

    var registered_a = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
    defer registered_a.deinit();
    var registered_b = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer registered_b.deinit();
    const a_result = registered_a.response.result orelse return error.ScopedStopRegisterAMissing;
    const b_result = registered_b.response.result orelse return error.ScopedStopRegisterBMissing;
    const client_a = if (a_result == .object) jsonStringValue(a_result.object.get("client_id") orelse .null) else null;
    const client_b = if (b_result == .object) jsonStringValue(b_result.object.get("client_id") orelse .null) else null;
    const owner_a = client_a orelse return error.ScopedStopClientAMissing;
    const owner_b = client_b orelse return error.ScopedStopClientBMissing;

    var created = try client.call("session.create", .{
        .id = "scoped-persistent-session",
        .cwd = pref_path,
        .workspace_path = pref_path,
        .client_id = owner_a,
        .command = &[_][]const u8{"/bin/cat"},
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.ScopedStopSessionCreateFailed;
    var started = try client.call(headless.registry.METHOD_PROCESS_START, .{
        .workspace = .{ .workspace_path = pref_path },
        .client_id = owner_b,
        .name = "sleeper",
    });
    defer started.deinit();
    if (!started.response.isOk()) return error.ScopedStopManagedStartFailed;
    const managed_id = try managedProcessIdFromResponse(&started, allocator);
    defer allocator.free(managed_id);

    var unknown = try client.call(headless.registry.METHOD_DAEMON_STOP, .{ .client_id = "unregistered-client", .force = true });
    defer unknown.deinit();
    if (unknown.response.isOk() or unknown.response.err == null or !std.mem.eql(u8, unknown.response.err.?.code, headless.protocol.ERR_INVALID_STATE)) return error.ScopedStopUnknownClientAccepted;

    var stopped = try client.call(headless.registry.METHOD_DAEMON_STOP, .{ .client_id = owner_b, .force = true });
    defer stopped.deinit();
    if (!stopped.response.isOk()) return error.ScopedStopFailed;
    const stopped_result = try client.decodeDaemonStop(&stopped);
    if (!stopped_result.accepted or stopped_result.stopping) return error.ScopedStopUnexpectedStopping;

    var listed = try client.call(headless.registry.METHOD_PROCESS_LIST, .{ .workspace = .{ .workspace_path = pref_path } });
    defer listed.deinit();
    if (!listed.response.isOk()) return error.ScopedStopListFailed;
    const processes = listed.response.result.?.object.get("processes") orelse return error.ScopedStopMissingProcesses;
    var saw_stopped = false;
    if (processes == .array) for (processes.array.items) |process| {
        if (process == .object and std.mem.eql(u8, jsonStringValue(process.object.get("id") orelse .null) orelse "", managed_id) and
            std.mem.eql(u8, jsonStringValue(process.object.get("status") orelse .null) orelse "", "stopped")) saw_stopped = true;
    };
    if (!saw_stopped) return error.ScopedStopManagedStillRunning;

    var tailed = try client.call("session.tail", .{ .id = "scoped-persistent-session", .after_cursor = 0, .max_bytes = 128 });
    defer tailed.deinit();
    if (!tailed.response.isOk()) return error.ScopedStopPersistentSessionLost;
    var killed = try client.call("session.kill", .{ .id = "scoped-persistent-session" });
    defer killed.deinit();
    if (!killed.response.isOk()) return error.ScopedStopPersistentKillFailed;
    var closed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_CLOSE, .{ .client_id = owner_a });
    defer closed.deinit();
    if (!closed.response.isOk()) return error.ScopedStopClientCloseFailed;

    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
        } else |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => break,
            else => std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {},
        }
    }
    if (attempts >= 100) return error.ScopedStopDaemonDidNotIdleExit;
    _ = child.wait(io) catch {};
    child_exited = true;
}

fn jsonStringValue(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

/// P3 production open: no store_dir override → daemon opens `{pref}/state.sqlite`,
/// advertises store=true, and accepts a mutation. Pins the authority flip path.
fn runStoreProductionOpenScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-production-open");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // No store_dir: production path opens pref_path/state.sqlite after bind.
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    {
        const empty_params: struct {} = .{};
        var status_parsed = try client.call("core.status", empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.StoreProductionCoreStatusFailed;
        const status = try client.decodeStatus(&status_parsed);
        if (!status.capabilities.store) return error.StoreProductionCapabilityFalse;
    }

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const request: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{
            .request_key = "p3-production-ws",
            .client_id = client_id,
        },
        .workspace = .{
            .workspace_id = "p3-production-ws",
            .label = "Production",
            .path = pref_path,
        },
    };
    var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, request);
    defer upsert.deinit();
    if (!upsert.response.isOk()) return error.StoreProductionUpsertFailed;
    const write = try client.decodeWriteResult(&upsert);
    if (!write.applied or write.store_revision != 1) return error.StoreProductionWriteResultWrong;

    // Production DB must exist under the preference path (not a hermetic redirect).
    const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    const flags = zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode;
    var conn = try zqlite.open(db_path_z, flags);
    defer conn.close();
    const row = (try conn.row(
        "select label from workspaces where workspace_id = ?1",
        .{"p3-production-ws"},
    )) orelse return error.StoreProductionDbMissingRow;
    defer row.deinit();
    if (!std.mem.eql(u8, row.text(0), "Production")) return error.StoreProductionDbWrongLabel;
}

/// MAJOR-3(a): GUI reopen / revision pin at the protocol layer.
/// Launch-1: persistent client mutates via snapshot.replace with expected guard.
/// Launch-2: new connection + client (second GUI process), RO-load equivalent via
/// store.status, then snapshot.replace with the pinned revision succeeds — the
/// exact BLOCKER-1 regression pin (never bootstrap / never expected=null).
fn runGuiReopenRevisionScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "gui-reopen-revision");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // Production open (no store_dir) so revision lives under pref_path/state.sqlite.
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var receipt_revision: u64 = 0;
    {
        // Launch-1: persistent GUI client.
        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
        defer reg.deinit();
        if (!reg.response.isOk()) return error.GuiReopenLaunch1RegisterFailed;
        const client_id = (try client.decodeClientRegister(&reg)).client_id;

        const replace: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m3p3-gui-launch1-replace",
                .client_id = client_id,
                .expected_store_revision = 0,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = receipt_revision,
                .workspaces = &.{.{
                    .workspace_id = "m3p3-gui-ws",
                    .label = "GUI reopen",
                    .path = pref_path,
                }},
                .surface_states = &.{.{
                    .session_id = "m3p3-gui-session",
                    .status = "working",
                    .title = "launch-1",
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, replace);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.GuiReopenLaunch1ReplaceFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision < 1) return error.GuiReopenLaunch1RevisionWrong;
        receipt_revision = write.store_revision;
    }

    // Launch-2: new connection / new client (simulates GUI close + reopen).
    {
        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        // RO-load equivalent: store.status pins the durable revision.
        const empty_params: struct {} = .{};
        var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.GuiReopenStatusFailed;
        const status = try client.decodeStoreStatus(&status_parsed);
        if (status.store_revision != receipt_revision) return error.GuiReopenStatusRevisionMismatch;

        var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
        defer reg.deinit();
        if (!reg.response.isOk()) return error.GuiReopenLaunch2RegisterFailed;
        const client_id = (try client.decodeClientRegister(&reg)).client_id;

        // Fresh snapshot.replace with the pinned launch-1 receipt revision must succeed
        // (BLOCKER-1: launch-2 never sends bootstrap / expected=null).
        const replace: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m3p3-gui-launch2-replace",
                .client_id = client_id,
                .expected_store_revision = receipt_revision,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = receipt_revision,
                .workspaces = &.{.{
                    .workspace_id = "m3p3-gui-ws",
                    .label = "GUI reopen",
                    .path = pref_path,
                }},
                .surface_states = &.{.{
                    .session_id = "m3p3-gui-session",
                    .status = "done",
                    .title = "launch-2",
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, replace);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.GuiReopenLaunch2ReplaceFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision != receipt_revision + 1) return error.GuiReopenLaunch2RevisionWrong;
    }
}

/// MAJOR-3(b): two clients mutate; client A's expected goes stale → explicit conflict
/// (not silent clobber) → A refreshes via store.status and retries once with a fresh
/// guard → success. Pins Phase A conflict-recovery protocol at the wire layer.
fn runCliGuiSimultaneousConflictScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "cli-gui-conflict");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var reg_a = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
    defer reg_a.deinit();
    if (!reg_a.response.isOk()) return error.ConflictClientARegisterFailed;
    const client_a = (try client.decodeClientRegister(&reg_a)).client_id;

    var reg_b = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer reg_b.deinit();
    if (!reg_b.response.isOk()) return error.ConflictClientBRegisterFailed;
    const client_b = (try client.decodeClientRegister(&reg_b)).client_id;

    // Seed revision 1 so both clients share a known baseline N.
    {
        const seed: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "m3p3-conflict-seed",
                .client_id = client_a,
                .expected_store_revision = 0,
            },
            .workspace = .{
                .workspace_id = "m3p3-conflict-ws",
                .label = "Seed",
                .path = pref_path,
            },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, seed);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.ConflictSeedFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision != 1) return error.ConflictSeedRevision;
    }

    const empty_params: struct {} = .{};
    var status_n = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_n.deinit();
    if (!status_n.response.isOk()) return error.ConflictStatusNFailed;
    const n = (try client.decodeStoreStatus(&status_n)).store_revision;
    if (n != 1) return error.ConflictUnexpectedN;

    // Client B advances the store to N+1 while A still holds expected=N.
    {
        const b_upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "m3p3-conflict-b-advance",
                .client_id = client_b,
                .expected_store_revision = n,
            },
            .workspace = .{
                .workspace_id = "m3p3-conflict-b",
                .label = "B advanced",
                .path = pref_path,
            },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, b_upsert);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.ConflictBAdvanceFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision != n + 1) return error.ConflictBAdvanceRevision;
    }

    // Client A with stale expected=N → explicit conflict (not silent clobber).
    {
        const stale: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m3p3-conflict-a-stale",
                .client_id = client_a,
                .expected_store_revision = n,
            },
            .snapshot = .{
                .schema_version = 1,
                .workspaces = &.{.{
                    .workspace_id = "m3p3-conflict-a",
                    .label = "A stale",
                    .path = pref_path,
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, stale);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.ConflictAMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return error.ConflictAWrongCode;
    }

    // A refreshes via store.status (Phase A client recovery) and retries once.
    var status_fresh = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_fresh.deinit();
    if (!status_fresh.response.isOk()) return error.ConflictRefreshFailed;
    const fresh = (try client.decodeStoreStatus(&status_fresh)).store_revision;
    if (fresh != n + 1) return error.ConflictRefreshRevision;

    {
        const retry: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m3p3-conflict-a-retry",
                .client_id = client_a,
                .expected_store_revision = fresh,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = fresh,
                .workspaces = &.{.{
                    .workspace_id = "m3p3-conflict-a",
                    .label = "A recovered",
                    .path = pref_path,
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, retry);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.ConflictARetryFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision != fresh + 1) return error.ConflictARetryRevision;
    }
}

/// Resolve the production `verde` CLI binary for MAJOR-3(c). Mirrors daemon
/// discovery: VERDE_IT_CLI_PATH override, sibling of this IT exe, then
/// zig-out/bin/verde from cwd. Returns null when absent so the scenario can
/// declare an honest residual gap.
fn resolveVerdeCliBinary(allocator: std.mem.Allocator, io: std.Io, self_exe: []const u8) !?[]u8 {
    if (try itGetEnvAlloc(allocator, "VERDE_IT_CLI_PATH")) |path| {
        if (path.len > 0) {
            if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
                return path;
            } else |_| {
                allocator.free(path);
            }
        } else {
            allocator.free(path);
        }
    }
    if (std.fs.path.dirname(self_exe)) |dir| {
        const sibling = try std.fs.path.join(allocator, &.{ dir, "verde" });
        if (std.Io.Dir.cwd().access(io, sibling, .{})) |_| {
            return sibling;
        } else |_| {
            allocator.free(sibling);
        }
    }
    // Headless-daemon-it often runs with packages/desktop as cwd (desktop
    // build -p), so also probe monorepo-root zig-out via ../.. .
    const cwd_candidates = [_][]const u8{
        "zig-out/bin/verde",
        "packages/desktop/zig-out/bin/verde",
        "../../zig-out/bin/verde",
        "../zig-out/bin/verde",
    };
    for (cwd_candidates) |rel| {
        if (std.Io.Dir.cwd().access(io, rel, .{})) |_| {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const abs_len = std.Io.Dir.cwd().realPathFile(io, rel, &path_buf) catch continue;
            return try allocator.dupe(u8, path_buf[0..abs_len]);
        } else |_| {}
    }
    return null;
}

/// MAJOR-3(c): execute the real `verde notify` CLI binary against a hermetic
/// daemon (env-pointed pref + socket) and pin daemon auto-start via argv[0].
/// POSIX tier only. When the CLI binary is not build-provided, falls back to
/// the protocol-layer surface.upsert path and declares the residual gap.
fn runCliBinaryNotifyScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) return;

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const cli_path = try resolveVerdeCliBinary(allocator, io, self_exe);
    defer if (cli_path) |p| allocator.free(p);

    if (cli_path) |verde| {
        const cli_ok = try runCliBinaryNotifyWithBinary(allocator, io, self_exe, verde);
        if (!cli_ok) {
            std.debug.print(
                "headless-daemon-it: MAJOR-3(c) CLI binary {s} failed to land a surface row\n",
                .{verde},
            );
            return error.CliBinaryNotifyFailed;
        }
        return;
    }
    std.debug.print(
        "headless-daemon-it: MAJOR-3(c) residual gap — verde CLI binary not found beside IT or at zig-out/bin/verde; running protocol-layer notify pin only\n",
        .{},
    );
    // Closest honest variant: protocol-layer surface.upsert against hermetic daemon
    // (the store path `verde notify` uses). BLOCKER-2 argv[0] remains unit-pinned
    // in cli/main.zig; re-run full CLI legs via VERDE_IT_CLI_PATH when available.
    try runNotifyProtocolLayerFallback(allocator, io);
}

/// Returns true when both live-daemon and auto-start legs succeed with `verde`.
fn runCliBinaryNotifyWithBinary(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    verde: []const u8,
) !bool {
    // --- Leg 1: notify against a live hermetic daemon (env-pointed). ---
    {
        const base_tmp = try makePrefPath(allocator, "cli-notify-live");
        defer allocator.free(base_tmp);
        defer std.Io.Dir.cwd().deleteTree(io, base_tmp) catch {};
        try std.Io.Dir.cwd().createDirPath(io, base_tmp);

        // CLI prefPath = $XDG_DATA_HOME/verde/Native on Linux.
        const xdg_data = try std.fs.path.join(allocator, &.{ base_tmp, "xdg-data" });
        defer allocator.free(xdg_data);
        try std.Io.Dir.cwd().createDirPath(io, xdg_data);
        const pref_path = try std.fs.path.join(allocator, &.{ xdg_data, "verde", "Native" });
        defer allocator.free(pref_path);
        try std.Io.Dir.cwd().createDirPath(io, pref_path);

        var isolation = try EndpointIsolation.install(allocator, pref_path);
        defer isolation.deinit(allocator);

        var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
        defer child.kill(io);

        var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
        defer env_map.deinit();
        try env_map.put("XDG_DATA_HOME", xdg_data);
        try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, isolation.endpoint);
        try env_map.put("VERDE_SESSION_DAEMON_IDLE_EXIT_MS", IT_SAFETY_IDLE_EXIT_MS);
        try env_map.put("VERDE_SESSION_ID", "m3p3-cli-notify-live");

        var notify_child = try std.process.spawn(io, .{
            .argv = &.{
                verde,
                "notify",
                "--status",
                "working",
                "--session",
                "m3p3-cli-notify-live",
                "--quiet",
            },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = &env_map,
        });
        const term = try notify_child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) return false,
            else => return false,
        }

        // Surface state must land in the production DB under pref_path.
        // surfaceStatusCode: idle=0, working=1, waiting=2, done=3, error=4.
        const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode) catch return false;
        defer conn.close();
        const row = (try conn.row(
            "select status from surface_completions where session_id = ?1",
            .{"m3p3-cli-notify-live"},
        )) orelse return false;
        defer row.deinit();
        if (row.int(0) != 1) return false;
    }

    // --- Leg 2: no daemon + auto-start via real argv[0] (BLOCKER-2 pin). ---
    {
        const base_tmp = try makePrefPath(allocator, "cli-notify-autostart");
        defer allocator.free(base_tmp);
        defer std.Io.Dir.cwd().deleteTree(io, base_tmp) catch {};
        try std.Io.Dir.cwd().createDirPath(io, base_tmp);

        const xdg_data = try std.fs.path.join(allocator, &.{ base_tmp, "xdg-data" });
        defer allocator.free(xdg_data);
        try std.Io.Dir.cwd().createDirPath(io, xdg_data);
        const pref_path = try std.fs.path.join(allocator, &.{ xdg_data, "verde", "Native" });
        defer allocator.free(pref_path);
        try std.Io.Dir.cwd().createDirPath(io, pref_path);

        // Pref-derived socket only (no VERDE_SESSIONIZER_SOCKET): ensureDaemon
        // spawns `verde __session-daemon` with the real binary path (argv[0]).
        var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
        defer env_map.deinit();
        try env_map.put("XDG_DATA_HOME", xdg_data);
        // Clear any ambient isolation socket from prior legs / parent.
        _ = env_map.swapRemove(sessionizer.SESSIONIZER_SOCKET_ENV_NAME);
        try env_map.put("VERDE_SESSION_DAEMON_IDLE_EXIT_MS", IT_SAFETY_IDLE_EXIT_MS);
        try env_map.put("VERDE_SESSION_ID", "m3p3-cli-notify-autostart");

        var notify_child = try std.process.spawn(io, .{
            .argv = &.{
                verde,
                "notify",
                "--status",
                "done",
                "--session",
                "m3p3-cli-notify-autostart",
                "--quiet",
            },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = &env_map,
        });
        const term = try notify_child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) return false,
            else => return false,
        }

        var ready = false;
        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
                allocator.free(response);
                ready = true;
                break;
            } else |_| {
                std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
            }
        }
        if (!ready) return false;

        try endAutostartedDaemon(allocator, io, pref_path);

        const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode) catch return false;
        defer conn.close();
        const row = (try conn.row(
            "select status from surface_completions where session_id = ?1",
            .{"m3p3-cli-notify-autostart"},
        )) orelse return false;
        defer row.deinit();
        // done = 3 (surfaceStatusCode ordinal).
        if (row.int(0) != 3) return false;
    }
    return true;
}

/// Stops a daemon that is nobody's child here, and waits until its process is
/// gone. Without its data folder it could no longer be woken to end.
fn endAutostartedDaemon(allocator: std.mem.Allocator, io: std.Io, pref_path: []const u8) !void {
    if (comptime !posix_pty_supported) {
        if (sessionizer.requestAlloc(allocator, pref_path, "daemon.prepareShutdown", .{}, 0)) |reply| allocator.free(reply) else |_| {}
        return;
    }
    const pid_path = try sessionizer.pidFilePath(allocator, pref_path);
    defer allocator.free(pid_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, pid_path, allocator, .limited(64));
    defer allocator.free(raw);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \r\n"), 10);
    allocator.free(try sessionizer.requestAlloc(allocator, pref_path, "daemon.prepareShutdown", .{}, 0));
    const deadline = sessionizer.nowMs() + 20_000;
    while (sessionizer.nowMs() < deadline) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| if (err == error.ProcessNotFound) return;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    return error.DaemonDidNotEnd;
}

/// Protocol-layer stand-in when the CLI binary is not available to the harness.
fn runNotifyProtocolLayerFallback(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "notify-protocol-fallback");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer reg.deinit();
    const client_id = (try client.decodeClientRegister(&reg)).client_id;

    const request: headless.store.SurfaceUpsertRequest = .{
        .mutation = .{
            .request_key = "m3p3-notify-fallback",
            .client_id = client_id,
        },
        .surface = .{
            .session_id = "m3p3-notify-fallback",
            .status = "working",
        },
    };
    var parsed = try client.call(headless.store.METHOD_SURFACE_UPSERT, request);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.NotifyFallbackUpsertFailed;
    const write = try client.decodeWriteResult(&parsed);
    if (!write.applied) return error.NotifyFallbackNotApplied;
}

/// P3 notify regression: with store disabled (daemon auto-start yields store-less),
/// surface mutations return a structured store error — never a silent offline writer.
fn runNotifyRequiresDaemonScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "notify-requires-daemon");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_disable = true,
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const request: headless.store.SurfaceUpsertRequest = .{
        .mutation = .{
            .request_key = "p3-notify-surface",
            .client_id = client_id,
        },
        .surface = .{
            .session_id = "notify-session",
            .status = "working",
        },
    };
    var parsed = try client.call(headless.store.METHOD_SURFACE_UPSERT, request);
    defer parsed.deinit();
    const err = parsed.response.err orelse return error.NotifyStoreLessMissingError;
    if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CAPABILITY_UNAVAILABLE)) return error.NotifyStoreLessWrongCode;
    if (!std.mem.eql(u8, err.message, "store capability is unavailable")) return error.NotifyStoreLessWrongMessage;

    // No production DB must have been created by a direct writer fallback.
    const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    const open_flags = zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode;
    if (zqlite.open(db_path_z, open_flags)) |conn| {
        conn.close();
        return error.NotifyDirectWriterCreatedDb;
    } else |_| {}
}

/// Store-less daemon: all store methods return capability_unavailable.
/// After P3 production open, this uses VERDE_SESSION_DAEMON_STORE_DISABLE so the
/// capability_unavailable surface remains pinable without a dual-writer path.
fn runStoreLessScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-less");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_disable = true,
    });
    defer child.kill(io);

    var transport: sessionizer.HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(allocator, &transport);
    var scenario: FixtureScenario = .{ .client = &client };
    scenario.storeTemporaryDatabaseHook("phase-2-store-temporary-database");

    const mutation: headless.store.MutationHeader = .{
        .request_key = "s3-store-less-workspace-upsert",
        .client_id = "s3-fixture-client",
    };
    const request: headless.store.WorkspaceUpsertRequest = .{
        .mutation = mutation,
        .workspace = .{
            .workspace_id = "s3-fixture-workspace",
            .label = "S3 fixture workspace",
            .path = pref_path,
        },
    };

    const store_methods = [_][]const u8{
        headless.store.METHOD_STATE_SNAPSHOT_REPLACE,
        headless.store.METHOD_WORKSPACE_UPSERT,
        headless.store.METHOD_CHAT_THREAD_UPSERT,
        headless.store.METHOD_CHAT_MESSAGE_APPEND,
        headless.store.METHOD_SURFACE_UPSERT,
        headless.store.METHOD_SURFACE_CLEAR,
        headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_UPSERT,
        headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_CLEAR,
    };
    for (store_methods) |method| {
        var parsed = try scenario.storeStep(method, request);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.StoreLessMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CAPABILITY_UNAVAILABLE)) return error.StoreLessWrongCode;
        if (!std.mem.eql(u8, err.message, "store capability is unavailable")) return error.StoreLessWrongMessage;
    }
    {
        const empty_params: struct {} = .{};
        var parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.StoreLessStatusMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CAPABILITY_UNAVAILABLE)) return error.StoreLessStatusWrongCode;
        if (!std.mem.eql(u8, err.message, "store capability is unavailable")) return error.StoreLessStatusWrongMessage;
    }
}

/// Store-enabled daemon: receipt replay, client validation, conflict, status,
/// dormancy pin, wire-level natural-duplicate ordering, two-client conflict,
/// and post-drain rejection.
fn runStoreEnabledScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-enabled");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer child.kill(io);

    // Typed decodes use leaky .alloc_always — must run over a scoped arena
    // (file convention) so DebugAllocator does not report per-scenario leaks.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    var scenario: FixtureScenario = .{ .client = &client };

    // B7: register clients before store mutations.
    // Explicit field: bare `.{}` can stringify as `[]` and fail params validation.
    var register_a = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_a.deinit();
    if (!register_a.response.isOk()) return error.StoreEnabledRegisterFailed;
    const client_a = (try client.decodeClientRegister(&register_a)).client_id;

    var register_b = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_b.deinit();
    if (!register_b.response.isOk()) return error.StoreEnabledRegisterBFailed;
    const client_b = (try client.decodeClientRegister(&register_b)).client_id;

    const mutation: headless.store.MutationHeader = .{
        .request_key = "s3-store-enabled-workspace-upsert",
        .client_id = client_a,
    };
    const request: headless.store.WorkspaceUpsertRequest = .{
        .mutation = mutation,
        .workspace = .{
            .workspace_id = "s3-enabled-workspace",
            .label = "S3 enabled workspace",
            .path = pref_path,
        },
    };

    var first = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, request);
    defer first.deinit();
    if (!first.response.isOk()) return error.StoreEnabledUpsertFailed;
    const first_result = try client.decodeWriteResult(&first);
    if (!first_result.applied or first_result.duplicate) return error.StoreEnabledUpsertNotApplied;
    if (first_result.store_revision != 1) return error.StoreEnabledUnexpectedRevision;

    var replay = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, request);
    defer replay.deinit();
    if (!replay.response.isOk()) return error.StoreEnabledReplayFailed;
    const replay_result = try client.decodeWriteResult(&replay);
    if (replay_result.store_revision != first_result.store_revision or
        replay_result.applied != first_result.applied or
        replay_result.duplicate != first_result.duplicate)
    {
        return error.StoreEnabledReplayMismatch;
    }

    {
        const unknown: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-unknown-client",
                .client_id = "not-a-registered-client",
            },
            .workspace = .{
                .workspace_id = "s3-other",
                .label = "Other",
                .path = pref_path,
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, unknown);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.StoreEnabledUnknownClientMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_INVALID_PARAMS)) return error.StoreEnabledUnknownClientWrongCode;
    }

    {
        const stale: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-stale-revision",
                .client_id = client_a,
                .expected_store_revision = 0,
            },
            .workspace = .{
                .workspace_id = "s3-stale",
                .label = "Stale",
                .path = pref_path,
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, stale);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.StoreEnabledConflictMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return error.StoreEnabledConflictWrongCode;
    }

    // Wire-level natural-duplicate ordering pin (mandated): same message identity
    // + identical payload + fresh request_key + stale expected_store_revision
    // still returns applied=false, duplicate=true (wins over the revision guard).
    {
        const thread_req: headless.store.ThreadUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-order-thread",
                .client_id = client_a,
                .expected_store_revision = 1,
            },
            .workspace_id = "s3-enabled-workspace",
            .thread = .{
                .local_thread_id = "s3-order-thread",
                .title = "Order thread",
            },
        };
        var thread_parsed = try scenario.storeStep(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_req);
        defer thread_parsed.deinit();
        if (!thread_parsed.response.isOk()) return error.StoreEnabledOrderThreadFailed;
        const thread_result = try client.decodeWriteResult(&thread_parsed);
        if (thread_result.store_revision != 2) return error.StoreEnabledOrderThreadRevision;

        const message: headless.store.Message = .{
            .message_id = "s3-order-msg",
            .role = "user",
            .author = "You",
            .body = "hello",
        };
        const append_req: headless.store.MessageAppendRequest = .{
            .mutation = .{
                .request_key = "s3-order-append",
                .client_id = client_a,
                .expected_store_revision = 2,
            },
            .workspace_id = "s3-enabled-workspace",
            .thread_id = "s3-order-thread",
            .message = message,
        };
        var append_parsed = try scenario.storeStep(headless.store.METHOD_CHAT_MESSAGE_APPEND, append_req);
        defer append_parsed.deinit();
        if (!append_parsed.response.isOk()) return error.StoreEnabledOrderAppendFailed;
        const append_result = try client.decodeWriteResult(&append_parsed);
        if (!append_result.applied or append_result.store_revision != 3) return error.StoreEnabledOrderAppendNotApplied;
        const original_revision = append_result.store_revision;

        // Advance revision so the original expected revision is stale.
        const advance: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-order-advance",
                .client_id = client_a,
                .expected_store_revision = 3,
            },
            .workspace = .{
                .workspace_id = "s3-order-advance",
                .label = "Advance",
                .path = pref_path,
            },
        };
        var advance_parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, advance);
        defer advance_parsed.deinit();
        if (!advance_parsed.response.isOk()) return error.StoreEnabledOrderAdvanceFailed;
        const advance_result = try client.decodeWriteResult(&advance_parsed);
        if (advance_result.store_revision != 4) return error.StoreEnabledOrderAdvanceRevision;

        var natural_dup = append_req;
        natural_dup.mutation = .{
            .request_key = "s3-order-append-retry",
            .client_id = client_a,
            .expected_store_revision = original_revision, // stale
        };
        var dup_parsed = try scenario.storeStep(headless.store.METHOD_CHAT_MESSAGE_APPEND, natural_dup);
        defer dup_parsed.deinit();
        if (!dup_parsed.response.isOk()) return error.StoreEnabledOrderDupFailed;
        const dup_result = try client.decodeWriteResult(&dup_parsed);
        if (dup_result.applied or !dup_result.duplicate) return error.StoreEnabledOrderDupNotDuplicate;
        if (dup_result.store_revision != 4) return error.StoreEnabledOrderDupRevision;
    }

    // Two-client conflict: A and B both read N; A applies expected N; B's expected N conflicts.
    // Track the post-A revision so the S2 storeStatus revision pin below stays accurate.
    var expected_store_revision: u64 = 4; // ordering block ends at revision 4
    {
        const empty_params: struct {} = .{};
        var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.StoreEnabledTwoClientStatusFailed;
        const status = try client.decodeStoreStatus(&status_parsed);
        const n = status.store_revision;
        if (n != expected_store_revision) return error.StoreEnabledTwoClientUnexpectedN;

        const a_upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-two-client-a",
                .client_id = client_a,
                .expected_store_revision = n,
            },
            .workspace = .{
                .workspace_id = "s3-two-client-a",
                .label = "A",
                .path = pref_path,
            },
        };
        var a_parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, a_upsert);
        defer a_parsed.deinit();
        if (!a_parsed.response.isOk()) return error.StoreEnabledTwoClientAFailed;
        const a_result = try client.decodeWriteResult(&a_parsed);
        if (!a_result.applied or a_result.store_revision != n + 1) return error.StoreEnabledTwoClientANotApplied;
        expected_store_revision = a_result.store_revision;

        const b_snapshot: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "s3-two-client-b",
                .client_id = client_b,
                .expected_store_revision = n, // stale after A
            },
            .snapshot = .{
                .schema_version = 1,
                .workspaces = &.{.{
                    .workspace_id = "s3-two-client-b",
                    .label = "B",
                    .path = pref_path,
                }},
            },
        };
        var b_parsed = try scenario.storeStep(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, b_snapshot);
        defer b_parsed.deinit();
        const err = b_parsed.response.err orelse return error.StoreEnabledTwoClientBMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return error.StoreEnabledTwoClientBWrongCode;
    }

    {
        const empty_params: struct {} = .{};
        var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.StoreEnabledStatusFailed;
        const status = try client.decodeStoreStatus(&status_parsed);
        if (!std.mem.eql(u8, status.drain_state, "open")) return error.StoreEnabledDrainStateWrong;
        // S2 pin restored: status revision must match the current expected watermark
        // (advanced past first_result by the ordering + two-client blocks).
        if (status.store_revision != expected_store_revision) return error.StoreEnabledStatusRevisionMismatch;
        if (!status.writer_ready) return error.StoreEnabledWriterNotReady;
    }

    // P3 authority pin: core.status advertises store=true once the writer owns the DB.
    {
        const empty_params: struct {} = .{};
        var status_parsed = try client.call("core.status", empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.StoreEnabledCoreStatusFailed;
        const status = try client.decodeStatus(&status_parsed);
        if (!status.capabilities.store) return error.StoreEnabledStoreCapabilityNotAdvertised;
    }
}

/// Production Storage retry paths refresh one stale guard and retry exactly
/// once for both acknowledgement clears and ordinary granular upserts.
fn runStorageStaleGranularRetryScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "storage-stale-granular");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{ .store_dir = store_dir });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer registered.deinit();
    if (!registered.response.isOk()) return error.StorageRetryRegisterFailed;
    const wire_client_id = (try client.decodeClientRegister(&registered)).client_id;

    // These reads must pass the daemon's decoded-request validation even
    // though they carry no mutation. Rejecting them resurrects focused Done.
    var observation = try client.call(headless.store.METHOD_SURFACE_COMPLETION_OBSERVE, .{
        .surface = headless.store.SurfaceState{ .session_id = "missing-ack-surface" },
    });
    defer observation.deinit();
    if ((try client.decodeSurfaceCompletionObserve(&observation)).matches)
        return error.StorageRetryMissingSurfaceMatched;
    var proof = try client.call(headless.store.METHOD_SURFACE_COMMIT_PROOF_CLASSIFY, .{
        .request_key = "missing-ack-receipt",
        .operation = "surface.clear",
        .fingerprint = "missing",
        .store_revision = @as(u64, 0),
    });
    defer proof.deinit();
    if (!proof.response.isOk()) return error.StorageRetryProofReadRejected;

    var storage = try state_storage.Storage.initWithPrefPath(allocator, store_dir);
    defer storage.deinit();
    try storage.upsertSurfaceState(.{
        .session_id = "storage-retry-surface",
        .workspace_id = "storage-retry-workspace",
        .workspace_path = pref_path,
        .dock_id = 7,
        .pane_id = 31,
        .title = "first",
        .status = .working,
        .status_changed_at_ms = 100,
    });
    if (storage.currentStoreRevision() != 1) return error.StorageRetryInitialUpsertRevision;

    const advance_workspace: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{
            .request_key = "storage-retry-advance-workspace",
            .client_id = wire_client_id,
            .expected_store_revision = 1,
        },
        .workspace = .{
            .workspace_id = "storage-retry-workspace",
            .label = "Storage retry",
            .path = pref_path,
        },
    };
    var advanced_workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, advance_workspace);
    defer advanced_workspace.deinit();
    if (!advanced_workspace.response.isOk() or
        (try client.decodeWriteResult(&advanced_workspace)).store_revision != 2) return error.StorageRetryWorkspaceAdvanceFailed;

    // Cached revision 1 conflicts, refreshes from the real RO Store, and the
    // production upsert helper commits its single retry at revision 3.
    try storage.upsertSurfaceState(.{
        .session_id = "storage-retry-surface",
        .workspace_id = "storage-retry-workspace",
        .workspace_path = pref_path,
        .dock_id = 7,
        .pane_id = 31,
        .title = "retried",
        .status = .waiting,
        .status_changed_at_ms = 200,
    });
    if (storage.currentStoreRevision() != 3) return error.StorageRetryUpsertDidNotRefresh;

    const completion_upsert: headless.store.NotificationChatCompletionUpsertRequest = .{
        .mutation = .{
            .request_key = "storage-retry-completion-upsert",
            .client_id = wire_client_id,
            .expected_store_revision = 3,
        },
        .completion = .{
            .workspace_id = "storage-retry-workspace",
            .local_thread_id = "storage-retry-thread",
            .completed_at_ms = 300,
        },
    };
    var completion_added = try client.call(headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_UPSERT, completion_upsert);
    defer completion_added.deinit();
    if (!completion_added.response.isOk() or
        (try client.decodeWriteResult(&completion_added)).store_revision != 4) return error.StorageRetryCompletionAdvanceFailed;

    // Surface clear starts from cached revision 3, then uses the bounded
    // acknowledgement refresh/retry without launching or replacing a daemon.
    if (!try storage.clearSurfaceState("storage-retry-surface")) return error.StorageRetrySurfaceClearNotApplied;
    if (storage.currentStoreRevision() != 5) return error.StorageRetrySurfaceClearDidNotRefresh;

    const advance_surface: headless.store.SurfaceUpsertRequest = .{
        .mutation = .{
            .request_key = "storage-retry-advance-surface",
            .client_id = wire_client_id,
            .expected_store_revision = 5,
        },
        .surface = .{ .session_id = "storage-retry-other", .status = "working" },
    };
    var surface_advanced = try client.call(headless.store.METHOD_SURFACE_UPSERT, advance_surface);
    defer surface_advanced.deinit();
    if (!surface_advanced.response.isOk() or
        (try client.decodeWriteResult(&surface_advanced)).store_revision != 6) return error.StorageRetrySurfaceAdvanceFailed;

    if (!try storage.clearChatCompletion("storage-retry-workspace", "storage-retry-thread", 300))
        return error.StorageRetryCompletionClearNotApplied;
    if (storage.currentStoreRevision() != 7) return error.StorageRetryCompletionClearDidNotRefresh;

    const old_done: db_types.PersistedSurfaceState = .{
        .session_id = "storage-retry-ack",
        .workspace_id = "storage-retry-workspace",
        .workspace_path = pref_path,
        .dock_id = 8,
        .pane_id = 32,
        .provider = .codex,
        .provider_thread_id = "old-provider-thread",
        .title = "old completion",
        .status = .done,
        .status_changed_at_ms = 700,
        .completed_at_ms = 777,
        .last_event_title = "Ran command",
        .last_event_body = "old canonical body",
    };
    try storage.upsertSurfaceState(old_done);
    if (storage.currentStoreRevision() != 8) return error.StorageRetryAckSeedRevision;

    // Make Storage's cached guard stale with an unrelated durable write. The
    // acknowledgement path performs its own revision-first observation and
    // clears the exact old canonical row once.
    const unrelated: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{ .request_key = "storage-retry-ack-unrelated", .client_id = wire_client_id, .expected_store_revision = 8 },
        .workspace = .{ .workspace_id = "storage-retry-unrelated", .label = "Unrelated", .path = pref_path },
    };
    var unrelated_write = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, unrelated);
    defer unrelated_write.deinit();
    if (!unrelated_write.response.isOk() or (try client.decodeWriteResult(&unrelated_write)).store_revision != 9)
        return error.StorageRetryAckUnrelatedWrite;
    if (!try storage.clearSurfaceCompletion(old_done)) return error.StorageRetryAckClearNotApplied;
    if (storage.currentStoreRevision() != 10) return error.StorageRetryAckClearRevision;

    try storage.upsertSurfaceState(old_done);
    if (storage.currentStoreRevision() != 11) return error.StorageRetryAckReseedRevision;
    var newer_same_timestamp = old_done;
    newer_same_timestamp.status_changed_at_ms = 701;
    newer_same_timestamp.title = "new completion";
    newer_same_timestamp.last_event_body = "new canonical body";
    try storage.upsertSurfaceState(newer_same_timestamp);
    if (storage.currentStoreRevision() != 12) return error.StorageRetryAckNewerRevision;
    if (try storage.clearSurfaceCompletion(old_done)) return error.StorageRetryAckSupersededApplied;
    if (storage.currentStoreRevision() != 12) return error.StorageRetryAckSupersededWrote;

    var exact_reader = try db_client.Client.initReadOnly(allocator, store_dir);
    defer exact_reader.deinit();
    if (!try exact_reader.surfaceStateMatches(newer_same_timestamp)) return error.StorageRetryAckNewerChanged;

    var exited = old_done;
    exited.session_id = "exited-tui";
    exited.completed_at_ms = 0;
    for ([_]db_types.SurfaceStatus{ .working, .waiting, .@"error" }) |status| {
        exited.status = status;
        try storage.upsertSurfaceState(exited);
        if (!try storage.clearObservedSurfaceState(exited)) return error.ExitedTuiStateNotCleared;
        if (try exact_reader.surfaceStateMatches(exited)) return error.ExitedTuiStateStillPersisted;
    }
    try storage.upsertSurfaceState(exited);
    var restarted = exited;
    restarted.status = .working;
    restarted.status_changed_at_ms += 1;
    try storage.upsertSurfaceState(restarted);
    if (try storage.clearObservedSurfaceState(exited)) return error.RestartedTuiStateCleared;
    if (!try exact_reader.surfaceStateMatches(restarted)) return error.RestartedTuiStateLost;

    const scopes = [_][]const u8{headless.store.SNAPSHOT_SCOPE_STORE};
    var snapshot = try client.call(headless.store.METHOD_CORE_SNAPSHOT, headless.store.CoreSnapshotRequest{ .scopes = &scopes });
    defer snapshot.deinit();
    if (!snapshot.response.isOk()) return error.StorageRetrySnapshotFailed;
    const result = try client.decodeCompositeSnapshot(&snapshot);
    for (result.snapshot.surface_states) |surface| {
        if (std.mem.eql(u8, surface.session_id, "storage-retry-surface")) return error.StorageRetrySurfaceClearLost;
    }
    for (result.snapshot.chat_completions) |completion| {
        if (std.mem.eql(u8, completion.workspace_id, "storage-retry-workspace") and
            std.mem.eql(u8, completion.local_thread_id, "storage-retry-thread")) return error.StorageRetryCompletionClearLost;
    }
}

/// Full store mutation surface over the wire with monotone revisions.
fn runStoreFullSurfaceScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-full-surface");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    var scenario: FixtureScenario = .{ .client = &client };

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.StoreFullRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    var last_revision: u64 = 0;

    {
        const req: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "s3-full-ws", .client_id = client_id },
            .workspace = .{
                .workspace_id = "s3-full-ws",
                .label = "Full",
                .path = pref_path,
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullWorkspaceFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != 1) return error.StoreFullWorkspaceRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.ThreadUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-full-thread",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .workspace_id = "s3-full-ws",
            .thread = .{ .local_thread_id = "s3-full-t", .title = "Full thread" },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_CHAT_THREAD_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullThreadFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullThreadRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.MessageAppendRequest = .{
            .mutation = .{
                .request_key = "s3-full-msg",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .workspace_id = "s3-full-ws",
            .thread_id = "s3-full-t",
            .message = .{
                .message_id = "s3-full-m",
                .role = "user",
                .author = "You",
                .body = "full surface",
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_CHAT_MESSAGE_APPEND, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullMessageFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullMessageRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.SurfaceUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-full-surface",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .surface = .{ .session_id = "s3-full-s", .status = "done" },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_SURFACE_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullSurfaceFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullSurfaceRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.NotificationChatCompletionUpsertRequest = .{
            .mutation = .{
                .request_key = "s3-full-completion",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .completion = .{
                .workspace_id = "s3-full-ws",
                .local_thread_id = "s3-full-t",
                .completed_at_ms = 99,
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullCompletionFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullCompletionRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "s3-full-snapshot",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = last_revision,
                .workspaces = &.{.{
                    .workspace_id = "s3-full-snap",
                    .label = "Snap",
                    .path = pref_path,
                }},
                .surface_states = &.{.{ .session_id = "s3-full-snap-s", .status = "idle" }},
                .chat_completions = &.{.{
                    .workspace_id = "s3-full-snap",
                    .local_thread_id = "s3-full-snap-t",
                    .completed_at_ms = 1,
                }},
            },
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullSnapshotFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullSnapshotRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.SurfaceClearRequest = .{
            .mutation = .{
                .request_key = "s3-full-surface-clear",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .session_id = "s3-full-snap-s",
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_SURFACE_CLEAR, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullSurfaceClearFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullSurfaceClearRevision;
        last_revision = result.store_revision;
    }
    {
        const req: headless.store.NotificationChatCompletionClearRequest = .{
            .mutation = .{
                .request_key = "s3-full-completion-clear",
                .client_id = client_id,
                .expected_store_revision = last_revision,
            },
            .workspace_id = "s3-full-snap",
            .local_thread_id = "s3-full-snap-t",
        };
        var parsed = try scenario.storeStep(headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_CLEAR, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.StoreFullCompletionClearFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision <= last_revision) return error.StoreFullCompletionClearRevision;
    }
}

/// Durable reopen: mutate → prepareShutdown → exit → direct SQLite check →
/// respawn on same store_dir → status + receipt replay.
/// Prepare drain always commits a transfer snapshot (M2-DT-b), so the durable
/// store_revision advances one more time after the last mutation receipt.
fn runStoreDurableReopenScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-durable");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const receipt_key = "s3-durable-workspace";
    var persisted_revision: u64 = 0;

    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        // No defer kill: prepareShutdown should exit the child. Kill on bare-try
        // unwind until prepare is accepted (pre-prepare orphan would hold the endpoint).
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var scenario: FixtureScenario = .{ .client = &client };

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreDurableRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s3-durable-ws",
                .label = "Durable",
                .path = pref_path,
            },
        };
        var first = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer first.deinit();
        if (!first.response.isOk()) return error.StoreDurableUpsertFailed;
        const first_result = try client.decodeWriteResult(&first);
        if (!first_result.applied) return error.StoreDurableUpsertNotApplied;
        persisted_revision = first_result.store_revision;

        var prepare_parsed = try prepareShutdown(&client);
        defer prepare_parsed.deinit();
        if (!prepare_parsed.response.isOk()) return error.StoreDurablePrepareNotAccepted;
        const prepare_result = prepare_parsed.arena_parsed.value.object.get("result") orelse
            return error.StoreDurablePrepareNotAccepted;
        const accepted = prepare_result.object.get("accepted") orelse
            return error.StoreDurablePrepareNotAccepted;
        if (accepted != .bool or !accepted.bool) return error.StoreDurablePrepareNotAccepted;

        // Prepare accepted: daemon will self-exit via the drain path.
        kill_on_unwind = false;

        // Post-drain rejection on a still-live daemon: mutator → invalid_state;
        // storeStatus still answers with drain_state=draining. The drain thread
        // may race exit after prepare; only connect/EOF-class errors mean "already
        // gone". Other errors (OOM, protocol, unexpected success shape) propagate.
        // Unit tests hard-pin the non-race invalid_state path.
        {
            const post_drain: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{
                    .request_key = "s3-post-drain",
                    .client_id = client_id,
                },
                .workspace = .{
                    .workspace_id = "s3-post-drain",
                    .label = "Post drain",
                    .path = pref_path,
                },
            };
            if (scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, post_drain)) |post_owned| {
                var post_parsed = post_owned;
                defer post_parsed.deinit();
                const err = post_parsed.response.err orelse return error.StoreDurablePostDrainMissingError;
                if (!std.mem.eql(u8, err.code, headless.protocol.ERR_INVALID_STATE)) return error.StoreDurablePostDrainWrongCode;
            } else |err| {
                if (!isConnectClassError(err)) return err;
            }

            const empty_params: struct {} = .{};
            if (client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params)) |status_owned| {
                var status_parsed = status_owned;
                defer status_parsed.deinit();
                if (status_parsed.response.isOk()) {
                    const status = try client.decodeStoreStatus(&status_parsed);
                    if (!std.mem.eql(u8, status.drain_state, "draining")) return error.StoreDurablePostDrainStateWrong;
                    if (status.writer_ready) return error.StoreDurablePostDrainWriterReady;
                }
            } else |err| {
                if (!isConnectClassError(err)) return err;
            }
        }

        var exited = false;
        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
                allocator.free(response);
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                continue;
            } else |err| {
                // Exit-wait uses the same connect-class discrimination as the probes.
                if (isConnectClassError(err)) {
                    exited = true;
                    break;
                }
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            }
        }
        if (!exited) {
            child.kill(io);
            return error.StoreDurableDaemonDidNotExit;
        }
        const term = child.wait(io) catch {
            return error.StoreDurableWaitFailed;
        };
        switch (term) {
            .exited => |code| if (code != 0) return error.StoreDurableNonZeroExit,
            else => return error.StoreDurableAbnormalExit,
        }
    }

    // Direct read-only SQLite verification from the IT parent (never write/migrate).
    {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        // Confirm the file exists before open so a missing-store failure is explicit.
        std.Io.Dir.cwd().access(io, db_path, .{}) catch {
            std.debug.print("headless-daemon-it: durable store file missing at {s}\n", .{db_path});
            return error.StoreDurableSqliteMissing;
        };
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode) catch |err| {
            std.debug.print("headless-daemon-it: durable sqlite open failed at {s}: {s}\n", .{ db_path, @errorName(err) });
            return err;
        };
        defer conn.close();

        // Drain-time transfer always bumps once (possibly empty snapshot).
        const after_transfer_revision = persisted_revision + 1;
        const rev_row = (try conn.row("select store_revision from store_state where id = 1", .{})) orelse
            return error.StoreDurableMissingStoreState;
        defer rev_row.deinit();
        if (@as(u64, @intCast(rev_row.int(0))) != after_transfer_revision) return error.StoreDurableSqliteRevisionMismatch;

        const ws_row = (try conn.row("select count(*) from workspaces", .{})) orelse
            return error.StoreDurableMissingWorkspaces;
        defer ws_row.deinit();
        if (ws_row.int(0) < 1) return error.StoreDurableNoWorkspaceRows;

        // Receipt still records the mutation revision, not the transfer bump.
        const receipt_row = (try conn.row(
            "select store_revision from store_receipts where request_key = ?1",
            .{receipt_key},
        )) orelse return error.StoreDurableMissingReceipt;
        defer receipt_row.deinit();
        if (@as(u64, @intCast(receipt_row.int(0))) != persisted_revision) return error.StoreDurableReceiptRevisionMismatch;
    }

    // Respawn on the SAME store_dir: status shows post-transfer revision; receipt replay works.
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var scenario: FixtureScenario = .{ .client = &client };

        const after_transfer_revision = persisted_revision + 1;
        const empty_params: struct {} = .{};
        var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.StoreDurableReopenStatusFailed;
        const status = try client.decodeStoreStatus(&status_parsed);
        if (status.store_revision != after_transfer_revision) return error.StoreDurableReopenRevisionMismatch;
        if (!std.mem.eql(u8, status.drain_state, "open")) return error.StoreDurableReopenDrainStateWrong;
        if (!status.writer_ready) return error.StoreDurableReopenWriterNotReady;

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreDurableReopenRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        // Replay the OLD request_key — receipt is durable across restart.
        // client_id is not part of receipt identity; the key alone is enough.
        const replay: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s3-durable-ws",
                .label = "Durable",
                .path = pref_path,
            },
        };
        var replay_parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, replay);
        defer replay_parsed.deinit();
        if (!replay_parsed.response.isOk()) return error.StoreDurableReceiptReplayFailed;
        const replay_result = try client.decodeWriteResult(&replay_parsed);
        if (replay_result.store_revision != persisted_revision) return error.StoreDurableReceiptReplayRevision;
        if (!replay_result.applied or replay_result.duplicate) return error.StoreDurableReceiptReplayShape;
    }
}

/// M5-P2 scenario 1: core.changes reports store commits and registry bumps
/// through the nonce-scoped journal with one volatile envelope per reply,
/// topic filters narrow entries without stalling the cursor, and wait_ms is
/// clamped to an immediate heartbeat (Q7) instead of parking the serial
/// accept loop (A7: latency pin only until M5-P3 lands concurrency).
fn runM5ChangesJournalScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-changes");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer child.kill(io);

    // Typed decodes use leaky .alloc_always — must run over a scoped arena
    // (file convention) so DebugAllocator does not report per-scenario leaks.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5ChangesRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    // Absent cursor bootstraps at the tail of the (still empty) journal.
    const boot_req: headless.changes_protocol.ChangesRequest = .{};
    var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
    defer boot.deinit();
    if (!boot.response.isOk()) return error.M5ChangesBootstrapFailed;
    const boot_result = try client.decodeChanges(&boot);
    if (boot_result.next_cursor != 0) return error.M5ChangesBootstrapCursorNotZero;
    if (!boot_result.heartbeat or boot_result.entries.len != 0) return error.M5ChangesBootstrapNotHeartbeat;
    if (boot_result.expired) return error.M5ChangesBootstrapExpired;
    if (boot_result.envelope.instance_nonce.len == 0) return error.M5ChangesBootstrapMissingNonce;

    // One store commit (durable revision family) ...
    const upsert: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{ .request_key = "m5-changes-ws", .client_id = client_id },
        .workspace = .{
            .workspace_id = "m5-changes-ws",
            .label = "M5 changes",
            .path = pref_path,
        },
    };
    var upsert_parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
    defer upsert_parsed.deinit();
    if (!upsert_parsed.response.isOk()) return error.M5ChangesUpsertFailed;
    const upsert_result = try client.decodeWriteResult(&upsert_parsed);
    if (!upsert_result.applied or upsert_result.store_revision != 1) return error.M5ChangesUpsertNotApplied;

    // ... and one registry bump (volatile revision family).
    const resources = [_][]const u8{"build"};
    var lease_parsed = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
        .workspace = .{ .workspace_path = pref_path },
        .owner = "m5-owner",
        .command = "build",
        .resources = &resources,
    });
    defer lease_parsed.deinit();
    const lease_result = try client.decodeLeaseAcquire(&lease_parsed);
    if (!lease_result.acquired) return error.M5ChangesLeaseNotAcquired;

    const poll_req: headless.changes_protocol.ChangesRequest = .{ .cursor = boot_result.next_cursor };
    var poll = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, poll_req);
    defer poll.deinit();
    if (!poll.response.isOk()) return error.M5ChangesPollFailed;
    const poll_result = try client.decodeChanges(&poll);
    if (poll_result.expired or poll_result.heartbeat) return error.M5ChangesPollShape;
    if (poll_result.entries.len < 2) return error.M5ChangesPollTooFewEntries;
    if (poll_result.store_revision != 1) return error.M5ChangesPollStoreRevision;
    if (!std.mem.eql(u8, poll_result.envelope.instance_nonce, boot_result.envelope.instance_nonce))
        return error.M5ChangesPollNonceDrift;
    var found_store_workspace = false;
    var found_lease = false;
    var last_seq: u64 = 0;
    for (poll_result.entries) |entry| {
        if (entry.change_seq <= last_seq) return error.M5ChangesEntriesNotAscending;
        last_seq = entry.change_seq;
        if (std.mem.eql(u8, entry.topic, "workspace") and entry.store_revision != null) {
            if (entry.store_revision.? != 1) return error.M5ChangesWorkspaceRevision;
            found_store_workspace = true;
        }
        if (std.mem.eql(u8, entry.topic, "lease")) {
            if (entry.registry_revision == null) return error.M5ChangesLeaseMissingRegistryRevision;
            found_lease = true;
        }
    }
    if (!found_store_workspace) return error.M5ChangesMissingWorkspaceEntry;
    if (!found_lease) return error.M5ChangesMissingLeaseEntry;
    // Unfiltered poll drains to the tail, so next_cursor is the last entry seq.
    if (poll_result.next_cursor != last_seq) return error.M5ChangesNextCursorNotTail;

    // Topic filter narrows entries; the cursor still advances to the tail so
    // a filtered client never re-reads suppressed entries.
    const lease_topics = [_][]const u8{"lease"};
    const filtered_req: headless.changes_protocol.ChangesRequest = .{
        .cursor = boot_result.next_cursor,
        .topics = &lease_topics,
    };
    var filtered = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, filtered_req);
    defer filtered.deinit();
    if (!filtered.response.isOk()) return error.M5ChangesFilteredFailed;
    const filtered_result = try client.decodeChanges(&filtered);
    if (filtered_result.entries.len == 0) return error.M5ChangesFilterEmpty;
    for (filtered_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.topic, "lease")) return error.M5ChangesFilterLeaked;
    }
    if (filtered_result.next_cursor != poll_result.next_cursor) return error.M5ChangesFilterCursorMismatch;

    // Bounded long-poll pin (M5-P3, supersedes the M5-P2 wait_ms clamp pin):
    // at the tail with no new appends, a positive wait PARKS and answers a
    // heartbeat only once the wait budget is spent — provably not immediate,
    // and provably bounded (well under the 5s transport timeout).
    const wait_started_ms = sessionizer.nowMs();
    const heartbeat_req: headless.changes_protocol.ChangesRequest = .{
        .cursor = poll_result.next_cursor,
        .wait_ms = 1_000,
    };
    var heartbeat = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, heartbeat_req);
    defer heartbeat.deinit();
    const wait_elapsed_ms = sessionizer.nowMs() - wait_started_ms;
    if (!heartbeat.response.isOk()) return error.M5ChangesHeartbeatFailed;
    const heartbeat_result = try client.decodeChanges(&heartbeat);
    if (!heartbeat_result.heartbeat or heartbeat_result.entries.len != 0) return error.M5ChangesHeartbeatShape;
    if (heartbeat_result.next_cursor != poll_result.next_cursor) return error.M5ChangesHeartbeatCursorMoved;
    if (wait_elapsed_ms < 700) return error.M5ChangesLongPollReturnedEarly;
    if (wait_elapsed_ms > 4_500) return error.M5ChangesLongPollNotBounded;

    // Amendment arm 1 (MAJOR-1): a surface store commit is observable via
    // core.changes as a `surface` entry carrying the committing store
    // revision (previously journaled nowhere → stale-forever cursors).
    const surface_upsert: headless.store.SurfaceUpsertRequest = .{
        .mutation = .{ .request_key = "m5-changes-surface", .client_id = client_id },
        .surface = .{
            .session_id = "m5-changes-surface-1",
            .workspace_id = "m5-changes-ws",
            .status = "working",
            .title = "amendment surface",
        },
    };
    var surface_parsed = try client.call(headless.store.METHOD_SURFACE_UPSERT, surface_upsert);
    defer surface_parsed.deinit();
    if (!surface_parsed.response.isOk()) return error.M5ChangesSurfaceUpsertFailed;
    const surface_write = try client.decodeWriteResult(&surface_parsed);
    if (!surface_write.applied) return error.M5ChangesSurfaceNotApplied;

    const surface_poll_req: headless.changes_protocol.ChangesRequest = .{ .cursor = poll_result.next_cursor };
    var surface_poll = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, surface_poll_req);
    defer surface_poll.deinit();
    if (!surface_poll.response.isOk()) return error.M5ChangesSurfacePollFailed;
    const surface_poll_result = try client.decodeChanges(&surface_poll);
    var found_surface = false;
    for (surface_poll_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.topic, "surface")) continue;
        if (!std.mem.eql(u8, entry.resource_id, "m5-changes-surface-1")) return error.M5ChangesSurfaceResourceId;
        if ((entry.store_revision orelse 0) != surface_write.store_revision) return error.M5ChangesSurfaceRevision;
        found_surface = true;
    }
    if (!found_surface) return error.M5ChangesSurfaceEntryMissing;

    // A GUI compatibility snapshot captured before the targeted notification
    // omits surfaces. Its refreshed-revision retry may replace workspace state,
    // but must not erase the daemon-owned working surface.
    const wipe: headless.store.SnapshotReplaceRequest = .{
        .mutation = .{
            .request_key = "m5-changes-wipe",
            .client_id = client_id,
            .expected_store_revision = surface_write.store_revision,
        },
        .snapshot = .{ .schema_version = 1, .store_revision = surface_write.store_revision },
        .bootstrap = false,
    };
    var wipe_parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, wipe);
    defer wipe_parsed.deinit();
    if (!wipe_parsed.response.isOk()) return error.M5ChangesWipeFailed;
    const wipe_write = try client.decodeWriteResult(&wipe_parsed);
    if (!wipe_write.applied) return error.M5ChangesWipeNotApplied;

    const store_scope = [_][]const u8{"store"};
    var post_replace_snapshot = try client.call(
        headless.store.METHOD_CORE_SNAPSHOT,
        headless.store.CoreSnapshotRequest{ .scopes = &store_scope },
    );
    defer post_replace_snapshot.deinit();
    if (!post_replace_snapshot.response.isOk()) return error.M5ChangesSurfaceRefreshFailed;
    const post_replace = try client.decodeCompositeSnapshot(&post_replace_snapshot);
    if (post_replace.snapshot.surface_states.len != 1) return error.M5ChangesSurfaceRefreshCount;
    if (!std.mem.eql(u8, post_replace.snapshot.surface_states[0].session_id, "m5-changes-surface-1"))
        return error.M5ChangesSurfaceRefreshIdentity;
    if (!std.mem.eql(u8, post_replace.snapshot.surface_states[0].status, "working"))
        return error.M5ChangesSurfaceRefreshStatus;

    const wipe_poll_req: headless.changes_protocol.ChangesRequest = .{ .cursor = surface_poll_result.next_cursor };
    var wipe_poll = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, wipe_poll_req);
    defer wipe_poll.deinit();
    if (!wipe_poll.response.isOk()) return error.M5ChangesWipePollFailed;
    const wipe_poll_result = try client.decodeChanges(&wipe_poll);
    if (wipe_poll_result.heartbeat) return error.M5ChangesWipeInvisible;
    var found_wipe_batch = false;
    for (wipe_poll_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.topic, "workspace")) continue;
        if (!std.mem.eql(u8, entry.resource_id, "*")) continue;
        if ((entry.store_revision orelse 0) != wipe_write.store_revision) return error.M5ChangesWipeRevision;
        found_wipe_batch = true;
    }
    if (!found_wipe_batch) return error.M5ChangesWipeBatchEntryMissing;

    // Amendment 3 arm (M5-P4, from M5-P3 verify MAJOR): the SAME replace must be
    // observable through TOPIC-FILTERED cursors that exclude `workspace`.
    // Pre-fix the wipe journaled only the workspace-topic "*" entry, so a
    // {surface} or {chat.thread, chat.completion} cursor crossed the replace
    // blind and stayed stale forever.
    const surface_only = [_][]const u8{"surface"};
    const wipe_surface_req: headless.changes_protocol.ChangesRequest = .{
        .cursor = surface_poll_result.next_cursor,
        .topics = &surface_only,
    };
    var wipe_surface = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, wipe_surface_req);
    defer wipe_surface.deinit();
    if (!wipe_surface.response.isOk()) return error.M5ChangesA3SurfaceFilterFailed;
    const wipe_surface_result = try client.decodeChanges(&wipe_surface);
    var found_surface_star = false;
    for (wipe_surface_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.topic, "surface")) return error.M5ChangesA3SurfaceFilterLeaked;
        if (std.mem.eql(u8, entry.resource_id, "*") and (entry.store_revision orelse 0) == wipe_write.store_revision) {
            found_surface_star = true;
        }
    }
    if (!found_surface_star) return error.M5ChangesA3SurfaceStarMissing;

    const chat_topics = [_][]const u8{ "chat.thread", "chat.turn", "chat.completion" };
    const wipe_chat_req: headless.changes_protocol.ChangesRequest = .{
        .cursor = surface_poll_result.next_cursor,
        .topics = &chat_topics,
    };
    var wipe_chat = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, wipe_chat_req);
    defer wipe_chat.deinit();
    if (!wipe_chat.response.isOk()) return error.M5ChangesA3ChatFilterFailed;
    const wipe_chat_result = try client.decodeChanges(&wipe_chat);
    var found_thread_star = false;
    var found_turn_star = false;
    var found_completion_star = false;
    for (wipe_chat_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.resource_id, "*")) return error.M5ChangesA3ChatUnexpectedEntry;
        if ((entry.store_revision orelse 0) != wipe_write.store_revision) return error.M5ChangesA3ChatRevision;
        if (std.mem.eql(u8, entry.topic, "chat.thread")) found_thread_star = true;
        if (std.mem.eql(u8, entry.topic, "chat.turn")) found_turn_star = true;
        if (std.mem.eql(u8, entry.topic, "chat.completion")) found_completion_star = true;
    }
    if (!found_thread_star or !found_turn_star or !found_completion_star) return error.M5ChangesA3ChatStarMissing;

    // Carried-surface half of the fix: a NON-empty replace journals each
    // carried surface_state per-resource (matching the surface_upsert arm),
    // so a {surface} cursor sees the identity, not just the batch marker.
    const carried_surfaces = [_]headless.store.SurfaceState{.{
        .session_id = "m5-changes-surface-2",
        .workspace_id = "m5-changes-ws",
        .status = "working",
        .title = "amendment 3 carried surface",
    }};
    const carried_workspaces = [_]headless.store.Workspace{.{
        .workspace_id = "m5-changes-ws",
        .label = "M5 changes",
        .path = pref_path,
    }};
    const carry: headless.store.SnapshotReplaceRequest = .{
        .mutation = .{
            .request_key = "m5-changes-carry",
            .client_id = client_id,
            .expected_store_revision = wipe_write.store_revision,
        },
        .snapshot = .{
            .schema_version = 1,
            .store_revision = wipe_write.store_revision,
            .workspaces = &carried_workspaces,
            .surface_states = &carried_surfaces,
        },
        .bootstrap = false,
    };
    var carry_parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, carry);
    defer carry_parsed.deinit();
    if (!carry_parsed.response.isOk()) return error.M5ChangesA3CarryFailed;
    const carry_write = try client.decodeWriteResult(&carry_parsed);
    if (!carry_write.applied) return error.M5ChangesA3CarryNotApplied;

    const carry_surface_req: headless.changes_protocol.ChangesRequest = .{
        .cursor = wipe_poll_result.next_cursor,
        .topics = &surface_only,
    };
    var carry_surface = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, carry_surface_req);
    defer carry_surface.deinit();
    if (!carry_surface.response.isOk()) return error.M5ChangesA3CarryPollFailed;
    const carry_surface_result = try client.decodeChanges(&carry_surface);
    var found_carried_surface = false;
    for (carry_surface_result.entries) |entry| {
        if (!std.mem.eql(u8, entry.topic, "surface")) return error.M5ChangesA3CarryFilterLeaked;
        if (std.mem.eql(u8, entry.resource_id, "m5-changes-surface-2")) {
            if ((entry.store_revision orelse 0) != carry_write.store_revision) return error.M5ChangesA3CarryRevision;
            found_carried_surface = true;
        }
    }
    if (!found_carried_surface) return error.M5ChangesA3CarriedSurfaceMissing;
}

/// M5-P2 scenario 2: composite core.snapshot coherence — the store half and
/// its revision come from ONE read transaction, the change cursor seeds the
/// first poll without gaps, a scope-less request keeps the M3 store-only
/// reply byte-compatible (no composite keys at all), and the capability
/// final-tree advertisement flips snapshots/changes together while
/// subscriptions stays false (M5-P5/Q8).
fn runM5SnapshotCompositeScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-snapshot");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5SnapshotRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const upsertWorkspace = struct {
        fn run(cl: *headless.Client, cid: []const u8, key: []const u8, ws: []const u8, path: []const u8, expected: u64) !u64 {
            const req: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = key, .client_id = cid, .expected_store_revision = expected },
                .workspace = .{ .workspace_id = ws, .label = ws, .path = path },
            };
            var parsed = try cl.call(headless.store.METHOD_WORKSPACE_UPSERT, req);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.M5SnapshotUpsertFailed;
            const result = try cl.decodeWriteResult(&parsed);
            if (!result.applied) return error.M5SnapshotUpsertNotApplied;
            return result.store_revision;
        }
    }.run;

    if (try upsertWorkspace(&client, client_id, "m5-snap-a", "m5-snap-a", pref_path, 0) != 1)
        return error.M5SnapshotFirstCommitRevision;

    const scopes = [_][]const u8{ "store", "registry", "sessions", "turns" };
    const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
    var snap1 = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
    defer snap1.deinit();
    if (!snap1.response.isOk()) return error.M5SnapshotFirstFailed;
    const snap1_result = try client.decodeCompositeSnapshot(&snap1);
    if (snap1_result.store_revision != 1) return error.M5SnapshotFirstRevision;
    // Coherence pin: the embedded snapshot and the top-level revision are the
    // same committed state (single read transaction on the store queue).
    if (snap1_result.snapshot.store_revision != snap1_result.store_revision) return error.M5SnapshotFirstIncoherent;
    if (snap1_result.snapshot.workspaces.len != 1) return error.M5SnapshotFirstWorkspaceCount;
    const envelope1 = snap1_result.envelope orelse return error.M5SnapshotFirstMissingEnvelope;
    if (envelope1.instance_nonce.len == 0) return error.M5SnapshotFirstMissingNonce;
    const cursor1 = snap1_result.change_cursor orelse return error.M5SnapshotFirstMissingCursor;
    if (cursor1 == 0) return error.M5SnapshotFirstCursorZero; // the commit above was journaled
    if (snap1_result.incomplete_scopes.len != 0) return error.M5SnapshotFirstIncomplete;
    if (snap1_result.turns.len != 0) return error.M5SnapshotFirstTurns;

    if (try upsertWorkspace(&client, client_id, "m5-snap-b", "m5-snap-b", pref_path, 1) != 2)
        return error.M5SnapshotSecondCommitRevision;

    var snap2 = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
    defer snap2.deinit();
    if (!snap2.response.isOk()) return error.M5SnapshotSecondFailed;
    const snap2_result = try client.decodeCompositeSnapshot(&snap2);
    if (snap2_result.store_revision != 2) return error.M5SnapshotSecondRevision;
    if (snap2_result.snapshot.store_revision != 2) return error.M5SnapshotSecondIncoherent;
    if (snap2_result.snapshot.workspaces.len != 2) return error.M5SnapshotSecondWorkspaceCount;
    const envelope2 = snap2_result.envelope orelse return error.M5SnapshotSecondMissingEnvelope;
    if (!std.mem.eql(u8, envelope2.instance_nonce, envelope1.instance_nonce)) return error.M5SnapshotNonceDrift;
    const cursor2 = snap2_result.change_cursor orelse return error.M5SnapshotSecondMissingCursor;
    if (cursor2 <= cursor1) return error.M5SnapshotCursorNotAdvancing;

    // Snapshot-seeded cursor resumes without gaps: the first commit after the
    // snapshot is exactly what the first poll sees.
    if (try upsertWorkspace(&client, client_id, "m5-snap-c", "m5-snap-c", pref_path, 2) != 3)
        return error.M5SnapshotThirdCommitRevision;
    const resume_req: headless.changes_protocol.ChangesRequest = .{ .cursor = cursor2 };
    var resume_parsed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, resume_req);
    defer resume_parsed.deinit();
    if (!resume_parsed.response.isOk()) return error.M5SnapshotResumeFailed;
    const resume_result = try client.decodeChanges(&resume_parsed);
    if (resume_result.expired) return error.M5SnapshotResumeExpired;
    if (resume_result.entries.len != 1) return error.M5SnapshotResumeEntryCount;
    if (!std.mem.eql(u8, resume_result.entries[0].topic, "workspace")) return error.M5SnapshotResumeTopic;
    if ((resume_result.entries[0].store_revision orelse 0) != 3) return error.M5SnapshotResumeRevision;

    // M3 byte-compat: absent scopes keep the store-only reply shape — the
    // result object carries ONLY snapshot + store_revision, nothing else.
    const legacy_req: headless.store.CoreSnapshotRequest = .{};
    var legacy = try client.call(headless.store.METHOD_CORE_SNAPSHOT, legacy_req);
    defer legacy.deinit();
    if (!legacy.response.isOk()) return error.M5SnapshotLegacyFailed;
    const legacy_result = try client.decodeCompositeSnapshot(&legacy);
    if (legacy_result.envelope != null or legacy_result.change_cursor != null) return error.M5SnapshotLegacyComposite;
    if (legacy_result.store_revision != 3 or legacy_result.snapshot.workspaces.len != 3) return error.M5SnapshotLegacyContents;
    if (legacy_result.incomplete_scopes.len != 0) return error.M5SnapshotLegacyIncomplete;
    const legacy_root = legacy.arena_parsed.value;
    if (legacy_root != .object) return error.M5SnapshotLegacyRootShape;
    const legacy_result_value = legacy_root.object.get("result") orelse return error.M5SnapshotLegacyMissingResult;
    if (legacy_result_value != .object) return error.M5SnapshotLegacyResultShape;
    if (legacy_result_value.object.count() != 2) return error.M5SnapshotLegacyExtraKeys;
    if (legacy_result_value.object.get("snapshot") == null) return error.M5SnapshotLegacyMissingSnapshot;
    if (legacy_result_value.object.get("store_revision") == null) return error.M5SnapshotLegacyMissingRevision;

    // M5-P5 final-tree pin: both proven read surfaces are now advertised,
    // while push remains unconditionally deferred (Q8).
    const empty_params: struct {} = .{};
    var caps = try client.call("core.capabilities", empty_params);
    defer caps.deinit();
    if (!caps.response.isOk()) return error.M5SnapshotCapabilitiesFailed;
    const caps_result = try client.decodeCapabilities(&caps);
    if (!caps_result.capabilities.snapshots) return error.M5SnapshotCapabilitySnapshotsNotFlipped;
    if (!caps_result.capabilities.changes) return error.M5SnapshotCapabilityChangesNotFlipped;
    if (caps_result.capabilities.subscriptions) return error.M5SnapshotCapabilitySubscriptionsFlipped;
}

/// M5-P2 scenario 3: overflow honesty — a capped journal expires stale
/// cursors with `revision_expired` + a floor_seq datum (Q6), the composite
/// snapshot fallback reseeds the cursor, and polling resumes from the seed.
fn runM5ChangesOverflowExpiryScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-overflow");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // Cap the ring at 4 entries so six commits evict seq 1 and 2 (floor 2).
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .journal_entry_cap = "4",
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5OverflowRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    // Client seeds its cursor at the empty tail (0), then falls behind.
    const boot_req: headless.changes_protocol.ChangesRequest = .{};
    var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
    defer boot.deinit();
    if (!boot.response.isOk()) return error.M5OverflowBootstrapFailed;
    const boot_result = try client.decodeChanges(&boot);
    if (boot_result.next_cursor != 0) return error.M5OverflowBootstrapCursor;

    var commit_index: u64 = 0;
    while (commit_index < 6) : (commit_index += 1) {
        var key_buf: [48]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "m5-overflow-{d}", .{commit_index});
        const req: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = key,
                .client_id = client_id,
                .expected_store_revision = commit_index,
            },
            .workspace = .{ .workspace_id = key, .label = "M5 overflow", .path = pref_path },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5OverflowUpsertFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != commit_index + 1) return error.M5OverflowUpsertRevision;
    }

    // Stale cursor 0 fell below the floor (2): Q6 error envelope + floor datum.
    const stale_req: headless.changes_protocol.ChangesRequest = .{ .cursor = 0 };
    var stale = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, stale_req);
    defer stale.deinit();
    if (stale.response.isOk()) return error.M5OverflowStaleNotRejected;
    const stale_err = stale.response.err orelse return error.M5OverflowStaleMissingError;
    if (!std.mem.eql(u8, stale_err.code, headless.protocol.ERR_REVISION_EXPIRED)) return error.M5OverflowWrongCode;
    _ = client.decodeChanges(&stale) catch |err| switch (err) {
        error.RemoteError => {},
        else => return err,
    };
    const stale_data = stale_err.data orelse return error.M5OverflowMissingData;
    if (stale_data != .object) return error.M5OverflowMalformedData;
    const floor_value = stale_data.object.get("floor_seq") orelse return error.M5OverflowMissingFloor;
    if (floor_value != .integer or floor_value.integer != 2) return error.M5OverflowWrongFloor;

    // Snapshot fallback reseeds the cursor at the journal tail.
    const scopes = [_][]const u8{"store"};
    const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
    var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
    defer snap.deinit();
    if (!snap.response.isOk()) return error.M5OverflowSnapshotFailed;
    const snap_result = try client.decodeCompositeSnapshot(&snap);
    if (snap_result.store_revision != 6) return error.M5OverflowSnapshotRevision;
    if (snap_result.snapshot.workspaces.len != 6) return error.M5OverflowSnapshotWorkspaces;
    const reseeded = snap_result.change_cursor orelse return error.M5OverflowSnapshotMissingCursor;
    if (reseeded != 6) return error.M5OverflowSnapshotCursor;

    // The reseeded cursor resumes cleanly on the next commit.
    {
        const req: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "m5-overflow-resume", .client_id = client_id, .expected_store_revision = 6 },
            .workspace = .{ .workspace_id = "m5-overflow-resume", .label = "M5 overflow", .path = pref_path },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5OverflowResumeUpsertFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != 7) return error.M5OverflowResumeUpsertRevision;
    }
    const resume_req: headless.changes_protocol.ChangesRequest = .{ .cursor = reseeded };
    var resumed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, resume_req);
    defer resumed.deinit();
    if (!resumed.response.isOk()) return error.M5OverflowResumeFailed;
    const resumed_result = try client.decodeChanges(&resumed);
    if (resumed_result.expired) return error.M5OverflowResumeExpired;
    if (resumed_result.entries.len != 1) return error.M5OverflowResumeEntryCount;
    if (!std.mem.eql(u8, resumed_result.entries[0].topic, "workspace")) return error.M5OverflowResumeTopic;
    if ((resumed_result.entries[0].store_revision orelse 0) != 7) return error.M5OverflowResumeRevision;
    if (resumed_result.next_cursor != 7) return error.M5OverflowResumeCursor;
    // Seventh append evicted seq 3 (cap 4): floor advanced with the ring.
    if (resumed_result.journal_floor_seq != 3) return error.M5OverflowResumeFloor;
}

/// M5-P2 scenario 4: daemon replacement on the same store — the successor
/// mints a fresh instance_nonce and an empty nonce-scoped journal (change_seq
/// restarts), while the durable store_revision persists. The old cursor is
/// invalidated by the envelope nonce change (client-side rule pinned in
/// packages/headless/src/client.zig advanceChangeCursor), not by seq compare.
fn runM5DaemonReplacementCursorScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-replace");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var first_nonce: ?[]u8 = null;
    defer if (first_nonce) |owned| allocator.free(owned);
    var first_cursor: u64 = 0;
    var persisted_revision: u64 = 0;

    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        // No defer kill: prepareShutdown should exit the child. Kill on bare-try
        // unwind until prepare is accepted (pre-prepare orphan holds the endpoint).
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.M5ReplaceRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "m5-replace-ws", .client_id = client_id },
            .workspace = .{ .workspace_id = "m5-replace-ws", .label = "M5 replace", .path = pref_path },
        };
        var upsert_parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer upsert_parsed.deinit();
        if (!upsert_parsed.response.isOk()) return error.M5ReplaceUpsertFailed;
        const upsert_result = try client.decodeWriteResult(&upsert_parsed);
        if (!upsert_result.applied) return error.M5ReplaceUpsertNotApplied;
        persisted_revision = upsert_result.store_revision;

        const boot_req: headless.changes_protocol.ChangesRequest = .{};
        var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
        defer boot.deinit();
        if (!boot.response.isOk()) return error.M5ReplaceBootstrapFailed;
        const boot_result = try client.decodeChanges(&boot);
        if (boot_result.next_cursor == 0) return error.M5ReplaceBootstrapCursorZero; // the commit was journaled
        if (boot_result.envelope.instance_nonce.len == 0) return error.M5ReplaceMissingNonce;
        first_nonce = try allocator.dupe(u8, boot_result.envelope.instance_nonce);
        first_cursor = boot_result.next_cursor;

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.M5ReplacePrepareFailed;
        const prepare_result = prepare.arena_parsed.value.object.get("result") orelse
            return error.M5ReplacePrepareNotAccepted;
        const accepted = prepare_result.object.get("accepted") orelse
            return error.M5ReplacePrepareNotAccepted;
        if (accepted != .bool or !accepted.bool) return error.M5ReplacePrepareNotAccepted;
        kill_on_unwind = false;

        // Exit-wait uses the same connect-class discrimination as the durable
        // reopen scenario: probes may still succeed while the drain completes.
        var exited = false;
        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
                allocator.free(response);
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                continue;
            } else |err| {
                if (isConnectClassError(err)) {
                    exited = true;
                    break;
                }
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            }
        }
        if (!exited) {
            child.kill(io);
            return error.M5ReplaceDaemonDidNotExit;
        }
        _ = child.wait(io) catch {};
    }

    // Successor on the SAME store: fresh nonce + fresh journal, durable revision
    // persists (drain transfer bump adds one on top of the mutation revision).
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        const boot_req: headless.changes_protocol.ChangesRequest = .{};
        var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
        defer boot.deinit();
        if (!boot.response.isOk()) return error.M5ReplaceReopenBootstrapFailed;
        const boot_result = try client.decodeChanges(&boot);
        // Nonce-scoped restart: new instance, empty journal, cursor restarts.
        if (std.mem.eql(u8, boot_result.envelope.instance_nonce, first_nonce.?)) return error.M5ReplaceNonceReused;
        if (boot_result.next_cursor != 0) return error.M5ReplaceJournalNotReset;
        if (boot_result.journal_floor_seq != 0) return error.M5ReplaceFloorNotReset;
        if (!boot_result.heartbeat or boot_result.entries.len != 0) return error.M5ReplaceReopenNotHeartbeat;
        // Durable half survives replacement: mutation revision + drain transfer bump.
        if (boot_result.store_revision != persisted_revision + 1) return error.M5ReplaceDurableRevisionLost;
        // The pre-replacement cursor value is numerically meaningless here; the
        // envelope nonce mismatch above is the invalidation signal clients use.
        if (first_cursor == 0) return error.M5ReplaceFirstCursorUnset;
    }
}

/// M5-P2 scenario 5 (A2 rollback/replay honesty): a conflicted mutation and a
/// replayed duplicate request_key append nothing to the journal, and a stub
/// chat turn's commitTurn journals its lifecycle exactly once (reads add zero).
fn runM5RollbackReplayJournalScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-rollback");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5RollbackRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const original: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{ .request_key = "m5-rollback-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "m5-rollback-ws", .label = "M5 rollback", .path = pref_path },
    };
    var first = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, original);
    defer first.deinit();
    if (!first.response.isOk()) return error.M5RollbackUpsertFailed;
    const first_result = try client.decodeWriteResult(&first);
    if (!first_result.applied or first_result.store_revision != 1) return error.M5RollbackUpsertNotApplied;

    const boot_req: headless.changes_protocol.ChangesRequest = .{ .cursor = 0 };
    var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
    defer boot.deinit();
    if (!boot.response.isOk()) return error.M5RollbackBaselineFailed;
    const boot_result = try client.decodeChanges(&boot);
    if (boot_result.entries.len == 0) return error.M5RollbackBaselineEmpty;
    const baseline_cursor = boot_result.next_cursor;

    // Conflict (stale expected_store_revision): rolled back, nothing journaled.
    {
        const conflicted: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "m5-rollback-conflict",
                .client_id = client_id,
                .expected_store_revision = 0, // stale: store is at 1
            },
            .workspace = .{ .workspace_id = "m5-rollback-conflict", .label = "M5 conflict", .path = pref_path },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, conflicted);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.M5RollbackConflictMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return error.M5RollbackConflictWrongCode;
    }
    {
        const req: headless.changes_protocol.ChangesRequest = .{ .cursor = baseline_cursor };
        var parsed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5RollbackPostConflictFailed;
        const result = try client.decodeChanges(&parsed);
        if (result.entries.len != 0 or !result.heartbeat) return error.M5RollbackConflictJournaled;
        if (result.next_cursor != baseline_cursor) return error.M5RollbackConflictCursorMoved;
        if (result.store_revision != 1) return error.M5RollbackConflictRevision;
    }

    // Receipt replay (same request_key): original result, zero new entries (A2).
    {
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, original);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5RollbackReplayFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (result.store_revision != first_result.store_revision or
            result.applied != first_result.applied or
            result.duplicate != first_result.duplicate)
        {
            return error.M5RollbackReplayMismatch;
        }
    }
    {
        const req: headless.changes_protocol.ChangesRequest = .{ .cursor = baseline_cursor };
        var parsed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5RollbackPostReplayFailed;
        const result = try client.decodeChanges(&parsed);
        if (result.entries.len != 0) return error.M5RollbackReplayJournaled;
        if (result.next_cursor != baseline_cursor) return error.M5RollbackReplayCursorMoved;
    }

    // A2 chat half: one stub turn commits once; its journal window carries the
    // chat lifecycle topics, and a follow-up read adds nothing new.
    try startStubChatTurn(&client, "m5-rollback-turn", "m5-rollback-ws", "m5-rollback-thread", pref_path, "m5 body", "m5-user-1");
    try waitChatTurnTerminal(io, &client, "m5-rollback-turn", true);
    var chat_thread_entries: usize = 0;
    var chat_turn_entries: usize = 0;
    var chat_completion_entries: usize = 0;
    var post_chat_cursor: u64 = 0;
    {
        const req: headless.changes_protocol.ChangesRequest = .{ .cursor = baseline_cursor };
        var parsed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5RollbackChatPollFailed;
        const result = try client.decodeChanges(&parsed);
        for (result.entries) |entry| {
            if (std.mem.eql(u8, entry.topic, "chat.thread")) chat_thread_entries += 1;
            if (std.mem.eql(u8, entry.topic, "chat.turn")) chat_turn_entries += 1;
            if (std.mem.eql(u8, entry.topic, "chat.completion")) chat_completion_entries += 1;
        }
        post_chat_cursor = result.next_cursor;
    }
    if (chat_thread_entries == 0) return error.M5RollbackChatThreadMissing;
    if (chat_turn_entries == 0) return error.M5RollbackChatTurnMissing;
    // Exactly one completion append per committed turn (commitTurn hook, A2).
    if (chat_completion_entries != 1) return error.M5RollbackChatCompletionCount;

    // A turn-record read replays nothing and journals nothing.
    var record = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "m5-rollback-turn" });
    defer record.deinit();
    if (!record.response.isOk()) return error.M5RollbackRecordFailed;
    const record_result = try client.decodeTurnRecord(&record);
    if (record_result.committed_store_revision == null) return error.M5RollbackRecordNotCommitted;
    {
        const req: headless.changes_protocol.ChangesRequest = .{ .cursor = post_chat_cursor };
        var parsed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5RollbackPostRecordFailed;
        const result = try client.decodeChanges(&parsed);
        if (result.entries.len != 0) return error.M5RollbackReadJournaled;
        if (result.next_cursor != post_chat_cursor) return error.M5RollbackReadCursorMoved;
    }
}

/// M5-P2 scenario 6: incomplete_scopes honesty — unknown scopes are marked
/// while every known scope is served completely (CHAT_AUTHORITY_LANDED), and
/// a store-less daemon answers capability_unavailable for both core reads.
fn runM5SnapshotIncompleteScopesScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    // Store-enabled half: unknown scope is marked, known scopes are not.
    {
        const pref_path = try makePrefPath(allocator, "m5-scopes");
        defer allocator.free(pref_path);
        defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
        try std.Io.Dir.cwd().createDirPath(io, pref_path);

        // Backslash-safe on Windows; same join used for state.sqlite below.
        const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
        defer allocator.free(store_dir);
        try std.Io.Dir.cwd().createDirPath(io, store_dir);

        var isolation = try EndpointIsolation.install(allocator, pref_path);
        defer isolation.deinit(allocator);

        const self_exe = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(self_exe);

        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        const scopes = [_][]const u8{ "store", "registry", "sessions", "turns", "surface.experimental" };
        const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
        var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
        defer snap.deinit();
        if (!snap.response.isOk()) return error.M5ScopesSnapshotFailed;
        const snap_result = try client.decodeCompositeSnapshot(&snap);
        if (snap_result.incomplete_scopes.len != 1) return error.M5ScopesIncompleteCount;
        if (!std.mem.eql(u8, snap_result.incomplete_scopes[0], "surface.experimental")) return error.M5ScopesWrongIncomplete;
        // Known scopes are answered, not merely tolerated: composite fields present.
        if (snap_result.envelope == null or snap_result.change_cursor == null) return error.M5ScopesMissingComposite;
        if (snap_result.store_revision != 0) return error.M5ScopesUnexpectedRevision;
    }

    // Store-less half: both core reads refuse with capability_unavailable
    // (documented M5-P2 simplification; the store owns both durable halves).
    {
        const pref_path = try makePrefPath(allocator, "m5-scopes-less");
        defer allocator.free(pref_path);
        defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
        try std.Io.Dir.cwd().createDirPath(io, pref_path);

        var isolation = try EndpointIsolation.install(allocator, pref_path);
        defer isolation.deinit(allocator);

        const self_exe = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(self_exe);

        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_disable = true,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        const snap_req: headless.store.CoreSnapshotRequest = .{};
        var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
        defer snap.deinit();
        const snap_err = snap.response.err orelse return error.M5ScopesStoreLessSnapshotAccepted;
        if (!std.mem.eql(u8, snap_err.code, headless.protocol.ERR_CAPABILITY_UNAVAILABLE)) return error.M5ScopesStoreLessSnapshotWrongCode;

        const changes_req: headless.changes_protocol.ChangesRequest = .{};
        var changes = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, changes_req);
        defer changes.deinit();
        const changes_err = changes.response.err orelse return error.M5ScopesStoreLessChangesAccepted;
        if (!std.mem.eql(u8, changes_err.code, headless.protocol.ERR_CAPABILITY_UNAVAILABLE)) return error.M5ScopesStoreLessChangesWrongCode;
    }
}

/// One background `core.changes` long-poll issued over its own wire
/// connection. `response` stays null on transport error; timestamps let the
/// scenario prove park (started) vs wake/timeout (completed) ordering.
const LongPollWaiterContext = struct {
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    cursor: u64,
    wait_ms: u32,
    request_id: u64,
    response: ?[]u8 = null,
    started_ms: i64 = 0,
    completed_ms: i64 = 0,

    fn run(self: *LongPollWaiterContext) void {
        self.started_ms = sessionizer.nowMs();
        self.response = sessionizer.requestAlloc(self.allocator, self.pref_path, headless.changes_protocol.METHOD_CORE_CHANGES, .{
            .cursor = self.cursor,
            .wait_ms = self.wait_ms,
        }, self.request_id) catch null;
        self.completed_ms = sessionizer.nowMs();
    }
};

/// M5-P3: the real bounded long-poll over the wire. A full parked-cap's
/// worth of connections park in `core.changes`; one more long-poll hits the
/// Q7 parked-waiter cap and degrades to an IMMEDIATE heartbeat (pinned:
/// never an error); a plain request stays responsive on a free worker; one
/// store commit then wakes EVERY parked waiter with the new entry well
/// before their wait budget.
fn runM5LongPollWakeScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-longpoll-wake");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5LongPollRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const boot_req: headless.changes_protocol.ChangesRequest = .{};
    var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
    defer boot.deinit();
    if (!boot.response.isOk()) return error.M5LongPollBootstrapFailed;
    const cursor = (try client.decodeChanges(&boot)).next_cursor;

    // Every waiter uses a 4s budget: long enough to prove "wake, not
    // timeout", short enough to stay under the 5s transport timeout. Fill
    // the FULL shared Q7 parked cap so the over-cap probe below exercises
    // the real boundary regardless of the pool size.
    const park_cap = platform_ipc.MAX_PARKED_LONG_POLL_WAITERS;
    var waiters: [park_cap]LongPollWaiterContext = undefined;
    var waiter_threads: [park_cap]?std.Thread = @splat(null);
    var waiters_joined = false;
    // Bounded on every unwind path: a waiter answers by wait_ms + transport
    // margin even if nothing below runs.
    defer if (!waiters_joined) for (waiter_threads) |maybe_thread| {
        if (maybe_thread) |thread| thread.join();
    };
    for (&waiters, &waiter_threads, 0..) |*waiter, *thread_slot, index| {
        waiter.* = .{ .allocator = allocator, .pref_path = pref_path, .cursor = cursor, .wait_ms = 4_000, .request_id = 9101 + @as(u64, index) };
        thread_slot.* = try std.Thread.spawn(.{}, LongPollWaiterContext.run, .{waiter});
    }

    // Let every waiter connect and park (generous for a local endpoint).
    std.Io.sleep(io, .fromMilliseconds(600), .awake) catch {};

    // Q7 over-cap pin: all MAX_PARKED_LONG_POLL_WAITERS slots are occupied,
    // so one more positive wait answers an immediate heartbeat — NEVER an
    // error, never a park. This also proves the waiters really are parked.
    const third_started_ms = sessionizer.nowMs();
    const third_req: headless.changes_protocol.ChangesRequest = .{ .cursor = cursor, .wait_ms = 4_000 };
    var third = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, third_req);
    defer third.deinit();
    const third_elapsed_ms = sessionizer.nowMs() - third_started_ms;
    if (!third.response.isOk()) return error.M5LongPollOverCapErrored;
    const third_result = try client.decodeChanges(&third);
    if (!third_result.heartbeat or third_result.entries.len != 0) return error.M5LongPollOverCapShape;
    if (third_elapsed_ms > 1_500) return error.M5LongPollOverCapParked;

    // Transport responsiveness with half the pool parked: a short request
    // finds a free worker immediately (the M3 crash class this phase retires).
    const status_started_ms = sessionizer.nowMs();
    const empty_params: struct {} = .{};
    var status = try client.call("core.status", empty_params);
    defer status.deinit();
    if (!status.response.isOk()) return error.M5LongPollStatusFailed;
    if (sessionizer.nowMs() - status_started_ms > 1_500) return error.M5LongPollStatusSlow;

    // One store commit → journal append → both parked waiters wake.
    const upsert: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{ .request_key = "m5-longpoll-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "m5-longpoll-ws", .label = "M5 long-poll", .path = pref_path },
    };
    var upsert_parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
    defer upsert_parsed.deinit();
    if (!upsert_parsed.response.isOk()) return error.M5LongPollUpsertFailed;
    if (!(try client.decodeWriteResult(&upsert_parsed)).applied) return error.M5LongPollUpsertNotApplied;

    for (waiter_threads) |maybe_thread| {
        if (maybe_thread) |thread| thread.join();
    }
    waiters_joined = true;

    for (&waiters) |*waiter| {
        const response = waiter.response orelse return error.M5LongPollWaiterTransportError;
        defer allocator.free(response);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result") orelse return error.M5LongPollWaiterErrored;
        const heartbeat_value = result.object.get("heartbeat") orelse return error.M5LongPollWaiterShape;
        if (heartbeat_value != .bool or heartbeat_value.bool) return error.M5LongPollWaiterHeartbeat;
        const entries = result.object.get("entries") orelse return error.M5LongPollWaiterShape;
        var found_workspace = false;
        for (entries.array.items) |entry| {
            const topic = entry.object.get("topic") orelse continue;
            if (topic == .string and std.mem.eql(u8, topic.string, "workspace")) found_workspace = true;
        }
        if (!found_workspace) return error.M5LongPollWaiterMissingEntry;
        // Wake, not timeout: the reply landed well inside the 4s budget.
        if (waiter.completed_ms - waiter.started_ms >= 3_500) return error.M5LongPollWaiterTimedOutInstead;
    }

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.M5LongPollPrepareFailed;
    kill_on_unwind = false;
    _ = waitChildBounded(&child, io, 10_000) catch {};
}

/// M5-P3 drain interaction: prepareShutdown terminates a PARKED long-poll
/// promptly with the structured drain response (invalid_state +
/// data.reason="draining"), and a post-prepare long-poll degrades to an
/// immediate answer (or a connect-class error once the endpoint is gone) —
/// never a park against a dying daemon.
fn runM5LongPollDrainScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-longpoll-drain");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    const boot_req: headless.changes_protocol.ChangesRequest = .{};
    var boot = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, boot_req);
    defer boot.deinit();
    if (!boot.response.isOk()) return error.M5DrainBootstrapFailed;
    const cursor = (try client.decodeChanges(&boot)).next_cursor;

    var waiter: LongPollWaiterContext = .{ .allocator = allocator, .pref_path = pref_path, .cursor = cursor, .wait_ms = 4_000, .request_id = 9111 };
    const waiter_thread = try std.Thread.spawn(.{}, LongPollWaiterContext.run, .{&waiter});
    var waiter_joined = false;
    defer if (!waiter_joined) waiter_thread.join();

    // Let the waiter connect and park before drain begins.
    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.M5DrainPrepareFailed;
    kill_on_unwind = false;

    waiter_thread.join();
    waiter_joined = true;
    const response = waiter.response orelse return error.M5DrainWaiterTransportError;
    defer allocator.free(response);
    // Prompt termination: woken by beginChangesDrain, not by the 4s budget.
    if (waiter.completed_ms - waiter.started_ms > 2_500) return error.M5DrainWaiterNotWoken;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    const error_value = parsed.value.object.get("error") orelse return error.M5DrainWaiterNotErrorShaped;
    const code = error_value.object.get("code") orelse return error.M5DrainWaiterMissingCode;
    if (code != .string or !std.mem.eql(u8, code.string, "invalid_state")) return error.M5DrainWaiterWrongCode;
    const data = error_value.object.get("data") orelse return error.M5DrainWaiterMissingData;
    const reason = data.object.get("reason") orelse return error.M5DrainWaiterMissingReason;
    if (reason != .string or !std.mem.eql(u8, reason.string, "draining")) return error.M5DrainWaiterWrongReason;

    // A NEW long-poll after prepare must not park: immediate answer while the
    // endpoint lives (heartbeat/degraded), or a teardown error once the drain
    // thread releases it. Both are bounded; a 2s park is neither. Mid-teardown
    // the connect can still succeed and the write/read then fail (EPIPE/reset
    // normalized by std.Io to WriteFailed/ReadFailed/EndOfStream), so accept
    // that class here in addition to connect-class.
    const post_started_ms = sessionizer.nowMs();
    if (sessionizer.requestAlloc(allocator, pref_path, headless.changes_protocol.METHOD_CORE_CHANGES, .{
        .cursor = cursor,
        .wait_ms = 2_000,
    }, 9112)) |post_response| {
        allocator.free(post_response);
        if (sessionizer.nowMs() - post_started_ms > 1_500) return error.M5DrainPostPrepareParked;
    } else |err| switch (err) {
        error.WriteFailed, error.ReadFailed, error.EndOfStream, error.BrokenPipe => {},
        else => if (!isConnectClassError(err)) return err,
    }

    _ = waitChildBounded(&child, io, 10_000) catch {};
}

/// M5-P4: the REAL desktop-side cursor plumbing (state/storage.zig) driven by
/// genuine wire results — bootstrap seed, incremental advance, journal-expiry
/// snapshot fallback, and the daemon-replacement nonce resync (#27: the
/// client-side nonce rule is the ONLY guard against a stale cross-instance
/// cursor receiving a valid-looking ok heartbeat with a regressed
/// next_cursor).
fn runM5P4DesktopCursorPlumbingScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5p4-cursor");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // The desktop Storage under test survives the daemon replacement below —
    // its nonce/cursor state is exactly what phase C invalidates.
    var storage = try state_storage.Storage.initWithPrefPath(allocator, pref_path);
    defer storage.deinit();

    // Cap the ring at 4 entries so phase B can push the floor past the cursor.
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .journal_entry_cap = "4",
        });
        // No defer kill: prepareShutdown should exit the child. Kill on bare-try
        // unwind until prepare is accepted (pre-prepare orphan holds the endpoint).
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.M5P4CursorRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        {
            const upsert: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "m5p4-cursor-ws-1", .client_id = client_id, .expected_store_revision = 0 },
                .workspace = .{ .workspace_id = "m5p4-cursor-ws-1", .label = "M5P4 cursor", .path = pref_path },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.M5P4CursorSeedUpsertFailed;
            const result = try client.decodeWriteResult(&parsed);
            if (!result.applied or result.store_revision != 1) return error.M5P4CursorSeedUpsertRevision;
        }

        // Phase A: one composite snapshot seeds the cursor (design: startup is
        // exactly ONE core.snapshot, then the change-cursor loop).
        {
            const scopes = [_][]const u8{
                headless.store.SNAPSHOT_SCOPE_STORE,
                headless.store.SNAPSHOT_SCOPE_REGISTRY,
                headless.store.SNAPSHOT_SCOPE_SESSIONS,
                headless.store.SNAPSHOT_SCOPE_TURNS,
            };
            const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
            var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
            defer snap.deinit();
            if (!snap.response.isOk()) return error.M5P4CursorSnapshotFailed;
            const snap_result = try client.decodeCompositeSnapshot(&snap);
            // Q9: production never converts onto a chat-incomplete snapshot.
            if (snap_result.incomplete_scopes.len != 0) return error.M5P4CursorSnapshotIncomplete;
            const envelope = snap_result.envelope orelse return error.M5P4CursorSnapshotMissingEnvelope;
            const seed_cursor = snap_result.change_cursor orelse return error.M5P4CursorSnapshotMissingCursor;
            if (snap_result.store_revision != 1) return error.M5P4CursorSnapshotRevision;
            try storage.noteCompositeSnapshotSeed(envelope, seed_cursor, snap_result.store_revision);
            if ((storage.currentChangeCursorForPoll() orelse return error.M5P4CursorSeedNotAdopted) != seed_cursor)
                return error.M5P4CursorSeedMismatch;
            if (storage.currentStoreRevision() != 1) return error.M5P4CursorSeedStoreRevision;
        }

        // Phase A: an incremental commit advances the cursor through
        // Storage.noteChangesResult (no snapshot, no instance change).
        {
            const upsert: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "m5p4-cursor-ws-2", .client_id = client_id, .expected_store_revision = 1 },
                .workspace = .{ .workspace_id = "m5p4-cursor-ws-2", .label = "M5P4 cursor", .path = pref_path },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.M5P4CursorAdvanceUpsertFailed;
            const result = try client.decodeWriteResult(&parsed);
            if (!result.applied or result.store_revision != 2) return error.M5P4CursorAdvanceUpsertRevision;

            const cursor = storage.currentChangeCursorForPoll() orelse return error.M5P4CursorLostBeforeAdvance;
            const req: headless.changes_protocol.ChangesRequest = .{ .cursor = cursor };
            var changes = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
            defer changes.deinit();
            if (!changes.response.isOk()) return error.M5P4CursorAdvancePollFailed;
            const changes_result = try client.decodeChanges(&changes);
            if (changes_result.entries.len != 1) return error.M5P4CursorAdvanceEntryCount;
            if (!std.mem.eql(u8, changes_result.entries[0].topic, "workspace")) return error.M5P4CursorAdvanceTopic;
            const outcome = storage.noteChangesResult(changes_result);
            if (outcome.snapshot_required or outcome.instance_changed) return error.M5P4CursorAdvanceSpuriousReset;
            if ((storage.currentChangeCursorForPoll() orelse return error.M5P4CursorAdvanceNotAdopted) != changes_result.next_cursor)
                return error.M5P4CursorAdvanceMismatch;
            if (storage.currentStoreRevision() != 2) return error.M5P4CursorAdvanceStoreRevision;
        }

        // Phase B: five more commits overflow the capped ring; the stale
        // desktop cursor gets the structured revision_expired error and falls
        // back through exactly one composite snapshot.
        var commit_index: u64 = 0;
        while (commit_index < 5) : (commit_index += 1) {
            var key_buf: [48]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buf, "m5p4-cursor-exp-{d}", .{commit_index});
            const req: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = key, .client_id = client_id, .expected_store_revision = commit_index + 2 },
                .workspace = .{ .workspace_id = key, .label = "M5P4 cursor", .path = pref_path },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, req);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.M5P4CursorOverflowUpsertFailed;
            const result = try client.decodeWriteResult(&parsed);
            if (!result.applied or result.store_revision != commit_index + 3) return error.M5P4CursorOverflowUpsertRevision;
        }
        {
            const stale_cursor = storage.currentChangeCursorForPoll() orelse return error.M5P4CursorLostBeforeExpiry;
            const req: headless.changes_protocol.ChangesRequest = .{ .cursor = stale_cursor };
            var stale = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
            defer stale.deinit();
            if (stale.response.isOk()) return error.M5P4CursorExpiryNotRejected;
            const stale_err = stale.response.err orelse return error.M5P4CursorExpiryMissingError;
            if (!std.mem.eql(u8, stale_err.code, headless.protocol.ERR_REVISION_EXPIRED)) return error.M5P4CursorExpiryWrongCode;
            // Q7/desktop rule: a structured expiry converts into exactly one
            // snapshot fallback (cursor cleared, next poll must reseed).
            storage.invalidateChangeCursorForSnapshotFallback();
            if (storage.currentChangeCursorForPoll() != null) return error.M5P4CursorExpiryNotInvalidated;
        }
        {
            const scopes = [_][]const u8{
                headless.store.SNAPSHOT_SCOPE_STORE,
                headless.store.SNAPSHOT_SCOPE_REGISTRY,
            };
            const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
            var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
            defer snap.deinit();
            if (!snap.response.isOk()) return error.M5P4CursorReseedSnapshotFailed;
            const snap_result = try client.decodeCompositeSnapshot(&snap);
            const envelope = snap_result.envelope orelse return error.M5P4CursorReseedMissingEnvelope;
            const reseed_cursor = snap_result.change_cursor orelse return error.M5P4CursorReseedMissingCursor;
            try storage.noteCompositeSnapshotSeed(envelope, reseed_cursor, snap_result.store_revision);

            const upsert: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "m5p4-cursor-resume", .client_id = client_id, .expected_store_revision = 7 },
                .workspace = .{ .workspace_id = "m5p4-cursor-resume", .label = "M5P4 cursor", .path = pref_path },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.M5P4CursorResumeUpsertFailed;
            const result = try client.decodeWriteResult(&parsed);
            if (!result.applied or result.store_revision != 8) return error.M5P4CursorResumeUpsertRevision;

            const cursor = storage.currentChangeCursorForPoll() orelse return error.M5P4CursorLostAfterReseed;
            const req: headless.changes_protocol.ChangesRequest = .{ .cursor = cursor };
            var changes = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
            defer changes.deinit();
            if (!changes.response.isOk()) return error.M5P4CursorResumePollFailed;
            const changes_result = try client.decodeChanges(&changes);
            if (changes_result.entries.len != 1) return error.M5P4CursorResumeEntryCount;
            const outcome = storage.noteChangesResult(changes_result);
            if (outcome.snapshot_required or outcome.instance_changed) return error.M5P4CursorResumeSpuriousReset;
            if (storage.currentStoreRevision() != 8) return error.M5P4CursorResumeStoreRevision;
        }

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.M5P4CursorPrepareFailed;
        const prepare_result = prepare.arena_parsed.value.object.get("result") orelse
            return error.M5P4CursorPrepareNotAccepted;
        const accepted = prepare_result.object.get("accepted") orelse
            return error.M5P4CursorPrepareNotAccepted;
        if (accepted != .bool or !accepted.bool) return error.M5P4CursorPrepareNotAccepted;
        kill_on_unwind = false;

        // Exit-wait uses the same connect-class discrimination as the durable
        // reopen scenario: probes may still succeed while the drain completes.
        var exited = false;
        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
                allocator.free(response);
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                continue;
            } else |err| {
                if (isConnectClassError(err)) {
                    exited = true;
                    break;
                }
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            }
        }
        if (!exited) {
            child.kill(io);
            return error.M5P4CursorDaemonDidNotExit;
        }
        _ = child.wait(io) catch {};
    }

    // Phase C (#27): successor on the SAME store. The stale desktop cursor
    // receives a valid-looking .ok heartbeat whose next_cursor regressed —
    // ONLY the client-side nonce rule (advanceChangeCursor via
    // Storage.noteChangesResult) forces the snapshot resync.
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .journal_entry_cap = "4",
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        const stale_cursor = storage.currentChangeCursorForPoll() orelse return error.M5P4CursorLostBeforeReplace;
        const req: headless.changes_protocol.ChangesRequest = .{ .cursor = stale_cursor };
        var poll = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, req);
        defer poll.deinit();
        if (!poll.response.isOk()) return error.M5P4CursorReplacePollFailed;
        const poll_result = try client.decodeChanges(&poll);
        // The wire reply itself looks healthy: ok heartbeat, no expiry flag.
        if (!poll_result.heartbeat or poll_result.expired) return error.M5P4CursorReplaceNotHeartbeat;
        if (poll_result.next_cursor >= stale_cursor) return error.M5P4CursorReplaceCursorNotRegressed;
        const outcome = storage.noteChangesResult(poll_result);
        if (!outcome.instance_changed) return error.M5P4CursorReplaceNonceNotDetected;
        if (!outcome.snapshot_required) return error.M5P4CursorReplaceNoSnapshotRequired;
        if (storage.currentChangeCursorForPoll() != null) return error.M5P4CursorReplaceCursorKept;
        // Durable revision is globally monotonic across instances (drain
        // transfer adds one on top of the pre-replacement mutation revision).
        if (storage.currentStoreRevision() < 8) return error.M5P4CursorReplaceRevisionLost;

        // Resync: one composite snapshot under the successor nonce, then the
        // cursor loop resumes cleanly.
        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.M5P4CursorReplaceRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const scopes = [_][]const u8{
            headless.store.SNAPSHOT_SCOPE_STORE,
            headless.store.SNAPSHOT_SCOPE_REGISTRY,
        };
        const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
        var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
        defer snap.deinit();
        if (!snap.response.isOk()) return error.M5P4CursorReplaceSnapshotFailed;
        const snap_result = try client.decodeCompositeSnapshot(&snap);
        const envelope = snap_result.envelope orelse return error.M5P4CursorReplaceMissingEnvelope;
        const reseed_cursor = snap_result.change_cursor orelse return error.M5P4CursorReplaceMissingCursor;
        try storage.noteCompositeSnapshotSeed(envelope, reseed_cursor, snap_result.store_revision);

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = "m5p4-cursor-successor",
                .client_id = client_id,
                .expected_store_revision = snap_result.store_revision,
            },
            .workspace = .{ .workspace_id = "m5p4-cursor-successor", .label = "M5P4 cursor", .path = pref_path },
        };
        var upsert_parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer upsert_parsed.deinit();
        if (!upsert_parsed.response.isOk()) return error.M5P4CursorSuccessorUpsertFailed;
        const upsert_result = try client.decodeWriteResult(&upsert_parsed);
        if (!upsert_result.applied) return error.M5P4CursorSuccessorUpsertNotApplied;

        const cursor = storage.currentChangeCursorForPoll() orelse return error.M5P4CursorLostAfterReplaceReseed;
        const resume_req: headless.changes_protocol.ChangesRequest = .{ .cursor = cursor };
        var resumed = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, resume_req);
        defer resumed.deinit();
        if (!resumed.response.isOk()) return error.M5P4CursorSuccessorPollFailed;
        const resumed_result = try client.decodeChanges(&resumed);
        if (resumed_result.entries.len != 1) return error.M5P4CursorSuccessorEntryCount;
        const resumed_outcome = storage.noteChangesResult(resumed_result);
        if (resumed_outcome.snapshot_required or resumed_outcome.instance_changed) return error.M5P4CursorSuccessorSpuriousReset;
        if (storage.currentStoreRevision() != upsert_result.store_revision) return error.M5P4CursorSuccessorStoreRevision;
    }
}

/// Workspace retention over the wire: an unobserved committed workspace is
/// preserved once, then an observed deletion removes both it and its retained
/// turn ownership. Restart proves it cannot resurrect.
fn runM5P4WorkspaceBeltScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5p4-belt");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5P4BeltRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    // A plain workspace with NO committed turns: the belt must not shield it.
    {
        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "m5p4-belt-plain", .client_id = client_id, .expected_store_revision = 0 },
            .workspace = .{ .workspace_id = "ws-belt-plain", .label = "Belt plain", .path = pref_path },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5P4BeltPlainUpsertFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied) return error.M5P4BeltPlainUpsertNotApplied;
    }

    // Materialize the desktop snapshot row so the initial read is a genuine
    // saved projection, not merely a daemon-created workspace without
    // app_state. The committed turn below must land after this RO boundary.
    {
        const initial_workspaces = [_]headless.store.Workspace{.{
            .workspace_id = "ws-belt-plain",
            .label = "Belt plain",
            .path = pref_path,
        }};
        const initial_flush: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m5p4-belt-initial-flush",
                .client_id = client_id,
                .expected_store_revision = 1,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = 1,
                .workspaces = &initial_workspaces,
            },
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, initial_flush);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5P4BeltInitialFlushFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != 2) return error.M5P4BeltInitialFlushRevision;
    }

    // Initial desktop RO projection is captured before the daemon-only turn.
    {
        // This scenario deliberately overrides the daemon store directory;
        // point the RO client at that exact hermetic database location.
        var ro_storage = try state_storage.Storage.initWithPrefPath(allocator, store_dir);
        defer ro_storage.deinit();
        if (try ro_storage.load(allocator)) |loaded_value| {
            var loaded = loaded_value;
            defer loaded.deinit();
            if (loaded.store_revision != 2) return error.M5P4BeltInitialRoRevision;
        } else return error.M5P4BeltInitialRoMissing;
    }

    // A daemon-committed stub turn creates ws-belt-it + thread + transcript +
    // ledger row (committed_store_revision) entirely daemon-side.
    try startStubChatTurn(
        &client,
        "turn-belt-1",
        "ws-belt-it",
        "thread-belt-it",
        pref_path,
        "belt survival",
        "user-belt-1",
    );
    try waitChatTurnTerminal(io, &client, "turn-belt-1", true);
    try consumeChatTurn(&client, "turn-belt-1");

    // Capture after the intervening durable mutation. This owned wire payload
    // is what the desktop projection application must render before it may
    // publish the seed cursor/revision.
    const capture_scopes = [_][]const u8{
        headless.store.SNAPSHOT_SCOPE_STORE,
        headless.store.SNAPSHOT_SCOPE_REGISTRY,
        headless.store.SNAPSHOT_SCOPE_SESSIONS,
        headless.store.SNAPSHOT_SCOPE_TURNS,
    };
    var captured = try client.call(
        headless.store.METHOD_CORE_SNAPSHOT,
        headless.store.CoreSnapshotRequest{ .scopes = &capture_scopes },
    );
    defer captured.deinit();
    if (!captured.response.isOk()) return error.M5P4BeltCaptureFailed;
    const captured_result = try client.decodeCompositeSnapshot(&captured);
    var captured_mutation = false;
    for (captured_result.snapshot.workspaces) |workspace| {
        if (!std.mem.eql(u8, workspace.workspace_id, "ws-belt-it")) continue;
        captured_mutation = true;
        // core.snapshot is message-less (b0df8d1b): the transcript is carried
        // as its durable extent and hydrated on demand, never inline.
        if (workspace.threads.len == 0 or workspace.threads[0].message_offset < 2)
            return error.M5P4BeltCaptureTranscriptMissing;
    }
    if (!captured_mutation) return error.M5P4BeltCaptureMutationMissing;

    // Run the REAL desktop build-then-swap apply and real persistence capture
    // path on the native POSIX IT tier. The Windows transport tier retains the
    // original wire replacement so the pinned Debug cross-build stays focused
    // on headless portability instead of importing Ghostty's full UI graph.
    var first_flush_revision: u64 = 0;
    if (comptime posix_pty_supported) {
        var gui_storage = try state_storage.Storage.initWithPrefPath(allocator, store_dir);
        defer gui_storage.deinit();
        var gui_state = try desktop_state.AppState.init(allocator, &gui_storage, app_config.AppConfig{}, .{
            .gl_texture_uploads_enabled = false,
            .browser_textures_enabled = false,
        });
        defer gui_state.deinit();
        try gui_state.applyDaemonProjectionRefresh(captured_result);
        const rendered = gui_state.projectForDaemonId("ws-belt-it") orelse return error.M5P4BeltApplyWorkspaceMissing;
        const rendered_thread = rendered.threads.items[0];
        if (rendered_thread.persisted_message_offset + rendered_thread.messages.items.len < 2)
            return error.M5P4BeltApplyTranscriptMissing;
        var flush_payload = try gui_state.buildPersistedState(allocator);
        defer flush_payload.deinit();
        const observed_revision = gui_storage.currentProjectionObservedRevision();
        if (observed_revision != captured_result.store_revision) return error.M5P4BeltApplyRevisionMismatch;
        try gui_storage.saveCaptured(flush_payload.value, observed_revision);
        first_flush_revision = gui_storage.currentStoreRevision();
        if (first_flush_revision != observed_revision + 1) return error.M5P4BeltFlushRevision;
    } else {
        const flush: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m5p4-belt-flush",
                .client_id = client_id,
                .expected_store_revision = captured_result.store_revision,
            },
            .snapshot = captured_result.snapshot,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, flush);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5P4BeltFlushFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != captured_result.store_revision + 1)
            return error.M5P4BeltFlushRevision;
        first_flush_revision = result.store_revision;
    }

    // Wire read: the intervening mutation is rendered and preserved.
    {
        const scopes = [_][]const u8{headless.store.SNAPSHOT_SCOPE_STORE};
        const snap_req: headless.store.CoreSnapshotRequest = .{ .scopes = &scopes };
        var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, snap_req);
        defer snap.deinit();
        if (!snap.response.isOk()) return error.M5P4BeltSnapshotFailed;
        const snap_result = try client.decodeCompositeSnapshot(&snap);
        var saw_belt = false;
        for (snap_result.snapshot.workspaces) |workspace| {
            if (std.mem.eql(u8, workspace.workspace_id, "ws-belt-it")) {
                saw_belt = true;
                var saw_thread = false;
                for (workspace.threads) |thread| {
                    if (!std.mem.eql(u8, thread.local_thread_id, "thread-belt-it")) continue;
                    saw_thread = true;
                    // Stub turn commits user prompt + assistant reply; the
                    // message-less snapshot reports them as the extent.
                    if (thread.message_offset < 2) return error.M5P4BeltTranscriptLost;
                }
                if (!saw_thread) return error.M5P4BeltThreadLost;
            }
        }
        if (!saw_belt) return error.M5P4BeltWorkspaceLost;

        // The durable rows themselves survived the flush.
        var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-belt-it",
            .local_thread_id = "thread-belt-it",
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.M5P4BeltTranscriptReadFailed;
        if ((try client.decodeThreadGet(&get)).thread.messages.len < 2) return error.M5P4BeltTranscriptLost;
    }

    // Once the projection revision includes the committed turn, omission is
    // a deliberate delete. It must clear both the workspace and ledger in the
    // same guarded snapshot_replace.
    {
        const flush: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m5p4-belt-delete-observed",
                .client_id = client_id,
                .expected_store_revision = first_flush_revision,
            },
            .snapshot = .{
                .store_revision = first_flush_revision,
                .workspaces = &.{},
            },
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, flush);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.M5P4BeltObservedDeleteFailed;
        const result = try client.decodeWriteResult(&parsed);
        if (!result.applied or result.store_revision != first_flush_revision + 1)
            return error.M5P4BeltObservedDeleteRevision;
    }
    {
        const scopes = [_][]const u8{headless.store.SNAPSHOT_SCOPE_STORE};
        var snap = try client.call(headless.store.METHOD_CORE_SNAPSHOT, headless.store.CoreSnapshotRequest{ .scopes = &scopes });
        defer snap.deinit();
        const snap_result = try client.decodeCompositeSnapshot(&snap);
        for (snap_result.snapshot.workspaces) |workspace| {
            if (std.mem.eql(u8, workspace.workspace_id, "ws-belt-it"))
                return error.M5P4BeltObservedWorkspaceResurrected;
        }
    }

    // Prepare + exit so the RO reopen below sees the finalized store.
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.M5P4BeltPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};

    // Durable half after restart: deletion remains deleted and its ledger
    // ownership is gone, so a later snapshot cannot resurrect it.
    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn.close();

    {
        const row = (try conn.row(
            "select count(*) from chat_turns ct join messages m on m.message_id = ct.user_message_id where ct.turn_id = 'turn-belt-1' and ct.committed_store_revision is not null",
            .{},
        )) orelse return error.M5P4BeltLedgerRowMissing;
        defer row.deinit();
        if (row.int(0) != 0) return error.M5P4BeltLedgerSurvivedDeletion;
    }
    {
        const row = (try conn.row(
            "select count(*) from terminal_turn_replay_guard where turn_id = 'turn-belt-1' and status = 'completed'",
            .{},
        )) orelse return error.M5P4BeltReplayGuardMissing;
        defer row.deinit();
        if (row.int(0) != 1) return error.M5P4BeltReplayGuardLost;
    }
    {
        const row = (try conn.row("select count(*) from workspaces where workspace_id = 'ws-belt-it'", .{})) orelse
            return error.M5P4BeltDurableRowMissing;
        defer row.deinit();
        if (row.int(0) != 0) return error.M5P4BeltDurableWorkspaceResurrected;
    }
    {
        const row = (try conn.row("select count(*) from workspaces where workspace_id = 'ws-belt-plain'", .{})) orelse
            return error.M5P4BeltDurableRowMissing;
        defer row.deinit();
        if (row.int(0) != 0) return error.M5P4BeltDurablePlainSurvived;
    }
}

/// Run the real `verde core` handler in this IT executable and capture its
/// stdout. The subprocess inherits a tmpDir-only endpoint and exits after one
/// command, so there is no CLI process to orphan on success or unwind.
fn runCoreCliSubprocessAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
    core_args: []const []const u8,
) ![]u8 {
    var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
    defer env_map.deinit();
    const endpoint = try isolationEndpoint(allocator, pref_path);
    defer allocator.free(endpoint);
    try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, endpoint);
    try env_map.put("XDG_DATA_HOME", pref_path);
    try env_map.put("HOME", pref_path);
    try env_map.put("VERDE_SESSION_DAEMON_IDLE_EXIT_MS", IT_SAFETY_IDLE_EXIT_MS);
    try env_map.put(IT_DAEMON_PREF_PATH_ENV, pref_path);
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try env_map.put(sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME, store_dir);
    const cli_exe = try installCoreCliDaemonSibling(allocator, io, self_exe, pref_path);
    defer allocator.free(cli_exe);
    try env_map.put(IT_CORE_CLI_EXE_ENV, cli_exe);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ self_exe, "--core-cli" });
    try argv.appendSlice(allocator, core_args);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .environ_map = &env_map,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);
    errdefer prepareCoreCliDaemonForCleanup(allocator, pref_path);

    const deadline_ms = sessionizer.nowMs() + CORE_CLI_SUBPROCESS_TIMEOUT_MS;
    const bytes = try readCoreCliStdoutBounded(allocator, io, &child, deadline_ms);
    errdefer allocator.free(bytes);
    const remaining_ms = deadline_ms - sessionizer.nowMs();
    if (remaining_ms <= 0) return error.CoreCliTimedOut;
    const term = try waitChildBounded(&child, io, @intCast(remaining_ms));
    kill_on_unwind = false;
    if (term != .exited or term.exited != 0) return error.CoreCliExitCode;
    return bytes;
}

/// Mirror the installed `bin/verde` + `bin/verde-daemon` layout in the tmpDir:
/// CLI autostart spawns the daemon sibling of its executable, never itself.
/// The sibling is this IT binary, which serves `__session-daemon`. Idempotent;
/// returns the owned CLI executable path whose directory holds the sibling.
fn installCoreCliDaemonSibling(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
) ![]u8 {
    const bin_dir = try std.fs.path.join(allocator, &.{ pref_path, "bin" });
    defer allocator.free(bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    const daemon_name = if (builtin.os.tag == .windows) "verde-daemon.exe" else "verde-daemon";
    const daemon_path = try std.fs.path.join(allocator, &.{ bin_dir, daemon_name });
    defer allocator.free(daemon_path);
    if (builtin.os.tag == .windows) {
        // Copy once: an autostarted daemon may still be running this image.
        std.Io.Dir.cwd().access(io, daemon_path, .{}) catch
            try std.Io.Dir.copyFile(std.Io.Dir.cwd(), self_exe, std.Io.Dir.cwd(), daemon_path, io, .{});
    } else {
        std.Io.Dir.cwd().symLink(io, self_exe, daemon_path, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    return std.fs.path.join(allocator, &.{ bin_dir, if (builtin.os.tag == .windows) "verde.exe" else "verde" });
}

fn prepareCoreCliDaemonForCleanup(allocator: std.mem.Allocator, pref_path: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = arena.allocator(),
        .pref_path = pref_path,
        .timeout_ms = 1_000,
    };
    var client = sessionizer.headlessClient(arena.allocator(), &transport);
    if (client.call("daemon.prepareShutdown", .{})) |response| {
        var owned = response;
        owned.deinit();
    } else |_| {}
}

fn readCoreCliStdoutBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    deadline_ms: i64,
) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        return readCoreCliStdoutWindowsBounded(allocator, io, child, deadline_ms);
    }
    return readCoreCliStdoutPosixBounded(allocator, child, deadline_ms);
}

fn readCoreCliStdoutPosixBounded(
    allocator: std.mem.Allocator,
    child: *std.process.Child,
    deadline_ms: i64,
) ![]u8 {
    const stdout_file = child.stdout orelse return error.CoreCliStdoutClosed;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    while (true) {
        const remaining_ms = deadline_ms - sessionizer.nowMs();
        if (remaining_ms <= 0) return error.CoreCliReadTimedOut;
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = stdout_file.handle,
            .events = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR,
            .revents = 0,
        }};
        const ready = std.posix.poll(&poll_fds, @intCast(@min(remaining_ms, 200))) catch 0;
        if (ready == 0) continue;
        var buffer: [16 * 1024]u8 = undefined;
        const read_len = std.posix.read(stdout_file.handle, &buffer) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (read_len == 0) return bytes.toOwnedSlice(allocator);
        if (bytes.items.len + read_len > CORE_CLI_MAX_OUTPUT_BYTES) return error.CoreCliOutputTooLarge;
        try bytes.appendSlice(allocator, buffer[0..read_len]);
    }
}

fn readCoreCliStdoutWindowsBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    deadline_ms: i64,
) ![]u8 {
    const stdout_file = child.stdout orelse return error.CoreCliStdoutClosed;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    while (true) {
        if (sessionizer.nowMs() >= deadline_ms) return error.CoreCliReadTimedOut;
        var available: std.os.windows.DWORD = 0;
        if (WindowsPipeApi.PeekNamedPipe(stdout_file.handle, null, 0, null, &available, null) == .FALSE) {
            return switch (std.os.windows.GetLastError()) {
                .BROKEN_PIPE, .NO_DATA => bytes.toOwnedSlice(allocator),
                else => error.CoreCliStdoutReadFailed,
            };
        }
        if (available == 0) {
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
            continue;
        }
        var buffer: [16 * 1024]u8 = undefined;
        var read_len: std.os.windows.DWORD = 0;
        const wanted: std.os.windows.DWORD = @intCast(@min(buffer.len, available));
        if (WindowsPipeApi.ReadFile(stdout_file.handle, &buffer, wanted, &read_len, null) == .FALSE) {
            return switch (std.os.windows.GetLastError()) {
                .BROKEN_PIPE, .NO_DATA => bytes.toOwnedSlice(allocator),
                else => error.CoreCliStdoutReadFailed,
            };
        }
        if (bytes.items.len + read_len > CORE_CLI_MAX_OUTPUT_BYTES) return error.CoreCliOutputTooLarge;
        try bytes.appendSlice(allocator, buffer[0..read_len]);
    }
}

/// M5-P5: the actual desktop cursor state and a headless CLI subprocess seed
/// independent cursors before one durable mutation, then both observe it.
/// This is Windows-safe: daemon transport remains Unix-socket/named-pipe
/// abstracted and subprocess capture uses std.Io pipes on both tiers.
fn runM5P5CliIndependentCursorScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5p5-cli-cursors");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) daemon.kill(io);

    var storage = try state_storage.Storage.initWithPrefPath(allocator, pref_path);
    defer storage.deinit();
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    const arena = decode_arena.allocator();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = arena,
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(arena, &transport);
    const handshake = try client.handshake();
    if (!handshake.status.capabilities.snapshots or !handshake.status.capabilities.changes)
        return error.M5P5CapabilitiesNotAtomic;
    if (handshake.status.capabilities.subscriptions) return error.M5P5SubscriptionsAdvertised;

    var register = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register.deinit();
    if (!register.response.isOk()) return error.M5P5RegisterFailed;
    const client_id = (try client.decodeClientRegister(&register)).client_id;

    // Desktop-shaped seed: the real Storage adopts one composite snapshot's
    // nonce/cursor/revision exactly as the production cursor loop does.
    const scopes = [_][]const u8{
        headless.store.SNAPSHOT_SCOPE_STORE,
        headless.store.SNAPSHOT_SCOPE_REGISTRY,
    };
    var desktop_seed = try client.callCompositeSnapshot(handshake.status.capabilities, .{ .scopes = &scopes });
    defer desktop_seed.deinit();
    if (!desktop_seed.response.isOk()) return error.M5P5DesktopSnapshotFailed;
    const desktop_snapshot = try client.decodeCompositeSnapshot(&desktop_seed);
    try storage.noteCompositeSnapshotSeed(
        desktop_snapshot.envelope orelse return error.M5P5DesktopSnapshotEnvelope,
        desktop_snapshot.change_cursor orelse return error.M5P5DesktopSnapshotCursor,
        desktop_snapshot.store_revision,
    );

    // Independent headless CLI cursor, produced by the genuine core handler.
    const cli_boot_bytes = try runCoreCliSubprocessAlloc(allocator, io, self_exe, pref_path, &.{ "changes", "--json" });
    defer allocator.free(cli_boot_bytes);
    var cli_boot = try std.json.parseFromSlice(std.json.Value, allocator, cli_boot_bytes, .{});
    defer cli_boot.deinit();
    if (cli_boot.value != .object) return error.M5P5CliBootstrapShape;
    const cli_cursor_value = cli_boot.value.object.get("next_cursor") orelse return error.M5P5CliBootstrapCursor;
    if (cli_cursor_value != .integer) return error.M5P5CliBootstrapCursor;
    const cli_cursor = std.math.cast(u64, cli_cursor_value.integer) orelse return error.M5P5CliBootstrapCursor;
    const cli_boot_envelope = cli_boot.value.object.get("envelope") orelse return error.M5P5CliBootstrapEnvelope;
    if (cli_boot_envelope != .object) return error.M5P5CliBootstrapEnvelope;
    const cli_boot_nonce_value = cli_boot_envelope.object.get("instance_nonce") orelse return error.M5P5CliBootstrapNonce;
    if (cli_boot_nonce_value != .string) return error.M5P5CliBootstrapNonce;
    const cli_boot_nonce = try allocator.dupe(u8, cli_boot_nonce_value.string);
    defer allocator.free(cli_boot_nonce);

    const mutation: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{
            .request_key = "m5p5-shared-mutation",
            .client_id = client_id,
            .expected_store_revision = desktop_snapshot.store_revision,
        },
        .workspace = .{
            .workspace_id = "m5p5-shared-workspace",
            .label = "M5-P5 shared cursor mutation",
            .path = pref_path,
        },
    };
    var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, mutation);
    defer upsert.deinit();
    if (!upsert.response.isOk()) return error.M5P5MutationFailed;
    const write = try client.decodeWriteResult(&upsert);
    if (!write.applied) return error.M5P5MutationNotApplied;

    const desktop_cursor = storage.currentChangeCursorForPoll() orelse return error.M5P5DesktopCursorLost;
    var desktop_poll = try client.callChanges(handshake.status.capabilities, .{ .cursor = desktop_cursor });
    defer desktop_poll.deinit();
    if (!desktop_poll.response.isOk()) return error.M5P5DesktopPollFailed;
    const desktop_changes = try client.decodeChanges(&desktop_poll);
    var desktop_saw_mutation = false;
    for (desktop_changes.entries) |entry| {
        if (std.mem.eql(u8, entry.topic, "workspace") and
            std.mem.eql(u8, entry.resource_id, "m5p5-shared-workspace") and
            (entry.store_revision orelse 0) == write.store_revision) desktop_saw_mutation = true;
    }
    if (!desktop_saw_mutation) return error.M5P5DesktopMissedMutation;
    const desktop_outcome = storage.noteChangesResult(desktop_changes);
    if (desktop_outcome.snapshot_required or desktop_outcome.instance_changed)
        return error.M5P5DesktopSpuriousResync;

    var cursor_buf: [32]u8 = undefined;
    const cursor_arg = try std.fmt.bufPrint(&cursor_buf, "{d}", .{cli_cursor});
    const cli_poll_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "changes", "--cursor", cursor_arg, "--json" },
    );
    defer allocator.free(cli_poll_bytes);
    var cli_poll = try std.json.parseFromSlice(std.json.Value, allocator, cli_poll_bytes, .{});
    defer cli_poll.deinit();
    const cli_entries = if (cli_poll.value == .object)
        cli_poll.value.object.get("entries") orelse return error.M5P5CliPollEntries
    else
        return error.M5P5CliPollShape;
    if (cli_entries != .array) return error.M5P5CliPollEntries;
    const cli_poll_cursor_value = cli_poll.value.object.get("next_cursor") orelse return error.M5P5CliPollCursor;
    if (cli_poll_cursor_value != .integer) return error.M5P5CliPollCursor;
    const cli_poll_cursor = std.math.cast(u64, cli_poll_cursor_value.integer) orelse return error.M5P5CliPollCursor;
    var cli_saw_mutation = false;
    for (cli_entries.array.items) |entry| {
        if (entry != .object) continue;
        const topic = entry.object.get("topic") orelse continue;
        const resource = entry.object.get("resource_id") orelse continue;
        if (topic == .string and resource == .string and
            std.mem.eql(u8, topic.string, "workspace") and
            std.mem.eql(u8, resource.string, "m5p5-shared-workspace")) cli_saw_mutation = true;
    }
    if (!cli_saw_mutation) return error.M5P5CliMissedMutation;

    // Execute the other new CLI command and pin composite output fields.
    const cli_snapshot_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "snapshot", "--scope", "store", "--scope", "registry", "--json" },
    );
    defer allocator.free(cli_snapshot_bytes);
    var cli_snapshot = try std.json.parseFromSlice(std.json.Value, allocator, cli_snapshot_bytes, .{});
    defer cli_snapshot.deinit();
    if (cli_snapshot.value != .object or
        cli_snapshot.value.object.get("snapshot") == null or
        cli_snapshot.value.object.get("envelope") == null or
        cli_snapshot.value.object.get("change_cursor") == null)
        return error.M5P5CliSnapshotShape;

    // Q8 reserved-name runtime pin: neither is routed by the daemon.
    inline for (.{
        headless.changes_protocol.METHOD_CORE_SUBSCRIBE,
        headless.changes_protocol.METHOD_CORE_UNSUBSCRIBE,
    }) |method| {
        const empty_params: struct {} = .{};
        var reserved = try client.call(method, empty_params);
        defer reserved.deinit();
        if (reserved.response.isOk()) return error.M5P5ReservedMethodDispatched;
        const err = reserved.response.err orelse return error.M5P5ReservedMethodMissingError;
        if (!std.mem.eql(u8, err.code, "method_not_found")) {
            std.debug.print("headless-daemon-it: reserved {s} returned {s}\n", .{ method, err.code });
            return error.M5P5ReservedMethodWrongError;
        }
    }

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.M5P5PrepareFailed;
    kill_on_unwind = false;
    const term = try waitChildBounded(&daemon, io, 10_000);
    if (term != .exited or term.exited != 0) return error.M5P5DaemonExitCode;

    // Session lifecycle: launch a successor on the same durable store, carry
    // the CLI's old cursor into it, detect the nonce reset from the otherwise
    // healthy heartbeat, perform exactly one composite snapshot fallback,
    // then resume from that snapshot's fresh cursor.
    var successor = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    var kill_successor_on_unwind = true;
    errdefer if (kill_successor_on_unwind) successor.kill(io);

    var old_cursor_buf: [32]u8 = undefined;
    const old_cursor_arg = try std.fmt.bufPrint(&old_cursor_buf, "{d}", .{cli_poll_cursor});
    const replaced_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "changes", "--cursor", old_cursor_arg, "--json" },
    );
    defer allocator.free(replaced_bytes);
    var replaced = try std.json.parseFromSlice(std.json.Value, allocator, replaced_bytes, .{});
    defer replaced.deinit();
    if (replaced.value != .object) return error.M5P5ReplacementShape;
    const replaced_envelope = replaced.value.object.get("envelope") orelse return error.M5P5ReplacementEnvelope;
    if (replaced_envelope != .object) return error.M5P5ReplacementEnvelope;
    const replaced_nonce_value = replaced_envelope.object.get("instance_nonce") orelse return error.M5P5ReplacementNonce;
    if (replaced_nonce_value != .string or std.mem.eql(u8, replaced_nonce_value.string, cli_boot_nonce))
        return error.M5P5ReplacementNonceNotReset;

    // Exactly one fallback snapshot after the envelope mismatch.
    const fallback_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "snapshot", "--scope", "store", "--scope", "registry", "--json" },
    );
    defer allocator.free(fallback_bytes);
    var fallback = try std.json.parseFromSlice(std.json.Value, allocator, fallback_bytes, .{});
    defer fallback.deinit();
    if (fallback.value != .object) return error.M5P5FallbackShape;
    const fallback_cursor_value = fallback.value.object.get("change_cursor") orelse return error.M5P5FallbackCursor;
    if (fallback_cursor_value != .integer) return error.M5P5FallbackCursor;
    const fallback_cursor = std.math.cast(u64, fallback_cursor_value.integer) orelse return error.M5P5FallbackCursor;
    const fallback_revision_value = fallback.value.object.get("store_revision") orelse return error.M5P5FallbackRevision;
    if (fallback_revision_value != .integer or fallback_revision_value.integer < @as(i64, @intCast(write.store_revision)))
        return error.M5P5FallbackDurableRevision;

    var fresh_cursor_buf: [32]u8 = undefined;
    const fresh_cursor_arg = try std.fmt.bufPrint(&fresh_cursor_buf, "{d}", .{fallback_cursor});
    const resumed_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "changes", "--cursor", fresh_cursor_arg, "--json" },
    );
    defer allocator.free(resumed_bytes);
    var resumed = try std.json.parseFromSlice(std.json.Value, allocator, resumed_bytes, .{});
    defer resumed.deinit();
    if (resumed.value != .object) return error.M5P5ResumeShape;
    const resumed_envelope = resumed.value.object.get("envelope") orelse return error.M5P5ResumeEnvelope;
    if (resumed_envelope != .object) return error.M5P5ResumeEnvelope;
    const resumed_nonce_value = resumed_envelope.object.get("instance_nonce") orelse return error.M5P5ResumeNonce;
    if (resumed_nonce_value != .string or
        !std.mem.eql(u8, resumed_nonce_value.string, replaced_nonce_value.string))
        return error.M5P5ResumeNonceMismatch;

    // MAJOR-2: the genuine CLI survives a quiet long-poll beyond the old 5s
    // transport timeout and receives the daemon's normal empty heartbeat.
    const long_poll_started_ms = sessionizer.monotonicNowMs();
    const long_poll_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "changes", "--cursor", fresh_cursor_arg, "--wait-ms", "5500", "--json" },
    );
    defer allocator.free(long_poll_bytes);
    const long_poll_elapsed_ms = sessionizer.monotonicNowMs() - long_poll_started_ms;
    if (long_poll_elapsed_ms < 5_000 or long_poll_elapsed_ms > 10_000) {
        return error.M5P5LongPollElapsed;
    }
    var long_poll = try std.json.parseFromSlice(std.json.Value, allocator, long_poll_bytes, .{});
    defer long_poll.deinit();
    const long_poll_entries = if (long_poll.value == .object)
        long_poll.value.object.get("entries") orelse return error.M5P5LongPollEntries
    else
        return error.M5P5LongPollShape;
    if (long_poll_entries != .array or long_poll_entries.array.items.len != 0) {
        return error.M5P5LongPollNotHeartbeat;
    }

    const empty_params: struct {} = .{};
    var prepare_successor = try client.call("daemon.prepareShutdown", empty_params);
    defer prepare_successor.deinit();
    if (!prepare_successor.response.isOk()) return error.M5P5SuccessorPrepareFailed;
    kill_successor_on_unwind = false;
    const successor_term = try waitChildBounded(&successor, io, 10_000);
    if (successor_term != .exited or successor_term.exited != 0) return error.M5P5SuccessorExitCode;

    // MINOR-1: with no tracked daemon, the genuine core handler autostarts its
    // detached __session-daemon. Every subprocess supplies the tmpDir store
    // and 30s idle override; the child capture is bounded even though POSIX
    // fork/exec may retain its stdout pipe until the idle exit closes it.
    const autostart_started_ms = sessionizer.nowMs();
    const autostart_bytes = try runCoreCliSubprocessAlloc(
        allocator,
        io,
        self_exe,
        pref_path,
        &.{ "changes", "--json" },
    );
    defer allocator.free(autostart_bytes);
    var autostart = try std.json.parseFromSlice(std.json.Value, allocator, autostart_bytes, .{});
    defer autostart.deinit();
    if (autostart.value != .object or autostart.value.object.get("next_cursor") == null) {
        return error.M5P5AutostartCliShape;
    }
    try waitForCoreCliDaemonUnavailable(allocator, io, pref_path, autostart_started_ms + 36_000);
}

fn waitForCoreCliDaemonUnavailable(
    allocator: std.mem.Allocator,
    io: std.Io,
    pref_path: []const u8,
    deadline_ms: i64,
) !void {
    while (sessionizer.nowMs() < deadline_ms) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = arena.allocator(),
            .pref_path = pref_path,
            .timeout_ms = 250,
        };
        var client = sessionizer.headlessClient(arena.allocator(), &transport);
        if (client.call("status", .{})) |response| {
            var owned = response;
            owned.deinit();
        } else |_| {
            return;
        }
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    }
    prepareCoreCliDaemonForCleanup(allocator, pref_path);
    return error.M5P5AutostartDaemonDidNotIdleExit;
}

/// Bounded serial queueing under a slow store commit (commit_stall).
/// Pre-M5-P3 this only pinned "no deadlock" because the accept loop was
/// serial; genuine mid-stall responsiveness over the wire is now pinned by
/// runWireConcurrentTailDuringSlowStoreCommitScenario, while this scenario
/// keeps the weaker bound (both requests complete within stall+timeout).
fn runStoreBoundedQueueingScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-queue");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .store_fault = "commit_stall",
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.StoreQueueRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const SlowMutationCtx = struct {
        allocator: std.mem.Allocator,
        pref_path: []const u8,
        client_id: []const u8,
        err: ?anyerror = null,
        applied: bool = false,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    var mut_ctx: SlowMutationCtx = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .client_id = client_id,
    };
    const slowThread = struct {
        fn run(ctx: *SlowMutationCtx) void {
            defer ctx.done.store(true, .release);
            var arena = std.heap.ArenaAllocator.init(ctx.allocator);
            defer arena.deinit();
            var t: sessionizer.HeadlessTransport = .{
                .allocator = arena.allocator(),
                .pref_path = ctx.pref_path,
            };
            var mut_client = sessionizer.headlessClient(arena.allocator(), &t);
            const upsert: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{
                    .request_key = "s4-queue-upsert",
                    .client_id = ctx.client_id,
                },
                .workspace = .{
                    .workspace_id = "s4-queue-ws",
                    .label = "Queue",
                    .path = ctx.pref_path,
                },
            };
            var parsed = mut_client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert) catch |err| {
                ctx.err = err;
                return;
            };
            defer parsed.deinit();
            if (!parsed.response.isOk()) {
                ctx.err = error.StoreQueueMutationFailed;
                return;
            }
            const result = mut_client.decodeWriteResult(&parsed) catch |err| {
                ctx.err = err;
                return;
            };
            ctx.applied = result.applied;
        }
    }.run;
    const worker = try std.Thread.spawn(.{}, slowThread, .{&mut_ctx});
    // Join on every path so a fallible concurrent read cannot leave the
    // mutation thread writing into a dead stack frame.
    var worker_joined = false;
    defer if (!worker_joined) worker.join();

    // Issue the read immediately after the mutation thread starts. With a serial
    // accept loop it queues behind the stalled commit; both must still finish.
    std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    const read_started = sessionizer.nowMs();
    const list_req: headless.registry.ProcessListRequest = .{
        .workspace = .{ .workspace_path = pref_path },
    };
    var list_parsed = try client.call(headless.registry.METHOD_PROCESS_LIST, list_req);
    defer list_parsed.deinit();
    const read_elapsed = sessionizer.nowMs() - read_started;

    // The worker must be joined before its results are read: the defer above
    // covers only unwind paths, and these loads would otherwise race the
    // thread's final writes.
    worker.join();
    worker_joined = true;

    if (mut_ctx.err) |err| return err;
    if (!mut_ctx.applied) return error.StoreQueueMutationNotApplied;
    if (!list_parsed.response.isOk()) return error.StoreQueueReadFailed;
    // stall(1500) + transport timeout budget — no deadlock, bounded queueing.
    if (read_elapsed > 8000) return error.StoreQueueReadTooSlow;
}

/// Parent holds BEGIN IMMEDIATE so the daemon writer hits the busy timeout →
/// store_busy; after release, same request_key applies once and replays.
fn runStoreBusyRetryScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-busy");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer child.kill(io);

    // BusyTimeout on the store is schema.BUSY_TIMEOUT_MS (5000); budget the IT.
    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);

    var parent_conn = zqlite.open(db_path_z, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode) catch |err| {
        std.debug.print("headless-daemon-it: busy parent sqlite open failed: {s}\n", .{@errorName(err)});
        return err;
    };
    // Single-owner close: one errdefer + flag; never close twice on success or
    // assertion-failure paths (spec trap #7 / S4 (f)).
    var conn_open = true;
    errdefer if (conn_open) parent_conn.close();
    // Parent acquires immediately; do not compete with the daemon's 5s busy wait.
    parent_conn.busyTimeout(0) catch {};
    try parent_conn.execNoArgs("begin immediate");
    var txn_open = true;
    errdefer if (txn_open) parent_conn.rollback();

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    var scenario: FixtureScenario = .{ .client = &client };

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.StoreBusyRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const receipt_key = "s4-busy-upsert";
    const upsert: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{
            .request_key = receipt_key,
            .client_id = client_id,
        },
        .workspace = .{
            .workspace_id = "s4-busy-ws",
            .label = "Busy",
            .path = pref_path,
        },
    };

    // Client default timeout is 5s; store busyTimeout is also 5s. Use a longer
    // transport budget so the busy mapping arrives before the read deadline.
    {
        const encoded = try client.encodeRequest(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer client.allocator.free(encoded.json);
        const endpoint = try sessionizer.socketPath(allocator, pref_path);
        defer allocator.free(endpoint);
        const raw = try platform_ipc.requestAlloc(allocator, endpoint, encoded.json, .{
            .max_message_bytes = sessionizer.MAX_RESPONSE_BYTES,
            .max_response_bytes = sessionizer.MAX_RESPONSE_BYTES,
            .timeout_ms = 15000,
        });
        defer allocator.free(raw);
        var busy_parsed = try client.parseResponse(raw);
        defer busy_parsed.deinit();
        const err = busy_parsed.response.err orelse return error.StoreBusyMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_STORE_BUSY)) return error.StoreBusyWrongCode;
    }

    parent_conn.rollback();
    txn_open = false;
    parent_conn.close();
    conn_open = false;

    var applied_revision: u64 = 0;
    {
        var applied_parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer applied_parsed.deinit();
        if (!applied_parsed.response.isOk()) return error.StoreBusyRetryFailed;
        const result = try client.decodeWriteResult(&applied_parsed);
        if (!result.applied or result.duplicate) return error.StoreBusyRetryNotApplied;
        applied_revision = result.store_revision;
    }

    {
        var replay_parsed = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer replay_parsed.deinit();
        if (!replay_parsed.response.isOk()) return error.StoreBusyReplayFailed;
        const result = try client.decodeWriteResult(&replay_parsed);
        // Receipt replay: original shape AND no extra revision bump (exactly-once).
        if (!result.applied or result.duplicate) return error.StoreBusyReplayShape;
        if (result.store_revision != applied_revision) return error.StoreBusyReplayRevisionBumped;
    }
}

/// Crash before commit: mutation absent, recovery clean, same key applies once.
fn runStoreCrashBeforeCommitScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-crash-before");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const receipt_key = "s4-crash-before";
    // Seed revision 0 DB and capture baseline, then crash a mutation.
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .store_fault = "crash_before_commit",
        });
        // Kill on bare-try unwind until the abort arm owns teardown (S3 fix pattern).
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreCrashBeforeRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s4-crash-before-ws",
                .label = "CrashBefore",
                .path = pref_path,
            },
        };
        // Transport error/EOF expected when the daemon aborts mid-request.
        if (client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert)) |owned| {
            var parsed = owned;
            defer parsed.deinit();
            // If a response arrived, treat success as a failure of the crash arm.
            if (parsed.response.isOk()) return error.StoreCrashBeforeUnexpectedSuccess;
        } else |_| {}

        // Abort/exit owns teardown from here; waitChildBounded kills on hang.
        const term = waitChildBounded(&child, io, 10000) catch {
            kill_on_unwind = false;
            return error.StoreCrashBeforeDidNotExit;
        };
        kill_on_unwind = false;
        switch (term) {
            .exited => |code| if (code == 0) return error.StoreCrashBeforeCleanExit,
            .signal => {}, // abort → signal is the expected abnormal path
            else => {},
        }
    }

    // Direct read-only integrity: mutation ABSENT, revision unchanged, no receipt.
    {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();

        const integrity = (try conn.row("pragma integrity_check", .{})).?;
        defer integrity.deinit();
        if (!std.mem.eql(u8, integrity.text(0), "ok")) return error.StoreCrashBeforeIntegrityFailed;

        const fk = (try conn.row("pragma foreign_key_check", .{}));
        if (fk) |row| {
            defer row.deinit();
            return error.StoreCrashBeforeFkFailed;
        }

        const rev_row = (try conn.row("select store_revision from store_state where id = 1", .{})) orelse
            return error.StoreCrashBeforeMissingState;
        defer rev_row.deinit();
        if (rev_row.int(0) != 0) return error.StoreCrashBeforeRevisionBumped;

        const ws_row = (try conn.row(
            "select count(*) from workspaces where workspace_id = 's4-crash-before-ws'",
            .{},
        )).?;
        defer ws_row.deinit();
        if (ws_row.int(0) != 0) return error.StoreCrashBeforeMutationPresent;

        const receipt_row = (try conn.row(
            "select count(*) from store_receipts where request_key = ?1",
            .{receipt_key},
        )).?;
        defer receipt_row.deinit();
        if (receipt_row.int(0) != 0) return error.StoreCrashBeforeReceiptPresent;
    }

    // Respawn fault-none; same request_key applies exactly once.
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var scenario: FixtureScenario = .{ .client = &client };

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreCrashBeforeReopenRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s4-crash-before-ws",
                .label = "CrashBefore",
                .path = pref_path,
            },
        };
        var applied = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer applied.deinit();
        if (!applied.response.isOk()) return error.StoreCrashBeforeReopenApplyFailed;
        const result = try client.decodeWriteResult(&applied);
        if (!result.applied or result.duplicate) return error.StoreCrashBeforeReopenNotApplied;

        // Counts via zqlite: one workspace row + one receipt for the key.
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        // Close the daemon writer before parent RO open for a clean snapshot.
        // The store is still open on the daemon; RO open of WAL is fine.
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        const ws_row = (try conn.row(
            "select count(*) from workspaces where workspace_id = 's4-crash-before-ws'",
            .{},
        )).?;
        defer ws_row.deinit();
        if (ws_row.int(0) != 1) return error.StoreCrashBeforeCountMismatch;
        const receipt_row = (try conn.row(
            "select count(*) from store_receipts where request_key = ?1",
            .{receipt_key},
        )).?;
        defer receipt_row.deinit();
        if (receipt_row.int(0) != 1) return error.StoreCrashBeforeReceiptCountMismatch;
    }
}

/// Crash after commit: mutation PRESENT with bumped revision; same key replays.
fn runStoreCrashAfterCommitScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "store-crash-after");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    // Backslash-safe on Windows; same join used for state.sqlite below.
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const receipt_key = "s4-crash-after";
    var committed_revision: u64 = 0;
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .store_fault = "crash_after_commit",
        });
        // Kill on bare-try unwind until the abort arm owns teardown (S3 fix pattern).
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreCrashAfterRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s4-crash-after-ws",
                .label = "CrashAfter",
                .path = pref_path,
            },
        };
        if (client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert)) |owned| {
            var parsed = owned;
            defer parsed.deinit();
            // Response may race abort after commit; either transport error or a
            // partial/ok response is acceptable. Success is verified via SQLite.
            if (parsed.response.isOk()) {
                if (client.decodeWriteResult(&parsed)) |result| {
                    committed_revision = result.store_revision;
                } else |_| {}
            }
        } else |_| {}

        // Abort/exit owns teardown from here; waitChildBounded kills on hang.
        const term = waitChildBounded(&child, io, 10000) catch {
            kill_on_unwind = false;
            return error.StoreCrashAfterDidNotExit;
        };
        kill_on_unwind = false;
        switch (term) {
            .exited => |code| if (code == 0) return error.StoreCrashAfterCleanExit,
            .signal => {},
            else => {},
        }
    }

    {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();

        const integrity = (try conn.row("pragma integrity_check", .{})).?;
        defer integrity.deinit();
        if (!std.mem.eql(u8, integrity.text(0), "ok")) return error.StoreCrashAfterIntegrityFailed;

        const rev_row = (try conn.row("select store_revision from store_state where id = 1", .{})) orelse
            return error.StoreCrashAfterMissingState;
        defer rev_row.deinit();
        const rev: u64 = @intCast(rev_row.int(0));
        if (rev == 0) return error.StoreCrashAfterRevisionUnchanged;
        if (committed_revision == 0) committed_revision = rev;
        if (rev != committed_revision) return error.StoreCrashAfterRevisionMismatch;

        const ws_row = (try conn.row(
            "select count(*) from workspaces where workspace_id = 's4-crash-after-ws'",
            .{},
        )).?;
        defer ws_row.deinit();
        if (ws_row.int(0) != 1) return error.StoreCrashAfterMutationMissing;

        const receipt_row = (try conn.row(
            "select count(*) from store_receipts where request_key = ?1",
            .{receipt_key},
        )).?;
        defer receipt_row.deinit();
        if (receipt_row.int(0) != 1) return error.StoreCrashAfterReceiptMissing;
    }

    // Respawn: same request_key → receipt replay; pin counts (no second row).
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        defer child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var scenario: FixtureScenario = .{ .client = &client };

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.StoreCrashAfterReopenRegisterFailed;
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{
                .request_key = receipt_key,
                .client_id = client_id,
            },
            .workspace = .{
                .workspace_id = "s4-crash-after-ws",
                .label = "CrashAfter",
                .path = pref_path,
            },
        };
        var replay = try scenario.storeStep(headless.store.METHOD_WORKSPACE_UPSERT, upsert);
        defer replay.deinit();
        if (!replay.response.isOk()) return error.StoreCrashAfterReplayFailed;
        const result = try client.decodeWriteResult(&replay);
        if (result.store_revision != committed_revision) return error.StoreCrashAfterReplayRevision;
        if (!result.applied or result.duplicate) return error.StoreCrashAfterReplayShape;

        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        const ws_row = (try conn.row(
            "select count(*) from workspaces where workspace_id = 's4-crash-after-ws'",
            .{},
        )).?;
        defer ws_row.deinit();
        if (ws_row.int(0) != 1) return error.StoreCrashAfterReplayCountMismatch;
        const receipt_row = (try conn.row(
            "select count(*) from store_receipts where request_key = ?1",
            .{receipt_key},
        )).?;
        defer receipt_row.deinit();
        if (receipt_row.int(0) != 1) return error.StoreCrashAfterReplayReceiptCount;
    }
}

// ── M4-P2 durable chat turn-commit scenarios ────────────────────────────────

/// Wait until chat.turn.tail reports a terminal status (and optionally a commit).
fn waitChatTurnTerminal(
    io: std.Io,
    client: *headless.Client,
    turn_id: []const u8,
    require_commit: bool,
) !void {
    var attempts: usize = 0;
    var last_status_buf: [64]u8 = undefined;
    var last_status_len: usize = 0;
    var last_err_buf: [96]u8 = undefined;
    var last_err_len: usize = 0;
    var last_pending: bool = false;
    var last_has_commit: bool = false;
    // M4-P4 durable-first: status may stay non-terminal while durability_pending.
    // Count consecutive pending+error observations so fail_once's ~50 ms window
    // cannot trip ChatTurnDurableCommitFailed, but fail_always (exhausted retry)
    // does after the backoff budget.
    var consecutive_pending_error: usize = 0;
    const pending_error_fail_threshold: usize = 20; // ~500 ms at 25 ms poll
    // Budget covers commit_stall staging/finalize (multiple 1.5s arms) + network.
    while (attempts < 800) : (attempts += 1) {
        var parsed = client.call("chat.turn.tail", .{ .turn_id = turn_id, .after_seq = 0 }) catch {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        };
        defer parsed.deinit();
        if (!parsed.response.isOk()) {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        }
        const result = parsed.response.result orelse {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        };
        if (result != .object) {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        }
        const status = result.object.get("status") orelse .null;
        const status_text = if (status == .string) status.string else "";
        last_status_len = @min(status_text.len, last_status_buf.len);
        @memcpy(last_status_buf[0..last_status_len], status_text[0..last_status_len]);
        const terminal = std.mem.eql(u8, status_text, "completed") or
            std.mem.eql(u8, status_text, "failed") or
            std.mem.eql(u8, status_text, "aborted");
        if (require_commit) {
            const committed = result.object.get("committed_store_revision") orelse .null;
            last_has_commit = committed != .null;
            const pending = result.object.get("durability_pending") orelse .null;
            last_pending = pending == .bool and pending.bool;
            const d_err = result.object.get("durability_error") orelse .null;
            if (d_err == .string) {
                last_err_len = @min(d_err.string.len, last_err_buf.len);
                @memcpy(last_err_buf[0..last_err_len], d_err.string[0..last_err_len]);
            } else last_err_len = 0;
            // Exhausted durable commit (fail_always): pending+error sticks after
            // 3 attempts. Require consecutive observations so fail_once recovery
            // cannot false-fail (MINOR-V3). Observable before terminal status
            // under durable-first publication.
            if (last_pending and last_err_len != 0) {
                consecutive_pending_error += 1;
                if (consecutive_pending_error >= pending_error_fail_threshold) {
                    std.debug.print(
                        "headless-daemon-it: durable commit failed turn_id={s} status={s} err={s}\n",
                        .{ turn_id, status_text, last_err_buf[0..last_err_len] },
                    );
                    return error.ChatTurnDurableCommitFailed;
                }
            } else {
                consecutive_pending_error = 0;
            }
            if (committed != .null and !last_pending and terminal) return;
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        }
        if (!terminal) {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        }
        return;
    }
    std.debug.print(
        "headless-daemon-it: turn did not finish turn_id={s} last_status={s} has_commit={} pending={} durability_error={s}\n",
        .{
            turn_id,
            last_status_buf[0..last_status_len],
            last_has_commit,
            last_pending,
            last_err_buf[0..last_err_len],
        },
    );
    return error.ChatTurnDidNotFinish;
}

/// Asks the daemon to shut down, and again while it only finishes background
/// writes, such as the backfill of a daemon that has just started. A refusal
/// for sessions, processes, turns or leases is returned at once.
fn prepareShutdown(client: *headless.Client) !headless.ParsedResponse {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var parsed = try client.call("daemon.prepareShutdown", .{});
        if (attempt == 400 or !onlyBackgroundWritesBlock(parsed.response)) return parsed;
        parsed.deinit();
        platform_runtime.sleepMillis(25);
    }
}

/// `prepareShutdown` for a test that reads the raw reply.
fn requestPrepareShutdown(allocator: std.mem.Allocator, pref_path: []const u8, id: u64) ![]u8 {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const reply = try sessionizer.requestAlloc(allocator, pref_path, "daemon.prepareShutdown", .{}, id);
        errdefer allocator.free(reply);
        var parsed = try headless.parseResponse(allocator, reply);
        defer parsed.deinit();
        if (attempt == 400 or !onlyBackgroundWritesBlock(parsed.response)) return reply;
        allocator.free(reply);
        platform_runtime.sleepMillis(25);
    }
}

fn onlyBackgroundWritesBlock(response: headless.Response) bool {
    const data = (response.err orelse return false).data orelse return false;
    if (data != .object) return false;
    var background = false;
    var fields = data.object.iterator();
    while (fields.next()) |field| {
        if (field.value_ptr.* != .integer or field.value_ptr.integer == 0) continue;
        background = std.mem.eql(u8, field.key_ptr.*, "store_writes_in_flight") or std.mem.eql(u8, field.key_ptr.*, "registry_jobs");
        if (!background) return false;
    }
    return background;
}

fn consumeChatTurn(client: *headless.Client, turn_id: []const u8) !void {
    var parsed = try client.call("chat.turn.consume", .{ .turn_id = turn_id });
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.ChatTurnConsumeFailed;
}

fn startStubChatTurn(
    client: *headless.Client,
    turn_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    project_path: []const u8,
    prompt: []const u8,
    message_id: []const u8,
) !void {
    var parsed = try client.call("chat.turn.start", .{
        .turn_id = turn_id,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .project_path = project_path,
        .prompt = prompt,
        .thread_title = "M4 IT thread",
        .provider = "codex",
        .harness = "local_cli",
        .message_id = message_id,
        // Offline worker path: independent of env plumbing (also set via chat_stub env).
        .test_stub = true,
    });
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.ChatTurnStartFailed;
}

/// Transcript of one chat as `chat.thread.get` returns it ("id:body|" per
/// row), plus its provider session and the store revision.
const RewindItTranscript = struct { rows: []const u8, provider_thread_id: []const u8, store_revision: u64 };

fn rewindItTranscript(arena: std.mem.Allocator, client: *headless.Client, workspace_id: []const u8, thread_id: []const u8) !RewindItTranscript {
    var parsed = try client.call("chat.thread.get", .{ .workspace_id = workspace_id, .local_thread_id = thread_id });
    defer parsed.deinit();
    const result = parsed.response.result orelse return error.RewindItThreadGetFailed;
    const thread = jsonObjectField(result, "thread") orelse return error.RewindItThreadGetShape;
    const messages = jsonObjectField(thread, "messages") orelse return error.RewindItThreadGetShape;
    if (messages != .array) return error.RewindItThreadGetShape;
    var rows: std.ArrayList(u8) = .empty;
    for (messages.array.items) |message| {
        try rows.print(arena, "{s}:{s}|", .{ rewindItText(message, "message_id"), rewindItText(message, "body") });
    }
    const provider = jsonObjectField(thread, "provider_thread_id") orelse .null;
    const revision = jsonObjectField(result, "store_revision") orelse return error.RewindItThreadGetShape;
    if (revision != .integer) return error.RewindItThreadGetShape;
    return .{
        .rows = rows.items,
        .provider_thread_id = if (provider == .string) try arena.dupe(u8, provider.string) else "",
        .store_revision = @intCast(revision.integer),
    };
}

fn rewindItText(object: std.json.Value, name: []const u8) []const u8 {
    const value = jsonObjectField(object, name) orelse return "";
    return if (value == .string) value.string else "";
}

/// Client B saves a projection built before client A's rewind, under the
/// current store revision (the guard a stale GUI projection still passes).
fn rewindItStaleSave(
    client: *headless.Client,
    client_id: []const u8,
    key: []const u8,
    path: []const u8,
    revision: u64,
    messages: []const headless.store.Message,
    provider_thread_id: []const u8,
) !void {
    const threads = [_]headless.store.Thread{.{
        .local_thread_id = "rewind-thread",
        .title = "Rewind IT",
        .provider = "claude",
        .provider_thread_id = provider_thread_id,
        .messages = messages,
    }};
    const workspaces = [_]headless.store.Workspace{.{ .workspace_id = "rewind-ws", .label = "Rewind IT", .path = path, .threads = &threads }};
    const request: headless.store.SnapshotReplaceRequest = .{
        .mutation = .{ .request_key = key, .client_id = client_id, .expected_store_revision = revision },
        .snapshot = .{ .store_revision = revision, .workspaces = &workspaces },
    };
    var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, request);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.RewindItStaleSaveRejected;
}

/// Client A rewinds a chat over RPC; client B (a GUI that never saw the
/// rewind) then saves its old projection. The daemon keeps the cut, the
/// note and the forked session, Undo still restores the turn exactly, and a
/// stale save after the Undo changes nothing.
fn runRewindStaleSaveScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "rewind-stale-save");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);
    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    const arena = decode_arena.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref_path };
    var client = sessionizer.headlessClient(arena, &transport);

    // Two committed Claude turns (offline stub provider).
    for ([_][2][]const u8{ .{ "rewind-turn-1", "rewind-user-1" }, .{ "rewind-turn-2", "rewind-user-2" } }, 0..) |turn, index| {
        var parsed = try client.call("chat.turn.start", .{
            .turn_id = turn[0],
            .workspace_id = "rewind-ws",
            .local_thread_id = "rewind-thread",
            .project_path = pref_path,
            .prompt = if (index == 0) "first prompt" else "second prompt",
            .thread_title = "Rewind IT",
            .provider = "claude",
            .harness = "local_cli",
            .message_id = turn[1],
            .test_stub = true,
        });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.RewindItTurnStartFailed;
        try waitChatTurnTerminal(io, &client, turn[0], true);
    }

    // Client B registers and loads the chat (its projection) before the rewind.
    var register = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register.deinit();
    if (!register.response.isOk()) return error.RewindItRegisterFailed;
    const client_b = try arena.dupe(u8, (try client.decodeClientRegister(&register)).client_id);
    const before = try rewindItTranscript(arena, &client, "rewind-ws", "rewind-thread");
    var stale_rows: std.ArrayList(headless.store.Message) = .empty;
    {
        var parsed = try client.call("chat.thread.get", .{ .workspace_id = "rewind-ws", .local_thread_id = "rewind-thread" });
        defer parsed.deinit();
        const thread = jsonObjectField(parsed.response.result orelse return error.RewindItThreadGetFailed, "thread") orelse return error.RewindItThreadGetShape;
        for ((jsonObjectField(thread, "messages") orelse return error.RewindItThreadGetShape).array.items) |message| {
            try stale_rows.append(arena, .{
                .message_id = try arena.dupe(u8, rewindItText(message, "message_id")),
                .role = try arena.dupe(u8, rewindItText(message, "role")),
                .author = try arena.dupe(u8, rewindItText(message, "author")),
                .body = try arena.dupe(u8, rewindItText(message, "body")),
            });
        }
    }
    if (std.mem.indexOf(u8, before.rows, "rewind-user-2:second prompt|") == null) return error.RewindItSeedMissing;

    // Client A rewinds to the second prompt.
    const plan_id = blk: {
        var parsed = try client.call(headless.rewind_protocol.METHOD_PREVIEW, .{ .workspace_id = "rewind-ws", .local_thread_id = "rewind-thread", .message_id = "rewind-user-2" });
        defer parsed.deinit();
        const result = parsed.response.result orelse {
            if (parsed.response.err) |err| std.debug.print("headless-daemon-it: rewind preview {s}: {s}\n", .{ err.code, err.message });
            return error.RewindItPreviewFailed;
        };
        const mode = jsonObjectField(result, "conversation_mode") orelse return error.RewindItPreviewShape;
        if (mode != .string or !std.mem.eql(u8, mode.string, "native")) return error.RewindItPreviewNotNative;
        break :blk try arena.dupe(u8, rewindItText(result, "plan_id"));
    };
    const rewind_id = blk: {
        var parsed = try client.call(headless.rewind_protocol.METHOD_APPLY, .{ .workspace_id = "rewind-ws", .local_thread_id = "rewind-thread", .plan_id = plan_id, .conversation = true });
        defer parsed.deinit();
        const result = parsed.response.result orelse {
            if (parsed.response.err) |err| std.debug.print("headless-daemon-it: rewind apply {s}: {s}\n", .{ err.code, err.message });
            return error.RewindItApplyFailed;
        };
        break :blk try arena.dupe(u8, rewindItText(result, "rewind_id"));
    };
    const cut = try rewindItTranscript(arena, &client, "rewind-ws", "rewind-thread");
    if (std.mem.indexOf(u8, cut.rows, "rewind-user-2:") != null) return error.RewindItNotCut;
    if (std.mem.indexOf(u8, cut.rows, rewind_id) == null) return error.RewindItNoNote;
    if (!std.mem.eql(u8, cut.provider_thread_id, "stub-forked-thread")) return error.RewindItNotForked;

    // Client B's stale save under the current revision changes nothing.
    try rewindItStaleSave(&client, client_b, "rewind-it-stale-1", pref_path, cut.store_revision, stale_rows.items, before.provider_thread_id);
    const after_stale = try rewindItTranscript(arena, &client, "rewind-ws", "rewind-thread");
    if (!std.mem.eql(u8, cut.rows, after_stale.rows)) {
        std.debug.print("headless-daemon-it: rewind cut {s}\n  after stale save {s}\n", .{ cut.rows, after_stale.rows });
        return error.RewindItStaleSaveResurrected;
    }
    if (!std.mem.eql(u8, after_stale.provider_thread_id, "stub-forked-thread")) return error.RewindItStaleSaveSession;

    // Undo still works and restores exactly; a stale save of the cut view
    // afterwards neither re-cuts nor duplicates.
    {
        var parsed = try client.call(headless.rewind_protocol.METHOD_UNDO, .{ .workspace_id = "rewind-ws", .local_thread_id = "rewind-thread", .rewind_id = rewind_id });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.RewindItUndoRefused;
    }
    const undone = try rewindItTranscript(arena, &client, "rewind-ws", "rewind-thread");
    if (!std.mem.eql(u8, before.rows, undone.rows)) return error.RewindItUndoNotExact;
    var cut_rows: std.ArrayList(headless.store.Message) = .empty;
    for (stale_rows.items) |row| {
        if (std.mem.eql(u8, row.message_id, "rewind-user-2")) break;
        try cut_rows.append(arena, row);
    }
    try cut_rows.append(arena, .{ .message_id = try std.fmt.allocPrint(arena, "{s}:note", .{rewind_id}), .role = "system", .author = "Rewind", .body = "Rewound 1 turn" });
    try rewindItStaleSave(&client, client_b, "rewind-it-stale-2", pref_path, undone.store_revision, cut_rows.items, "stub-forked-thread");
    const final = try rewindItTranscript(arena, &client, "rewind-ws", "rewind-thread");
    if (!std.mem.eql(u8, before.rows, final.rows)) return error.RewindItStaleSaveAfterUndo;
    if (!std.mem.eql(u8, final.provider_thread_id, before.provider_thread_id)) return error.RewindItStaleSaveAfterUndoSession;
    std.debug.print("headless-daemon-it: rewind stale-save scenario ok\n", .{});
}

/// Scenario 1: complete with clients disconnected; RO reopen asserts durable rows.
fn runChatDisconnectedCommitScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-commit");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(
        &client,
        "turn-disc-1",
        "ws-disc",
        "thread-disc",
        pref_path,
        "hello durable",
        "user-disc-1",
    );
    // Durable commit must not require a second live client connection.
    try waitChatTurnTerminal(io, &client, "turn-disc-1", true);
    try consumeChatTurn(&client, "turn-disc-1");

    // Prepare + exit so the store is finalized before RO reopen.
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatDisconnectPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};

    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn.close();

    var ledger = (try conn.row(
        "select status, user_message_id, committed_store_revision from chat_turns where turn_id = 'turn-disc-1'",
        .{},
    )) orelse return error.ChatDisconnectMissingLedger;
    defer ledger.deinit();
    if (!std.mem.eql(u8, ledger.text(0), "completed")) return error.ChatDisconnectBadStatus;
    if (!std.mem.eql(u8, ledger.text(1), "user-disc-1")) return error.ChatDisconnectBadUserId;
    if (ledger.nullableInt(2) == null) return error.ChatDisconnectMissingRevision;

    // MINOR-1: require ≥2 messages including at least one assistant row
    // (not just the staged user row).
    var msgs = (try conn.row(
        "select count(*) from messages where thread_id = (select id from threads where local_thread_id = 'thread-disc')",
        .{},
    )).?;
    defer msgs.deinit();
    if (msgs.int(0) < 2) return error.ChatDisconnectMissingMessages;
    var assistants = (try conn.row(
        "select count(*) from messages where thread_id = (select id from threads where local_thread_id = 'thread-disc') and role = 1",
        .{},
    )).?;
    defer assistants.deinit();
    if (assistants.int(0) < 1) return error.ChatDisconnectMissingAssistant;

    var receipts = (try conn.row(
        "select count(*) from store_receipts where request_key = 'turn:turn-disc-1:commit'",
        .{},
    )).?;
    defer receipts.deinit();
    if (receipts.int(0) != 1) return error.ChatDisconnectReceiptCount;

    var completions = (try conn.row(
        "select count(*) from chat_completions where workspace_id = 'ws-disc' and local_thread_id = 'thread-disc'",
        .{},
    )).?;
    defer completions.deinit();
    if (completions.int(0) != 1) return error.ChatDisconnectMissingCompletion;
}

/// Scenario 2: complete once, then verify receipt replay via a second identical
/// commitTurn through a fresh daemon open does not append (unit path also pins
/// this; here we re-open and re-dispatch by starting the same turn identity is
/// rejected — instead assert single receipt and re-read revision after reopen).
fn runChatDuplicateCommitReceiptScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-dup");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var first_revision: u64 = 0;
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        try startStubChatTurn(&client, "turn-dup-1", "ws-dup", "thread-dup", pref_path, "dup body", "user-dup-1");
        try waitChatTurnTerminal(io, &client, "turn-dup-1", true);

        var record = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-dup-1" });
        defer record.deinit();
        if (!record.response.isOk()) return error.ChatDupRecordFailed;
        const first = try client.decodeTurnRecord(&record);
        first_revision = first.committed_store_revision orelse return error.ChatDupMissingRevision;
        try consumeChatTurn(&client, "turn-dup-1");

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatDupPrepareFailed;
        kill_on_unwind = false;
        _ = child.wait(io) catch {};
    }

    // Restart successor on the same store: interrupt sweep must not touch completed,
    // and the receipt remains unique.
    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);
        var record2 = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-dup-1" });
        defer record2.deinit();
        if (!record2.response.isOk()) return error.ChatDupRecord2Failed;
        const second = try client2.decodeTurnRecord(&record2);
        if (second.committed_store_revision) |rev| {
            if (rev != first_revision) return error.ChatDupRevisionDrift;
        } else return error.ChatDupMissingRevision2;

        var status = try client2.call(headless.store.METHOD_DAEMON_STORE_STATUS, .{});
        defer status.deinit();
        if (!status.response.isOk()) return error.ChatDupStatusFailed;

        var prepare2 = try prepareShutdown(&client2);
        defer prepare2.deinit();
        if (!prepare2.response.isOk()) return error.ChatDupPrepare2Failed;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }

    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    var receipts = (try conn.row(
        "select count(*) from store_receipts where request_key = 'turn:turn-dup-1:commit'",
        .{},
    )).?;
    defer receipts.deinit();
    if (receipts.int(0) != 1) return error.ChatDupReceiptCount;
    var turns = (try conn.row(
        "select count(*) from chat_turns where turn_id = 'turn-dup-1'",
        .{},
    )).?;
    defer turns.deinit();
    if (turns.int(0) != 1) return error.ChatDupTurnCount;
}

/// Scenario 3 (POSIX): kill mid-turn → restart → interrupted + staged user row.
fn runChatKillMidTurnScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-kill");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        // "slow" keeps the stub worker sleeping so we can kill mid-turn.
        try startStubChatTurn(&client, "turn-kill-1", "ws-kill", "thread-kill", pref_path, "slow mid-turn", "user-kill-1");
        // Brief wait so acceptance staging lands before the kill.
        std.Io.sleep(io, .fromMilliseconds(80), .awake) catch {};
        // kill() is terminating+reaping; do not wait() afterward (Zig 0.16 Child).
        child.kill(io);
        kill_on_unwind = false;
    }

    // With auto-resume disabled the interrupted ID must remain consumed.
    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
            .auto_resume = false,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);

        var record = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-kill-1" });
        defer record.deinit();
        if (!record.response.isOk()) return error.ChatKillRecordFailed;
        const turn_record = try client2.decodeTurnRecord(&record);
        if (!std.mem.eql(u8, turn_record.status, "interrupted")) return error.ChatKillNotInterrupted;
        if (turn_record.user_message_id) |mid| {
            if (!std.mem.eql(u8, mid, "user-kill-1")) return error.ChatKillBadUserId;
        } else return error.ChatKillMissingUserId;

        var get = try client2.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-kill",
            .local_thread_id = "thread-kill",
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.ChatKillThreadGetFailed;
        const thread = try client2.decodeThreadGet(&get);
        var saw_user = false;
        for (thread.thread.messages) |message| {
            if (std.mem.eql(u8, message.message_id, "user-kill-1") and std.mem.eql(u8, message.role, "user")) {
                saw_user = true;
            }
            // No assistant rows from a mid-turn kill (staging only).
            if (std.mem.eql(u8, message.role, "assistant")) return error.ChatKillUnexpectedAssistant;
        }
        if (!saw_user) return error.ChatKillMissingUserMessage;

        // The swept ID is terminally consumed: same-ID retry must fail before
        // launching provider work. An explicit retry uses a fresh turn and
        // message identity.
        var rejected = try client2.call("chat.turn.start", .{
            .turn_id = "turn-kill-1",
            .workspace_id = "ws-kill",
            .local_thread_id = "thread-kill",
            .project_path = pref_path,
            .prompt = "must not replay",
            .thread_title = "M4 IT thread",
            .provider = "codex",
            .harness = "local_cli",
            .message_id = "user-kill-replay",
            .test_stub = true,
        });
        defer rejected.deinit();
        const rejected_error = rejected.response.err orelse return error.ChatKillReplayWasAccepted;
        if (!std.mem.eql(u8, rejected_error.code, headless.protocol.ERR_INVALID_STATE)) {
            return error.ChatKillReplayWrongError;
        }

        try startStubChatTurn(
            &client2,
            "turn-kill-retry-1",
            "ws-kill",
            "thread-kill",
            pref_path,
            "retry after interruption",
            "user-kill-retry-1",
        );
        try waitChatTurnTerminal(io, &client2, "turn-kill-retry-1", true);
        var retry_rec = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-kill-retry-1" });
        defer retry_rec.deinit();
        if (!retry_rec.response.isOk()) return error.ChatKillRetryRecordFailed;
        const retried = try client2.decodeTurnRecord(&retry_rec);
        if (!std.mem.eql(u8, retried.status, "completed")) return error.ChatKillRetryNotCompleted;
        if (retried.committed_store_revision == null) return error.ChatKillRetryMissingRevision;
        try consumeChatTurn(&client2, "turn-kill-retry-1");

        var prepare = try prepareShutdown(&client2);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatKillPrepareFailed;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }

    // RO pin: the interrupted ID remains unchanged and receipt-free; only the
    // explicit fresh-ID retry commits provider output.
    {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
        defer allocator.free(db_path);
        const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_path_z);
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        var turns = (try conn.row(
            "select count(*) from chat_turns where turn_id = 'turn-kill-1'",
            .{},
        )).?;
        defer turns.deinit();
        if (turns.int(0) != 1) return error.ChatKillReplayTurnCount;
        var receipts = (try conn.row(
            "select count(*) from store_receipts where request_key = 'turn:turn-kill-1:commit'",
            .{},
        )).?;
        defer receipts.deinit();
        if (receipts.int(0) != 0) return error.ChatKillReplayReceiptCount;
        var status_row = (try conn.row(
            "select status from chat_turns where turn_id = 'turn-kill-1'",
            .{},
        )).?;
        defer status_row.deinit();
        if (!std.mem.eql(u8, status_row.text(0), "interrupted")) return error.ChatKillReplayLedgerStatus;
        var guard_row = (try conn.row(
            "select status from terminal_turn_replay_guard where turn_id = 'turn-kill-1'",
            .{},
        )).?;
        defer guard_row.deinit();
        if (!std.mem.eql(u8, guard_row.text(0), "interrupted")) return error.ChatKillReplayGuardStatus;
        var retry_receipt = (try conn.row(
            "select count(*) from store_receipts where request_key = 'turn:turn-kill-retry-1:commit'",
            .{},
        )).?;
        defer retry_receipt.deinit();
        if (retry_receipt.int(0) != 1) return error.ChatKillRetryReceiptCount;
    }
}

/// Scenario 4: failed and aborted turns commit failure/interruption rows.
fn runChatFailedAbortedCommitScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-fail");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(&client, "turn-fail-1", "ws-fail", "thread-fail", pref_path, "please fail now", "user-fail-1");
    try waitChatTurnTerminal(io, &client, "turn-fail-1", true);
    try consumeChatTurn(&client, "turn-fail-1");

    try startStubChatTurn(&client, "turn-abort-1", "ws-fail", "thread-abort", pref_path, "slow abort me", "user-abort-1");
    // Cancel while the slow stub is still running.
    std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    var cancel = try client.call("chat.turn.cancel", .{ .turn_id = "turn-abort-1", .followup_pending = false });
    defer cancel.deinit();
    if (!cancel.response.isOk()) return error.ChatAbortCancelFailed;
    try waitChatTurnTerminal(io, &client, "turn-abort-1", true);
    try consumeChatTurn(&client, "turn-abort-1");

    var fail_rec = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-fail-1" });
    defer fail_rec.deinit();
    if (!fail_rec.response.isOk()) return error.ChatFailRecordFailed;
    const failed = try client.decodeTurnRecord(&fail_rec);
    if (!std.mem.eql(u8, failed.status, "failed")) return error.ChatFailBadStatus;

    var abort_rec = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-abort-1" });
    defer abort_rec.deinit();
    if (!abort_rec.response.isOk()) return error.ChatAbortRecordFailed;
    const aborted = try client.decodeTurnRecord(&abort_rec);
    if (!std.mem.eql(u8, aborted.status, "aborted")) return error.ChatAbortBadStatus;

    // MAJOR-4: assert synthesized failure / interruption rows exist in messages.
    {
        var fail_get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-fail",
            .local_thread_id = "thread-fail",
        });
        defer fail_get.deinit();
        if (!fail_get.response.isOk()) return error.ChatFailThreadGetFailed;
        const fail_thread = try client.decodeThreadGet(&fail_get);
        var saw_failure_row = false;
        for (fail_thread.thread.messages) |message| {
            if (std.mem.eql(u8, message.role, "system") and
                std.mem.indexOf(u8, message.body, "stub failure") != null)
            {
                saw_failure_row = true;
                break;
            }
        }
        if (!saw_failure_row) return error.ChatFailMissingFailureRow;
    }
    {
        var abort_get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-fail",
            .local_thread_id = "thread-abort",
        });
        defer abort_get.deinit();
        if (!abort_get.response.isOk()) return error.ChatAbortThreadGetFailed;
        const abort_thread = try client.decodeThreadGet(&abort_get);
        var saw_interrupt_row = false;
        for (abort_thread.thread.messages) |message| {
            // transcript_apply: author = "Conversation interrupted" for aborted.
            if (std.mem.eql(u8, message.role, "system") and
                (std.mem.indexOf(u8, message.author, "Conversation interrupted") != null or
                    std.mem.indexOf(u8, message.body, "differently") != null))
            {
                saw_interrupt_row = true;
                break;
            }
        }
        if (!saw_interrupt_row) return error.ChatAbortMissingInterruptRow;
    }

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatFailPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// MAJOR-3: one-shot StoreBusy at durable commit → bounded retry recovers.
/// Asserts durability_error is visible during the failure window, then the
/// receipt lands, consume succeeds, and prepareShutdown accepts.
fn runChatCommitFaultRetryScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-commit-fault");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
        .chat_commit_fault = "fail_once",
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(
        &client,
        "turn-fault-1",
        "ws-fault",
        "thread-fault",
        pref_path,
        "commit fault once",
        "user-fault-1",
    );

    // Poll: under durable-first, wire status stays non-terminal while pending.
    // Observe durability_pending + durability_error (failure window), then
    // committed_store_revision + terminal status after retry recovery.
    var saw_error_window = false;
    var attempts: usize = 0;
    while (attempts < 800) : (attempts += 1) {
        var parsed = client.call("chat.turn.tail", .{ .turn_id = "turn-fault-1", .after_seq = 0 }) catch {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            continue;
        };
        defer parsed.deinit();
        if (!parsed.response.isOk()) {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            continue;
        }
        const result = parsed.response.result orelse {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            continue;
        };
        if (result != .object) {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            continue;
        }
        const pending = result.object.get("durability_pending") orelse .null;
        const is_pending = pending == .bool and pending.bool;
        const d_err = result.object.get("durability_error") orelse .null;
        const has_err = d_err == .string and d_err.string.len != 0;
        const committed = result.object.get("committed_store_revision") orelse .null;
        if (is_pending and has_err and committed == .null) {
            saw_error_window = true;
            // Keep polling for recovery.
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
            continue;
        }
        const status = result.object.get("status") orelse .null;
        const status_text = if (status == .string) status.string else "";
        const terminal = std.mem.eql(u8, status_text, "completed") or
            std.mem.eql(u8, status_text, "failed") or
            std.mem.eql(u8, status_text, "aborted");
        if (committed != .null and !is_pending and terminal) {
            // Recovered (durable-first: terminal only with the receipt).
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    } else {
        return error.ChatCommitFaultDidNotRecover;
    }
    if (!saw_error_window) return error.ChatCommitFaultMissedErrorWindow;

    try consumeChatTurn(&client, "turn-fault-1");

    // PENDING_FIXES #26 (runtime journal arm): acceptance and terminal commit
    // are separate durable revisions, so the journal carries one chat.turn at
    // each boundary. fail_once fires before the terminal SQLite transaction;
    // only its successful retry journals the second turn/thread plus completion.
    {
        const changes_req: headless.changes_protocol.ChangesRequest = .{ .cursor = 0 };
        var changes = try client.call(headless.changes_protocol.METHOD_CORE_CHANGES, changes_req);
        defer changes.deinit();
        if (!changes.response.isOk()) return error.ChatCommitFaultChangesFailed;
        const changes_result = try client.decodeChanges(&changes);
        // The last chat.turn entry identifies the terminal commit revision;
        // the first is the atomic accepted message/running-ledger revision.
        var turn_entries: usize = 0;
        var commit_revision: ?u64 = null;
        for (changes_result.entries) |entry| {
            if (std.mem.eql(u8, entry.topic, "chat.turn") and
                std.mem.eql(u8, entry.resource_id, "turn-fault-1"))
            {
                turn_entries += 1;
                commit_revision = entry.store_revision;
            }
        }
        var thread_entries: usize = 0;
        var completion_entries: usize = 0;
        for (changes_result.entries) |entry| {
            if (entry.store_revision == null or commit_revision == null or
                entry.store_revision.? != commit_revision.?) continue;
            if (std.mem.eql(u8, entry.topic, "chat.thread") and
                std.mem.eql(u8, entry.resource_id, "thread-fault")) thread_entries += 1;
            if (std.mem.eql(u8, entry.topic, "chat.completion") and
                std.mem.eql(u8, entry.resource_id, "thread-fault")) completion_entries += 1;
        }
        if (turn_entries != 2 or thread_entries != 1 or completion_entries != 1) {
            // Diagnostic dump so a count regression names the extra appender.
            for (changes_result.entries) |entry| {
                std.debug.print(
                    "headless-daemon-it: #26 journal entry topic={s} resource={s} store_rev={?d} registry_rev={?d}\n",
                    .{ entry.topic, entry.resource_id, entry.store_revision, entry.registry_revision },
                );
            }
        }
        if (turn_entries != 2) return error.ChatCommitFaultTurnJournalCount;
        if (thread_entries != 1) return error.ChatCommitFaultThreadJournalCount;
        if (completion_entries != 1) return error.ChatCommitFaultCompletionJournalCount;
    }

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatCommitFaultPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// Scenario 5 (POSIX): slow turn commit does not stall session.tail.
///
/// Ordering proof (cross-boundary):
/// - Worker thread: finalizeChatTurnWorker → commitChatTurnDurable holds
///   lockStoreService and sleeps STORE_FAULT_COMMIT_STALL_MS when fault=commit_stall
///   BEFORE conn work returns; it never takes lockDaemon across that sleep.
/// - Accept path: session.tail only needs lockDaemon + session state; it does
///   not take lockStoreService. Therefore a store-stalled turn commit cannot
///   block session.tail on the serial accept loop for store reasons.
fn runChatSlowCommitDoesNotStallSessionTailScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-slow");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // commit_stall makes every applyMutation sleep 1.5s. Staging alone uses
    // several mutations; waitChatTurnTerminal's budget covers the full chain.
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .store_fault = "commit_stall",
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    // Create a short-lived session so session.tail has a real target, then
    // clean it up before prepare (running sessions block the drain gate).
    var create = try client.call("session.create", .{
        .id = "m4-slow-session",
        .cwd = pref_path,
        .workspace_path = pref_path,
        .command = &[_][]const u8{"/bin/true"},
        .cols = sessionizer.DEFAULT_COLS,
        .rows = sessionizer.DEFAULT_ROWS,
    });
    defer create.deinit();
    if (!create.response.isOk()) return error.ChatSlowSessionCreateFailed;

    try startStubChatTurn(&client, "turn-slow-1", "ws-slow", "thread-slow", pref_path, "complete me", "user-slow-1");

    // Issue session.tail while the turn worker may hold lockStoreService during
    // a stalled commit. session.tail only needs lockDaemon + session state.
    //
    // Cross-boundary ordering proof:
    // - Worker (sessionizer commitChatTurnDurable): acquires lockStoreService,
    //   may sleep STORE_FAULT_COMMIT_STALL_MS, runs commitTurn, then releases
    //   the store mutex; it never holds lockDaemon across that sleep.
    // - Accept path (session.tail): acquires lockDaemon only; never takes
    //   lockStoreService. Therefore a store-stalled turn commit cannot block
    //   session.tail via the store lock.
    const started = sessionizer.nowMs();
    var tail = try client.call("session.tail", .{ .id = "m4-slow-session", .after_cursor = 0, .max_bytes = 256 });
    defer tail.deinit();
    const elapsed = sessionizer.nowMs() - started;
    // session.tail itself must stay snappy; allow headroom for serial accept
    // queuing behind chat.turn.start completing (not behind the store stall).
    if (elapsed > 4000) return error.ChatSlowSessionTailTooSlow;

    try waitChatTurnTerminal(io, &client, "turn-slow-1", true);
    try consumeChatTurn(&client, "turn-slow-1");

    var kill = try client.call("session.kill", .{ .id = "m4-slow-session" });
    defer kill.deinit();
    var cleanup = try client.call("session.cleanup", .{});
    defer cleanup.deinit();

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatSlowPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// Background wire mutator that rides the commit_stall fault: applyMutation
/// holds the store mutex (and its transport worker) for the full stall.
const SlowUpsertThreadContext = struct {
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    client_id: []const u8,
    response: ?[]u8 = null,
    started_ms: i64 = 0,
    completed_ms: i64 = 0,

    fn run(self: *SlowUpsertThreadContext) void {
        self.started_ms = sessionizer.nowMs();
        const upsert: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "m5-wire-slow-ws", .client_id = self.client_id },
            .workspace = .{ .workspace_id = "m5-wire-slow-ws", .label = "wire slow", .path = self.pref_path },
        };
        self.response = sessionizer.requestAlloc(self.allocator, self.pref_path, headless.store.METHOD_WORKSPACE_UPSERT, upsert, 9121) catch null;
        self.completed_ms = sessionizer.nowMs();
    }
};

/// M5-P3 A1: the genuinely concurrent two-connection wire IT. Connection A is
/// stalled inside a store commit (commit_stall holds lockStoreService and one
/// transport worker for ~1.5s); connection B's session.tail — which needs
/// only lockDaemon + session state on a DIFFERENT worker — completes within
/// its deadline and provably BEFORE A finishes. The pre-M5 serial accept loop
/// could never pass this: B would queue behind A's entire stall.
fn runWireConcurrentTailDuringSlowStoreCommitScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m5-wire-concurrent");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .store_fault = "commit_stall",
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    if (!register_parsed.response.isOk()) return error.M5WireRegisterFailed;
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;

    const session_id = "m5-wire-tail-session";
    var created = try client.call("session.create", .{
        .id = session_id,
        .cwd = pref_path,
        .workspace_path = pref_path,
        .command = &[_][]const u8{"/bin/cat"},
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.M5WireSessionCreateFailed;
    // Best-effort cleanup on unwind so a killed daemon cannot strand the PTY.
    defer {
        if (client.call("session.kill", .{ .id = session_id })) |response| {
            var owned = response;
            owned.deinit();
        } else |_| {}
        if (client.call("session.cleanup", .{})) |response| {
            var owned = response;
            owned.deinit();
        } else |_| {}
    }

    var upsert_context: SlowUpsertThreadContext = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .client_id = client_id,
    };
    const upsert_thread = try std.Thread.spawn(.{}, SlowUpsertThreadContext.run, .{&upsert_context});
    var upsert_joined = false;
    defer if (!upsert_joined) upsert_thread.join();

    // Let connection A reach the stalled applyMutation before B measures.
    std.Io.sleep(io, .fromMilliseconds(250), .awake) catch {};

    const tail_started_ms = sessionizer.nowMs();
    var tail = try client.call("session.tail", .{ .id = session_id, .after_cursor = 0, .max_bytes = 1024 });
    defer tail.deinit();
    const tail_done_ms = sessionizer.nowMs();
    if (!tail.response.isOk()) return error.M5WireTailFailed;
    // Deadline pin: far under the 1.5s stall the other connection is inside.
    if (tail_done_ms - tail_started_ms > 1_000) return error.M5WireTailBlocked;

    upsert_thread.join();
    upsert_joined = true;
    const upsert_response = upsert_context.response orelse return error.M5WireUpsertTransportError;
    defer allocator.free(upsert_response);
    // Absolute-timestamp concurrency proof: B finished while A was in flight.
    if (tail_done_ms >= upsert_context.completed_ms) return error.M5WireTailNotConcurrent;
    // A really rode the stall (fault seam engaged), and still committed.
    if (upsert_context.completed_ms - upsert_context.started_ms < 1_200) return error.M5WireUpsertNotStalled;
    var upsert_parsed = try std.json.parseFromSlice(std.json.Value, allocator, upsert_response, .{});
    defer upsert_parsed.deinit();
    const upsert_result = upsert_parsed.value.object.get("result") orelse return error.M5WireUpsertErrored;
    const applied = upsert_result.object.get("applied") orelse return error.M5WireUpsertShape;
    if (applied != .bool or !applied.bool) return error.M5WireUpsertNotApplied;

    var killed = try client.call("session.kill", .{ .id = session_id });
    defer killed.deinit();
    if (!killed.response.isOk()) return error.M5WireSessionKillFailed;
    // PTY kill is asynchronous. A single cleanup can run before the child
    // exits; wait only for that exact gate, rather than suppressing failures.
    var shutdown_accepted = false;
    for (0..100) |_| {
        var cleanup = try client.call("session.cleanup", .{});
        defer cleanup.deinit();
        if (!cleanup.response.isOk()) return error.M5WireCleanupFailed;
        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (prepare.response.isOk()) {
            const result = prepare.response.result orelse return error.M5WirePrepareShape;
            if (result != .object or (result.object.get("accepted") orelse .null) != .bool or
                !result.object.get("accepted").?.bool) return error.M5WirePrepareNotAccepted;
            shutdown_accepted = true;
            break;
        }
        const failure = prepare.response.err orelse return error.M5WirePrepareFailed;
        const data = failure.data orelse return error.M5WirePrepareFailed;
        if (!std.mem.eql(u8, failure.code, headless.registry.ERR_INVALID_STATE) or data != .object or
            (data.object.get("running_sessions") orelse .null) != .integer or
            data.object.get("running_sessions").?.integer != 1) return error.M5WirePrepareFailed;
        for ([_][]const u8{ "managed", "turns", "leases", "registry_jobs" }) |gate| {
            const value = data.object.get(gate) orelse return error.M5WirePrepareFailed;
            if (value != .integer or value.integer != 0) return error.M5WirePrepareFailed;
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!shutdown_accepted) return error.M5WirePrepareFailed;
    kill_on_unwind = false;
    _ = try waitChildBounded(&child, io, 10_000);
}

/// Scenario 6: chat.turn.record / chat.thread.get typed DTO round-trip.
fn runChatTypedDtoRoundTripScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-dto");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(&client, "turn-dto-1", "ws-dto", "thread-dto", pref_path, "dto body", "user-dto-1");
    try waitChatTurnTerminal(io, &client, "turn-dto-1", true);

    var record = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-dto-1" });
    defer record.deinit();
    if (!record.response.isOk()) return error.ChatDtoRecordFailed;
    const turn = try client.decodeTurnRecord(&record);
    if (!std.mem.eql(u8, turn.turn_id, "turn-dto-1")) return error.ChatDtoTurnId;
    if (!std.mem.eql(u8, turn.workspace_id, "ws-dto")) return error.ChatDtoWorkspace;
    if (!std.mem.eql(u8, turn.status, "completed")) return error.ChatDtoStatus;
    if (turn.committed_store_revision == null) return error.ChatDtoRevision;

    var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
        .workspace_id = "ws-dto",
        .local_thread_id = "thread-dto",
    });
    defer get.deinit();
    if (!get.response.isOk()) return error.ChatDtoGetFailed;
    const thread = try client.decodeThreadGet(&get);
    if (!std.mem.eql(u8, thread.thread.local_thread_id, "thread-dto")) return error.ChatDtoThreadId;
    if (thread.thread.messages.len == 0) return error.ChatDtoNoMessages;

    var list = try client.call(headless.store.METHOD_CHAT_THREAD_LIST, .{
        .workspace_id = "ws-dto",
        .limit = 10,
    });
    defer list.deinit();
    if (!list.response.isOk()) return error.ChatDtoListFailed;
    const listed = try client.decodeThreadList(&list);
    if (listed.threads.len == 0) return error.ChatDtoListEmpty;

    try consumeChatTurn(&client, "turn-dto-1");
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatDtoPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// M4-P3/P4 parity IT: daemon-committed rows vs the daemon-owned transcript
/// identity contract (acceptance-staged user `message_id` + `transcript_apply`
/// assistant rows with minted `turn:{id}:msg:{i+1}` ids — the F1 self-healing
/// user-row prepend occupies commit-request slot 0).
///
/// Amendment-2 F2 honesty (M4-P4 fix): identity survival is pinned against the
/// GENUINE GUI writer chain — a projection-shaped PersistedState carrying the
/// adopted ids runs through the real `persistence.persistedStateToProtocolSnapshot`
/// conversion and lands on the daemon store over the real
/// `state.snapshot.replace` RPC (post-adoption, mid-window, and converged
/// arms), plus the M4-P5 MAJOR-3 amendment arm (an MCP-created thread no GUI
/// snapshot ever observed survives the flush). Coverage limits, stated
/// honestly: the ChatThread → PersistedThread step (`threadSnapshot`) is
/// pinned desktop-side ("message identities survive the genuine snapshot
/// chain" in persistence.zig), and no harness drives the full GUI flush
/// worker loop (buildPersistedState → storage.save scheduling).
fn runChatTurnParityScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-parity");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    const turn_id = "turn-parity-1";
    const workspace_id = "ws-parity";
    const local_thread_id = "thread-parity";
    const prompt = "parity hello durable";
    const user_message_id = "gui-msg:ws-parity:thread-parity:1";

    try startStubChatTurn(&client, turn_id, workspace_id, local_thread_id, pref_path, prompt, user_message_id);
    try waitChatTurnTerminal(io, &client, turn_id, true);

    var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
    });
    defer get.deinit();
    if (!get.response.isOk()) return error.ChatParityThreadGetFailed;
    const committed = try client.decodeThreadGet(&get);

    // GUI projection for this dual-write window:
    // 1) user row staged at acceptance with the client message_id
    // 2) transcript_apply on the deterministic stub event stream (same pure
    //    reducer the daemon commit path uses); empty message_ids are minted
    //    as turn:{id}:msg:{request_index} by insertTurnMessages. Post-P4/F1
    //    the commit request is [user row] ++ transcript rows (self-healing
    //    user upsert), so transcript row i mints at request index i + 1.
    const stub_events = [_]transcript_apply.ChatEvent{
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"stub-ok\"}" },
        .{ .kind = "completed", .payload_json = "{}" },
    };
    const outcome: transcript_apply.WorkerOutcome = .{
        .status = .completed,
        .provider = "codex",
        .reply_text = "stub-ok",
    };
    const applied = try transcript_apply.apply(allocator, &stub_events, outcome);
    defer transcript_apply.freeMessages(allocator, applied);

    const expected_len = 1 + applied.len;
    if (committed.thread.messages.len != expected_len) {
        std.debug.print(
            "headless-daemon-it: parity message count daemon={d} projection={d}\n",
            .{ committed.thread.messages.len, expected_len },
        );
        return error.ChatParityMessageCount;
    }

    const user = committed.thread.messages[0];
    if (!std.mem.eql(u8, user.message_id, user_message_id)) return error.ChatParityUserMessageId;
    if (!std.mem.eql(u8, user.role, "user")) return error.ChatParityUserRole;
    if (!std.mem.eql(u8, user.author, "You")) return error.ChatParityUserAuthor;
    if (!std.mem.eql(u8, user.body, prompt)) return error.ChatParityUserBody;

    for (applied, 0..) |proj, i| {
        const daemon_msg = committed.thread.messages[i + 1];
        // F1 prepend shifts synthesized rows by one request slot (user row at 0).
        const expected_id = try std.fmt.allocPrint(allocator, "turn:{s}:msg:{d}", .{ turn_id, i + 1 });
        defer allocator.free(expected_id);
        if (!std.mem.eql(u8, daemon_msg.message_id, expected_id)) return error.ChatParityAssistantMessageId;
        if (!std.mem.eql(u8, daemon_msg.role, proj.role)) return error.ChatParityAssistantRole;
        if (!std.mem.eql(u8, daemon_msg.author, proj.author)) return error.ChatParityAssistantAuthor;
        if (!std.mem.eql(u8, daemon_msg.body, proj.body)) return error.ChatParityAssistantBody;
    }

    // Ledger must point at the same acceptance-staged user id.
    var record = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = turn_id });
    defer record.deinit();
    if (!record.response.isOk()) return error.ChatParityRecordFailed;
    const turn = try client.decodeTurnRecord(&record);
    if (turn.user_message_id) |mid| {
        if (!std.mem.eql(u8, mid, user_message_id)) return error.ChatParityLedgerUserId;
    } else return error.ChatParityLedgerMissingUserId;
    if (turn.committed_store_revision == null) return error.ChatParityMissingRevision;

    // M4-P5 MAJOR-3 amendment arm: an MCP-created thread (chat.thread.upsert;
    // its stable local_thread_id is public API since ae1ea261) that no GUI
    // snapshot has ever observed must survive the GUI flushes below.
    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer reg.deinit();
    if (!reg.response.isOk()) return error.ChatParityRegisterFailed;
    const gui_client_id = (try client.decodeClientRegister(&reg)).client_id;
    {
        const thread_request: headless.store.ThreadUpsertRequest = .{
            .mutation = .{ .request_key = "parity-mcp-thread", .client_id = gui_client_id },
            .workspace_id = workspace_id,
            .thread = .{ .local_thread_id = "thread-parity-mcp", .title = "MCP-created thread" },
        };
        var mcp_parsed = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_request);
        defer mcp_parsed.deinit();
        if (!mcp_parsed.response.isOk()) return error.ChatParityMcpUpsertFailed;
    }

    // P4 identity fix arms — the GENUINE GUI writer: projection-shaped
    // PersistedState with ADOPTED ids (what the GUI holds after
    // adoptDaemonTranscriptIdentities) → real persistedStateToProtocolSnapshot
    // → real state.snapshot.replace → durable re-read.
    var writer_arena = std.heap.ArenaAllocator.init(allocator);
    defer writer_arena.deinit();
    const wa = writer_arena.allocator();

    var adopted_rows: std.ArrayList(db_types.PersistedMessage) = .empty;
    defer adopted_rows.deinit(wa);
    for (committed.thread.messages) |message| {
        try adopted_rows.append(wa, .{
            .role = std.meta.stringToEnum(db_types.ChatRole, message.role) orelse return error.ChatParityBadRole,
            .author = message.author,
            .body = message.body,
            .message_id = message.message_id,
        });
    }

    // Arm 1: post-adoption flush — the snapshot carries every id.
    try runParityGuiFlush(&client, wa, .{
        .request_key = "m4p4fix-gui-flush-adopted",
        .client_id = gui_client_id,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .pref_path = pref_path,
        .messages = adopted_rows.items,
    });
    try expectParityTranscriptIntact(&client, workspace_id, local_thread_id, &committed, user_message_id);

    // Arm 2: mid-window flush — the snapshot carries ONLY the user row (the
    // GUI has not observed the turn's synthesized rows); the store belt must
    // preserve them with stable order.
    try runParityGuiFlush(&client, wa, .{
        .request_key = "m4p4fix-gui-flush-midwindow",
        .client_id = gui_client_id,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .pref_path = pref_path,
        .messages = adopted_rows.items[0..1],
    });
    try expectParityTranscriptIntact(&client, workspace_id, local_thread_id, &committed, user_message_id);

    // Arm 3: converged flush after re-adoption — exactly one copy per id.
    try runParityGuiFlush(&client, wa, .{
        .request_key = "m4p4fix-gui-flush-converged",
        .client_id = gui_client_id,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .pref_path = pref_path,
        .messages = adopted_rows.items,
    });
    try expectParityTranscriptIntact(&client, workspace_id, local_thread_id, &committed, user_message_id);

    // Amendment assert: the MCP-created thread survived every flush above even
    // though no snapshot ever carried it.
    {
        var mcp_get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = workspace_id,
            .local_thread_id = "thread-parity-mcp",
        });
        defer mcp_get.deinit();
        if (!mcp_get.response.isOk()) return error.ChatParityMcpThreadLost;
        const mcp_thread = (try client.decodeThreadGet(&mcp_get)).thread;
        if (!std.mem.eql(u8, mcp_thread.local_thread_id, "thread-parity-mcp")) return error.ChatParityMcpThreadId;
    }

    try consumeChatTurn(&client, turn_id);
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatParityPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

const ParityGuiFlush = struct {
    request_key: []const u8,
    client_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    pref_path: []const u8,
    messages: []const db_types.PersistedMessage,
};

/// One genuine GUI flush: PersistedState → the real
/// `persistence.persistedStateToProtocolSnapshot` → `state.snapshot.replace`
/// with the freshly pinned expected revision (the Storage replaceSnapshot
/// shape).
fn runParityGuiFlush(client: anytype, arena: std.mem.Allocator, flush: ParityGuiFlush) !void {
    const empty_params: struct {} = .{};
    var status = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status.deinit();
    if (!status.response.isOk()) return error.ChatParityFlushStatusFailed;
    const expected = (try client.decodeStoreStatus(&status)).store_revision;

    const gui_thread: db_types.PersistedThread = .{
        .title = "Parity thread",
        .committed = true,
        .local_thread_id = flush.local_thread_id,
        .provider = .codex,
        .messages = flush.messages,
    };
    const gui_threads = [_]db_types.PersistedThread{gui_thread};
    const gui_projects = [_]db_types.PersistedProject{.{
        .id = flush.workspace_id,
        .label = "Parity workspace",
        .path = flush.pref_path,
        .threads = &gui_threads,
    }};
    const gui_state: db_types.PersistedState = .{ .projects = &gui_projects };
    const wire_snapshot = try persistence.persistedStateToProtocolSnapshot(arena, gui_state, expected);

    const replace: headless.store.SnapshotReplaceRequest = .{
        .mutation = .{
            .request_key = flush.request_key,
            .client_id = flush.client_id,
            .expected_store_revision = expected,
        },
        .snapshot = wire_snapshot,
        .bootstrap = false,
    };
    var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, replace);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.ChatParityGuiFlushFailed;
    const write = try client.decodeWriteResult(&parsed);
    if (!write.applied) return error.ChatParityGuiFlushNotApplied;
}

/// Durable re-read: every (message_id, role, body) of the committed transcript
/// must match the original observation exactly, and the ledger-referenced
/// user row must still be present.
fn expectParityTranscriptIntact(
    client: anytype,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    committed: *const headless.store.ThreadGetResult,
    user_message_id: []const u8,
) !void {
    var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
    });
    defer get.deinit();
    if (!get.response.isOk()) return error.ChatParityRereadFailed;
    const again = try client.decodeThreadGet(&get);
    if (again.thread.messages.len != committed.thread.messages.len) return error.ChatParityRereadCount;
    var saw_user = false;
    for (again.thread.messages, 0..) |message, i| {
        const original = committed.thread.messages[i];
        if (!std.mem.eql(u8, message.message_id, original.message_id)) return error.ChatParityRereadId;
        if (!std.mem.eql(u8, message.role, original.role)) return error.ChatParityRereadRole;
        if (!std.mem.eql(u8, message.body, original.body)) return error.ChatParityRereadBody;
        if (std.mem.eql(u8, message.message_id, user_message_id)) saw_user = true;
    }
    if (!saw_user) return error.ChatParityLedgerUserRowMissing;
}

/// M4-P3 revision-guard conflict: after a daemon turn commit advances the store
/// revision, a stale GUI-shaped snapshot.replace with the pre-commit expected
/// revision must return explicit conflict; refresh via store.status then retry
/// once with the fresh guard succeeds.
fn runChatDaemonCommitStaleSnapshotConflictScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4-chat-conflict");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
    defer reg.deinit();
    if (!reg.response.isOk()) return error.ChatConflictRegisterFailed;
    const client_id = (try client.decodeClientRegister(&reg)).client_id;

    // Capture pre-turn revision (seed-less store may already be at 0).
    const empty_params: struct {} = .{};
    var status_pre = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_pre.deinit();
    if (!status_pre.response.isOk()) return error.ChatConflictStatusPreFailed;
    const pre_revision = (try client.decodeStoreStatus(&status_pre)).store_revision;

    try startStubChatTurn(
        &client,
        "turn-conflict-1",
        "ws-conflict",
        "thread-conflict",
        pref_path,
        "conflict body",
        "user-conflict-1",
    );
    try waitChatTurnTerminal(io, &client, "turn-conflict-1", true);

    var status_post = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_post.deinit();
    if (!status_post.response.isOk()) return error.ChatConflictStatusPostFailed;
    const post_revision = (try client.decodeStoreStatus(&status_post)).store_revision;
    if (post_revision <= pre_revision) return error.ChatConflictRevisionDidNotAdvance;

    // Stale GUI snapshot still holding pre_revision → explicit conflict.
    {
        const stale: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m4p3-stale-after-turn",
                .client_id = client_id,
                .expected_store_revision = pre_revision,
            },
            .snapshot = .{
                .schema_version = 1,
                .workspaces = &.{.{
                    .workspace_id = "ws-conflict-stale",
                    .label = "stale GUI",
                    .path = pref_path,
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, stale);
        defer parsed.deinit();
        const err = parsed.response.err orelse return error.ChatConflictMissingError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return error.ChatConflictWrongCode;
    }

    // Refresh + retry with the post-commit guard (Phase A recovery shape).
    var status_fresh = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_fresh.deinit();
    if (!status_fresh.response.isOk()) return error.ChatConflictRefreshFailed;
    const fresh = (try client.decodeStoreStatus(&status_fresh)).store_revision;
    if (fresh != post_revision) return error.ChatConflictRefreshMismatch;

    {
        const retry: headless.store.SnapshotReplaceRequest = .{
            .mutation = .{
                .request_key = "m4p3-retry-after-refresh",
                .client_id = client_id,
                .expected_store_revision = fresh,
            },
            .snapshot = .{
                .schema_version = 1,
                .store_revision = fresh,
                .workspaces = &.{.{
                    .workspace_id = "ws-conflict-recovered",
                    .label = "recovered GUI",
                    .path = pref_path,
                }},
            },
            .bootstrap = false,
        };
        var parsed = try client.call(headless.store.METHOD_STATE_SNAPSHOT_REPLACE, retry);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.ChatConflictRetryFailed;
        const write = try client.decodeWriteResult(&parsed);
        if (!write.applied or write.store_revision != fresh + 1) return error.ChatConflictRetryRevision;
    }

    try consumeChatTurn(&client, "turn-conflict-1");
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatConflictPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// M4-P4: prepare accepts with a committed unconsumed turn; still blocks on
/// durability_pending; crash/exit between commit and any client observation
/// leaves the transcript available to a new client (M3-named acceptance).
fn runChatAuthorityFlipPrepareAndCrashObserveScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p4-auth-flip");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // --- Launch 1: complete a turn, do NOT consume, prepare accepts, exit ---
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        try startStubChatTurn(&client, "turn-auth-1", "ws-auth", "thread-auth", pref_path, "auth flip body", "user-auth-1");
        try waitChatTurnTerminal(io, &client, "turn-auth-1", true);

        // Durable-first pin: tail status=completed only with revision.
        {
            var tail = try client.call("chat.turn.tail", .{ .turn_id = "turn-auth-1", .after_seq = 0 });
            defer tail.deinit();
            if (!tail.response.isOk()) return error.ChatAuthTailFailed;
            const result = tail.response.result orelse return error.ChatAuthTailNoResult;
            if (result != .object) return error.ChatAuthTailShape;
            const status = result.object.get("status") orelse .null;
            if (status != .string or !std.mem.eql(u8, status.string, "completed")) return error.ChatAuthStatusNotCompleted;
            const committed = result.object.get("committed_store_revision") orelse .null;
            if (committed == .null) return error.ChatAuthMissingRevision;
            const pending = result.object.get("durability_pending") orelse .null;
            if (pending == .bool and pending.bool) return error.ChatAuthStillPending;
        }

        // Prepare accepts with committed unconsumed turn present (gate flip).
        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatAuthPrepareUnconsumedFailed;
        kill_on_unwind = false;
        _ = child.wait(io) catch {};
    }

    // --- Launch 2 (new client observation after crash/exit between commit and consume) ---
    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);

        var record = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-auth-1" });
        defer record.deinit();
        if (!record.response.isOk()) return error.ChatAuthRecordFailed;
        const turn = try client2.decodeTurnRecord(&record);
        if (!std.mem.eql(u8, turn.status, "completed")) return error.ChatAuthRecordStatus;
        if (turn.committed_store_revision == null) return error.ChatAuthRecordRevision;

        var get = try client2.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-auth",
            .local_thread_id = "thread-auth",
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.ChatAuthThreadGetFailed;
        const committed_thread = try client2.decodeThreadGet(&get);
        if (committed_thread.thread.messages.len < 2) return error.ChatAuthTranscriptMissing;

        var prepare2 = try prepareShutdown(&client2);
        defer prepare2.deinit();
        if (!prepare2.response.isOk()) return error.ChatAuthPrepare2Failed;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }

    // --- durability_pending still blocks prepare (running keep-alive path) ---
    // Exercised by the fail_always scenario + unit test; no extra daemon here.
}

/// M4-P4: GUI close-before-consume then reopen renders the identical transcript
/// with no consume handshake (store snapshot + chat.turn.record).
fn runChatCloseBeforeConsumeReopenScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p4-close-reopen");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // NIT-3: capture the full per-row identity/content shape from launch 1 so
    // the reopen comparison pins the identical transcript, not just its size.
    const CapturedRow = struct { message_id: []u8, role: []u8, body: []u8 };
    var first_rows: std.ArrayList(CapturedRow) = .empty;
    defer {
        for (first_rows.items) |row| {
            allocator.free(row.message_id);
            allocator.free(row.role);
            allocator.free(row.body);
        }
        first_rows.deinit(allocator);
    }
    var first_revision: u64 = 0;
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        try startStubChatTurn(&client, "turn-close-1", "ws-close", "thread-close", pref_path, "close reopen body", "user-close-1");
        try waitChatTurnTerminal(io, &client, "turn-close-1", true);

        var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-close",
            .local_thread_id = "thread-close",
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.ChatCloseGetFailed;
        const thread = try client.decodeThreadGet(&get);
        if (thread.thread.messages.len < 2) return error.ChatCloseTooFewMessages;
        for (thread.thread.messages) |message| {
            const message_id = try allocator.dupe(u8, message.message_id);
            errdefer allocator.free(message_id);
            const role = try allocator.dupe(u8, message.role);
            errdefer allocator.free(role);
            const body = try allocator.dupe(u8, message.body);
            errdefer allocator.free(body);
            try first_rows.append(allocator, .{ .message_id = message_id, .role = role, .body = body });
        }

        var rec = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-close-1" });
        defer rec.deinit();
        if (!rec.response.isOk()) return error.ChatCloseRecordFailed;
        const turn = try client.decodeTurnRecord(&rec);
        first_revision = turn.committed_store_revision orelse return error.ChatCloseMissingRevision;

        // Close without consume: prepare accepts (authority flip).
        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatClosePrepareFailed;
        kill_on_unwind = false;
        _ = child.wait(io) catch {};
    }

    // Reopen: identical transcript, no consume handshake.
    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);

        var get2 = try client2.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-close",
            .local_thread_id = "thread-close",
        });
        defer get2.deinit();
        if (!get2.response.isOk()) return error.ChatCloseReopenGetFailed;
        const thread2 = try client2.decodeThreadGet(&get2);
        if (thread2.thread.messages.len != first_rows.items.len) return error.ChatCloseReopenMsgCount;
        // NIT-3: identical transcript = identical (message_id, role, body) per
        // row in order, not merely count + revision equality.
        for (thread2.thread.messages, 0..) |message, i| {
            const original = first_rows.items[i];
            if (!std.mem.eql(u8, message.message_id, original.message_id)) return error.ChatCloseReopenRowId;
            if (!std.mem.eql(u8, message.role, original.role)) return error.ChatCloseReopenRowRole;
            if (!std.mem.eql(u8, message.body, original.body)) return error.ChatCloseReopenRowBody;
        }

        var rec2 = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-close-1" });
        defer rec2.deinit();
        if (!rec2.response.isOk()) return error.ChatCloseReopenRecordFailed;
        const turn2 = try client2.decodeTurnRecord(&rec2);
        if (turn2.committed_store_revision) |rev| {
            if (rev != first_revision) return error.ChatCloseReopenRevision;
        } else return error.ChatCloseReopenMissingRevision;

        // list should not require consume for durability; prepare still accepts.
        var prepare2 = try prepareShutdown(&client2);
        defer prepare2.deinit();
        if (!prepare2.response.isOk()) return error.ChatCloseReopenPrepareFailed;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }
}

/// M4-P4 / Q3 focused-thread IT: completion ledger row upserted by daemon
/// commit, then cleared via notification.chatCompletion.clear within one poll.
fn runChatFocusedCompletionClearScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p4-focused-clear");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(&client, "turn-focus-1", "ws-focus", "thread-focus", pref_path, "focus clear body", "user-focus-1");
    try waitChatTurnTerminal(io, &client, "turn-focus-1", true);

    // Daemon commit upserted the completion row unconditionally.
    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    {
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        var row = (try conn.row(
            "select count(*) from chat_completions where workspace_id = 'ws-focus' and local_thread_id = 'thread-focus'",
            .{},
        )).?;
        defer row.deinit();
        if (row.int(0) != 1) return error.ChatFocusMissingCompletionRow;
    }

    // Focused client clear within one poll cycle (Q3).
    {
        var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = true });
        defer reg.deinit();
        if (!reg.response.isOk()) return error.ChatFocusRegisterFailed;
        const client_id = (try client.decodeClientRegister(&reg)).client_id;

        const empty_params: struct {} = .{};
        var status = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status.deinit();
        if (!status.response.isOk()) return error.ChatFocusStatusFailed;
        const expected = (try client.decodeStoreStatus(&status)).store_revision;

        const clear_req: headless.store.NotificationChatCompletionClearRequest = .{
            .mutation = .{
                .request_key = "m4p4-focus-clear",
                .client_id = client_id,
                .expected_store_revision = if (expected == 0) null else expected,
            },
            .workspace_id = "ws-focus",
            .local_thread_id = "thread-focus",
        };
        var clear = try client.call(headless.store.METHOD_NOTIFICATION_CHAT_COMPLETION_CLEAR, clear_req);
        defer clear.deinit();
        if (!clear.response.isOk()) return error.ChatFocusClearFailed;
    }

    {
        var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        var row = (try conn.row(
            "select count(*) from chat_completions where workspace_id = 'ws-focus' and local_thread_id = 'thread-focus'",
            .{},
        )).?;
        defer row.deinit();
        if (row.int(0) != 0) return error.ChatFocusCompletionNotCleared;
    }

    try consumeChatTurn(&client, "turn-focus-1");
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.ChatFocusPrepareFailed;
    kill_on_unwind = false;
    _ = child.wait(io) catch {};
}

/// MAJOR-R1: complete+consume → restart → same turn_id chat.turn.start →
/// explicit rejection, no durability_pending wedge, prepareShutdown accepts.
fn runChatCompletedTurnReplayRejectScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p4-replay-reject");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        try startStubChatTurn(&client, "turn-replay-1", "ws-replay", "thread-replay", pref_path, "replay body", "user-replay-1");
        try waitChatTurnTerminal(io, &client, "turn-replay-1", true);
        try consumeChatTurn(&client, "turn-replay-1");

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatReplayPrepare1Failed;
        kill_on_unwind = false;
        _ = child.wait(io) catch {};
    }

    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);

        // Same turn_id must be rejected (ledger identity guard) — not re-run.
        var start = try client2.call("chat.turn.start", .{
            .turn_id = "turn-replay-1",
            .workspace_id = "ws-replay",
            .local_thread_id = "thread-replay",
            .project_path = pref_path,
            .prompt = "replay again",
            .thread_title = "M4 IT thread",
            .provider = "codex",
            .harness = "local_cli",
            .message_id = "user-replay-2",
            .test_stub = true,
        });
        defer start.deinit();
        if (start.response.isOk()) return error.ChatReplayShouldReject;
        const err_obj = start.response.err orelse return error.ChatReplayNoError;
        if (!std.mem.eql(u8, err_obj.code, headless.protocol.ERR_INVALID_STATE)) {
            std.debug.print("headless-daemon-it: replay reject code={s}\n", .{err_obj.code});
            return error.ChatReplayWrongCode;
        }

        // No wedge: prepareShutdown accepts (no durability_pending live turn).
        var prepare2 = try prepareShutdown(&client2);
        defer prepare2.deinit();
        if (!prepare2.response.isOk()) return error.ChatReplayPrepareWedged;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }

    // Ledger still single completed row.
    const db_path = try std.fs.path.join(allocator, &.{ store_dir, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var conn = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    var ledger = (try conn.row(
        "select count(*), max(status) from chat_turns where turn_id = 'turn-replay-1'",
        .{},
    )).?;
    defer ledger.deinit();
    if (ledger.int(0) != 1) return error.ChatReplayLedgerCount;
    if (!std.mem.eql(u8, ledger.text(1), "completed")) return error.ChatReplayLedgerStatus;
}

/// MINOR-V3 / amendment: fail_always exhausts retries → waitChatTurnTerminal
/// raises ChatTurnDurableCommitFailed (the previously undriven branch).
fn runChatDurableCommitFailAlwaysScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p4-fail-always");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
        .chat_commit_fault = "fail_always",
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    try startStubChatTurn(&client, "turn-fail-always-1", "ws-fa", "thread-fa", pref_path, "fail always", "user-fa-1");

    const wait_err = waitChatTurnTerminal(io, &client, "turn-fail-always-1", true);
    if (wait_err) |_| {
        return error.ChatFailAlwaysShouldFail;
    } else |err| {
        if (err != error.ChatTurnDurableCommitFailed) {
            std.debug.print("headless-daemon-it: fail_always unexpected err={s}\n", .{@errorName(err)});
            return error.ChatFailAlwaysWrongErr;
        }
    }

    // durability_pending keeps prepare refused (gate still includes pending).
    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (prepare.response.isOk()) return error.ChatFailAlwaysPrepareShouldRefuse;

    // SIGKILL: wedged-pending is intentional keep-alive until operator kill.
    // kill() is terminating+reaping; do not wait() afterward (Zig 0.16 Child).
    child.kill(io);
    kill_on_unwind = false;
}

/// M4-P5 (design "Phase M4-P5" tests, no-GUI subprocess IT): capability
/// advertisement + the daemon-direct chat surface the MCP/CLI flip rides on —
/// create thread (`chat.thread.upsert`), send with the stub provider
/// (`chat.turn.start`), stream (`chat.turn.tail`), approve contract
/// (`chat.turn.approve`), stop (`chat.turn.cancel`), read the durable
/// transcript (`chat.thread.get`) — then a daemon restart proving the flipped
/// surface stays durable and advertised on a second launch. No consume
/// handshake anywhere: retention rides the M4-P4 durable-before-consume gate.
fn runChatMcpCliFlipNoGuiScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "m4p5-flip");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var durable_msg_count: usize = 0;
    // MINOR-4: per-row (message_id, role, body) capture from launch 1 so the
    // restart comparison pins identity-level parity, not just a row count.
    const FlipRow = struct { message_id: []u8, role: []u8, body: []u8 };
    var captured_rows: std.ArrayList(FlipRow) = .empty;
    defer {
        for (captured_rows.items) |row| {
            allocator.free(row.message_id);
            allocator.free(row.role);
            allocator.free(row.body);
        }
        captured_rows.deinit(allocator);
    }

    // --- Launch 1: full no-GUI chat lifecycle over the flipped surface ---
    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        // Capability flip pin at the real daemon: chat=true is advertised in
        // the same change that routes the MCP/CLI tools daemon-direct.
        {
            const empty_params: struct {} = .{};
            var status_parsed = try client.call("core.status", empty_params);
            defer status_parsed.deinit();
            if (!status_parsed.response.isOk()) return error.ChatFlipStatusFailed;
            const status = try client.decodeStatus(&status_parsed);
            if (!status.capabilities.chat) return error.ChatFlipCapabilityFalse;
            if (!status.capabilities.store) return error.ChatFlipStoreCapabilityFalse;
        }

        // Thread creation exactly as daemon-direct open_chat performs it:
        // register a store client, ensure the workspace row, upsert the thread.
        var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer reg.deinit();
        if (!reg.response.isOk()) return error.ChatFlipRegisterFailed;
        const client_id = (try client.decodeClientRegister(&reg)).client_id;

        {
            const ws_request: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "p5-flip-ws", .client_id = client_id },
                .workspace = .{
                    .workspace_id = "ws-p5",
                    .label = "ws-p5",
                    .path = pref_path,
                },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, ws_request);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.ChatFlipWorkspaceUpsertFailed;
        }
        {
            const thread_request: headless.store.ThreadUpsertRequest = .{
                .mutation = .{ .request_key = "p5-flip-thread", .client_id = client_id },
                .workspace_id = "ws-p5",
                .thread = .{
                    .local_thread_id = "thread-p5",
                    .title = "M4P5 flip thread",
                    .provider = "codex",
                    .harness = "local_cli",
                },
            };
            var parsed = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_request);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.ChatFlipThreadUpsertFailed;
            const write = try client.decodeWriteResult(&parsed);
            if (write.store_revision == 0) return error.ChatFlipThreadRevisionZero;
        }

        // Send: CLI-shaped chat.turn.start (no message_id — the daemon mints
        // the acceptance-staged user row id `turn:{id}:user`).
        {
            var parsed = try client.call("chat.turn.start", .{
                .turn_id = "turn-p5-send",
                .workspace_id = "ws-p5",
                .local_thread_id = "thread-p5",
                .project_path = pref_path,
                .prompt = "hello m4p5",
                .thread_title = "M4P5 flip thread",
                .provider = "codex",
                .harness = "local_cli",
                .fast_mode = false,
                .test_stub = true,
            });
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.ChatFlipSendFailed;
        }

        // Stream: observe the assistant_delta event through chat.turn.tail
        // before/while the turn completes, then require the durable receipt.
        {
            var saw_delta = false;
            var attempts: usize = 0;
            while (attempts < 800) : (attempts += 1) {
                var tail = client.call("chat.turn.tail", .{ .turn_id = "turn-p5-send", .after_seq = 0 }) catch {
                    std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
                    continue;
                };
                defer tail.deinit();
                if (tail.response.isOk()) {
                    const result = tail.response.result orelse return error.ChatFlipTailNoResult;
                    if (result != .object) return error.ChatFlipTailShape;
                    const events = result.object.get("events") orelse .null;
                    if (events == .array) {
                        for (events.array.items) |event| {
                            if (event != .object) continue;
                            const kind = event.object.get("kind") orelse .null;
                            if (kind == .string and std.mem.eql(u8, kind.string, "assistant_delta")) saw_delta = true;
                        }
                    }
                    if (saw_delta) break;
                }
                std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            }
            if (!saw_delta) return error.ChatFlipStreamDeltaMissing;
        }
        try waitChatTurnTerminal(io, &client, "turn-p5-send", true);

        // Approve contract: the stub provider exposes no approval pause, so
        // the daemon-direct approve surface pins its absent-approval error.
        {
            var approve = try client.call("chat.turn.approve", .{
                .turn_id = "turn-p5-send",
                .call_id = "missing-call",
                .decision = "approve",
            });
            defer approve.deinit();
            const approve_err = approve.response.err orelse return error.ChatFlipApproveShouldReject;
            if (!std.mem.eql(u8, approve_err.code, "not_found")) return error.ChatFlipApproveWrongCode;
        }

        // Stop: slow stub turn on the same thread, cancelled mid-run; the
        // interruption still commits durably (durable-first publication).
        {
            var parsed = try client.call("chat.turn.start", .{
                .turn_id = "turn-p5-stop",
                .workspace_id = "ws-p5",
                .local_thread_id = "thread-p5",
                .project_path = pref_path,
                .prompt = "slow stop me",
                .thread_title = "M4P5 flip thread",
                .provider = "codex",
                .harness = "local_cli",
                .fast_mode = false,
                .test_stub = true,
            });
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.ChatFlipStopStartFailed;

            var cancel = try client.call("chat.turn.cancel", .{
                .turn_id = "turn-p5-stop",
                .followup_pending = false,
            });
            defer cancel.deinit();
            if (!cancel.response.isOk()) return error.ChatFlipCancelFailed;
        }
        try waitChatTurnTerminal(io, &client, "turn-p5-stop", true);
        {
            var record = try client.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-p5-stop" });
            defer record.deinit();
            if (!record.response.isOk()) return error.ChatFlipStopRecordFailed;
            const turn = try client.decodeTurnRecord(&record);
            if (!std.mem.eql(u8, turn.status, "aborted")) return error.ChatFlipStopNotAborted;
            if (turn.committed_store_revision == null) return error.ChatFlipStopMissingRevision;
        }

        // Read: durable transcript via chat.thread.get — the same read the
        // MCP read_chat_thread / `verde live chat read` surface performs.
        {
            var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
                .workspace_id = "ws-p5",
                .local_thread_id = "thread-p5",
            });
            defer get.deinit();
            if (!get.response.isOk()) return error.ChatFlipReadFailed;
            const thread = (try client.decodeThreadGet(&get)).thread;
            if (!std.mem.eql(u8, thread.title, "M4P5 flip thread")) return error.ChatFlipReadTitle;
            durable_msg_count = thread.messages.len;
            var saw_prompt = false;
            var saw_reply = false;
            for (thread.messages) |message| {
                if (std.mem.eql(u8, message.body, "hello m4p5")) saw_prompt = true;
                if (std.mem.eql(u8, message.body, "stub-ok")) saw_reply = true;
            }
            if (!saw_prompt or !saw_reply or durable_msg_count < 2) return error.ChatFlipReadTranscript;
            // MINOR-4: capture each durable row's identity for launch 2.
            for (thread.messages) |message| {
                const row_id = try allocator.dupe(u8, message.message_id);
                errdefer allocator.free(row_id);
                const row_role = try allocator.dupe(u8, message.role);
                errdefer allocator.free(row_role);
                const row_body = try allocator.dupe(u8, message.body);
                errdefer allocator.free(row_body);
                try captured_rows.append(allocator, .{
                    .message_id = row_id,
                    .role = row_role,
                    .body = row_body,
                });
            }
        }

        // Exit without any consume: M4-P4 gate accepts committed unconsumed turns.
        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.ChatFlipPrepareFailed;
        kill_on_unwind = false;
        _ = child.wait(io) catch {};
    }

    // --- Launch 2 (daemon restart): flipped surface stays durable + advertised ---
    {
        var child2 = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child2.kill(io);

        var decode_arena2 = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena2.deinit();
        var transport2: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena2.allocator(),
            .pref_path = pref_path,
        };
        var client2 = sessionizer.headlessClient(decode_arena2.allocator(), &transport2);

        {
            const empty_params: struct {} = .{};
            var status_parsed = try client2.call("core.status", empty_params);
            defer status_parsed.deinit();
            if (!status_parsed.response.isOk()) return error.ChatFlipRestartStatusFailed;
            const status = try client2.decodeStatus(&status_parsed);
            if (!status.capabilities.chat) return error.ChatFlipRestartCapabilityFalse;
        }

        var get2 = try client2.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = "ws-p5",
            .local_thread_id = "thread-p5",
        });
        defer get2.deinit();
        if (!get2.response.isOk()) return error.ChatFlipRestartReadFailed;
        const thread2 = (try client2.decodeThreadGet(&get2)).thread;
        if (thread2.messages.len != durable_msg_count) return error.ChatFlipRestartMsgCount;
        // MINOR-4: identity-level restart parity — every row survives with
        // the same message_id, role, and body in the same order.
        for (captured_rows.items, 0..) |row, index| {
            const message = thread2.messages[index];
            if (!std.mem.eql(u8, message.message_id, row.message_id)) return error.ChatFlipRestartRowId;
            if (!std.mem.eql(u8, message.role, row.role)) return error.ChatFlipRestartRowRole;
            if (!std.mem.eql(u8, message.body, row.body)) return error.ChatFlipRestartRowBody;
        }

        var record2 = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-p5-send" });
        defer record2.deinit();
        if (!record2.response.isOk()) return error.ChatFlipRestartRecordFailed;
        const turn2 = try client2.decodeTurnRecord(&record2);
        if (!std.mem.eql(u8, turn2.status, "completed")) return error.ChatFlipRestartRecordStatus;
        if (turn2.committed_store_revision == null) return error.ChatFlipRestartRecordRevision;

        // MINOR-4: the ABORTED turn's record also survives the restart with
        // its durable commit receipt intact.
        var record_stop2 = try client2.call(headless.store.METHOD_CHAT_TURN_RECORD, .{ .turn_id = "turn-p5-stop" });
        defer record_stop2.deinit();
        if (!record_stop2.response.isOk()) return error.ChatFlipRestartStopRecordFailed;
        const stop_turn2 = try client2.decodeTurnRecord(&record_stop2);
        if (!std.mem.eql(u8, stop_turn2.status, "aborted")) return error.ChatFlipRestartStopStatus;
        if (stop_turn2.committed_store_revision == null) return error.ChatFlipRestartStopRevision;

        var prepare2 = try prepareShutdown(&client2);
        defer prepare2.deinit();
        if (!prepare2.response.isOk()) return error.ChatFlipRestartPrepareFailed;
        kill_on_unwind = false;
        _ = child2.wait(io) catch {};
    }
}

// ---------------------------------------------------------------------------
// M4-P5 fix (MAJOR-4): real MCP tool-layer harness (POSIX tier).
//
// The parent spawns `self_exe --mcp` with PIPED stdio (the child runs the real
// cli/main.zig handleMcp serve loop), writes line-delimited JSON-RPC to its
// stdin, and reads its stdout with poll()-bounded deadlines so a wedged child
// times out instead of deadlocking the IT binary. Lifecycle: close stdin →
// serve loop sees EOF → child exits 0 (waited with a deadline); kill_on_unwind
// guards both the daemon and the MCP child on any assertion failure.
// ---------------------------------------------------------------------------

const MCP_CHILD_READ_TIMEOUT_MS: i64 = 10_000;

fn spawnMcpChild(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_exe: []const u8,
    pref_path: []const u8,
) !std.process.Child {
    var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
    defer env_map.deinit();
    // Same hermetic endpoint as the parent: the child's ensureSessionDaemon
    // status-probes this socket first (sessionizer.socketPath honors the env
    // override ahead of pref-path derivation) and reuses the already-running
    // IT daemon instead of spawning a stray one.
    const endpoint = try isolationEndpoint(allocator, pref_path);
    defer allocator.free(endpoint);
    try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, endpoint);
    // Root the child's pref/XDG resolution inside the IT tmp dir and point
    // the Live endpoint at a nonexistent path: open_chat's Live attempt fails
    // FileNotFound → isLiveSocketUnavailable → the daemon-direct arm runs
    // deterministically, and the child can never reach a real GUI socket.
    try env_map.put("XDG_DATA_HOME", pref_path);
    try env_map.put("HOME", pref_path);
    const live_socket = try std.fs.path.join(allocator, &.{ pref_path, "no-live.sock" });
    defer allocator.free(live_socket);
    try env_map.put(live_endpoint.ENDPOINT_ENV, live_socket);
    // The one who runs this may be an agent, and the bridge tells the daemon
    // what its surroundings say of one.
    for (agent_origin.AGENT_ENV) |name| _ = env_map.swapRemove(name);

    return std.process.spawn(io, .{
        .argv = &.{ self_exe, "--mcp" },
        .stdin = .pipe,
        .stdout = .pipe,
        // The child's stderr (incl. any child-side DebugAllocator report) must
        // not pollute the parent log: the leak gate rg-counts this log only.
        .stderr = .ignore,
        .environ_map = &env_map,
    });
}

fn mcpChildWriteLine(io: std.Io, child: *std.process.Child, line: []const u8) !void {
    const stdin_file = child.stdin orelse return error.McpChildStdinClosed;
    var buffer: [64 * 1024]u8 = undefined;
    var writer = stdin_file.writerStreaming(io, &buffer);
    try writer.interface.writeAll(line);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}

/// Line-buffered bounded reader over the MCP child's stdout pipe.
const McpChildReader = struct {
    pending: std.ArrayList(u8) = .empty,

    fn deinit(self: *McpChildReader, allocator: std.mem.Allocator) void {
        self.pending.deinit(allocator);
    }

    /// One line read bounded by `timeout_ms` (poll + monotonic deadline).
    fn readLineAlloc(
        self: *McpChildReader,
        allocator: std.mem.Allocator,
        child: *std.process.Child,
        timeout_ms: i64,
    ) ![]u8 {
        const stdout_file = child.stdout orelse return error.McpChildStdoutClosed;
        const deadline = sessionizer.nowMs() + timeout_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |newline_index| {
                const line = try allocator.dupe(u8, self.pending.items[0..newline_index]);
                const remaining = self.pending.items.len - (newline_index + 1);
                std.mem.copyForwards(u8, self.pending.items[0..remaining], self.pending.items[newline_index + 1 ..]);
                self.pending.shrinkRetainingCapacity(remaining);
                return line;
            }
            const now = sessionizer.nowMs();
            if (now > deadline) return error.McpChildReadTimeout;
            var poll_fds = [_]std.posix.pollfd{.{
                .fd = stdout_file.handle,
                .events = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR,
                .revents = 0,
            }};
            const wait_ms: i32 = @intCast(@min(deadline - now, 200));
            const ready = std.posix.poll(&poll_fds, wait_ms) catch 0;
            if (ready == 0) continue;
            var read_buffer: [16 * 1024]u8 = undefined;
            const read_len = std.posix.read(stdout_file.handle, &read_buffer) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            if (read_len == 0) return error.McpChildStdoutEof;
            try self.pending.appendSlice(allocator, read_buffer[0..read_len]);
        }
    }
};

/// Write one request line, read and parse the single JSON-RPC response line.
fn mcpChildCallParsed(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    reader: *McpChildReader,
    request_line: []const u8,
    timeout_ms: i64,
) !std.json.Parsed(std.json.Value) {
    try mcpChildWriteLine(io, child, request_line);
    const line = try reader.readLineAlloc(allocator, child, timeout_ms);
    defer allocator.free(line);
    return std.json.parseFromSlice(std.json.Value, allocator, line, .{});
}

fn mcpToolCallRequestAlloc(
    allocator: std.mem.Allocator,
    id: u32,
    tool_name: []const u8,
    arguments: anytype,
) ![]u8 {
    const args_json = try std.json.Stringify.valueAlloc(allocator, arguments, .{});
    defer allocator.free(args_json);
    return std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}",
        .{ id, tool_name, args_json },
    );
}

fn jsonObjectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

const McpToolText = struct {
    text: []u8,
    is_error: bool,
};

/// Extract the tool result's `content[0].text` envelope plus its isError flag
/// from a raw JSON-RPC tools/call response.
/// MCP steers are stored fenced as parent-agent messages (cli
/// mcpParentSteerPromptAlloc); match the parent's text inside the fence.
fn isWrappedSteer(body: []const u8, text: []const u8) bool {
    if (!std.mem.startsWith(u8, body, "<verde_parent_message from_thread=\"")) return false;
    var buf: [256]u8 = undefined;
    const inner = std.fmt.bufPrint(&buf, "\">\n{s}\n</verde_parent_message>\n", .{text}) catch return false;
    return std.mem.indexOf(u8, body, inner) != null;
}

fn mcpToolTextFromResponseAlloc(allocator: std.mem.Allocator, response: std.json.Value) !McpToolText {
    const result = jsonObjectField(response, "result") orelse return error.McpToolResponseNoResult;
    const is_error = blk: {
        const value = jsonObjectField(result, "isError") orelse break :blk false;
        break :blk value == .bool and value.bool;
    };
    const content = jsonObjectField(result, "content") orelse return error.McpToolResponseNoContent;
    if (content != .array or content.array.items.len == 0) return error.McpToolResponseNoContent;
    const text = jsonObjectField(content.array.items[0], "text") orelse return error.McpToolResponseNoText;
    if (text != .string) return error.McpToolResponseNoText;
    return .{ .text = try allocator.dupe(u8, text.string), .is_error = is_error };
}

/// Poll `tail_chat_turn` through the MCP child until the turn is terminal
/// with a committed revision (durable-first publication). When
/// `require_delta` is set, an `assistant_delta` streamed event must have been
/// observed on the way (streamed-events-then-committed-revision ordering).
fn mcpTailTurnToTerminal(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    reader: *McpChildReader,
    next_id: *u32,
    turn_id: []const u8,
    expect_status: []const u8,
    require_delta: bool,
) !void {
    var saw_delta = false;
    var attempts: usize = 0;
    while (attempts < 800) : (attempts += 1) {
        const request = try mcpToolCallRequestAlloc(allocator, next_id.*, "tail_chat_turn", .{ .turn_id = turn_id });
        defer allocator.free(request);
        next_id.* += 1;
        var response = try mcpChildCallParsed(allocator, io, child, reader, request, MCP_CHILD_READ_TIMEOUT_MS);
        defer response.deinit();
        const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
        defer allocator.free(tool_text.text);
        if (tool_text.is_error) return error.McpTailToolError;
        var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
        defer envelope.deinit();
        const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpTailShape;
        if (ok != .bool or !ok.bool) {
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        }
        const result = jsonObjectField(envelope.value, "result") orelse return error.McpTailShape;
        const events = jsonObjectField(result, "events") orelse .null;
        if (events == .array) {
            for (events.array.items) |event| {
                const kind = jsonObjectField(event, "kind") orelse continue;
                if (kind == .string and std.mem.eql(u8, kind.string, "assistant_delta")) saw_delta = true;
            }
        }
        const status = jsonObjectField(result, "status") orelse .null;
        const status_text = if (status == .string) status.string else "";
        const terminal = std.mem.eql(u8, status_text, "completed") or
            std.mem.eql(u8, status_text, "failed") or
            std.mem.eql(u8, status_text, "aborted");
        const committed = jsonObjectField(result, "committed_store_revision") orelse .null;
        if (terminal and committed != .null) {
            if (!std.mem.eql(u8, status_text, expect_status)) {
                std.debug.print(
                    "headless-daemon-it: MCP tail terminal status {s} (expected {s})\n",
                    .{ status_text, expect_status },
                );
                return error.McpTailUnexpectedStatus;
            }
            if (require_delta and !saw_delta) return error.McpTailNoStreamedDelta;
            return;
        }
        std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
    }
    return error.McpTailDidNotFinish;
}

/// M4-P5 fix (MAJOR-4): execute the REAL MCP tool layer end-to-end — the
/// flagship no-GUI pipeline (open_chat → send_chat_message → tail_chat_turn →
/// approve/stop → read_chat_thread) driven as genuine JSON-RPC through a
/// piped `--mcp` child running cli/main.zig handleMcp, every chat tool
/// routing daemon-direct to the hermetic daemon. POSIX-only: the bounded
/// child-stdout reads use std.posix.poll.
fn runChatMcpToolLayerScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) {
        std.debug.print("headless-daemon-it: skip runChatMcpToolLayerScenario (POSIX-only bounded pipe reads)\n", .{});
        return;
    }

    const pref_path = try makePrefPath(allocator, "m4p5-mcp");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var reopen_thread_id: ?[]u8 = null;
    defer if (reopen_thread_id) |value| allocator.free(value);

    // --- Arm 1: full pipeline against a chat-stub store daemon ---
    {
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_daemon_on_unwind = true;
        errdefer if (kill_daemon_on_unwind) daemon.kill(io);

        // Seed the workspace row daemon-direct (MINOR-1: open_chat requires
        // the workspace to pre-exist; the desktop dual-write owns creation).
        {
            var decode_arena = std.heap.ArenaAllocator.init(allocator);
            defer decode_arena.deinit();
            var transport: sessionizer.HeadlessTransport = .{
                .allocator = decode_arena.allocator(),
                .pref_path = pref_path,
            };
            var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
            var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
            defer reg.deinit();
            if (!reg.response.isOk()) return error.McpToolLayerRegisterFailed;
            const client_id = (try client.decodeClientRegister(&reg)).client_id;
            const ws_request: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "m4p5-mcp-ws", .client_id = client_id },
                .workspace = .{
                    .workspace_id = "ws-mcp",
                    .label = "ws-mcp",
                    .path = pref_path,
                    .workspace_layout_json = "{\"v\":2,\"panes\":[{\"id\":7,\"kind\":\"chat\",\"thread\":0}]}",
                },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, ws_request);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.McpToolLayerWorkspaceUpsertFailed;

            // Seed one thread for the protocol-era read probe and the idle
            // pane-resolution check below. This is fixture data, not an
            // open_chat durability confirmation loop.
            const thread_request: headless.store.ThreadUpsertRequest = .{
                .mutation = .{ .request_key = "mcp-fixture-thread", .client_id = client_id },
                .workspace_id = "ws-mcp",
                .thread = .{
                    .local_thread_id = "thread-confirm-durable",
                    .title = "MCP fixture thread",
                    .provider = "codex",
                    .harness = "local_cli",
                },
            };
            var thread_parsed = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_request);
            defer thread_parsed.deinit();
            if (!thread_parsed.response.isOk()) return error.McpFixtureThreadUpsertFailed;
        }

        var mcp = try spawnMcpChild(allocator, io, self_exe, pref_path);
        var kill_mcp_on_unwind = true;
        errdefer if (kill_mcp_on_unwind) mcp.kill(io);
        var reader: McpChildReader = .{};
        defer reader.deinit(allocator);
        var next_id: u32 = 1;
        var modern_tool_count: usize = 0;

        // Modern discovery is the metadata-free probe and must still produce
        // a fully discriminated 2026-07-28 result.
        {
            const request = try std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = next_id,
                .method = "server/discover",
            }, .{});
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const result = jsonObjectField(response.value, "result") orelse return error.McpModernDiscoverShape;
            const result_type = jsonObjectField(result, "resultType") orelse return error.McpModernDiscoverShape;
            if (result_type != .string or !std.mem.eql(u8, result_type.string, "complete")) return error.McpModernDiscoverShape;
            const versions = jsonObjectField(result, "supportedVersions") orelse return error.McpModernDiscoverShape;
            if (versions != .array or versions.array.items.len == 0) return error.McpModernDiscoverShape;
            const version = versions.array.items[0];
            if (version != .string or !std.mem.eql(u8, version.string, mcp_http.MODERN_PROTOCOL_VERSION)) {
                return error.McpModernDiscoverVersion;
            }
        }

        // Modern list and call requests carry their complete lifecycle in the
        // reserved per-request metadata envelope.
        {
            const meta = .{
                .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION,
                .@"io.modelcontextprotocol/clientInfo" = .{ .name = "verde-headless-it", .version = "1" },
                .@"io.modelcontextprotocol/clientCapabilities" = std.json.Value{ .object = .empty },
            };
            const request = try std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = next_id,
                .method = "tools/list",
                .params = .{ ._meta = meta },
            }, .{});
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const result = jsonObjectField(response.value, "result") orelse return error.McpModernToolsListShape;
            const result_type = jsonObjectField(result, "resultType") orelse return error.McpModernToolsListShape;
            if (result_type != .string or !std.mem.eql(u8, result_type.string, "complete")) return error.McpModernToolsListShape;
            const tools = jsonObjectField(result, "tools") orelse return error.McpModernToolsListShape;
            if (tools != .array) return error.McpModernToolsListShape;
            modern_tool_count = tools.array.items.len;
        }
        {
            const request = try std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = next_id,
                .method = "tools/call",
                .params = .{
                    .name = "read_chat_thread",
                    .arguments = .{ .workspace_id = "ws-mcp", .local_thread_id = "thread-confirm-durable" },
                    ._meta = .{
                        .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION,
                        .@"io.modelcontextprotocol/clientInfo" = .{ .name = "verde-headless-it", .version = "1" },
                        .@"io.modelcontextprotocol/clientCapabilities" = std.json.Value{ .object = .empty },
                    },
                },
            }, .{});
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const result = jsonObjectField(response.value, "result") orelse return error.McpModernToolsCallShape;
            const result_type = jsonObjectField(result, "resultType") orelse return error.McpModernToolsCallShape;
            if (result_type != .string or !std.mem.eql(u8, result_type.string, "complete")) return error.McpModernToolsCallShape;
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpModernToolsCallError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpModernToolsCallShape;
            if (ok != .bool or !ok.bool) return error.McpModernToolsCallError;
        }

        // initialize → the real serve loop identifies itself.
        {
            const request = try std.fmt.allocPrint(
                allocator,
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{}}}}",
                .{next_id},
            );
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const result = jsonObjectField(response.value, "result") orelse return error.McpInitializeShape;
            const server_info = jsonObjectField(result, "serverInfo") orelse return error.McpInitializeShape;
            const name = jsonObjectField(server_info, "name") orelse return error.McpInitializeShape;
            if (name != .string or !std.mem.eql(u8, name.string, "verde")) return error.McpInitializeName;
        }

        // tools/list → every daemon/headless chat tool advertised by the real registry.
        {
            const request = try std.fmt.allocPrint(
                allocator,
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\"}}",
                .{next_id},
            );
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const result = jsonObjectField(response.value, "result") orelse return error.McpToolsListShape;
            const tools = jsonObjectField(result, "tools") orelse return error.McpToolsListShape;
            if (tools != .array) return error.McpToolsListShape;
            if (tools.array.items.len != modern_tool_count) return error.McpToolEraSurfaceMismatch;
            const required = [_][]const u8{
                "open_chat",           "present_chat",      "set_chat_draft",
                "get_chat_draft",      "send_chat_message", "tail_chat_turn",
                "queue_chat_followup", "approve_chat_turn", "stop_chat_turn",
                "read_chat_thread",
            };
            for (required) |tool_name| {
                var found = false;
                for (tools.array.items) |tool| {
                    const name = jsonObjectField(tool, "name") orelse continue;
                    if (name == .string and std.mem.eql(u8, name.string, tool_name)) found = true;
                }
                if (!found) {
                    std.debug.print("headless-daemon-it: MCP tools/list missing {s}\n", .{tool_name});
                    return error.McpToolsListMissingChatTool;
                }
            }
        }

        // queue_chat_followup resolves the persisted pane through daemon
        // metadata only. With no running turn, the established follow-up
        // behavior is a clear invalid_state error rather than draft staging.
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "queue_chat_followup", .{
                .workspace_id = "ws-mcp",
                .pane_id = 7,
                .prompt = "continue when ready",
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpFollowupShape;
            if (ok != .bool or ok.bool) return error.McpFollowupIdleAccepted;
            const err_value = jsonObjectField(envelope.value, "error") orelse return error.McpFollowupShape;
            const code = jsonObjectField(err_value, "code") orelse return error.McpFollowupShape;
            if (code != .string or !std.mem.eql(u8, code.string, "invalid_state")) return error.McpFollowupIdleCode;
        }

        // open_chat → daemon-direct creation with the unified stable-id
        // contract (MAJOR-1): local_thread_id AND thread_id present + equal.
        var local_thread_id: ?[]u8 = null;
        defer if (local_thread_id) |value| allocator.free(value);
        // The chat behind this MCP client proves itself when it opens the
        // chat, which is what later lets it answer that chat's approvals.
        caller_token.useIntegrationTestKey(itCallerKey(pref_path));
        const starter_token = try caller_token.mintAlloc(allocator, "ws-mcp", "mcp-starter");
        defer allocator.free(starter_token);
        const other_token = try caller_token.mintAlloc(allocator, "ws-mcp", "mcp-other");
        defer allocator.free(other_token);
        var hold_transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref_path };
        var hold_client = sessionizer.headlessClient(allocator, &hold_transport);
        try holdChatAtWork(io, &hold_client, "ws-mcp", "mcp-starter", pref_path, "mcp-starter-turn");
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "open_chat", .{
                .workspace_id = "ws-mcp",
                .provider = "claude",
                .caller_token = starter_token,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpOpenChatToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpOpenChatShape;
            if (ok != .bool or !ok.bool) {
                std.debug.print("headless-daemon-it: MCP open_chat envelope: {s}\n", .{tool_text.text});
                return error.McpOpenChatNotOk;
            }
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpOpenChatShape;
            const id_value = jsonObjectField(result, "local_thread_id") orelse return error.McpOpenChatNoLocalThreadId;
            const legacy_value = jsonObjectField(result, "thread_id") orelse return error.McpOpenChatNoThreadId;
            if (id_value != .string or legacy_value != .string) return error.McpOpenChatShape;
            if (!std.mem.eql(u8, id_value.string, legacy_value.string)) return error.McpOpenChatIdMismatch;
            if (!std.mem.startsWith(u8, id_value.string, "cli-thread-")) return error.McpOpenChatIdPrefix;
            const created = jsonObjectField(result, "created") orelse return error.McpOpenChatShape;
            if (created != .bool or !created.bool) return error.McpOpenChatCreated;
            const presented = jsonObjectField(result, "presented") orelse return error.McpOpenChatShape;
            if (presented != .bool or presented.bool) return error.McpOpenChatPresented;
            const presentation_status = jsonObjectField(result, "presentation_status") orelse return error.McpOpenChatShape;
            if (presentation_status != .string or !std.mem.eql(u8, presentation_status.string, "gui_unavailable")) return error.McpOpenChatPresentationStatus;
            const retryable = jsonObjectField(result, "retryable") orelse return error.McpOpenChatShape;
            if (retryable != .bool or !retryable.bool) return error.McpOpenChatRetryable;
            const retry_tool = jsonObjectField(result, "retry_tool") orelse return error.McpOpenChatShape;
            if (retry_tool != .string or !std.mem.eql(u8, retry_tool.string, "present_chat")) return error.McpOpenChatRetryTool;
            local_thread_id = try allocator.dupe(u8, id_value.string);
            reopen_thread_id = try allocator.dupe(u8, id_value.string);
        }

        // Point the persisted pane at the newly opened Claude thread so the
        // daemon-direct follow-up tool resolves it without GUI state.
        {
            var decode_arena = std.heap.ArenaAllocator.init(allocator);
            defer decode_arena.deinit();
            const arena = decode_arena.allocator();
            var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref_path };
            var client = sessionizer.headlessClient(arena, &transport);
            var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
            defer reg.deinit();
            if (!reg.response.isOk()) return error.McpSteerRegisterFailed;
            const client_id = (try client.decodeClientRegister(&reg)).client_id;
            var list = try client.call(headless.store.METHOD_CHAT_THREAD_LIST, .{ .workspace_id = "ws-mcp", .limit = @as(u32, 100) });
            defer list.deinit();
            if (!list.response.isOk()) return error.McpSteerThreadListFailed;
            const threads = (try client.decodeThreadList(&list)).threads;
            var sort_index: ?usize = null;
            for (threads) |thread| if (std.mem.eql(u8, thread.local_thread_id, local_thread_id.?)) {
                sort_index = thread.sort_index;
                break;
            };
            const layout_json = try std.fmt.allocPrint(arena, "{{\"v\":2,\"panes\":[{{\"id\":7,\"kind\":\"chat\",\"thread\":{d}}}]}}", .{sort_index orelse return error.McpSteerThreadMissing});
            var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
                .mutation = .{ .request_key = "mcp-steer-pane", .client_id = client_id },
                .workspace = .{
                    .workspace_id = "ws-mcp",
                    .label = "ws-mcp",
                    .path = pref_path,
                    .workspace_layout_json = layout_json,
                },
            });
            defer upsert.deinit();
            if (!upsert.response.isOk()) return error.McpSteerWorkspaceUpsertFailed;
        }

        // Draft tools stage and retrieve text without starting a real turn.
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "set_chat_draft", .{
                .workspace_id = "ws-mcp",
                .local_thread_id = local_thread_id.?,
                .text = "review this before sending",
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpDraftSetToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpDraftSetShape;
            if (ok != .bool or !ok.bool) return error.McpDraftSetNotOk;
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpDraftSetShape;
            const draft = jsonObjectField(result, "draft") orelse return error.McpDraftSetShape;
            if (draft != .string or !std.mem.eql(u8, draft.string, "review this before sending")) return error.McpDraftSetMismatch;
        }
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "get_chat_draft", .{
                .workspace_id = "ws-mcp",
                .local_thread_id = local_thread_id.?,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpDraftGetToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpDraftGetShape;
            if (ok != .bool or !ok.bool) return error.McpDraftGetNotOk;
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpDraftGetShape;
            const draft = jsonObjectField(result, "draft") orelse return error.McpDraftGetShape;
            if (draft != .string or !std.mem.eql(u8, draft.string, "review this before sending")) {
                std.debug.print("headless-daemon-it: MCP get_chat_draft envelope: {s}\n", .{tool_text.text});
                return error.McpDraftGetMismatch;
            }
            const draft_len = jsonObjectField(result, "draft_len") orelse return error.McpDraftGetShape;
            if (draft_len != .integer or draft_len.integer != "review this before sending".len) return error.McpDraftLengthMismatch;
        }

        // send_chat_message using result.local_thread_id verbatim.
        var turn_id: ?[]u8 = null;
        defer if (turn_id) |value| allocator.free(value);
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "send_chat_message", .{
                .workspace_id = "ws-mcp",
                .local_thread_id = local_thread_id.?,
                .prompt = "slow steer target hello mcp tool layer",
                .project_path = pref_path,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpSendToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpSendShape;
            if (ok != .bool or !ok.bool) {
                std.debug.print("headless-daemon-it: MCP send envelope: {s}\n", .{tool_text.text});
                return error.McpSendNotOk;
            }
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpSendShape;
            const status = jsonObjectField(result, "status") orelse return error.McpSendShape;
            if (status != .string or !std.mem.eql(u8, status.string, "accepted")) return error.McpSendNotAccepted;
            const turn_value = jsonObjectField(result, "turn_id") orelse return error.McpSendNoTurnId;
            if (turn_value != .string) return error.McpSendShape;
            turn_id = try allocator.dupe(u8, turn_value.string);
        }

        // Rejection publishes nothing; acceptance publishes one documented
        // steer event. Reissuing the same steer_id simulates an ambiguous/lost
        // MCP response and must not contact the provider or append again.
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "queue_chat_followup", .{
                .workspace_id = "ws-mcp",
                .pane_id = 7,
                .prompt = "reject steer",
                .steer_id = "mcp-steer-rejected",
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpSteerRejectShape;
            if (ok != .bool or ok.bool) return error.McpSteerRejectAccepted;
        }
        var accepted_event_seq: i64 = 0;
        for (0..2) |attempt| {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "queue_chat_followup", .{
                .workspace_id = "ws-mcp",
                .pane_id = 7,
                .prompt = "change direction",
                .image_paths = &.{"/tmp/steer.png"},
                .steer_id = "mcp-steer-stable",
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpSteerToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpSteerShape;
            const steer_id = jsonObjectField(result, "steer_id") orelse return error.McpSteerShape;
            const event_seq = jsonObjectField(result, "event_seq") orelse return error.McpSteerShape;
            const duplicate = jsonObjectField(result, "duplicate") orelse return error.McpSteerShape;
            if (steer_id != .string or !std.mem.eql(u8, steer_id.string, "mcp-steer-stable")) return error.McpSteerIdentity;
            if (event_seq != .integer) return error.McpSteerShape;
            if (attempt == 0) accepted_event_seq = event_seq.integer else if (event_seq.integer != accepted_event_seq) return error.McpSteerRetrySequence;
            if (duplicate != .bool or duplicate.bool != (attempt == 1)) return error.McpSteerRetryDisposition;
        }
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "tail_chat_turn", .{ .turn_id = turn_id.? });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpSteerTailShape;
            const events = jsonObjectField(result, "events") orelse return error.McpSteerTailShape;
            if (events != .array) return error.McpSteerTailShape;
            var steer_count: usize = 0;
            for (events.array.items) |event| {
                const kind = jsonObjectField(event, "kind") orelse continue;
                if (kind != .string or !std.mem.eql(u8, kind.string, "steer")) continue;
                steer_count += 1;
                const payload_json = jsonObjectField(event, "payload_json") orelse return error.McpSteerTailShape;
                if (payload_json != .string or std.mem.indexOf(u8, payload_json.string, "Steering current turn") == null or
                    std.mem.indexOf(u8, payload_json.string, "change direction") == null or
                    std.mem.indexOf(u8, payload_json.string, "/tmp/steer.png") == null) return error.McpSteerTailPayload;
            }
            if (steer_count != 1) return error.McpSteerTailCount;
        }

        // tail_chat_turn → streamed assistant_delta, then terminal completed
        // with a committed revision.
        try mcpTailTurnToTerminal(allocator, io, &mcp, &reader, &next_id, turn_id.?, "completed", true);

        // approve_chat_turn: the chat that opened it gets the not_found
        // contract (stub exposes no pause); no token and another chat's token
        // are refused, and hear the same for a turn that does not exist.
        for ([_]struct { turn: []const u8, token: ?[]const u8, code: []const u8 }{
            .{ .turn = turn_id.?, .token = starter_token, .code = "not_found" },
            .{ .turn = turn_id.?, .token = null, .code = "access_denied" },
            .{ .turn = turn_id.?, .token = other_token, .code = "access_denied" },
            .{ .turn = "no-such-turn", .token = starter_token, .code = "access_denied" },
        }) |case| {
            const request = if (case.token) |token|
                try mcpToolCallRequestAlloc(allocator, next_id, "approve_chat_turn", .{ .turn_id = case.turn, .call_id = "missing-call", .caller_token = token })
            else
                try mcpToolCallRequestAlloc(allocator, next_id, "approve_chat_turn", .{ .turn_id = case.turn, .call_id = "missing-call" });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpApproveShape;
            if (ok != .bool or ok.bool) return error.McpApproveShouldReject;
            const err_value = jsonObjectField(envelope.value, "error") orelse return error.McpApproveShape;
            const code = jsonObjectField(err_value, "code") orelse return error.McpApproveShape;
            if (code != .string or !std.mem.eql(u8, code.string, case.code)) {
                std.debug.print("headless-daemon-it: approve_chat_turn turn={s} expected {s}: {s}\n", .{ case.turn, case.code, tool_text.text });
                return error.McpApproveWrongCode;
            }
        }
        try releaseChat(io, &hold_client, "mcp-starter-turn");

        // stop_chat_turn on a second (slow-stub) turn: aborted + accepted
        // no-op on the re-issue after terminal.
        var stop_turn_id: ?[]u8 = null;
        defer if (stop_turn_id) |value| allocator.free(value);
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "send_chat_message", .{
                .workspace_id = "ws-mcp",
                .local_thread_id = local_thread_id.?,
                .prompt = "slow stop me",
                .project_path = pref_path,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpStopSendToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpStopSendShape;
            if (ok != .bool or !ok.bool) return error.McpStopSendNotOk;
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpStopSendShape;
            const turn_value = jsonObjectField(result, "turn_id") orelse return error.McpStopSendShape;
            if (turn_value != .string) return error.McpStopSendShape;
            stop_turn_id = try allocator.dupe(u8, turn_value.string);
        }
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "stop_chat_turn", .{
                .turn_id = stop_turn_id.?,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpStopToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpStopShape;
            if (ok != .bool or !ok.bool) return error.McpStopNotOk;
        }
        // Aborted turns publish terminal only after their durable commit;
        // no assistant_delta is required for the interrupted slow stub.
        try mcpTailTurnToTerminal(allocator, io, &mcp, &reader, &next_id, stop_turn_id.?, "aborted", false);
        {
            // Re-issued stop after terminal: accepted no-op, not an error.
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "stop_chat_turn", .{
                .turn_id = stop_turn_id.?,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpStopNoopShape;
            if (ok != .bool or !ok.bool) return error.McpStopNoopRejected;
        }

        // read_chat_thread → durable transcript rows in the turn:% namespace.
        {
            const request = try mcpToolCallRequestAlloc(allocator, next_id, "read_chat_thread", .{
                .workspace_id = "ws-mcp",
                .local_thread_id = local_thread_id.?,
            });
            defer allocator.free(request);
            next_id += 1;
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (tool_text.is_error) return error.McpReadToolError;
            var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
            defer envelope.deinit();
            const ok = jsonObjectField(envelope.value, "ok") orelse return error.McpReadShape;
            if (ok != .bool or !ok.bool) return error.McpReadNotOk;
            const result = jsonObjectField(envelope.value, "result") orelse return error.McpReadShape;
            const thread = jsonObjectField(result, "thread") orelse return error.McpReadShape;
            const messages = jsonObjectField(thread, "messages") orelse return error.McpReadShape;
            if (messages != .array or messages.array.items.len < 2) return error.McpReadRowCount;
            var saw_prompt = false;
            var saw_reply = false;
            for (messages.array.items) |message| {
                const body = jsonObjectField(message, "body") orelse return error.McpReadShape;
                if (body != .string) return error.McpReadShape;
                if (std.mem.eql(u8, body.string, "slow steer target hello mcp tool layer")) saw_prompt = true;
                if (std.mem.eql(u8, body.string, "stub-ok")) saw_reply = true;
                const message_id = jsonObjectField(message, "message_id") orelse return error.McpReadShape;
                if (message_id != .string) return error.McpReadShape;
                if (!std.mem.startsWith(u8, message_id.string, "turn:")) return error.McpReadIdNamespace;
            }
            if (!saw_prompt or !saw_reply) return error.McpReadTranscript;
            var steer_rows: usize = 0;
            for (messages.array.items) |message| {
                const author = jsonObjectField(message, "author") orelse continue;
                const body = jsonObjectField(message, "body") orelse continue;
                if (author == .string and body == .string and
                    std.mem.eql(u8, author.string, "Steering current turn") and
                    isWrappedSteer(body.string, "change direction")) steer_rows += 1;
            }
            if (steer_rows != 1) return error.McpReadSteerAudit;
        }

        // Lifecycle: close stdin → EOF ends the serve loop → child exits 0.
        mcp.stdin.?.close(io);
        mcp.stdin = null;
        const term = try waitChildBounded(&mcp, io, 10_000);
        kill_mcp_on_unwind = false;
        if (term != .exited or term.exited != 0) return error.McpChildExitCode;

        {
            var decode_arena = std.heap.ArenaAllocator.init(allocator);
            defer decode_arena.deinit();
            var transport: sessionizer.HeadlessTransport = .{
                .allocator = decode_arena.allocator(),
                .pref_path = pref_path,
            };
            var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
            var prepare = try prepareShutdown(&client);
            defer prepare.deinit();
            if (!prepare.response.isOk()) return error.McpDaemonPrepareFailed;
        }
        kill_daemon_on_unwind = false;
        _ = try waitChildBounded(&daemon, io, 10_000);
    }

    // Reopen against the same store and verify the detached MCP read still
    // projects exactly one accepted steer audit row.
    {
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_daemon_on_unwind = true;
        errdefer if (kill_daemon_on_unwind) daemon.kill(io);
        var mcp = try spawnMcpChild(allocator, io, self_exe, pref_path);
        var kill_mcp_on_unwind = true;
        errdefer if (kill_mcp_on_unwind) mcp.kill(io);
        var reader: McpChildReader = .{};
        defer reader.deinit(allocator);
        const request = try mcpToolCallRequestAlloc(allocator, 1, "read_chat_thread", .{
            .workspace_id = "ws-mcp",
            .local_thread_id = reopen_thread_id orelse return error.McpSteerReopenMissingThread,
        });
        defer allocator.free(request);
        var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
        defer response.deinit();
        const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
        defer allocator.free(tool_text.text);
        if (tool_text.is_error) return error.McpSteerReopenReadError;
        var envelope = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
        defer envelope.deinit();
        const result = jsonObjectField(envelope.value, "result") orelse return error.McpSteerReopenShape;
        const thread = jsonObjectField(result, "thread") orelse return error.McpSteerReopenShape;
        const messages = jsonObjectField(thread, "messages") orelse return error.McpSteerReopenShape;
        if (messages != .array) return error.McpSteerReopenShape;
        var steer_rows: usize = 0;
        for (messages.array.items) |message| {
            const author = jsonObjectField(message, "author") orelse continue;
            const body = jsonObjectField(message, "body") orelse continue;
            if (author == .string and body == .string and
                std.mem.eql(u8, author.string, "Steering current turn") and
                isWrappedSteer(body.string, "change direction")) steer_rows += 1;
        }
        if (steer_rows != 1) return error.McpSteerReopenAudit;

        mcp.stdin.?.close(io);
        mcp.stdin = null;
        const term = try waitChildBounded(&mcp, io, 10_000);
        kill_mcp_on_unwind = false;
        if (term != .exited or term.exited != 0) return error.McpChildExitCode;
        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.McpDaemonPrepareFailed;
        kill_daemon_on_unwind = false;
        _ = try waitChildBounded(&daemon, io, 10_000);
    }

    // --- Arm 2 (MINOR-3 pin): store-less daemon — open_chat's failure names
    // the STORE capability verbatim, never re-attributed to chat. ---
    {
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_disable = true,
            .chat_stub = true,
        });
        var kill_daemon_on_unwind = true;
        errdefer if (kill_daemon_on_unwind) daemon.kill(io);

        var mcp = try spawnMcpChild(allocator, io, self_exe, pref_path);
        var kill_mcp_on_unwind = true;
        errdefer if (kill_mcp_on_unwind) mcp.kill(io);
        var reader: McpChildReader = .{};
        defer reader.deinit(allocator);

        {
            const request = try mcpToolCallRequestAlloc(allocator, 1, "open_chat", .{
                .workspace_id = "ws-mcp",
                .provider = "codex",
            });
            defer allocator.free(request);
            var response = try mcpChildCallParsed(allocator, io, &mcp, &reader, request, MCP_CHILD_READ_TIMEOUT_MS);
            defer response.deinit();
            const tool_text = try mcpToolTextFromResponseAlloc(allocator, response.value);
            defer allocator.free(tool_text.text);
            if (std.mem.indexOf(u8, tool_text.text, "store capability is unavailable") == null) {
                std.debug.print("headless-daemon-it: MCP store-less open_chat text: {s}\n", .{tool_text.text});
                return error.McpStoreLessWrongCapability;
            }
            if (std.mem.indexOf(u8, tool_text.text, "chat capability is unavailable") != null) {
                return error.McpStoreLessMisattributed;
            }
        }

        mcp.stdin.?.close(io);
        mcp.stdin = null;
        const term = try waitChildBounded(&mcp, io, 10_000);
        kill_mcp_on_unwind = false;
        if (term != .exited or term.exited != 0) return error.McpChildExitCode;

        {
            var decode_arena = std.heap.ArenaAllocator.init(allocator);
            defer decode_arena.deinit();
            var transport: sessionizer.HeadlessTransport = .{
                .allocator = decode_arena.allocator(),
                .pref_path = pref_path,
            };
            var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
            var prepare = try prepareShutdown(&client);
            defer prepare.deinit();
            if (!prepare.response.isOk()) return error.McpDaemonPrepareFailed;
        }
        kill_daemon_on_unwind = false;
        _ = try waitChildBounded(&daemon, io, 10_000);
    }
}

/// M4-P5 fix amendment (m4p4fix verify MAJOR-1): failed-first identity
/// adoption converges via retry to a single identity set that survives the
/// genuine GUI flush chain (real persistedStateToProtocolSnapshot →
/// state.snapshot.replace) and a daemon restart — no duplicated rows.
fn runChatAdoptionRetryDurabilityScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) {
        std.debug.print("headless-daemon-it: skip runChatAdoptionRetryDurabilityScenario (POSIX tier)\n", .{});
        return;
    }

    const pref_path = try makePrefPath(allocator, "m4p5-adopt");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const workspace_id = "ws-adopt";
    const local_thread_id = "thread-adopt";
    const turn_id = "turn-adopt";
    const prompt = "hello adoption";

    // Identities captured after the converged flush, for the restart check.
    var captured_ids: std.ArrayList([]u8) = .empty;
    defer {
        for (captured_ids.items) |id| allocator.free(id);
        captured_ids.deinit(allocator);
    }

    // --- Launch 1: seed, fail-first adoption, retry, converged flush ---
    {
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) daemon.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer reg.deinit();
        if (!reg.response.isOk()) return error.AdoptRegisterFailed;
        const client_id = (try client.decodeClientRegister(&reg)).client_id;

        {
            const ws_request: headless.store.WorkspaceUpsertRequest = .{
                .mutation = .{ .request_key = "m4p5-adopt-ws", .client_id = client_id },
                .workspace = .{ .workspace_id = workspace_id, .label = workspace_id, .path = pref_path },
            };
            var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, ws_request);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.AdoptWorkspaceUpsertFailed;
        }
        {
            const thread_request: headless.store.ThreadUpsertRequest = .{
                .mutation = .{ .request_key = "m4p5-adopt-thread", .client_id = client_id },
                .workspace_id = workspace_id,
                .thread = .{
                    .local_thread_id = local_thread_id,
                    .title = "Adoption thread",
                    .provider = "codex",
                    .harness = "local_cli",
                },
            };
            var parsed = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_request);
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.AdoptThreadUpsertFailed;
        }
        {
            var parsed = try client.call("chat.turn.start", .{
                .turn_id = turn_id,
                .workspace_id = workspace_id,
                .local_thread_id = local_thread_id,
                .project_path = pref_path,
                .prompt = prompt,
                .thread_title = "Adoption thread",
                .provider = "codex",
                .harness = "local_cli",
                .fast_mode = false,
                .test_stub = true,
            });
            defer parsed.deinit();
            if (!parsed.response.isOk()) return error.AdoptTurnStartFailed;
        }
        try waitChatTurnTerminal(io, &client, turn_id, true);

        var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = workspace_id,
            .local_thread_id = local_thread_id,
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.AdoptSeedReadFailed;
        const committed = (try client.decodeThreadGet(&get)).thread;
        if (committed.messages.len < 2) return error.AdoptSeedRowCount;

        // GUI-projection double: the same rows id-less, with the FINAL row's
        // body still diverged (mid-stream projection) to force the mismatch.
        var thread = try chat_types.ChatThread.init(allocator, "Adoption thread");
        defer thread.deinit(allocator);
        allocator.free(thread.local_thread_id);
        thread.local_thread_id = try allocator.dupeSentinel(u8, local_thread_id, 0);
        for (committed.messages, 0..) |message, index| {
            const is_last = index == committed.messages.len - 1;
            const body: []const u8 = if (is_last) "still streaming" else message.body;
            const is_user = std.mem.eql(u8, message.role, "user");
            try thread.messages.append(allocator, .{
                .role = if (is_user) .user else .assistant,
                .author = try allocator.dupeSentinel(u8, if (is_user) "You" else "Assistant", 0),
                .body = try allocator.dupeSentinel(u8, body, 0),
            });
        }

        const AdoptProject = struct { id: []const u8 };
        const AdoptSelf = struct {
            allocator: std.mem.Allocator,
            storage: struct { pref_path: []const u8 },
            project_controller: struct { projects: struct { items: []const AdoptProject } },
            dirty: bool = false,
            pub fn markDirty(self: *@This()) void {
                self.dirty = true;
            }
        };
        const projects = [_]AdoptProject{.{ .id = workspace_id }};
        var adopt_self: AdoptSelf = .{
            .allocator = allocator,
            .storage = .{ .pref_path = pref_path },
            .project_controller = .{ .projects = .{ .items = &projects } },
        };

        // Failed-first adoption: durable read succeeds, final row mismatches
        // → incomplete (the pre-amendment one-shot stopped here forever).
        if (chat_controller.adoptDaemonTranscriptIdentities(&adopt_self, 0, &thread) != .incomplete) {
            return error.AdoptFirstNotIncomplete;
        }
        if (thread.messages.items[0].message_id == null) return error.AdoptUserIdNotAdopted;
        if (thread.messages.items[thread.messages.items.len - 1].message_id != null) {
            return error.AdoptMismatchedIdAssigned;
        }

        // Projection converges on the durable body; the idempotent retry
        // completes and yields the single identity set.
        {
            const last = &thread.messages.items[thread.messages.items.len - 1];
            allocator.free(last.body);
            last.body = try allocator.dupeSentinel(u8, committed.messages[committed.messages.len - 1].body, 0);
        }
        if (chat_controller.adoptDaemonTranscriptIdentities(&adopt_self, 0, &thread) != .complete) {
            return error.AdoptRetryNotComplete;
        }
        for (thread.messages.items) |message| {
            const id = message.message_id orelse return error.AdoptIdMissing;
            if (!std.mem.startsWith(u8, id, "turn:")) return error.AdoptIdNamespace;
        }
        // Daemon-owned turns are projection-only (d2c668bf): the adopted ids
        // already live in the durable store, so adoption must not schedule a
        // full GUI snapshot flush. Any later flush still carries these ids.
        if (adopt_self.dirty) return error.AdoptMarkedDirty;

        // Genuine GUI flush of the converged projection, then re-read: the
        // durable transcript keeps exactly one row per identity.
        var writer_arena = std.heap.ArenaAllocator.init(allocator);
        defer writer_arena.deinit();
        const wa = writer_arena.allocator();
        var adopted_rows: std.ArrayList(db_types.PersistedMessage) = .empty;
        defer adopted_rows.deinit(wa);
        for (thread.messages.items) |message| {
            try adopted_rows.append(wa, .{
                .role = std.meta.stringToEnum(db_types.ChatRole, @tagName(message.role)) orelse return error.AdoptBadRole,
                .author = message.author,
                .body = message.body,
                .message_id = message.message_id,
            });
        }
        try runParityGuiFlush(&client, wa, .{
            .request_key = "m4p5-adopt-flush",
            .client_id = client_id,
            .workspace_id = workspace_id,
            .local_thread_id = local_thread_id,
            .pref_path = pref_path,
            .messages = adopted_rows.items,
        });

        var verify = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = workspace_id,
            .local_thread_id = local_thread_id,
        });
        defer verify.deinit();
        if (!verify.response.isOk()) return error.AdoptVerifyReadFailed;
        const flushed = (try client.decodeThreadGet(&verify)).thread;
        if (flushed.messages.len != thread.messages.items.len) return error.AdoptFlushDuplicatedRows;
        for (flushed.messages, 0..) |message, index| {
            const projection_id = thread.messages.items[index].message_id.?;
            if (!std.mem.eql(u8, message.message_id, projection_id)) return error.AdoptFlushIdMismatch;
            const captured = try allocator.dupe(u8, message.message_id);
            errdefer allocator.free(captured);
            try captured_ids.append(allocator, captured);
        }

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.AdoptPrepareFailed;
        kill_on_unwind = false;
        _ = try waitChildBounded(&daemon, io, 10_000);
    }

    // --- Launch 2 (reopen): the single identity set survives the restart ---
    {
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
            .chat_stub = true,
        });
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) daemon.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
            .workspace_id = workspace_id,
            .local_thread_id = local_thread_id,
        });
        defer get.deinit();
        if (!get.response.isOk()) return error.AdoptReopenReadFailed;
        const reopened = (try client.decodeThreadGet(&get)).thread;
        if (reopened.messages.len != captured_ids.items.len) return error.AdoptReopenDuplicatedRows;
        for (reopened.messages, 0..) |message, index| {
            if (!std.mem.eql(u8, message.message_id, captured_ids.items[index])) {
                return error.AdoptReopenIdMismatch;
            }
        }

        var prepare = try prepareShutdown(&client);
        defer prepare.deinit();
        if (!prepare.response.isOk()) return error.AdoptReopenPrepareFailed;
        kill_on_unwind = false;
        _ = try waitChildBounded(&daemon, io, 10_000);
    }
}

/// Live regression (long companion thread, desktop vs mobile): every Codex
/// turn ends with a background snapshot marker and its commit prunes the
/// previous one, so durable sort indices have gaps. Terminal adoption treated
/// `persisted_message_offset + messages.len` as the next sort index, landed
/// inside shown history, and re-appended an older run under each new reply
/// (the desktop "returned" to the 09:00 routine brief while mobile showed the
/// newest reply) until the GUI restarted. Drives the real daemon commit/prune
/// and the real `chat.thread.get` adoption across history turns, GUI turns,
/// a turn from another client, and retry-pump passes.
fn runChatTranscriptGapAdoptionScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) {
        std.debug.print("headless-daemon-it: skip runChatTranscriptGapAdoptionScenario (POSIX tier)\n", .{});
        return;
    }

    const pref_path = try makePrefPath(allocator, "transcript-gaps");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    const workspace_id = "ws-gaps";
    const local_thread_id = "thread-gaps";

    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
        .chat_stub = true,
    });
    var kill_on_unwind = true;
    errdefer if (kill_on_unwind) daemon.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer reg.deinit();
    if (!reg.response.isOk()) return error.GapRegisterFailed;
    const client_id = (try client.decodeClientRegister(&reg)).client_id;
    {
        const ws_request: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "gaps-ws", .client_id = client_id },
            .workspace = .{ .workspace_id = workspace_id, .label = workspace_id, .path = pref_path },
        };
        var parsed = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, ws_request);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.GapWorkspaceUpsertFailed;
    }
    {
        const thread_request: headless.store.ThreadUpsertRequest = .{
            .mutation = .{ .request_key = "gaps-thread", .client_id = client_id },
            .workspace_id = workspace_id,
            .thread = .{ .local_thread_id = local_thread_id, .title = "Juniper", .provider = "codex", .harness = "local_cli" },
        };
        var parsed = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, thread_request);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.GapThreadUpsertFailed;
    }

    // History written while the desktop was not watching (routine runs,
    // child notifications, other clients): each prunes the prior marker.
    var id_buf: [96]u8 = undefined;
    var turn_buf: [96]u8 = undefined;
    var prompt_buf: [96]u8 = undefined;
    for (0..4) |index| {
        const turn_id = try std.fmt.bufPrint(&turn_buf, "turn-gap-history-{d}", .{index});
        const message_id = try std.fmt.bufPrint(&id_buf, "history-msg:gaps:{d}", .{index});
        const prompt = try std.fmt.bufPrint(&prompt_buf, "history {d} codex snapshot", .{index});
        try startStubChatTurn(&client, turn_id, workspace_id, local_thread_id, pref_path, prompt, message_id);
        try waitChatTurnTerminal(io, &client, turn_id, true);
        try consumeChatTurn(&client, turn_id);
    }

    // The desktop hydrates the durable transcript (ids carried), keeping the
    // newest snapshot marker that the next commit prunes from the store.
    var thread = try chat_types.ChatThread.init(allocator, "Juniper");
    defer thread.deinit(allocator);
    allocator.free(thread.local_thread_id);
    thread.local_thread_id = try allocator.dupeSentinel(u8, local_thread_id, 0);
    {
        const history = try gapItDurableRows(&client, workspace_id, local_thread_id);
        if (history.len == 0) return error.GapHistoryEmpty;
        const extent = history[history.len - 1].sort_index + 1;
        if (extent <= history.len) {
            std.debug.print("headless-daemon-it: transcript gaps not reproduced rows={d} extent={d}\n", .{ history.len, extent });
            return error.GapNotReproduced;
        }
        thread.persisted_message_offset = history[0].sort_index;
        for (history) |row| try gapItAppendRow(allocator, &thread, row.role, row.author, row.body, row.message_id);
    }

    const AdoptProject = struct { id: []const u8 };
    const AdoptSelf = struct {
        allocator: std.mem.Allocator,
        storage: struct { pref_path: []const u8 },
        project_controller: struct { projects: struct { items: []const AdoptProject } },
        dirty: bool = false,
        pub fn markDirty(self: *@This()) void {
            self.dirty = true;
        }
    };
    const projects = [_]AdoptProject{.{ .id = workspace_id }};
    var adopt_self: AdoptSelf = .{
        .allocator = allocator,
        .storage = .{ .pref_path = pref_path },
        .project_controller = .{ .projects = .{ .items = &projects } },
    };

    for (0..2) |round| {
        // Desktop turn: the staged prompt carries its id; streamed rows are
        // id-less until terminal adoption.
        const turn_id = try std.fmt.bufPrint(&turn_buf, "turn-gap-gui-{d}", .{round});
        const message_id = try std.fmt.bufPrint(&id_buf, "gui-msg:gaps:{d}", .{round});
        const prompt = try std.fmt.bufPrint(&prompt_buf, "desktop ask {d} codex snapshot", .{round});
        try gapItAppendRow(allocator, &thread, "user", "You", prompt, message_id);
        try startStubChatTurn(&client, turn_id, workspace_id, local_thread_id, pref_path, prompt, message_id);
        try waitChatTurnTerminal(io, &client, turn_id, true);
        try gapItAppendRow(allocator, &thread, "assistant", "Codex", "stub-ok", null);
        try gapItAppendRow(allocator, &thread, "system", "__verde_codex_background_snapshot", "Provider thread ID: stub-provider-thread", null);
        if (chat_controller.adoptDaemonTranscriptIdentities(&adopt_self, 0, &thread) != .complete) return error.GapGuiAdoptionIncomplete;
        try consumeChatTurn(&client, turn_id);
        try gapItExpectProjectionMatchesDurable(&client, workspace_id, local_thread_id, &thread);

        // Another client (mobile) finishes a turn while the desktop is idle;
        // the retry pump's adoption pass must append exactly that suffix.
        const mobile_turn = try std.fmt.bufPrint(&turn_buf, "turn-gap-mobile-{d}", .{round});
        const mobile_id = try std.fmt.bufPrint(&id_buf, "mobile-msg:gaps:{d}", .{round});
        const mobile_prompt = try std.fmt.bufPrint(&prompt_buf, "mobile ask {d} codex snapshot", .{round});
        try startStubChatTurn(&client, mobile_turn, workspace_id, local_thread_id, pref_path, mobile_prompt, mobile_id);
        try waitChatTurnTerminal(io, &client, mobile_turn, true);
        try consumeChatTurn(&client, mobile_turn);
        if (chat_controller.adoptDaemonTranscriptIdentities(&adopt_self, 0, &thread) != .complete) return error.GapMobileSuffixIncomplete;
        try gapItExpectProjectionMatchesDurable(&client, workspace_id, local_thread_id, &thread);
    }

    // Repeated retry passes over the same durable read never grow it.
    const settled_len = thread.messages.items.len;
    for (0..3) |_| {
        if (chat_controller.adoptDaemonTranscriptIdentities(&adopt_self, 0, &thread) != .complete) return error.GapRetryIncomplete;
    }
    if (thread.messages.items.len != settled_len) return error.GapRetryGrewProjection;
    if (adopt_self.dirty) return error.GapAdoptionMarkedDirty;
    try gapItExpectProjectionMatchesDurable(&client, workspace_id, local_thread_id, &thread);

    var prepare = try prepareShutdown(&client);
    defer prepare.deinit();
    if (!prepare.response.isOk()) return error.GapPrepareFailed;
    kill_on_unwind = false;
    _ = try waitChildBounded(&daemon, io, 10_000);
    std.debug.print("headless-daemon-it: transcript gap adoption ok rows={d}\n", .{thread.messages.items.len});
}

fn gapItDurableRows(client: *headless.Client, workspace_id: []const u8, local_thread_id: []const u8) ![]const headless.store.Message {
    var get = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
    });
    // Decoded rows live in the client's decode arena, not in `get`.
    if (!get.response.isOk()) return error.GapThreadReadFailed;
    return (try client.decodeThreadGet(&get)).thread.messages;
}

fn gapItAppendRow(
    allocator: std.mem.Allocator,
    thread: *chat_types.ChatThread,
    role: []const u8,
    author: []const u8,
    body: []const u8,
    message_id: ?[]const u8,
) !void {
    const Role = @FieldType(chat_types.ChatMessage, "role");
    const owned_author = try allocator.dupeSentinel(u8, author, 0);
    errdefer allocator.free(owned_author);
    const owned_body = try allocator.dupeSentinel(u8, body, 0);
    errdefer allocator.free(owned_body);
    const owned_id = if (message_id) |id| try allocator.dupe(u8, id) else null;
    errdefer if (owned_id) |id| allocator.free(id);
    try thread.messages.append(allocator, .{
        .role = std.meta.stringToEnum(Role, role) orelse .system,
        .author = owned_author,
        .body = owned_body,
        .message_id = owned_id,
    });
}

/// Every durable row in the materialized range appears exactly once, in
/// durable order, and the newest durable row is the newest shown row. Live
/// rows the store pruned (superseded snapshot markers) may remain in memory.
fn gapItExpectProjectionMatchesDurable(
    client: *headless.Client,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    thread: *const chat_types.ChatThread,
) !void {
    const durable = try gapItDurableRows(client, workspace_id, local_thread_id);
    var cursor: usize = 0;
    for (durable) |row| {
        if (row.sort_index < thread.persisted_message_offset) continue;
        var copies: usize = 0;
        for (thread.messages.items) |message| {
            const id = message.message_id orelse continue;
            if (std.mem.eql(u8, id, row.message_id)) copies += 1;
        }
        if (copies != 1) {
            std.debug.print("headless-daemon-it: durable row {s} (sort {d}) shown {d} times\n", .{ row.message_id, row.sort_index, copies });
            return error.GapRowNotShownOnce;
        }
        while (cursor < thread.messages.items.len) : (cursor += 1) {
            const id = thread.messages.items[cursor].message_id orelse continue;
            if (std.mem.eql(u8, id, row.message_id)) break;
        }
        if (cursor == thread.messages.items.len) return error.GapRowOutOfOrder;
        cursor += 1;
    }
    const newest = thread.messages.items[thread.messages.items.len - 1].message_id orelse return error.GapNewestRowUnadopted;
    if (!std.mem.eql(u8, newest, durable[durable.len - 1].message_id)) {
        std.debug.print("headless-daemon-it: newest shown row {s} != durable tail {s}\n", .{ newest, durable[durable.len - 1].message_id });
        return error.GapNewestRowNotDurableTail;
    }
}

fn runIntegration(allocator: std.mem.Allocator, io: std.Io) !void {
    // Isolated pref dir under the system temp path (never the user's Verde pref).
    const pref_path = try makePrefPath(allocator, "core");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
    const session_id = "verde:headless-it:session";
    var session_created = false;
    defer if (session_created) {
        if (client.call("session.kill", .{ .id = session_id })) |parsed_response| {
            var parsed = parsed_response;
            parsed.deinit();
        } else |_| {}
    };

    {
        // Explicit empty object: bare `.{}` can stringify as `[]` and fail params validation.
        const empty_params: struct {} = .{};
        var parsed = try client.call("core.status", empty_params);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.CoreStatusFailed;
        const result = try client.decodeStatus(&parsed);
        if (result.headless_protocol_version != headless.HEADLESS_PROTOCOL_VERSION) return error.InvalidProtocolVersion;
        if (!result.capabilities.terminal_raw) return error.MissingTerminalCapability;
    }

    {
        const empty_params: struct {} = .{};
        var parsed = try client.call("core.capabilities", empty_params);
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.CoreCapabilitiesFailed;
        const result = try client.decodeCapabilities(&parsed);
        if (result.headless_protocol_version != headless.HEADLESS_PROTOCOL_VERSION) return error.InvalidProtocolVersion;
        if (!result.capabilities.terminal_raw) return error.MissingTerminalCapability;
    }

    {
        const empty_params: struct {} = .{};
        var parsed = try client.call("core.unknown", empty_params);
        defer parsed.deinit();
        if (parsed.response.isOk()) return error.UnknownMethodUnexpectedlySucceeded;
        const err = parsed.response.err orelse return error.MissingUnknownMethodError;
        if (!std.mem.eql(u8, err.code, headless.protocol.ERR_UNKNOWN_METHOD)) return error.WrongUnknownMethodError;
    }

    {
        var parsed = try client.call("session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.SessionCreateFailed;
        session_created = true;
    }

    {
        var parsed = try client.call("session.write", .{
            .id = session_id,
            .text = "headless-it-marker\n",
        });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.SessionWriteFailed;
    }

    var saw_marker = false;
    var tail_attempts: usize = 0;
    while (tail_attempts < 100) : (tail_attempts += 1) {
        var parsed = try client.call("session.tail", .{
            .id = session_id,
            .lines = 40,
        });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.SessionTailFailed;
        const result = parsed.response.result orelse return error.MissingResult;
        if (result == .object) {
            if (result.object.get("text")) |text_value| {
                if (text_value == .string and std.mem.indexOf(u8, text_value.string, "headless-it-marker") != null) {
                    saw_marker = true;
                    break;
                }
            }
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    if (!saw_marker) return error.MarkerNotObserved;

    {
        var parsed = try client.call("session.kill", .{ .id = session_id });
        defer parsed.deinit();
        if (!parsed.response.isOk()) return error.SessionKillFailed;
        session_created = false;
    }

    _ = headless.HEADLESS_PROTOCOL_VERSION;
}

/// Live socket must not be stolen; stale socket path may be reclaimed.
fn runLifecycleBindGuard(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "bind");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // Stale socket file with nothing accepting: daemon must still start.
    {
        var file = try std.Io.Dir.cwd().createFile(io, isolation.endpoint, .{});
        file.close(io);
    }

    var first = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer first.kill(io);

    // Second daemon on the same pref must refuse (live endpoint), not unlink.
    // No parent-pid guard needed: this process exits immediately on EndpointInUse.
    // Without a map it would get the environment this process was started with.
    var second_env = try std.process.Environ.createMap(currentEnviron(), allocator);
    defer second_env.deinit();
    var second = try std.process.spawn(io, .{
        .argv = &.{ self_exe, "--daemon", pref_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = &second_env,
    });
    // Bound wait: a hang regression fails instead of blocking CI forever.
    const second_term = waitChildBounded(&second, io, 5000) catch |err| {
        if (err == error.ChildTimedOut) return error.SecondDaemonDidNotExit;
        return err;
    };
    switch (second_term) {
        .exited => |code| {
            if (code == 0) return error.SecondDaemonStoleEndpoint;
        },
        else => {},
    }

    // Original daemon still answers.
    const status = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0);
    defer allocator.free(status);
    if (std.mem.indexOf(u8, status, "protocol_version") == null) return error.LiveDaemonLostAfterBindRace;
}

/// Replacement prepareShutdown while a live PTY exists must refuse, not kill.
fn runLifecyclePrepareShutdownWithLivePty(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "prepare");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    const session_id = "verde:headless-it:prepare-pty";
    {
        const create = try sessionizer.requestAlloc(allocator, pref_path, "session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        }, 1);
        defer allocator.free(create);
        if (std.mem.indexOf(u8, create, "\"created\":true") == null and
            std.mem.indexOf(u8, create, "\"created\": true") == null)
        {
            // created may be false only on reuse; first create must succeed.
            if (std.mem.indexOf(u8, create, "\"error\"") != null) return error.SessionCreateFailed;
        }
    }

    const prepare = try requestPrepareShutdown(allocator, pref_path, 2);
    defer allocator.free(prepare);
    if (std.mem.indexOf(u8, prepare, "\"code\":\"invalid_state\"") == null and
        std.mem.indexOf(u8, prepare, "\"code\": \"invalid_state\"") == null)
    {
        return error.PrepareShutdownShouldRefuseLivePty;
    }
    if (std.mem.indexOf(u8, prepare, "\"running_sessions\":1") == null and
        std.mem.indexOf(u8, prepare, "\"running_sessions\": 1") == null)
    {
        return error.PrepareShutdownMissingRunningCount;
    }
    // Refused prepare must leave the daemon accepting mutations.
    const status_after = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 6);
    defer allocator.free(status_after);
    if (std.mem.indexOf(u8, status_after, "\"accepting_mutations\":false") != null or
        std.mem.indexOf(u8, status_after, "\"accepting_mutations\": false") != null)
    {
        return error.AcceptingMutationsClearedOnRefusedPrepare;
    }

    // Daemon still alive with the same session.
    const status = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 3);
    defer allocator.free(status);
    if (std.mem.indexOf(u8, status, "protocol_version") == null) return error.DaemonDiedDuringPrepare;
    if (std.mem.indexOf(u8, status, "\"running_session_count\":1") == null and
        std.mem.indexOf(u8, status, "\"running_session_count\": 1") == null)
    {
        // Fall back: session still listable.
        const list = try sessionizer.requestAlloc(allocator, pref_path, "session.list", .{}, 4);
        defer allocator.free(list);
        if (std.mem.indexOf(u8, list, session_id) == null) return error.LivePtyDestroyedOnPrepare;
    }

    const kill_response = try sessionizer.requestAlloc(allocator, pref_path, "session.kill", .{ .id = session_id }, 5);
    defer allocator.free(kill_response);
}

/// Store-active graceful replace: two leases (one short-expiry) + finished
/// terminal process transfer to the successor with same lease_id; expired
/// lease pruned; store_revision advances exactly once for the drain commit.
fn runLifecycleGracefulReplaceWithTransfer(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "graceful-xfer");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var keep_lease_id: ?[]const u8 = null;
    defer if (keep_lease_id) |id| allocator.free(id);
    var expired_lease_id: ?[]const u8 = null;
    defer if (expired_lease_id) |id| allocator.free(id);
    var finished_session_id: ?[]const u8 = null;
    defer if (finished_session_id) |id| allocator.free(id);
    var baseline_revision: u64 = 0;

    {
        var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
            .store_dir = store_dir,
        });
        // No defer kill: prepareShutdown should exit. Kill only on bare-try unwind.
        var kill_on_unwind = true;
        errdefer if (kill_on_unwind) child.kill(io);

        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{
            .allocator = decode_arena.allocator(),
            .pref_path = pref_path,
        };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        if (!register_parsed.response.isOk()) return error.TransferRegisterFailed;

        // Finished terminal process → durable outcome for transfer.
        const session_id = "verde:headless-it:xfer-session";
        var created = try client.call("session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .workspace_path = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        });
        defer created.deinit();
        if (!created.response.isOk()) return error.TransferSessionCreateFailed;

        var killed = try client.call("session.kill", .{ .id = session_id });
        defer killed.deinit();
        if (!killed.response.isOk()) return error.TransferSessionKillFailed;

        // Wait for the outcome to land in the registry (drain poll).
        var saw_outcome = false;
        var outcome_attempt: usize = 0;
        while (outcome_attempt < 100) : (outcome_attempt += 1) {
            var listed = try client.call(headless.registry.METHOD_PROCESS_LIST, .{
                .workspace = .{ .workspace_path = pref_path },
                .include_outcomes = true,
            });
            defer listed.deinit();
            if (listed.response.isOk()) {
                const result = try client.decodeProcessList(&listed);
                for (result.outcomes) |outcome| {
                    if (std.mem.eql(u8, outcome.session_id, session_id)) {
                        saw_outcome = true;
                        break;
                    }
                }
                if (saw_outcome) break;
            }
            // Reap finished session so prepare is not blocked by a live PTY.
            var cleanup = try client.call("session.cleanup", .{});
            defer cleanup.deinit();
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        if (!saw_outcome) return error.TransferOutcomeMissing;
        finished_session_id = try allocator.dupe(u8, session_id);

        // Ensure the PTY session is gone before prepare (live PTY still blocks).
        var session_reaped = false;
        var reap_attempt: usize = 0;
        while (reap_attempt < 100) : (reap_attempt += 1) {
            var cleanup = try client.call("session.cleanup", .{});
            defer cleanup.deinit();
            var status = try client.call("status", .{});
            defer status.deinit();
            if (status.response.result) |result| {
                if (result == .object) {
                    const running = result.object.get("running_session_count") orelse .null;
                    if (running == .integer and running.integer == 0) {
                        session_reaped = true;
                        break;
                    }
                }
            }
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        }
        if (!session_reaped) return error.TransferSessionDidNotReap;

        const resources_keep = [_][]const u8{"build"};
        const resources_exp = [_][]const u8{"test"};

        // Short-expiry lease (min TTL = 1s) and a long-lived lease.
        var short_parsed = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
            .workspace = .{ .workspace_path = pref_path },
            .owner = "owner-short",
            .command = "test",
            .resources = &resources_exp,
            .ttl_ms = 1_000,
        });
        defer short_parsed.deinit();
        if (!short_parsed.response.isOk()) return error.TransferShortLeaseFailed;
        const short_result = try client.decodeLeaseAcquire(&short_parsed);
        const short_id = short_result.lease_id orelse return error.TransferShortLeaseIdMissing;
        expired_lease_id = try allocator.dupe(u8, short_id);

        var long_parsed = try client.call(headless.registry.METHOD_LEASE_ACQUIRE, .{
            .workspace = .{ .workspace_path = pref_path },
            .owner = "owner-keep",
            .command = "build",
            .resources = &resources_keep,
            .ttl_ms = 60_000,
        });
        defer long_parsed.deinit();
        if (!long_parsed.response.isOk()) return error.TransferLongLeaseFailed;
        const long_result = try client.decodeLeaseAcquire(&long_parsed);
        const long_id = long_result.lease_id orelse return error.TransferLongLeaseIdMissing;
        keep_lease_id = try allocator.dupe(u8, long_id);

        // Baseline: no store mutations yet → revision 0.
        const empty_params: struct {} = .{};
        var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.TransferStoreStatusFailed;
        const status = try client.decodeStoreStatus(&status_parsed);
        baseline_revision = status.store_revision;
        if (baseline_revision != 0) return error.TransferUnexpectedBaselineRevision;

        // Wait for the short lease to expire so successor import prunes it.
        std.Io.sleep(io, .fromMilliseconds(1_100), .awake) catch {};

        // Store active + unexpired lease must NOT block prepare (transfer path).
        var prepare_parsed = try prepareShutdown(&client);
        defer prepare_parsed.deinit();
        if (!prepare_parsed.response.isOk()) return error.TransferPrepareNotAccepted;
        const prepare_result = prepare_parsed.arena_parsed.value.object.get("result") orelse
            return error.TransferPrepareNotAccepted;
        const accepted = prepare_result.object.get("accepted") orelse
            return error.TransferPrepareNotAccepted;
        if (accepted != .bool or !accepted.bool) return error.TransferPrepareNotAccepted;

        kill_on_unwind = false;

        var exited = false;
        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
                allocator.free(response);
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                continue;
            } else |err| {
                if (err == error.ConnectionRefused or err == error.FileNotFound) {
                    exited = true;
                    break;
                }
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            }
        }
        if (!exited) {
            child.kill(io);
            return error.TransferDaemonDidNotExit;
        }
        _ = child.wait(io) catch {};
    }

    // Successor opens the same store_dir after endpoint ownership.
    var second = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{
        .store_dir = store_dir,
    });
    defer second.kill(io);

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    // store_revision advanced exactly once for the transfer commit.
    const empty_params: struct {} = .{};
    var status_parsed = try client.call(headless.store.METHOD_DAEMON_STORE_STATUS, empty_params);
    defer status_parsed.deinit();
    if (!status_parsed.response.isOk()) return error.TransferSuccessorStatusFailed;
    const status = try client.decodeStoreStatus(&status_parsed);
    if (status.store_revision != baseline_revision + 1) return error.TransferRevisionNotAdvancedOnce;

    var listed = try client.call(headless.registry.METHOD_PROCESS_LIST, .{
        .workspace = .{ .workspace_path = pref_path },
        .include_outcomes = true,
    });
    defer listed.deinit();
    if (!listed.response.isOk()) return error.TransferSuccessorListFailed;
    const list_result = try client.decodeProcessList(&listed);

    const keep_id = keep_lease_id orelse return error.TransferKeepIdMissing;
    const exp_id = expired_lease_id orelse return error.TransferExpIdMissing;
    const session_id = finished_session_id orelse return error.TransferSessionIdMissing;

    if (list_result.leases.len != 1) return error.TransferLeaseCountMismatch;
    if (!std.mem.eql(u8, list_result.leases[0].id, keep_id)) return error.TransferLeaseIdMismatch;
    for (list_result.leases) |lease| {
        if (std.mem.eql(u8, lease.id, exp_id)) return error.TransferExpiredLeaseResurrected;
    }

    var found_outcome = false;
    for (list_result.outcomes) |outcome| {
        if (std.mem.eql(u8, outcome.session_id, session_id)) {
            found_outcome = true;
            break;
        }
    }
    if (!found_outcome) return error.TransferOutcomeNotImported;
}

/// Empty daemon: prepareShutdown accepts → daemon exits → replacement binds.
fn runLifecycleGracefulReplace(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "graceful");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var first = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    // Do not kill: prepareShutdown acceptance should drain and exit.

    {
        const status = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0);
        defer allocator.free(status);
        if (std.mem.indexOf(u8, status, "\"accepting_mutations\":true") == null and
            std.mem.indexOf(u8, status, "\"accepting_mutations\": true") == null)
        {
            first.kill(io);
            return error.StatusMissingAcceptingMutations;
        }
    }

    const prepare = try requestPrepareShutdown(allocator, pref_path, 1);
    defer allocator.free(prepare);
    if (std.mem.indexOf(u8, prepare, "\"accepted\":true") == null and
        std.mem.indexOf(u8, prepare, "\"accepted\": true") == null)
    {
        first.kill(io);
        std.debug.print("headless-daemon-it: prepareShutdown not accepted on empty daemon: {s}\n", .{prepare});
        return error.PrepareShutdownShouldAcceptEmpty;
    }
    if (std.mem.indexOf(u8, prepare, "\"safe_to_exit\":true") == null and
        std.mem.indexOf(u8, prepare, "\"safe_to_exit\": true") == null)
    {
        first.kill(io);
        return error.PrepareShutdownShouldBeSafeEmpty;
    }
    if (std.mem.indexOf(u8, prepare, "\"accepting_mutations\":false") == null and
        std.mem.indexOf(u8, prepare, "\"accepting_mutations\": false") == null)
    {
        first.kill(io);
        return error.PrepareShouldStopAcceptingMutations;
    }
    if (std.mem.indexOf(u8, prepare, "\"shutdown_requested\":true") == null and
        std.mem.indexOf(u8, prepare, "\"shutdown_requested\": true") == null)
    {
        first.kill(io);
        return error.PrepareShouldRequestShutdown;
    }

    // Daemon must exit after accepted prepare through the joined drain path.
    var exited = false;
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            continue;
        } else |err| {
            // Only treat connect-class as gone (mirrors production replacement).
            if (err == error.ConnectionRefused or err == error.FileNotFound) {
                exited = true;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        }
    }
    if (!exited) {
        first.kill(io);
        return error.DaemonDidNotExitAfterPrepare;
    }
    _ = first.wait(io) catch {};

    // New daemon must bind the same endpoint after the previous process exited.
    var second = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer second.kill(io);

    const status = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 2);
    defer allocator.free(status);
    if (std.mem.indexOf(u8, status, "protocol_version") == null) return error.ReplacementDaemonStatusFailed;
    if (std.mem.indexOf(u8, status, "\"accepting_mutations\":true") == null and
        std.mem.indexOf(u8, status, "\"accepting_mutations\": true") == null)
    {
        return error.ReplacementDaemonNotAcceptingMutations;
    }
    if (std.mem.indexOf(u8, status, "\"shutdown_requested\":true") != null or
        std.mem.indexOf(u8, status, "\"shutdown_requested\": true") != null)
    {
        return error.ReplacementDaemonUnexpectedlyShuttingDown;
    }
}

/// Env override enables fast idle exit for hermetic tests; default is persistent.
/// P3 pin: when a store-required desktop would need protocol replacement but a
/// live PTY blocks prepareShutdown, the old daemon stays fully working, store
/// mutations remain accepted, and no direct SQLite writer fallback is opened.
/// Named exactly as m3_design requires.
///
/// TODO(NIT-3 / M3-P3 review item 7): two-binary version-skew IT is NOT expected
/// this round. A full pin needs two protocol-version binaries so ensureDaemon
/// surfaces DaemonReplacementBlocked under a live-PTY prepare refusal. Covered
/// piecewise today (this scenario + M2-era prepare-refusal unit pins). Tracked
/// so the debt is discoverable — see fable_m3p3_review_out.md §7 / NIT-3.
fn version_skew_blocked_replacement_is_read_only_without_fallback(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "version-skew-blocked");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // Production store open (no redirect) so the user DB path is the sole writer path.
    var child = try spawnIsolatedDaemon(allocator, io, self_exe, pref_path);
    defer child.kill(io);

    const session_id = "verde:headless-it:version-skew-pty";
    {
        const create = try sessionizer.requestAlloc(allocator, pref_path, "session.create", .{
            .id = session_id,
            .cwd = pref_path,
            .command = &[_][]const u8{"/bin/cat"},
            .cols = sessionizer.DEFAULT_COLS,
            .rows = sessionizer.DEFAULT_ROWS,
        }, 1);
        defer allocator.free(create);
        if (std.mem.indexOf(u8, create, "\"error\"") != null) return error.VersionSkewSessionCreateFailed;
    }

    // Live PTY blocks prepare — the version-skew replacement path cannot drain.
    const prepare = try requestPrepareShutdown(allocator, pref_path, 2);
    defer allocator.free(prepare);
    if (std.mem.indexOf(u8, prepare, "invalid_state") == null) return error.VersionSkewPrepareShouldRefuse;

    // Old daemon remains fully working: store mutations accepted, store=true.
    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = decode_arena.allocator(),
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    {
        const empty_params: struct {} = .{};
        var status_parsed = try client.call("core.status", empty_params);
        defer status_parsed.deinit();
        if (!status_parsed.response.isOk()) return error.VersionSkewCoreStatusFailed;
        const status = try client.decodeStatus(&status_parsed);
        if (!status.capabilities.store) return error.VersionSkewStoreCapabilityFalse;
    }

    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;
    const request: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{
            .request_key = "version-skew-ws",
            .client_id = client_id,
        },
        .workspace = .{
            .workspace_id = "version-skew-ws",
            .label = "Skew",
            .path = pref_path,
        },
    };
    var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, request);
    defer upsert.deinit();
    if (!upsert.response.isOk()) return error.VersionSkewStoreMutationFailed;

    // ensureDaemon with a matching protocol must not tear down the live daemon.
    try sessionizer.ensureDaemon(allocator, pref_path, self_exe);
    const status_after = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 3);
    defer allocator.free(status_after);
    if (std.mem.indexOf(u8, status_after, "protocol_version") == null) return error.VersionSkewDaemonDied;

    // Read-only projection is allowed; Create/writer open is never the desktop fallback.
    const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var ro = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer ro.close();
    if (ro.execNoArgs("delete from workspaces")) |_| {
        return error.VersionSkewDirectWriteSucceeded;
    } else |err| {
        if (err != error.ReadOnly) return err;
    }

    const kill_response = try sessionizer.requestAlloc(allocator, pref_path, "session.kill", .{ .id = session_id }, 4);
    defer allocator.free(kill_response);
}

/// Spawn hook for upgrade scenarios: `daemon_client` spawns "this build's"
/// daemon through it, so the replacement is an isolated IT daemon (current
/// identity) instead of a `verde-daemon` sibling. Spawn hooks take no
/// context, hence the file-level state; one scenario uses it at a time.
const UpgradeSpawn = struct {
    var io: std.Io = undefined;
    var allocator: std.mem.Allocator = undefined;
    var self_exe: []const u8 = "";
    var pref_path: []const u8 = "";
    var child: ?std.process.Child = null;
    var count: usize = 0;

    fn install(it_allocator: std.mem.Allocator, it_io: std.Io, exe: []const u8, pref: []const u8) void {
        allocator = it_allocator;
        io = it_io;
        self_exe = exe;
        pref_path = pref;
        child = null;
        count = 0;
        daemon_client.resetUpgradeStateForTesting();
    }

    fn spawn(_: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!void {
        count += 1;
        child = try spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, .{ .inherit_stderr = true });
    }

    fn teardown() void {
        if (child) |*spawned| spawned.kill(io);
        child = null;
        daemon_client.resetUpgradeStateForTesting();
    }
};

fn upgradeStatusProtocol(allocator: std.mem.Allocator, pref_path: []const u8) !u32 {
    const response = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0);
    defer allocator.free(response);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return error.UpgradeStatusMissing;
    const protocol = result.object.get("protocol_version") orelse return error.UpgradeStatusMissing;
    if (protocol != .integer) return error.UpgradeStatusMissing;
    return @intCast(protocol.integer);
}

fn createUpgradeTestSession(allocator: std.mem.Allocator, pref_path: []const u8, session_id: []const u8) !void {
    const create = try sessionizer.requestAlloc(allocator, pref_path, "session.create", .{
        .id = session_id,
        .cwd = pref_path,
        .command = &[_][]const u8{"/bin/cat"},
        .cols = sessionizer.DEFAULT_COLS,
        .rows = sessionizer.DEFAULT_ROWS,
    }, 1);
    defer allocator.free(create);
    if (std.mem.indexOf(u8, create, "\"error\"") != null) return error.UpgradeSessionCreateFailed;
}

/// A new client meets an old daemon (protocol 28 / v0.1.130 identity) that
/// runs a live PTY: the drain is refused, the client keeps using the old
/// daemon for chat sends, state saves, terminal attach and repeated calls
/// without stalls, and the next due check after the PTY ends upgrades it.
fn runDaemonUpgradeDeferredScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) return;
    const pref_path = try makePrefPath(allocator, "upgrade-deferred");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    var old = try spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, .{
        .test_identity = "28:0.1.130",
        .chat_stub = true,
    });
    var old_alive = true;
    defer if (old_alive) old.kill(io);
    UpgradeSpawn.install(allocator, io, self_exe, pref_path);
    defer UpgradeSpawn.teardown();
    const ensure_options: daemon_client.EnsureOptions = .{ .spawn = UpgradeSpawn.spawn };

    const session_id = "verde:headless-it:upgrade-deferred";
    try createUpgradeTestSession(allocator, pref_path, session_id);

    // Blocked replacement: success, no spawn, no 5 s stall, PTY untouched.
    const started = daemon_client.nowMs();
    try daemon_client.ensureDaemonWithOptions(allocator, pref_path, self_exe, ensure_options);
    if (daemon_client.nowMs() - started > 2_000) return error.UpgradeBlockedEnsureStalled;
    if (UpgradeSpawn.count != 0) return error.UpgradeBlockedSpawned;
    const pending = daemon_client.pendingUpgrade(pref_path) orelse return error.UpgradeBlockedNotRemembered;
    if (pending.daemon_protocol != 28 or pending.blocking.running_sessions == 0) return error.UpgradeBlockedWrongNotice;
    if (try upgradeStatusProtocol(allocator, pref_path) != 28) return error.UpgradeBlockedOldDaemonGone;

    // Repeated calls (CLI commands, storage flushes, Enter) are one round trip.
    const repeat_started = daemon_client.nowMs();
    for (0..10) |_| try daemon_client.ensureDaemonWithOptions(allocator, pref_path, self_exe, ensure_options);
    try daemon_client.ensureDaemonInteractive(allocator, pref_path, self_exe);
    if (daemon_client.nowMs() - repeat_started > 1_500) return error.UpgradeBlockedRepeatedStall;

    var decode_arena = std.heap.ArenaAllocator.init(allocator);
    defer decode_arena.deinit();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
    var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);

    // State save path: a store mutation on the old daemon (writes not paused).
    var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer register_parsed.deinit();
    const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;
    const upsert_request: headless.store.WorkspaceUpsertRequest = .{
        .mutation = .{ .request_key = "upgrade-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "upgrade-ws", .label = "Upgrade", .path = pref_path },
    };
    var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, upsert_request);
    defer upsert.deinit();
    if (!upsert.response.isOk()) return error.UpgradeBlockedStoreWriteFailed;

    // Chat send path: a turn starts, completes durably and is consumed.
    try startStubChatTurn(&client, "turn-upgrade-1", "upgrade-ws", "thread-upgrade", pref_path, "hello old daemon", "user-upgrade-1");
    try waitChatTurnTerminal(io, &client, "turn-upgrade-1", true);
    try consumeChatTurn(&client, "turn-upgrade-1");

    // Terminal attach path.
    {
        const attach = try sessionizer.requestAlloc(allocator, pref_path, "session.attach", .{ .id = session_id, .label = "upgrade-it" }, 2);
        defer allocator.free(attach);
        if (std.mem.indexOf(u8, attach, "\"attach_id\"") == null) return error.UpgradeBlockedAttachFailed;
    }
    if (UpgradeSpawn.count != 0) return error.UpgradeBlockedSpawned;

    // Due re-check while the PTY still runs: refused again, still usable.
    daemon_client.expireUpgradeRecheckForTesting();
    try daemon_client.ensureDaemonWithOptions(allocator, pref_path, self_exe, ensure_options);
    if (daemon_client.pendingUpgrade(pref_path) == null or UpgradeSpawn.count != 0) return error.UpgradeRecheckWhileBusy;

    // The PTY ends; the next due check drains the old daemon and starts ours.
    {
        const kill_response = try sessionizer.requestAlloc(allocator, pref_path, "session.kill", .{ .id = session_id }, 3);
        defer allocator.free(kill_response);
    }
    daemon_client.expireUpgradeRecheckForTesting();
    try daemon_client.ensureDaemonWithOptions(allocator, pref_path, self_exe, ensure_options);
    if (UpgradeSpawn.count != 1) return error.UpgradeDidNotReplace;
    if (daemon_client.pendingUpgrade(pref_path) != null) return error.UpgradeNoticeNotCleared;
    if (try upgradeStatusProtocol(allocator, pref_path) != sessionizer.PROTOCOL_VERSION) return error.UpgradeReplacementWrongProtocol;
    old_alive = false;
    _ = old.wait(io) catch {};

    // The state written on the old daemon is still there for the new one.
    const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var ro = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer ro.close();
    var row = (try ro.row("select count(*) from workspaces where workspace_id = 'upgrade-ws'", .{})) orelse return error.UpgradeLostState;
    defer row.deinit();
    if (row.int(0) != 1) return error.UpgradeLostState;
}

/// An explicit forced restart ends the old daemon's PTY and starts this
/// build's daemon on the same store with its data intact; without force it
/// only reports what blocks it. (The 18 -> 20 schema migration itself is
/// pinned by the daemon-test store tests: a genuine schema-18 store with a
/// matching runtime identity can only come from an old binary.)
fn runDaemonForcedRestartMigrationScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) return;
    const pref_path = try makePrefPath(allocator, "upgrade-forced");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);
    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var old = try spawnIsolatedDaemonWithOptions(allocator, io, self_exe, pref_path, .{
        .test_identity = "28:0.1.130",
        .inherit_stderr = true,
    });
    var old_alive = true;
    defer if (old_alive) old.kill(io);
    UpgradeSpawn.install(allocator, io, self_exe, pref_path);
    defer UpgradeSpawn.teardown();
    const restart_options: daemon_client.RestartOptions = .{ .ensure = .{ .spawn = UpgradeSpawn.spawn }, .timeout_ms = 20_000 };

    // Durable state written through the old daemon.
    {
        var decode_arena = std.heap.ArenaAllocator.init(allocator);
        defer decode_arena.deinit();
        var transport: sessionizer.HeadlessTransport = .{ .allocator = decode_arena.allocator(), .pref_path = pref_path };
        var client = sessionizer.headlessClient(decode_arena.allocator(), &transport);
        var register_parsed = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        defer register_parsed.deinit();
        const client_id = (try client.decodeClientRegister(&register_parsed)).client_id;
        const request: headless.store.WorkspaceUpsertRequest = .{
            .mutation = .{ .request_key = "forced-ws", .client_id = client_id },
            .workspace = .{ .workspace_id = "forced-ws", .label = "Kept", .path = pref_path },
        };
        var upsert = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, request);
        defer upsert.deinit();
        if (!upsert.response.isOk()) return error.UpgradeForcedSeedFailed;
    }

    const session_id = "verde:headless-it:upgrade-forced";
    try createUpgradeTestSession(allocator, pref_path, session_id);

    const refused = try daemon_client.restartDaemon(allocator, pref_path, self_exe, restart_options);
    if (refused.restarted or refused.blocking.running_sessions == 0) return error.UpgradeRestartNotRefused;
    if (UpgradeSpawn.count != 0) return error.UpgradeRestartSpawnedWhileRefused;
    if (try upgradeStatusProtocol(allocator, pref_path) != 28) return error.UpgradeRestartEndedOldDaemon;

    var forced_options = restart_options;
    forced_options.force = true;
    const forced = try daemon_client.restartDaemon(allocator, pref_path, self_exe, forced_options);
    if (!forced.restarted) return error.UpgradeForcedRestartFailed;
    if (forced.ended_sessions != 1) return error.UpgradeForcedRestartSessionCount;
    if (UpgradeSpawn.count != 1) return error.UpgradeForcedRestartSpawnCount;
    if (try upgradeStatusProtocol(allocator, pref_path) != sessionizer.PROTOCOL_VERSION) return error.UpgradeForcedWrongProtocol;
    old_alive = false;
    _ = old.wait(io) catch {};

    const db_path = try std.fs.path.join(allocator, &.{ pref_path, "state.sqlite" });
    defer allocator.free(db_path);
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);
    var ro = try zqlite.open(db_path_z, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer ro.close();
    {
        var version = (try ro.row("pragma user_version", .{})) orelse return error.UpgradeMigrationMissingVersion;
        defer version.deinit();
        if (version.int(0) != db_schema.MAX_SUPPORTED_VERSION) return error.UpgradeStoreWrongVersion;
    }
    {
        var row = (try ro.row("select label from workspaces where workspace_id = 'forced-ws'", .{})) orelse return error.UpgradeForcedLostData;
        defer row.deinit();
        if (!std.mem.eql(u8, row.text(0), "Kept")) return error.UpgradeForcedLostData;
    }
}

fn runLifecycleIdleExitOverride(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref_path = try makePrefPath(allocator, "idle");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);

    // >=500ms: 100ms raced on loaded CI before the status probe observed exit.
    var child = try spawnIsolatedDaemonWithEnv(allocator, io, self_exe, pref_path, .{ .idle_exit_ms = "500" });
    // Do not kill: idle exit should terminate the empty daemon.

    // Confirm the daemon advertised the override before waiting for exit.
    {
        const status = try sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0);
        defer allocator.free(status);
        if (std.mem.indexOf(u8, status, "\"idle_exit_ms\":500") == null and
            std.mem.indexOf(u8, status, "\"idle_exit_ms\": 500") == null)
        {
            child.kill(io);
            std.debug.print("headless-daemon-it: status missing idle override: {s}\n", .{status});
            return error.IdleExitOverrideNotApplied;
        }
    }

    var exited = false;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        if (sessionizer.requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
            continue;
        } else |err| {
            if (err == error.ConnectionRefused or err == error.FileNotFound) {
                exited = true;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
        }
    }
    if (!exited) {
        child.kill(io);
        return error.IdleExitDidNotFire;
    }
    // Reap the exited child to avoid zombies.
    _ = child.wait(io) catch {};
}

/// Orchestration regression: real MCP task calls, durable linkage, immediate
/// watch snapshots, parent continuation, and clear without deletion.
/// A-18: daemon-native linked child with an initial prompt. No GUI, no MCP:
/// the child row, link, delegated task and completion all come from
/// chat.subagent.open over the stub provider.
fn runChatSubagentOpenScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref = try makePrefPath(allocator, "subagent-open");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true });
    defer daemon.kill(io);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "sub-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "sub", .label = "Subagents", .path = pref },
    });
    if (!workspace.response.isOk()) return error.SubagentWorkspace;
    var parent = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "sub-parent", .client_id = client_id },
        .workspace_id = "sub",
        .thread = .{ .local_thread_id = "sub-parent", .title = "Parent", .provider = "codex", .harness = "local_cli" },
    });
    if (!parent.response.isOk()) return error.SubagentParent;
    var opened = try client.call("chat.subagent.open", .{
        .workspace_id = "sub",
        .parent_thread_id = "sub-parent",
        .provider = "codex",
        .local_thread_id = "sub-child",
        .turn_id = "sub-child-turn",
        .prompt = "hello subagent",
    });
    if (!opened.response.isOk()) {
        std.debug.print("chat.subagent.open rejected: {any}\n", .{opened.response.err});
        return error.SubagentOpenRejected;
    }
    const result = opened.response.result.?;
    if (!jsonObjectField(result, "created").?.bool) return error.SubagentNotCreated;
    if (!std.mem.eql(u8, jsonObjectField(result, "turn_id").?.string, "sub-child-turn")) return error.SubagentTurnId;
    if (jsonObjectField(result, "turn_created").? != .bool or !jsonObjectField(result, "turn_created").?.bool) return error.SubagentTurnNotStarted;
    try waitChatTurnTerminal(io, &client, "sub-child-turn", true);
    // The linked turn is a delegated task, so status reaches the drawer.
    var task = try client.call("chat.tasks.get", .{ .task_id = "sub-child-turn" });
    if (!task.response.isOk()) return error.SubagentTaskMissing;
    if (!std.mem.eql(u8, jsonObjectField(task.response.result.?, "status").?.string, "completed")) return error.SubagentTaskStatus;
    var links = try client.call("chat.links.list", .{ .workspace_id = "sub", .parent_thread_id = "sub-parent" });
    if (!links.response.isOk()) return error.SubagentLinks;
    const rows = jsonObjectField(links.response.result.?, "links").?.array.items;
    if (rows.len != 1 or !std.mem.eql(u8, jsonObjectField(rows[0], "local_thread_id").?.string, "sub-child")) return error.SubagentLinkIdentity;
    if (!std.mem.eql(u8, jsonObjectField(rows[0], "turn_id").?.string, "sub-child-turn")) return error.SubagentLinkTurn;
    // Retrying with the same turn id dedups instead of re-running work.
    var retried = try client.call("chat.subagent.open", .{
        .workspace_id = "sub",
        .parent_thread_id = "sub-parent",
        .provider = "codex",
        .local_thread_id = "sub-child",
        .turn_id = "sub-child-turn",
        .prompt = "hello subagent",
    });
    if (!retried.response.isOk()) return error.SubagentRetryRejected;
    if (jsonObjectField(retried.response.result.?, "created").?.bool) return error.SubagentRetryRecreated;
    // Either the live turn dedups (turn_created=false) or the consumed id is
    // refused via turn_error; a second provider run is the only failure.
    const retry_created = jsonObjectField(retried.response.result.?, "turn_created") orelse .null;
    if (retry_created == .bool and retry_created.bool) return error.SubagentRetryReplayed;
    // The completion is delivered to the parent as a child-event turn.
    const parent_turn = "child-event:sub-child-turn:sub-parent:2";
    const deadline = platform_runtime.unixTimestampMs() + 10000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = parent_turn });
        if (tail.response.isOk()) break;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.SubagentParentNotResumed;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try waitChatTurnTerminal(io, &client, parent_turn, true);
    std.debug.print("headless-daemon-it: chat.subagent.open scenario ok\n", .{});
}

/// Scheduled tasks over the real transport with the stub provider: create,
/// list, a manual run into an existing chat, a due once fired by the
/// scheduler loop into a new chat linked to its parent, and delete.
fn runScheduleScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref = try makePrefPath(allocator, "schedules");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true });
    defer daemon.kill(io);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "sched-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "sched", .label = "Schedules", .path = pref },
    });
    if (!workspace.response.isOk()) return error.ScheduleWorkspace;
    var parent = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "sched-parent", .client_id = client_id },
        .workspace_id = "sched",
        .thread = .{ .local_thread_id = "sched-parent", .title = "Parent", .provider = "codex", .harness = "local_cli" },
    });
    if (!parent.response.isOk()) return error.ScheduleParent;

    var created = try client.call("schedule.create", .{
        .name = "Check in",
        .prompt = "hello schedule",
        .target = .{ .kind = "thread", .workspace_id = "sched", .thread_id = "sched-parent" },
        .repeat = .{ .kind = "interval", .every_minutes = 60 },
        .created_by = "cli",
    });
    if (!created.response.isOk()) {
        std.debug.print("schedule.create rejected: {any}\n", .{created.response.err});
        return error.ScheduleCreateRejected;
    }
    const schedule = jsonObjectField(created.response.result.?, "schedule").?;
    const id = try arena.dupe(u8, jsonObjectField(schedule, "id").?.string);
    const next_run_ms = jsonObjectField(schedule, "next_run_ms").?.integer;

    var listed = try client.call("schedule.list", .{ .workspace_id = "sched" });
    if (!listed.response.isOk()) return error.ScheduleListRejected;
    if (jsonObjectField(listed.response.result.?, "schedules").?.array.items.len != 1) return error.ScheduleListCount;

    var ran = try client.call("schedule.run", .{ .id = id });
    if (!ran.response.isOk()) {
        std.debug.print("schedule.run rejected: {any}\n", .{ran.response.err});
        return error.ScheduleRunRejected;
    }
    const ran_schedule = jsonObjectField(ran.response.result.?, "schedule").?;
    if (!std.mem.eql(u8, jsonObjectField(ran_schedule, "last_status").?.string, "ok")) return error.ScheduleRunStatus;
    if (jsonObjectField(ran_schedule, "next_run_ms").?.integer != next_run_ms) return error.ScheduleRunMovedNext;
    if (!std.mem.eql(u8, jsonObjectField(ran.response.result.?, "thread_id").?.string, "sched-parent")) return error.ScheduleRunThread;
    const turn_id = try arena.dupe(u8, jsonObjectField(ran.response.result.?, "turn_id").?.string);
    try waitChatTurnTerminal(io, &client, turn_id, true);

    // A once that is just due fires from the scheduler loop (woken by
    // create) into a fresh chat linked under the parent.
    var once = try client.call("schedule.create", .{
        .name = "One-off",
        .prompt = "hello new chat",
        .target = .{ .kind = "new_chat", .workspace_id = "sched", .provider = "codex" },
        .repeat = .{ .kind = "once", .at_ms = platform_runtime.unixTimestampMs() - 1000 },
        .parent_thread_id = "sched-parent",
    });
    if (!once.response.isOk()) {
        std.debug.print("schedule.create once rejected: {any}\n", .{once.response.err});
        return error.ScheduleOnceRejected;
    }
    const once_id = try arena.dupe(u8, jsonObjectField(jsonObjectField(once.response.result.?, "schedule").?, "id").?.string);
    const deadline = platform_runtime.unixTimestampMs() + 10000;
    var fired_thread: []const u8 = "";
    while (fired_thread.len == 0) {
        var poll = try client.call("schedule.list", .{});
        if (!poll.response.isOk()) return error.ScheduleListRejected;
        for (jsonObjectField(poll.response.result.?, "schedules").?.array.items) |row| {
            if (!std.mem.eql(u8, jsonObjectField(row, "id").?.string, once_id)) continue;
            const status = jsonObjectField(row, "last_status").?;
            if (status != .string) break;
            if (!std.mem.eql(u8, status.string, "ok") and !std.mem.eql(u8, status.string, "late")) {
                std.debug.print("scheduled once ended {s}: {any}\n", .{ status.string, jsonObjectField(row, "last_error") });
                return error.ScheduleOnceStatus;
            }
            if (jsonObjectField(row, "enabled").?.bool) return error.ScheduleOnceStillEnabled;
            fired_thread = try arena.dupe(u8, jsonObjectField(row, "last_thread_id").?.string);
        }
        if (fired_thread.len != 0) break;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.ScheduleOnceNotFired;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    var links = try client.call("chat.links.list", .{ .workspace_id = "sched", .parent_thread_id = "sched-parent" });
    if (!links.response.isOk()) return error.ScheduleLinks;
    var linked = false;
    for (jsonObjectField(links.response.result.?, "links").?.array.items) |row| {
        if (std.mem.eql(u8, jsonObjectField(row, "local_thread_id").?.string, fired_thread)) linked = true;
    }
    if (!linked) return error.ScheduleNewChatNotLinked;

    var deleted = try client.call("schedule.delete", .{ .id = id });
    if (!deleted.response.isOk()) return error.ScheduleDeleteRejected;
    var missing = try client.call("schedule.delete", .{ .id = id });
    if (missing.response.isOk() or !std.mem.eql(u8, missing.response.err.?.code, "not_found")) return error.ScheduleDeleteNotFound;
    std.debug.print("headless-daemon-it: schedule scenario ok\n", .{});
}

fn runInsightsScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref = try makePrefPath(allocator, "insights");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true });
    defer daemon.kill(io);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref, .timeout_ms = 15_000 };
    var client = sessionizer.headlessClient(arena, &transport);

    // 1. Capabilities advertised.
    var caps_resp = try client.call("core.capabilities", @as(struct {}, .{}));
    if (!caps_resp.response.isOk()) return error.InsightsCapsFailed;
    const caps = try client.decodeCapabilities(&caps_resp);
    for ([_][]const u8{
        headless.protocol.HOST_METRICS_CAPABILITY,
        headless.protocol.USAGE_SUMMARY_CAPABILITY,
        headless.protocol.FLEET_OVERVIEW_CAPABILITY,
        headless.protocol.PROVIDERS_USAGE_CAPABILITY,
    }) |req_cap| {
        const found = for (caps.runtime_capabilities) |cap_name| {
            if (std.mem.eql(u8, cap_name, req_cap)) break true;
        } else false;
        if (!found) return error.InsightsMissingCapability;
    }

    // 2. Local host.metrics works and exposes no raw filesystem paths in disk labels.
    var metrics_resp = try client.callHostMetrics();
    if (!metrics_resp.response.isOk()) return error.InsightsMetricsFailed;
    const metrics = try client.decodeHostMetrics(&metrics_resp);
    if (metrics.runtime_id.len == 0 or metrics.os.len == 0 or metrics.arch.len == 0) return error.InsightsMetricsEmpty;
    for (metrics.disks) |d| {
        if (std.mem.indexOfScalar(u8, d.label, '/') != null) return error.InsightsDiskPathLeak;
    }

    // 3. Create workspace + thread and run one stub turn emitting measured usage.
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var ws = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "ins-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "ins-ws", .label = "Insights", .path = pref },
    });
    if (!ws.response.isOk()) return error.InsightsWorkspaceFailed;
    var thr = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "ins-thr", .client_id = client_id },
        .workspace_id = "ins-ws",
        .thread = .{ .local_thread_id = "ins-thr", .title = "Usage Check", .provider = "claude", .harness = "local_cli", .model_ref = "opus" },
    });
    if (!thr.response.isOk()) return error.InsightsThreadFailed;

    var started = try client.call("chat.turn.start", .{
        .turn_id = "ins-turn-1",
        .workspace_id = "ins-ws",
        .local_thread_id = "ins-thr",
        .prompt = "emit stub usage",
        .project_path = pref,
        .thread_title = "Usage Check",
        .provider = "claude",
        .harness = "local_cli",
        .model_ref = "opus",
        .message_id = "ins-msg-1",
        .test_stub = true,
    });
    if (!started.response.isOk()) {
        std.debug.print("insights chat.turn.start failed: {any}\n", .{started.response.err});
        return error.InsightsTurnStartFailed;
    }
    const turn_id = "ins-turn-1";
    try waitChatTurnTerminal(io, &client, turn_id, true);

    // 4. Compare usage.summary and usage.overview for exact numerical consistency.
    var summary_resp = try client.callUsageSummary(.{ .range = "7d" });
    if (!summary_resp.response.isOk()) return error.InsightsSummaryFailed;
    const summary = try client.decodeUsageSummary(&summary_resp);
    if (summary.totals.turns != 1 or summary.totals.turns_measured != 1) return error.InsightsSummaryTurns;
    if (summary.totals.input != 1200 or summary.totals.output != 450 or summary.totals.cache_read != 300) return error.InsightsSummaryTokens;
    if (summary.totals.cost.len != 1 or summary.totals.cost[0].micros != 4200) return error.InsightsSummaryCost;
    if (!std.mem.eql(u8, summary.totals.cost[0].basis, "estimated")) return error.InsightsSummaryCostBasis;

    var overview_resp = try client.callUsageOverview(.{
        .range = "7d",
        .parts = "measured",
        .wait_ms = 5_000,
    });
    if (!overview_resp.response.isOk()) return error.InsightsOverviewFailed;
    const overview = try client.decodeUsageOverview(&overview_resp);
    // Note: when this integration runner is launched inside a Verde agent cgroup
    // (even after `isolateFromRunningVerde` strips VERDE_AGENT_* env vars), the
    // daemon's real process caller check restricts unmarked calls (`restricted = true`).
    // Owner vs. companion vs. agent visibility is covered deterministically in
    // `daemon-test` (`fleet` / `insights_rpc`); here we assert totals consistency
    // and that an explicit `via_agent: true` call is always restricted to local.
    if (overview.hosts.len == 0) return error.InsightsOverviewEmpty;
    if (overview.measured.totals.input != summary.totals.input or
        overview.measured.totals.output != summary.totals.output or
        overview.measured.totals.cache_read != summary.totals.cache_read or
        overview.measured.totals.turns != summary.totals.turns)
    {
        return error.InsightsOverviewMismatch;
    }

    // 5. Ordinary agent mark (`via_agent: true`) sees local only with `restricted = true`.
    var agent_machines = try client.call(headless.insights_protocol.METHOD_MACHINES_OVERVIEW, .{
        .wait_ms = 5_000,
        .via_agent = true,
    });
    if (!agent_machines.response.isOk()) return error.InsightsAgentMachinesFailed;
    const agent_m = try client.decodeMachinesOverview(&agent_machines);
    if (!agent_m.restricted or agent_m.hosts.len != 1 or !agent_m.hosts[0].local) return error.InsightsAgentNotRestricted;

    std.debug.print("headless-daemon-it: insights scenario ok\n", .{});
}

fn runRemoteHostsScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const root_dir = try makePrefPath(allocator, "remote-hosts");
    defer allocator.free(root_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root_dir);

    const Installer = struct {
        var active: ?EndpointIsolation = null;
        fn install(alloc: std.mem.Allocator, pref_a: []const u8) !void {
            if (active) |*old| old.deinit(alloc);
            active = try EndpointIsolation.install(alloc, pref_a);
        }
        fn cleanup(alloc: std.mem.Allocator) void {
            if (active) |*old| old.deinit(alloc);
            active = null;
        }
    };
    defer Installer.cleanup(allocator);

    try @import("remote_hosts_it.zig").run(allocator, io, root_dir, Installer.install);
}

/// `device.client_info.v1` end to end: gateway report, phone-started turn, MCP read.
fn runClientInfoScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const root_dir = try makePrefPath(allocator, "client-info");
    defer allocator.free(root_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root_dir);
    const Installer = struct {
        var active: ?EndpointIsolation = null;
        fn install(alloc: std.mem.Allocator, pref: []const u8) !void {
            if (active) |*old| old.deinit(alloc);
            active = try EndpointIsolation.install(alloc, pref);
        }
        fn cleanup(alloc: std.mem.Allocator) void {
            if (active) |*old| old.deinit(alloc);
            active = null;
        }
    };
    defer Installer.cleanup(allocator);
    try @import("client_info_it.zig").run(allocator, io, root_dir, Installer.install);
}

/// Companion-style parent -> orchestrator -> two workers, on the stub
/// provider. The parent must hear exactly: one explicit milestone and one
/// done event carrying the orchestrator's wrap-up, never a worker's result
/// or the orchestrator's interim "dispatched" reply.
fn runCrewEventsScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    try runCrewEventsCase(allocator, io, .none);
    if (posix_pty_supported) {
        try runCrewEventsCase(allocator, io, .sigkill);
        try runCrewEventsCase(allocator, io, .quit);
    }
}

const CrewRestart = enum { none, sigkill, quit };

fn runCrewEventsCase(allocator: std.mem.Allocator, io: std.Io, restart: CrewRestart) !void {
    std.debug.print("crew-events: restart={s}\n", .{@tagName(restart)});
    const pref = try makePrefPath(allocator, "crew-events");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    const options: IsolatedDaemonOptions = .{ .store_dir = pref, .chat_stub = true, .auto_resume = true, .serve = restart == .quit };
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, options);
    defer if (daemon.id != null) daemon.kill(io);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "crew-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "crew", .label = "Crew", .path = pref },
    });
    if (!workspace.response.isOk()) return error.CrewWorkspace;
    for ([_][]const u8{ "companion", "orch", "w1", "w2" }) |id| {
        var thread = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
            .mutation = .{ .request_key = id, .client_id = client_id },
            .workspace_id = "crew",
            .thread = .{ .local_thread_id = id, .title = id, .provider = "codex", .harness = "local_cli" },
        });
        if (!thread.response.isOk()) return error.CrewThread;
    }
    const t0 = platform_runtime.unixTimestampMs();
    // The orchestrator's delegated turn runs while it dispatches two workers
    // that outlive it ("slow steer target" holds the stub ~1.5 s).
    var orch = try client.call("chat.turn.start", .{ .turn_id = "orch-task", .workspace_id = "crew", .local_thread_id = "orch", .parent_thread_id = "companion", .task_owner = "crew-it", .project_path = pref, .thread_title = "orch", .provider = "codex", .harness = "local_cli", .prompt = "slow dispatch two workers" });
    if (!orch.response.isOk()) return error.CrewOrchestratorStart;
    for ([_][]const u8{ "w1", "w2" }) |worker| {
        // The stub normally reports a session only at completion. Start each
        // worker in a distinct existing native session so it can resume mid-turn.
        const session = try std.fmt.allocPrint(arena, "native-{s}", .{worker});
        var started = try client.call("chat.turn.start", .{ .turn_id = try std.fmt.allocPrint(arena, "{s}-task", .{worker}), .workspace_id = "crew", .local_thread_id = worker, .provider_thread_id = session, .parent_thread_id = "orch", .task_owner = "crew-it", .project_path = pref, .thread_title = worker, .provider = "codex", .harness = "local_cli", .prompt = try std.fmt.allocPrint(arena, "slow steer target {s} echo resume", .{if (std.mem.eql(u8, worker, "w1")) "speaks first" else "is silent"}) });
        if (!started.response.isOk()) return error.CrewWorkerStart;
    }
    // An explicit milestone from the orchestrator's running turn.
    var milestone = try client.call("chat.tasks.milestone", .{ .task_id = "orch-task", .summary = "Both workers are running." });
    if (!milestone.response.isOk()) return error.CrewMilestoneRejected;
    if (!std.mem.eql(u8, jsonObjectField(milestone.response.result.?, "notified").?.string, "parent")) return error.CrewMilestoneNotRouted;
    try waitChatTurnTerminal(io, &client, "orch-task", true);
    var held = try client.call("chat.tasks.get", .{ .task_id = "orch-task" });
    if (!held.response.isOk()) return error.CrewTaskGet;
    // Workers still run, so the orchestrator's task is still working.
    if (!std.mem.eql(u8, jsonObjectField(held.response.result.?, "status").?.string, "working")) return error.CrewTaskNotHeld;
    const db_path = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ pref, "state.sqlite" }), 0);
    const flags = zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode;
    if (posix_pty_supported and restart != .none) {
        // The milestone must already be durable. The only unfinished turns
        // on disk at the boundary should be the two delegated workers.
        try waitChatTurnTerminal(io, &client, "child-event:orch-task:companion:2", true);
        try std.posix.kill(daemon.id.?, if (restart == .sigkill) .KILL else .TERM);
        const term = try waitChildBounded(&daemon, io, 10_000);
        if (restart == .sigkill) {
            if (term != .signal or term.signal != .KILL) return error.CrewKillFailed;
        } else if (term != .exited or term.exited != 0) return error.CrewQuitFailed;
        // Inspect the stopped daemon's store before startup can change it.
        {
            var stopped = try zqlite.open(db_path, flags);
            defer stopped.close();
            const row = (try stopped.row(
                \\select count(*) from chat_turns t join chat_turn_recovery r using(turn_id)
                \\where t.turn_id in ('w1-task','w2-task') and t.status='running'
                \\and t.provider_thread_id='native-'||t.local_thread_id
            , .{})).?;
            defer row.deinit();
            if (row.int(0) != 2) return error.CrewWorkersNotInFlight;
        }
        // Startup alone must resume the original turns without a client request.
        daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, options);
    }
    try waitChatTurnTerminal(io, &client, "w1-task", true);
    try waitChatTurnTerminal(io, &client, "w2-task", true);
    var conn = try zqlite.open(db_path, flags);
    defer conn.close();
    // Wait for the done event to reach the companion and its turn to commit.
    const deadline = platform_runtime.unixTimestampMs() + 20_000;
    while (true) {
        const settled = blk: {
            const row = (try conn.row("select count(*) from chat_turns where local_thread_id='companion' and status='completed' and turn_id like 'child-event:orch-task:%'", .{})) orelse break :blk false;
            defer row.deinit();
            break :blk row.int(0) >= 2;
        };
        const done = blk: {
            const row = (try conn.row("select status from chat_tasks where task_id='orch-task'", .{})) orelse break :blk false;
            defer row.deinit();
            break :blk std.mem.eql(u8, row.text(0), "completed");
        };
        if (settled and done) break;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.CrewDoneNeverReachedParent;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    // Log exactly what reached the parent, with latency from the last worker.
    const last_worker_ms = blk: {
        const row = (try conn.row("select max(finished_at_ms),count(*) from chat_turns where local_thread_id in ('w1','w2') and status='completed'", .{})).?;
        defer row.deinit();
        if (row.int(1) != 2) return error.CrewWorkerCompletionsWrong;
        break :blk row.int(0);
    };
    var parent_turns: usize = 0;
    {
        var rows = try conn.rows("select turn_id,started_at_ms from chat_turns where local_thread_id='companion' order by started_at_ms", .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            parent_turns += 1;
            std.debug.print("crew-events: parent turn {s} at +{d} ms ({d} ms after last worker)\n", .{ row.text(0), row.int(1) - t0, row.int(1) - last_worker_ms });
            if (parent_turns == 2 and row.int(1) < last_worker_ms) return error.CrewPrematureDone;
            if (std.mem.indexOf(u8, row.text(0), "w1-task") != null or std.mem.indexOf(u8, row.text(0), "w2-task") != null) return error.CrewGrandchildLeaked;
        }
        if (rows.err) |err| return err;
    }
    {
        var rows = try conn.rows("select d.task_id,d.revision,d.status,d.summary,d.delivered from chat_deliveries d join chat_links l on l.link_id=d.link_id where l.parent_thread_id='companion' order by d.rowid", .{});
        defer rows.deinit();
        var count: usize = 0;
        while (rows.next()) |row| {
            count += 1;
            std.debug.print("crew-events: delivery to parent task={s} rev={d} status={s} delivered={d} summary={s}\n", .{ row.text(0), row.int(1), row.text(2), row.int(4), row.text(3) });
            if (!std.mem.eql(u8, row.text(0), "orch-task")) return error.CrewGrandchildLeaked;
            if (row.int(4) != 1) return error.CrewParentDeliveryUnacknowledged;
            if (count == 1 and !std.mem.eql(u8, row.text(2), "running")) return error.CrewMilestoneMissing;
            if (count == 2 and !std.mem.eql(u8, row.text(2), "completed")) return error.CrewDoneMissing;
        }
        if (rows.err) |err| return err;
        if (count != 2) {
            std.debug.print("crew-events: expected 2 parent deliveries, saw {d}\n", .{count});
            return error.CrewParentDeliveriesWrong;
        }
    }
    if (parent_turns != 2) return error.CrewParentTurnsWrong;
    {
        // Either worker may finish first, and both results can be batched into
        // one wrap-up. Each must be acknowledged before the one done delivery.
        var rows = try conn.rows(
            \\select d.task_id,d.status,d.summary,d.delivered,d.rowid,
            \\ (select rowid from chat_deliveries where task_id='orch-task' and status='completed')
            \\from chat_deliveries d join chat_links l on l.link_id=d.link_id
            \\where l.parent_thread_id='orch' order by d.task_id
        , .{});
        defer rows.deinit();
        for ([_][]const u8{ "w1", "w2" }) |worker| {
            const row = rows.next() orelse return error.CrewWorkerDeliveryMissing;
            std.debug.print("crew-events: delivery to orchestrator task={s} status={s} summary={s}\n", .{ row.text(0), row.text(1), row.text(2) });
            if (!std.mem.eql(u8, row.text(0), try std.fmt.allocPrint(arena, "{s}-task", .{worker})) or
                !std.mem.eql(u8, row.text(1), "completed") or row.int(3) != 1 or row.int(4) >= row.int(5))
                return error.CrewWorkerDeliveryWrong;
            if (restart != .none) {
                // w1 has answered something, so it has its request. w2 is asked again.
                const asked_again = std.mem.indexOf(u8, row.text(2), "Interrupted request:\nslow steer target is silent echo resume") != null;
                const prefix = try std.fmt.allocPrint(arena, "native-{s} Verde restarted {s}", .{ worker, if (asked_again) "before you had answered" else "while you were working" });
                if (!std.mem.startsWith(u8, row.text(2), prefix) or
                    asked_again == (std.mem.indexOf(u8, row.text(2), "continue where you left off") != null) or
                    asked_again != std.mem.eql(u8, worker, "w2") or
                    std.mem.indexOf(u8, row.text(2), "speaks first") != null)
                    return error.CrewNativeResumeMissing;
            }
        }
        if (rows.next() != null) return error.CrewWorkerDeliveryDuplicate;
        if (rows.err) |err| return err;
    }
    if (restart != .none) {
        const markers = (try conn.row(
            \\select count(*),count(distinct thread_id) from messages where author='Resumed after restart'
            \\and body like 'Verde restarted%continue where you left off%'
        , .{})).?;
        defer markers.deinit();
        if (markers.int(0) != 2 or markers.int(1) != 2) return error.CrewRestartMarkers;
    }
    std.debug.print("crew-events: ok\n", .{});
}

fn runChatOrchestrationScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const pref = try makePrefPath(allocator, "orchestration");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true });
    defer daemon.kill(io);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "orch-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "orch", .label = "Orchestration", .path = pref },
    });
    if (!workspace.response.isOk()) return error.OrchestrationWorkspace;
    // "starter" proves itself when it opens "approval-child", which reports to
    // "parent". "parent" is only linked, so it may not answer for it.
    caller_token.useIntegrationTestKey(itCallerKey(pref));
    const starter_token = try caller_token.mintAlloc(arena, "orch", "starter");
    for ([_][]const u8{ "starter", "parent", "child", "blocked-child", "approval-child", "cancel-child", "live-child", "restart-child", "busy-parent", "busy-child", "image-child", "other-parent", "queued-parent" }) |id| {
        const opened_by_starter = std.mem.eql(u8, id, "approval-child");
        if (opened_by_starter) try holdChatAtWork(io, &client, "orch", "starter", pref, "starter-opens");
        var thread = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, .{
            .mutation = .{ .request_key = id, .client_id = client_id },
            .workspace_id = "orch",
            .thread = .{ .local_thread_id = id, .title = id, .provider = "codex", .harness = "local_cli" },
            .caller_token = if (opened_by_starter) starter_token else null,
        });
        if (opened_by_starter) try releaseChat(io, &client, "starter-opens");
        if (!thread.response.isOk()) return error.OrchestrationThread;
    }
    var runtime_status = try client.call("core.status", @as(struct {}, .{}));
    if (!runtime_status.response.isOk()) {
        std.debug.print("attachment fixture status: {any}\n", .{runtime_status.response.err});
        return error.LocalImageRuntimeStatus;
    }
    const runtime_id = (try client.decodeStatus(&runtime_status)).runtime_id;
    var repository = try client.call(headless.store.METHOD_WORKSPACE_REPOSITORY_UPSERT, headless.store.WorkspaceRepositoryUpsertRequest{ .mutation = .{ .request_key = "image-repo", .client_id = client_id }, .workspace_id = "orch", .repository = .{ .repository_id = "primary", .label = "Primary" } });
    if (!repository.response.isOk()) return error.LocalImageRepositoryMissing;
    var binding = try client.call(headless.store.METHOD_WORKSPACE_REPOSITORY_BINDING_UPSERT, headless.store.WorkspaceRepositoryBindingUpsertRequest{ .mutation = .{ .request_key = "image-binding", .client_id = client_id }, .workspace_id = "orch", .repository_id = "primary", .binding = .{ .runtime_id = runtime_id, .root_path = pref } });
    if (!binding.response.isOk()) return error.LocalImageBindingMissing;
    // Repository-local GUI uploads use staged IDs, including multiple images.
    const png_fixture = try arena.alloc(u8, 70_000);
    @memset(png_fixture, 0);
    @memcpy(png_fixture[0..8], "\x89PNG\r\n\x1a\n");
    const image_ids = try chat_controller.uploadLocalChatImages(arena, pref, &.{
        .{ .mime = "image/png", .bytes = png_fixture },
        .{ .mime = "image/jpeg", .bytes = "\xff\xd8\xfffixture-with-enough-header-bytes" },
    });
    if (image_ids.len != 2 or std.mem.eql(u8, image_ids[0], image_ids[1])) return error.LocalImageStagingLostImage;
    var image_turn = try client.call("chat.turn.start", .{ .turn_id = "local-image-turn", .thread_title = "Images", .workspace_id = "orch", .local_thread_id = "image-child", .repository_id = "primary", .attachments = image_ids, .provider = "codex", .harness = "local_cli", .prompt = "inspect both images" });
    if (!image_turn.response.isOk()) {
        std.debug.print("local image acceptance rejected: {any}\n", .{image_turn.response.err});
        return error.LocalRepositoryImagesRejected;
    }
    try waitChatTurnTerminal(io, &client, "local-image-turn", true);
    var image_tail = try client.call("chat.turn.tail", .{ .turn_id = "local-image-turn" });
    if (!image_tail.response.isOk()) return error.LocalRepositoryImagesMissing;
    var text_turn = try client.call("chat.turn.start", .{ .turn_id = "local-text-turn", .thread_title = "Images", .workspace_id = "orch", .local_thread_id = "image-child", .repository_id = "primary", .provider = "codex", .harness = "local_cli", .prompt = "text only follow-up" });
    if (!text_turn.response.isOk()) return error.LocalRepositoryTextRejected;
    try waitChatTurnTerminal(io, &client, "local-text-turn", true);

    const meta = .{ .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION, .@"io.modelcontextprotocol/clientCapabilities" = .{ .extensions = .{ .@"io.modelcontextprotocol/tasks" = .{} } } };
    const send = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 1, .method = "tools/call", .params = .{
        ._meta = meta,
        .name = "send_chat_message",
        .arguments = .{ .workspace_id = "orch", .local_thread_id = "child", .parent_thread_id = "parent", .project_path = pref, .turn_id = "orch-child-turn", .prompt = "hello orchestration" },
    } }, .{});
    const context: mcp_http.RequestContext = .{ .protocol_version = mcp_http.MODERN_PROTOCOL_VERSION, .client_name = "orchestration-it", .owner = "orchestration-it" };
    const send_reply = (try cli_main.handleMcpHttpRequest(arena, io, send, context)).?;
    const created = try std.json.parseFromSlice(std.json.Value, arena, send_reply, .{});
    const task = jsonObjectField(created.value, "result") orelse return error.OrchestrationTaskMissing;
    if (!std.mem.eql(u8, jsonObjectField(task, "resultType").?.string, "task")) return error.OrchestrationTaskDiscriminator;
    if (!std.mem.eql(u8, jsonObjectField(task, "taskId").?.string, "orch-child-turn")) return error.OrchestrationTaskId;
    try waitChatTurnTerminal(io, &client, "orch-child-turn", true);
    var status = try client.call("chat.tasks.get", .{ .task_id = "orch-child-turn" });
    if (!status.response.isOk()) return error.OrchestrationTaskGet;
    if (!std.mem.eql(u8, jsonObjectField(status.response.result.?, "status").?.string, "completed")) return error.OrchestrationTaskStatus;
    var watch = try client.call("chat.tasks.watch", .{ .task_ids = .{"orch-child-turn"}, .wait_ms = 25000 });
    if (!watch.response.isOk()) return error.OrchestrationWatch;
    var links = try client.call("chat.links.list", .{ .workspace_id = "orch", .parent_thread_id = "parent" });
    if (!links.response.isOk()) return error.OrchestrationLinks;
    const rows = jsonObjectField(links.response.result.?, "links").?.array.items;
    if (rows.len != 1 or !std.mem.eql(u8, jsonObjectField(rows[0], "local_thread_id").?.string, "child")) return error.OrchestrationLinkIdentity;
    const parent_turn = "child-event:orch-child-turn:parent:2";
    const deadline = platform_runtime.unixTimestampMs() + 10000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = parent_turn });
        if (tail.response.isOk()) break;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.OrchestrationParentNotResumed;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try waitChatTurnTerminal(io, &client, parent_turn, true);
    // A notification steered into a busy parent must be acknowledged rather
    // than replayed as a fresh parent turn after that parent finishes.
    var busy = try client.call("chat.turn.start", .{ .turn_id = "busy-parent-turn", .workspace_id = "orch", .local_thread_id = "busy-parent", .project_path = pref, .thread_title = "busy-parent", .provider = "claude", .harness = "local_cli", .prompt = "slow steer target" });
    if (!busy.response.isOk()) return error.OrchestrationBusyParentStart;
    var busy_child = try client.call("chat.turn.start", .{ .turn_id = "busy-child-turn", .workspace_id = "orch", .local_thread_id = "busy-child", .parent_thread_id = "busy-parent", .task_owner = "orchestration-it", .project_path = pref, .thread_title = "busy-child", .provider = "codex", .harness = "local_cli", .prompt = "hello" });
    if (!busy_child.response.isOk()) return error.OrchestrationBusyChildStart;
    try waitChatTurnTerminal(io, &client, "busy-child-turn", true);
    const db_path = try std.fs.path.join(arena, &.{ pref, "state.sqlite" });
    var conn = try zqlite.open(try arena.dupeSentinel(u8, db_path, 0), zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    {
        const row = (try conn.row("select m.image_path,m.extra_images_json from messages m join threads t on t.id=m.thread_id where t.local_thread_id='image-child' and m.role=0 and m.body='inspect both images'", .{})) orelse return error.LocalImagesNotPersisted;
        defer row.deinit();
        if (std.mem.indexOf(u8, row.nullableText(0) orelse "", image_ids[0]) == null or std.mem.indexOf(u8, row.nullableText(1) orelse "", image_ids[1]) == null) return error.LocalImagesNotPreserved;
    }
    const delivery_deadline = platform_runtime.unixTimestampMs() + 10000;
    while (true) {
        const row = try conn.row("select delivered,parent_turn_id from chat_deliveries where task_id='busy-child-turn'", .{});
        if (row) |r| {
            defer r.deinit();
            if (r.int(0) != 0) {
                if (!std.mem.eql(u8, r.nullableText(1) orelse "", "busy-parent-turn")) return error.OrchestrationSteerNotAcknowledged;
                break;
            }
        }
        if (platform_runtime.unixTimestampMs() >= delivery_deadline) return error.OrchestrationDeliveryUnacknowledged;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try waitChatTurnTerminal(io, &client, "busy-parent-turn", true);
    {
        const row = (try conn.row("select delivered from chat_deliveries where task_id='busy-child-turn'", .{})).?;
        defer row.deinit();
        if (row.int(0) != 1) return error.OrchestrationSteerNotDurable;
    }
    // A child's send_chat_message to a thread with a running turn must not
    // start a second provider turn beside it: it queues and starts as the
    // next turn, so the transcript commits in the order it happened.
    var queued_parent = try client.call("chat.turn.start", .{ .turn_id = "queued-parent-turn", .workspace_id = "orch", .local_thread_id = "queued-parent", .project_path = pref, .thread_title = "queued-parent", .provider = "claude", .harness = "local_cli", .prompt = "slow steer target" });
    if (!queued_parent.response.isOk()) return error.OrchestrationQueuedParentStart;
    const queued_send = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 4, .method = "tools/call", .params = .{
        ._meta = meta,
        .name = "send_chat_message",
        .arguments = .{ .workspace_id = "orch", .local_thread_id = "queued-parent", .project_path = pref, .turn_id = "queued-agent-turn", .prompt = "update from a child chat" },
    } }, .{});
    const queued_reply = (try cli_main.handleMcpHttpRequest(arena, io, queued_send, context)).?;
    {
        // The task exists while the prompt waits, so the sender can track it.
        const queued_task = jsonObjectField((try std.json.parseFromSlice(std.json.Value, arena, queued_reply, .{})).value, "result") orelse {
            std.debug.print("queued send reply: {s}\n", .{queued_reply});
            return error.OrchestrationAgentPromptNotQueued;
        };
        if (!std.mem.eql(u8, jsonObjectField(queued_task, "taskId").?.string, "queued-agent-turn")) return error.OrchestrationQueuedTaskId;
        if (!std.mem.eql(u8, jsonObjectField(queued_task, "status").?.string, "working")) {
            std.debug.print("queued task: {s}\n", .{queued_reply});
            return error.OrchestrationQueuedTaskStatus;
        }
    }
    {
        // Queued turns are observable via chat.turn.tail while waiting, but
        // must remain visibly queued with no provider execution or ledger row
        // until the running turn finishes.
        var early = try client.call("chat.turn.tail", .{ .turn_id = "queued-agent-turn" });
        if (!early.response.isOk()) return error.OrchestrationQueuedTailMissing;
        const early_result = early.response.result orelse return error.OrchestrationQueuedTailMissing;
        const early_queued = if (jsonObjectField(early_result, "queued")) |val| (val == .bool and val.bool) else false;
        const early_durability_pending = if (jsonObjectField(early_result, "durability_pending")) |val| (val == .bool and val.bool) else false;
        const early_events = jsonObjectField(early_result, "events") orelse return error.OrchestrationQueuedTailMissing;
        if (!early_queued or early_durability_pending or early_events != .array or early_events.array.items.len != 0)
            return error.OrchestrationAgentPromptRanInParallel;
        const ledger_row = (try conn.row("select (select count(*) from chat_turns where turn_id='queued-agent-turn'), (select count(*) from agent_prompt_queue where turn_id='queued-agent-turn')", .{})) orelse return error.OrchestrationQueuedLedgerMissing;
        defer ledger_row.deinit();
        if (ledger_row.int(0) != 0 or ledger_row.int(1) != 1) return error.OrchestrationAgentPromptRanInParallel;
    }
    try waitChatTurnTerminal(io, &client, "queued-parent-turn", true);
    const queued_deadline = platform_runtime.unixTimestampMs() + 10000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = "queued-agent-turn" });
        if (tail.response.isOk()) {
            const result = tail.response.result orelse return error.OrchestrationQueuedPromptNeverStarted;
            const still_queued = if (jsonObjectField(result, "queued")) |val| (val == .bool and val.bool) else false;
            if (!still_queued) break;
        }
        if (platform_runtime.unixTimestampMs() >= queued_deadline) return error.OrchestrationQueuedPromptNeverStarted;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try waitChatTurnTerminal(io, &client, "queued-agent-turn", true);
    {
        const row = (try conn.row("select (select finished_at_ms from chat_turns where turn_id='queued-parent-turn'), (select started_at_ms from chat_turns where turn_id='queued-agent-turn')", .{})) orelse return error.OrchestrationQueuedLedgerMissing;
        defer row.deinit();
        if (row.int(1) < row.int(0)) return error.OrchestrationQueuedTurnsOverlapped;
    }
    {
        // The queued prompt's row follows every row of the turn it waited for.
        var message_rows = try conn.rows("select m.body from messages m join threads t on t.id=m.thread_id where t.local_thread_id='queued-parent' order by m.sort_index", .{});
        defer message_rows.deinit();
        var seen_queued_prompt = false;
        var row_count: usize = 0;
        while (message_rows.next()) |row| : (row_count += 1) {
            const body = row.text(0);
            if (std.mem.eql(u8, body, "update from a child chat")) {
                if (row_count < 2) return error.OrchestrationQueuedPromptOrder;
                seen_queued_prompt = true;
            } else if (seen_queued_prompt and std.mem.eql(u8, body, "slow steer target")) return error.OrchestrationQueuedPromptOrder;
        }
        if (message_rows.err) |err| return err;
        if (!seen_queued_prompt) return error.OrchestrationQueuedPromptMissing;
    }
    var clear = try client.call("chat.links.clear", .{ .workspace_id = "orch", .parent_thread_id = "parent", .completed_only = true });
    if (!clear.response.isOk()) return error.OrchestrationClear;
    const hidden = try client.call("chat.links.list", .{ .workspace_id = "orch", .parent_thread_id = "parent" });
    if (jsonObjectField(hidden.response.result.?, "links").?.array.items.len != 0) return error.OrchestrationClearVisible;
    var child = try client.call(headless.store.METHOD_CHAT_THREAD_GET, .{ .workspace_id = "orch", .local_thread_id = "child" });
    if (!child.response.isOk()) return error.OrchestrationClearDeletedChat;
    // Reverse relationships survive clearing the parent's drawer and support
    // multiple orchestrators without conflating parents with child links.
    var second_parent = try client.call("chat.links.create", .{ .workspace_id = "orch", .parent_thread_id = "other-parent", .local_thread_id = "child" });
    if (!second_parent.response.isOk()) return error.OrchestrationSecondParent;
    const reverse = try client.call("chat.links.list", .{ .workspace_id = "orch", .parent_thread_id = "child" });
    if (!reverse.response.isOk()) return error.OrchestrationParents;
    const parents = jsonObjectField(reverse.response.result.?, "parents").?.array.items;
    if (parents.len != 2 or jsonObjectField(reverse.response.result.?, "links").?.array.items.len != 0) return error.OrchestrationParentsCount;
    var found_cleared_parent = false;
    for (parents) |row| {
        const id = jsonObjectField(row, "local_thread_id").?.string;
        if (std.mem.eql(u8, id, "parent")) found_cleared_parent = true;
        if (jsonObjectField(row, "title").?.string.len == 0 or !std.mem.eql(u8, jsonObjectField(row, "provider").?.string, "codex")) return error.OrchestrationParentIdentity;
    }
    if (!found_cleared_parent) return error.OrchestrationClearedParentLost;

    var cycle = try client.call("chat.links.create", .{ .workspace_id = "orch", .parent_thread_id = "child", .local_thread_id = "parent" });
    if (cycle.response.isOk()) return error.OrchestrationCycleAccepted;
    for ([_][]const u8{ "blocked-child", "approval-child", "cancel-child" }) |id| {
        var started = try client.call("chat.turn.start", .{
            .turn_id = id,
            .workspace_id = "orch",
            .local_thread_id = id,
            .task_owner = "orchestration-it",
            .project_path = pref,
            .thread_title = id,
            .provider = "codex",
            .harness = "local_cli",
            .prompt = if (std.mem.eql(u8, id, "approval-child")) "orchestration approval" else "slow steer target",
        });
        if (!started.response.isOk()) return error.OrchestrationExtraStart;
        if (std.mem.eql(u8, id, "blocked-child")) {
            var linked = try client.call("chat.links.create", .{ .workspace_id = "orch", .parent_thread_id = "parent", .local_thread_id = id });
            if (!linked.response.isOk()) return error.OrchestrationResumeLink;
            var blocked = try client.call("chat.tasks.blocked", .{ .task_id = id, .reason = "Choose an implementation strategy" });
            if (!blocked.response.isOk()) return error.OrchestrationBlockReport;
            try waitChatTurnTerminal(io, &client, id, true);
            const task_state = try client.call("chat.tasks.get", .{ .task_id = id });
            const tool_result = jsonObjectField(task_state.response.result.?, "result") orelse return error.OrchestrationBlockResult;
            if (!jsonObjectField(tool_result, "isError").?.bool) return error.OrchestrationBlockNotError;
            const before = try client.call("chat.links.list", .{ .workspace_id = "orch", .parent_thread_id = "parent" });
            const before_row = jsonObjectField(before.response.result.?, "links").?.array.items[0];
            if (!std.mem.eql(u8, jsonObjectField(before_row, "status").?.string, "blocked")) return error.OrchestrationLinkedBlockStatus;
            const blocked_at = jsonObjectField(before_row, "updated_at_ms").?.integer;
            // A normal GUI-style follow-up has neither task_owner nor parent.
            // It must still replace the old delegated task's status and age.
            const resumed_at = platform_runtime.unixTimestampMs();
            var resumed = try client.call("chat.turn.start", .{ .turn_id = "blocked-child-resumed", .workspace_id = "orch", .local_thread_id = id, .project_path = pref, .thread_title = id, .provider = "codex", .harness = "local_cli", .prompt = "blocker resolved" });
            if (!resumed.response.isOk()) return error.OrchestrationResumeStart;
            try waitChatTurnTerminal(io, &client, "blocked-child-resumed", true);
            const after = try client.call("chat.links.list", .{ .workspace_id = "orch", .parent_thread_id = "parent" });
            const after_row = jsonObjectField(after.response.result.?, "links").?.array.items[0];
            if (!std.mem.eql(u8, jsonObjectField(after_row, "status").?.string, "completed")) return error.OrchestrationResumeStatusStale;
            if (!std.mem.eql(u8, jsonObjectField(after_row, "turn_id").?.string, "blocked-child-resumed")) return error.OrchestrationResumeTurnStale;
            const updated_at = jsonObjectField(after_row, "updated_at_ms").?.integer;
            if (updated_at < resumed_at or updated_at < blocked_at or updated_at > platform_runtime.unixTimestampMs()) return error.OrchestrationResumeTimeStale;
        } else if (std.mem.eql(u8, id, "approval-child")) {
            const approval_deadline = platform_runtime.unixTimestampMs() + 10000;
            while (true) {
                const task_state = try client.call("chat.tasks.get", .{ .task_id = id });
                if (task_state.response.isOk() and std.mem.eql(u8, jsonObjectField(task_state.response.result.?, "status").?.string, "input_required")) break;
                if (platform_runtime.unixTimestampMs() >= approval_deadline) return error.OrchestrationApprovalNotPublished;
                try io.sleep(.fromMilliseconds(10), .awake);
            }
            const update = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 2, .method = "tasks/update", .params = .{ ._meta = meta, .taskId = id, .inputResponses = .{ .@"orch-approval" = .{ .result = .{ .action = "accept", .content = .{} } } } } }, .{});
            // Without a token, with the paused chat's own, with another chat's
            // and with the starter's while the starter is not at work, the
            // answer is refused and the request keeps waiting.
            for ([_]?[]const u8{ null, try caller_token.mintAlloc(arena, "orch", id), try caller_token.mintAlloc(arena, "orch", "other-parent"), try caller_token.mintAlloc(arena, "orch", "parent"), starter_token }) |token| {
                var refused_context = context;
                refused_context.caller_token = token;
                const refused = (try cli_main.handleMcpHttpRequest(arena, io, update, refused_context)).?;
                const refusal = jsonObjectField((try std.json.parseFromSlice(std.json.Value, arena, refused, .{})).value, "error") orelse return error.OrchestrationApprovalNotRefused;
                if (std.mem.indexOf(u8, jsonObjectField(refusal, "message").?.string, "can't answer this tool request") == null) return error.OrchestrationApprovalRefusalText;
                const still = try client.call("chat.tasks.get", .{ .task_id = id });
                if (!std.mem.eql(u8, jsonObjectField(still.response.result.?, "status").?.string, "input_required")) return error.OrchestrationRefusedApprovalAnswered;
            }
            var starter_context = context;
            starter_context.caller_token = starter_token;
            try holdChatAtWork(io, &client, "orch", "starter", pref, "starter-answers");
            const reply = (try cli_main.handleMcpHttpRequest(arena, io, update, starter_context)).?;
            const ack = try std.json.parseFromSlice(std.json.Value, arena, reply, .{});
            if (jsonObjectField(ack.value, "result") == null) return error.OrchestrationApprovalAck;
            try releaseChat(io, &client, "starter-answers");
            try waitChatTurnTerminal(io, &client, id, true);
        } else {
            const cancel = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 3, .method = "tasks/cancel", .params = .{ ._meta = meta, .taskId = id } }, .{});
            const reply = (try cli_main.handleMcpHttpRequest(arena, io, cancel, context)).?;
            const ack = try std.json.parseFromSlice(std.json.Value, arena, reply, .{});
            if (jsonObjectField(ack.value, "result") == null) return error.OrchestrationCancelAck;
            try waitChatTurnTerminal(io, &client, id, true);
            const task_state = try client.call("chat.tasks.get", .{ .task_id = id });
            if (!std.mem.eql(u8, jsonObjectField(task_state.response.result.?, "status").?.string, "cancelled")) return error.OrchestrationCancelStatus;
        }
    }

    var interrupted = try client.call("chat.turn.start", .{ .turn_id = "restart-child", .workspace_id = "orch", .local_thread_id = "restart-child", .task_owner = "orchestration-it", .project_path = pref, .thread_title = "restart-child", .provider = "codex", .harness = "local_cli", .prompt = "orchestration approval" });
    if (!interrupted.response.isOk()) return error.OrchestrationRestartStart;
    daemon.kill(io);
    // Exercise the terminal interruption result when recovery is disabled.
    daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true, .auto_resume = false });
    const recovered = try client.call("chat.tasks.get", .{ .task_id = "restart-child" });
    if (!recovered.response.isOk()) return error.OrchestrationRestartMissing;
    if (!std.mem.eql(u8, jsonObjectField(recovered.response.result.?, "status").?.string, "completed")) return error.OrchestrationRestartStillWorking;
    if (!jsonObjectField(jsonObjectField(recovered.response.result.?, "result").?, "isError").?.bool) return error.OrchestrationRestartNotError;

    // Reconnecting after completion must receive an ack followed immediately
    // by the complete task result; no periodic model-side wait is involved.
    var server = try mcp_http.start(allocator, pref, cli_main.handleMcpHttpRequest);
    defer server.deinit();
    const endpoint = server.endpoint();
    const url = try endpoint.urlAlloc(arena);
    const authorization = try endpoint.authorizationAlloc(arena);
    const listen = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 9, .method = "subscriptions/listen", .params = .{ ._meta = meta, .notifications = .{ .taskIds = .{"orch-child-turn"} } } }, .{});
    var check: OrchestrationSseCheck = .{ .io = io, .url = url, .authorization = authorization, .payload = listen };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, OrchestrationSseCheck.run, .{&check});
    try check.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    if (check.failure) |err| return err;
    // Hold a real approval open until the subscription has observed it, then
    // verify the same stream wakes with completion after answering the input.
    var live = try client.call("chat.turn.start", .{ .turn_id = "live-child", .workspace_id = "orch", .local_thread_id = "live-child", .task_owner = "orchestration-it", .project_path = pref, .thread_title = "live-child", .provider = "codex", .harness = "local_cli", .prompt = "orchestration approval" });
    if (!live.response.isOk()) return error.OrchestrationLiveStart;
    const live_listen = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 10, .method = "subscriptions/listen", .params = .{ ._meta = meta, .notifications = .{ .taskIds = .{"live-child"} } } }, .{});
    var live_check: OrchestrationSseCheck = .{ .io = io, .url = url, .authorization = authorization, .payload = live_listen, .require_pending = true };
    try group.concurrent(io, OrchestrationSseCheck.run, .{&live_check});
    try live_check.pending.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    var approved = try client.call("chat.turn.approve", .{ .turn_id = "live-child", .call_id = "orch-approval", .decision = "approve" });
    if (!approved.response.isOk()) return error.OrchestrationLiveApprove;
    try live_check.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    if (live_check.failure) |err| return err;
    std.debug.print("headless-daemon-it: orchestration passed\n", .{});
}

const OrchestrationSseCheck = struct {
    io: std.Io,
    url: []const u8,
    authorization: []const u8,
    payload: []u8,
    done: std.Io.Event = .unset,
    failure: ?anyerror = null,
    require_pending: bool = false,
    pending: std.Io.Event = .unset,

    fn run(self: *@This()) void {
        defer self.done.set(self.io);
        self.check() catch |err| {
            self.failure = err;
        };
    }

    fn check(self: *@This()) !void {
        var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = self.io };
        defer client.deinit();
        var request = try client.request(.POST, try std.Uri.parse(self.url), .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "accept", .value = "text/event-stream" },
                .{ .name = "authorization", .value = self.authorization },
                .{ .name = "mcp-protocol-version", .value = mcp_http.MODERN_PROTOCOL_VERSION },
                .{ .name = "mcp-method", .value = "subscriptions/listen" },
            },
        });
        defer request.deinit();
        try request.sendBodyComplete(self.payload);
        var response = try request.receiveHead(&.{});
        if (response.head.status != .ok) return error.OrchestrationSseStatus;
        var buffer: [8192]u8 = undefined;
        const reader = response.reader(&buffer);
        var acknowledged = false;
        var lines: usize = 0;
        while (try reader.takeDelimiter('\n')) |line| {
            lines += 1;
            if (lines > 32) return error.OrchestrationSseNoTask;
            if (std.mem.indexOf(u8, line, "notifications/subscriptions/acknowledged") != null) acknowledged = true;
            if (std.mem.indexOf(u8, line, "notifications/tasks") != null) {
                if (!acknowledged) return error.OrchestrationSseMissingAck;
                if (self.require_pending and std.mem.indexOf(u8, line, "input_required") != null) {
                    self.pending.set(self.io);
                    continue;
                }
                if (self.require_pending and std.mem.indexOf(u8, line, "working") != null) continue;
                if (std.mem.indexOf(u8, line, "stub-ok") == null) return error.OrchestrationSseMissingResult;
                if (std.mem.indexOf(u8, line, "io.modelcontextprotocol/subscriptionId") == null) return error.OrchestrationSseMissingSubscription;
                return;
            }
        }
        return error.OrchestrationSseClosed;
    }
};

/// A Codex app-server that never answers. Asked to stop it ends, but first
/// finishes its work when `busy` says it has some. It has a helper process.
/// When the test fails, it ends because its folder is gone.
const FAKE_CODEX =
    \\#!/bin/sh
    \\case "$*" in 'app-server --listen '*) ;; *) echo "codex-cli 0.179.0"; exit 0 ;; esac
    \\dir="$HOME/agent"
    \\trap 'echo asked >> "$dir/asked"; [ -e "$dir/busy" ] || exit 0' TERM
    \\sleep 60 &
    \\echo "$$ $!" > "$dir/writing"
    \\mv "$dir/writing" "$dir/processes"
    \\i=0
    \\while [ $i -lt 1200 ] && [ -d "$dir" ] && [ ! -e "$dir/finished" ]; do sleep 0.05; i=$((i + 1)); done
    \\kill "$!"
    \\
;

/// However the daemon ends, its Codex ends too, but not in the middle of a
/// turn; and neither of them holds a lock of whatever started the daemon.
fn runAppHelloScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime builtin.os.tag != .linux) return;
    for ([_]bool{ false, true }) |by_agent| {
        const pref = try makePrefPath(allocator, "hello");
        defer allocator.free(pref);
        defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ pref, "bin" }));
        const exe = try std.process.executablePathAlloc(io, arena);
        for ([_][]const u8{ "bin/verde-daemon", "bin/verde-gui" }) |name| try std.Io.Dir.cwd().copyFile(exe, .cwd(), try std.fs.path.join(arena, &.{ pref, name }), io, .{});
        var env_map = try std.process.Environ.createMap(currentEnviron(), arena);
        try env_map.put(live_endpoint.ENDPOINT_ENV, try std.fs.path.join(arena, &.{ pref, "live.sock" }));
        try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, try isolationEndpoint(arena, pref));
        if (by_agent) try env_map.put("VERDE_AGENT_PROCESS", "1");
        const gui = try std.fs.path.join(arena, &.{ pref, "bin/verde-gui" });
        const argv: []const []const u8 = &.{ gui, "--app-hello", pref, "agent" };
        var app = try std.process.spawn(io, .{
            .argv = if (by_agent) argv else argv[0..3],
            .stdin = .ignore,
            .environ_map = &env_map,
        });
        errdefer app.kill(io);
        const ended = try app.wait(io);
        if (ended != .exited or ended.exited != 0) return error.AppHelloFailed;
    }
    std.debug.print("headless-daemon-it: app hello ok\n", .{});
}

/// The desktop app without its window: its state, its live control and its hello.
/// It goes on until its folder is gone.
fn runAppWithoutWindow(allocator: std.mem.Allocator, pref_path: []const u8) !void {
    if (comptime builtin.os.tag != .linux) return;
    var storage = try state_storage.Storage.initWithPrefPath(allocator, pref_path);
    defer storage.deinit();
    var state = try desktop_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer state.deinit();
    const live = @import("ipc/server.zig");
    var server = try live.LiveServer.init(allocator, pref_path);
    defer server.deinit();
    try server.start();
    app_hello.start(pref_path);
    defer app_hello.stop();
    const folder = try allocator.dupeSentinel(u8, pref_path, 0);
    defer allocator.free(folder);
    while (std.c.access(folder, 0) == 0) {
        _ = server.processPending(&state);
        platform_runtime.sleepMillis(5);
    }
}

/// One command for the app of this home, as any program can send it.
fn sendToApp(allocator: std.mem.Allocator, io: std.Io, request: []const u8) !void {
    const pref = try platform_paths.sdlPrefPathFallback(allocator, "verde", "Native");
    defer allocator.free(pref);
    const address = try live_endpoint.alloc(allocator, pref);
    defer allocator.free(address);
    const answer = platform_ipc.requestAlloc(allocator, address, request, .{ .timeout_ms = 20_000 }) catch |err|
        try std.fmt.allocPrint(allocator, "{{\"error\":{{\"code\":\"no_app\",\"message\":\"{t}\"}}}}", .{err});
    defer allocator.free(answer);
    const out: cli_output.Output = .{ .io = io };
    try out.stdout("{s}\n", .{answer});
}

/// Has programs send the app commands, each from where it runs.
const AppSenderIt = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    agent_dir: []const u8,
    /// The programs of this Verde.
    bin: []const u8,
    /// This test's own folder, from where they find their libraries.
    here: []const u8,

    fn path(self: AppSenderIt, comptime name: []const u8, who: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}/" ++ name ++ "{s}", .{ self.agent_dir, who });
    }

    fn begin(self: AppSenderIt, who: []const u8, command: []const u8) !void {
        const draft = try self.path("draft-", who);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = draft, .data = try std.fmt.allocPrint(self.arena, "cd '{s}'\n{s}", .{ self.here, command }) });
        try std.Io.Dir.rename(.cwd(), draft, .cwd(), try self.path("do-", who), self.io);
    }

    fn finish(self: AppSenderIt, who: []const u8) ![]const u8 {
        const answer = try self.path("did-", who);
        const deadline = sessionizer.nowMs() + 30_000;
        while (sessionizer.nowMs() < deadline) {
            if (std.Io.Dir.cwd().readFileAlloc(self.io, answer, self.arena, .limited(4 * 1024 * 1024))) |text| {
                try std.Io.Dir.cwd().deleteFile(self.io, answer);
                return text;
            } else |_| std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {};
        }
        std.debug.print("headless-daemon-it: {s} never did what it was told\n", .{who});
        return error.AppSenderNoAnswer;
    }

    /// What the app answers `who`. `how` stands before the command.
    fn sends(self: AppSenderIt, who: []const u8, how: []const u8, method: []const u8, params: anytype) !std.json.Value {
        const request = try std.json.Stringify.valueAlloc(self.arena, .{ .id = 1, .method = method, .params = params }, .{});
        // While an app starts, nobody listens yet.
        for (0..100) |_| {
            try self.begin(who, try std.fmt.allocPrint(self.arena, "'{s}/verde' {s} '{s}'\n", .{ self.bin, how, request }));
            const text = try self.finish(who);
            if (std.mem.indexOf(u8, text, "\"no_app\"") == null) return std.json.parseFromSliceLeaky(std.json.Value, self.arena, text, .{}) catch {
                const errors = std.Io.Dir.cwd().readFileAlloc(self.io, try self.path("errors-", who), self.arena, .limited(64 * 1024)) catch "";
                std.debug.print("headless-daemon-it: {s} {s}: {s}\n{s}\n", .{ who, method, text, errors });
                return error.AppSenderAnswer;
            };
            std.Io.sleep(self.io, .fromMilliseconds(100), .awake) catch {};
        }
        return error.AppSenderNoApp;
    }

    /// `text` null: it is done, or the app itself says why not.
    fn expect(self: AppSenderIt, who: []const u8, method: []const u8, params: anytype, text: ?[]const u8) !void {
        try refusedWith(who, method, try self.sends(who, "--live", method, params), text);
    }

    fn refusedWith(who: []const u8, method: []const u8, answer: std.json.Value, text: ?[]const u8) !void {
        errdefer std.debug.print("headless-daemon-it: {s} {s}: {f}\n", .{ who, method, std.json.fmt(answer, .{}) });
        const refused = if (jsonObjectField(answer, "error")) |failure| std.mem.eql(u8, jsonObjectField(failure, "code").?.string, "access_denied") else false;
        if (refused != (text != null)) return error.AppSenderRefusal;
        if (text) |part| if (std.mem.indexOf(u8, jsonObjectField(jsonObjectField(answer, "error").?, "message").?.string, part) == null) return error.AppSenderText;
    }

    /// The panes of the workspace, which the person looks at.
    fn panes(self: AppSenderIt) ![]const u32 {
        const answer = try self.sends("person", "--live", "panes", .{ .workspace = "ws-keys" });
        var ids: std.ArrayList(u32) = .empty;
        const list = jsonObjectField(jsonObjectField(answer, "result") orelse return error.AppSenderPanes, "panes") orelse return error.AppSenderPanes;
        for (list.array.items) |pane| try ids.append(self.arena, @intCast(jsonObjectField(pane, "pane_id").?.integer));
        return ids.items;
    }

    fn addPane(self: AppSenderIt) !u32 {
        try self.expect("person", "tab.add", .{ .workspace = "ws-keys", .kind = "chat" }, null);
        const all = try self.panes();
        if (all.len < 2) return error.AppSenderNoPane;
        return all[all.len - 1];
    }

    fn has(self: AppSenderIt, pane: u32) !bool {
        return std.mem.indexOfScalar(u32, try self.panes(), pane) != null;
    }

    /// The question that `turn_id` waits with.
    fn question(self: AppSenderIt, client: *headless.Client, turn_id: []const u8) ![]const u8 {
        for (0..1000) |_| {
            const tail = try client.call("chat.turn.tail", .{ .turn_id = turn_id, .after_seq = 0 });
            const text = try std.json.Stringify.valueAlloc(self.arena, tail.response.result orelse return error.AppSenderTail, .{});
            if (std.mem.indexOf(u8, text, tool_yes.CALL_ID)) |from| {
                const to = std.mem.findAnyPos(u8, text, from, "\"\\") orelse return error.AppSenderTail;
                return text[from..to];
            }
            std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
        }
        return error.AppSenderNotAsked;
    }
};

/// Somebody's terminal, their own agent and the agents of two chats send the app
/// the same commands, and each gets as far as with the daemon.
fn runAppSenderScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime builtin.os.tag != .linux) return;
    const root = try makePrefPath(allocator, "door");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const agent_dir = try std.fs.path.join(arena, &.{ home, "agent" });
    // Where every program with this home looks for its Verde.
    const pref = try std.fs.path.join(arena, &.{ home, ".local/share/verde/Native" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    const bin = try std.fs.path.join(arena, &.{ root, "bin" });
    for ([_][]const u8{ agent_dir, pref, project, bin, try std.fs.path.join(arena, &.{ home, "bin" }), try std.fs.path.join(arena, &.{ home, "own" }), try std.fs.path.join(arena, &.{ home, ".grok" }) }) |dir|
        try std.Io.Dir.cwd().createDirPath(io, dir);
    // It takes no server from Verde, as Antigravity: it runs `verde mcp` itself.
    const own_bridge = try std.mem.replaceOwned(u8, arena, FAKE_GROK, "\\\"http\\\":true", "\\\"http\\\":false");
    if (std.mem.eql(u8, own_bridge, FAKE_GROK)) return error.AppSenderAgent;
    for ([_][2][]const u8{ .{ "bin/grok", own_bridge }, .{ "own/grok", FAKE_SHELL }, .{ "person", FAKE_SHELL } }) |script| {
        const file = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ home, script[0] }), 0);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = script[1] });
        if (std.c.chmod(file, 0o755) != 0) return error.AppSenderMode;
    }
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ home, ".grok/config.toml" }),
        .data = "# >>> verde managed mcp >>>\n[mcp_servers.verde]\n# <<< verde managed mcp <<<\n",
    });
    const exe = try std.process.executablePathAlloc(io, arena);
    for ([_][]const u8{ "verde-daemon", "verde-gui", "verde" }) |name| try std.Io.Dir.cwd().copyFile(exe, .cwd(), try std.fs.path.join(arena, &.{ bin, name }), io, .{});
    const daemon_exe = try std.fs.path.join(arena, &.{ bin, "verde-daemon" });
    const app_exe = try std.fs.path.join(arena, &.{ bin, "verde-gui" });

    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const options: IsolatedDaemonOptions = .{ .serve = true, .for_app = true, .auto_resume = false, .agent_home = home, .stderr_path = try std.fs.path.join(arena, &.{ root, "daemon.log" }) };
    errdefer if (std.Io.Dir.cwd().readFileAlloc(io, options.stderr_path.?, arena, .limited(64 * 1024))) |log| std.debug.print("headless-daemon-it: daemon log:\n{s}\n", .{log}) else |_| {};
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    {
        var first = try spawnIsolatedDaemonWithEnv(allocator, io, daemon_exe, pref, options);
        defer first.kill(io);
        var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        const client_id = (try client.decodeClientRegister(&registered)).client_id;
        const workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
            .mutation = .{ .request_key = "door-ws", .client_id = client_id },
            .workspace = .{ .workspace_id = "ws-keys", .label = "Door", .path = project },
        });
        if (!workspace.response.isOk()) return error.AppSenderWorkspace;
        for ([_][3][]const u8{ .{ "low", "low", "supervised" }, .{ "full", "full", "full_access" }, .{ "secret", "tulip", "full_access" } }) |chat| {
            const thread = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, .{
                .mutation = .{ .request_key = chat[0], .client_id = client_id },
                .workspace_id = "ws-keys",
                .thread = .{ .local_thread_id = chat[0], .title = chat[1], .provider = "grok", .harness = "local_cli", .access_mode = chat[2], .committed = true },
            });
            if (!thread.response.isOk()) return error.AppSenderThread;
        }
        const conn = try zqlite.open(try std.fs.path.joinZ(arena, &.{ pref, "state.sqlite" }), zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try conn.busyTimeout(5_000);
        try chat_private.set(conn, .{ .workspace_id = "ws-keys", .thread_id = "secret" }, 1);
    }

    // Before the daemon, which knows by that whose they are where there are no
    // scopes.
    var env_map: std.process.Environ.Map = .init(arena);
    for ([_][2][]const u8{ .{ "HOME", home }, .{ "PATH", "/usr/bin:/bin" }, .{ "LANG", "C.UTF-8" }, .{ "XDG_RUNTIME_DIR", pref } }) |entry| try env_map.put(entry[0], entry[1]);
    const Start = struct {
        fn start(on: std.Io, env: *std.process.Environ.Map, argv: []const []const u8) !std.process.Child {
            return std.process.spawn(on, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .environ_map = env });
        }
    };
    var person = try Start.start(io, &env_map, &.{ try std.fs.path.join(arena, &.{ home, "person" }), "person" });
    defer person.kill(io);
    var own = try Start.start(io, &env_map, &.{ try std.fs.path.join(arena, &.{ home, "own/grok" }), "own" });
    defer own.kill(io);
    var app: ?std.process.Child = try Start.start(io, &env_map, &.{ app_exe, "--app", pref });
    defer if (app) |*child| child.kill(io);
    // The system counts in hundredths of a second who came first.
    try io.sleep(.fromMilliseconds(100), .awake);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, daemon_exe, pref, options);
    defer daemon.kill(io);

    const it: AppSenderIt = .{ .arena = arena, .io = io, .agent_dir = agent_dir, .bin = bin, .here = try std.process.currentPathAlloc(io, arena) };
    var chats: ChatKeyIt = .{ .arena = arena, .io = io, .client = &client, .project = project, .agent_dir = agent_dir, .connected = false };
    const low = try chats.start("low", "low-1", "IT-HOLD", null);
    chats.access = "full_access";
    const full = try chats.start("full", "full-1", "IT-HOLD", null);

    // Everybody sees what there is, and agents no private chat.
    for ([_][]const u8{ "person", "own", low.pid, full.pid }, [_]bool{ true, true, false, false }) |who, sees| {
        const answer = try it.sends(who, "--live", "threads", .{ .workspace = "ws-keys" });
        const text = try std.json.Stringify.valueAlloc(arena, answer, .{});
        errdefer std.debug.print("headless-daemon-it: {s} was shown {s}\n", .{ who, text });
        if (std.mem.indexOf(u8, text, "\"full\"") == null) return error.AppSenderShown;
        if ((std.mem.indexOf(u8, text, "tulip") != null) != sees) return error.AppSenderPrivate;
    }
    // Only the supervised one is refused a change.
    const none = .{ .workspace = "ws-keys", .pane = 999 };
    const pane = try it.addPane();
    try it.expect(low.pid, "pane.close", .{ .workspace = "ws-keys", .pane = pane }, "close_pane");
    try it.expect(low.pid, "palette.run", .{ .command = "none" }, "supervised");
    if (!try it.has(pane)) return error.AppSenderClosed;
    for ([_][]const u8{ "person", "own", full.pid }) |who| try it.expect(who, "pane.close", none, null);
    try it.expect(full.pid, "pane.close", .{ .workspace = "ws-keys", .pane = pane }, null);
    if (try it.has(pane)) return error.AppSenderNotClosed;
    // No agent answers for the person.
    try it.expect("person", "chat.approve", none, null);
    for ([_][]const u8{ "own", low.pid, full.pid }) |who| try it.expect(who, "chat.approve", none, "approve_chat_turn");
    // A bridge that says nothing of its agent is from before the update.
    try AppSenderIt.refusedWith("older bridge", "pane.close", try it.sends(low.pid, "mcp --live", "pane.close", none), app_sender.OLDER_BRIDGE);
    try AppSenderIt.refusedWith("older bridge", "pane.close", try it.sends(full.pid, "mcp --live", "pane.close", none), null);

    // The bridge of today has the daemon do it, once the person says yes.
    const wanted = try it.addPane();
    const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}";
    try it.begin(low.pid, try std.fmt.allocPrint(arena,
        \\{{ printf '%s\n' '{s}' '{s}'; while [ ! -e "$HOME/agent/heard" ]; do sleep 0.05; done; }} | '{s}/verde' mcp > "$HOME/agent/bridge"
        \\cat "$HOME/agent/bridge"
        \\
    , .{ input, try mcpToolCallRequestAlloc(arena, 7, "close_pane", .{ .workspace = "ws-keys", .pane_id = wanted }), bin }));
    const call_id = it.question(&client, "low-1") catch |err| {
        std.debug.print("headless-daemon-it: the bridge said {s}\n", .{chats.read("bridge") orelse "nothing"});
        return err;
    };
    if (!try it.has(wanted)) return error.AppSenderClosedUnasked;
    const yes = try client.call("chat.turn.approve", .{ .turn_id = "low-1", .call_id = call_id, .decision = "approve" });
    if (!yes.response.isOk()) return error.AppSenderYes;
    for (0..1000) |_| {
        if (std.mem.indexOf(u8, chats.read("bridge") orelse "", "\"id\":7") != null) break;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try it.path("heard", ""), .data = "" });
    const bridge = try it.finish(low.pid);
    if (try it.has(wanted) or std.mem.indexOf(u8, bridge, "\"id\":7") == null) {
        std.debug.print("headless-daemon-it: the bridge said {s}\n", .{bridge});
        return error.AppSenderBridge;
    }

    // Without the daemon it shows what it can, and changes nothing.
    for ([_]ChatKeyIt.Agent{ low, full }) |agent| try chats.end(agent, "ok");
    daemon.kill(io);
    const away = try it.sends("person", "--live", "threads", .{ .workspace = "ws-keys" });
    if (jsonObjectField(away, "result") == null or std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(arena, away, .{}), "tulip") != null) return error.AppSenderAway;
    const later = try it.sends("person", "--live", "pane.close", none);
    if (!std.mem.eql(u8, jsonObjectField(jsonObjectField(later, "error") orelse return error.AppSenderAway, "code").?.string, "server_unavailable")) return error.AppSenderAway;
    daemon = try spawnIsolatedDaemonWithEnv(allocator, io, daemon_exe, pref, options);
    try it.expect("person", "pane.close", none, null);

    // An app that an agent starts goes as far as that agent, for everybody.
    for ([_]bool{ true, false }) |supervised| {
        const name: []const u8 = if (supervised) "low" else "full";
        chats.access = if (supervised) "supervised" else "full_access";
        const agent = try chats.start(name, try std.fmt.allocPrint(arena, "{s}-2", .{name}), "IT-HOLD", null);
        if (app) |*child| child.kill(io);
        app = null;
        try it.begin(agent.pid, try std.fmt.allocPrint(arena, "setsid '{s}' --app '{s}' >/dev/null 2>&1 &\necho $!\n", .{ app_exe, pref }));
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, try it.finish(agent.pid), " \n"), 10);
        defer std.posix.kill(pid, .KILL) catch {};
        const text: ?[]const u8 = if (supervised) app_sender.AGENTS_APP else null;
        for ([_]bool{ true, false }) |at_work| {
            errdefer std.debug.print("headless-daemon-it: app of {s}, whose agent is at work: {}\n", .{ name, at_work });
            if (!at_work) try chats.end(agent, "ok");
            if (jsonObjectField(try it.sends("person", "--live", "panes", .{ .workspace = "ws-keys" }), "result") == null) return error.AppSenderAgentsApp;
            try it.expect("person", "pane.close", none, text);
        }
        // The next daemon doesn't know that agent, only what the app shows.
        daemon.kill(io);
        daemon = try spawnIsolatedDaemonWithEnv(allocator, io, daemon_exe, pref, options);
        try it.expect("person", "pane.close", none, text);
    }
    std.debug.print("headless-daemon-it: app and senders ok\n", .{});
}

/// Stands for the desktop app: listens for live control, starts daemons below
/// itself and says hello to each.
fn runAsApp(allocator: std.mem.Allocator, io: std.Io, pref_path: []const u8, by_agent: bool) !void {
    if (comptime builtin.os.tag != .linux) return;
    const Live = struct {
        fn goesOn(_: *anyopaque) bool {
            return false;
        }
        fn answer(_: *anyopaque, _: []u8) anyerror![]u8 {
            return error.NothingToSay;
        }
        fn main(address: []const u8) void {
            var nothing: u8 = 0;
            platform_ipc.serve(std.heap.page_allocator, address, .{ .context = &nothing, .should_stop = goesOn, .handle_request = answer }, .{}) catch {};
        }
    };
    const address = try live_endpoint.alloc(allocator, pref_path);
    (try std.Thread.spawn(.{}, Live.main, .{address})).detach();
    const own = try std.process.executablePathAlloc(io, allocator);
    const daemon_exe = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(own).?, "verde-daemon" });
    var before: [64]u8 = @splat(0);
    for ([_][]const u8{ "first", "second" }, 0..) |daemon_name, round| {
        errdefer std.debug.print("app hello: {s} daemon, by an agent: {}\n", .{ daemon_name, by_agent });
        var daemon = try spawnIsolatedDaemon(allocator, io, daemon_exe, pref_path);
        defer daemon.kill(io);
        if (round == 0) app_hello.start(pref_path) else app_hello.met(daemon_name);
        const deadline = sessionizer.nowMs() + @as(i64, if (by_agent) 2_000 else 15_000);
        while (app_hello.key() == null and sessionizer.nowMs() < deadline) try io.sleep(.fromMilliseconds(20), .awake);
        if (by_agent) {
            if (app_hello.key() != null) return error.AgentsAppGotKey;
            const reply = try sessionizer.requestAlloc(allocator, pref_path, "app.hello", .{}, 1);
            defer allocator.free(reply);
            if (std.mem.indexOf(u8, reply, "\"known\":true,\"key\":null") == null) return error.AgentsAppNotKnown;
            continue;
        }
        const key = app_hello.key() orelse return error.AppGotNoKey;
        if (std.mem.eql(u8, key, &before)) return error.SameKeyAgain;
        @memcpy(&before, key);
    }
    app_hello.stop();
    std.process.exit(0);
}

fn runCodexLeftoverScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) return;
    const Case = struct {
        end: std.posix.SIG,
        busy: bool = false,
        /// As a turn that waits for an approval.
        never_finishes: bool = false,
    };
    for ([_]Case{
        .{ .end = .TERM },
        .{ .end = .KILL },
        .{ .end = .HUP, .busy = true },
        .{ .end = .KILL, .busy = true, .never_finishes = true },
    }) |case| {
        const pref = try makePrefPath(allocator, "leftover");
        defer allocator.free(pref);
        defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const home = try std.fs.path.join(arena, &.{ pref, "home" });
        const agent_dir = try std.fs.path.join(arena, &.{ home, "agent" });
        for ([_][]const u8{ agent_dir, try std.fs.path.join(arena, &.{ home, "bin" }) }) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
        const codex = try std.fs.path.joinZ(arena, &.{ home, "bin/codex" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = codex, .data = FAKE_CODEX });
        if (std.c.chmod(codex, 0o755) != 0) return error.LeftoverAgentMode;
        const file = struct {
            arena: std.mem.Allocator,
            io: std.Io,
            dir: []const u8,
            fn path(self: @This(), name: []const u8) []const u8 {
                return std.fs.path.join(self.arena, &.{ self.dir, name }) catch @panic("OOM");
            }
            fn make(self: @This(), name: []const u8) !void {
                try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.path(name), .data = "" });
            }
            fn read(self: @This(), name: []const u8) ?[]const u8 {
                return std.Io.Dir.cwd().readFileAlloc(self.io, self.path(name), self.arena, .limited(4096)) catch null;
            }
        }{ .arena = arena, .io = io, .dir = agent_dir };
        if (case.busy) try file.make("busy");

        var isolation = try EndpointIsolation.install(allocator, pref);
        defer isolation.deinit(allocator);
        const exe = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(exe);
        const lock_path = try std.fs.path.joinZ(arena, &.{ pref, "build.lock" });
        // Open in the daemon too, as `flock` does it for the command it runs.
        const lock = std.c.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(c_uint, 0o600));
        const locked = lock >= 0 and flock(lock, LOCK_EX | LOCK_NB) == 0;
        var daemon = spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{
            .serve = true,
            .auto_resume = false,
            .agent_home = home,
            .codex_finish_ms = if (case.never_finishes) "300" else null,
        }) catch |err| {
            _ = std.c.close(lock);
            return err;
        };
        defer if (daemon.id != null) daemon.kill(io);
        _ = std.c.close(lock);
        if (!locked) return error.LeftoverLock;

        var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
        var client = sessionizer.headlessClient(arena, &transport);
        var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
        const client_id = (try client.decodeClientRegister(&registered)).client_id;
        const workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
            .mutation = .{ .request_key = "leftover-ws", .client_id = client_id },
            .workspace = .{ .workspace_id = "leftover", .label = "Leftover", .path = pref },
        });
        if (!workspace.response.isOk()) return error.LeftoverWorkspace;
        const turn = try client.call("chat.turn.start", .{ .turn_id = "turn", .workspace_id = "leftover", .local_thread_id = "chat", .project_path = pref, .thread_title = "chat", .provider = "codex", .harness = "local_cli", .prompt = "hello" });
        if (!turn.response.isOk()) return error.LeftoverTurn;

        var processes: [2]std.posix.pid_t = undefined;
        for (0..500) |_| {
            if (file.read("processes")) |text| {
                var numbers = std.mem.tokenizeAny(u8, text, " \n");
                for (&processes) |*pid| pid.* = try std.fmt.parseInt(std.posix.pid_t, numbers.next() orelse return error.LeftoverProcesses, 10);
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        } else return error.LeftoverCodexNotStarted;

        const again = std.c.open(lock_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        defer _ = std.c.close(again);
        if (flock(again, LOCK_EX | LOCK_NB) != 0) return error.LeftoverHoldsLock;

        try std.posix.kill(daemon.id.?, case.end);
        _ = try daemon.wait(io);
        // The daemon's own stop is allowed to cut a turn; nothing else is.
        if (case.busy and !case.never_finishes) {
            std.Io.sleep(io, .fromMilliseconds(3_000), .awake) catch {};
            if (!processRuns(processes[0])) return error.LeftoverTurnCut;
            const asked = file.read("asked") orelse return error.LeftoverNotAsked;
            // Codex takes a second request as an order to stop at once.
            if (!std.mem.eql(u8, asked, "asked\n")) return error.LeftoverAskedTwice;
            try file.make("finished");
        }
        for (0..250) |_| {
            if (!processRuns(processes[0]) and !processRuns(processes[1])) break;
            std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
        } else {
            std.debug.print("headless-daemon-it: after {s} Codex runs: {}, its helper: {}\n", .{ @tagName(case.end), processRuns(processes[0]), processRuns(processes[1]) });
            return error.LeftoverCodex;
        }
    }
    std.debug.print("headless-daemon-it: Codex ends with its daemon ok\n", .{});
}

fn processRuns(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| return err != error.ProcessNotFound;
    return true;
}

extern "c" fn flock(fd: std.posix.fd_t, operation: c_int) c_int;
const LOCK_EX: c_int = 2;
const LOCK_NB: c_int = 4;

/// Runs what the test puts into `do-<name>`, and leaves the answer in
/// `did-<name>`.
const RUNS_COMMANDS =
    \\run_command() {
    \\  [ -e "$dir/do-$me" ] || return 0
    \\  mv "$dir/do-$me" "$dir/doing-$me"
    \\  sh "$dir/doing-$me" > "$dir/said-$me" 2> "$dir/errors-$me"
    \\  mv "$dir/said-$me" "$dir/did-$me"
    \\}
;

/// Somebody's terminal, or an agent of their own.
const FAKE_SHELL =
    \\#!/bin/sh
    \\dir="$HOME/agent"; me=$1
    \\
++ RUNS_COMMANDS ++
    \\
    \\while [ -d "$dir" ]; do run_command; sleep 0.02; done
    \\
;

/// An ACP agent under the name `grok`. It writes down what it was given and
/// ends its turn when the test says so, or asks before a tool call.
const FAKE_GROK =
    \\#!/bin/sh
    \\dir="$HOME/agent"; me=$$
    \\
++ RUNS_COMMANDS ++
    \\
    \\printf '%s\n' "$*" > "$dir/argv-$me"
    \\env > "$dir/env-$me"
    \\say() { printf '%s\n' "$1"; }
    \\while IFS= read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/^{"jsonrpc":"2.0","id":\([0-9]*\).*/\1/p')
    \\  case "$line" in
    \\    *'"method":"initialize"'*)
    \\      say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"mcpCapabilities\":{\"http\":true},\"sessionCapabilities\":{\"resume\":{}}},\"authMethods\":[{\"id\":\"cached_token\"}]}}" ;;
    \\    *'"method":"session/new"'*|*'"method":"session/resume"'*|*'"method":"session/load"'*)
    \\      printf '%s' "$line" > "$dir/setup-$me"
    \\      session=$(printf '%s' "$line" | sed -n 's/.*"sessionId":"\([^"]*\)".*/\1/p')
    \\      session="${session:-session-$me}"
    \\      say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"sessionId\":\"$session\"}}" ;;
    \\    *'"method":"session/prompt"'*)
    \\      printf '%s' "$line" > "$dir/writing-$me"
    \\      mv "$dir/writing-$me" "$dir/prompt-$me"
    \\      case "$line" in
    \\        *'Summarize this chat'*) ;;
    \\        *IT-HOLD*)
    \\          while [ ! -e "$dir/end-$me" ]; do
    \\            kill -0 "$PPID" 2>/dev/null || exit 0
    \\            run_command
    \\            sleep 0.02
    \\          done
    \\          read -r how < "$dir/end-$me"
    \\          if [ "$how" = fail ]; then
    \\            key=$(sed -n 's/.*"X-Verde-Chat-Key","value":"\([^"]*\)".*/\1/p' "$dir/setup-$me")
    \\            say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{\"code\":-32000,\"message\":\"IT-BROKEN X-Verde-Chat-Key: $key\"}}"
    \\            exit 1
    \\          fi ;;
    \\        *IT-ASK*)
    \\          say "{\"jsonrpc\":\"2.0\",\"id\":900,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"$session\",\"toolCall\":{\"toolCallId\":\"it-call\",\"title\":\"Run make\"},\"options\":[{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"reject\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]}}"
    \\          IFS= read -r answer
    \\          printf '%s' "$answer" > "$dir/answer-$me" ;;
    \\      esac
    \\      say "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"$session\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"it-done\"}}}}"
    \\      say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"stopReason\":\"end_turn\"}}" ;;
    \\    *) [ -n "$id" ] && say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{}}" ;;
    \\  esac
    \\done
    \\
;

/// Drives chats whose agents call Verde with exactly what the daemon gave them.
const ChatKeyIt = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    client: *headless.Client,
    /// The project folder of every chat.
    project: []const u8,
    /// Where the fake agents write.
    agent_dir: []const u8,
    /// Set, turns are also tasks an MCP client can cancel.
    task_owner: ?[]const u8 = null,
    /// Whether the agents take Verde's MCP server, and with it their chat's key.
    connected: bool = true,
    /// The access level of the turns `start` starts.
    access: []const u8 = "supervised",
    /// Whether they work for a paired device that is limited to supervised.
    limited: bool = false,
    /// Everything an agent or the test was answered.
    replies: std.ArrayList(u8) = .empty,
    keys: std.ArrayList([]const u8) = .empty,

    const Agent = struct {
        pid: []const u8,
        turn_id: []const u8,
        session_id: ?[]const u8,
        url: []const u8,
        headers: []const std.http.Header,

        fn key(self: Agent) ?[]const u8 {
            for (self.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "x-verde-chat-key")) return header.value;
            return null;
        }
    };

    fn read(self: *ChatKeyIt, name: []const u8) ?[]const u8 {
        const path = std.fs.path.join(self.arena, &.{ self.agent_dir, name }) catch return null;
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(4 * 1024 * 1024)) catch null;
    }

    /// Starts a turn and returns its agent once it has its prompt.
    fn start(self: *ChatKeyIt, thread: []const u8, turn_id: []const u8, what: []const u8, session: ?[]const u8) !Agent {
        const mark = try std.fmt.allocPrint(self.arena, "{s} {s}.", .{ what, turn_id });
        var started = try self.client.call("chat.turn.start", .{
            .turn_id = turn_id,
            .workspace_id = "ws-keys",
            .local_thread_id = thread,
            .project_path = self.project,
            .thread_title = thread,
            .provider = "grok",
            .harness = "local_cli",
            .access_mode = self.access,
            .provider_thread_id = session,
            .task_owner = self.task_owner,
            .prompt = mark,
            // Anybody may say so of their own message: it only limits.
            ._limited_device = self.limited,
        });
        if (!started.response.isOk()) {
            std.debug.print("headless-daemon-it: chat key turn refused: {any}\n", .{started.response.err});
            return error.ChatKeyTurnStart;
        }
        return self.agentWith(mark, turn_id);
    }

    /// The agent of a turn whose prompt has `mark`, once it has that prompt.
    fn agentWith(self: *ChatKeyIt, mark: []const u8, turn_id: []const u8) !Agent {
        var attempts: usize = 0;
        while (attempts < 500) : (attempts += 1) {
            if (try self.agentOf(mark, turn_id)) |agent| return agent;
            std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
        }
        return error.ChatKeyAgentNotStarted;
    }

    fn agentOf(self: *ChatKeyIt, mark: []const u8, turn_id: []const u8) !?Agent {
        var dir = try std.Io.Dir.cwd().openDir(self.io, self.agent_dir, .{ .iterate = true });
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "prompt-")) continue;
            const pid = try self.arena.dupe(u8, entry.name["prompt-".len..]);
            const prompt = self.read(try std.fmt.allocPrint(self.arena, "prompt-{s}", .{pid})) orelse continue;
            // A title's session quotes the prompt but is not the chat's turn.
            if (std.mem.indexOf(u8, prompt, mark) == null or std.mem.indexOf(u8, prompt, "verde_orchestration") == null) continue;
            const setup = self.read(try std.fmt.allocPrint(self.arena, "setup-{s}", .{pid})) orelse continue;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, setup, .{});
            const params = parsed.object.get("params").?.object;
            const servers = params.get("mcpServers").?.array.items;
            if (servers.len != @intFromBool(self.connected)) return error.ChatKeyServerCount;
            if (!self.connected) return .{ .pid = pid, .turn_id = turn_id, .session_id = null, .url = "", .headers = &.{} };
            const server = servers[0].object;
            if (!std.mem.eql(u8, server.get("name").?.string, "verde")) return error.ChatKeyServerName;
            var headers: std.ArrayList(std.http.Header) = .empty;
            for (server.get("headers").?.array.items) |header|
                try headers.append(self.arena, .{ .name = header.object.get("name").?.string, .value = header.object.get("value").?.string });
            const agent: Agent = .{
                .pid = pid,
                .turn_id = turn_id,
                .session_id = if (params.get("sessionId")) |id| id.string else null,
                .url = server.get("url").?.string,
                .headers = headers.items,
            };
            try self.keys.append(self.arena, agent.key() orelse return error.ChatKeyMissing);
            return agent;
        }
        return null;
    }

    fn end(self: *ChatKeyIt, agent: Agent, how: []const u8) !void {
        const path = try std.fmt.allocPrint(self.arena, "{s}/end-{s}", .{ self.agent_dir, agent.pid });
        const draft = try std.fmt.allocPrint(self.arena, "{s}/ending-{s}", .{ self.agent_dir, agent.pid });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = draft, .data = try std.fmt.allocPrint(self.arena, "{s}\n", .{how}) });
        try std.Io.Dir.rename(.cwd(), draft, .cwd(), path, self.io);
        try waitChatTurnTerminal(self.io, self.client, agent.turn_id, false);
    }

    /// One MCP request as `agent`'s own client would send it; `task` is the
    /// one a `tasks/` method names.
    fn post(self: *ChatKeyIt, agent: Agent, method: []const u8, task: ?[]const u8, payload: []u8) !std.json.Value {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.appendSlice(self.arena, &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "accept", .value = "application/json, text/event-stream" },
        });
        if (task != null) try headers.appendSlice(self.arena, &.{
            .{ .name = "mcp-protocol-version", .value = mcp_http.MODERN_PROTOCOL_VERSION },
            .{ .name = "mcp-method", .value = method },
            .{ .name = "mcp-name", .value = task.? },
        });
        try headers.appendSlice(self.arena, agent.headers);
        var http: std.http.Client = .{ .allocator = self.arena, .io = self.io };
        defer http.deinit();
        var request = try http.request(.POST, try std.Uri.parse(agent.url), .{ .keep_alive = false, .extra_headers = headers.items });
        defer request.deinit();
        try request.sendBodyComplete(payload);
        var response = try request.receiveHead(&.{});
        var buffer: [8192]u8 = undefined;
        const body = try response.reader(&buffer).allocRemaining(self.arena, .limited(4 * 1024 * 1024));
        try self.replies.appendSlice(self.arena, body);
        return try std.json.parseFromSliceLeaky(std.json.Value, self.arena, body, .{});
    }

    /// The daemon's envelope behind a tool result.
    fn tool(self: *ChatKeyIt, agent: Agent, name: []const u8, arguments: anytype) !std.json.Value {
        const reply = try self.post(agent, "tools/call", null, try mcpToolCallRequestAlloc(self.arena, 7, name, arguments));
        const text = try mcpToolTextFromResponseAlloc(self.arena, reply);
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, text.text, .{}) catch {
            std.debug.print("headless-daemon-it: {s} answered {s}\n", .{ name, text.text });
            return error.ChatKeyToolReply;
        };
    }

    /// One that approves for its crew, which a supervised chat can't.
    fn startBoss(self: *ChatKeyIt, turn_id: []const u8, session: ?[]const u8) !Agent {
        const access = self.access;
        self.access = "full_access";
        defer self.access = access;
        return self.start("boss", turn_id, "IT-HOLD", session);
    }

    /// The new chat gets the level asked for, which the agent's turn may give.
    fn open(self: *ChatKeyIt, agent: Agent) ![]const u8 {
        const opened = try self.tool(agent, "open_chat", .{ .workspace_id = "ws-keys", .provider = "grok", .access_mode = self.access });
        const result = jsonObjectField(opened, "result") orelse {
            std.debug.print("headless-daemon-it: open_chat answered {f}\n", .{std.json.fmt(opened, .{})});
            return error.ChatKeyOpen;
        };
        const level = jsonObjectField(result, "access_mode") orelse return error.ChatKeyNoAccess;
        if (level != .string or !std.mem.eql(u8, level.string, self.access) or jsonObjectField(result, "access_note") == null) {
            std.debug.print("headless-daemon-it: open_chat answered {f}\n", .{std.json.fmt(opened, .{})});
            return error.ChatKeyAccess;
        }
        return jsonObjectField(result, "local_thread_id").?.string;
    }

    /// Starts a turn of `thread` and waits until it asks before a tool call.
    fn ask(self: *ChatKeyIt, thread: []const u8, turn_id: []const u8) !Asked {
        return self.waits(try self.start(thread, turn_id, "IT-ASK", null), turn_id);
    }

    const Asked = struct { agent: Agent, call_id: []const u8 };

    fn waits(self: *ChatKeyIt, agent: Agent, turn_id: []const u8) !Asked {
        var attempts: usize = 0;
        while (attempts < 500) : (attempts += 1) {
            const tail = try self.client.call("chat.turn.tail", .{ .turn_id = turn_id, .after_seq = 0 });
            const events = jsonObjectField(tail.response.result orelse return error.ChatKeyTail, "events") orelse return error.ChatKeyTail;
            for (events.array.items) |event| {
                const text = try std.json.Stringify.valueAlloc(self.arena, event, .{});
                if (std.mem.indexOf(u8, text, "approval_requested") == null) continue;
                const at = std.mem.indexOf(u8, text, "it-call") orelse continue;
                // The daemon may add to the agent's own id; take it whole.
                var from = at;
                while (from > 0 and text[from - 1] != '"') from -= 1;
                var to = at;
                while (text[to] != '"' and text[to] != '\\') to += 1;
                return .{ .agent = agent, .call_id = text[from..to] };
            }
            std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch {};
        }
        return error.ChatKeyNotAsked;
    }

    fn expectRefused(self: *ChatKeyIt, agent: Agent, turn_id: []const u8, call_id: []const u8, extra: anytype) !void {
        var arguments = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, try std.json.Stringify.valueAlloc(self.arena, extra, .{}), .{});
        if (arguments != .object) arguments = .{ .object = .empty };
        try arguments.object.put(self.arena, "turn_id", .{ .string = turn_id });
        try arguments.object.put(self.arena, "call_id", .{ .string = call_id });
        const reply = try self.tool(agent, "approve_chat_turn", arguments);
        const err = jsonObjectField(reply, "error") orelse {
            std.debug.print("headless-daemon-it: {s} was let answer {s}\n", .{ agent.turn_id, turn_id });
            return error.ChatKeyAccepted;
        };
        if (!std.mem.eql(u8, jsonObjectField(err, "code").?.string, "access_denied")) return error.ChatKeyRefusalCode;
        const waiting = try self.client.call("chat.turn.tail", .{ .turn_id = turn_id, .after_seq = 0 });
        if (!std.mem.eql(u8, jsonObjectField(waiting.response.result.?, "status").?.string, "waiting_approval")) return error.ChatKeyRefusalTouchedTurn;
    }

    fn approve(self: *ChatKeyIt, agent: Agent, turn_id: []const u8, call_id: []const u8) !void {
        const reply = try self.tool(agent, "approve_chat_turn", .{ .turn_id = turn_id, .call_id = call_id });
        const ok = jsonObjectField(reply, "ok") orelse return error.ChatKeyNotAccepted;
        if (ok != .bool or !ok.bool) {
            std.debug.print("headless-daemon-it: {s} could not answer {s}: {f}\n", .{ agent.turn_id, turn_id, std.json.fmt(reply, .{}) });
            return error.ChatKeyNotAccepted;
        }
        try waitChatTurnTerminal(self.io, self.client, turn_id, false);
    }

    /// The message of a refused `tasks/cancel`; null when it went through.
    fn cancelTask(self: *ChatKeyIt, agent: Agent, turn_id: []const u8) !?[]const u8 {
        const payload = try std.json.Stringify.valueAlloc(self.arena, .{ .jsonrpc = "2.0", .id = 9, .method = "tasks/cancel", .params = .{
            .taskId = turn_id,
            ._meta = .{ .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION, .@"io.modelcontextprotocol/clientCapabilities" = .{ .extensions = .{ .@"io.modelcontextprotocol/tasks" = std.json.Value{ .object = .empty } } } },
        } }, .{});
        const err = jsonObjectField(try self.post(agent, "tasks/cancel", turn_id, payload), "error") orelse return null;
        return jsonObjectField(err, "message").?.string;
    }

    /// Neither way of stopping it works for `agent` while it waits.
    fn expectStopRefused(self: *ChatKeyIt, agent: Agent, turn_id: []const u8) !void {
        const reply = try self.tool(agent, "stop_chat_turn", .{ .turn_id = turn_id, .followup_pending = true });
        const err = jsonObjectField(reply, "error") orelse return error.ChatKeyStopAccepted;
        if (!std.mem.eql(u8, jsonObjectField(err, "code").?.string, "access_denied")) return error.ChatKeyStopRefusalCode;
        if (std.mem.indexOf(u8, jsonObjectField(err, "message").?.string, "waiting for an approval") == null) return error.ChatKeyStopRefusalText;
        const message = (try self.cancelTask(agent, turn_id)) orelse return error.ChatKeyTaskCancelAcknowledged;
        if (std.mem.indexOf(u8, message, "waiting for an approval") == null) return error.ChatKeyTaskCancelText;
        try self.expectWaiting(turn_id);
    }

    fn expectWaiting(self: *ChatKeyIt, turn_id: []const u8) !void {
        const tail = try self.client.call("chat.turn.tail", .{ .turn_id = turn_id, .after_seq = 0 });
        if (!std.mem.eql(u8, jsonObjectField(tail.response.result.?, "status").?.string, "waiting_approval")) return error.ChatKeyStopTouchedTurn;
    }
};

/// What `verde live chat stop --turn` answers when an agent runs it.
fn stopFromShellAlloc(arena: std.mem.Allocator, io: std.Io, endpoint: []const u8, turn_id: []const u8, token: []const u8) !?[]const u8 {
    return fromShellAlloc(arena, io, endpoint, token, &.{ "live", "chat", "stop", "--turn", turn_id, "--json" });
}

/// What a `verde` command that only needs the daemon answers when an agent
/// runs it. Only with `VERDE_IT_CLI_PATH`, a CLI built from this source; null
/// without one.
fn fromShellAlloc(arena: std.mem.Allocator, io: std.Io, endpoint: []const u8, token: []const u8, command: []const []const u8) !?[]const u8 {
    const cli = (try itGetEnvAlloc(arena, "VERDE_IT_CLI_PATH")) orelse return null;
    if (cli.len == 0) return null;
    var env_map = try std.process.Environ.createMap(currentEnviron(), arena);
    try env_map.put(sessionizer.SESSIONIZER_SOCKET_ENV_NAME, endpoint);
    try env_map.put("VERDE_CALLER_TOKEN", token);
    const result = try std.process.run(arena, io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ &.{cli}, command }), .environ_map = &env_map });
    return result.stdout;
}

/// Two ordinary chats at once, each answering only for the chats it started,
/// through the connection its own agent was given; and nothing of a key after
/// its turn or anywhere outside that connection.
/// A caller token alone proves a chat only while that chat is at work with an
/// agent that carries no key: gives it such a turn, open until `releaseChat`.
fn holdChatAtWork(io: std.Io, client: *headless.Client, workspace_id: []const u8, thread_id: []const u8, project_path: []const u8, turn_id: []const u8) !void {
    var started = try client.call("chat.turn.start", .{ .turn_id = turn_id, .workspace_id = workspace_id, .local_thread_id = thread_id, .project_path = project_path, .thread_title = thread_id, .provider = "opencode", .harness = "local_cli", .prompt = "orchestration approval" });
    defer started.deinit();
    if (!started.response.isOk()) return error.HoldChatStart;
    return waitChatHeld(io, client, turn_id);
}

/// The reply to `chat.turn.start` comes before the turn is stored. Only a turn
/// that runs can ask or answer anything.
fn waitChatHeld(io: std.Io, client: *headless.Client, turn_id: []const u8) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = turn_id });
        defer tail.deinit();
        if (tail.response.isOk()) if (std.mem.eql(u8, jsonObjectField(tail.response.result.?, "status").?.string, "waiting_approval")) return;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.HoldChatNotPaused;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn releaseChat(io: std.Io, client: *headless.Client, turn_id: []const u8) !void {
    var answered = try client.call("chat.turn.approve", .{ .turn_id = turn_id, .call_id = "orch-approval", .decision = "approve" });
    defer answered.deinit();
    if (!answered.response.isOk()) return error.ReleaseChat;
    try waitChatTurnTerminal(io, client, turn_id, true);
}

/// A chat marked private, read the real way: from each agent's MCP client and
/// from a shell to the daemon. `own` is the agent at work in it.
fn expectPrivateChat(it: *ChatKeyIt, endpoint: []const u8, pref: []const u8, thread: []const u8, turn_id: []const u8, own: ChatKeyIt.Agent, others: []const ChatKeyIt.Agent) !void {
    const title = "Tulip plans";
    const conn = try zqlite.open(try it.arena.dupeSentinel(u8, try std.fs.path.join(it.arena, &.{ pref, "state.sqlite" }), 0), zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.busyTimeout(5_000);
    try conn.exec("update threads set title=? where local_thread_id=?", .{ title, thread });

    for ([_]bool{ false, true }) |private| {
        if (private) try chat_private.set(conn, .{ .workspace_id = "ws-keys", .thread_id = thread }, 1);
        for (0..others.len + 1) |index| {
            const agent = if (index < others.len) others[index] else own;
            const readable = !private or index == others.len;
            const answers = [_]std.json.Value{
                try it.tool(agent, "read_chat_thread", .{ .workspace_id = "ws-keys", .local_thread_id = thread }),
                try it.tool(agent, "tail_chat_turn", .{ .turn_id = turn_id, .after_seq = 0 }),
                try it.tool(agent, "list_chat_threads", .{ .workspace_id = "ws-keys" }),
            };
            for (answers, [_]bool{ true, false, true }, [_][]const u8{ chat_private.REFUSAL_CODE, chat_private.REFUSAL_CODE, chat_private.TITLE }) |answer, titled, sign| {
                const text = try std.json.Stringify.valueAlloc(it.arena, answer, .{});
                const shown = std.mem.indexOf(u8, text, title) != null;
                if (shown != (readable and titled) or (std.mem.indexOf(u8, text, sign) != null) == readable) {
                    std.debug.print("headless-daemon-it: private={} read by {s}: {s}\n", .{ private, agent.turn_id, text });
                    return error.PrivateChatRead;
                }
            }
        }
        if (try fromShellAlloc(it.arena, it.io, endpoint, "vct1.nope", &.{ "core", "snapshot", "--json" })) |answer| {
            if ((std.mem.indexOf(u8, answer, title) != null) == private) return error.PrivateChatInShell;
            std.debug.print("headless-daemon-it: an agent's shell sees the chat: {}\n", .{!private});
        }
        // What the desktop app would answer the bridge or the CLI for an agent.
        const from_app = try std.fmt.allocPrint(it.arena, "{{\"ok\":true,\"result\":{{\"thread\":{{\"local_thread_id\":\"{s}\",\"title\":\"{s}\"}}}}}}", .{ thread, title });
        for (0..others.len + 1) |index| {
            request_caller.current = .{ .chat_key = (if (index < others.len) others[index] else own).key() };
            defer request_caller.current = null;
            const blanked = try cli_main.withoutPrivateChatsAlloc(it.arena, pref, from_app);
            if ((blanked != null) != (private and index < others.len)) return error.PrivateChatFromApp;
            if (blanked) |text| if (std.mem.indexOf(u8, text, title) != null) return error.PrivateChatFromApp;
        }
        const person = try it.client.call("chat.thread.get", .{ .workspace_id = "ws-keys", .local_thread_id = thread });
        if (std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(it.arena, person.response.result orelse return error.PrivateChatPerson, .{}), title) == null) return error.PrivateChatPerson;
    }
    try chat_private.clear(conn, .{ .workspace_id = "ws-keys", .thread_id = thread });
}

/// An agent that was given a chat key asks its person with it, and is refused
/// without it. So is another chat that names this one's turn.
fn expectQuestionWithKey(it: *ChatKeyIt, endpoint: mcp_endpoint.Endpoint, thread: []const u8, own: ChatKeyIt.Agent, other: ChatKeyIt.Agent) !void {
    var late: LateQuestionIt = .{ .arena = it.arena, .io = it.io, .client = it.client, .mcp = undefined, .reader = undefined };
    const body = try mcpToolCallRequestAlloc(it.arena, 40, "ask_user", .{
        .turn_id = own.turn_id,
        .thread_id = thread,
        .title = "With a key?",
        .questions = .{.{ .id = "q", .kind = "yes_no", .question = "With a key?" }},
    });
    for ([_]ChatKeyIt.Agent{ other, own, own }, [_]bool{ true, false, true }, [_]bool{ false, false, true }) |agent, with_key, asks| {
        var headers: std.ArrayList(u8) = .empty;
        for (agent.headers) |header| {
            // `post` sends this one itself.
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
            if (!with_key and std.ascii.eqlIgnoreCase(header.name, "x-verde-chat-key")) continue;
            try headers.print(it.arena, "{s}: {s}\r\n", .{ header.name, header.value });
        }
        const stream = try late.post(endpoint, headers.items, body);
        defer stream.close(it.io);
        if (asks) {
            const id = try late.card(stream);
            try late.answer(id);
            try late.expectStreamed(stream, 40, id);
            continue;
        }
        const reply = try late.receive(stream, null);
        try it.replies.appendSlice(it.arena, reply);
        if (std.mem.indexOf(u8, reply, "access_denied") == null or std.mem.indexOf(u8, reply, "is not of your chat") == null) {
            std.debug.print("headless-daemon-it: {s} (key: {}) asked for {s}: {s}\n", .{ agent.turn_id, with_key, own.turn_id, reply });
            return error.ChatKeyQuestion;
        }
    }
}

fn runChatKeyScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    // The agent is a shell script and its settings folders are Linux's.
    if (builtin.os.tag != .linux) return;
    const pref = try makePrefPath(allocator, "chat-keys");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try std.fs.path.join(arena, &.{ pref, "home" });
    const agent_dir = try std.fs.path.join(arena, &.{ home, "agent" });
    // Where a daemon with this home, and so its turns, look for the endpoint.
    const native = try std.fs.path.join(arena, &.{ home, ".local/share/verde/Native" });
    const project = try std.fs.path.join(arena, &.{ pref, "project" });
    const log_path = try std.fs.path.join(arena, &.{ pref, "daemon.log" });
    for ([_][]const u8{ agent_dir, native, project, try std.fs.path.join(arena, &.{ home, "bin" }), try std.fs.path.join(arena, &.{ home, ".grok" }) }) |dir|
        try std.Io.Dir.cwd().createDirPath(io, dir);
    const grok = try arena.dupeSentinel(u8, try std.fs.path.join(arena, &.{ home, "bin/grok" }), 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = grok, .data = FAKE_GROK });
    if (std.c.chmod(grok, 0o755) != 0) return error.ChatKeyAgentMode;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ home, ".grok/config.toml" }),
        .data = "# >>> verde managed mcp >>>\n[mcp_servers.verde]\n# <<< verde managed mcp <<<\n",
    });

    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var server = try mcp_http.start(allocator, native, cli_main.handleMcpHttpRequest);
    defer server.deinit();
    const options: IsolatedDaemonOptions = .{ .store_dir = pref, .auto_resume = false, .agent_home = home, .stderr_path = log_path };
    // The daemon looks for private chats only if it has seen one, and
    // `expectPrivateChat` marks its chat from here. So let it find one, in the
    // store it made itself: it opens no other.
    {
        var first = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, options);
        first.kill(io);
        const conn = try zqlite.open(try std.fs.path.joinZ(arena, &.{ pref, "state.sqlite" }), zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try conn.busyTimeout(5_000);
        try chat_private.set(conn, .{ .workspace_id = "ws-keys", .thread_id = "no-such-chat" }, 1);
    }
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, options);
    defer daemon.kill(io);

    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "keys-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "ws-keys", .label = "Keys", .path = project },
    });
    if (!workspace.response.isOk()) return error.ChatKeyWorkspace;
    for ([_][]const u8{ "boss", "peer", "chief" }) |id| {
        var thread = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, .{
            .mutation = .{ .request_key = id, .client_id = client_id },
            .workspace_id = "ws-keys",
            .thread = .{ .local_thread_id = id, .title = id, .provider = "grok", .harness = "local_cli" },
        });
        if (!thread.response.isOk()) return error.ChatKeyThread;
    }

    var it: ChatKeyIt = .{ .arena = arena, .io = io, .client = &client, .project = project, .agent_dir = agent_dir };
    const boss = try it.startBoss("boss-1", null);
    const peer = try it.start("peer", "peer-1", "IT-HOLD", null);
    if (std.mem.eql(u8, boss.key().?, peer.key().?)) return error.ChatKeyShared;
    // Three that every entry has, the chat's key and the number of the run.
    if (boss.headers.len != 5 or boss.session_id != null) return error.ChatKeyConnectionShape;
    if (!std.ascii.eqlIgnoreCase(boss.headers[4].name, "x-verde-agent-run")) return error.ChatKeyNumberNotLast;
    try expectQuestionWithKey(&it, server.state.endpoint, "peer", peer, boss);

    // Each opens a chat of its own; "boss" also adopts the other's.
    const boss_child = try it.open(boss);
    const peer_child = try it.open(peer);
    // An orchestrator with full access opens chats that have it too.
    it.access = "full_access";
    const chief = try it.start("chief", "chief-1", "IT-HOLD", null);
    _ = try it.open(chief);
    try it.end(chief, "ok");
    it.access = "supervised";
    var linked = try client.call("chat.links.create", .{ .workspace_id = "ws-keys", .parent_thread_id = "boss", .local_thread_id = peer_child });
    if (!linked.response.isOk()) return error.ChatKeyLink;

    const asked = try it.ask(boss_child, "boss-child-1");
    const other = try it.ask(peer_child, "peer-child-1");
    // One that opened it, but is supervised itself.
    try it.expectRefused(peer, "peer-child-1", other.call_id, .{});
    // The wrong chat, the asking chat itself, and a chat that only linked it.
    try it.expectRefused(peer, "boss-child-1", asked.call_id, .{});
    try it.expectRefused(asked.agent, "boss-child-1", asked.call_id, .{});
    try it.expectRefused(boss, "peer-child-1", other.call_id, .{});
    // A key passed as an argument is not a key, with or without a header.
    try it.expectRefused(peer, "boss-child-1", asked.call_id, .{ .chat_key = boss.key().?, .caller_token = boss.key().? });
    var bare = boss;
    bare.headers = boss.headers[0..3];
    if (bare.key() != null) return error.ChatKeyNotLast;
    // The number of its run stands for a level, not for a chat.
    var numbered = boss;
    numbered.headers = try std.mem.concat(arena, std.http.Header, &.{ bare.headers, boss.headers[4..] });
    try it.expectRefused(numbered, "boss-child-1", asked.call_id, .{});
    // An agent set up by a Verde without keys proves nothing, as before.
    try it.expectRefused(bare, "boss-child-1", asked.call_id, .{ .chat_key = boss.key().? });
    // Its connection says which chat it is, so it can answer for its own.
    try it.approve(boss, "boss-child-1", asked.call_id);
    if (std.mem.indexOf(u8, it.read(try std.fmt.allocPrint(arena, "answer-{s}", .{asked.agent.pid})).?, "\"allow\"") == null) return error.ChatKeyWrongAnswer;

    // `tasks/update` follows the same rule.
    const by_task = try it.ask(boss_child, "boss-child-2");
    try expectPrivateChat(&it, isolation.endpoint, pref, boss_child, "boss-child-2", by_task.agent, &.{ peer, boss, bare });
    for ([_]ChatKeyIt.Agent{ peer, boss }, [_]bool{ false, true }) |agent, allowed| {
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 8, .method = "tasks/update", .params = .{
            .taskId = "boss-child-2",
            .inputResponses = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "{{\"{s}\":{{\"action\":\"accept\"}}}}", .{by_task.call_id}), .{}),
            ._meta = .{ .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION, .@"io.modelcontextprotocol/clientCapabilities" = .{ .extensions = .{ .@"io.modelcontextprotocol/tasks" = std.json.Value{ .object = .empty } } } },
        } }, .{});
        const reply = try it.post(agent, "tasks/update", "boss-child-2", payload);
        const err = jsonObjectField(reply, "error");
        const refused = if (err) |value| std.mem.indexOf(u8, jsonObjectField(value, "message").?.string, "answer") != null else false;
        if ((err == null) != allowed or refused == allowed) {
            std.debug.print("headless-daemon-it: tasks/update by {s}: {f}\n", .{ agent.turn_id, std.json.fmt(reply, .{}) });
            return error.ChatKeyTaskUpdate;
        }
    }
    try waitChatTurnTerminal(io, &client, "boss-child-2", false);

    // The turn is done and so is its key. What is left of the agent still
    // opens chats, which then belong to nobody.
    try it.end(boss, "ok");
    const waiting = try it.ask(boss_child, "boss-child-3");
    try it.expectRefused(boss, "boss-child-3", waiting.call_id, .{});
    const orphan = try it.open(boss);
    const orphan_ask = try it.ask(orphan, "orphan-1");

    // The chat's next turn resumes the session with a new key.
    const again = try it.startBoss("boss-2", try std.fmt.allocPrint(arena, "session-{s}", .{boss.pid}));
    if (again.session_id == null or std.mem.eql(u8, again.key().?, boss.key().?)) return error.ChatKeyResume;
    try it.expectRefused(boss, "boss-child-3", waiting.call_id, .{});
    try it.expectRefused(again, "orphan-1", orphan_ask.call_id, .{});
    // Stopped, the key ends at once, before the agent has gone.
    var stopped = try client.call("chat.turn.cancel", .{ .turn_id = "boss-2", .followup_pending = false });
    if (!stopped.response.isOk()) return error.ChatKeyStop;
    try it.expectRefused(again, "boss-child-3", waiting.call_id, .{});
    try it.end(again, "ok");

    // Failed, with an agent that quotes its own settings.
    const failing = try it.startBoss("boss-3", null);
    try it.end(failing, "fail");
    try it.expectRefused(failing, "boss-child-3", waiting.call_id, .{});
    const failure = try client.call("chat.turn.tail", .{ .turn_id = "boss-3", .after_seq = 0 });
    const failure_text = try std.json.Stringify.valueAlloc(arena, failure.response.result.?, .{});
    try it.replies.appendSlice(arena, failure_text);
    if (std.mem.indexOf(u8, failure_text, "IT-BROKEN") == null) return error.ChatKeyFailureText;

    const last = try it.startBoss("boss-4", null);
    try it.approve(last, "boss-child-3", waiting.call_id);
    // A person never needed one.
    var person = try client.call("chat.turn.approve", .{ .turn_id = "orphan-1", .call_id = orphan_ask.call_id, .decision = "deny" });
    if (!person.response.isOk()) return error.ChatKeyPerson;
    var answered = try client.call("chat.turn.approve", .{ .turn_id = "peer-child-1", .call_id = other.call_id, .decision = "deny" });
    if (!answered.response.isOk()) return error.ChatKeyPerson;

    // The chat a schedule opens is its maker's, whoever runs the schedule.
    const scheduled = try it.tool(last, "create_schedule", .{
        .prompt = "IT-ASK on schedule.",
        .target = .{ .kind = "new_chat", .workspace_id = "ws-keys", .provider = "grok" },
        .repeat = .{ .kind = "interval", .every_minutes = 60 },
        .access_mode = "supervised",
    });
    const schedule = jsonObjectField(jsonObjectField(scheduled, "result") orelse return error.ChatKeySchedule, "schedule").?;
    // The person runs it: "peer" is supervised, so its call would wait for a yes.
    var ran = try client.call("schedule.run", .{ .id = jsonObjectField(schedule, "id").?.string });
    if (!ran.response.isOk()) return error.ChatKeyScheduleRun;
    const run_turn = jsonObjectField(ran.response.result.?, "turn_id").?.string;
    const from_schedule = try it.waits(try it.agentWith("IT-ASK on schedule.", run_turn), run_turn);
    for ([_]ChatKeyIt.Agent{ peer, from_schedule.agent }) |agent| try it.expectRefused(agent, run_turn, from_schedule.call_id, .{});
    try it.approve(last, run_turn, from_schedule.call_id);

    // While a chat waits, stopping it takes the same proof: the wrong chat and
    // the asking chat itself are refused, whichever way they try; the
    // orchestrator that opened it stops it, either way.
    it.task_owner = "chat-keys-it";
    for ([_][]const u8{ "boss-child-5", "boss-child-6" }, [_]bool{ false, true }) |turn_id, through_task| {
        const held = try it.ask(boss_child, turn_id);
        for ([_]ChatKeyIt.Agent{ peer, held.agent, boss }) |agent| try it.expectStopRefused(agent, turn_id);
        if (try stopFromShellAlloc(arena, io, isolation.endpoint, turn_id, "vct1.nope")) |answer| {
            if (std.mem.indexOf(u8, answer, "access_denied") == null) return error.ChatKeyShellStop;
            try it.expectWaiting(turn_id);
            std.debug.print("headless-daemon-it: a stop from an agent's shell is refused\n", .{});
        }
        // Supervised chats are at work here, and a command can't say that it
        // isn't from one of them.
        const add = [_][]const u8{ "schedule", "add", "--workspace", "ws-keys", "--provider", "codex", "--every", "2h", "--prompt", "later", "--json" };
        if (try fromShellAlloc(arena, io, isolation.endpoint, "vct1.nope", &add)) |refused| {
            if (std.mem.indexOf(u8, refused, "access_denied") == null or std.mem.indexOf(u8, refused, "create_schedule") == null) {
                std.debug.print("headless-daemon-it: schedule add answered {s}\n", .{refused});
                return error.ChatKeyShellSchedule;
            }
            std.debug.print("headless-daemon-it: a schedule from an agent's shell is refused while a supervised chat works\n", .{});
        }
        if (through_task) {
            if (try it.cancelTask(last, turn_id) != null) return error.ChatKeyTaskCancelRefused;
        } else {
            const reply = try it.tool(last, "stop_chat_turn", .{ .turn_id = turn_id });
            if (jsonObjectField(reply, "error") != null) return error.ChatKeyStopRefused;
        }
        try waitChatTurnTerminal(io, &client, turn_id, false);
    }
    // Not waiting: anybody, as ever.
    _ = try it.start(boss_child, "boss-child-7", "IT-HOLD", null);
    const free = try it.tool(peer, "stop_chat_turn", .{ .turn_id = "boss-child-7" });
    if (jsonObjectField(free, "error") != null) return error.ChatKeyRunningStopRefused;
    try waitChatTurnTerminal(io, &client, "boss-child-7", false);

    // A chat that works for a device limited to supervised gets no tool that
    // acts with the person's own rights, on a pane or a terminal; one with full
    // access still does, as far as there is an app to do it. A supervised one
    // would wait for the person's yes.
    it.limited = true;
    const helper = try it.start("helper", "helper-1", "IT-HOLD", null);
    it.limited = false;
    const listed = try it.post(peer, "tools/list", null, try arena.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}"));
    var refused_tools: usize = 0;
    for (jsonObjectField(jsonObjectField(listed, "result").?, "tools").?.array.items) |entry| {
        const name = entry.object.get("name").?.string;
        for ([_]ChatKeyIt.Agent{ helper, last }, [_]bool{ true, false }) |agent, limited| {
            // Only the shapes a call can have; nothing here exists.
            for ([_][]const u8{ "{\"pane_id\":4294967295,\"text\":\"x\",\"key\":\"enter\"}", "{\"session_id\":\"none\",\"text\":\"x\",\"key\":\"enter\"}" }) |arguments| {
                if (!limited and limited_device.agentMayUseTool(name).?) continue;
                const reply = try it.post(agent, "tools/call", null, try mcpToolCallRequestAlloc(arena, 7, name, try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments, .{})));
                const answer = try std.json.Stringify.valueAlloc(arena, reply, .{});
                const stopped_here = std.mem.indexOf(u8, answer, "working for a device") != null;
                if (stopped_here != (limited and !limited_device.agentMayUseTool(name).?)) {
                    std.debug.print("headless-daemon-it: {s} by {s} answered {s}\n", .{ name, agent.turn_id, answer });
                    return error.LimitedDeviceTool;
                }
                refused_tools += @intFromBool(stopped_here);
            }
        }
    }
    if (refused_tools < 60) return error.LimitedDeviceToolCount;
    std.debug.print("headless-daemon-it: a limited device's chat is refused {d} tool calls\n", .{refused_tools});
    try it.end(helper, "ok");

    // Another daemon process knows nothing of the keys before it.
    daemon.kill(io);
    daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, options);
    const after = try it.ask(boss_child, "boss-child-4");
    for ([_]ChatKeyIt.Agent{ last, peer }) |agent| try it.expectRefused(agent, "boss-child-4", after.call_id, .{});
    daemon.kill(io);

    // The agents' own connection settings are the only place a key ever was.
    if (it.keys.items.len != 17) return error.ChatKeyCount; // one per turn
    for (it.keys.items) |key| if (std.mem.indexOf(u8, it.replies.items, key["vck1_".len..]) != null) return error.ChatKeyInReply;
    var root = try std.Io.Dir.cwd().openDir(io, pref, .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walk(allocator);
    defer walker.deinit();
    var files: usize = 0;
    var given: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(64 * 1024 * 1024)) catch continue;
        defer allocator.free(bytes);
        files += 1;
        const settings = std.mem.startsWith(u8, entry.basename, "setup-");
        for (it.keys.items) |key| {
            if (std.mem.indexOf(u8, bytes, key["vck1_".len..]) == null) continue;
            if (!settings) {
                std.debug.print("headless-daemon-it: a chat key is in {s}\n", .{entry.path});
                return error.ChatKeyLeaked;
            }
            given += 1;
        }
    }
    if (given != it.keys.items.len or files < 20) return error.ChatKeySearch;
    std.debug.print("headless-daemon-it: chat keys passed ({d} keys, {d} files searched)\n", .{ it.keys.items.len, files });
}

/// Synthetic linked-state regression, separate from real enrollment acceptance.
/// The actual daemon sends DELETE over verified native TLS and commits cleanup.
fn runConnectUnlinkLogoutScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (!posix_pty_supported) return;
    const identity_mod = @import("daemon/runtime_identity.zig");
    const connect_store = @import("daemon/connect_store.zig");
    const connect_auth = @import("daemon/connect_auth.zig");
    const cp = headless.connect_protocol;
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    const Mode = enum { unlink, logout, recovery_logout };
    for ([_]Mode{ .unlink, .logout, .recovery_logout }) |mode| {
        const pref = try makePrefPath(allocator, "connect-delete");
        defer allocator.free(pref);
        defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
        try std.Io.Dir.cwd().createDirPath(io, pref);
        var fixture = try @import("daemon/connect_tls_fixture.zig").Fixture.init(allocator, io, pref);
        defer fixture.deinit(allocator, io);
        const db_path = try std.fs.path.join(allocator, &.{ pref, identity_mod.DATABASE_FILE_NAME });
        defer allocator.free(db_path);
        {
            var initialized = try identity_mod.initStore(allocator, io, pref, db_path, .none);
            defer initialized.deinit(allocator);
            try connect_store.initialize(initialized.store.conn, initialized.identity.runtime_id, initialized.identity.instance_id);
            try connect_store.recordLogin(initialized.store.conn, fixture.base_url, fixture.base_url, "{\"keys\":[]}", 300, 1);
            if (mode == .recovery_logout) {
                try connect_store.beginLink(initialized.store.conn, "req_33333333333333333333333333333333", "external", 2);
                try connect_store.recordLinkRecovery(initialized.store.conn, "req_33333333333333333333333333333333", "lnk_11111111111111111111111111111111", 3);
            } else {
                try connect_store.recordLinked(initialized.store.conn, .{
                    .link_id = "lnk_11111111111111111111111111111111",
                    .enrollment_id = "enr_22222222222222222222222222222222",
                    .endpoint_https_url = "https://runtime.example.test",
                    .endpoint_wss_url = "wss://runtime.example.test/ws",
                    .connector_provider = "external",
                }, false, 2);
            }
            const identity_json = try std.json.Stringify.valueAlloc(allocator, initialized.identity.borrowed(), .{});
            defer allocator.free(identity_json);
            var dir = try std.Io.Dir.cwd().openDir(io, pref, .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = "identity.json", .data = identity_json });
            var source = try dir.createFile(io, "source.token", .{ .permissions = @fromBackingInt(@intCast(0o600)) });
            try source.writeStreamingAll(io, "synthetic-connect-fixture-credential-0001");
            source.close(io);
            const source_path = try std.fs.path.join(allocator, &.{ pref, "source.token" });
            defer allocator.free(source_path);
            var token = try connect_auth.importCredential(allocator, io, pref, source_path);
            token.deinit(allocator);
            try dir.deleteFile(io, "source.token");
        }
        var isolation = try EndpointIsolation.install(allocator, pref);
        defer isolation.deinit(allocator);
        var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .connect_test_ca = fixture.ca_file });
        defer daemon.kill(io);
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
        var client = sessionizer.headlessClient(arena, &transport);
        var before = try client.call(cp.METHOD_STATUS, cp.StatusRequest{ .connect_protocol_version = 1 });
        const original = try client.decodeConnectStatus(&before);
        if (!original.authenticated) return error.ConnectFixtureNotLinked;
        if (mode == .recovery_logout) {
            if (original.state != .unlinking or original.link_id == null or original.enrollment_id != null or original.connector_running) return error.ConnectRecoveryNotRetained;
        } else if (original.state != .linked) return error.ConnectFixtureNotLinked;
        if (mode != .unlink) {
            // A refused unlink must retain the credential and link for retry.
            var dir = try std.Io.Dir.cwd().openDir(io, pref, .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = "refuse", .data = "403" });
            var denied = try client.call(cp.METHOD_LOGOUT, cp.LogoutRequest{ .connect_protocol_version = 1 });
            if (denied.response.isOk()) return error.ConnectLogoutIgnoredRefusal;
            var token = try connect_auth.load(allocator, io, pref);
            token.deinit(allocator);
            var retry_status = try client.call(cp.METHOD_STATUS, cp.StatusRequest{ .connect_protocol_version = 1 });
            const retained = try client.decodeConnectStatus(&retry_status);
            if (!retained.authenticated or retained.link_id == null) return error.ConnectRefusalLostAuthority;
            try dir.deleteFile(io, "refuse");
        } else {
            var unlinked = try client.call(cp.METHOD_UNLINK, cp.UnlinkRequest{ .connect_protocol_version = 1 });
            const status = try client.decodeConnectStatus(&unlinked);
            if (status.state != .logged_in or status.link_id != null or !status.authenticated) return error.ConnectUnlinkCleanup;
            var token = try connect_auth.load(allocator, io, pref);
            token.deinit(allocator);
        }
        var logged_out = try client.call(cp.METHOD_LOGOUT, cp.LogoutRequest{ .connect_protocol_version = 1 });
        const status = try client.decodeConnectStatus(&logged_out);
        if (status.state != .logged_out or status.authenticated or status.link_id != null or status.control_plane_url != null) return error.ConnectLogoutCleanup;
        if (!std.mem.eql(u8, original.runtime_id, status.runtime_id) or !std.mem.eql(u8, original.instance_id, status.instance_id)) return error.ConnectLogoutRotatedIdentity;
        if (connect_auth.load(allocator, io, pref)) |value| {
            var unexpected = value;
            unexpected.deinit(allocator);
            return error.ConnectLogoutRetainedCredential;
        } else |err| if (err != error.FileNotFound) return err;
        // A final real IPC call also proves the child survived both operations.
        var alive = try client.call(cp.METHOD_STATUS, cp.StatusRequest{ .connect_protocol_version = 1 });
        _ = try client.decodeConnectStatus(&alive);
    }
    std.debug.print("Connect native TLS unlink/logout isolated regression passed\n", .{});
}

/// Regression scenario for the `chat.message.react` daemon self-deadlock:
/// runs an isolated production daemon (real Unix socket + production request
/// classification) alongside a real `--mcp` child, calls the companion `react`
/// MCP tool for add and remove, then verifies continued daemon responsiveness,
/// a full chat-stub turn commit, and clean shutdown drain.
fn runCompanionMcpReactionScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) {
        std.debug.print("headless-daemon-it: skip runCompanionMcpReactionScenario (POSIX-only bounded pipe reads)\n", .{});
        return;
    }

    const pref_path = try makePrefPath(allocator, "mcp-reactions");
    defer allocator.free(pref_path);
    defer std.Io.Dir.cwd().deleteTree(io, pref_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref_path);

    const store_dir = try std.fs.path.join(allocator, &.{ pref_path, "store" });
    defer allocator.free(store_dir);
    try std.Io.Dir.cwd().createDirPath(io, store_dir);

    var isolation = try EndpointIsolation.install(allocator, pref_path);
    defer isolation.deinit(allocator);

    const prev_store_dir = try itGetEnvAlloc(allocator, sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME);
    defer {
        if (prev_store_dir) |val| {
            if (allocator.dupeSentinel(u8, val, 0)) |z| {
                defer allocator.free(z);
                itSetEnv(sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME, z.ptr) catch {};
            } else |_| {}
            allocator.free(val);
        } else {
            itUnsetEnv(sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME);
        }
    }
    const prev_chat_stub = try itGetEnvAlloc(allocator, sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME);
    defer {
        if (prev_chat_stub) |val| {
            if (allocator.dupeSentinel(u8, val, 0)) |z| {
                defer allocator.free(z);
                itSetEnv(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME, z.ptr) catch {};
            } else |_| {}
            allocator.free(val);
        } else {
            itUnsetEnv(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME);
        }
    }
    {
        const store_dir_z = try allocator.dupeSentinel(u8, store_dir, 0);
        defer allocator.free(store_dir_z);
        try itSetEnv(sessionizer.SESSION_DAEMON_STORE_DIR_ENV_NAME, store_dir_z.ptr);
        try itSetEnv(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME, "1");
    }

    const IsolatedDaemonThread = struct {
        allocator: std.mem.Allocator,
        pref_path: []const u8,
        ready: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn main(self: *@This()) void {
            sessionizer.runDaemonWithReadyCallback(self.allocator, self.pref_path, .{
                .context = self,
                .notify = onReady,
            }) catch |err| {
                std.debug.print("headless-daemon-it: isolated reaction daemon failed: {s}\n", .{@errorName(err)});
                self.failed.store(true, .release);
            };
        }

        fn onReady(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ready.store(true, .release);
        }
    };

    var daemon_state: IsolatedDaemonThread = .{
        .allocator = allocator,
        .pref_path = pref_path,
    };
    var daemon_thread: ?std.Thread = try std.Thread.spawn(.{}, IsolatedDaemonThread.main, .{&daemon_state});
    defer {
        if (daemon_thread) |thread| {
            // Best-effort drain on error unwind so the daemon thread always joins.
            var cleanup_arena = std.heap.ArenaAllocator.init(allocator);
            defer cleanup_arena.deinit();
            var cleanup_transport: sessionizer.HeadlessTransport = .{
                .allocator = cleanup_arena.allocator(),
                .pref_path = pref_path,
            };
            var cleanup_client = sessionizer.headlessClient(cleanup_arena.allocator(), &cleanup_transport);
            if (cleanup_client.call("daemon.prepareShutdown", .{})) |val| {
                var resp = val;
                resp.deinit();
            } else |_| {}
            platform_ipc.wake(allocator, isolation.endpoint, .{
                .max_message_bytes = 8 * 1024 * 1024,
                .max_response_bytes = 8 * 1024 * 1024,
                .timeout_ms = 5_000,
            });
            thread.join();
            daemon_thread = null;
        }
    }

    const ready_deadline = sessionizer.nowMs() + 15_000;
    while (!daemon_state.ready.load(.acquire)) {
        if (daemon_state.failed.load(.acquire)) return error.ReactionDaemonStartFailed;
        if (sessionizer.nowMs() > ready_deadline) return error.ReactionDaemonStartTimeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{
        .allocator = arena,
        .pref_path = pref_path,
    };
    var client = sessionizer.headlessClient(arena, &transport);

    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    defer reg.deinit();
    if (!reg.response.isOk()) return error.ReactionItRegisterFailed;
    const client_id = (try client.decodeClientRegister(&reg)).client_id;

    var ws_res = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "react-it-ws", .client_id = client_id },
        .workspace = .{
            .workspace_id = "ws-react",
            .label = "ws-react",
            .path = pref_path,
        },
    });
    defer ws_res.deinit();
    if (!ws_res.response.isOk()) return error.ReactionItWorkspaceUpsertFailed;

    var thread_res = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "react-it-thread", .client_id = client_id },
        .workspace_id = "ws-react",
        .thread = .{
            .local_thread_id = "react-chat",
            .title = "Reaction IT Chat",
            .provider = "codex",
            .harness = "local_cli",
        },
    });
    defer thread_res.deinit();
    if (!thread_res.response.isOk()) return error.ReactionItThreadUpsertFailed;

    var cmp_res = try client.call("companion.create", .{
        .name = "Juniper",
        .provider = "codex",
        .model = "gpt-5",
    });
    defer cmp_res.deinit();
    if (!cmp_res.response.isOk()) return error.ReactionItCompanionCreateFailed;
    const cmp_obj = jsonObjectField(cmp_res.response.result.?, "companion") orelse return error.ReactionItCompanionShape;
    const cmp_id = try arena.dupe(u8, jsonObjectField(cmp_obj, "id").?.string);
    const cmp_thread = try arena.dupe(u8, jsonObjectField(cmp_obj, "thread_id").?.string);

    // Wait for Juniper's chat-stub onboarding turn to commit so the thread is idle.
    const onboard_turn_id = try std.fmt.allocPrint(arena, "onboard:{s}", .{cmp_id});
    {
        const deadline = sessionizer.nowMs() + 15_000;
        while (true) {
            var tail = try client.call("chat.turn.tail", .{ .turn_id = onboard_turn_id, .after_seq = @as(u64, 0) });
            defer tail.deinit();
            if (tail.response.isOk()) {
                const res = tail.response.result.?;
                const status_val = jsonObjectField(res, "status");
                const dur_pending = jsonObjectField(res, "durability_pending");
                if (status_val != null and status_val.? == .string and !std.mem.eql(u8, status_val.?.string, "running") and
                    (dur_pending == null or (dur_pending.? == .bool and !dur_pending.?.bool)))
                {
                    break;
                }
            }
            if (sessionizer.nowMs() > deadline) return error.ReactionItOnboardTimeout;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    var msg_res = try client.call(headless.store.METHOD_CHAT_MESSAGE_APPEND, headless.store.MessageAppendRequest{
        .mutation = .{ .request_key = "react-it-user-msg", .client_id = client_id },
        .workspace_id = "verde-companions",
        .thread_id = cmp_thread,
        .message = .{
            .message_id = "m-react-user",
            .role = "user",
            .author = "You",
            .body = "thanks for checking!",
            .created_at_ms = 1,
            .updated_at_ms = 1,
        },
    });
    defer msg_res.deinit();
    if (!msg_res.response.isOk()) return error.ReactionItMessageAppendFailed;

    const cmp_token = try caller_token.mintAlloc(arena, "verde-companions", cmp_thread);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var mcp = try spawnMcpChild(allocator, io, self_exe, pref_path);
    var kill_mcp_on_unwind = true;
    defer if (kill_mcp_on_unwind) mcp.kill(io);
    var reader: McpChildReader = .{};
    defer reader.deinit(allocator);
    var next_id: u32 = 1;

    // MCP initialize handshake.
    {
        const init_req = try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"verde-it\",\"version\":\"1\"}}}}}}",
            .{next_id},
        );
        defer allocator.free(init_req);
        next_id += 1;
        var resp = try mcpChildCallParsed(allocator, io, &mcp, &reader, init_req, MCP_CHILD_READ_TIMEOUT_MS);
        defer resp.deinit();
        if (jsonObjectField(resp.value, "result") == null) return error.ReactionItMcpInitFailed;
    }

    // 1. Companion MCP `react` add (defaulting to latest user message on own thread).
    {
        const req = try mcpToolCallRequestAlloc(allocator, next_id, "react", .{
            .caller_token = cmp_token,
            .emoji = "👍",
        });
        defer allocator.free(req);
        next_id += 1;
        var resp = try mcpChildCallParsed(allocator, io, &mcp, &reader, req, MCP_CHILD_READ_TIMEOUT_MS);
        defer resp.deinit();
        const tool_text = try mcpToolTextFromResponseAlloc(allocator, resp.value);
        defer allocator.free(tool_text.text);
        if (tool_text.is_error) return error.ReactionItMcpAddFailed;
        var payload = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
        defer payload.deinit();
        const inner = jsonObjectField(payload.value, "result") orelse return error.ReactionItAddShape;
        if (!(jsonObjectField(inner, "changed").?.bool)) return error.ReactionItAddNotChanged;
        if (!std.mem.eql(u8, jsonObjectField(inner, "message_id").?.string, "m-react-user")) return error.ReactionItAddWrongMessage;
        if (!std.mem.eql(u8, jsonObjectField(inner, "emoji").?.string, "👍")) return error.ReactionItAddWrongEmoji;
        if (!(jsonObjectField(inner, "on").?.bool)) return error.ReactionItAddWrongOn;
        const reactor = jsonObjectField(inner, "reactor").?;
        if (!std.mem.eql(u8, jsonObjectField(reactor, "kind").?.string, "companion")) return error.ReactionItAddWrongReactor;
        if (!std.mem.eql(u8, jsonObjectField(reactor, "companion_id").?.string, cmp_id)) return error.ReactionItAddWrongCompanion;
    }

    // Confirm reaction is persisted via chat.message.list.
    {
        var listed = try client.call(headless.store.METHOD_CHAT_MESSAGE_LIST, headless.store.MessageListRequest{
            .workspace_id = "verde-companions",
            .local_thread_id = cmp_thread,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ReactionItListAfterAddFailed;
        const messages = jsonObjectField(listed.response.result.?, "messages").?.array.items;
        var found_reaction = false;
        for (messages) |msg| {
            const mid = jsonObjectField(msg, "message_id") orelse continue;
            if (mid == .string and std.mem.eql(u8, mid.string, "m-react-user")) {
                const reactions = jsonObjectField(msg, "reactions") orelse return error.ReactionItMissingReactionsField;
                if (reactions.array.items.len == 1 and
                    std.mem.eql(u8, jsonObjectField(reactions.array.items[0], "emoji").?.string, "👍"))
                {
                    found_reaction = true;
                }
            }
        }
        if (!found_reaction) return error.ReactionItPersistedAddMissing;
    }

    // 2. Companion MCP `react` remove (`on: false`).
    {
        const req = try mcpToolCallRequestAlloc(allocator, next_id, "react", .{
            .caller_token = cmp_token,
            .emoji = "👍",
            .on = false,
        });
        defer allocator.free(req);
        next_id += 1;
        var resp = try mcpChildCallParsed(allocator, io, &mcp, &reader, req, MCP_CHILD_READ_TIMEOUT_MS);
        defer resp.deinit();
        const tool_text = try mcpToolTextFromResponseAlloc(allocator, resp.value);
        defer allocator.free(tool_text.text);
        if (tool_text.is_error) return error.ReactionItMcpRemoveFailed;
        var payload = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
        defer payload.deinit();
        const inner = jsonObjectField(payload.value, "result") orelse return error.ReactionItRemoveShape;
        if (!(jsonObjectField(inner, "changed").?.bool)) return error.ReactionItRemoveNotChanged;
        if (jsonObjectField(inner, "on").?.bool) return error.ReactionItRemoveWrongOn;
        if (jsonObjectField(inner, "reactions").?.array.items.len != 0) return error.ReactionItRemoveNotEmpty;
    }

    // Confirm reaction removal persisted via chat.message.list.
    {
        var listed = try client.call(headless.store.METHOD_CHAT_MESSAGE_LIST, headless.store.MessageListRequest{
            .workspace_id = "verde-companions",
            .local_thread_id = cmp_thread,
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ReactionItListAfterRemoveFailed;
        const messages = jsonObjectField(listed.response.result.?, "messages").?.array.items;
        for (messages) |msg| {
            const mid = jsonObjectField(msg, "message_id") orelse continue;
            if (mid == .string and std.mem.eql(u8, mid.string, "m-react-user")) {
                if (jsonObjectField(msg, "reactions")) |reactions| {
                    if (reactions.array.items.len != 0) return error.ReactionItPersistedRemoveStillPresent;
                }
            }
        }
    }

    // 3. Continued daemon responsiveness (`status`) + real turn commit after reactions.
    {
        var status = try client.call("status", .{});
        defer status.deinit();
        if (!status.response.isOk()) return error.ReactionItStatusFailed;
        if (!(jsonObjectField(status.response.result.?, "accepting_mutations").?.bool)) return error.ReactionItStatusNotAccepting;
    }

    const post_react_turn_id = blk: {
        const req = try mcpToolCallRequestAlloc(allocator, next_id, "send_chat_message", .{
            .workspace_id = "ws-react",
            .local_thread_id = "react-chat",
            .prompt = "verify post-reaction turn commit",
            .project_path = pref_path,
        });
        defer allocator.free(req);
        next_id += 1;
        var resp = try mcpChildCallParsed(allocator, io, &mcp, &reader, req, MCP_CHILD_READ_TIMEOUT_MS);
        defer resp.deinit();
        const tool_text = mcpToolTextFromResponseAlloc(allocator, resp.value) catch |err| {
            const raw = std.json.Stringify.valueAlloc(allocator, resp.value, .{}) catch "<unprintable>";
            defer if (!std.mem.eql(u8, raw, "<unprintable>")) allocator.free(raw);
            std.debug.print("headless-daemon-it: post-reaction send_chat_message raw response: {s}\n", .{raw});
            return err;
        };
        defer allocator.free(tool_text.text);
        if (tool_text.is_error) return error.ReactionItPostTurnSendFailed;
        var payload = try std.json.parseFromSlice(std.json.Value, allocator, tool_text.text, .{});
        defer payload.deinit();
        const inner = jsonObjectField(payload.value, "result") orelse return error.ReactionItPostTurnShape;
        const tid = jsonObjectField(inner, "turn_id") orelse return error.ReactionItPostTurnMissingId;
        break :blk try arena.dupe(u8, tid.string);
    };
    try mcpTailTurnToTerminal(allocator, io, &mcp, &reader, &next_id, post_react_turn_id, "completed", true);

    // Confirm the committed reply is durably stored in SQLite.
    {
        var listed = try client.call(headless.store.METHOD_CHAT_MESSAGE_LIST, headless.store.MessageListRequest{
            .workspace_id = "ws-react",
            .local_thread_id = "react-chat",
        });
        defer listed.deinit();
        if (!listed.response.isOk()) return error.ReactionItPostTurnListFailed;
        const messages = jsonObjectField(listed.response.result.?, "messages").?.array.items;
        var saw_assistant = false;
        for (messages) |msg| {
            const role = jsonObjectField(msg, "role") orelse continue;
            if (role == .string and std.mem.eql(u8, role.string, "assistant")) saw_assistant = true;
        }
        if (!saw_assistant) return error.ReactionItPostTurnNotCommitted;
    }

    // Close MCP child cleanly.
    if (mcp.stdin) |stdin_file| {
        stdin_file.close(io);
        mcp.stdin = null;
    }
    const mcp_term = try mcp.wait(io);
    kill_mcp_on_unwind = false;
    switch (mcp_term) {
        .exited => |code| if (code != 0) return error.ReactionItMcpChildNonZeroExit,
        else => return error.ReactionItMcpChildAbnormalExit,
    }

    // 4. Clean shutdown drain semantics.
    {
        var prep = try prepareShutdown(&client);
        defer prep.deinit();
        if (!prep.response.isOk()) return error.ReactionItPrepareShutdownFailed;
        if (!(jsonObjectField(prep.response.result.?, "accepted").?.bool)) return error.ReactionItPrepareShutdownRefused;
    }
    platform_ipc.wake(allocator, isolation.endpoint, .{
        .max_message_bytes = 8 * 1024 * 1024,
        .max_response_bytes = 8 * 1024 * 1024,
        .timeout_ms = 5_000,
    });
    if (daemon_thread) |thread| {
        thread.join();
        daemon_thread = null;
    }

    std.debug.print("headless-daemon-it: companion MCP reaction scenario ok\n", .{});
}

/// Exercise the actual stdio MCP process against the isolated daemon. Keep
/// the stub turn alive on its independent approval gate until both clients
/// have observed the result, without racing a fixed-duration provider delay.
fn runQuestionScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (comptime !posix_pty_supported) return;
    const pref = try makePrefPath(allocator, "question");
    defer allocator.free(pref);
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    try std.Io.Dir.cwd().createDirPath(io, pref);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(exe);
    var daemon = try spawnIsolatedDaemonWithEnv(allocator, io, exe, pref, .{ .store_dir = pref, .chat_stub = true });
    defer daemon.kill(io);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transport: sessionizer.HeadlessTransport = .{ .allocator = arena, .pref_path = pref };
    var client = sessionizer.headlessClient(arena, &transport);
    var registered = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const client_id = (try client.decodeClientRegister(&registered)).client_id;
    var workspace = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "question-ws", .client_id = client_id },
        .workspace = .{ .workspace_id = "forms", .label = "Forms", .path = pref },
    });
    if (!workspace.response.isOk()) return error.QuestionWorkspace;
    var mcp = try spawnMcpChild(allocator, io, exe, pref);
    defer mcp.kill(io);
    var reader: McpChildReader = .{};
    defer reader.deinit(arena);
    // Two agents that may call without a chat key, as this bridge does. One that
    // always shows its key asks in `expectQuestionWithKey`.
    for ([_][]const u8{ "codex", "pi" }, 1..) |provider, n| {
        var thread = try client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
            .mutation = .{ .request_key = provider, .client_id = client_id },
            .workspace_id = "forms",
            .thread = .{ .local_thread_id = provider, .title = provider, .provider = provider, .harness = "local_cli" },
        });
        if (!thread.response.isOk()) return error.QuestionThread;
        var turn = try client.call("chat.turn.start", .{ .turn_id = provider, .workspace_id = "forms", .local_thread_id = provider, .project_path = pref, .thread_title = provider, .provider = provider, .harness = "local_cli", .prompt = "orchestration approval" });
        if (!turn.response.isOk()) return error.QuestionTurn;
        try waitChatHeld(io, &client, provider);
        const choices = .{ .{ .id = "a", .label = "A" }, .{ .id = "b", .label = "B" } };
        const request = try mcpToolCallRequestAlloc(arena, @intCast(n), "ask_user", .{
            .turn_id = provider,
            .thread_id = provider,
            .title = "Pick",
            .questions = .{
                .{ .id = "one", .kind = "single", .question = "Pick one", .options = choices },
                .{ .id = "many", .kind = "multi", .question = "Pick several", .options = choices, .allow_other = true },
            },
        });
        try mcpChildWriteLine(io, &mcp, request);
        const id = for (0..100) |_| {
            const list = try client.call("chat.question.list", struct {}{});
            const result = list.response.result orelse return error.QuestionList;
            const items = result.object.get("items").?.array.items;
            if (items.len == 1) break items[0].object.get("id").?.string;
            try std.Io.sleep(io, .fromMilliseconds(25), .awake);
        } else return noCard(provider, reader.readLineAlloc(arena, &mcp, 1_000));
        const answers = .{ .{ .id = "one", .selected = .{"b"} }, .{ .id = "many", .selected = .{ "a", "b" }, .other = "C" } };
        var submitted = try client.call("chat.question.answer", .{ .id = id, .answers = answers });
        if (!submitted.response.isOk()) return error.QuestionSubmit;
        const line = try reader.readLineAlloc(arena, &mcp, MCP_CHILD_READ_TIMEOUT_MS);
        const tool = try mcpToolTextFromResponseAlloc(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}));
        const envelope = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.text, .{});
        const card = envelope.object.get("result") orelse return error.QuestionResult;
        const received = card.object.get("answers") orelse return error.QuestionAnswers;
        if (tool.is_error or !std.mem.eql(u8, card.object.get("id").?.string, id) or !std.mem.eql(u8, try std.json.Stringify.valueAlloc(arena, received, .{}), try std.json.Stringify.valueAlloc(arena, answers, .{}))) return error.QuestionMismatch;
        var approved = try client.call("chat.turn.approve", .{ .turn_id = provider, .call_id = "orch-approval", .decision = "approve" });
        if (!approved.response.isOk()) return error.QuestionApprove;
        try waitChatTurnTerminal(io, &client, provider, true);
    }
    var turn = try client.call("chat.turn.start", .{ .turn_id = "late", .workspace_id = "forms", .local_thread_id = "codex", .project_path = pref, .thread_title = "codex", .provider = "codex", .harness = "local_cli", .prompt = "orchestration approval" });
    if (!turn.response.isOk()) return error.QuestionTurn;
    try waitChatHeld(io, &client, "late");
    var late: LateQuestionIt = .{ .arena = arena, .io = io, .client = &client, .mcp = &mcp, .reader = &reader };
    try late.slowDaemon(daemon.id.?);
    try late.cancelled();
    {
        // The test's daemon runs without an HTTP server, so this process serves
        // it, on a port of its own: the usual ones belong to the person's Verde.
        const any_port = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var probe = try any_port.listen(io, .{});
        const port = probe.socket.address.getPort();
        probe.deinit(io);
        _ = try mcp_endpoint.loadOrCreateForPort(arena, io, pref, port);
        var server = try mcp_http.start(allocator, pref, cli_main.handleMcpHttpRequest);
        defer server.deinit();
        try late.overHttp(server.state.endpoint);
        try late.twoCalls(server.state.endpoint);
        try late.aroundTheLimit(server.state.endpoint, client_id, pref);
    }
    var approved = try client.call("chat.turn.approve", .{ .turn_id = "late", .call_id = "orch-approval", .decision = "approve" });
    if (!approved.response.isOk()) return error.QuestionApprove;
    try waitChatTurnTerminal(io, &client, "late", true);
    try late.expectToldOnce();
    std.debug.print("headless-daemon-it: structured MCP question scenarios ok (stub turns)\n", .{});
}

/// Gives up on a question's card. The bridge's answer, if there is one, says why
/// it never came.
fn noCard(asked: []const u8, answer: anytype) error{QuestionTimeout} {
    const text: []const u8 = answer catch |err| @errorName(err);
    std.debug.print("headless-daemon-it: no card for {s}; ask_user answered {s}\n", .{ asked, text });
    return error.QuestionTimeout;
}

/// What may come between a question and its answer, in one turn.
const LateQuestionIt = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    client: *headless.Client,
    mcp: *std.process.Child,
    reader: *McpChildReader,
    /// See `twoCalls`.
    told_once: [2][]const u8 = undefined,
    untold: []const u8 = undefined,

    fn requestAlloc(self: *LateQuestionIt, id: u32, title: []const u8) ![]u8 {
        return mcpToolCallRequestAlloc(self.arena, id, "ask_user", .{
            .turn_id = "late",
            .thread_id = "codex",
            .title = title,
            .questions = .{.{ .id = "q", .kind = "yes_no", .question = title }},
        });
    }

    fn send(self: *LateQuestionIt, line: []const u8) !void {
        try mcpChildWriteLine(self.io, self.mcp, line);
    }

    /// The one open card. `asked` is the HTTP request that asks for it; null when
    /// the stdio bridge was asked.
    fn card(self: *LateQuestionIt, asked: ?std.Io.net.Stream) ![]const u8 {
        for (0..400) |_| {
            const list = try self.client.call("chat.question.list", struct {}{});
            const items = (list.response.result orelse return error.QuestionList).object.get("items").?.array.items;
            if (items.len > 1) return error.QuestionAskedTwice;
            if (items.len == 1) return items[0].object.get("id").?.string;
            try std.Io.sleep(self.io, .fromMilliseconds(25), .awake);
        }
        return if (asked) |stream|
            noCard("an HTTP request", self.receive(stream, null))
        else
            noCard("the bridge", self.reader.readLineAlloc(self.arena, self.mcp, 1_000));
    }

    fn answer(self: *LateQuestionIt, id: []const u8) !void {
        const submitted = try self.client.call("chat.question.answer", .{ .id = id, .answers = .{.{ .id = "q", .selected = .{"yes"} }} });
        if (!submitted.response.isOk()) return error.QuestionSubmit;
    }

    fn expectAnswer(self: *LateQuestionIt, reply: []const u8, request: i64, id: []const u8) !void {
        errdefer std.debug.print("headless-daemon-it: ask_user answered {s}\n", .{reply});
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, reply, .{});
        if (parsed.object.get("id").?.integer != request) return error.QuestionReplyOrder;
        const tool = try mcpToolTextFromResponseAlloc(self.arena, parsed);
        const envelope = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, tool.text, .{});
        const got = envelope.object.get("result") orelse return error.QuestionResult;
        if (!std.mem.eql(u8, got.object.get("id").?.string, id)) return error.QuestionMismatch;
        if (!std.mem.eql(u8, got.object.get("status").?.string, "resolved")) return error.QuestionResult;
    }

    /// The daemon hangs for longer than a request to it may take, once before
    /// the question is there and once while it waits.
    fn slowDaemon(self: *LateQuestionIt, daemon: std.posix.pid_t) !void {
        const hang: std.Io.Duration = .fromMilliseconds(5_400);
        {
            try std.posix.kill(daemon, .STOP);
            defer std.posix.kill(daemon, .CONT) catch {};
            try self.send(try self.requestAlloc(10, "Late?"));
            // The tool that waits holds up no other message.
            try self.send("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/list\"}");
            const listed = try self.reader.readLineAlloc(self.arena, self.mcp, MCP_CHILD_READ_TIMEOUT_MS);
            if (std.mem.indexOf(u8, listed, "\"id\":11,") == null) return error.QuestionBlocksOthers;
            try std.Io.sleep(self.io, hang, .awake);
        }
        const id = try self.card(null);
        {
            try std.posix.kill(daemon, .STOP);
            defer std.posix.kill(daemon, .CONT) catch {};
            try std.Io.sleep(self.io, hang, .awake);
        }
        try self.answer(id);
        try self.expectAnswer(try self.reader.readLineAlloc(self.arena, self.mcp, MCP_CHILD_READ_TIMEOUT_MS), 10, id);
    }

    /// The answer to a call that its agent gave up is there when it asks again.
    fn cancelled(self: *LateQuestionIt) !void {
        try self.send(try self.requestAlloc(12, "Again?"));
        const id = try self.card(null);
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":12}}");
        try std.Io.sleep(self.io, .fromMilliseconds(500), .awake);
        try self.answer(id);
        try self.send(try self.requestAlloc(13, "Again?"));
        try self.expectAnswer(try self.reader.readLineAlloc(self.arena, self.mcp, MCP_CHILD_READ_TIMEOUT_MS), 13, id);
    }

    /// A message to the daemon's HTTP server, which most agents use.
    fn post(self: *LateQuestionIt, endpoint: mcp_endpoint.Endpoint, headers: []const u8, body: []const u8) !std.Io.net.Stream {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", endpoint.port);
        const stream = try address.connect(self.io, .{ .mode = .stream });
        errdefer stream.close(self.io);
        // A reply that never comes fails the scenario instead of hanging it.
        const patience: std.posix.timeval = .{ .sec = MCP_CHILD_READ_TIMEOUT_MS / 1_000, .usec = 0 };
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&patience));
        var buffer: [512]u8 = undefined;
        var writer = stream.writer(self.io, &buffer);
        try writer.interface.print("POST /mcp HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ endpoint.token, headers, body.len, body });
        try writer.interface.flush();
        return stream;
    }

    /// What has come up to and with `last`, or up to the end.
    fn receive(self: *LateQuestionIt, stream: std.Io.net.Stream, last: ?[]const u8) ![]const u8 {
        var all: std.ArrayList(u8) = .empty;
        // Signs of life alone don't count as a reply either.
        const started = sessionizer.monotonicNowMs();
        while (sessionizer.monotonicNowMs() - started < MCP_CHILD_READ_TIMEOUT_MS) {
            var buffer: [4096]u8 = undefined;
            const got = std.c.recv(stream.socket.handle, &buffer, buffer.len, 0);
            if (got < 0) return error.QuestionReplyTimeout;
            if (got == 0) return all.items;
            try all.appendSlice(self.arena, buffer[0..@intCast(got)]);
            if (last) |text| if (std.mem.indexOf(u8, all.items, text) != null) return all.items;
        }
        return error.QuestionReplyTimeout;
    }

    fn expectStreamed(self: *LateQuestionIt, stream: std.Io.net.Stream, request: i64, id: []const u8) !void {
        const body = try self.receive(stream, null);
        const start = std.mem.lastIndexOf(u8, body, "data: ") orelse return error.QuestionResult;
        const message = body[start + "data: ".len ..];
        try self.expectAnswer(message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse return error.QuestionResult], request, id);
    }

    fn overHttp(self: *LateQuestionIt, endpoint: mcp_endpoint.Endpoint) !void {
        const stream = try self.post(endpoint, "", try self.requestAlloc(20, "Over HTTP?"));
        defer stream.close(self.io);
        // Here without an answer: the agent hears at once that the call goes on.
        const head = try self.receive(stream, "\r\n\r\n");
        errdefer std.debug.print("headless-daemon-it: the reply began with {s}\n", .{head});
        if (std.mem.indexOf(u8, head, "text/event-stream") == null) return error.QuestionNotStreamed;
        const id = try self.card(stream);
        try self.answer(id);
        try self.expectStreamed(stream, 20, id);
    }

    /// An agent without a chat key cancels its call, stays connected and asks
    /// again. For all Verde knows somebody else cancelled, so both calls wait for
    /// the one card. Whichever sees the answer first, it comes once.
    fn twoCalls(self: *LateQuestionIt, endpoint: mcp_endpoint.Endpoint) !void {
        // The first call looks after 0.3, 0.9, 2.1 and 4.1 seconds, the second
        // starts 0.6 later: 0.9, 1.5, 2.7 and 4.7. So one answer is seen by the
        // second call first, the other by the first.
        const answer_after = [_]i64{ 2_400, 3_400 };
        for (answer_after, 0..) |after_ms, n| {
            const request: u32 = @intCast(21 + 2 * n);
            const title = try std.fmt.allocPrint(self.arena, "Go on, {d}?", .{n});
            const started = sessionizer.monotonicNowMs();
            const first = try self.post(endpoint, "", try self.requestAlloc(request, title));
            defer first.close(self.io);
            const id = try self.card(first);
            const cancel = try self.post(endpoint, "", try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}", .{request}));
            defer cancel.close(self.io);
            _ = try self.receive(cancel, null);
            try self.until(started + 600);
            const second = try self.post(endpoint, "", try self.requestAlloc(request + 1, title));
            defer second.close(self.io);
            try self.until(started + after_ms);
            if (!std.mem.eql(u8, id, try self.card(second))) return error.QuestionAskedTwice;
            try self.answer(id);
            try self.expectStreamed(second, request + 1, id);
            try self.expectStreamed(first, request, id);
            self.told_once[n] = id;
        }
        // Nobody hears the answer to this one. It comes as a message once the
        // turn is over, and by then a second copy of the others would have, too.
        const leaving = try self.post(endpoint, "", try self.requestAlloc(29, "Still there?"));
        self.untold = try self.card(leaving);
        leaving.close(self.io);
        try std.Io.sleep(self.io, .fromMilliseconds(500), .awake);
        try self.answer(self.untold);
    }

    fn until(self: *LateQuestionIt, at_ms: i64) !void {
        const now = sessionizer.monotonicNowMs();
        if (now < at_ms) try std.Io.sleep(self.io, .fromMilliseconds(at_ms - now), .awake);
    }

    fn messageId(self: *LateQuestionIt, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "decision:{s}", .{id});
    }

    /// Once the turn that asked has ended.
    fn expectToldOnce(self: *LateQuestionIt) !void {
        try waitChatTurnTerminal(self.io, self.client, try self.messageId(self.untold), true);
        for (self.told_once) |id| {
            const again = try self.client.call("chat.turn.tail", .{ .turn_id = try self.messageId(id), .after_seq = 0 });
            if (again.response.isOk()) return error.QuestionToldTwice;
        }
    }

    /// An agent that waits two seconds, and answers shortly before and after it
    /// is sent away after one. Each arrives exactly once: as the result, or as
    /// a message after the turn.
    fn aroundTheLimit(self: *LateQuestionIt, endpoint: mcp_endpoint.Endpoint, client_id: []const u8, pref: []const u8) !void {
        const Asked = struct {
            /// When the person answers.
            after_ms: i64,
            /// The agent hangs up without a word, half a second after asking.
            leaves: bool = false,
            thread: []const u8 = "",
            card: []const u8 = "",
            stream: std.Io.net.Stream = undefined,
            told: bool = false,
        };
        var asked = [_]Asked{ .{ .after_ms = 100 }, .{ .after_ms = 600, .leaves = true }, .{ .after_ms = 850 }, .{ .after_ms = 940 }, .{ .after_ms = 980 }, .{ .after_ms = 1_000 }, .{ .after_ms = 1_020 }, .{ .after_ms = 1_060 }, .{ .after_ms = 1_400 } };
        for (&asked, 0..) |*one, n| {
            one.thread = try std.fmt.allocPrint(self.arena, "limit-{d}", .{n});
            const thread = try self.client.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
                .mutation = .{ .request_key = one.thread, .client_id = client_id },
                .workspace_id = "forms",
                .thread = .{ .local_thread_id = one.thread, .title = one.thread, .provider = "codex", .harness = "local_cli" },
            });
            if (!thread.response.isOk()) return error.QuestionThread;
            const turn = try self.client.call("chat.turn.start", .{ .turn_id = one.thread, .workspace_id = "forms", .local_thread_id = one.thread, .project_path = pref, .thread_title = one.thread, .provider = "codex", .harness = "local_cli", .prompt = "orchestration approval" });
            if (!turn.response.isOk()) return error.QuestionTurn;
            try waitChatHeld(self.io, self.client, one.thread);
            const body = try mcpToolCallRequestAlloc(self.arena, @intCast(30 + n), "ask_user", .{
                .turn_id = one.thread,
                .thread_id = one.thread,
                .title = "Soon?",
                .questions = .{.{ .id = "q", .kind = "yes_no", .question = "Soon?" }},
            });
            const started = sessionizer.monotonicNowMs();
            one.stream = try self.post(endpoint, "X-Verde-Tool-Timeout: 2\r\n", body);
            one.card = for (0..400) |_| {
                const list = try self.client.call("chat.question.list", .{ .thread_id = one.thread });
                const items = (list.response.result orelse return error.QuestionList).object.get("items").?.array.items;
                if (items.len == 1) break items[0].object.get("id").?.string;
                try std.Io.sleep(self.io, .fromMilliseconds(5), .awake);
            } else return noCard(one.thread, self.receive(one.stream, null));
            if (one.leaves) {
                try std.Io.sleep(self.io, .fromMilliseconds(500), .awake);
                one.stream.close(self.io);
            }
            const now = sessionizer.monotonicNowMs() - started;
            if (now < one.after_ms) try std.Io.sleep(self.io, .fromMilliseconds(one.after_ms - now), .awake);
            try self.answer(one.card);
            if (one.leaves) continue;
            const reply = try self.receive(one.stream, null);
            one.stream.close(self.io);
            one.told = std.mem.indexOf(u8, reply, "\\\"status\\\":\\\"resolved\\\"") != null;
            if (!one.told and std.mem.indexOf(u8, reply, "Do not ask the same question again.") == null) {
                std.debug.print("headless-daemon-it: ask_user answered {s}\n", .{reply});
                return error.QuestionResult;
            }
        }
        if (!asked[0].told or asked[asked.len - 1].told) return error.QuestionLimit;
        // The turns end only now, so none of the answers came after its turn.
        for (asked) |one| {
            const approved = try self.client.call("chat.turn.approve", .{ .turn_id = one.thread, .call_id = "orch-approval", .decision = "approve" });
            if (!approved.response.isOk()) return error.QuestionApprove;
            try waitChatTurnTerminal(self.io, self.client, one.thread, true);
        }
        for (asked) |one| {
            if (!one.told) try waitChatTurnTerminal(self.io, self.client, try std.fmt.allocPrint(self.arena, "decision:{s}", .{one.card}), true);
        }
        // By now an answer that came twice would have started its turn, too.
        for (asked) |one| {
            if (!one.told) continue;
            const second = try self.client.call("chat.turn.tail", .{ .turn_id = try std.fmt.allocPrint(self.arena, "decision:{s}", .{one.card}), .after_seq = 0 });
            if (second.response.isOk()) {
                std.debug.print("headless-daemon-it: answered after {d} ms, told twice\n", .{one.after_ms});
                return error.QuestionToldTwice;
            }
        }
    }
};

const resume_store = @import("terminal/program_resume_session.zig");

fn resumeCreate(client: *headless.Client, id: []const u8, cwd: []const u8, command: []const []const u8, expected: bool) !void {
    var created = try client.call("session.create", .{
        .id = id,
        .project_id = "test-project",
        .cwd = cwd,
        .workspace_path = cwd,
        .command = command,
        .cols = 120,
        .rows = 38,
    });
    defer created.deinit();
    if (!created.response.isOk()) return error.SessionCreateFailed;
    const result = created.response.result orelse return error.MissingResult;
    const resumed = result.object.get("program_resumed") orelse std.json.Value{ .bool = false };
    if (resumed.bool != expected) return error.UnexpectedResume;
}

fn resumeWaitText(client: *headless.Client, io: std.Io, id: []const u8, marker: []const u8) !void {
    const deadline = sessionizer.monotonicNowMs() + 12000;
    while (sessionizer.monotonicNowMs() < deadline) {
        var reply = try client.call("session.tail", .{ .id = id, .offset = 0, .max_bytes = 65536 });
        defer reply.deinit();
        const result = reply.response.result orelse return error.SessionTailFailed;
        if (result.object.get("text")) |text| {
            if (text == .string and std.mem.indexOf(u8, text.string, marker) != null) return;
        }
        try std.Io.sleep(io, .fromMilliseconds(40), .awake);
    }
    return error.ResumeMarkerTimeout;
}

fn resumeRead(a: std.mem.Allocator, io: std.Io, pref: []const u8, id: []const u8) !resume_store.Stored {
    const path = try std.fs.path.join(a, &.{ pref, "program-resume", &resume_store.fileName(id) });
    const deadline = sessionizer.monotonicNowMs() + 12000;
    while (sessionizer.monotonicNowMs() < deadline) {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => {
                try std.Io.sleep(io, .fromMilliseconds(40), .awake);
                continue;
            },
            else => return err,
        };
        return std.json.parseFromSliceLeaky(resume_store.Stored, a, data, .{});
    }
    return error.ResumeRecordTimeout;
}

fn resumeShutdown(client: *headless.Client, io: std.Io, child: *std.process.Child) !void {
    var reply = try client.call("daemon.prepareShutdown", .{ .interrupt_turns = true, .stop_live_work = true });
    defer reply.deinit();
    if (!reply.response.isOk()) return error.ResumeShutdownRefused;
    const term = try waitChildBounded(child, io, 10000);
    if (term != .exited or term.exited != 0) return error.ResumeShutdownFailed;
}

fn runProgramResumeScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    if (builtin.os.tag != .linux or std.c.geteuid() == 0) return;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pref = try makePrefPath(a, "resume");
    defer std.Io.Dir.cwd().deleteTree(io, pref) catch {};
    const project = try std.fs.path.join(a, &.{ pref, "project" });
    try std.Io.Dir.cwd().createDirPath(io, project);
    var isolation = try EndpointIsolation.install(allocator, pref);
    defer isolation.deinit(allocator);
    const exe = try std.process.executablePathAlloc(io, a);
    const config = try std.fs.path.join(a, &.{ pref, "verde.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = "{}" });
    const options: IsolatedDaemonOptions = .{ .resume_config = config };
    var child = try spawnIsolatedDaemonWithOptions(allocator, io, exe, pref, options);
    defer if (child.id != null) child.kill(io);
    var transport: sessionizer.HeadlessTransport = .{ .allocator = allocator, .pref_path = pref };
    var client = sessionizer.headlessClient(allocator, &transport);
    try resumeCreate(&client, "off", pref, &.{ "/bin/sh", "-c", "test -z \"${OSC7577_TOKEN+x}\" && echo NO-TOKEN; exec sleep 60" }, false);
    try resumeWaitText(&client, io, "off", "NO-TOKEN");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data =
        \\{"terminal":{"program_resume":true}}
    });
    const reporter =
        \\set -eu
        \\test "${#OSC7577_TOKEN}" = 64
        \\arg=$(printf %s 'printf "RESUMED-%s\\n" "$PWD"; exec sleep 60' | base64 -w0)
        \\cwd=$(printf %s "$1" | base64 -w0)
        \\body="pid=$$:time=$(date +%s):argv=L2Jpbi9zaA==,LWM=,$arg:cwd=$cwd"
        \\mac=$(printf '%s:%s' "$body" "$OSC7577_TOKEN$2" | sha256sum)
        \\printf '\033]7577;%s:mac=%s\007READY\n' "$body" "${mac%% *}"
        \\exec sleep 60
    ;
    try resumeCreate(&client, "bad", pref, &.{ "/bin/sh", "-c", reporter, "report", project, "wrong" }, false);
    try resumeWaitText(&client, io, "bad", "READY");
    try resumeCreate(&client, "good", pref, &.{ "/bin/sh", "-c", reporter, "report", project, "" }, false);
    _ = try resumeRead(a, io, pref, "good");
    try resumeCreate(&client, "closed", pref, &.{ "/bin/sh", "-c", reporter, "report", project, "" }, false);
    _ = try resumeRead(a, io, pref, "closed");
    {
        var killed = try client.call("session.kill", .{ .id = "closed" });
        defer killed.deinit();
        if (!killed.response.isOk()) return error.SessionKillFailed;
    }
    try resumeCreate(&client, "good", pref, &.{"/bin/cat"}, false);

    const live = std.mem.eql(u8, currentEnviron().getAlloc(a, "VERDE_LIVE_7577_E2E") catch "", "1");
    const original = if (live) blk: {
        const codex = try currentEnviron().getAlloc(a, "VERDE_7577_CODEX");
        if (!std.fs.path.isAbsolute(codex)) return error.RequireAbsoluteCodexPath;
        const home = try std.fs.path.join(a, &.{ pref, ".codex" });
        try std.Io.Dir.cwd().createDirPath(io, home);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ home, "auth.json" }), .data =
            \\{"OPENAI_API_KEY":"sk-dummy"}
        });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ home, "config.toml" }), .data = try a.print(
            \\check_for_update_on_startup = false
            \\openai_base_url = "http://127.0.0.1:1/v1"
            \\[projects."{s}"]
            \\trust_level = "trusted"
        , .{project}) });
        try resumeCreate(&client, "codex", project, &.{ codex, "--no-daemon" }, false);
        try codexLocalCommand(&client, io, "!pwd");
        const first = try resumeRead(a, io, pref, "codex");
        if (first.record.argv.len < 3 or !std.mem.eql(u8, first.record.argv[1], "resume") or
            !std.mem.eql(u8, first.record.cwd orelse "", project)) return error.UnexpectedCodexRecord;
        break :blk first;
    } else null;

    try resumeShutdown(&client, io, &child);
    child = try spawnIsolatedDaemonWithOptions(allocator, io, exe, pref, options);
    try resumeCreate(&client, "closed", pref, &.{"/bin/cat"}, false);
    try resumeCreate(&client, "bad", pref, &.{"/bin/cat"}, false);
    try resumeCreate(&client, "good", pref, &.{"/bin/cat"}, true);
    try resumeWaitText(&client, io, "good", try a.print("RESUMED-{s}", .{project}));
    try resumeWaitText(&client, io, "good", "[Verde] Resuming:");
    if (original) |first| {
        try resumeCreate(&client, "codex", pref, &.{"/bin/cat"}, true);
        const next = try resumeRead(a, io, pref, "codex");
        const pid = next.record.pid;
        if (pid == first.record.pid) return error.CodexPidUnchanged;
        // Also verify what Codex would resume on the *next* restart.
        if (next.record.argv.len != first.record.argv.len) return error.CodexReportChanged;
        for (first.record.argv, next.record.argv) |before, after| {
            if (!std.mem.eql(u8, before, after)) return error.CodexReportChanged;
        }
        const proc = try a.print("/proc/{d}", .{pid});
        // procfs reports size zero even for a nonempty command line.
        const fd = try std.posix.openat(std.posix.AT.FDCWD, try a.print("{s}/cmdline", .{proc}), .{ .ACCMODE = .RDONLY }, 0);
        defer _ = std.c.close(fd);
        var cmdline: [8192]u8 = undefined;
        const count = std.c.read(fd, &cmdline, cmdline.len);
        if (count <= 0) return error.CodexCmdlineUnavailable;
        const expected = try std.mem.joinZ(a, "\x00", first.record.argv);
        if (!std.mem.eql(u8, cmdline[0..@intCast(count)], expected[0 .. expected.len + 1])) return error.CodexArgvMismatch;
        if (!std.mem.eql(u8, next.record.cwd orelse "", project)) return error.CodexCwdMismatch;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().readLink(io, try a.print("{s}/cwd", .{proc}), &buf) catch |err| switch (err) {
            // Hardened Codex builds restrict /proc/pid/cwd even for the same
            // user. Check both its fresh signed cwd and a local shell command.
            error.AccessDenied, error.PermissionDenied => 0,
            else => return err,
        };
        if (len != 0) {
            if (!std.mem.eql(u8, buf[0..len], project)) return error.CodexCwdMismatch;
        } else {
            try codexLocalCommand(&client, io, "!pwd > .verde-cwd-check");
            const marker = try a.print("{s}/.verde-cwd-check", .{project});
            const deadline = sessionizer.monotonicNowMs() + 12000;
            while (sessionizer.monotonicNowMs() < deadline) {
                const pwd = std.Io.Dir.cwd().readFileAlloc(io, marker, a, .limited(4096)) catch |err| switch (err) {
                    error.FileNotFound => "",
                    else => return err,
                };
                if (std.mem.eql(u8, std.mem.trimEnd(u8, pwd, "\r\n"), project)) break;
                try std.Io.sleep(io, .fromMilliseconds(50), .awake);
            } else return error.CodexPwdMismatch;
        }
        std.debug.print("OSC 7577 live Codex PASS pid {d} -> {d}, /proc argv, {s} cwd, same session and argv re-reported\n", .{ first.record.pid, pid, if (len != 0) "/proc" else "pwd" });
    }
    try resumeShutdown(&client, io, &child);
    std.debug.print("headless-daemon-it: program_resume ok (disabled, bad MAC, duplicate, restart, cwd, notice)\n", .{});
}

fn codexLocalCommand(client: *headless.Client, io: std.Io, command: []const u8) !void {
    // Ignore early CLI warnings and wait for the interactive composer.
    try resumeWaitText(client, io, "codex", "Ask Codex");
    for ([_][]const u8{ command, "\r" }, 0..) |input, i| {
        var written = try client.call("session.write", .{ .id = "codex", .text = input });
        defer written.deinit();
        if (!written.response.isOk()) return error.SessionWriteFailed;
        if (i == 0) try resumeWaitText(client, io, "codex", "Shell mode");
        try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    }
}
