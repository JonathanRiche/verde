//! Provider sign-in / install from the "Connect an AI provider" dialog.
//!
//! The dialog runs the provider's own command in a setup terminal it owns and
//! draws inline, so it works before any workspace exists (workspace terminal
//! panes need a project). Rows report progress in place, the dialog rechecks
//! readiness on a timer while open, and every row offers its command to copy.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const platform_paths = @import("platform_paths");
const app_config = @import("../app/config.zig");
const keybinds = @import("../app/keybinds.zig");
const engine_mod = @import("../app/provider_setup_engine.zig");
const provider_recipes = @import("../app/provider_recipes.zig");
const palette = @import("palette");
const platform_runtime = @import("platform_runtime");
const terminal = @import("../terminal/terminal.zig");
const provider_models = @import("provider_models.zig");
const provider_controller = @import("provider_controller.zig");
const remote_terminal = @import("remote_setup_terminal.zig");
const auth_probe = @import("remote_auth_probe.zig");
pub const remote_github = @import("remote_github.zig");
const runtime_manager = @import("../runtime/manager.zig");
const runtime_connections_controller = @import("runtime_connections_controller.zig");
const utils = @import("../utils.zig");

const log = std.log.scoped(.provider_setup);
const Provider = provider_models.Provider;
const ProviderReadiness = provider_controller.ProviderReadiness;
const ProviderReadinessSnapshot = provider_controller.ProviderReadinessSnapshot;

/// Session id namespace for the setup terminal, far above per-workspace
/// terminal dock ids so daemon sessions never collide with a real dock. The
/// terminal panel also uses it to route pointer input to this dock.
pub const SETUP_DOCK_ID: u32 = 0x7fff_0001;
/// While the dialog is open, readiness re-runs at this cadence so a login
/// finished anywhere (our terminal or the user's own) flips the row to Ready.
pub const RECHECK_INTERVAL_MS: i64 = 6_000;
/// How long a row says "Copied"; matches code-block copy in threads.
pub const COPIED_FEEDBACK_MS: i64 = 1_200;
/// "Check again" reads "Checking..." at least this long, even when the check
/// itself finishes in a few milliseconds (nothing installed).
pub const MIN_CHECKING_VISIBLE_MS: i64 = 600;
/// Grid the setup terminal keeps visible (font shrinks to fit, never above
/// the user's terminal font size): room for a CLI's QR code plus the URL
/// and code lines below it.
pub const SETUP_TERMINAL_MIN_COLS: u16 = 110;
pub const SETUP_TERMINAL_MIN_ROWS: u16 = 48;
/// Retry delays for a remote `providers.status` that could not start: the
/// runtime's general RPC slot was busy, or the runtime was unreachable.
const REMOTE_STATUS_BUSY_RETRY_MS: i64 = 250;
const REMOTE_STATUS_FAILURE_RETRY_MS: i64 = 2_000;
/// Setup commands run here rather than in $HOME, so a CLI that asks to trust
/// its working folder (Pi) asks about an empty Verde folder, not the whole
/// home directory. Installers and logins write to $HOME paths, not the cwd.
pub const SETUP_DIR_NAME = "provider-setup";

/// Where "Get Node.js" points; the LTS installers and package-manager notes.
pub const NODE_DOWNLOAD_URL = "https://nodejs.org/en/download";
/// Plain-language status for a provider that still needs setup before it can run.
pub const NEEDS_NODE_STATUS = "Not set up";
pub const NEEDS_NODE_GUIDANCE = "Needs setup before it can run. Choose Set up to finish.";

pub const Status = enum { idle, running, succeeded, failed };

/// What the setup terminal runs. Update only comes from Settings.
pub const Mode = enum { install, sign_in, update };

/// Per-provider progress line shown in its dialog row.
pub const RowNote = enum {
    none,
    /// The command exited 0; waiting for a readiness check that started
    /// after it (`Setup.awaited_generation`).
    install_finished,
    sign_in_finished,
    failed,
    copied,
    // Resolved from the post-command readiness check.
    installed_sign_in_next,
    still_signed_out,
    not_on_path,
    /// Present, but a runtime it needs (Node.js for Claude) is not.
    needs_node,
    unverified,
    /// A remote sign-in exited 0 on a runtime that cannot verify accounts
    /// (`authentication: "unknown"`); Verde trusts it for this app session.
    signed_in_unverified,

    pub fn awaitingCheck(self: RowNote) bool {
        return self == .install_finished or self == .sign_in_finished;
    }
};

/// Runtime tools set up from Settings > Machines with the same dialog and
/// terminal as providers (see `remote_github.zig`); never a dialog row.
pub const Tool = enum {
    github,

    pub fn displayName(self: Tool) []const u8 {
        return switch (self) {
            .github => "GitHub",
        };
    }

    /// What the install puts on the runtime.
    pub fn installedName(self: Tool) []const u8 {
        return switch (self) {
            .github => "GitHub CLI",
        };
    }
};

pub const EnginePhase = engine_mod.Phase;
pub const EngineFailure = engine_mod.Failure;
pub const EngineChoice = engine_mod.Choice;
pub const EngineCodePrompt = engine_mod.CodePrompt;
pub const EngineSnapshot = engine_mod.Snapshot;

/// Interface to the setup engine (real `provider_setup_engine.Engine` in
/// production, or a deterministic fake engine in unit tests).
pub const EngineVTable = struct {
    start: *const fn (ctx: *anyopaque, provider: Provider) void,
    snapshot: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror!EngineSnapshot,
    choose: *const fn (ctx: *anyopaque, id: []const u8) void,
    submit_code: *const fn (ctx: *anyopaque, code: []const u8) void,
    reopen_page: *const fn (ctx: *anyopaque) void,
    cancel: *const fn (ctx: *anyopaque) void,
    details: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8,
    deinit: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void = null,
};

pub const EngineHandle = struct {
    ctx: *anyopaque,
    vtable: *const EngineVTable,

    pub fn start(self: EngineHandle, provider: Provider) void {
        self.vtable.start(self.ctx, provider);
    }

    pub fn snapshot(self: EngineHandle, arena: std.mem.Allocator) !EngineSnapshot {
        return self.vtable.snapshot(self.ctx, arena);
    }

    pub fn choose(self: EngineHandle, id: []const u8) void {
        self.vtable.choose(self.ctx, id);
    }

    pub fn submitCode(self: EngineHandle, code: []const u8) void {
        self.vtable.submit_code(self.ctx, code);
    }

    pub fn reopenPage(self: EngineHandle) void {
        self.vtable.reopen_page(self.ctx);
    }

    pub fn cancel(self: EngineHandle) void {
        self.vtable.cancel(self.ctx);
    }

    pub fn details(self: EngineHandle, arena: std.mem.Allocator) ![]const u8 {
        return self.vtable.details(self.ctx, arena);
    }

    pub fn deinit(self: EngineHandle, allocator: std.mem.Allocator) void {
        if (self.vtable.deinit) |destroy| destroy(self.ctx, allocator);
    }
};

const real_engine_vtable: EngineVTable = .{
    .start = struct {
        fn call(ctx: *anyopaque, provider: Provider) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.start(provider);
        }
    }.call,
    .snapshot = struct {
        fn call(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!EngineSnapshot {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            return eng.snapshot(arena);
        }
    }.call,
    .choose = struct {
        fn call(ctx: *anyopaque, id: []const u8) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.choose(id);
        }
    }.call,
    .submit_code = struct {
        fn call(ctx: *anyopaque, code: []const u8) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.submitCode(code);
        }
    }.call,
    .reopen_page = struct {
        fn call(ctx: *anyopaque) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.reopenPage();
        }
    }.call,
    .cancel = struct {
        fn call(ctx: *anyopaque) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.cancel();
        }
    }.call,
    .details = struct {
        fn call(ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8 {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            return eng.details(arena);
        }
    }.call,
    .deinit = struct {
        fn call(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const eng: *engine_mod.Engine = @ptrCast(@alignCast(ctx));
            eng.deinit();
            allocator.destroy(eng);
        }
    }.call,
};

fn createRealEngineHandle(allocator: std.mem.Allocator) !EngineHandle {
    const eng = try allocator.create(engine_mod.Engine);
    eng.* = engine_mod.Engine.init(allocator);
    return .{ .ctx = eng, .vtable = &real_engine_vtable };
}

/// Dialog names, shared by Settings, notices, and the welcome screen.
pub fn displayName(provider: Provider) []const u8 {
    return switch (provider) {
        .codex => "Codex",
        .opencode => "OpenCode",
        .claude => "Claude Code",
        .cursor => "Cursor",
        .pi => "Pi",
        .fx => "FX",
        .antigravity => "Antigravity",
        .grok => "Grok",
        .muse => "Muse",
        .custom_acp => "Custom ACP agents",
    };
}

/// Provider name shown wherever people choose, install, or sign in to a
/// provider (setup dialog, welcome screen, and Settings > Providers).
/// Titles, chat lists, model names, and message authors keep `displayName`.
pub fn setupListName(provider: Provider) []const u8 {
    return switch (provider) {
        .codex => "Codex (ChatGPT)",
        .antigravity => "Antigravity (Gemini)",
        else => displayName(provider),
    };
}

/// Whether the setup engine supports installing/setting up `provider` on the
/// current OS/architecture. Driven purely by the recipe table.
pub fn isSupportedOnCurrentSystem(provider: Provider) bool {
    const platform = provider_recipes.Platform.current() orelse return false;
    return provider_recipes.lookup(provider, platform).isSupported();
}

/// Whether an engine phase has settled (no active download or sign-in running).
pub fn isTerminalPhase(phase: EnginePhase) bool {
    return switch (phase) {
        .ready, .failed, .cancelled => true,
        else => false,
    };
}

/// Whether the current engine snapshot offers a "Try again" button.
pub fn canRetryEngine(snap: EngineSnapshot) bool {
    return switch (snap.phase) {
        .cancelled => true,
        .failed => snap.failure != .unsupported,
        else => false,
    };
}

/// Normalized progress fraction `[0, 1]` for the single progress bar.
pub fn progressFraction(snap: EngineSnapshot) f32 {
    return switch (snap.phase) {
        .preparing => 0.10,
        .downloading => blk: {
            if (snap.bytes_total) |total| {
                if (total > 0) {
                    const ratio: f32 = @as(f32, @floatFromInt(@min(snap.bytes_done, total))) / @as(f32, @floatFromInt(total));
                    break :blk 0.15 + 0.50 * ratio;
                }
            }
            break :blk 0.35;
        },
        .verifying => 0.70,
        .installing => 0.80,
        .choosing => 0.82,
        .opening_sign_in => 0.86,
        .waiting_for_sign_in => 0.90,
        .checking => 0.95,
        .ready => 1.0,
        .failed, .cancelled => 0.0,
    };
}

/// One plain sentence for each failure reason. No jargon ("CLI", "PATH",
/// "runtime", "MCP", "gateway", "host").
pub fn failureMessage(failure: ?EngineFailure) []const u8 {
    return switch (failure orelse .install_failed) {
        .offline => "No internet connection. Check your connection and try again.",
        .interrupted => "The download was interrupted before it finished. Try again.",
        .disk_full => "Not enough free disk space to finish setting up.",
        .checksum_mismatch => "The downloaded file did not pass verification and was removed.",
        .install_failed => "Installation did not finish. Open Details to see what happened.",
        .unsupported => "Not available on this system yet.",
        .sign_in_cancelled => "Sign-in was cancelled.",
        .sign_in_timed_out => "Sign-in timed out before it finished.",
        .sign_in_failed => "Sign-in did not finish. Open Details to see what happened.",
    };
}

/// One plain status line for the active setup screen.
pub fn phaseMessage(name: []const u8, snap: EngineSnapshot, buf: []u8) []const u8 {
    return switch (snap.phase) {
        .preparing => "Getting ready\u{2026}",
        .downloading => blk: {
            if (snap.bytes_total) |total| {
                if (total > 0) {
                    const done_clamped = @min(snap.bytes_done, total);
                    const pct: u64 = @min((done_clamped * 100) / total, 100);
                    var done_buf: [32]u8 = undefined;
                    var total_buf: [32]u8 = undefined;
                    const done_str = formatBytes(&done_buf, done_clamped);
                    const total_str = formatBytes(&total_buf, total);
                    break :blk std.fmt.bufPrint(buf, "Downloading {s}\u{2026} {s} of {s} ({d}%)", .{ name, done_str, total_str, pct }) catch "Downloading\u{2026}";
                }
            }
            if (snap.bytes_done > 0) {
                var done_buf: [32]u8 = undefined;
                const done_str = formatBytes(&done_buf, snap.bytes_done);
                break :blk std.fmt.bufPrint(buf, "Downloading {s}\u{2026} {s}", .{ name, done_str }) catch "Downloading\u{2026}";
            }
            break :blk std.fmt.bufPrint(buf, "Downloading {s}\u{2026}", .{name}) catch "Downloading\u{2026}";
        },
        .verifying => "Checking the download\u{2026}",
        .installing => std.fmt.bufPrint(buf, "Installing {s}\u{2026}", .{name}) catch "Installing\u{2026}",
        .choosing => "Choose how you want to sign in.",
        .opening_sign_in => "Opening the sign-in page\u{2026}",
        .waiting_for_sign_in => "Sign in on the page we just opened.",
        .checking => "Finishing up\u{2026}",
        .ready => std.fmt.bufPrint(buf, "{s} is ready.", .{name}) catch "Ready.",
        .cancelled => "Setup was cancelled.",
        .failed => failureMessage(snap.failure),
    };
}

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024) {
        const tenths = (bytes * 10) / (1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "MB";
    }
    if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d} KB", .{bytes / 1024}) catch "KB";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "B";
}

pub const Setup = struct {
    /// Heap-owned so its address is stable for the terminal session.
    dock: ?*terminal.Dock = null,
    provider: Provider = .codex,
    mode: Mode = .sign_in,
    status: Status = .idle,
    /// Readiness generation whose completion resolves "Checking your
    /// account…" notes; 0 when none is awaited.
    awaited_generation: u32 = 0,
    /// Setup terminals whose command was still running when closed; kept
    /// until their session ends so the process is never orphaned mid-teardown.
    closing: std.ArrayList(*terminal.Dock) = .empty,
    notes: [@typeInfo(Provider).@"enum".field_names.len]RowNote = @splat(.none),
    /// When the current "Copied" note clears; 0 when none is showing.
    copied_until_ms: i64 = 0,
    last_recheck_ms: i64 = 0,
    /// "Check again" keeps reading "Checking..." until this time; 0 when idle.
    checking_until_ms: i64 = 0,
    /// Remote runtime profile the rows, commands, and terminal target; null
    /// is this computer. Re-resolved each poll while no command is open.
    target_profile_id: ?[]u8 = null,
    /// Bumped on every target change so stale remote status is discarded.
    target_generation: u32 = 0,
    pin: Pin = .auto,
    /// The runtime Settings > Machines opened the dialog for (`.runtime`).
    pinned_profile_id: ?[]u8 = null,
    /// Carries `dock`'s command when it runs on `target_profile_id`.
    remote: ?*remote_terminal.Pump = null,
    /// Stopped remote commands still delivering their `session.kill`.
    remote_closing: std.ArrayList(*remote_terminal.Pump) = .empty,
    remote_readiness: RemoteReadiness = .{},
    /// Remote sign-ins that exited 0 this app session, per runtime profile.
    /// Shown as signed in where the runtime cannot verify accounts.
    remote_sign_ins: std.ArrayList(RemoteSignIn) = .empty,
    /// Account status probes per runtime profile and provider (see
    /// `remote_auth_probe.zig`); at most one runs at a time.
    auth_probes: std.ArrayList(auth_probe.Entry) = .empty,
    active_probe: ?ActiveProbe = null,
    /// The running command was launched from Settings > Machines, so a
    /// successful finish returns there.
    origin_settings: bool = false,
    /// When a successful remote sign-in returns to where it started; 0 when
    /// none is pending.
    complete_at_ms: i64 = 0,
    /// The open command sets up this tool rather than `provider`.
    tool: ?Tool = null,
    /// `notes` counterpart for the open tool command.
    tool_note: RowNote = .none,
    /// GitHub CLI status probes per runtime profile.
    github_probes: std.ArrayList(remote_github.Entry) = .empty,
    /// "Install & sign in": start the sign-in once the install exits 0.
    chain_sign_in: bool = false,
    /// Output of a running GitHub sign-in, read only for its one-time code;
    /// wiped when the command closes, never logged.
    sign_in_output: std.ArrayList(u8) = .empty,
    device_code_buf: [remote_github.MAX_DEVICE_CODE_LEN]u8 = undefined,
    device_code_len: usize = 0,
    /// The one Enter that lets a waiting gh go on to poll was sent.
    enter_sent: bool = false,
    /// Unified setup engine handle (real engine in production, fake in tests).
    engine: ?EngineHandle = null,
    /// True while the unified engine-driven setup view is showing.
    engine_active: bool = false,
    /// Provider currently being set up by the engine.
    engine_provider: Provider = .codex,
    /// Arena holding the latest polled engine snapshot and details copy.
    engine_arena: ?std.heap.ArenaAllocator = null,
    engine_snapshot: EngineSnapshot = .{ .provider = .codex, .phase = .preparing },
    engine_details: []const u8 = "",
    /// Whether the user expanded the "Details" output panel.
    details_open: bool = false,
    /// When the "Copied" feedback on a short sign-in code clears; 0 when idle.
    user_code_copied_until_ms: i64 = 0,
    /// Ensures `.ready` triggers completion handling exactly once per run.
    ready_handled: bool = false,
    /// Whether the "More" providers section is expanded in the list view.
    more_expanded: bool = false,
    /// Test-only home directory override for first-workspace creation (never
    /// touches the real `$HOME` during tests).
    first_chat_home_override: ?[]const u8 = null,
    /// Test-only guard preventing unit tests from spawning real provider
    /// readiness or model-discovery workers.
    skip_background_probes_for_test: bool = false,
    /// Set when onboarding creates the first chat for a provider so the first
    /// live model catalog response can swap in a model that works for this
    /// account if the built-in default isn't listed.
    first_chat_pending_model_provider: ?Provider = null,

    pub fn visible(self: *const Setup) bool {
        return self.engine_active or self.dock != null;
    }

    pub fn setEngineForTesting(self: *Setup, allocator: std.mem.Allocator, handle: EngineHandle) void {
        if (self.engine) |existing| existing.deinit(allocator);
        self.engine = handle;
    }

    fn clearEngineArena(self: *Setup) void {
        if (self.engine_snapshot.user_code) |code| {
            // Best-effort zero of arena-owned copy before reset.
            std.crypto.secureZero(u8, @constCast(code));
            self.engine_snapshot.user_code = null;
        }
        self.engine_snapshot.choices = &.{};
        self.engine_details = "";
        if (self.engine_arena) |*arena| {
            _ = arena.reset(.retain_capacity);
        }
    }

    pub fn note(self: *const Setup, provider: Provider) RowNote {
        return self.notes[@backingInt(provider)];
    }

    /// The open command's note: its tool's, else its provider row's.
    pub fn currentNote(self: *const Setup) RowNote {
        return if (self.tool != null) self.tool_note else self.note(self.provider);
    }

    fn setCurrentNote(self: *Setup, value: RowNote) void {
        if (self.tool != null) self.tool_note = value else self.notes[@backingInt(self.provider)] = value;
    }

    /// Name the setup view uses for the open command's subject.
    pub fn subjectName(self: *const Setup) []const u8 {
        return if (self.tool) |tool| tool.displayName() else displayName(self.provider);
    }

    /// The running GitHub sign-in's one-time code, once it has been printed.
    pub fn deviceCode(self: *const Setup) ?[]const u8 {
        if (self.device_code_len == 0) return null;
        return self.device_code_buf[0..self.device_code_len];
    }

    fn wipeSignInOutput(self: *Setup, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.sign_in_output.items);
        self.sign_in_output.clearAndFree(allocator);
        std.crypto.secureZero(u8, &self.device_code_buf);
        self.device_code_len = 0;
        self.enter_sent = false;
    }

    pub fn deinit(self: *Setup, allocator: std.mem.Allocator) void {
        if (self.dock) |dock| destroyDock(allocator, dock);
        self.dock = null;
        for (self.closing.items) |dock| destroyDock(allocator, dock);
        self.closing.deinit(allocator);
        // Shutdown: the runtime service may already be gone, so in-flight
        // terminal tickets are left to the runtime manager's own teardown.
        var no_lane: NoLane = .{};
        if (self.remote) |pump| pump.destroy(allocator, &no_lane);
        self.remote = null;
        for (self.remote_closing.items) |pump| pump.destroy(allocator, &no_lane);
        self.remote_closing.deinit(allocator);
        if (self.target_profile_id) |value| allocator.free(value);
        self.target_profile_id = null;
        if (self.pinned_profile_id) |value| allocator.free(value);
        self.pinned_profile_id = null;
        for (self.remote_sign_ins.items) |entry| allocator.free(entry.profile_id);
        self.remote_sign_ins.deinit(allocator);
        if (self.active_probe) |*probe| {
            std.crypto.secureZero(u8, probe.output.items);
            probe.output.deinit(allocator);
            probe.pump.capture = null;
            probe.pump.destroy(allocator, &no_lane);
        }
        self.active_probe = null;
        for (self.auth_probes.items) |entry| allocator.free(entry.profile_id);
        self.auth_probes.deinit(allocator);
        for (self.github_probes.items) |entry| allocator.free(entry.profile_id);
        self.github_probes.deinit(allocator);
        self.wipeSignInOutput(allocator);
        if (self.engine) |handle| handle.deinit(allocator);
        self.engine = null;
        self.clearEngineArena();
        if (self.engine_arena) |*arena| arena.deinit();
        self.engine_arena = null;
    }
};

fn destroyDock(allocator: std.mem.Allocator, dock: *terminal.Dock) void {
    dock.deinit(allocator);
    allocator.destroy(dock);
}

/// The command a row offers: install when the CLI is missing, else sign in.
/// Null when this OS has no installer for the provider.
pub fn command(provider: Provider, missing: bool) ?[]const u8 {
    const protocol = protocolProvider(provider);
    if (!missing) return headless.provider_install.loginShell(protocol);
    if (builtin.os.tag == .windows) return headless.provider_install.installShellWindows(protocol);
    return headless.provider_install.installShell(protocol);
}

fn protocolProvider(provider: Provider) headless.provider_types.Provider {
    return switch (provider) {
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .opencode => .opencode,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

/// Starts setting up `provider`. Local providers run through the unified
/// setup engine; remote targets keep using the remote setup terminal.
pub fn start(self: anytype, provider: Provider) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.target_profile_id == null) {
        startEngine(self, provider);
        return;
    }
    const missing = readinessSnapshot(self).forProvider(provider) == .missing;
    const shell = commandFor(self, provider, missing) orelse {
        self.setSidebarNotice("Not available on this system yet.");
        self.markDirty();
        return;
    };
    startCommand(self, provider, if (missing) .install else .sign_in, shell);
}

/// Starts the unified engine-driven setup flow for `provider` on this computer.
pub fn startEngine(self: anytype, provider: Provider) void {
    const setup = &self.settings_controller.provider_setup;
    closeDockOnly(self);
    if (setup.engine == null) {
        setup.engine = createRealEngineHandle(self.allocator) catch {
            self.setSidebarNotice("Could not start setup.");
            self.markDirty();
            return;
        };
    }
    if (setup.engine_arena == null) {
        setup.engine_arena = std.heap.ArenaAllocator.init(self.allocator);
    }
    setup.clearEngineArena();
    setup.engine_active = true;
    setup.engine_provider = provider;
    setup.provider = provider;
    setup.tool = null;
    setup.details_open = false;
    setup.user_code_copied_until_ms = 0;
    setup.ready_handled = false;
    setup.engine_snapshot = .{ .provider = provider, .phase = .preparing };
    setup.engine.?.start(provider);
    _ = refreshEngineSnapshot(setup);
    self.palette_modal_text_focus = .none;
    self.markDirty();
}

/// Re-runs setup for the current engine provider (after a failure or cancel).
pub fn retryEngine(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    const origin = setup.origin_settings;
    startEngine(self, setup.engine_provider);
    setup.origin_settings = origin;
}

/// Selects one of the account/login choices offered during `.choosing`.
pub fn chooseEngineOption(self: anytype, id: []const u8) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    const handle = setup.engine orelse return;
    handle.choose(id);
    _ = refreshEngineSnapshot(setup);
    self.markDirty();
}

/// Hands a user-pasted code to the active sign-in flow. Never logged.
pub fn submitEngineCode(self: anytype, code: []const u8) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    const trimmed = std.mem.trim(u8, code, &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    const handle = setup.engine orelse return;
    handle.submitCode(trimmed);
    _ = refreshEngineSnapshot(setup);
    self.markDirty();
}

/// Re-opens the active sign-in page in the default browser.
pub fn reopenEnginePage(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    const handle = setup.engine orelse return;
    handle.reopenPage();
}

/// Copies the active short user code to the clipboard without logging it.
pub fn copyEngineUserCode(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    const code = setup.engine_snapshot.user_code orelse return;
    if (self.setClipboardText(code)) {
        setup.user_code_copied_until_ms = platform_runtime.unixTimestampMs() + COPIED_FEEDBACK_MS;
    }
    self.markDirty();
}

/// Toggles the technical "Details" output view.
pub fn toggleDetails(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    setup.details_open = !setup.details_open;
    _ = refreshEngineSnapshot(setup);
    self.markDirty();
}

/// Cancels an in-progress engine setup, leaving the screen in the cancelled
/// state so the user can choose "Try again" or "Back".
pub fn cancelEngine(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    if (setup.engine) |handle| handle.cancel();
    _ = refreshEngineSnapshot(setup);
    self.markDirty();
}

/// Closes the engine setup screen and returns to the provider list (or
/// Settings > Providers if launched from there).
pub fn exitEngineView(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.engine_active) return;
    if (!isTerminalPhase(setup.engine_snapshot.phase)) {
        if (setup.engine) |handle| handle.cancel();
    }
    const origin_settings = setup.origin_settings;
    setup.engine_active = false;
    setup.details_open = false;
    setup.ready_handled = false;
    setup.origin_settings = false;
    setup.user_code_copied_until_ms = 0;
    setup.clearEngineArena();
    if (origin_settings) {
        self.dismissProviderOnboarding();
        self.openSettingsToCategory(.providers);
    }
    self.markDirty();
}

fn refreshEngineSnapshot(setup: *Setup) bool {
    const handle = setup.engine orelse return false;
    if (setup.engine_arena == null) return false;
    const prev_phase = setup.engine_snapshot.phase;
    const prev_failure = setup.engine_snapshot.failure;
    const prev_done = setup.engine_snapshot.bytes_done;
    const prev_total = setup.engine_snapshot.bytes_total;
    const prev_choices = setup.engine_snapshot.choices.len;
    const prev_reopen = setup.engine_snapshot.can_reopen_page;
    const prev_code_prompt = setup.engine_snapshot.code_prompt;
    const prev_expects_pasted_code = setup.engine_snapshot.expects_pasted_code;
    const prev_has_user_code = setup.engine_snapshot.user_code != null;
    const prev_details_len = setup.engine_details.len;

    setup.clearEngineArena();
    const arena = setup.engine_arena.?.allocator();
    const snap = handle.snapshot(arena) catch return false;
    setup.engine_snapshot = snap;
    if (setup.details_open) {
        setup.engine_details = handle.details(arena) catch "";
    }

    return snap.phase != prev_phase or
        snap.failure != prev_failure or
        snap.bytes_done != prev_done or
        snap.bytes_total != prev_total or
        snap.choices.len != prev_choices or
        snap.can_reopen_page != prev_reopen or
        snap.code_prompt != prev_code_prompt or
        snap.expects_pasted_code != prev_expects_pasted_code or
        (snap.user_code != null) != prev_has_user_code or
        setup.engine_details.len != prev_details_len;
}

pub const FIRST_WORKSPACE_NAME = "Verde";

/// Creates or reuses the first workspace folder inside `home_dir`.
///
/// Reuses an existing `Verde` folder (matched case-insensitively so macOS
/// `verde` and `Verde` are treated as the same folder) only if it is an empty
/// real directory (not a file, symlink, or non-empty directory) and not already
/// open. Otherwise creates the next free `Verde-2`, `Verde-3`, ... folder.
pub fn ensureFirstWorkspaceDirAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    existing_project_paths: []const []const u8,
) ![]u8 {
    const clean_home = trimTrailingSeparators(home_dir);
    if (clean_home.len == 0) return error.FileNotFound;
    var home = try std.Io.Dir.openDirAbsolute(io, clean_home, .{ .iterate = true });
    defer home.close(io);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var existing_names: std.ArrayList([]const u8) = .empty;
    var it = home.iterate();
    while (try it.next(io)) |entry| {
        try existing_names.append(arena, try arena.dupe(u8, entry.name));
    }

    // Suffix 1: "Verde" — reuse ONLY when a single case-insensitive match is an
    // empty real directory (never a file, symlink, or non-empty folder).
    var base_matches: std.ArrayList([]const u8) = .empty;
    for (existing_names.items) |name| {
        if (std.ascii.eqlIgnoreCase(name, FIRST_WORKSPACE_NAME)) {
            try base_matches.append(arena, name);
        }
    }
    if (base_matches.items.len == 0) {
        const candidate_path = try std.fs.path.join(arena, &.{ clean_home, FIRST_WORKSPACE_NAME });
        if (!pathTakenByProject(existing_project_paths, candidate_path)) {
            if (home.createDir(io, FIRST_WORKSPACE_NAME, .default_dir)) |_| {
                return try realPathChildDupeAlloc(allocator, io, home, FIRST_WORKSPACE_NAME);
            } else |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            }
        }
    } else if (base_matches.items.len == 1) {
        const matched = base_matches.items[0];
        if (isEmptyRealDir(io, home, matched)) {
            const resolved = try realPathChildDupeAlloc(allocator, io, home, matched);
            errdefer allocator.free(resolved);
            if (!pathTakenByProject(existing_project_paths, resolved)) return resolved;
            allocator.free(resolved);
        }
    }

    // Suffix 2..99: pick the first free "Verde-N" (case-insensitive check).
    var suffix: usize = 2;
    while (suffix < 100) : (suffix += 1) {
        var name_buf: [32]u8 = undefined;
        const candidate_name = std.fmt.bufPrint(&name_buf, "{s}-{d}", .{ FIRST_WORKSPACE_NAME, suffix }) catch continue;
        const name_exists = for (existing_names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, candidate_name)) break true;
        } else false;
        if (name_exists) continue;

        const candidate_path = try std.fs.path.join(arena, &.{ clean_home, candidate_name });
        if (pathTakenByProject(existing_project_paths, candidate_path)) continue;

        home.createDir(io, candidate_name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return try realPathChildDupeAlloc(allocator, io, home, candidate_name);
    }
    return error.PathAlreadyExists;
}

fn realPathChildDupeAlloc(allocator: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try parent.realPathFile(io, name, &buf);
    return try allocator.dupe(u8, buf[0..len]);
}

fn trimTrailingSeparators(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    return if (trimmed.len == 0) path[0..1] else trimmed;
}

fn pathTakenByProject(existing_project_paths: []const []const u8, candidate: []const u8) bool {
    const clean_candidate = trimTrailingSeparators(candidate);
    for (existing_project_paths) |existing| {
        const clean_existing = trimTrailingSeparators(existing);
        if (std.ascii.eqlIgnoreCase(clean_existing, clean_candidate)) return true;
    }
    return false;
}

fn isEmptyRealDir(io: std.Io, parent: std.Io.Dir, name: []const u8) bool {
    var sub = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return false;
    defer sub.close(io);
    var sub_it = sub.iterate();
    const first = sub_it.next(io) catch return false;
    return first == null;
}

fn setReadyNotice(self: anytype, provider: Provider) void {
    var notice_buf: [96]u8 = undefined;
    const notice = std.fmt.bufPrint(&notice_buf, "{s} is ready.", .{displayName(provider)}) catch "Ready.";
    self.setSidebarNotice(notice);
}

fn configureFirstChatThread(self: anytype, thread: anytype, provider: Provider) void {
    if (thread.model_ref) |previous| self.allocator.free(previous);
    if (thread.provider_thread_id) |previous| self.allocator.free(previous);
    if (thread.opencode_reasoning_variant) |previous| self.allocator.free(previous);
    thread.provider = provider;
    thread.provider_thread_id = null;
    thread.model_ref = self.allocator.dupeSentinel(u8, self.cachedDefaultModelRefForProvider(provider), 0) catch null;
    thread.reasoning_effort = null;
    thread.opencode_reasoning_variant = null;
    thread.fast_mode = .off;
    self.settings_controller.provider_setup.first_chat_pending_model_provider = provider;
    if (@hasField(@TypeOf(self.*), "app_config")) {
        const ChatProvider = @TypeOf(self.app_config.new_chat_provider);
        self.app_config.last_chat_provider = std.meta.stringToEnum(ChatProvider, @tagName(provider));
    }
    if (@hasField(@TypeOf(self.*), "composer_controller")) {
        self.composer_controller.model_picker.invalidateItems();
    }
    if (self.settings_controller.provider_setup.skip_background_probes_for_test) return;
    switch (provider) {
        .claude => self.startClaudeModelOptionsRefresh(),
        .codex => self.startCodexModelOptionsRefresh(),
        .cursor => self.startCursorModelOptionsRefresh(),
        .opencode => self.startOpencodeModelOptionsRefresh(),
        .pi => self.startPiModelOptionsRefresh(),
        .fx => self.startFxModelOptionsRefresh(),
        .antigravity => self.startAntigravityModelOptionsRefresh(),
        .grok => self.startGrokModelOptionsRefresh(),
        .muse => self.startMuseModelOptionsRefresh(),
        .custom_acp => {},
    }
}

fn openFirstWorkspaceAfterSetup(self: anytype, provider: Provider) void {
    const setup = &self.settings_controller.provider_setup;
    const owned_home: ?[]u8 = if (setup.first_chat_home_override == null)
        platform_paths.userHome(self.allocator) catch null
    else
        null;
    defer if (owned_home) |path| self.allocator.free(path);

    const home_dir = setup.first_chat_home_override orelse owned_home orelse {
        self.setSidebarNotice("Could not create a Verde folder in your home folder. Choose a folder to start chatting.");
        self.markDirty();
        return;
    };

    var threaded: std.Io.Threaded = .init(self.allocator, .{});
    defer threaded.deinit();
    const folder_path = ensureFirstWorkspaceDirAlloc(self.allocator, threaded.io(), home_dir, &.{}) catch |err| {
        log.warn("failed to create first workspace folder: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not create a Verde folder in your home folder. Choose a folder to start chatting.");
        self.markDirty();
        return;
    };
    defer self.allocator.free(folder_path);

    const created = self.createProjectFromPath(folder_path) catch |err| {
        log.warn("failed to open first workspace: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not open your Verde folder. Choose a folder to start chatting.");
        self.markDirty();
        return;
    };
    if (created.index < self.project_controller.projects.items.len) {
        const project = &self.project_controller.projects.items[created.index];
        if (project.threads.items.len > 0) {
            configureFirstChatThread(self, &project.threads.items[0], provider);
        }
    }
    self.requestComposerFocus();
    setReadyNotice(self, provider);
    self.markDirty();
}

fn pollEngine(self: anytype, now_ms: i64) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.user_code_copied_until_ms != 0 and now_ms >= setup.user_code_copied_until_ms) {
        setup.user_code_copied_until_ms = 0;
        self.markDirty();
    }
    if (!setup.engine_active) return;
    if (refreshEngineSnapshot(setup)) self.markDirty();

    if (setup.engine_snapshot.phase == .ready and !setup.ready_handled) {
        setup.ready_handled = true;
        const provider = setup.engine_provider;
        const origin_settings = setup.origin_settings;
        setup.engine_active = false;
        setup.details_open = false;
        setup.origin_settings = false;
        setup.user_code_copied_until_ms = 0;
        setup.clearEngineArena();

        if (@hasField(@TypeOf(self.*), "provider_controller")) {
            self.provider_controller.readiness.mutex.lock();
            self.provider_controller.readiness.snapshot.setForProvider(provider, .ready);
            self.provider_controller.readiness.mutex.unlock();
            if (provider == .opencode) {
                self.provider_controller.refreshOpencodeFreeModel(self.allocator);
            }
        }
        if (!setup.skip_background_probes_for_test) {
            _ = self.requestFreshProviderReadinessCheck();
        }
        self.dismissProviderOnboarding();
        if (origin_settings) {
            self.openSettingsToCategory(.providers);
            setReadyNotice(self, provider);
            self.markDirty();
            return;
        }
        if (@hasField(@TypeOf(self.*), "project_controller") and self.project_controller.projects.items.len == 0) {
            openFirstWorkspaceAfterSetup(self, provider);
            return;
        }
        setReadyNotice(self, provider);
        self.markDirty();
    }
}

/// Runs `shell` for `provider` in the dialog's setup terminal. Settings uses
/// this directly for updates, whose command comes from the package manager.
pub fn startCommand(self: anytype, provider: Provider, mode: Mode, shell: []const u8) void {
    const setup = &self.settings_controller.provider_setup;
    close(self);
    if (setup.target_profile_id) |profile_id| return startRemoteCommand(self, profile_id, provider, null, mode, shell);

    const allocator = self.allocator;
    const cwd = setupDirAlloc(allocator, self.storage.pref_path) catch return;
    defer allocator.free(cwd);
    const dock = allocator.create(terminal.Dock) catch return;
    dock.* = terminal.Dock.init(allocator) catch {
        allocator.destroy(dock);
        return;
    };
    dock.setDefaultFontSize(self.app_config.terminal_font_size);
    // Windows: -ExecutionPolicy Bypass lets the upstream `irm … | iex`
    // installers run on a default-policy machine, scoped to this process.
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "powershell.exe", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", shell }
    else
        &.{ "bash", "-lc", shell };
    dock.restartWithProfilePersistent(allocator, cwd, .{
        .kind = .custom,
        .label = switch (mode) {
            .install => "Install",
            .sign_in => "Sign in",
            .update => "Update",
        },
        .command = argv,
    }, self.storage.pref_path, SETUP_DOCK_ID) catch |err| {
        log.warn("failed to start provider setup terminal: {s}", .{@errorName(err)});
        destroyDock(allocator, dock);
        self.setSidebarNotice("Could not open a terminal for provider setup.");
        self.markDirty();
        return;
    };
    // One-shot command: never revive it after it exits.
    if (dock.activePane()) |leaf| leaf.revive_policy = .attach_only;

    setup.dock = dock;
    setup.provider = provider;
    setup.tool = null;
    setup.mode = mode;
    setup.status = .running;
    setup.notes[@backingInt(provider)] = .none;
    // Typing goes to the setup terminal, not any field behind the dialog.
    self.palette_modal_text_focus = .none;
    self.markDirty();
}

/// An empty Verde-owned folder under the data directory for setup commands,
/// created on demand; falls back to $HOME (then `/`) when it cannot be made.
fn setupDirAlloc(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    if (pref_path.len > 0) {
        if (std.fs.path.join(allocator, &.{ pref_path, SETUP_DIR_NAME })) |dir| {
            var threaded: std.Io.Threaded = .init(allocator, .{});
            defer threaded.deinit();
            if (std.Io.Dir.cwd().createDirPath(threaded.io(), dir)) |_| return dir else |err| {
                log.warn("failed to create provider setup folder: {s}", .{@errorName(err)});
                allocator.free(dir);
            }
        } else |_| {}
    }
    return platform_paths.userHome(allocator) catch allocator.dupe(u8, "/");
}

/// Returns to the provider list. Any running setup or command is stopped.
pub fn close(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.engine_active) {
        if (!isTerminalPhase(setup.engine_snapshot.phase)) {
            if (setup.engine) |handle| handle.cancel();
        }
        setup.engine_active = false;
        setup.details_open = false;
        setup.ready_handled = false;
        setup.origin_settings = false;
        setup.user_code_copied_until_ms = 0;
        setup.clearEngineArena();
        self.markDirty();
    }
    closeDockOnly(self);
}

fn closeDockOnly(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    const dock = setup.dock orelse return;
    setup.dock = null;
    setup.status = .idle;
    setup.complete_at_ms = 0;
    setup.origin_settings = false;
    setup.tool = null;
    setup.chain_sign_in = false;
    if (setup.remote) |pump| pump.capture = null;
    setup.wipeSignInOutput(self.allocator);
    if (setup.remote) |pump| {
        // The remote process is stopped by `session.kill`, delivered by the
        // pump after the view is gone.
        setup.remote = null;
        destroyDock(self.allocator, dock);
        pump.requestKill(platform_runtime.unixTimestampMs());
        if (pump.finished()) {
            destroyPump(self, pump);
        } else {
            setup.remote_closing.append(self.allocator, pump) catch destroyPump(self, pump);
        }
    } else if (dock.hasRunningSession()) {
        _ = dock.terminateActiveSession();
        setup.closing.append(self.allocator, dock) catch destroyDock(self.allocator, dock);
    } else {
        destroyDock(self.allocator, dock);
    }
    self.markDirty();
}

/// Copies a provider's command so it can be run in any terminal.
pub fn copyCommand(self: anytype, provider: Provider) void {
    const missing = readinessSnapshot(self).forProvider(provider) == .missing;
    const shell = commandFor(self, provider, missing) orelse return;
    if (self.setClipboardText(shell)) {
        // The clipboard holds one command, so only the latest row says Copied.
        clearCopiedNotes(&self.settings_controller.provider_setup);
        self.settings_controller.provider_setup.notes[@backingInt(provider)] = .copied;
        self.settings_controller.provider_setup.copied_until_ms = platform_runtime.unixTimestampMs() + COPIED_FEEDBACK_MS;
    }
    self.markDirty();
}

fn clearCopiedNotes(setup: *Setup) void {
    for (&setup.notes) |*row_note| {
        if (row_note.* == .copied) row_note.* = .none;
    }
}

/// Frame-loop upkeep: drains terminal output, notices the command exiting
/// (then rechecks readiness), reaps stopped terminals, and rechecks on a
/// timer while the dialog is open.
pub fn poll(self: anytype, now_ms: i64) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.copied_until_ms != 0 and now_ms >= setup.copied_until_ms) {
        setup.copied_until_ms = 0;
        clearCopiedNotes(setup);
        self.markDirty();
    }
    if (setup.checking_until_ms != 0 and now_ms >= setup.checking_until_ms) {
        setup.checking_until_ms = 0;
        self.markDirty();
    }
    syncTarget(self);
    pollEngine(self, now_ms);
    pollChain(self);
    pollRemoteCommand(self, now_ms);
    pollSignInOutput(setup);
    pollAuthProbes(self, now_ms);
    pollFinish(self, now_ms);
    if (setup.dock) |dock| {
        if (dock.poll(self.allocator) catch false) self.markDirty();
        if (setup.status == .running) {
            if (dock.activeSessionSnapshot()) |snapshot| {
                if (!snapshot.running and (snapshot.exit_code != null or snapshot.signal != null)) {
                    const ok = snapshot.exit_code != null and snapshot.exit_code.? == 0;
                    setup.status = if (ok) .succeeded else .failed;
                    setup.setCurrentNote(if (!ok) .failed else switch (setup.mode) {
                        .install, .update => .install_finished,
                        .sign_in => .sign_in_finished,
                    });
                    if (setup.tool != null) {
                        // A tool's state comes from its own probe, not readiness.
                        if (setup.remote) |pump| requestGithubProbe(self, pump.profile_id);
                    } else {
                        // A check already in flight may predate the command, so
                        // the note resolves from the next one to start.
                        setup.awaited_generation = if (setup.remote != null)
                            requestRemoteRecheck(setup)
                        else
                            self.requestFreshProviderReadinessCheck();
                    }
                    self.markDirty();
                }
            }
        }
    }
    var index: usize = 0;
    while (index < setup.closing.items.len) {
        const dock = setup.closing.items[index];
        _ = dock.poll(self.allocator) catch {};
        if (dock.hasRunningSession()) {
            index += 1;
            continue;
        }
        destroyDock(self.allocator, dock);
        _ = setup.closing.swapRemove(index);
    }
    // Unit tests drive the dialog without a daemon; never start real probes.
    if (!builtin.is_test and self.settings_controller.provider_onboarding_visible and now_ms - setup.last_recheck_ms >= RECHECK_INTERVAL_MS) {
        setup.last_recheck_ms = now_ms;
        self.startProviderReadinessCheck();
    }
    pollRemoteReadiness(self, now_ms);
}

/// Turns a row's "Checking your account…" into what the post-command
/// readiness check found. Other notes pass through.
pub fn resolvedNote(row_note: RowNote, readiness: ProviderReadiness, requirement: ?provider_controller.MissingRequirement) RowNote {
    if (!row_note.awaitingCheck()) return row_note;
    return switch (readiness) {
        .checking => row_note,
        .ready => .none,
        .missing => if (requirement) |missing| switch (missing) {
            .node => .needs_node,
        } else .not_on_path,
        .signed_out => if (row_note == .install_finished) .installed_sign_in_next else .still_signed_out,
        .unavailable => .unverified,
    };
}

/// Called with each completed readiness check: once the check that started
/// after the setup command exited is in, its notes say what happened.
pub fn noteReadinessCompleted(setup: *Setup, snapshot: ProviderReadinessSnapshot, generation: u32) void {
    // A remote target's notes resolve from its own `providers.status`.
    if (setup.target_profile_id != null) return;
    resolveNotes(setup, snapshot, generation);
}

fn resolveNotes(setup: *Setup, snapshot: ProviderReadinessSnapshot, generation: u32) void {
    if (setup.awaited_generation == 0 or generation < setup.awaited_generation) return;
    setup.awaited_generation = 0;
    for (std.enums.values(Provider)) |provider| {
        const index = @backingInt(provider);
        setup.notes[index] = resolvedNote(setup.notes[index], snapshot.forProvider(provider), snapshot.requirementForProvider(provider));
    }
}

/// Routes keys to the setup terminal while its command runs; Escape belongs
/// to the command then (sign-in TUIs use it). Once it exits the dialog owns
/// keys (Tab focus, Escape returns to the list), so this returns false.
pub fn handleKeyDown(self: anytype, keyboard: ?*const keybinds.NativeKeyboardConfig, event: *const palette.event.KeyEvent) bool {
    const setup = &self.settings_controller.provider_setup;
    const dock = setup.dock orelse return false;
    if (setup.status != .running) return false;
    const config = keyboard orelse return true;
    _ = dock.handleKeyDown(self.allocator, config, event);
    self.markDirty();
    return true;
}

pub fn handleTextInput(self: anytype, text: []const u8) bool {
    const setup = &self.settings_controller.provider_setup;
    const dock = setup.dock orelse return false;
    if (setup.status == .running) _ = dock.handleTextInput(text);
    self.markDirty();
    return true;
}

/// Pastes clipboard text into the running setup terminal (device codes).
pub fn paste(self: anytype, text: []const u8) bool {
    const setup = &self.settings_controller.provider_setup;
    const dock = setup.dock orelse return false;
    if (setup.status != .running) return true;
    _ = dock.pasteTextToActivePane(self.allocator, text) catch false;
    self.markDirty();
    return true;
}

// ---- remote runtime target ------------------------------------------------

/// Which machine the dialog was explicitly opened for. `.auto` follows the
/// active chat's runtime, else the workspace default.
pub const Pin = enum { auto, local, runtime };

/// The target runtime's `providers.status`, mapped to dialog readiness.
pub const RemoteReadiness = struct {
    snapshot: ProviderReadinessSnapshot = .{},
    /// In flight on the runtime's general RPC slot. Always drained, even
    /// after the dialog closes, so that slot never holds an unread result.
    ticket: ?runtime_manager.RpcTicket = null,
    ticket_seq: u32 = 0,
    ticket_target_generation: u32 = 0,
    /// Sequence of the last fetch started. After a remote command exits,
    /// `Setup.awaited_generation` is the first sequence started after it.
    started_seq: u32 = 0,
    next_fetch_ms: i64 = 0,
};

const NoLane = struct {
    pub fn abandonTerminalRpc(_: *NoLane, _: remote_terminal.RpcTicket) void {}
};

fn destroyPump(self: anytype, pump: *remote_terminal.Pump) void {
    if (self.runtime_service) |service| {
        pump.destroy(self.allocator, service);
    } else {
        var no_lane: NoLane = .{};
        pump.destroy(self.allocator, &no_lane);
    }
}

/// Readiness the dialog rows show: the target runtime's, else this computer's.
pub fn readinessSnapshot(self: anytype) ProviderReadinessSnapshot {
    const setup = &self.settings_controller.provider_setup;
    if (setup.target_profile_id != null) return effectiveRemoteSnapshot(setup);
    return self.providerReadinessSnapshot();
}

/// The command a row offers on the dialog's current target.
pub fn commandFor(self: anytype, provider: Provider, missing: bool) ?[]const u8 {
    if (self.settings_controller.provider_setup.target_profile_id == null) return command(provider, missing);
    return remoteCommand(provider, missing);
}

/// Install or sign-in command for a remote runtime: always the POSIX
/// installer, whatever OS this desktop runs.
pub fn remoteCommand(provider: Provider, missing: bool) []const u8 {
    const protocol = protocolProvider(provider);
    if (missing) return headless.provider_install.installShell(protocol);
    return switch (provider) {
        // The browser login's localhost callback cannot reach a remote host;
        // device auth prints a code instead. CLIs without it fall back.
        .codex => "codex login --device-auth || codex login",
        else => headless.provider_install.loginShell(protocol),
    };
}

/// Name of the targeted runtime; null when the target is this computer.
pub fn targetLabel(self: anytype) ?[]const u8 {
    const id = self.settings_controller.provider_setup.target_profile_id orelse return null;
    const service = self.runtime_service orelse return "remote runtime";
    const live = service.snapshot(id) orelse return "remote runtime";
    return live.label;
}

/// Dialog readiness for one runtime-reported provider. Daemons that cannot
/// verify an account report `authentication: "unknown"` (unverified).
pub fn remoteReadiness(installed: ?bool, state: []const u8, authentication: []const u8) ProviderReadiness {
    if ((installed != null and !installed.?) or std.mem.eql(u8, state, "missing")) return .missing;
    if (std.mem.eql(u8, state, "ready") or oneOf(authentication, &.{ "authenticated", "signed_in", "logged_in", "ready" })) return .ready;
    if (std.mem.eql(u8, state, "signed_out") or oneOf(authentication, &.{ "unauthenticated", "signed_out", "logged_out", "required" })) return .signed_out;
    return .unavailable;
}

fn oneOf(value: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, value, candidate)) return true;
    }
    return false;
}

/// Settings > Machines: opens the dialog on runtime `profile_id` and runs
/// `provider`'s install (when `missing`) or sign-in there.
pub fn openForRuntime(self: anytype, profile_id: []const u8, provider: Provider, missing: bool) void {
    const sc = &self.settings_controller;
    // The dialog draws below Settings; close Settings so it is on top.
    if (sc.modal_visible) self.cancelSettingsModal();
    sc.provider_onboarding_highlight = provider;
    sc.provider_onboarding_scroll_to_highlight = true;
    sc.provider_onboarding_pinned = true;
    sc.provider_onboarding_visible = true;
    sc.provider_onboarding_dismissed = false;
    close(self);
    setPin(self, .runtime, profile_id);
    setTarget(self, profile_id);
    startCommand(self, provider, if (missing) .install else .sign_in, remoteCommand(provider, missing));
    if (!sc.provider_setup.visible()) sc.provider_setup.notes[@backingInt(provider)] = .failed;
    sc.provider_setup.origin_settings = sc.provider_setup.visible();
    self.markDirty();
}

/// Settings > Machines: opens the dialog on runtime `profile_id` and runs
/// the GitHub CLI's install (when `missing`) or sign-in there. Finishing,
/// Done, and Back return to Settings.
pub fn openGithubForRuntime(self: anytype, profile_id: []const u8, missing: bool) void {
    const sc = &self.settings_controller;
    if (sc.modal_visible) self.cancelSettingsModal();
    sc.provider_onboarding_highlight = null;
    sc.provider_onboarding_pinned = true;
    sc.provider_onboarding_visible = true;
    sc.provider_onboarding_dismissed = false;
    close(self);
    setPin(self, .runtime, profile_id);
    setTarget(self, profile_id);
    const mode: Mode = if (missing) .install else .sign_in;
    startRemoteCommand(self, profile_id, sc.provider_setup.provider, .github, mode, if (missing) remote_github.INSTALL_SHELL else remote_github.SIGN_IN_SHELL);
    sc.provider_setup.origin_settings = sc.provider_setup.visible();
    // "Install & sign in": the sign-in follows a successful install.
    sc.provider_setup.chain_sign_in = missing and sc.provider_setup.visible();
    // Nothing to show without the terminal; stay in Settings.
    if (!sc.provider_setup.visible()) {
        self.dismissProviderOnboarding();
        self.openSettingsToCategory(.connections);
    }
    self.markDirty();
}

/// Back / Cancel / Escape from the setup view: if the user cancels an active
/// engine setup, cancel the engine and go straight back to the provider list
/// (or Settings > Providers). The cancelled state with "Try again" is only
/// shown when setup stops on its own without the user clicking Cancel.
pub fn back(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.engine_active) {
        exitEngineView(self);
        return;
    }
    finishFlow(self);
}

/// The setup view's primary footer action for the open command's state.
pub const Primary = enum {
    /// A command is running with nothing to offer yet.
    none,
    /// Failed or unconfirmed: ask again.
    check_again,
    /// Finished and confirmed: return to where the flow started.
    done,
    /// An install finished and the CLI is there but signed out.
    sign_in_next,
    /// A GitHub sign-in printed its code: copy it and open the device page.
    copy_code,
};

pub fn primaryAction(self: anytype) Primary {
    const setup = &self.settings_controller.provider_setup;
    if (finishPending(self)) return .done;
    return primaryFor(setup.status, setup.mode, setup.currentNote(), subjectReadiness(self), setup.tool != null and setup.deviceCode() != null);
}

/// `primaryAction` from its inputs (unit-tested).
pub fn primaryFor(status: Status, mode: Mode, row_note: RowNote, readiness: ProviderReadiness, has_code: bool) Primary {
    return switch (status) {
        .running => if (has_code and mode == .sign_in) .copy_code else .none,
        .succeeded => if (mode == .install and row_note == .installed_sign_in_next)
            .sign_in_next
        else if (readiness == .ready or row_note == .signed_in_unverified)
            .done
        else
            .check_again,
        .failed, .idle => .check_again,
    };
}

/// Readiness of the open command's subject on its machine.
pub fn subjectReadiness(self: anytype) ProviderReadiness {
    const setup = &self.settings_controller.provider_setup;
    if (setup.tool != null) {
        const profile_id = setup.target_profile_id orelse return .checking;
        return githubReadiness(githubStatus(setup, profile_id));
    }
    return readinessSnapshot(self).forProvider(setup.provider);
}

/// "Sign in to …" after an install: runs the sign-in for the same subject
/// on the same machine in the same dialog, keeping where the flow started.
pub fn signInNext(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.visible()) return;
    const origin = setup.origin_settings;
    const provider = setup.provider;
    setup.chain_sign_in = false;
    if (setup.tool) |tool| {
        // The target outlives `close`; only a poll with no command moves it.
        const profile_id = setup.target_profile_id orelse return;
        close(self);
        switch (tool) {
            .github => startRemoteCommand(self, profile_id, provider, .github, .sign_in, remote_github.SIGN_IN_SHELL),
        }
    } else {
        const shell = commandFor(self, provider, false) orelse return;
        startCommand(self, provider, .sign_in, shell);
    }
    setup.origin_settings = origin and setup.visible();
    self.markDirty();
}

/// Copies the GitHub one-time code and opens the device page, where the
/// user pastes it. The code is never logged.
pub fn copyCodeAndOpenGithub(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    const code = setup.deviceCode() orelse return;
    sendEnter(setup);
    const copied = self.setClipboardText(code);
    utils.openUrlInDefaultBrowser(self.allocator, remote_github.DEVICE_URL) catch |err| {
        log.warn("failed to open the GitHub device page: {s}", .{@errorName(err)});
        self.setSidebarNotice(if (copied) "Code copied. Open github.com/login/device and paste it there." else "Open github.com/login/device and enter the code shown.");
        self.markDirty();
        return;
    };
    self.setSidebarNotice(if (copied) "Code copied. Paste it on the GitHub page that just opened." else "Enter the code shown on the GitHub page that just opened.");
    self.markDirty();
}

/// "Install & sign in": once the install exited 0, the sign-in starts in
/// the same dialog. A failed install keeps its terminal and note.
fn pollChain(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (!setup.chain_sign_in) return;
    if (!setup.visible() or setup.mode != .install) {
        setup.chain_sign_in = false;
        return;
    }
    switch (setup.status) {
        .succeeded => signInNext(self),
        .failed, .idle => setup.chain_sign_in = false,
        .running => {},
    }
}

/// Reads the running GitHub sign-in's one-time code from its output, then
/// sends gh its one Enter: some gh versions wait on "Press Enter to open …"
/// before they poll, so an approval in the browser would never be noticed.
fn pollSignInOutput(setup: *Setup) void {
    if (setup.sign_in_output.items.len == 0) return;
    if (setup.device_code_len == 0) {
        if (remote_github.parseDeviceCode(setup.sign_in_output.items, &setup.device_code_buf)) |code| {
            setup.device_code_len = code.len;
        }
    }
    if (remote_github.shouldAutoEnter(setup.enter_sent, setup.deviceCode() != null, setup.sign_in_output.items)) sendEnter(setup);
}

/// Sends one Enter to the running GitHub sign-in; idempotent.
fn sendEnter(setup: *Setup) void {
    if (setup.enter_sent or setup.status != .running) return;
    const dock = setup.dock orelse return;
    _ = dock.writeInputToActivePane("\r") catch return;
    setup.enter_sent = true;
}

/// Settings > Providers manages this computer's CLIs, whatever runtime the
/// active chat uses: its commands always run locally.
pub fn pinLocal(self: anytype) void {
    close(self);
    setPin(self, .local, null);
    setTarget(self, null);
}

/// "Check again" on a remote target asks the runtime right away.
pub fn requestRemoteRefresh(setup: *Setup) void {
    setup.remote_readiness.next_fetch_ms = 0;
}

fn setPin(self: anytype, pin: Pin, profile_id: ?[]const u8) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.pinned_profile_id) |value| self.allocator.free(value);
    setup.pinned_profile_id = null;
    setup.pin = pin;
    if (profile_id) |id| {
        setup.pinned_profile_id = self.allocator.dupe(u8, id) catch {
            setup.pin = .auto;
            return;
        };
    }
}

/// Re-resolves the target while no command is open: an explicit pin, else
/// the active chat's runtime (or the workspace default) when that is a
/// remote runtime ready to execute. A closed dialog targets this computer.
fn syncTarget(self: anytype) void {
    const sc = &self.settings_controller;
    const setup = &sc.provider_setup;
    // A command keeps the machine it started on.
    if (setup.visible()) return;
    if (!sc.provider_onboarding_visible) {
        setup.more_expanded = false;
        if (setup.pin != .auto) setPin(self, .auto, null);
        setTarget(self, null);
        return;
    }
    const wanted: ?[]const u8 = switch (setup.pin) {
        .local => null,
        .runtime => setup.pinned_profile_id,
        .auto => activeRemoteProfile(self),
    };
    setTarget(self, wanted);
}

fn setTarget(self: anytype, profile_id: ?[]const u8) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.target_profile_id == null and profile_id == null) return;
    if (setup.target_profile_id != null and profile_id != null and std.mem.eql(u8, setup.target_profile_id.?, profile_id.?)) return;
    const owned: ?[]u8 = if (profile_id) |id| self.allocator.dupe(u8, id) catch return else null;
    if (setup.target_profile_id) |value| self.allocator.free(value);
    setup.target_profile_id = owned;
    setup.target_generation +%= 1;
    setup.remote_readiness.snapshot = .{};
    setup.remote_readiness.next_fetch_ms = 0;
    // Row notes described the previous machine.
    setup.notes = @splat(.none);
    setup.awaited_generation = 0;
    self.markDirty();
}

fn activeRemoteProfile(self: anytype) ?[]const u8 {
    const projects = &self.project_controller;
    if (projects.selected_index >= projects.projects.items.len) return null;
    const project = &projects.projects.items[projects.selected_index];
    const profile_id = if (project.threads.items.len > 0)
        project.currentThread().selectedRuntimeRoute().profile_id
    else
        self.workspaceRuntimeDefaultProfile(project.id);
    if (std.mem.eql(u8, profile_id, "local")) return null;
    const service = self.runtime_service orelse return null;
    const live = service.snapshot(profile_id) orelse return null;
    return if (live.execution_ready) profile_id else null;
}

fn modeLabel(mode: Mode) []const u8 {
    return switch (mode) {
        .install => "Install",
        .sign_in => "Sign in",
        .update => "Update",
    };
}

/// Runs `shell` on runtime `profile_id` in a remote-backed setup terminal,
/// for `tool` when set, else for `provider`.
fn startRemoteCommand(self: anytype, profile_id: []const u8, provider: Provider, tool: ?Tool, mode: Mode, shell: []const u8) void {
    const setup = &self.settings_controller.provider_setup;
    const allocator = self.allocator;
    const service = self.runtime_service orelse return failRemoteStart(self, "Remote runtimes are unavailable right now.");
    const live = service.snapshot(profile_id) orelse return failRemoteStart(self, "That runtime is no longer configured.");
    if (!live.execution_ready) return failRemoteStart(self, "Connect this runtime in Settings > Machines, then try again.");
    const label = modeLabel(mode);
    const now_ms = platform_runtime.unixTimestampMs();
    var id_buf: [96]u8 = undefined;
    const subject = if (tool) |value| @tagName(value) else @tagName(provider);
    const session_id = std.fmt.bufPrint(&id_buf, "verde-provider-setup-{s}-{d}", .{ subject, now_ms }) catch return;
    // The remote daemon's own working directory is arbitrary; installers and
    // logins expect the runtime user's home.
    const remote_shell = std.fmt.allocPrint(allocator, "cd \"$HOME\" 2>/dev/null; {s}", .{shell}) catch return;
    defer allocator.free(remote_shell);
    const pump = remote_terminal.Pump.create(allocator, profile_id, session_id, remote_shell, label, now_ms) catch return;
    const dock = allocator.create(terminal.Dock) catch {
        destroyPump(self, pump);
        return;
    };
    dock.* = terminal.Dock.init(allocator) catch {
        allocator.destroy(dock);
        destroyPump(self, pump);
        return;
    };
    dock.setDefaultFontSize(self.app_config.terminal_font_size);
    dock.remote_backend = true;
    dock.session_dock_id = SETUP_DOCK_ID;
    dock.restartWithProfile(allocator, "~", .{ .kind = .custom, .label = label, .command = &.{ "bash", "-lc", shell } }) catch |err| {
        log.warn("failed to start remote provider setup terminal: {s}", .{@errorName(err)});
        destroyDock(allocator, dock);
        destroyPump(self, pump);
        return failRemoteStart(self, "Could not open a terminal for provider setup.");
    };
    if (dock.activePane()) |leaf| leaf.revive_policy = .attach_only;

    setup.dock = dock;
    setup.remote = pump;
    setup.provider = provider;
    setup.tool = tool;
    // Only a GitHub sign-in is read, for its one-time code.
    setup.wipeSignInOutput(allocator);
    if (tool == .github and mode == .sign_in) pump.capture = &setup.sign_in_output;
    setup.mode = mode;
    setup.status = .running;
    setup.setCurrentNote(.none);
    // Typing goes to the setup terminal, not any field behind the dialog.
    self.palette_modal_text_focus = .none;
    self.markDirty();
}

fn failRemoteStart(self: anytype, notice: []const u8) void {
    self.setSidebarNotice(notice);
    self.markDirty();
}

/// Steps the remote command and stopped commands still delivering a kill.
pub const RemoteSignIn = struct { profile_id: []u8, provider: Provider };

/// How a remote row reads when the runtime cannot verify its account.
pub const RemoteRowState = enum {
    /// Not a remote row, or the runtime reported a definite state.
    none,
    /// Installed; the runtime reports sign-in as unknown.
    unverified,
    /// As `unverified`, but a sign-in exited 0 here this app session.
    signed_in_this_session,
};

fn rememberSignIn(self: anytype, profile_id: []const u8, provider: Provider) void {
    const setup = &self.settings_controller.provider_setup;
    if (signedInThisSession(setup, profile_id, provider)) return;
    const owned = self.allocator.dupe(u8, profile_id) catch return;
    setup.remote_sign_ins.append(self.allocator, .{ .profile_id = owned, .provider = provider }) catch self.allocator.free(owned);
}

/// Whether a sign-in for `provider` on runtime `profile_id` exited 0 in this
/// app session (Settings > Machines shows the same fact).
pub fn signedInThisSession(setup: *const Setup, profile_id: []const u8, provider: Provider) bool {
    for (setup.remote_sign_ins.items) |entry| {
        if (entry.provider == provider and std.mem.eql(u8, entry.profile_id, profile_id)) return true;
    }
    return false;
}

/// Presentation for a dialog row on a remote target whose account state the
/// runtime cannot report.
pub fn remoteRowState(self: anytype, provider: Provider) RemoteRowState {
    const setup = &self.settings_controller.provider_setup;
    const profile_id = setup.target_profile_id orelse return .none;
    if (effectiveRemoteSnapshot(setup).forProvider(provider) != .unavailable) return .none;
    return if (signedInThisSession(setup, profile_id, provider)) .signed_in_this_session else .unverified;
}

/// Remote counterpart of `resolveNotes`: a runtime that cannot verify
/// accounts turns a 0-exit sign-in into a trusted success, not a warning.
fn resolveRemoteNotes(setup: *Setup, snapshot: ProviderReadinessSnapshot, generation: u32) void {
    if (setup.awaited_generation == 0 or generation < setup.awaited_generation) return;
    for (std.enums.values(Provider)) |provider| {
        const index = @backingInt(provider);
        if (snapshot.forProvider(provider) != .unavailable) continue;
        setup.notes[index] = switch (setup.notes[index]) {
            .sign_in_finished => .signed_in_unverified,
            .install_finished => .installed_sign_in_next,
            else => |row_note| row_note,
        };
    }
    resolveNotes(setup, snapshot, generation);
}

fn pollRemoteCommand(self: anytype, now_ms: i64) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.remote) |pump| {
        if (self.runtime_service) |service| {
            if (pump.step(self.allocator, service, setup.dock, now_ms)) self.markDirty();
        }
        if (setup.status == .running and setup.mode == .sign_in and setup.tool == null and pump.phase == .exited and pump.exit_status != null and pump.exit_status.? == 0) {
            rememberSignIn(self, pump.profile_id, setup.provider);
            requestProbe(self, pump.profile_id, setup.provider);
        }
        if (setup.status == .running) switch (pump.phase) {
            .failed => {
                setup.status = .failed;
                setup.setCurrentNote(.failed);
                if (pump.failure) |message| self.setSidebarNotice(message);
                self.markDirty();
            },
            // Exited without a reported status: the readiness check says
            // what actually happened.
            .exited => if (pump.exit_status == null) {
                setup.status = .succeeded;
                setup.setCurrentNote(switch (setup.mode) {
                    .install, .update => .install_finished,
                    .sign_in => .sign_in_finished,
                });
                if (setup.tool != null) {
                    requestGithubProbe(self, pump.profile_id);
                } else {
                    setup.awaited_generation = requestRemoteRecheck(setup);
                }
                self.markDirty();
            },
            .creating, .running, .done => {},
        };
    }
    var index: usize = 0;
    while (index < setup.remote_closing.items.len) {
        const pump = setup.remote_closing.items[index];
        if (self.runtime_service) |service| {
            _ = pump.step(self.allocator, service, null, now_ms);
            if (!pump.finished()) {
                index += 1;
                continue;
            }
        }
        destroyPump(self, pump);
        _ = setup.remote_closing.swapRemove(index);
    }
}

/// Asks for a fresh `providers.status` and returns the fetch sequence whose
/// completion resolves the notes: the first one started after this call.
fn requestRemoteRecheck(setup: *Setup) u32 {
    setup.remote_readiness.next_fetch_ms = 0;
    const next = setup.remote_readiness.started_seq +% 1;
    return if (next == 0) 1 else next;
}

/// Drains the target runtime's `providers.status` and starts the next one on
/// the recheck timer while the dialog is open (Settings need not be).
fn pollRemoteReadiness(self: anytype, now_ms: i64) void {
    const sc = &self.settings_controller;
    const setup = &sc.provider_setup;
    const rr = &setup.remote_readiness;
    const service = self.runtime_service orelse return;
    if (rr.ticket) |ticket| {
        const taken = service.takeRpcResult(ticket) catch |err| blk: {
            log.warn("remote provider status result lost: {s}", .{@errorName(err)});
            rr.ticket = null;
            break :blk null;
        };
        if (taken) |value| {
            var result = value;
            defer result.deinit();
            rr.ticket = null;
            if (setup.target_profile_id) |profile_id| if (rr.ticket_target_generation == setup.target_generation) {
                switch (result) {
                    .response => |response| rr.snapshot = parseRemoteStatus(self.allocator, response.json) catch unverifiedSnapshot(),
                    // Unreachable this round; the timer tries again.
                    .failed, .canceled => {},
                }
                const after_command = setup.awaited_generation != 0 and rr.ticket_seq >= setup.awaited_generation;
                resolveRemoteNotes(setup, effectiveRemoteSnapshot(setup), rr.ticket_seq);
                // Settings > Machines lists the same runtime's providers.
                if (after_command) runtime_connections_controller.invalidateReadiness(self, profile_id);
                self.markDirty();
            };
        }
        if (rr.ticket != null) return;
    }
    const profile_id = setup.target_profile_id orelse return;
    if (!sc.provider_onboarding_visible or now_ms < rr.next_fetch_ms) return;
    const ticket = service.beginRpc(
        profile_id,
        headless.providers_protocol.METHOD_PROVIDERS_STATUS,
        headless.providers_protocol.StatusRequest{},
    ) catch |err| {
        rr.next_fetch_ms = now_ms +| switch (err) {
            error.RuntimeRpcBusy, error.RuntimeRpcResultPending => REMOTE_STATUS_BUSY_RETRY_MS,
            else => REMOTE_STATUS_FAILURE_RETRY_MS,
        };
        return;
    };
    rr.started_seq +%= 1;
    if (rr.started_seq == 0) rr.started_seq = 1;
    rr.ticket = ticket;
    rr.ticket_seq = rr.started_seq;
    rr.ticket_target_generation = setup.target_generation;
    rr.next_fetch_ms = now_ms +| RECHECK_INTERVAL_MS;
}

fn unverifiedSnapshot() ProviderReadinessSnapshot {
    var snapshot: ProviderReadinessSnapshot = .{};
    for (std.enums.values(Provider)) |provider| snapshot.setForProvider(provider, .unavailable);
    return snapshot;
}

/// Maps a `providers.status` JSON-RPC response to dialog readiness. Providers
/// the runtime did not report, or an error answer, read as unverified.
pub fn parseRemoteStatus(allocator: std.mem.Allocator, json: []const u8) !ProviderReadinessSnapshot {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    var snapshot = unverifiedSnapshot();
    if (parsed.value != .object) return error.InvalidDaemonResponse;
    const result = parsed.value.object.get("result") orelse return snapshot;
    if (result != .object) return error.InvalidDaemonResponse;
    const providers = result.object.get("providers") orelse return error.InvalidDaemonResponse;
    if (providers != .array) return error.InvalidDaemonResponse;
    for (providers.array.items) |item| {
        if (item != .object) continue;
        const id = jsonString(item, "provider") orelse continue;
        const provider = std.meta.stringToEnum(Provider, id) orelse continue;
        const installed: ?bool = if (item.object.get("installed")) |value| switch (value) {
            .bool => |flag| flag,
            else => null,
        } else null;
        snapshot.setForProvider(provider, remoteReadiness(
            installed,
            jsonString(item, "state") orelse "unknown",
            jsonString(item, "authentication") orelse "unknown",
        ));
    }
    return snapshot;
}

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

// ---- finishing a remote sign-in ------------------------------------------------

/// How long a successful remote sign-in shows its result before returning.
pub const FINISH_DELAY_MS: i64 = 1_500;

/// A remote sign-in exited 0 and the runtime (or its probe) agrees, or
/// cannot tell: the flow completes itself.
fn remoteSignInSucceeded(self: anytype) bool {
    const setup = &self.settings_controller.provider_setup;
    if (setup.remote == null or !setup.visible() or setup.mode != .sign_in or setup.status != .succeeded) return false;
    if (setup.tool != null) {
        const profile_id = setup.target_profile_id orelse return false;
        return githubStatus(setup, profile_id) == .signed_in;
    }
    if (setup.note(setup.provider) == .signed_in_unverified) return true;
    return effectiveRemoteSnapshot(setup).forProvider(setup.provider) == .ready;
}

/// True while a successful sign-in waits to return; the dialog's primary
/// button reads "Done" and finishes immediately.
pub fn finishPending(self: anytype) bool {
    return self.settings_controller.provider_setup.complete_at_ms != 0;
}

fn pollFinish(self: anytype, now_ms: i64) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.complete_at_ms == 0) {
        if (remoteSignInSucceeded(self)) {
            setup.complete_at_ms = now_ms +| FINISH_DELAY_MS;
            self.markDirty();
        }
    } else if (now_ms >= setup.complete_at_ms) {
        finishFlow(self);
    }
}

/// Returns to where the sign-in started: the provider list, or Settings >
/// Machines (its runtime row stays expanded) when launched from there.
pub fn finishFlow(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    setup.complete_at_ms = 0;
    if (!setup.origin_settings) return close(self);
    self.dismissProviderOnboarding();
    self.openSettingsToCategory(.connections);
}

// ---- remote account probes ---------------------------------------------------

const ActiveProbe = struct {
    pump: *remote_terminal.Pump,
    provider: Provider,
    /// A GitHub CLI probe (`remote_github.zig`); `provider` is unused.
    github: bool = false,
    deadline_ms: i64,
    /// Probe output; may hold account emails, so it is wiped, never logged.
    output: std.ArrayList(u8) = .empty,
};

const ProbeTarget = struct { profile_id: []const u8, provider: Provider = .codex, github: bool = false };

/// Latest probe outcome for `provider` on runtime `profile_id`.
pub fn probedAuth(setup: *const Setup, profile_id: []const u8, provider: Provider) auth_probe.Result {
    for (setup.auth_probes.items) |entry| {
        if (entry.provider == provider and std.mem.eql(u8, entry.profile_id, profile_id)) return entry.result;
    }
    return .unknown;
}

/// The target runtime's readiness with probe results applied where the
/// daemon itself reports sign-in as unknown.
fn effectiveRemoteSnapshot(setup: *const Setup) ProviderReadinessSnapshot {
    var snapshot = setup.remote_readiness.snapshot;
    const profile_id = setup.target_profile_id orelse return snapshot;
    for (std.enums.values(Provider)) |provider| {
        if (snapshot.forProvider(provider) != .unavailable) continue;
        switch (probedAuth(setup, profile_id, provider)) {
            .signed_in => snapshot.setForProvider(provider, .ready),
            .signed_out => snapshot.setForProvider(provider, .signed_out),
            .unknown => {},
        }
    }
    return snapshot;
}

fn probeEntry(self: anytype, profile_id: []const u8, provider: Provider) ?*auth_probe.Entry {
    const setup = &self.settings_controller.provider_setup;
    for (setup.auth_probes.items) |*entry| {
        if (entry.provider == provider and std.mem.eql(u8, entry.profile_id, profile_id)) return entry;
    }
    const owned = self.allocator.dupe(u8, profile_id) catch return null;
    setup.auth_probes.append(self.allocator, .{ .profile_id = owned, .provider = provider }) catch {
        self.allocator.free(owned);
        return null;
    };
    return &setup.auth_probes.items[setup.auth_probes.items.len - 1];
}

/// Makes `provider`'s probe on `profile_id` due now and forgets its last
/// result (a sign-in just changed it).
fn requestProbe(self: anytype, profile_id: []const u8, provider: Provider) void {
    if (auth_probe.command(provider) == null) return;
    const entry = probeEntry(self, profile_id, provider) orelse return;
    entry.probed_at_ms = 0;
    entry.result = .unknown;
}

fn probeDue(setup: *const Setup, profile_id: []const u8, provider: Provider, now_ms: i64) bool {
    for (setup.auth_probes.items) |entry| {
        if (entry.provider == provider and std.mem.eql(u8, entry.profile_id, profile_id)) {
            return entry.probed_at_ms == 0 or now_ms -| entry.probed_at_ms >= auth_probe.PROBE_INTERVAL_MS;
        }
    }
    return true;
}

/// The next due probe for a runtime the user is looking at: installed
/// providers on the remote provider dialog's target, or on the expanded
/// Settings > Machines row, then that row's GitHub CLI (or the dialog's,
/// while it runs a GitHub command).
fn nextProbe(self: anytype, now_ms: i64) ?ProbeTarget {
    const sc = &self.settings_controller;
    const setup = &sc.provider_setup;
    if (sc.provider_onboarding_visible) if (setup.target_profile_id) |profile_id| {
        if (setup.tool == .github) {
            if (githubProbeDue(setup, profile_id, now_ms)) return .{ .profile_id = profile_id, .github = true };
        }
        for (std.enums.values(Provider)) |provider| {
            if (auth_probe.command(provider) == null) continue;
            switch (setup.remote_readiness.snapshot.forProvider(provider)) {
                .missing, .checking => continue,
                .ready, .signed_out, .unavailable => {},
            }
            if (probeDue(setup, profile_id, provider, now_ms)) return .{ .profile_id = profile_id, .provider = provider };
        }
    };
    if (!sc.modal_visible) return null;
    const rc = &self.runtime_connections;
    const profile_id = rc.expanded_profile_id orelse return null;
    const providers_loaded = if (rc.readiness_profile_id) |loaded| std.mem.eql(u8, profile_id, loaded) and rc.providers_state == .loaded else false;
    if (providers_loaded) for (rc.providers.items) |row| {
        const id = row.provider orelse continue;
        const provider = std.meta.stringToEnum(Provider, id) orelse continue;
        if (auth_probe.command(provider) == null or std.mem.eql(u8, row.state, "missing")) continue;
        if (probeDue(setup, profile_id, provider, now_ms)) return .{ .profile_id = profile_id, .provider = provider };
    };
    // GitHub needs nothing from the daemon beyond a terminal.
    if (githubProbeDue(setup, profile_id, now_ms)) return .{ .profile_id = profile_id, .github = true };
    return null;
}

/// Runs account probes one at a time on the terminal lane, each bounded by
/// `PROBE_DEADLINE_MS`; a probe that overruns is killed and reads unknown.
fn pollAuthProbes(self: anytype, now_ms: i64) void {
    const setup = &self.settings_controller.provider_setup;
    const service = self.runtime_service orelse return;
    if (setup.active_probe) |*probe| {
        _ = probe.pump.step(self.allocator, service, null, now_ms);
        const done = probe.pump.finished();
        if (!done and now_ms < probe.deadline_ms) return;
        const exited = done and probe.pump.phase == .exited;
        if (probe.github) {
            const status: remote_github.Status = if (exited)
                remote_github.parseProbe(probe.output.items, auth_probe.exitCode(probe.pump.exit_status))
            else
                .unknown;
            if (githubEntry(self, probe.pump.profile_id)) |entry| {
                entry.status = status;
                entry.probed_at_ms = now_ms;
            }
            resolveToolNoteFor(setup, probe.pump.profile_id, status);
        } else {
            const result: auth_probe.Result = if (exited)
                auth_probe.parse(probe.provider, probe.output.items, auth_probe.exitCode(probe.pump.exit_status))
            else
                .unknown;
            if (probeEntry(self, probe.pump.profile_id, probe.provider)) |entry| {
                entry.result = result;
                entry.probed_at_ms = now_ms;
            }
        }
        std.crypto.secureZero(u8, probe.output.items);
        probe.output.deinit(self.allocator);
        const pump = probe.pump;
        setup.active_probe = null;
        pump.capture = null;
        if (done) {
            destroyPump(self, pump);
        } else {
            pump.requestKill(now_ms);
            setup.remote_closing.append(self.allocator, pump) catch destroyPump(self, pump);
        }
        self.markDirty();
        return;
    }
    // A running setup command owns the user's attention; its exit asks for
    // a fresh probe.
    if (setup.remote != null and setup.status == .running) return;
    const target = nextProbe(self, now_ms) orelse return;
    const live = service.snapshot(target.profile_id) orelse return;
    if (!live.execution_ready) return;
    const shell = if (target.github)
        self.allocator.dupe(u8, remote_github.PROBE_SHELL) catch return
    else
        (auth_probe.shellAlloc(self.allocator, target.provider) catch return) orelse return;
    defer self.allocator.free(shell);
    var id_buf: [64]u8 = undefined;
    // Stable per provider: the next probe's create replaces the finished
    // session instead of leaving one per probe on the runtime.
    const subject = if (target.github) "github" else @tagName(target.provider);
    const session_id = std.fmt.bufPrint(&id_buf, "verde-auth-probe-{s}", .{subject}) catch return;
    const pump = remote_terminal.Pump.create(self.allocator, target.profile_id, session_id, shell, "Account status", now_ms) catch return;
    const deadline = if (target.github) auth_probe.PROBE_DEADLINE_MS else auth_probe.deadlineMs(target.provider);
    setup.active_probe = .{ .pump = pump, .provider = target.provider, .github = target.github, .deadline_ms = now_ms +| deadline };
    pump.capture = &setup.active_probe.?.output;
}

// ---- GitHub CLI on a runtime ---------------------------------------------------

/// Latest GitHub CLI status on runtime `profile_id`; null until a probe has
/// finished (Settings shows "checking").
pub fn githubStatus(setup: *const Setup, profile_id: []const u8) ?remote_github.Status {
    for (setup.github_probes.items) |entry| {
        if (std.mem.eql(u8, entry.profile_id, profile_id)) return entry.status;
    }
    return null;
}

/// "Check again" while a GitHub command is open: probe now, keeping the last
/// result on screen until the new one lands.
pub fn refreshGithubProbe(self: anytype) void {
    const setup = &self.settings_controller.provider_setup;
    if (setup.tool != .github) return;
    const profile_id = setup.target_profile_id orelse return;
    if (githubEntry(self, profile_id)) |entry| entry.probed_at_ms = 0;
}

fn githubEntry(self: anytype, profile_id: []const u8) ?*remote_github.Entry {
    const setup = &self.settings_controller.provider_setup;
    for (setup.github_probes.items) |*entry| {
        if (std.mem.eql(u8, entry.profile_id, profile_id)) return entry;
    }
    const owned = self.allocator.dupe(u8, profile_id) catch return null;
    setup.github_probes.append(self.allocator, .{ .profile_id = owned }) catch {
        self.allocator.free(owned);
        return null;
    };
    return &setup.github_probes.items[setup.github_probes.items.len - 1];
}

/// Probes GitHub on `profile_id` next and forgets the last result (an
/// install or sign-in just changed it).
fn requestGithubProbe(self: anytype, profile_id: []const u8) void {
    const entry = githubEntry(self, profile_id) orelse return;
    entry.probed_at_ms = 0;
    entry.status = null;
}

fn githubProbeDue(setup: *const Setup, profile_id: []const u8, now_ms: i64) bool {
    for (setup.github_probes.items) |entry| {
        if (std.mem.eql(u8, entry.profile_id, profile_id)) {
            return entry.probed_at_ms == 0 or now_ms -| entry.probed_at_ms >= auth_probe.PROBE_INTERVAL_MS;
        }
    }
    return true;
}

/// Setup readiness for a GitHub command's header: "ready" once signed in.
pub fn githubReadiness(status: ?remote_github.Status) ProviderReadiness {
    const value = status orelse return .checking;
    return switch (value) {
        .signed_in => .ready,
        .signed_out => .signed_out,
        .missing => .missing,
        .unknown => .unavailable,
    };
}

/// What a finished GitHub install / sign-in turned into, once its probe is in.
pub fn resolvedToolNote(row_note: RowNote, status: remote_github.Status) RowNote {
    if (!row_note.awaitingCheck()) return row_note;
    return switch (status) {
        .signed_in => .none,
        .signed_out => if (row_note == .install_finished) .installed_sign_in_next else .still_signed_out,
        .missing => .not_on_path,
        .unknown => .unverified,
    };
}

fn resolveToolNoteFor(setup: *Setup, profile_id: []const u8, status: remote_github.Status) void {
    if (setup.tool != .github) return;
    const target = setup.target_profile_id orelse return;
    if (!std.mem.eql(u8, target, profile_id)) return;
    setup.tool_note = resolvedToolNote(setup.tool_note, status);
}

test "setup footer offers sign-in after an install and Done after success" {
    try std.testing.expectEqual(Primary.sign_in_next, primaryFor(.succeeded, .install, .installed_sign_in_next, .signed_out, false));
    try std.testing.expectEqual(Primary.done, primaryFor(.succeeded, .install, .none, .ready, false));
    try std.testing.expectEqual(Primary.done, primaryFor(.succeeded, .sign_in, .none, .ready, false));
    try std.testing.expectEqual(Primary.done, primaryFor(.succeeded, .sign_in, .signed_in_unverified, .unavailable, false));
    // Failures and unconfirmed results keep Check again.
    try std.testing.expectEqual(Primary.check_again, primaryFor(.failed, .install, .failed, .missing, false));
    try std.testing.expectEqual(Primary.check_again, primaryFor(.succeeded, .sign_in, .still_signed_out, .signed_out, false));
    try std.testing.expectEqual(Primary.check_again, primaryFor(.succeeded, .install, .install_finished, .missing, false));
    // While running: Copy code once a sign-in printed it, else nothing.
    try std.testing.expectEqual(Primary.none, primaryFor(.running, .sign_in, .none, .signed_out, false));
    try std.testing.expectEqual(Primary.copy_code, primaryFor(.running, .sign_in, .none, .signed_out, true));
    try std.testing.expectEqual(Primary.none, primaryFor(.running, .install, .none, .missing, true));
}

test "a GitHub sign-in gets exactly one Enter, only after its code" {
    const allocator = std.testing.allocator;
    const dock = try allocator.create(terminal.Dock);
    dock.* = try terminal.Dock.init(allocator);
    dock.remote_backend = true;
    try dock.restartWithProfile(allocator, "~", .{ .kind = .custom, .label = "Sign in" });
    var setup: Setup = .{ .dock = dock, .tool = .github, .mode = .sign_in, .status = .running };
    defer {
        setup.wipeSignInOutput(allocator);
        destroyDock(allocator, dock);
    }
    const io = dock.remoteIo().?;
    try setup.sign_in_output.appendSlice(allocator, "github.com\r\n");
    pollSignInOutput(&setup);
    try std.testing.expectEqual(@as(usize, 0), io.input.items.len);
    try setup.sign_in_output.appendSlice(allocator, "! First copy your one-time code: 1A2B-3C4D\r\nPress Enter to open https://github.com/login/device in your browser... ");
    pollSignInOutput(&setup);
    try std.testing.expectEqualStrings("1A2B-3C4D", setup.deviceCode().?);
    try std.testing.expectEqualStrings("\r", io.input.items);
    // Later frames and the Copy code button never send a second one.
    pollSignInOutput(&setup);
    sendEnter(&setup);
    try std.testing.expectEqualStrings("\r", io.input.items);
}

test "GitHub notes and readiness follow the probe" {
    try std.testing.expectEqual(RowNote.installed_sign_in_next, resolvedToolNote(.install_finished, .signed_out));
    try std.testing.expectEqual(RowNote.still_signed_out, resolvedToolNote(.sign_in_finished, .signed_out));
    try std.testing.expectEqual(RowNote.none, resolvedToolNote(.sign_in_finished, .signed_in));
    try std.testing.expectEqual(RowNote.not_on_path, resolvedToolNote(.install_finished, .missing));
    try std.testing.expectEqual(RowNote.unverified, resolvedToolNote(.sign_in_finished, .unknown));
    try std.testing.expectEqual(RowNote.failed, resolvedToolNote(.failed, .signed_in));
    try std.testing.expectEqual(ProviderReadiness.checking, githubReadiness(null));
    try std.testing.expectEqual(ProviderReadiness.ready, githubReadiness(.signed_in));
    try std.testing.expectEqual(ProviderReadiness.missing, githubReadiness(.missing));

    var setup: Setup = .{};
    var entries = [_]remote_github.Entry{
        .{ .profile_id = @constCast("cloud"), .probed_at_ms = 5, .status = .signed_out },
    };
    setup.github_probes = .{ .items = &entries, .capacity = entries.len, .pointer_stability = .{} };
    defer setup.github_probes = .empty;
    try std.testing.expectEqual(@as(?remote_github.Status, .signed_out), githubStatus(&setup, "cloud"));
    try std.testing.expectEqual(@as(?remote_github.Status, null), githubStatus(&setup, "other"));
    try std.testing.expect(!githubProbeDue(&setup, "cloud", 5 + auth_probe.PROBE_INTERVAL_MS - 1));
    try std.testing.expect(githubProbeDue(&setup, "cloud", 5 + auth_probe.PROBE_INTERVAL_MS));
    try std.testing.expect(githubProbeDue(&setup, "other", 0));

    // Only the open GitHub command on the probed runtime takes the result.
    setup.tool = .github;
    setup.target_profile_id = @constCast("cloud");
    defer setup.target_profile_id = null;
    setup.tool_note = .sign_in_finished;
    resolveToolNoteFor(&setup, "other", .signed_in);
    try std.testing.expectEqual(RowNote.sign_in_finished, setup.currentNote());
    resolveToolNoteFor(&setup, "cloud", .signed_in);
    try std.testing.expectEqual(RowNote.none, setup.currentNote());
    try std.testing.expectEqualStrings("GitHub", setup.subjectName());
}

test "probe results override unknown remote sign-in only" {
    var setup: Setup = .{};
    setup.target_profile_id = @constCast("cloud");
    defer setup.target_profile_id = null;
    setup.remote_readiness.snapshot = unverifiedSnapshot();
    setup.remote_readiness.snapshot.codex = .missing;
    var entries = [_]auth_probe.Entry{
        .{ .profile_id = @constCast("cloud"), .provider = .claude, .probed_at_ms = 5, .result = .signed_in },
        .{ .profile_id = @constCast("cloud"), .provider = .cursor, .probed_at_ms = 5, .result = .signed_out },
        .{ .profile_id = @constCast("other"), .provider = .opencode, .probed_at_ms = 5, .result = .signed_in },
        .{ .profile_id = @constCast("cloud"), .provider = .codex, .probed_at_ms = 5, .result = .signed_in },
    };
    setup.auth_probes = .{ .items = &entries, .capacity = entries.len, .pointer_stability = .{} };
    defer setup.auth_probes = .empty;
    const snapshot = effectiveRemoteSnapshot(&setup);
    try std.testing.expectEqual(ProviderReadiness.ready, snapshot.forProvider(.claude));
    try std.testing.expectEqual(ProviderReadiness.signed_out, snapshot.forProvider(.cursor));
    // Another runtime's probe never applies; a missing CLI stays missing.
    try std.testing.expectEqual(ProviderReadiness.unavailable, snapshot.forProvider(.opencode));
    try std.testing.expectEqual(ProviderReadiness.missing, snapshot.forProvider(.codex));
    try std.testing.expect(!probeDue(&setup, "cloud", .claude, 5 + auth_probe.PROBE_INTERVAL_MS - 1));
    try std.testing.expect(probeDue(&setup, "cloud", .claude, 5 + auth_probe.PROBE_INTERVAL_MS));
    try std.testing.expect(probeDue(&setup, "cloud", .grok, 0));
}

test "remote provider status maps to dialog readiness" {
    const json =
        \\{"jsonrpc":"2.0","id":7,"result":{"runtime_id":"r","instance_id":"i","probed_at_ms":1,"providers":[
        \\{"provider":"claude","label":"Claude","installed":true,"state":"unknown","authentication":"unknown"},
        \\{"provider":"codex","label":"Codex","installed":false,"state":"missing","authentication":"unknown"},
        \\{"provider":"cursor","label":"Cursor","installed":true,"state":"ready","authentication":"authenticated"},
        \\{"provider":"opencode","label":"OpenCode","installed":true,"state":"unknown","authentication":"unauthenticated"},
        \\{"provider":"amp","label":"Amp","installed":true,"state":"unknown","authentication":"unknown"}]}}
    ;
    const snapshot = try parseRemoteStatus(std.testing.allocator, json);
    try std.testing.expectEqual(ProviderReadiness.unavailable, snapshot.forProvider(.claude));
    try std.testing.expectEqual(ProviderReadiness.missing, snapshot.forProvider(.codex));
    try std.testing.expectEqual(ProviderReadiness.ready, snapshot.forProvider(.cursor));
    try std.testing.expectEqual(ProviderReadiness.signed_out, snapshot.forProvider(.opencode));
    // Not reported: unverified, never "checking" forever.
    try std.testing.expectEqual(ProviderReadiness.unavailable, snapshot.forProvider(.grok));
    const rejected = try parseRemoteStatus(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":\"capability_unavailable\",\"message\":\"no\"}}");
    try std.testing.expectEqual(ProviderReadiness.unavailable, rejected.forProvider(.claude));
}

test "remote commands are POSIX and remote notes wait for the remote check" {
    try std.testing.expectEqualStrings(headless.provider_install.installShell(.claude), remoteCommand(.claude, true));
    try std.testing.expectEqualStrings("claude auth login", remoteCommand(.claude, false));
    try std.testing.expect(std.mem.indexOf(u8, remoteCommand(.codex, false), "--device-auth") != null);

    var setup: Setup = .{};
    setup.target_profile_id = @constCast("cloud");
    defer setup.target_profile_id = null;
    setup.notes[@backingInt(Provider.claude)] = .sign_in_finished;
    setup.awaited_generation = requestRemoteRecheck(&setup);
    var local: ProviderReadinessSnapshot = .{};
    local.claude = .ready;
    // This computer's check never resolves a remote command's note.
    noteReadinessCompleted(&setup, local, 99);
    try std.testing.expectEqual(RowNote.sign_in_finished, setup.note(.claude));
    var remote = unverifiedSnapshot();
    remote.claude = .unavailable;
    resolveRemoteNotes(&setup, remote, setup.awaited_generation);
    // The runtime cannot verify accounts: a 0-exit sign-in reads as success.
    try std.testing.expectEqual(RowNote.signed_in_unverified, setup.note(.claude));
    try std.testing.expect(!signedInThisSession(&setup, "cloud", .claude));
}

test "post-command readiness resolves the row note" {
    try std.testing.expectEqual(RowNote.installed_sign_in_next, resolvedNote(.install_finished, .signed_out, null));
    try std.testing.expectEqual(RowNote.still_signed_out, resolvedNote(.sign_in_finished, .signed_out, null));
    try std.testing.expectEqual(RowNote.not_on_path, resolvedNote(.install_finished, .missing, null));
    try std.testing.expectEqual(RowNote.needs_node, resolvedNote(.install_finished, .missing, .node));
    try std.testing.expectEqual(RowNote.unverified, resolvedNote(.sign_in_finished, .unavailable, null));
    try std.testing.expectEqual(RowNote.none, resolvedNote(.install_finished, .ready, null));
    try std.testing.expectEqual(RowNote.install_finished, resolvedNote(.install_finished, .checking, null));
    try std.testing.expectEqual(RowNote.copied, resolvedNote(.copied, .signed_out, null));
}

test "notes wait for the readiness check that started after the command" {
    var setup: Setup = .{};
    setup.notes[@backingInt(Provider.codex)] = .install_finished;
    setup.awaited_generation = 4;
    var snapshot: ProviderReadinessSnapshot = .{};
    snapshot.codex = .signed_out;
    // A check that was already in flight when the command exited.
    noteReadinessCompleted(&setup, snapshot, 3);
    try std.testing.expectEqual(RowNote.install_finished, setup.note(.codex));
    noteReadinessCompleted(&setup, snapshot, 4);
    try std.testing.expectEqual(RowNote.installed_sign_in_next, setup.note(.codex));
    try std.testing.expectEqual(@as(u32, 0), setup.awaited_generation);
}

test "setup rank prefers ready, then installed, then missing" {
    var snapshot: ProviderReadinessSnapshot = .{};
    snapshot.codex = .missing;
    snapshot.pi = .signed_out;
    snapshot.claude = .missing;
    snapshot.requirements[@backingInt(Provider.claude)] = .node;
    snapshot.cursor = .ready;
    try std.testing.expectEqual(@as(u8, 0), snapshot.setupRank(.cursor));
    try std.testing.expectEqual(@as(u8, 1), snapshot.setupRank(.pi));
    try std.testing.expectEqual(@as(u8, 2), snapshot.setupRank(.claude));
    try std.testing.expectEqual(@as(u8, 3), snapshot.setupRank(.codex));
    try std.testing.expect(snapshot.installedForProvider(.claude));
    try std.testing.expect(!snapshot.installedForProvider(.codex));
    // Still-checking providers are neither ranked down nor counted installed.
    try std.testing.expectEqual(@as(u8, 0), snapshot.setupRank(.opencode));
    try std.testing.expect(!snapshot.installedForProvider(.opencode));
}

test "engine phase and failure messages use plain language without jargon" {
    const forbidden = [_][]const u8{ "CLI", "PATH", "runtime", "MCP", "gateway", "host" };
    for (std.enums.values(EngineFailure)) |failure| {
        const msg = failureMessage(failure);
        try std.testing.expect(msg.len > 0);
        for (forbidden) |word| {
            try std.testing.expect(std.mem.indexOf(u8, msg, word) == null);
        }
    }
    var buf: [160]u8 = undefined;
    for (std.enums.values(EnginePhase)) |phase| {
        const snap: EngineSnapshot = .{
            .provider = .claude,
            .phase = phase,
            .failure = if (phase == .failed) .offline else null,
            .bytes_done = 5 * 1024 * 1024,
            .bytes_total = 20 * 1024 * 1024,
        };
        const msg = phaseMessage("Claude", snap, &buf);
        try std.testing.expect(msg.len > 0);
        for (forbidden) |word| {
            try std.testing.expect(std.mem.indexOf(u8, msg, word) == null);
        }
    }
    try std.testing.expect(canRetryEngine(.{ .provider = .claude, .phase = .failed, .failure = .offline }));
    try std.testing.expect(canRetryEngine(.{ .provider = .claude, .phase = .cancelled }));
    try std.testing.expect(!canRetryEngine(.{ .provider = .claude, .phase = .failed, .failure = .unsupported }));
    try std.testing.expect(progressFraction(.{ .provider = .claude, .phase = .downloading, .bytes_done = 10, .bytes_total = 20 }) > progressFraction(.{ .provider = .claude, .phase = .preparing }));
}

test "shared setup flow drives every phase through the engine interface" {
    const FakeEngine = struct {
        const Self = @This();
        snap: EngineSnapshot = .{ .provider = .opencode, .phase = .preparing },
        details_text: []const u8 = "step 1 ok\nstep 2 ok",
        starts: usize = 0,
        last_provider: ?Provider = null,
        last_choice: ?[]const u8 = null,
        last_code_len: usize = 0,
        reopens: usize = 0,
        cancels: usize = 0,

        fn handle(self: *Self) EngineHandle {
            return .{
                .ctx = self,
                .vtable = &.{
                    .start = struct {
                        fn f(raw: *anyopaque, provider: Provider) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.starts += 1;
                            s.last_provider = provider;
                            s.snap = .{ .provider = provider, .phase = .preparing };
                        }
                    }.f,
                    .snapshot = struct {
                        fn f(raw: *anyopaque, arena: std.mem.Allocator) anyerror!EngineSnapshot {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            var out = s.snap;
                            if (s.snap.choices.len > 0) {
                                const copied = try arena.alloc(EngineChoice, s.snap.choices.len);
                                for (s.snap.choices, copied) |c, *dst| {
                                    dst.* = .{ .id = try arena.dupe(u8, c.id), .label = try arena.dupe(u8, c.label) };
                                }
                                out.choices = copied;
                            }
                            if (s.snap.user_code) |code| out.user_code = try arena.dupe(u8, code);
                            return out;
                        }
                    }.f,
                    .choose = struct {
                        fn f(raw: *anyopaque, id: []const u8) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.last_choice = id;
                            s.snap.phase = .opening_sign_in;
                            s.snap.choices = &.{};
                        }
                    }.f,
                    .submit_code = struct {
                        fn f(raw: *anyopaque, code: []const u8) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.last_code_len = code.len;
                            s.snap.code_prompt = .never;
                            s.snap.phase = .checking;
                        }
                    }.f,
                    .reopen_page = struct {
                        fn f(raw: *anyopaque) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.reopens += 1;
                        }
                    }.f,
                    .cancel = struct {
                        fn f(raw: *anyopaque) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.cancels += 1;
                            s.snap.phase = .cancelled;
                            s.snap.failure = null;
                        }
                    }.f,
                    .details = struct {
                        fn f(raw: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8 {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            return arena.dupe(u8, s.details_text);
                        }
                    }.f,
                },
            };
        }
    };

    const FakeApp = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        settings_controller: struct {
            provider_setup: Setup = .{},
            provider_onboarding_visible: bool = true,
            modal_visible: bool = false,
        } = .{},
        palette_modal_text_focus: enum { none } = .none,
        runtime_service: ?*NoLane = null,
        dismissed: usize = 0,
        readiness_requests: usize = 0,
        dirty: usize = 0,
        clipboard_copied: usize = 0,
        last_notice: [128]u8 = @splat(0),
        last_notice_len: usize = 0,

        pub fn markDirty(self: *@This()) void {
            self.dirty += 1;
        }
        pub fn dismissProviderOnboarding(self: *@This()) void {
            self.dismissed += 1;
            self.settings_controller.provider_onboarding_visible = false;
        }
        pub fn openSettingsToCategory(_: *@This(), _: anytype) void {}
        pub fn requestFreshProviderReadinessCheck(self: *@This()) u32 {
            self.readiness_requests += 1;
            return @intCast(self.readiness_requests);
        }
        pub fn setSidebarNotice(self: *@This(), text: []const u8) void {
            const n = @min(text.len, self.last_notice.len);
            @memcpy(self.last_notice[0..n], text[0..n]);
            self.last_notice_len = n;
        }
        pub fn setClipboardText(self: *@This(), _: []const u8) bool {
            self.clipboard_copied += 1;
            return true;
        }
    };

    var fake_engine: FakeEngine = .{};
    var app: FakeApp = .{};
    defer app.settings_controller.provider_setup.deinit(std.testing.allocator);
    app.settings_controller.provider_setup.setEngineForTesting(std.testing.allocator, fake_engine.handle());

    // Start setup for a provider via the generic flow.
    startEngine(&app, .opencode);
    try std.testing.expectEqual(@as(usize, 1), fake_engine.starts);
    try std.testing.expectEqual(Provider.opencode, fake_engine.last_provider.?);
    try std.testing.expect(app.settings_controller.provider_setup.visible());
    try std.testing.expect(app.settings_controller.provider_setup.engine_active);

    // Download progress updates snapshot.
    fake_engine.snap = .{ .provider = .opencode, .phase = .downloading, .bytes_done = 512 * 1024, .bytes_total = 2 * 1024 * 1024 };
    pollEngine(&app, 100);
    try std.testing.expectEqual(EnginePhase.downloading, app.settings_controller.provider_setup.engine_snapshot.phase);
    try std.testing.expectEqual(@as(u64, 512 * 1024), app.settings_controller.provider_setup.engine_snapshot.bytes_done);

    // Choosing phase passes user choice back to engine.
    const choices = [_]EngineChoice{
        .{ .id = "anthropic", .label = "Claude (Anthropic)" },
        .{ .id = "openai", .label = "ChatGPT / OpenAI" },
    };
    fake_engine.snap = .{ .provider = .opencode, .phase = .choosing, .choices = &choices };
    pollEngine(&app, 200);
    try std.testing.expectEqual(@as(usize, 2), app.settings_controller.provider_setup.engine_snapshot.choices.len);
    chooseEngineOption(&app, "anthropic");
    try std.testing.expectEqualStrings("anthropic", fake_engine.last_choice.?);

    // Sign-in extras: reopen page, copy user code, submit pasted code, toggle details.
    fake_engine.snap = .{
        .provider = .opencode,
        .phase = .waiting_for_sign_in,
        .can_reopen_page = true,
        .user_code = "ABCD-1234",
        .code_prompt = .sometimes,
    };
    pollEngine(&app, 300);
    reopenEnginePage(&app);
    try std.testing.expectEqual(@as(usize, 1), fake_engine.reopens);
    copyEngineUserCode(&app);
    try std.testing.expectEqual(@as(usize, 1), app.clipboard_copied);
    toggleDetails(&app);
    try std.testing.expectEqualStrings("step 1 ok\nstep 2 ok", app.settings_controller.provider_setup.engine_details);
    submitEngineCode(&app, "  sample-code  ");
    try std.testing.expectEqual(@as(usize, "sample-code".len), fake_engine.last_code_len);

    // If setup stops on its own without the user clicking Cancel, stay on screen with Try again.
    fake_engine.snap.phase = .cancelled;
    pollEngine(&app, 400);
    try std.testing.expect(app.settings_controller.provider_setup.engine_active);
    try std.testing.expectEqual(EnginePhase.cancelled, app.settings_controller.provider_setup.engine_snapshot.phase);

    // Retry restarts setup; user pressing Cancel/Back goes straight back to the list.
    retryEngine(&app);
    try std.testing.expectEqual(@as(usize, 2), fake_engine.starts);
    back(&app);
    try std.testing.expectEqual(@as(usize, 1), fake_engine.cancels);
    try std.testing.expect(!app.settings_controller.provider_setup.engine_active);

    // Restarting and reaching `.ready` closes onboarding and refreshes readiness.
    startEngine(&app, .opencode);
    try std.testing.expectEqual(@as(usize, 3), fake_engine.starts);
    fake_engine.snap = .{ .provider = .opencode, .phase = .ready };
    pollEngine(&app, 500);
    try std.testing.expect(!app.settings_controller.provider_setup.engine_active);
    try std.testing.expectEqual(@as(usize, 1), app.dismissed);
    try std.testing.expectEqual(@as(usize, 1), app.readiness_requests);
    try std.testing.expectEqualStrings("OpenCode is ready.", app.last_notice[0..app.last_notice_len]);
}

test "ensureFirstWorkspaceDirAlloc creates Verde, reuses only empty Verde, and avoids collisions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Fresh temp home -> creates <home>/Verde.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const created = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(created);
        try std.testing.expectEqualStrings("Verde", std.fs.path.basename(created));
        try std.testing.expect(std.mem.startsWith(u8, created, home));
    }

    // 2. Existing empty Verde -> reuses <home>/Verde without creating Verde-2.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "Verde", .default_dir);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const reused = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(reused);
        try std.testing.expectEqualStrings("Verde", std.fs.path.basename(reused));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "Verde-2", .{}));
    }

    // 3. Existing non-empty Verde -> picks Verde-2 and leaves Verde untouched.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "Verde", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "Verde/notes.txt", .data = "user files" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const created = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(created);
        try std.testing.expectEqualStrings("Verde-2", std.fs.path.basename(created));
        try tmp.dir.access(io, "Verde/notes.txt", .{});
    }

    // 4. Existing file named Verde -> picks Verde-2.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "Verde", .data = "not a folder" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const created = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(created);
        try std.testing.expectEqualStrings("Verde-2", std.fs.path.basename(created));
    }

    // 5. Case-insensitive collision (macOS `verde` with files) -> picks Verde-2;
    //    and skips existing `verde-2` too -> picks Verde-3.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "verde", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "verde/project.txt", .data = "mine" });
        try tmp.dir.createDir(io, "verde-2", .default_dir);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const created = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(created);
        try std.testing.expectEqualStrings("Verde-3", std.fs.path.basename(created));
    }

    // 6. Symlink named Verde -> never followed or reused, picks Verde-2.
    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "other-empty", .default_dir);
        try tmp.dir.symLink(io, "other-empty", "Verde", .{ .is_directory = true });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = buf[0..try tmp.dir.realPath(io, &buf)];

        const created = try ensureFirstWorkspaceDirAlloc(allocator, io, home, &.{});
        defer allocator.free(created);
        try std.testing.expectEqualStrings("Verde-2", std.fs.path.basename(created));
    }

    // 7. Uncreatable home path -> returns error cleanly.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "not-a-dir", .data = "x" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buf[0..try tmp.dir.realPath(io, &buf)];
        const bad_home = try std.fs.path.join(allocator, &.{ root, "not-a-dir" });
        defer allocator.free(bad_home);

        try std.testing.expectError(error.NotDir, ensureFirstWorkspaceDirAlloc(allocator, io, bad_home, &.{}));
    }
}

test "setupListName pairs Codex and Antigravity with consumer brands while displayName stays short" {
    try std.testing.expectEqualStrings("Codex (ChatGPT)", setupListName(.codex));
    try std.testing.expectEqualStrings("Antigravity (Gemini)", setupListName(.antigravity));
    try std.testing.expectEqualStrings("Claude Code", setupListName(.claude));
    try std.testing.expectEqualStrings("Cursor", setupListName(.cursor));
    try std.testing.expectEqualStrings("Codex", displayName(.codex));
    try std.testing.expectEqualStrings("Antigravity", displayName(.antigravity));
}
