//! Desktop-owned state and actions for the Settings › Runtimes & connections
//! surface and the method-first connection wizard (SSH administrator token,
//! account-free Pair, or a Connect control plane). The controller talks only
//! to the shared runtime Service (profile store, manager, RPC); it never
//! spawns the Verde CLI and never holds a runtime bearer — the masked
//! credential modal in `state.zig` remains the sole UI-owned token copy. The
//! one-time pairing code is the single exception: it is held masked in a
//! zeroed buffer only until the exchange starts, then wiped.

const std = @import("std");
const builtin = @import("builtin");
const access_protocol = @import("headless").access_protocol;
const connect_client = @import("../runtime/connect_client.zig");
const profile = @import("../runtime/profile.zig");
const RuntimeService = @import("../runtime/service.zig");
const nearby_pairing = @import("nearby_pairing.zig");
pub const connect_accounts = @import("connect_accounts.zig");

const log = std.log.scoped(.native_runtime_connections);

/// Wizard field capacities mirror the profile validators so a value that fits
/// the buffer is never rejected solely for length after trimming.
pub const LABEL_CAPACITY: usize = 80;
pub const HOST_CAPACITY: usize = 255;
pub const USER_CAPACITY: usize = 64;
pub const PORT_CAPACITY: usize = 5;
pub const GRANT_ID_CAPACITY: usize = access_protocol.GRANT_ID_HEX_BYTES;
pub const PAIRING_CODE_CAPACITY: usize = access_protocol.SECRET_HEX_BYTES;
pub const DEVICE_LABEL_CAPACITY: usize = access_protocol.MAX_DEVICE_LABEL_BYTES;
pub const URL_CAPACITY: usize = profile.MAX_URL_BYTES;
pub const AGENT_EXPECTED_RUNTIME_ID_CAPACITY: usize = 128;
pub const PAIR_LINK_PREFIX: []const u8 = "verde://pair?";
/// Public Verde Cloud control plane, prefilled for the Verde Cloud method.
pub const VERDE_CLOUD_URL: []const u8 = connect_accounts.VERDE_CLOUD_URL;
pub const NearbyMachine = nearby_pairing.Machine;
pub const NearbyPhase = nearby_pairing.DiscoveryPhase;
pub const ApprovalPhase = nearby_pairing.ApprovalPhase;
const NOTICE_CAPACITY: usize = 256;
/// Bounded so a hostile or huge manifest cannot grow the settings card
/// without limit; extra rows are reported as a count.
pub const MAX_READINESS_ROWS: usize = 12;

pub const WizardMode = enum { add, edit };
/// Which access method the wizard is configuring. Only Connect needs an
/// account (on the control plane's identity provider).
pub const WizardMethod = enum {
    ssh,
    pair,
    connect,

    pub fn title(self: WizardMethod) []const u8 {
        return switch (self) {
            .ssh => "SSH",
            .pair => "Pairing link",
            .connect => "Verde Cloud \u{2014} no machine needed",
        };
    }

    pub fn description(self: WizardMethod) []const u8 {
        return switch (self) {
            .ssh => "Forward the daemon over SSH and enter its gateway token each session.",
            .pair => "Paste a verde://pair link from `verde-daemon pair create` on the other machine.",
            .connect => "Sign in and run chats on a Verde Cloud machine, or use your own Verde Connect URL.",
        };
    }

    /// SSH is listed under "Advanced" below the everyday methods.
    pub fn advanced(self: WizardMethod) bool {
        return self == .ssh;
    }
};

/// Method cards in the order normal users need them, after Nearby machines.
pub const METHOD_DISPLAY_ORDER = [_]WizardMethod{ .connect, .pair, .ssh };

/// Keyboard focus on the method step, tracked by identity.
pub const MethodFocus = union(enum) {
    nearby: usize,
    method: WizardMethod,
    rescan,
};
pub const WizardStep = enum {
    /// Method chooser shown first for new connections.
    method,
    /// SSH and Direct / Tailnet Pair endpoint fields.
    form,
    /// Saved profile with live status and connect/retry.
    testing,
    /// Pair: grant id, one-time code, device label.
    pair_grant,
    /// Pair: runtime identity returned by the exchange awaits confirmation.
    pair_confirm,
    /// Connect: control-plane URL, discovery, sign-in, inventory selection.
    connect_setup,
    /// Nearby machine: request sent, waiting for the owner to approve there.
    approval_wait,
};
/// One-shot bootstrap results. They describe credential custody, not the live
/// connection, so the status step hides them once the runtime is not ready.
pub const BOOTSTRAP_SAVED_NOTICE = "Saved. The runtime-local credential is in the secret store; temporary device staging was cleared.";
pub const BOOTSTRAP_MEMORY_NOTICE = "Saved, but this platform could keep the runtime-local credential only in memory.";

/// True when the wizard notice is a bootstrap custody result that the live
/// runtime status now contradicts (for example, reconnecting after selection).
pub fn bootstrapNoticeIsStale(notice: []const u8, live_ready_or_connecting: bool) bool {
    if (live_ready_or_connecting) return false;
    return std.mem.eql(u8, notice, BOOTSTRAP_SAVED_NOTICE) or std.mem.eql(u8, notice, BOOTSTRAP_MEMORY_NOTICE);
}

pub const WizardField = enum { label, host, user, ssh_port, gateway_port, grant_id, pairing_code, device_label, control_plane_url };
/// Connect sign-in and bootstrap progress mirrored into the connection wizard.
pub const ConnectPhase = connect_client.Phase;

/// Row actions encoded into one `settings_runtime_action` hit index as
/// `(row << ACTION_BITS) | action`. Row 0 is Local; rows 1.. are profiles in
/// picker order.
pub const RowAction = enum(u8) {
    expand,
    connect,
    retry,
    disable,
    forget_token,
    edit,
    remove,
    remove_confirm,
    remove_cancel,
    copy_diagnostics,
    set_workspace_default,
    add_connection,
    /// Paired profiles: drop the device reference and credential.
    forget_device,
    /// Paired profiles: start (or repeat) the one-time grant exchange.
    pair_device,
    /// Connect profiles: reopen sign-in and runtime selection.
    choose_runtime,
    /// Open the server setup guide for endpoint/binding/provider fixes.
    show_server_setup,
    /// Present the pending first-contact identity proposal for explicit
    /// review; never a reconnect, so trust is never re-pinned silently.
    review_trust,
    /// Open session with stale/blocked readiness: drop it and re-probe.
    reconnect,
    /// Account actions: `row` is the account index.
    account_sign_in,
    account_refresh,
    account_sign_out,
    /// Link an available account machine: `row` is
    /// `account * connect_accounts.LINK_ROW_STRIDE + machine`.
    link_machine,
};
pub const ACTION_BITS: u6 = 8;

pub fn encodeRowAction(row: usize, action: RowAction) usize {
    return (row << ACTION_BITS) | @backingInt(action);
}

pub const DecodedRowAction = struct { row: usize, action: RowAction };

pub fn decodeRowAction(index: usize) ?DecodedRowAction {
    const raw: usize = index & ((@as(usize, 1) << ACTION_BITS) - 1);
    if (raw >= @typeInfo(RowAction).@"enum".field_names.len) return null;
    return .{ .row = index >> ACTION_BITS, .action = @fromBackingInt(@intCast(raw)) };
}

pub const ReadinessState = enum { idle, loading, loaded, failed, unsupported, not_ready };

const ReadinessRequest = enum { manifest, providers };
const RuntimeFailure = @typeInfo(@FieldType(RuntimeService.Snapshot, "failure")).optional.child;

const ReadinessTicket = struct {
    ticket: RuntimeService.RpcTicket,
    request: ReadinessRequest,
    profile_id: []u8,
    runtime_id: []u8,
    instance_id: []u8,
    generation: u64,

    fn deinit(self: *ReadinessTicket, allocator: std.mem.Allocator) void {
        allocator.free(self.profile_id);
        allocator.free(self.runtime_id);
        allocator.free(self.instance_id);
        self.* = undefined;
    }
};

const ReadinessRetry = struct {
    attempt: u8 = 0,
    retry_at_ms: u64 = 0,

    fn reset(self: *ReadinessRetry) void {
        self.* = .{};
    }

    fn schedule(self: *ReadinessRetry, now_ms: u64) void {
        self.attempt +|= 1;
        self.retry_at_ms = now_ms +| readinessRetryDelayMs(self.attempt);
    }

    fn due(self: ReadinessRetry, now_ms: u64) bool {
        return self.attempt == 0 or now_ms >= self.retry_at_ms;
    }
};

pub const RepositoryRow = struct {
    repository_id: []u8,
    label: []u8,
    /// Runtime-local checkout root reported by the daemon; never a path the
    /// desktop guessed or typed locally.
    root_path: ?[]u8,
    availability: []u8,
    is_default: bool,

    fn deinit(self: *RepositoryRow, allocator: std.mem.Allocator) void {
        allocator.free(self.repository_id);
        allocator.free(self.label);
        if (self.root_path) |value| allocator.free(value);
        allocator.free(self.availability);
        self.* = undefined;
    }
};

pub const ProviderRow = struct {
    /// Stable provider id (`claude`, `codex`, ...); null when unreported.
    provider: ?[]u8 = null,
    label: []u8,
    state: []u8,
    authentication: []u8,
    native_chat: bool,
    terminal_tui: bool,
    mcp: bool,
    lifecycle: bool,
    remediation_label: ?[]u8,
    /// Space-joined command for display only; Settings offers the provider
    /// setup flow (`provider_setup.openForRuntime`) instead of running it.
    remediation_command: ?[]u8,

    fn deinit(self: *ProviderRow, allocator: std.mem.Allocator) void {
        if (self.provider) |value| allocator.free(value);
        allocator.free(self.label);
        allocator.free(self.state);
        allocator.free(self.authentication);
        if (self.remediation_label) |value| allocator.free(value);
        if (self.remediation_command) |value| allocator.free(value);
        self.* = undefined;
    }
};

pub const State = struct {
    wizard_open: bool = false,
    wizard_mode: WizardMode = .add,
    wizard_method: WizardMethod = .ssh,
    wizard_step: WizardStep = .method,
    /// Profile being edited, or the profile just created by the wizard.
    wizard_profile_id: ?[]u8 = null,
    label_storage: [LABEL_CAPACITY + 1:0]u8 = std.mem.zeroes([LABEL_CAPACITY + 1:0]u8),
    label_cursor: usize = 0,
    host_storage: [HOST_CAPACITY + 1:0]u8 = std.mem.zeroes([HOST_CAPACITY + 1:0]u8),
    host_cursor: usize = 0,
    user_storage: [USER_CAPACITY + 1:0]u8 = std.mem.zeroes([USER_CAPACITY + 1:0]u8),
    user_cursor: usize = 0,
    ssh_port_storage: [PORT_CAPACITY + 1:0]u8 = std.mem.zeroes([PORT_CAPACITY + 1:0]u8),
    ssh_port_cursor: usize = 0,
    gateway_port_storage: [PORT_CAPACITY + 1:0]u8 = std.mem.zeroes([PORT_CAPACITY + 1:0]u8),
    gateway_port_cursor: usize = 0,
    grant_id_storage: [GRANT_ID_CAPACITY + 1:0]u8 = std.mem.zeroes([GRANT_ID_CAPACITY + 1:0]u8),
    grant_id_cursor: usize = 0,
    /// One-time pairing code. Rendered masked, wiped with `secureZero` as
    /// soon as the exchange starts or the wizard closes; never logged.
    pairing_code_storage: [PAIRING_CODE_CAPACITY + 1:0]u8 = std.mem.zeroes([PAIRING_CODE_CAPACITY + 1:0]u8),
    pairing_code_cursor: usize = 0,
    device_label_storage: [DEVICE_LABEL_CAPACITY + 1:0]u8 = std.mem.zeroes([DEVICE_LABEL_CAPACITY + 1:0]u8),
    device_label_cursor: usize = 0,
    control_plane_url_storage: [URL_CAPACITY + 1:0]u8 = std.mem.zeroes([URL_CAPACITY + 1:0]u8),
    control_plane_url_cursor: usize = 0,
    /// True once `beginPairing` accepted the grant; the poll advances to
    /// confirmation or reports the failure.
    pairing_exchange_started: bool = false,
    /// Runtime id an agent read over a channel it already trusts (e.g.
    /// `verde-daemon identity` over SSH). A matching exchange is trusted
    /// without the confirm click; a mismatch stops at the confirm step.
    agent_expected_runtime_id_storage: [AGENT_EXPECTED_RUNTIME_ID_CAPACITY]u8 = undefined,
    agent_expected_runtime_id_len: usize = 0,
    /// Live Connect session for the wizard's control-plane step.
    connect_session: ?*connect_client.Session = null,
    connect_phase: connect_client.Phase = .idle,
    connect_failure: ?connect_client.Failure = null,
    connect_login_open: bool = false,
    connect_device_flow_advertised: bool = false,
    connect_issuer: ?[]u8 = null,
    connect_runtimes: std.ArrayList(ConnectRuntimeRow) = .empty,
    connect_runtimes_truncated: usize = 0,
    connect_selected: ?usize = null,
    /// The wizard's session belongs to a Connect account (`accounts`) and is
    /// returned to it, never destroyed, when the wizard lets go.
    connect_session_lent: bool = false,
    /// A single assigned machine was already auto-selected once; a refused
    /// bootstrap must not retry in a loop.
    connect_auto_adopted: bool = false,
    /// One account (and one long-lived session) per Connect control plane.
    accounts: connect_accounts.State = .{},
    wizard_notice_storage: [NOTICE_CAPACITY:0]u8 = std.mem.zeroes([NOTICE_CAPACITY:0]u8),
    /// Remove requires a second explicit click on the same row.
    remove_confirm_profile_id: ?[]u8 = null,
    /// The row whose repository/provider readiness is shown. Null shows
    /// Local's details.
    expanded_profile_id: ?[]u8 = null,
    readiness_profile_id: ?[]u8 = null,
    readiness_runtime_id: ?[]u8 = null,
    readiness_instance_id: ?[]u8 = null,
    readiness_generation: u64 = 0,
    readiness_ticket: ?ReadinessTicket = null,
    manifest_retry: ReadinessRetry = .{},
    providers_retry: ReadinessRetry = .{},
    manifest_state: ReadinessState = .idle,
    providers_state: ReadinessState = .idle,
    /// Stable method-level failures for non-rendering consumers. Transport
    /// failures stay represented by `failed` plus the bounded retry state.
    manifest_failure_reason: ?RuntimeService.FailureReason = null,
    providers_failure_reason: ?RuntimeService.FailureReason = null,
    repositories: std.ArrayList(RepositoryRow) = .empty,
    repositories_truncated: usize = 0,
    providers: std.ArrayList(ProviderRow) = .empty,
    providers_truncated: usize = 0,
    card_notice_storage: [NOTICE_CAPACITY:0]u8 = std.mem.zeroes([NOTICE_CAPACITY:0]u8),
    /// Verde machines found on the tailnet for the method step.
    nearby: nearby_pairing.Discovery = .{},
    /// The pairing request sent to a nearby machine, if any.
    approval: nearby_pairing.Approval = .{},
    approval_last_phase: ?nearby_pairing.ApprovalPhase = null,
    method_focus: ?MethodFocus = null,
    method_focus_visible: bool = false,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.approval.deinit();
        self.nearby.deinit();
        if (self.wizard_profile_id) |value| allocator.free(value);
        if (self.remove_confirm_profile_id) |value| allocator.free(value);
        if (self.expanded_profile_id) |value| allocator.free(value);
        if (self.readiness_profile_id) |value| allocator.free(value);
        if (self.readiness_runtime_id) |value| allocator.free(value);
        if (self.readiness_instance_id) |value| allocator.free(value);
        if (self.readiness_ticket) |*ticket| ticket.deinit(allocator);
        clearReadinessRows(self, allocator);
        self.repositories.deinit(allocator);
        self.providers.deinit(allocator);
        destroyConnectSession(self, allocator);
        self.connect_runtimes.deinit(allocator);
        // After the wizard returned any borrowed session.
        self.accounts.deinit(allocator);
        std.crypto.secureZero(u8, &self.pairing_code_storage);
        self.* = undefined;
    }

    pub fn connectRuntimeAt(self: *const State, index: usize) ?*const ConnectRuntimeRow {
        if (index >= self.connect_runtimes.items.len) return null;
        return &self.connect_runtimes.items[index];
    }

    pub fn wizardNotice(self: *const State) []const u8 {
        return std.mem.sliceTo(self.wizard_notice_storage[0..], 0);
    }

    pub fn cardNotice(self: *const State) []const u8 {
        return std.mem.sliceTo(self.card_notice_storage[0..], 0);
    }

    pub fn fieldValue(self: *const State, field: WizardField) []const u8 {
        return switch (field) {
            .label => std.mem.sliceTo(self.label_storage[0..], 0),
            .host => std.mem.sliceTo(self.host_storage[0..], 0),
            .user => std.mem.sliceTo(self.user_storage[0..], 0),
            .ssh_port => std.mem.sliceTo(self.ssh_port_storage[0..], 0),
            .gateway_port => std.mem.sliceTo(self.gateway_port_storage[0..], 0),
            .grant_id => std.mem.sliceTo(self.grant_id_storage[0..], 0),
            .pairing_code => std.mem.sliceTo(self.pairing_code_storage[0..], 0),
            .device_label => std.mem.sliceTo(self.device_label_storage[0..], 0),
            .control_plane_url => std.mem.sliceTo(self.control_plane_url_storage[0..], 0),
        };
    }

    pub fn fieldBuffer(self: *State, field: WizardField) [:0]u8 {
        return switch (field) {
            .label => self.label_storage[0..self.label_storage.len :0],
            .host => self.host_storage[0..self.host_storage.len :0],
            .user => self.user_storage[0..self.user_storage.len :0],
            .ssh_port => self.ssh_port_storage[0..self.ssh_port_storage.len :0],
            .gateway_port => self.gateway_port_storage[0..self.gateway_port_storage.len :0],
            .grant_id => self.grant_id_storage[0..self.grant_id_storage.len :0],
            .pairing_code => self.pairing_code_storage[0..self.pairing_code_storage.len :0],
            .device_label => self.device_label_storage[0..self.device_label_storage.len :0],
            .control_plane_url => self.control_plane_url_storage[0..self.control_plane_url_storage.len :0],
        };
    }

    pub fn fieldCursor(self: *State, field: WizardField) *usize {
        return switch (field) {
            .label => &self.label_cursor,
            .host => &self.host_cursor,
            .user => &self.user_cursor,
            .ssh_port => &self.ssh_port_cursor,
            .gateway_port => &self.gateway_port_cursor,
            .grant_id => &self.grant_id_cursor,
            .pairing_code => &self.pairing_code_cursor,
            .device_label => &self.device_label_cursor,
            .control_plane_url => &self.control_plane_url_cursor,
        };
    }

    /// Fields visible on the current step, in Tab order.
    pub fn visibleFields(self: *const State) []const WizardField {
        return switch (self.wizard_step) {
            .form => if (self.wizard_method == .pair)
                (if (self.wizard_mode == .add) &.{ .control_plane_url, .label, .device_label } else &.{ .label, .control_plane_url })
            else
                &.{ .label, .host, .user, .ssh_port, .gateway_port },
            .pair_grant => &.{ .grant_id, .pairing_code, .device_label },
            .connect_setup => &.{ .label, .control_plane_url },
            .method, .testing, .pair_confirm, .approval_wait => &.{},
        };
    }

    pub fn isRemoveConfirming(self: *const State, profile_id: []const u8) bool {
        const pending = self.remove_confirm_profile_id orelse return false;
        return std.mem.eql(u8, pending, profile_id);
    }

    pub fn isExpanded(self: *const State, profile_id: ?[]const u8) bool {
        const expanded = self.expanded_profile_id;
        if (profile_id == null) return expanded == null;
        const current = expanded orelse return false;
        return std.mem.eql(u8, current, profile_id.?);
    }
};

/// Validation result for the wizard form. `null` means every field is valid.
pub const ValidationError = struct { field: WizardField, message: []const u8 };

pub fn validateWizardForm(state: *const State) ?ValidationError {
    profile.validateLabel(state.fieldValue(.label)) catch {
        return .{ .field = .label, .message = "Enter a name (1–80 printable characters)." };
    };
    if (state.wizard_method == .pair) {
        if (state.wizard_mode == .add) {
            const link = state.fieldValue(.control_plane_url);
            if (!std.mem.startsWith(u8, link, PAIR_LINK_PREFIX)) {
                return .{ .field = .control_plane_url, .message = "Paste the complete verde://pair link from the runtime." };
            }
            access_protocol.validateDeviceLabel(state.fieldValue(.device_label)) catch {
                return .{ .field = .device_label, .message = "Name this computer (1–128 printable characters); the runtime lists it under this name." };
            };
            return null;
        }
        profile.validateRuntimeHttpsOrigin(std.mem.trim(u8, state.fieldValue(.control_plane_url), &std.ascii.whitespace)) catch {
            return .{ .field = .control_plane_url, .message = "Enter the runtime as https://host[:port] (a Tailscale Serve URL works)." };
        };
        return null;
    }
    profile.validateSshHost(state.fieldValue(.host)) catch {
        return .{ .field = .host, .message = "Enter an SSH alias, hostname, or IP without spaces or shell characters." };
    };
    profile.validateSshUser(state.fieldValue(.user)) catch {
        return .{ .field = .user, .message = "SSH user may contain letters, digits, '_', '-', and '.'." };
    };
    if (parsePort(state.fieldValue(.ssh_port), profile.DEFAULT_SSH_PORT) == null) {
        return .{ .field = .ssh_port, .message = "SSH port must be 1–65535." };
    }
    if (parsePort(state.fieldValue(.gateway_port), profile.DEFAULT_REMOTE_GATEWAY_PORT) == null) {
        return .{ .field = .gateway_port, .message = "Gateway port must be 1–65535." };
    }
    return null;
}

/// Pair step validation against the shared access-protocol rules.
pub fn validatePairGrantForm(state: *const State) ?ValidationError {
    access_protocol.validateGrantId(state.fieldValue(.grant_id)) catch {
        return .{ .field = .grant_id, .message = "Grant id is the 32-character hex id printed by `verde-daemon pair create`." };
    };
    access_protocol.validateSecret(state.fieldValue(.pairing_code)) catch {
        return .{ .field = .pairing_code, .message = "Pairing code is the 64-character hex secret from the same grant." };
    };
    access_protocol.validateDeviceLabel(state.fieldValue(.device_label)) catch {
        return .{ .field = .device_label, .message = "Device label is 1–128 printable characters shown in the runtime's device list." };
    };
    return null;
}

/// Default runtime name for a pair link: the first DNS label of its host, so
/// `https://richetech.tailnet.ts.net` becomes "richetech". IP hosts are kept
/// whole. Null when the link has no usable host. The result lives in `buffer`.
pub fn pairLinkDefaultLabel(link: []const u8, buffer: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, link, PAIR_LINK_PREFIX)) return null;
    const query_end = std.mem.indexOfScalar(u8, link, '#') orelse link.len;
    var fields = std.mem.splitScalar(u8, link[PAIR_LINK_PREFIX.len..query_end], '&');
    const encoded = while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, "host=")) break field["host=".len..];
    } else return null;
    if (encoded.len > buffer.len) return null;
    @memcpy(buffer[0..encoded.len], encoded);
    const origin = std.Uri.percentDecodeInPlace(buffer[0..encoded.len]);
    const uri = std.Uri.parse(origin) catch return null;
    const host = switch (uri.host orelse return null) {
        .raw => |value| value,
        .percent_encoded => |value| value,
    };
    if (host.len == 0) return null;
    const is_ip = std.ascii.isDigit(host[0]) or host[0] == '[';
    const name = if (is_ip) host else host[0 .. std.mem.indexOfScalar(u8, host, '.') orelse host.len];
    profile.validateLabel(name) catch return null;
    return name;
}

/// Fills an empty runtime name from the pasted pair link's host.
fn applyPairLinkDefaultLabel(state: *State) void {
    if (state.fieldValue(.label).len != 0) return;
    var buffer: [URL_CAPACITY]u8 = undefined;
    const name = pairLinkDefaultLabel(state.fieldValue(.control_plane_url), &buffer) orelse return;
    fillZ(&state.label_storage, name);
    state.label_cursor = state.fieldValue(.label).len;
}

/// Prefills the device label (how the runtime lists this computer) with the
/// local hostname. Never overwrites a name the user typed.
fn fillLocalDeviceLabel(state: *State) void {
    if (state.fieldValue(.device_label).len != 0) return;
    if (comptime builtin.os.tag == .windows) return;
    var host_buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = std.posix.gethostname(&host_buffer) catch return;
    access_protocol.validateDeviceLabel(name) catch return;
    fillZ(&state.device_label_storage, name);
    state.device_label_cursor = state.fieldValue(.device_label).len;
}

/// Imports the frozen one-paste Pair URL. The fragment code is copied only to
/// the masked code buffer, then the source link staging buffer is wiped.
pub fn importPairLink(state: *State) !void {
    const link = state.fieldValue(.control_plane_url);
    if (!std.mem.startsWith(u8, link, PAIR_LINK_PREFIX)) return error.InvalidPairLink;
    const hash = std.mem.indexOfScalar(u8, link, '#') orelse return error.InvalidPairLink;
    if (std.mem.indexOfScalarPos(u8, link, hash + 1, '#') != null) return error.InvalidPairLink;
    const query = link[PAIR_LINK_PREFIX.len..hash];
    const fragment = link[hash + 1 ..];
    if (!std.mem.startsWith(u8, fragment, "code=") or std.mem.indexOfScalar(u8, fragment, '&') != null) {
        return error.InvalidPairLink;
    }
    const code = fragment["code=".len..];
    try access_protocol.validateSecret(code);

    var raw_host: ?[]const u8 = null;
    var grant_id: ?[]const u8 = null;
    var fields = std.mem.splitScalar(u8, query, '&');
    while (fields.next()) |field| {
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse return error.InvalidPairLink;
        const name = field[0..eq];
        const value = field[eq + 1 ..];
        if (std.mem.eql(u8, name, "host")) {
            if (raw_host != null) return error.InvalidPairLink;
            raw_host = value;
        } else if (std.mem.eql(u8, name, "grant_id")) {
            if (grant_id != null) return error.InvalidPairLink;
            grant_id = value;
        } else return error.InvalidPairLink;
    }
    const encoded_host = raw_host orelse return error.InvalidPairLink;
    const grant = grant_id orelse return error.InvalidPairLink;
    try access_protocol.validateGrantId(grant);
    if (std.mem.indexOfScalar(u8, encoded_host, '%') == null or
        std.mem.indexOfAny(u8, encoded_host, ":/") != null)
    {
        return error.InvalidPairLink;
    }
    try validatePercentEncoding(encoded_host);
    var host_buffer: [URL_CAPACITY]u8 = undefined;
    if (encoded_host.len > host_buffer.len) return error.InvalidPairLink;
    @memcpy(host_buffer[0..encoded_host.len], encoded_host);
    const host = std.Uri.percentDecodeInPlace(host_buffer[0..encoded_host.len]);
    profile.validateRuntimeHttpsOrigin(host) catch return error.InvalidPairLink;
    const uri = std.Uri.parse(host) catch return error.InvalidPairLink;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidPairLink;
    const path = switch (uri.path) {
        .raw => |value| value,
        .percent_encoded => |value| value,
    };
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidPairLink;

    var grant_copy: [GRANT_ID_CAPACITY]u8 = undefined;
    @memcpy(grant_copy[0..grant.len], grant);
    var code_copy: [PAIRING_CODE_CAPACITY]u8 = undefined;
    defer std.crypto.secureZero(u8, &code_copy);
    @memcpy(code_copy[0..code.len], code);

    // All validation happens before mutation. Once accepted, erase the link
    // (including fragment), then retain only split values in their proper UI
    // buffers; the code buffer is rendered/edited as a secret.
    std.crypto.secureZero(u8, &state.control_plane_url_storage);
    fillZ(&state.control_plane_url_storage, std.mem.trimEnd(u8, host, "/"));
    fillZ(&state.grant_id_storage, grant_copy[0..grant.len]);
    fillZ(&state.pairing_code_storage, code_copy[0..code.len]);
    state.control_plane_url_cursor = state.fieldValue(.control_plane_url).len;
    state.grant_id_cursor = grant.len;
    state.pairing_code_cursor = code.len;
}

fn validatePercentEncoding(value: []const u8) !void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        if (value[index] != '%') continue;
        if (index + 2 >= value.len or !std.ascii.isHex(value[index + 1]) or !std.ascii.isHex(value[index + 2])) {
            return error.InvalidPairLink;
        }
        index += 2;
    }
}

/// Connect step validation: name plus a bare https:// control-plane URL.
pub fn validateConnectForm(state: *const State) ?ValidationError {
    profile.validateLabel(state.fieldValue(.label)) catch {
        return .{ .field = .label, .message = "Enter a name (1–80 printable characters)." };
    };
    const trimmed = std.mem.trim(u8, state.fieldValue(.control_plane_url), &std.ascii.whitespace);
    profile.validateHttpsUrl(trimmed) catch {
        return .{ .field = .control_plane_url, .message = "Enter the control plane as https://host[:port] with no credentials, query, or fragment." };
    };
    return null;
}

/// Empty means the documented default; anything else must be a valid port.
pub fn parsePort(value: []const u8, default: u16) ?u16 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (trimmed.len == 0) return default;
    const port = std.fmt.parseInt(u16, trimmed, 10) catch return null;
    profile.validatePort(port) catch return null;
    return port;
}

/// Port fields accept digits only so paste of "22\n" or "abc" cannot leave an
/// unparseable draft; the shared modal path already strips control bytes.
pub fn filterPortText(text: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte) or n >= out.len) continue;
        out[n] = byte;
        n += 1;
    }
    return out[0..n];
}

pub fn wizardSshInput(state: *const State) profile.SshTunnelInput {
    const user = std.mem.trim(u8, state.fieldValue(.user), &std.ascii.whitespace);
    return .{
        .host = state.fieldValue(.host),
        .user = if (user.len == 0) null else user,
        .port = parsePort(state.fieldValue(.ssh_port), profile.DEFAULT_SSH_PORT) orelse profile.DEFAULT_SSH_PORT,
        .remote_gateway_port = parsePort(state.fieldValue(.gateway_port), profile.DEFAULT_REMOTE_GATEWAY_PORT) orelse profile.DEFAULT_REMOTE_GATEWAY_PORT,
    };
}

// ---------------------------------------------------------------------------
// Wizard lifecycle (self is *AppState)
// ---------------------------------------------------------------------------

/// Opens the wizard for a new runtime at the method chooser. Any prior draft
/// is discarded.
pub fn openRuntimeConnectionWizard(self: anytype) void {
    const rc = &self.runtime_connections;
    resetWizardFields(rc);
    destroyConnectSession(rc, self.allocator);
    setWizardProfileId(self, null);
    rc.wizard_mode = .add;
    rc.wizard_method = .ssh;
    rc.wizard_step = .method;
    rc.wizard_open = true;
    rc.approval.cancel();
    rc.approval_last_phase = null;
    rc.method_focus = null;
    rc.method_focus_visible = false;
    rc.nearby.start();
    setNotice(&rc.wizard_notice_storage, "");
    self.closePaletteRuntimePicker();
    self.closePaletteModelPicker();
    self.closePaletteDirectoryPicker();
    self.closeRunConfigPopover();
    blurWizardField(self);
}

/// Method chooser selection: moves to that method's first input step.
pub fn chooseRuntimeWizardMethod(self: anytype, method: WizardMethod) void {
    const rc = &self.runtime_connections;
    if (!rc.wizard_open or rc.wizard_step != .method) return;
    rc.wizard_method = method;
    setNotice(&rc.wizard_notice_storage, "");
    switch (method) {
        .ssh => {
            rc.wizard_step = .form;
            focusWizardField(self, .label);
        },
        .pair => {
            rc.wizard_step = .form;
            fillLocalDeviceLabel(rc);
            focusWizardField(self, .control_plane_url);
        },
        .connect => {
            rc.wizard_step = .connect_setup;
            if (rc.fieldValue(.control_plane_url).len == 0) {
                fillZ(&rc.control_plane_url_storage, VERDE_CLOUD_URL);
                rc.control_plane_url_cursor = VERDE_CLOUD_URL.len;
            }
            if (rc.fieldValue(.label).len == 0) {
                fillZ(&rc.label_storage, "Verde Cloud");
                rc.label_cursor = rc.fieldValue(.label).len;
            }
            if (wizardTargetsExistingAccount(rc)) {
                setNotice(&rc.wizard_notice_storage, "This control plane is already set up here. Continue to open its account card, or enter a different URL.");
            }
            focusWizardField(self, .label);
        },
    }
    self.markDirty();
}

/// Opens the wizard pre-filled with a saved profile's non-secret fields.
pub fn openRuntimeConnectionEditor(self: anytype, profile_id: []const u8) void {
    const service = self.runtime_service orelse return;
    const configured = service.runtime_manager.profileConst(profile_id) orelse {
        self.setSidebarNotice("That runtime is no longer configured.");
        return;
    };
    const rc = &self.runtime_connections;
    resetWizardFields(rc);
    destroyConnectSession(rc, self.allocator);
    fillZ(&rc.label_storage, configured.label);
    rc.wizard_method = switch (configured.access) {
        .admin_token => .ssh,
        .paired_device => .pair,
        .connect => .connect,
    };
    rc.wizard_step = .form;
    switch (configured.transport) {
        .ssh_tunnel => |ssh| {
            fillZ(&rc.host_storage, ssh.host);
            if (ssh.user) |user| fillZ(&rc.user_storage, user);
            var port_buf: [PORT_CAPACITY]u8 = undefined;
            fillZ(&rc.ssh_port_storage, std.fmt.bufPrint(&port_buf, "{d}", .{ssh.port}) catch "");
            fillZ(&rc.gateway_port_storage, std.fmt.bufPrint(&port_buf, "{d}", .{ssh.remote_gateway_port}) catch "");
        },
        .direct_https => |endpoint| {
            fillZ(&rc.control_plane_url_storage, endpoint.https_url orelse "");
        },
        .connect => {
            fillZ(&rc.control_plane_url_storage, configured.access.connect.control_plane_url);
            rc.wizard_step = .connect_setup;
        },
        .local_socket => {},
    }
    inline for (.{ .label, .host, .user, .ssh_port, .gateway_port, .control_plane_url }) |field| {
        rc.fieldCursor(field).* = rc.fieldValue(field).len;
    }
    setWizardProfileId(self, profile_id);
    rc.wizard_mode = .edit;
    rc.wizard_open = true;
    setNotice(&rc.wizard_notice_storage, "");
    focusWizardField(self, .label);
}

/// Opens the grant step for an existing paired profile (first pairing or a
/// re-pair that replaces the device).
pub fn openRuntimePairing(self: anytype, profile_id: []const u8) void {
    const service = self.runtime_service orelse return;
    const configured = service.runtime_manager.profileConst(profile_id) orelse {
        self.setSidebarNotice("That runtime is no longer configured.");
        return;
    };
    if (configured.access != .paired_device) return;
    const rc = &self.runtime_connections;
    resetWizardFields(rc);
    destroyConnectSession(rc, self.allocator);
    setWizardProfileId(self, profile_id);
    rc.wizard_mode = .edit;
    rc.wizard_method = .pair;
    rc.wizard_open = true;
    enterPairGrantStep(self, if (configured.access.paired_device.isPaired())
        "Re-pairing replaces this device's credential. Revoke the old device on the runtime afterwards."
    else
        "");
    self.closePaletteRuntimePicker();
}

pub fn cancelRuntimeConnectionWizard(self: anytype) void {
    const rc = &self.runtime_connections;
    rc.approval.cancel();
    rc.approval_last_phase = null;
    rc.nearby.abandon();
    rc.method_focus = null;
    abandonWizardPairing(self);
    destroyConnectSession(rc, self.allocator);
    rc.wizard_open = false;
    rc.wizard_step = .method;
    resetWizardFields(rc);
    setWizardProfileId(self, null);
    setNotice(&rc.wizard_notice_storage, "");
    blurWizardField(self);
    self.markDirty();
}

/// Back/Edit button: one step towards the beginning without losing the
/// saved profile.
pub fn runtimeConnectionWizardBack(self: anytype) void {
    const rc = &self.runtime_connections;
    switch (rc.wizard_step) {
        .method => {},
        .form, .connect_setup => {
            if (rc.wizard_mode == .add and rc.wizard_profile_id == null) {
                destroyConnectSession(rc, self.allocator);
                rc.wizard_step = .method;
                setNotice(&rc.wizard_notice_storage, "");
                blurWizardField(self);
            }
        },
        .testing => {
            const profile_id = rc.wizard_profile_id orelse {
                rc.wizard_step = .method;
                return;
            };
            const owned = self.allocator.dupe(u8, profile_id) catch return;
            defer self.allocator.free(owned);
            openRuntimeConnectionEditor(self, owned);
        },
        .pair_grant => {
            abandonWizardPairing(self);
            rc.wizard_step = .testing;
            blurWizardField(self);
        },
        .pair_confirm => {
            // Declining the identity wipes the exchanged credential; the
            // runtime still lists the device until revoked there.
            abandonWizardPairing(self);
            enterPairGrantStep(self, "Pairing canceled. The runtime may still list this device; revoke it there, then mint a new grant.");
        },
        .approval_wait => {
            rc.approval.cancel();
            rc.approval_last_phase = null;
            rc.wizard_step = .method;
            rc.wizard_method = .ssh;
            setNotice(&rc.wizard_notice_storage, "");
            rc.nearby.start();
        },
    }
    self.markDirty();
}

/// Primary button: validates the current step, persists through the shared
/// service, and advances. Never touches a runtime bearer.
pub fn submitRuntimeConnectionWizard(self: anytype) void {
    const rc = &self.runtime_connections;
    if (!rc.wizard_open) return;
    switch (rc.wizard_step) {
        .form => submitEndpointForm(self),
        .pair_grant => submitPairGrant(self),
        .pair_confirm => confirmPairing(self),
        .connect_setup => submitConnectSetup(self),
        .approval_wait => retryNearbyApproval(self),
        .method, .testing => {},
    }
}

fn submitEndpointForm(self: anytype) void {
    const rc = &self.runtime_connections;
    if (rc.wizard_method == .pair and rc.wizard_mode == .add) applyPairLinkDefaultLabel(rc);
    if (validateWizardForm(rc)) |failure| {
        setNotice(&rc.wizard_notice_storage, failure.message);
        focusWizardField(self, failure.field);
        self.markDirty();
        return;
    }
    const service = self.runtime_service orelse {
        setNotice(&rc.wizard_notice_storage, "Runtime service is unavailable.");
        return;
    };
    if (rc.wizard_method == .pair) return submitDirectPairForm(self, service);
    const input: RuntimeService.SshProfileInput = .{
        .label = rc.fieldValue(.label),
        .ssh = wizardSshInput(rc),
    };
    switch (rc.wizard_mode) {
        .add => {
            const id = (if (rc.wizard_method == .pair)
                service.createPairedProfile(self.allocator, input)
            else
                service.createSshProfile(self.allocator, input)) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                log.warn("runtime profile create failed: {s}", .{@errorName(err)});
                self.markDirty();
                return;
            };
            defer self.allocator.free(id);
            self.appendRuntimePickerProfile(id) catch |err| {
                log.warn("runtime picker append failed: {s}", .{@errorName(err)});
            };
            setWizardProfileId(self, id);
            self.syncPaletteRuntimePicker();
            if (rc.wizard_method == .pair) {
                enterPairGrantStep(self, "Saved. Enter the one-time grant from `verde-daemon pair create` on the other machine.");
                self.markDirty();
                return;
            }
            setNotice(&rc.wizard_notice_storage, "Saved. Connect to verify the daemon identity.");
        },
        .edit => {
            const profile_id = rc.wizard_profile_id orelse return;
            const replacement = service.updateSshProfile(profile_id, input) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                log.warn("runtime profile update failed: {s}", .{@errorName(err)});
                self.markDirty();
                return;
            };
            setNotice(&rc.wizard_notice_storage, switch (replacement) {
                .label_only => "Saved.",
                .endpoint_changed => "Endpoint changed: saved trust was cleared and the daemon identity must be verified again.",
            });
            if (replacement == .endpoint_changed) invalidateReadiness(self, profile_id);
        },
    }
    rc.wizard_step = .testing;
    blurWizardField(self);
    self.syncPaletteRuntimePicker();
    self.markDirty();
}

fn submitDirectPairForm(self: anytype, service: *RuntimeService) void {
    const rc = &self.runtime_connections;
    if (rc.wizard_mode == .add) importPairLink(rc) catch {
        setNotice(&rc.wizard_notice_storage, "Paste the complete verde://pair link. Manual host, grant ID, and code entry is available after import.");
        focusWizardField(self, .control_plane_url);
        self.markDirty();
        return;
    };
    const url = std.mem.trim(u8, rc.fieldValue(.control_plane_url), &std.ascii.whitespace);
    switch (rc.wizard_mode) {
        .add => {
            const id = service.createDirectPairedProfile(self.allocator, rc.fieldValue(.label), url) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                log.warn("direct paired runtime profile create failed: {s}", .{@errorName(err)});
                self.markDirty();
                return;
            };
            defer self.allocator.free(id);
            self.appendRuntimePickerProfile(id) catch {};
            setWizardProfileId(self, id);
            self.syncPaletteRuntimePicker();
            enterPairGrantStep(self, "HTTPS endpoint saved. Enter the grant ID and masked one-time code from `verde-daemon pair create`.");
            // The link already carried the grant, code, and device name, so
            // exchange now instead of asking the user to review them again.
            if (validatePairGrantForm(rc) == null) return submitPairGrant(self);
        },
        .edit => {
            const profile_id = rc.wizard_profile_id orelse return;
            const replacement = service.updateDirectPairedProfile(profile_id, rc.fieldValue(.label), url) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                log.warn("direct paired runtime profile update failed: {s}", .{@errorName(err)});
                self.markDirty();
                return;
            };
            if (replacement == .endpoint_changed) invalidateReadiness(self, profile_id);
            rc.wizard_step = .testing;
            setNotice(&rc.wizard_notice_storage, if (replacement == .endpoint_changed)
                "Endpoint changed. The old credential and identity trust were cleared; pair again."
            else
                "Saved.");
        },
    }
    blurWizardField(self);
    self.markDirty();
}

fn enterPairGrantStep(self: anytype, notice: []const u8) void {
    const rc = &self.runtime_connections;
    fillLocalDeviceLabel(rc);
    rc.wizard_step = .pair_grant;
    rc.pairing_exchange_started = false;
    setNotice(&rc.wizard_notice_storage, notice);
    focusWizardField(self, .grant_id);
}

/// Hands the grant to the manager and wipes the local copy of the code.
fn submitPairGrant(self: anytype) void {
    const rc = &self.runtime_connections;
    if (rc.pairing_exchange_started) return;
    if (validatePairGrantForm(rc)) |failure| {
        setNotice(&rc.wizard_notice_storage, failure.message);
        focusWizardField(self, failure.field);
        self.markDirty();
        return;
    }
    const service = self.runtime_service orelse {
        setNotice(&rc.wizard_notice_storage, "Runtime service is unavailable.");
        return;
    };
    const profile_id = rc.wizard_profile_id orelse return;
    service.beginPairing(profile_id, .{
        .grant_id = rc.fieldValue(.grant_id),
        .pairing_token = rc.fieldValue(.pairing_code),
        .device_label = rc.fieldValue(.device_label),
    }, self.runtimeNowMs()) catch |err| {
        setNotice(&rc.wizard_notice_storage, pairingFailureMessage(err));
        log.warn("pairing start failed: {s}", .{@errorName(err)});
        self.markDirty();
        return;
    };
    std.crypto.secureZero(u8, &rc.pairing_code_storage);
    rc.pairing_code_cursor = 0;
    rc.pairing_exchange_started = true;
    invalidateReadiness(self, profile_id);
    setNotice(&rc.wizard_notice_storage, "Exchanging the grant…");
    blurWizardField(self);
    self.markDirty();
}

/// Persists the device reference plus the exchanged identity pin and starts
/// the first authenticated connection.
fn confirmPairing(self: anytype) void {
    const rc = &self.runtime_connections;
    const service = self.runtime_service orelse return;
    const profile_id = rc.wizard_profile_id orelse return;
    const commit = service.commitPairing(profile_id, self.runtimeNowMs()) catch |err| {
        setNotice(&rc.wizard_notice_storage, pairingFailureMessage(err));
        log.warn("pairing commit failed: {s}", .{@errorName(err)});
        self.markDirty();
        return;
    };
    rc.pairing_exchange_started = false;
    rc.wizard_step = .testing;
    setNotice(&rc.wizard_notice_storage, if (commit.durable)
        "Device paired. The credential is stored in the OS keyring by reference; the profile file holds no secret."
    else
        "Device paired for this session only: no OS keyring is available, so you must pair again after relaunch.");
    invalidateReadiness(self, profile_id);
    self.syncPaletteRuntimePicker();
    self.markDirty();
}

fn abandonWizardPairing(self: anytype) void {
    const rc = &self.runtime_connections;
    if (!rc.pairing_exchange_started) return;
    rc.pairing_exchange_started = false;
    const service = self.runtime_service orelse return;
    const profile_id = rc.wizard_profile_id orelse return;
    service.abandonPairing(profile_id) catch |err| {
        log.warn("pairing abandon failed: {s}", .{@errorName(err)});
    };
}

/// Connect step primary action, driven by the session phase: save and
/// discover, sign in, then adopt the selected runtime.
fn submitConnectSetup(self: anytype) void {
    const rc = &self.runtime_connections;
    const service = self.runtime_service orelse {
        setNotice(&rc.wizard_notice_storage, "Runtime service is unavailable.");
        return;
    };
    if (rc.connect_session == null or rc.connect_phase == .failed or rc.connect_phase == .idle) {
        if (validateConnectForm(rc)) |failure| {
            setNotice(&rc.wizard_notice_storage, failure.message);
            focusWizardField(self, failure.field);
            self.markDirty();
            return;
        }
        const url = std.mem.trim(u8, rc.fieldValue(.control_plane_url), &std.ascii.whitespace);
        // One account per control plane: an existing one is focused (with
        // any machines not linked yet) instead of saving a duplicate.
        if (rc.wizard_profile_id == null) {
            if (rc.accounts.accountIndex(url)) |index| {
                if (rc.accounts.accounts.items[index].profile_count > 0) {
                    focusConnectAccount(self, index);
                    return;
                }
            }
        }
        if (rc.wizard_profile_id) |profile_id| {
            const replacement = service.updateConnectProfile(profile_id, rc.fieldValue(.label), url) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                self.markDirty();
                return;
            };
            if (replacement == .endpoint_changed) invalidateReadiness(self, profile_id);
        } else {
            const id = service.createConnectProfile(self.allocator, rc.fieldValue(.label), url) catch |err| {
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                log.warn("connect profile create failed: {s}", .{@errorName(err)});
                self.markDirty();
                return;
            };
            defer self.allocator.free(id);
            self.appendRuntimePickerProfile(id) catch |err| {
                log.warn("runtime picker append failed: {s}", .{@errorName(err)});
            };
            setWizardProfileId(self, id);
            self.syncPaletteRuntimePicker();
        }
        destroyConnectSession(rc, self.allocator);
        if (!borrowAccountSession(self, url, true)) {
            setNotice(&rc.wizard_notice_storage, "Could not start a session for that control plane. Check the URL and try again.");
            self.markDirty();
            return;
        }
        rc.connect_phase = .discovering;
        rc.connect_failure = null;
        setNotice(&rc.wizard_notice_storage, "Saved. Checking the control plane's discovery document…");
        // A signed-in account session already has its machines.
        _ = pollConnectSession(self);
        blurWizardField(self);
        self.markDirty();
        return;
    }
    const session = rc.connect_session.?;
    switch (rc.connect_phase) {
        .discovered => {
            if (session.signIn()) {
                rc.connect_phase = .signing_in;
                setNotice(&rc.wizard_notice_storage, "Opening the system browser for sign-in (PKCE, loopback redirect)…");
            }
        },
        .signed_in => {
            if (session.loadInventory()) rc.connect_phase = .loading_inventory;
        },
        .inventory_loaded => if (rc.connect_runtimes.items.len == 0) {
            // Refresh: an admin may assign a runtime while this dialog is open.
            if (session.loadInventory()) rc.connect_phase = .loading_inventory;
        } else adoptSelectedConnectRuntime(self, service),
        .discovering, .signing_in, .loading_inventory, .bootstrapping, .bootstrap_ready, .idle, .failed => {},
    }
    self.markDirty();
}

fn adoptSelectedConnectRuntime(self: anytype, service: *RuntimeService) void {
    const rc = &self.runtime_connections;
    const profile_id = rc.wizard_profile_id orelse return;
    const index = rc.connect_selected orelse {
        setNotice(&rc.wizard_notice_storage, "Select a linked runtime first.");
        return;
    };
    const row = rc.connectRuntimeAt(index) orelse return;
    if (row.selection_key == null) service.selectConnectRuntime(profile_id, .{
        .link_id = row.link_id,
        .runtime_id = row.runtime_id,
        .instance_id = row.instance_id,
        .https_url = row.https_url,
        .wss_url = row.wss_url,
        .spki_sha256 = row.spki_sha256,
    }) catch |err| {
        setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
        log.warn("connect runtime selection failed: {s}", .{@errorName(err)});
        return;
    };
    const session = rc.connect_session orelse return;
    if (!session.bootstrap(index, rc.fieldValue(.label))) {
        setNotice(&rc.wizard_notice_storage, "Could not start the signed runtime bootstrap. Sign in again and retry.");
        return;
    }
    rc.connect_phase = .bootstrapping;
    setNotice(&rc.wizard_notice_storage, "Requesting a signed grant and creating the runtime-local device…");
    blurWizardField(self);
    self.syncPaletteRuntimePicker();
}

/// Selects one inventory row on the Connect step.
pub fn selectRuntimeWizardConnectRuntime(self: anytype, index: usize) void {
    const rc = &self.runtime_connections;
    if (rc.wizard_step != .connect_setup or rc.connectRuntimeAt(index) == null) return;
    rc.connect_selected = index;
    self.markDirty();
}

/// Middle button: connect/retry on the status step, decline on pairing
/// confirmation, sign out on the Connect step.
pub fn runtimeConnectionWizardConnect(self: anytype) void {
    const rc = &self.runtime_connections;
    switch (rc.wizard_step) {
        .testing => {
            const profile_id = rc.wizard_profile_id orelse return;
            if (self.runtime_service) |service| {
                if (service.runtime_manager.profileConst(profile_id)) |configured| {
                    if (configured.access == .paired_device and !configured.access.paired_device.isPaired()) {
                        enterPairGrantStep(self, "");
                        self.markDirty();
                        return;
                    }
                }
            }
            // The button label comes from the shared recovery mapping, so
            // run that same mapping: Verify/Edit/Show server setup must not
            // silently become a reconnect.
            self.recoverRuntimeProfile(profile_id);
        },
        .pair_confirm => runtimeConnectionWizardBack(self),
        .connect_setup => {
            if (rc.connect_session) |session| {
                session.signOut();
                clearConnectRuntimes(rc, self.allocator);
                rc.connect_phase = .discovered;
                setNotice(&rc.wizard_notice_storage, "Signed out. Local connection authority was cleared.");
            }
        },
        .method, .form, .pair_grant, .approval_wait => {},
    }
    self.markDirty();
}

pub fn focusWizardField(self: anytype, field: WizardField) void {
    self.palette_modal_text_focus = switch (field) {
        .label => .runtime_wizard_label,
        .host => .runtime_wizard_host,
        .user => .runtime_wizard_user,
        .ssh_port => .runtime_wizard_ssh_port,
        .gateway_port => .runtime_wizard_gateway_port,
        .grant_id => .runtime_wizard_grant_id,
        .pairing_code => .runtime_wizard_pairing_code,
        .device_label => .runtime_wizard_device_label,
        .control_plane_url => .runtime_wizard_control_plane_url,
    };
    self.modal_text_selection_anchor = null;
    self.modal_text_drag_active = false;
}

pub fn focusedWizardField(focus: anytype) ?WizardField {
    return switch (focus) {
        .runtime_wizard_label => .label,
        .runtime_wizard_host => .host,
        .runtime_wizard_user => .user,
        .runtime_wizard_ssh_port => .ssh_port,
        .runtime_wizard_gateway_port => .gateway_port,
        .runtime_wizard_grant_id => .grant_id,
        .runtime_wizard_pairing_code => .pairing_code,
        .runtime_wizard_device_label => .device_label,
        .runtime_wizard_control_plane_url => .control_plane_url,
        else => null,
    };
}

/// Tab / Shift+Tab order through the current step's fields.
pub fn cycleWizardField(self: anytype, backwards: bool) void {
    const rc = &self.runtime_connections;
    const fields = rc.visibleFields();
    if (fields.len == 0) return;
    const current = focusedWizardField(self.palette_modal_text_focus);
    var index: ?usize = null;
    if (current) |value| {
        for (fields, 0..) |candidate, position| if (candidate == value) {
            index = position;
        };
    }
    const next = if (index) |position|
        (if (backwards) (position + fields.len - 1) % fields.len else (position + 1) % fields.len)
    else if (backwards) fields.len - 1 else 0;
    focusWizardField(self, fields[next]);
}

fn blurWizardField(self: anytype) void {
    if (focusedWizardField(self.palette_modal_text_focus) == null) return;
    self.palette_modal_text_focus = .none;
    self.modal_text_selection_anchor = null;
    self.modal_text_drag_active = false;
}

// ---------------------------------------------------------------------------
// Agent pairing: the wizard flow driven by the live `runtime.pair` command
// ---------------------------------------------------------------------------

pub const AgentPairRequest = struct {
    /// One-paste `verde://pair` link from `verde-daemon pair create --link-host`.
    link: []const u8,
    /// Name for the other machine; defaults to the link host's first label.
    label: ?[]const u8 = null,
    /// How the runtime lists this computer; defaults to the local hostname.
    device_label: ?[]const u8 = null,
    /// Trust the exchange without the confirm click only if it matches.
    expect_runtime_id: ?[]const u8 = null,
};

pub const AgentPairError = error{
    /// The wizard is mid-flow for something else; never discard the user's draft.
    WizardBusy,
    InvalidRequest,
    /// Validation or profile creation failed; the wizard notice says why.
    PairingNotStarted,
};

/// Runs the Add connection Pair flow for an agent, visibly in the wizard so
/// the user sees what is being paired. Returns the new profile id, owned by
/// the wizard (valid until the wizard changes profile).
pub fn startAgentPairing(self: anytype, request: AgentPairRequest) AgentPairError![]const u8 {
    const rc = &self.runtime_connections;
    if (rc.wizard_open and rc.wizard_step != .method and rc.wizard_step != .testing) return error.WizardBusy;
    if (request.link.len == 0 or request.link.len > URL_CAPACITY) return error.InvalidRequest;
    if (request.label) |label| profile.validateLabel(label) catch return error.InvalidRequest;
    if (request.device_label) |name| access_protocol.validateDeviceLabel(name) catch return error.InvalidRequest;
    if (request.expect_runtime_id) |id| {
        if (id.len == 0 or id.len > AGENT_EXPECTED_RUNTIME_ID_CAPACITY) return error.InvalidRequest;
    }

    openRuntimeConnectionWizard(self);
    rc.wizard_method = .pair;
    rc.wizard_step = .form;
    fillZ(&rc.control_plane_url_storage, request.link);
    if (request.label) |label| fillZ(&rc.label_storage, label);
    if (request.device_label) |name| fillZ(&rc.device_label_storage, name);
    fillLocalDeviceLabel(rc);
    inline for (.{ .label, .device_label, .control_plane_url }) |field| {
        rc.fieldCursor(field).* = rc.fieldValue(field).len;
    }
    if (request.expect_runtime_id) |id| {
        @memcpy(rc.agent_expected_runtime_id_storage[0..id.len], id);
        rc.agent_expected_runtime_id_len = id.len;
    }
    submitEndpointForm(self);
    if (rc.wizard_step != .pair_grant or !rc.pairing_exchange_started) {
        rc.agent_expected_runtime_id_len = 0;
        return error.PairingNotStarted;
    }
    return rc.wizard_profile_id orelse error.PairingNotStarted;
}

/// Progress of a pairing started by `startAgentPairing`, for polling callers.
pub const AgentPairStatus = enum {
    /// The grant is being exchanged.
    exchanging,
    /// Waiting for the user to compare IDs and click Trust and pair.
    awaiting_confirmation,
    /// Paired; the connection is starting or ready.
    paired,
    failed,
    unknown_profile,
};

pub fn agentPairingStatus(self: anytype, profile_id: []const u8) AgentPairStatus {
    const service = self.runtime_service orelse return .unknown_profile;
    const snapshot = service.snapshot(profile_id) orelse return .unknown_profile;
    switch (snapshot.pairing_state) {
        .exchanging => return .exchanging,
        .awaiting_confirmation => return .awaiting_confirmation,
        .none => {},
    }
    if (snapshot.device_credential_held or snapshot.device_id != null) return .paired;
    const rc = &self.runtime_connections;
    const wizard_on_profile = if (rc.wizard_profile_id) |current| std.mem.eql(u8, current, profile_id) else false;
    if (wizard_on_profile and rc.wizard_open and rc.wizard_step == .pair_grant and rc.pairing_exchange_started) return .exchanging;
    return .failed;
}

// ---------------------------------------------------------------------------
// Nearby machines: pairing another computer on the tailnet by approval
// ---------------------------------------------------------------------------

pub fn nearbyMachines(rc: *const State) []const NearbyMachine {
    return rc.nearby.list();
}

pub fn rescanNearbyMachines(self: anytype) void {
    self.runtime_connections.nearby.start();
    self.markDirty();
}

/// "Connect" on a nearby row: ask that machine's owner to approve this
/// computer. Machines with an older Verde fall back to the pairing link form.
pub fn connectNearbyMachine(self: anytype, index: usize) void {
    const rc = &self.runtime_connections;
    if (!rc.wizard_open or rc.wizard_step != .method) return;
    const machines = rc.nearby.list();
    if (index >= machines.len) return;
    const machine = machines[index];
    rc.method_focus = null;
    if (!machine.supports_approval) {
        rc.wizard_method = .pair;
        rc.wizard_step = .form;
        fillLocalDeviceLabel(rc);
        fillZ(&rc.label_storage, machine.name.slice());
        rc.label_cursor = rc.fieldValue(.label).len;
        var buffer: [NOTICE_CAPACITY]u8 = undefined;
        setNotice(&rc.wizard_notice_storage, std.fmt.bufPrint(&buffer, "Update Verde on {s} to connect without a code, or paste a pairing link from it.", .{machine.name.slice()}) catch "");
        focusWizardField(self, .control_plane_url);
        self.markDirty();
        return;
    }
    fillLocalDeviceLabel(rc);
    if (rc.fieldValue(.device_label).len == 0) fillZ(&rc.device_label_storage, "Verde desktop");
    rc.wizard_method = .pair;
    rc.wizard_step = .approval_wait;
    rc.approval_last_phase = null;
    setNotice(&rc.wizard_notice_storage, "");
    rc.approval.start(machine, rc.fieldValue(.device_label)) catch |err| {
        log.warn("nearby pairing request failed to start: {s}", .{@errorName(err)});
        setApprovalNotice(rc, .failed);
    };
    blurWizardField(self);
    self.markDirty();
}

/// Primary button on the waiting step after a denial, expiry, or failure.
fn retryNearbyApproval(self: anytype) void {
    const rc = &self.runtime_connections;
    const view = rc.approval.view();
    if (view) |current| if (current.phase == .sending or current.phase == .waiting or current.phase == .approved) return;
    const machine = rc.approval.machine;
    if (machine.https_url.len == 0) return;
    rc.approval_last_phase = null;
    setNotice(&rc.wizard_notice_storage, "");
    rc.approval.start(machine, rc.fieldValue(.device_label)) catch {
        setApprovalNotice(rc, .failed);
    };
    self.markDirty();
}

/// Whether the waiting step's primary button (Try again) is live.
pub fn nearbyApprovalRetryable(rc: *const State) bool {
    const view = rc.approval.view() orelse return rc.approval.machine.https_url.len != 0;
    return switch (view.phase) {
        .sending, .waiting, .approved => false,
        else => rc.approval.finished(),
    };
}

pub fn nearbyApprovalView(rc: *const State) ?nearby_pairing.Approval.View {
    return rc.approval.view();
}

pub fn nearbyApprovalMachine(rc: *const State) *const NearbyMachine {
    return &rc.approval.machine;
}

/// Advances the waiting step. On approval the profile is created, the grant
/// is exchanged like a pairing link, and the identity the approving machine
/// reported is trusted without a confirm click: the owner approved this
/// computer on that machine itself.
fn pollNearbyApproval(self: anytype) bool {
    const rc = &self.runtime_connections;
    const view = rc.approval.view() orelse return false;
    if (view.phase == .approved) {
        var grant: nearby_pairing.ApprovedGrant = .{};
        defer grant.clear();
        if (!rc.approval.takeGrant(&grant)) return false;
        finishNearbyApproval(self, &grant);
        return true;
    }
    const changed = rc.approval_last_phase != view.phase;
    rc.approval_last_phase = view.phase;
    if (changed and rc.approval.finished()) setApprovalNotice(rc, view.phase);
    return changed;
}

fn finishNearbyApproval(self: anytype, grant: *const nearby_pairing.ApprovedGrant) void {
    const rc = &self.runtime_connections;
    const machine = rc.approval.machine;
    const service = self.runtime_service orelse {
        setNotice(&rc.wizard_notice_storage, "Runtime service is unavailable.");
        return;
    };
    const id = service.createDirectPairedProfile(self.allocator, machine.name.slice(), machine.https_url.slice()) catch |err| {
        setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
        log.warn("nearby paired runtime profile create failed: {s}", .{@errorName(err)});
        self.markDirty();
        return;
    };
    defer self.allocator.free(id);
    self.appendRuntimePickerProfile(id) catch {};
    setWizardProfileId(self, id);
    self.syncPaletteRuntimePicker();
    fillZ(&rc.label_storage, machine.name.slice());
    fillZ(&rc.grant_id_storage, &grant.grant_id);
    fillZ(&rc.pairing_code_storage, &grant.pairing_token);
    const runtime_id = grant.runtime_id.slice();
    @memcpy(rc.agent_expected_runtime_id_storage[0..runtime_id.len], runtime_id);
    rc.agent_expected_runtime_id_len = runtime_id.len;
    rc.wizard_mode = .add;
    enterPairGrantStep(self, "");
    submitPairGrant(self);
    if (!rc.pairing_exchange_started) rc.agent_expected_runtime_id_len = 0;
    self.markDirty();
}

fn setApprovalNotice(rc: *State, phase: nearby_pairing.ApprovalPhase) void {
    const name = rc.approval.machine.name.slice();
    var buffer: [NOTICE_CAPACITY]u8 = undefined;
    const text: []const u8 = switch (phase) {
        .sending, .waiting, .approved => "",
        .denied => std.fmt.bufPrint(&buffer, "{s} declined the request.", .{name}) catch "",
        .expired => std.fmt.bufPrint(&buffer, "No one approved the request on {s} in time. Try again.", .{name}) catch "",
        .rate_limited => std.fmt.bufPrint(&buffer, "{s} is limiting pairing requests. Wait a few minutes, then try again.", .{name}) catch "",
        .refused => std.fmt.bufPrint(&buffer, "{s} can't take requests from this computer. Sign both into the same Tailscale account, or use a pairing link.", .{name}) catch "",
        .failed => std.fmt.bufPrint(&buffer, "Couldn't reach {s}. Check that it is online with Remote access on, then try again.", .{name}) catch "",
    };
    setNotice(&rc.wizard_notice_storage, text);
}

/// Method-step Tab stops: nearby rows, Refresh, then the method cards in
/// display order.
pub fn cycleMethodFocus(self: anytype, backwards: bool) void {
    const rc = &self.runtime_connections;
    var stops: [nearby_pairing.MAX_NEARBY + METHOD_DISPLAY_ORDER.len + 1]MethodFocus = undefined;
    var count: usize = 0;
    for (0..rc.nearby.list().len) |index| {
        stops[count] = .{ .nearby = index };
        count += 1;
    }
    stops[count] = .rescan;
    count += 1;
    for (METHOD_DISPLAY_ORDER) |method| {
        stops[count] = .{ .method = method };
        count += 1;
    }
    var position: ?usize = null;
    if (rc.method_focus) |focus| {
        for (stops[0..count], 0..) |stop, index| {
            if (methodFocusEql(stop, focus)) position = index;
        }
    }
    const next = if (position) |index|
        (if (backwards) (index + count - 1) % count else (index + 1) % count)
    else if (backwards) count - 1 else 0;
    rc.method_focus = stops[next];
    rc.method_focus_visible = true;
    self.markDirty();
}

/// Enter/Space on the focused method-step control runs its click action.
pub fn activateMethodFocus(self: anytype) void {
    const rc = &self.runtime_connections;
    const focus = rc.method_focus orelse return;
    switch (focus) {
        .nearby => |index| connectNearbyMachine(self, index),
        .rescan => rescanNearbyMachines(self),
        .method => |method| chooseRuntimeWizardMethod(self, method),
    }
}

pub fn methodFocusEql(a: MethodFocus, b: MethodFocus) bool {
    return switch (a) {
        .nearby => |index| b == .nearby and b.nearby == index,
        .method => |method| b == .method and b.method == method,
        .rescan => b == .rescan,
    };
}

/// Display name for a Connect inventory row: the host's first label
/// (`richetech` for https://richetech.tail1.ts.net), never ids or hashes.
pub fn runtimeNameFromUrl(url: []const u8) []const u8 {
    const without_scheme = if (std.mem.indexOf(u8, url, "://")) |index| url[index + 3 ..] else url;
    const host_end = std.mem.indexOfAny(u8, without_scheme, ":/") orelse without_scheme.len;
    const host = without_scheme[0..host_end];
    const dot = std.mem.indexOfScalar(u8, host, '.') orelse host.len;
    return if (dot == 0) host else host[0..dot];
}

// ---------------------------------------------------------------------------
// Wizard polling: pairing exchange progress and the Connect session
// ---------------------------------------------------------------------------

/// Advances the open wizard from background progress. Returns true on change.
pub fn pollRuntimeConnectionWizard(self: anytype) bool {
    const rc = &self.runtime_connections;
    const accounts_changed = pollConnectAccounts(self);
    if (!rc.wizard_open) return accounts_changed;
    const wizard_changed = switch (rc.wizard_step) {
        .pair_grant => pollPairingExchange(self),
        .connect_setup => pollConnectSession(self),
        .method => rc.nearby.poll(),
        .approval_wait => pollNearbyApproval(self),
        else => false,
    };
    return accounts_changed or wizard_changed;
}

fn pollPairingExchange(self: anytype) bool {
    const rc = &self.runtime_connections;
    if (!rc.pairing_exchange_started) return false;
    const service = self.runtime_service orelse return false;
    const profile_id = rc.wizard_profile_id orelse return false;
    const snapshot = service.snapshot(profile_id) orelse return false;
    if (snapshot.pairing_state == .awaiting_confirmation) {
        if (rc.agent_expected_runtime_id_len != 0) {
            const expected = rc.agent_expected_runtime_id_storage[0..rc.agent_expected_runtime_id_len];
            const result = service.pairingResult(profile_id);
            const matches = if (result) |value| std.mem.eql(u8, value.runtime_id, expected) else false;
            rc.agent_expected_runtime_id_len = 0;
            if (matches) {
                confirmPairing(self);
                return true;
            }
            rc.wizard_step = .pair_confirm;
            setNotice(&rc.wizard_notice_storage, "This runtime ID does not match the one the agent read from the host. Do not trust it unless you can explain the difference.");
            blurWizardField(self);
            return true;
        }
        rc.wizard_step = .pair_confirm;
        setNotice(&rc.wizard_notice_storage, "");
        blurWizardField(self);
        return true;
    }
    if (snapshot.phase == .disabled or snapshot.phase == .failed) {
        rc.pairing_exchange_started = false;
        setNotice(&rc.wizard_notice_storage, if (snapshot.failure) |failure| pairingSnapshotFailureMessage(failure) else "The exchange stopped before completing. Try again.");
        focusWizardField(self, .grant_id);
        return true;
    }
    return false;
}

fn pollConnectSession(self: anytype) bool {
    const rc = &self.runtime_connections;
    const session = rc.connect_session orelse return false;
    const snapshot = session.poll();
    var changed = snapshot.phase != rc.connect_phase or snapshot.failure != rc.connect_failure or snapshot.login_url_open != rc.connect_login_open;
    rc.connect_phase = snapshot.phase;
    rc.connect_failure = snapshot.failure;
    rc.connect_login_open = snapshot.login_url_open;
    rc.connect_device_flow_advertised = snapshot.device_flow_advertised;
    if (snapshot.phase == .bootstrap_ready) {
        if (session.takeBootstrapResult()) |owned_result| {
            var result = owned_result;
            defer result.deinit();
            const service = self.runtime_service orelse return changed;
            const profile_id = rc.wizard_profile_id orelse return changed;
            if (result.selection) |selection| {
                service.selectConnectRuntime(profile_id, .{
                    .link_id = selection.link_id,
                    .runtime_id = result.runtime_id,
                    .instance_id = result.instance_id,
                    .https_url = selection.https_url,
                    .wss_url = selection.wss_url,
                    .spki_sha256 = selection.spki_sha256,
                }) catch |err| {
                    destroyConnectSession(rc, self.allocator);
                    rc.connect_phase = .failed;
                    setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                    return true;
                };
            }
            const committed = service.commitConnectBootstrap(profile_id, .{
                .runtime_id = result.runtime_id,
                .instance_id = result.instance_id,
                .device_id = result.device_id,
                .device_credential = result.device_credential,
            }, self.runtimeNowMs()) catch |err| {
                destroyConnectSession(rc, self.allocator);
                rc.connect_phase = .failed;
                rc.connect_failure = null;
                setNotice(&rc.wizard_notice_storage, saveFailureMessage(err));
                return true;
            };
            destroyConnectSession(rc, self.allocator);
            invalidateReadiness(self, profile_id);
            rc.wizard_step = .testing;
            setNotice(&rc.wizard_notice_storage, if (committed.durable) BOOTSTRAP_SAVED_NOTICE else BOOTSTRAP_MEMORY_NOTICE);
            blurWizardField(self);
            self.syncPaletteRuntimePicker();
            return true;
        }
    }
    if (!optionalStringsEqual(rc.connect_issuer, snapshot.issuer)) {
        if (rc.connect_issuer) |value| self.allocator.free(value);
        rc.connect_issuer = if (snapshot.issuer) |value| self.allocator.dupe(u8, value) catch null else null;
        changed = true;
    }
    if (!connectRowsEqual(rc.connect_runtimes.items, snapshot.runtimes) or snapshot.runtimes_truncated != rc.connect_runtimes_truncated) {
        clearConnectRuntimes(rc, self.allocator);
        for (snapshot.runtimes) |row| {
            const copy = ConnectRuntimeRow.clone(self.allocator, row) catch break;
            rc.connect_runtimes.append(self.allocator, copy) catch {
                var owned = copy;
                owned.deinit(self.allocator);
                break;
            };
        }
        rc.connect_runtimes_truncated = snapshot.runtimes_truncated;
        if (rc.connect_runtimes.items.len == 1) rc.connect_selected = 0;
        changed = true;
    }
    // First sign-in with exactly one assigned machine: select and connect it
    // without another click. Only once, so a refusal does not loop.
    if (shouldAutoAdopt(rc, snapshot.phase)) {
        if (self.runtime_service) |service| {
            rc.connect_auto_adopted = true;
            adoptSelectedConnectRuntime(self, service);
            return true;
        }
    }
    if (changed) {
        if (snapshot.failure) |failure| {
            setNotice(&rc.wizard_notice_storage, failure.message());
        } else switch (snapshot.phase) {
            .discovered => setNotice(&rc.wizard_notice_storage, "Control plane ready. Sign in with its identity provider to list your authorized runtimes."),
            .signed_in => {
                // Inventory needs no further user input; fetch it right away.
                if (session.loadInventory()) rc.connect_phase = .loading_inventory;
                setNotice(&rc.wizard_notice_storage, "Signed in. Loading authorized runtimes…");
            },
            .inventory_loaded => setNotice(&rc.wizard_notice_storage, if (rc.connect_runtimes.items.len == 0)
                "Ask a team admin to assign a ready runtime to this account, then choose Refresh."
            else
                "Select the machine to connect first. The account's other machines appear on its card in Settings."),
            .bootstrapping => setNotice(&rc.wizard_notice_storage, "Requesting and consuming the signed Connect bootstrap…"),
            .bootstrap_ready => {},
            .signing_in => {},
            .discovering, .loading_inventory, .idle, .failed => {},
        }
    }
    return changed;
}

// ---------------------------------------------------------------------------
// Connect accounts (one card and one session per control plane)
// ---------------------------------------------------------------------------

/// `connect_accounts` host over AppState: Connect profiles in picker order,
/// persisted through the shared runtime service.
fn AccountHost(comptime App: type) type {
    return struct {
        const Host = @This();
        app: App,
        allocator: std.mem.Allocator,

        pub fn profileCount(host: *Host) usize {
            return host.app.runtime_picker_profiles.items.len;
        }

        pub fn profileAt(host: *Host, index: usize) ?connect_accounts.ProfileRef {
            if (index >= host.app.runtime_picker_profiles.items.len) return null;
            const service = host.app.runtime_service orelse return null;
            const id = host.app.runtime_picker_profiles.items[index].profile_id;
            const configured = service.runtime_manager.profileConst(id) orelse return null;
            const link = switch (configured.access) {
                .connect => |value| value,
                else => return null,
            };
            const https_url: ?[]const u8 = switch (configured.transport) {
                .connect => |endpoint| endpoint.https_url,
                else => null,
            };
            return .{
                .profile_id = id,
                .label = configured.label,
                .control_plane_url = link.control_plane_url,
                .runtime_id = configured.expected_runtime_id,
                .https_url = https_url,
            };
        }

        pub fn createSession(host: *Host, url: []const u8) !*connect_client.Session {
            return host.app.createRuntimeConnectSession(url);
        }

        pub fn createMachineProfile(host: *Host, label: []const u8, url: []const u8) ![]u8 {
            const service = host.app.runtime_service orelse return error.RuntimeServiceUnavailable;
            const id = try service.createConnectProfile(host.allocator, label, url);
            errdefer host.allocator.free(id);
            try host.app.appendRuntimePickerProfile(id);
            return id;
        }

        pub fn selectMachine(host: *Host, profile_id: []const u8, selection: connect_accounts.Selection) !void {
            const service = host.app.runtime_service orelse return error.RuntimeServiceUnavailable;
            try service.selectConnectRuntime(profile_id, .{
                .link_id = selection.link_id,
                .runtime_id = selection.runtime_id,
                .instance_id = selection.instance_id,
                .https_url = selection.https_url,
                .wss_url = selection.wss_url,
                .spki_sha256 = selection.spki_sha256,
            });
        }

        pub fn commitMachine(host: *Host, profile_id: []const u8, commit: connect_accounts.Commit) !bool {
            const service = host.app.runtime_service orelse return error.RuntimeServiceUnavailable;
            const committed = try service.commitConnectBootstrap(profile_id, .{
                .runtime_id = commit.runtime_id,
                .instance_id = commit.instance_id,
                .device_id = commit.device_id,
                .device_credential = commit.device_credential,
            }, host.app.runtimeNowMs());
            invalidateReadiness(host.app, profile_id);
            return committed.durable;
        }

        pub fn removeMachineProfile(host: *Host, profile_id: []const u8) void {
            if (host.app.runtime_service) |service| {
                _ = service.removeProfile(profile_id) catch |err| log.warn("connect account cleanup failed: {s}", .{@errorName(err)});
            }
            host.app.removeRuntimePickerProfile(profile_id);
            host.app.syncPaletteRuntimePicker();
        }

        pub fn machineLinked(host: *Host, profile_id: []const u8, thread_id: ?[]const u8) void {
            host.app.syncPaletteRuntimePicker();
            const wanted = thread_id orelse return;
            // Only the draft that asked; the user may have moved on.
            const current = host.app.currentThreadOrNull() orelse return;
            if (!std.mem.eql(u8, current.local_thread_id, wanted)) return;
            host.app.selectCurrentThreadRuntimeProfile(profile_id);
        }

        pub fn notice(host: *Host, text: []const u8) void {
            setNotice(&host.app.runtime_connections.card_notice_storage, text);
        }
    };
}

fn accountHost(self: anytype) AccountHost(@TypeOf(self)) {
    return .{ .app = self, .allocator = self.allocator };
}

/// Polls every account session; refreshes the picker when its account rows
/// or labels moved. Returns true on any visible change.
fn pollConnectAccounts(self: anytype) bool {
    const rc = &self.runtime_connections;
    if (self.runtime_service == null) return false;
    var host = accountHost(self);
    const before = rc.accounts.signature;
    const changed = connect_accounts.poll(&host, &rc.accounts);
    if (rc.accounts.signature != before) self.syncPaletteRuntimePicker();
    return changed;
}

/// Gives the wizard the account's session for `url` (creating the account
/// and session when needed). Returns false when no session is available.
fn borrowAccountSession(self: anytype, url: []const u8, retry_failed: bool) bool {
    const rc = &self.runtime_connections;
    var host = accountHost(self);
    const index = connect_accounts.ensureAccount(self.allocator, &rc.accounts, url) orelse return false;
    const account = &rc.accounts.accounts.items[index];
    if (retry_failed and (account.session_unavailable or account.phase == .failed or account.phase == .idle)) {
        _ = connect_accounts.retry(&host, &rc.accounts, index);
    }
    const session = connect_accounts.lendSession(&host, &rc.accounts, url) orelse return false;
    rc.connect_session = session;
    rc.connect_session_lent = true;
    rc.connect_phase = .idle;
    rc.connect_failure = null;
    return true;
}

/// The add wizard's control-plane URL names an account that already has
/// machines here, so its primary action opens that account instead.
pub fn wizardTargetsExistingAccount(rc: *const State) bool {
    if (rc.wizard_mode != .add or rc.wizard_profile_id != null) return false;
    const url = std.mem.trim(u8, rc.fieldValue(.control_plane_url), &std.ascii.whitespace);
    const index = rc.accounts.accountIndex(url) orelse return false;
    return rc.accounts.accounts.items[index].profile_count > 0;
}

fn shouldAutoAdopt(rc: *const State, phase: connect_client.Phase) bool {
    return phase == .inventory_loaded and rc.wizard_open and rc.wizard_step == .connect_setup and
        rc.wizard_mode == .add and rc.wizard_profile_id != null and !rc.connect_auto_adopted and
        rc.connect_failure == null and rc.connect_runtimes.items.len == 1;
}

/// Closes the wizard and shows the existing account's card instead of a
/// duplicate connection, refreshing its machines.
fn focusConnectAccount(self: anytype, index: usize) void {
    const rc = &self.runtime_connections;
    cancelRuntimeConnectionWizard(self);
    var host = accountHost(self);
    _ = connect_accounts.refresh(&host, &rc.accounts, index);
    rc.accounts.focus_account = index;
    const account = &rc.accounts.accounts.items[index];
    var buffer: [NOTICE_CAPACITY]u8 = undefined;
    const text = if (account.signedIn())
        std.fmt.bufPrint(&buffer, "You're already signed in to {s}. Machines not connected here yet are listed with Connect.", .{account.title()}) catch ""
    else
        std.fmt.bufPrint(&buffer, "{s} is already set up here. Sign in on its card to see all of its machines.", .{account.title()}) catch "";
    setNotice(&rc.card_notice_storage, text);
    self.openSettingsToCategory(.connections);
    self.markDirty();
}

fn applyAccountAction(self: anytype, decoded: DecodedRowAction) void {
    const rc = &self.runtime_connections;
    var host = accountHost(self);
    switch (decoded.action) {
        .account_sign_in => {
            if (connect_accounts.signIn(&host, &rc.accounts, decoded.row)) {
                setNotice(&rc.card_notice_storage, "Opening the system browser for sign-in\u{2026}");
            }
        },
        .account_refresh => _ = connect_accounts.refresh(&host, &rc.accounts, decoded.row),
        .account_sign_out => {
            if (connect_accounts.signOut(&host, &rc.accounts, decoded.row)) {
                setNotice(&rc.card_notice_storage, "Signed out. Connected machines keep their device credentials and reconnect after the next sign-in.");
            }
        },
        .link_machine => {
            const account = decoded.row / connect_accounts.LINK_ROW_STRIDE;
            const machine = decoded.row % connect_accounts.LINK_ROW_STRIDE;
            _ = connect_accounts.linkMachine(&host, &rc.accounts, account, machine, null);
        },
        else => {},
    }
}

/// Composer picker row for an account machine that is not linked yet: link
/// it, then select it for the current draft.
pub fn linkAvailableMachineFromPicker(self: anytype, available_index: usize) void {
    const rc = &self.runtime_connections;
    const entry = rc.accounts.availableAt(available_index) orelse return;
    var host = accountHost(self);
    const thread_id = self.currentThread().local_thread_id;
    if (connect_accounts.linkMachine(&host, &rc.accounts, entry.account, entry.machine, thread_id)) {
        self.setSidebarNotice("Connecting that machine to this desktop\u{2026} The chat will use it once it is ready.");
    } else {
        self.setSidebarNotice(rc.cardNotice());
    }
}

/// UI copy of one inventory row so rendering never borrows worker memory.
pub const ConnectRuntimeRow = struct {
    selection_key: ?[]u8 = null,
    link_id: []u8,
    runtime_id: []u8,
    instance_id: []u8,
    https_url: []u8,
    wss_url: []u8,
    spki_sha256: []u8,
    /// Control-plane display name, when the inventory supplies one.
    label: ?[]u8 = null,

    fn clone(allocator: std.mem.Allocator, row: connect_client.RuntimeRow) !ConnectRuntimeRow {
        var out: ConnectRuntimeRow = undefined;
        out.selection_key = if (row.selection_key) |key| try allocator.dupe(u8, key) else null;
        errdefer if (out.selection_key) |key| allocator.free(key);
        out.link_id = try allocator.dupe(u8, row.link_id);
        errdefer allocator.free(out.link_id);
        out.runtime_id = try allocator.dupe(u8, row.runtime_id);
        errdefer allocator.free(out.runtime_id);
        out.instance_id = try allocator.dupe(u8, row.instance_id);
        errdefer allocator.free(out.instance_id);
        out.https_url = try allocator.dupe(u8, row.https_url);
        errdefer allocator.free(out.https_url);
        out.wss_url = try allocator.dupe(u8, row.wss_url);
        errdefer allocator.free(out.wss_url);
        out.spki_sha256 = try allocator.dupe(u8, row.spki_sha256);
        errdefer allocator.free(out.spki_sha256);
        out.label = if (row.label) |value| try allocator.dupe(u8, value) else null;
        return out;
    }

    /// Name shown in the wizard list: the inventory label, else the host.
    pub fn name(self: *const ConnectRuntimeRow) []const u8 {
        return self.label orelse runtimeNameFromUrl(self.https_url);
    }

    fn deinit(self: *ConnectRuntimeRow, allocator: std.mem.Allocator) void {
        if (self.selection_key) |key| allocator.free(key);
        if (self.label) |value| allocator.free(value);
        allocator.free(self.link_id);
        allocator.free(self.runtime_id);
        allocator.free(self.instance_id);
        allocator.free(self.https_url);
        allocator.free(self.wss_url);
        allocator.free(self.spki_sha256);
        self.* = undefined;
    }
};

fn connectRowsEqual(previous: []const ConnectRuntimeRow, current: []const connect_client.RuntimeRow) bool {
    if (previous.len != current.len) return false;
    for (previous, current) |old, fresh| {
        if (!optionalStringsEqual(old.selection_key, fresh.selection_key) or
            !optionalStringsEqual(old.label, fresh.label) or
            !std.mem.eql(u8, old.link_id, fresh.link_id) or
            !std.mem.eql(u8, old.runtime_id, fresh.runtime_id) or
            !std.mem.eql(u8, old.instance_id, fresh.instance_id) or
            !std.mem.eql(u8, old.https_url, fresh.https_url) or
            !std.mem.eql(u8, old.wss_url, fresh.wss_url) or
            !std.mem.eql(u8, old.spki_sha256, fresh.spki_sha256)) return false;
    }
    return true;
}

fn clearConnectRuntimes(rc: *State, allocator: std.mem.Allocator) void {
    for (rc.connect_runtimes.items) |*row| row.deinit(allocator);
    rc.connect_runtimes.clearRetainingCapacity();
    rc.connect_runtimes_truncated = 0;
    rc.connect_selected = null;
}

fn destroyConnectSession(rc: *State, allocator: std.mem.Allocator) void {
    if (rc.connect_session) |session| {
        // An account's session outlives the wizard; only an unowned one ends.
        const returned = rc.connect_session_lent and connect_accounts.returnSession(&rc.accounts, session.controlPlaneUrl(), session);
        if (!returned) session.destroy();
    }
    rc.connect_session = null;
    rc.connect_session_lent = false;
    rc.connect_auto_adopted = false;
    rc.connect_phase = .idle;
    rc.connect_failure = null;
    rc.connect_login_open = false;
    rc.connect_device_flow_advertised = false;
    if (rc.connect_issuer) |value| allocator.free(value);
    rc.connect_issuer = null;
    clearConnectRuntimes(rc, allocator);
}

fn optionalStringsEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

// ---------------------------------------------------------------------------
// Row actions
// ---------------------------------------------------------------------------

/// Applies one encoded settings-card action. Row 0 is Local.
pub fn applyRuntimeRowAction(self: anytype, index: usize) void {
    const decoded = decodeRowAction(index) orelse return;
    const rc = &self.runtime_connections;
    if (decoded.action == .add_connection) {
        openRuntimeConnectionWizard(self);
        return;
    }
    switch (decoded.action) {
        .account_sign_in, .account_refresh, .account_sign_out, .link_machine => {
            applyAccountAction(self, decoded);
            self.markDirty();
            return;
        },
        else => {},
    }
    if (decoded.row == 0) {
        switch (decoded.action) {
            .expand => setExpandedProfile(self, null),
            .set_workspace_default => self.useLocalAsWorkspaceRuntimeDefault(),
            else => {},
        }
        self.markDirty();
        return;
    }
    const profile_index = decoded.row - 1;
    if (profile_index >= self.runtime_picker_profiles.items.len) return;
    // Copy: actions below may mutate the profile list.
    const profile_id = self.allocator.dupe(u8, self.runtime_picker_profiles.items[profile_index].profile_id) catch return;
    defer self.allocator.free(profile_id);
    const service = self.runtime_service orelse return;
    const now_ms = self.runtimeNowMs();

    if (decoded.action != .remove_confirm and decoded.action != .remove) clearRemoveConfirm(self);
    switch (decoded.action) {
        .expand => setExpandedProfile(self, profile_id),
        .connect, .retry => self.connectRuntimeProfileFromPicker(profile_id),
        .review_trust => self.reviewRuntimeIdentity(profile_id),
        .reconnect => self.reconnectRuntimeProfile(profile_id),
        .disable => {
            service.disable(profile_id) catch |err| {
                log.warn("runtime disable failed: {s}", .{@errorName(err)});
                setNotice(&rc.card_notice_storage, "Could not disable that runtime.");
            };
            invalidateReadiness(self, profile_id);
        },
        .forget_token => {
            const clean = self.revokeRuntimeProfileCredential(profile_id);
            invalidateReadiness(self, profile_id);
            setNotice(&rc.card_notice_storage, if (clean)
                "Credential forgotten. It was never written to disk."
            else
                "Credential forgotten; connection cleanup will finish in the background.");
        },
        .edit => openRuntimeConnectionEditor(self, profile_id),
        .forget_device => {
            const held = service.forgetDevice(profile_id) catch |err| {
                log.warn("forget device failed: {s}", .{@errorName(err)});
                setNotice(&rc.card_notice_storage, if (err == error.CredentialStoreUnavailable)
                    "Could not delete the keyring credential. The paired-device reference was kept; unlock the keyring and retry."
                else
                    "Could not forget the paired device.");
                return;
            };
            invalidateReadiness(self, profile_id);
            self.syncPaletteRuntimePicker();
            setNotice(&rc.card_notice_storage, if (held)
                "Device forgotten and its credential deleted here. Revoke the device on the runtime to finish."
            else
                "Device reference forgotten. Revoke the device on the runtime to finish.");
        },
        .pair_device => openRuntimePairing(self, profile_id),
        .choose_runtime => openRuntimeConnectionEditor(self, profile_id),
        .remove => {
            if (rc.remove_confirm_profile_id) |pending| self.allocator.free(pending);
            rc.remove_confirm_profile_id = self.allocator.dupe(u8, profile_id) catch null;
        },
        .remove_cancel => clearRemoveConfirm(self),
        .remove_confirm => {
            if (!rc.isRemoveConfirming(profile_id)) return;
            clearRemoveConfirm(self);
            _ = service.removeProfile(profile_id) catch |err| {
                log.warn("runtime remove failed: {s}", .{@errorName(err)});
                setNotice(&rc.card_notice_storage, if (err == error.CredentialStoreUnavailable)
                    "Could not delete the keyring credential, so the runtime was kept. Unlock the keyring and retry."
                else
                    "Could not remove that runtime.");
                return;
            };
            if (rc.isExpanded(profile_id)) setExpandedProfile(self, null);
            invalidateReadiness(self, profile_id);
            self.removeRuntimePickerProfile(profile_id);
            self.syncPaletteRuntimePicker();
            setNotice(&rc.card_notice_storage, "Runtime removed. Chats already pinned to it stay locked and show as unavailable.");
        },
        .show_server_setup => self.openRuntimeServerSetupGuide(),
        .copy_diagnostics => {
            const text = redactedDiagnosticsAlloc(self, profile_id) catch |err| {
                log.warn("runtime diagnostics failed: {s}", .{@errorName(err)});
                setNotice(&rc.card_notice_storage, "Could not build diagnostics.");
                return;
            };
            defer self.allocator.free(text);
            setNotice(&rc.card_notice_storage, if (self.setClipboardText(text))
                "Redacted diagnostics copied (no credential material)."
            else
                "Could not access the clipboard.");
        },
        .set_workspace_default => {
            const workspace_id = self.currentWorkspaceIdForRuntimeDefault() orelse return;
            self.persistWorkspaceRuntimeDefault(workspace_id, profile_id) catch |err| {
                log.warn("workspace runtime default failed: {s}", .{@errorName(err)});
                setNotice(&rc.card_notice_storage, "Could not save the workspace default.");
                return;
            };
            setNotice(&rc.card_notice_storage, "Future chats in this workspace will use this runtime. Existing drafts and started chats are unchanged.");
        },
        .add_connection, .account_sign_in, .account_refresh, .account_sign_out, .link_machine => unreachable,
    }
    _ = now_ms;
    self.markDirty();
}

fn clearRemoveConfirm(self: anytype) void {
    const rc = &self.runtime_connections;
    if (rc.remove_confirm_profile_id) |pending| self.allocator.free(pending);
    rc.remove_confirm_profile_id = null;
}

fn setExpandedProfile(self: anytype, profile_id: ?[]const u8) void {
    const rc = &self.runtime_connections;
    if (rc.expanded_profile_id) |current| self.allocator.free(current);
    rc.expanded_profile_id = if (profile_id) |value| self.allocator.dupe(u8, value) catch null else null;
}

// ---------------------------------------------------------------------------
// Readiness (repository bindings + provider inventory) over existing RPCs
// ---------------------------------------------------------------------------

/// Include the UI's method-level readiness results without exposing response bodies.
pub fn redactedDiagnosticsAlloc(self: anytype, profile_id: []const u8) ![]u8 {
    const service = self.runtime_service orelse return error.RuntimeServiceUnavailable;
    const base = try service.redactedDiagnosticsAlloc(self.allocator, profile_id);
    defer self.allocator.free(base);
    const snapshot = service.snapshot(profile_id) orelse return error.UnknownRuntimeProfile;
    return appendReadinessDiagnostics(self.allocator, base, &self.runtime_connections, snapshot);
}

fn appendReadinessDiagnostics(allocator: std.mem.Allocator, base: []const u8, rc: *const State, snapshot: anytype) ![]u8 {
    const runtime = snapshot.runtime orelse return allocator.dupe(u8, base);
    // Cached results belong only to the selected profile and currently verified
    // runtime identity. Identity changes reset the controller generation.
    if (snapshot.phase != .ready or
        !std.mem.eql(u8, rc.readiness_profile_id orelse "", snapshot.profile_id) or
        !std.mem.eql(u8, rc.readiness_runtime_id orelse "", runtime.runtime_id) or
        !std.mem.eql(u8, rc.readiness_instance_id orelse "", runtime.instance_id)) return allocator.dupe(u8, base);
    return std.fmt.allocPrint(allocator, "{s}readiness_generation: {d}\nrepository_manifest_state: {s}\nrepository_manifest_failure_reason: {s}\nproviders_state: {s}\nproviders_failure_reason: {s}\n", .{
        base,
        rc.readiness_generation,
        @tagName(rc.manifest_state),
        if (rc.manifest_failure_reason) |reason| @tagName(reason) else "none",
        @tagName(rc.providers_state),
        if (rc.providers_failure_reason) |reason| @tagName(reason) else "none",
    });
}

/// Advances readiness for the expanded runtime. Starts RPCs when the runtime
/// is execution-ready and drains finished tickets. Returns true on change.
pub fn pollRuntimeConnectionsReadiness(self: anytype) bool {
    const rc = &self.runtime_connections;
    const service = self.runtime_service orelse return false;
    const now_ms = self.runtimeNowMs();
    var changed = false;

    if (!self.settings_controller.modal_visible or rc.expanded_profile_id == null) {
        if (rc.readiness_profile_id != null) {
            resetReadiness(self);
            changed = true;
        }
        return drainReadinessTicket(self, service, null) or changed;
    }

    const profile_id = rc.expanded_profile_id.?;
    if (rc.readiness_profile_id == null or !std.mem.eql(u8, rc.readiness_profile_id.?, profile_id)) {
        resetReadiness(self);
        rc.readiness_profile_id = self.allocator.dupe(u8, profile_id) catch return false;
        changed = true;
    }

    const snapshot = service.snapshot(profile_id) orelse
        return drainReadinessTicket(self, service, null) or changed;
    if (!snapshot.execution_ready) {
        changed = markReadinessNotReady(self) or changed;
        return drainReadinessTicket(self, service, null) or changed;
    }

    const runtime = snapshot.runtime orelse {
        changed = markReadinessNotReady(self) or changed;
        return drainReadinessTicket(self, service, null) or changed;
    };
    changed = adoptReadinessIdentity(self, runtime.runtime_id, runtime.instance_id) or changed;
    if (rc.readiness_runtime_id == null or rc.readiness_instance_id == null) return changed;

    // A ticket always drains before another starts. Its bound profile,
    // identity pair, and controller generation decide whether it may mutate
    // the selected profile; stale results are consumed and discarded.
    changed = drainReadinessTicket(self, service, snapshot) or changed;
    if (rc.readiness_ticket != null) return changed;
    if (rc.readiness_runtime_id == null or rc.readiness_instance_id == null) return changed;

    if (readinessNextRequest(rc, now_ms) == .manifest) {
        if (!snapshot.repository_manifest_capable) {
            rc.manifest_state = .unsupported;
            rc.manifest_failure_reason = null;
            rc.manifest_retry.reset();
        } else if (self.currentWorkspaceIdForRuntimeDefault()) |workspace_id| {
            startReadinessRequest(self, service, .manifest, profile_id, runtime.runtime_id, runtime.instance_id, .{
                .workspace_id = workspace_id,
            }) catch |err| {
                log.warn("repository manifest rpc start failed: {s}", .{@errorName(err)});
                rc.manifest_state = .failed;
                rc.manifest_failure_reason = null;
                rc.manifest_retry.schedule(now_ms);
                return true;
            };
            rc.manifest_state = .loading;
            rc.manifest_failure_reason = null;
            return true;
        } else {
            rc.manifest_state = .failed;
            rc.manifest_failure_reason = .workspace_binding_missing;
            rc.manifest_retry.reset();
        }
        changed = true;
    }

    if (readinessNextRequest(rc, now_ms) == .providers) {
        startReadinessRequest(self, service, .providers, profile_id, runtime.runtime_id, runtime.instance_id, struct {}{}) catch |err| {
            log.warn("provider status rpc start failed: {s}", .{@errorName(err)});
            rc.providers_state = .failed;
            rc.providers_failure_reason = null;
            rc.providers_retry.schedule(now_ms);
            return true;
        };
        rc.providers_state = .loading;
        rc.providers_failure_reason = null;
        return true;
    }
    return changed;
}

fn startReadinessRequest(
    self: anytype,
    service: *RuntimeService,
    request: ReadinessRequest,
    profile_id: []const u8,
    runtime_id: []const u8,
    instance_id: []const u8,
    params: anytype,
) !void {
    const owned_profile_id = try self.allocator.dupe(u8, profile_id);
    errdefer self.allocator.free(owned_profile_id);
    const owned_runtime_id = try self.allocator.dupe(u8, runtime_id);
    errdefer self.allocator.free(owned_runtime_id);
    const owned_instance_id = try self.allocator.dupe(u8, instance_id);
    errdefer self.allocator.free(owned_instance_id);
    const method = switch (request) {
        .manifest => "workspace.repository.manifest.get",
        .providers => "providers.status",
    };
    const ticket = try service.beginRpc(profile_id, method, params);
    self.runtime_connections.readiness_ticket = .{
        .ticket = ticket,
        .request = request,
        .profile_id = owned_profile_id,
        .runtime_id = owned_runtime_id,
        .instance_id = owned_instance_id,
        .generation = self.runtime_connections.readiness_generation,
    };
}

fn drainReadinessTicket(
    self: anytype,
    service: *RuntimeService,
    snapshot: ?RuntimeService.Snapshot,
) bool {
    const rc = &self.runtime_connections;
    const current = rc.readiness_ticket orelse return false;
    const maybe_result = service.takeRpcResult(current.ticket) catch |err| {
        log.warn("runtime readiness rpc take failed: {s}", .{@errorName(err)});
        var dropped = rc.readiness_ticket.?;
        rc.readiness_ticket = null;
        const applies = readinessTicketMatches(dropped, rc, snapshot);
        const request = dropped.request;
        dropped.deinit(self.allocator);
        if (applies) scheduleReadinessRetry(rc, request, self.runtimeNowMs());
        return true;
    };
    if (maybe_result == null) return false;

    var result = maybe_result.?;
    defer result.deinit();
    var completed = rc.readiness_ticket.?;
    rc.readiness_ticket = null;
    defer completed.deinit(self.allocator);
    if (!readinessTicketMatches(completed, rc, snapshot)) return true;

    switch (result) {
        .response => |response| applyReadinessResponse(self, completed.request, response, completed.runtime_id),
        .failed => |failure| applyReadinessChannelFailure(rc, completed.request, failure, self.runtimeNowMs()),
        .canceled => restartReadinessGeneration(self),
    }
    return true;
}

/// Drops cached readiness for a profile whose generation or endpoint changed.
pub fn invalidateReadiness(self: anytype, profile_id: []const u8) void {
    const rc = &self.runtime_connections;
    const current = rc.readiness_profile_id orelse return;
    if (!std.mem.eql(u8, current, profile_id)) return;
    restartReadinessGeneration(self);
}

fn resetReadiness(self: anytype) void {
    const rc = &self.runtime_connections;
    rc.readiness_generation +%= 1;
    if (rc.readiness_profile_id) |value| self.allocator.free(value);
    rc.readiness_profile_id = null;
    clearReadinessIdentity(rc, self.allocator);
    clearReadinessRows(rc, self.allocator);
    resetReadinessProgress(rc, .idle);
}

fn restartReadinessGeneration(self: anytype) void {
    const rc = &self.runtime_connections;
    rc.readiness_generation +%= 1;
    clearReadinessIdentity(rc, self.allocator);
    clearReadinessRows(rc, self.allocator);
    resetReadinessProgress(rc, .idle);
}

fn markReadinessNotReady(self: anytype) bool {
    const rc = &self.runtime_connections;
    if (rc.manifest_state == .not_ready and rc.providers_state == .not_ready and
        rc.readiness_runtime_id == null and rc.readiness_instance_id == null)
    {
        return false;
    }
    rc.readiness_generation +%= 1;
    clearReadinessIdentity(rc, self.allocator);
    clearReadinessRows(rc, self.allocator);
    resetReadinessProgress(rc, .not_ready);
    return true;
}

fn adoptReadinessIdentity(self: anytype, runtime_id: []const u8, instance_id: []const u8) bool {
    const rc = &self.runtime_connections;
    if (rc.readiness_runtime_id) |current_runtime| {
        if (rc.readiness_instance_id) |current_instance| {
            if (std.mem.eql(u8, current_runtime, runtime_id) and
                std.mem.eql(u8, current_instance, instance_id)) return false;
        }
        restartReadinessGeneration(self);
    }
    const owned_runtime = self.allocator.dupe(u8, runtime_id) catch return false;
    const owned_instance = self.allocator.dupe(u8, instance_id) catch {
        self.allocator.free(owned_runtime);
        return false;
    };
    rc.readiness_runtime_id = owned_runtime;
    rc.readiness_instance_id = owned_instance;
    if (rc.manifest_state == .not_ready and rc.providers_state == .not_ready) {
        resetReadinessProgress(rc, .idle);
    }
    return true;
}

fn clearReadinessIdentity(rc: *State, allocator: std.mem.Allocator) void {
    if (rc.readiness_runtime_id) |value| allocator.free(value);
    if (rc.readiness_instance_id) |value| allocator.free(value);
    rc.readiness_runtime_id = null;
    rc.readiness_instance_id = null;
}

fn resetReadinessProgress(rc: *State, state: ReadinessState) void {
    rc.manifest_state = state;
    rc.providers_state = state;
    rc.manifest_failure_reason = null;
    rc.providers_failure_reason = null;
    rc.manifest_retry.reset();
    rc.providers_retry.reset();
}

fn applyReadinessResponse(
    self: anytype,
    request: ReadinessRequest,
    response: anytype,
    runtime_id: []const u8,
) void {
    const rc = &self.runtime_connections;
    if (response.failure_reason) |reason| {
        // The reason alone is often `.unknown`; keep the remote error (no
        // payload data, bounded) so a failing readiness call is diagnosable.
        log.warn("runtime readiness {s} failed: {s} response={s}", .{
            @tagName(request),
            @tagName(reason),
            response.json[0..@min(response.json.len, 400)],
        });
        if (readinessFailureReasonTransient(reason)) {
            scheduleReadinessRetry(rc, request, self.runtimeNowMs());
            switch (request) {
                .manifest => rc.manifest_failure_reason = reason,
                .providers => rc.providers_failure_reason = reason,
            }
            return;
        }
        switch (request) {
            .manifest => {
                rc.manifest_state = .failed;
                rc.manifest_failure_reason = reason;
                rc.manifest_retry.reset();
            },
            .providers => {
                rc.providers_state = .failed;
                rc.providers_failure_reason = reason;
                rc.providers_retry.reset();
            },
        }
        return;
    }
    switch (request) {
        .manifest => {
            parseManifest(self, response.json, runtime_id) catch |err| {
                log.warn("repository manifest parse failed: {s}", .{@errorName(err)});
                rc.manifest_state = .failed;
                rc.manifest_failure_reason = null;
                rc.manifest_retry.reset();
                return;
            };
            rc.manifest_state = .loaded;
            rc.manifest_failure_reason = null;
            rc.manifest_retry.reset();
        },
        .providers => {
            parseProviders(self, response.json) catch |err| {
                log.warn("provider status parse failed: {s}", .{@errorName(err)});
                rc.providers_state = .failed;
                rc.providers_failure_reason = null;
                rc.providers_retry.reset();
                return;
            };
            rc.providers_state = .loaded;
            rc.providers_failure_reason = null;
            rc.providers_retry.reset();
        },
    }
}

fn readinessFailureReasonTransient(reason: RuntimeService.FailureReason) bool {
    return reason == .transport_offline or reason == .server_unavailable;
}

fn scheduleReadinessRetry(rc: *State, request: ReadinessRequest, now_ms: u64) void {
    switch (request) {
        .manifest => {
            rc.manifest_state = .failed;
            rc.manifest_failure_reason = null;
            rc.manifest_retry.schedule(now_ms);
        },
        .providers => {
            rc.providers_state = .failed;
            rc.providers_failure_reason = null;
            rc.providers_retry.schedule(now_ms);
        },
    }
}

fn applyReadinessChannelFailure(
    rc: *State,
    request: ReadinessRequest,
    failure: RuntimeFailure,
    now_ms: u64,
) void {
    const transient = switch (failure) {
        .network, .tunnel_readiness, .tunnel_wait, .tunnel_exited => true,
        .missing_credential,
        .unsupported_transport,
        .no_loopback_port,
        .tunnel_spawn,
        .authentication,
        .permission_denied,
        .identity,
        .protocol,
        .resource,
        .pairing_rejected,
        .rate_limited,
        => false,
    };
    if (transient) return scheduleReadinessRetry(rc, request, now_ms);
    switch (request) {
        .manifest => {
            rc.manifest_state = .failed;
            rc.manifest_failure_reason = null;
            rc.manifest_retry.reset();
        },
        .providers => {
            rc.providers_state = .failed;
            rc.providers_failure_reason = null;
            rc.providers_retry.reset();
        },
    }
}

fn readinessTicketMatches(
    ticket: ReadinessTicket,
    rc: *const State,
    snapshot: ?RuntimeService.Snapshot,
) bool {
    const profile_id = rc.readiness_profile_id orelse return false;
    const runtime_id = rc.readiness_runtime_id orelse return false;
    const instance_id = rc.readiness_instance_id orelse return false;
    const live = snapshot orelse return false;
    const live_runtime = live.runtime orelse return false;
    return readinessIdentityMatches(
        ticket.generation,
        ticket.profile_id,
        ticket.runtime_id,
        ticket.instance_id,
        rc.readiness_generation,
        profile_id,
        runtime_id,
        instance_id,
        live_runtime.runtime_id,
        live_runtime.instance_id,
    );
}

fn readinessIdentityMatches(
    ticket_generation: u64,
    ticket_profile_id: []const u8,
    ticket_runtime_id: []const u8,
    ticket_instance_id: []const u8,
    current_generation: u64,
    current_profile_id: []const u8,
    current_runtime_id: []const u8,
    current_instance_id: []const u8,
    live_runtime_id: []const u8,
    live_instance_id: []const u8,
) bool {
    return ticket_generation == current_generation and
        std.mem.eql(u8, ticket_profile_id, current_profile_id) and
        std.mem.eql(u8, ticket_runtime_id, current_runtime_id) and
        std.mem.eql(u8, ticket_instance_id, current_instance_id) and
        std.mem.eql(u8, ticket_runtime_id, live_runtime_id) and
        std.mem.eql(u8, ticket_instance_id, live_instance_id);
}

fn manifestFinished(state: ReadinessState) bool {
    return state == .loaded or state == .failed or state == .unsupported;
}

/// Pure sequencing seam: the provider inventory cannot start until the
/// manifest lane is terminal, and either lane waits for its bounded retry.
fn readinessNextRequest(rc: *const State, now_ms: u64) ?ReadinessRequest {
    if (rc.manifest_state == .idle or rc.manifest_state == .not_ready) return .manifest;
    if (rc.manifest_state == .failed and rc.manifest_retry.attempt != 0) {
        return if (rc.manifest_retry.due(now_ms)) .manifest else null;
    }
    if (!manifestFinished(rc.manifest_state)) return null;
    if (readinessMayStart(rc.providers_state, rc.providers_retry, now_ms)) return .providers;
    return null;
}

fn readinessMayStart(state: ReadinessState, retry: ReadinessRetry, now_ms: u64) bool {
    return state == .idle or state == .not_ready or (state == .failed and retry.attempt != 0 and retry.due(now_ms));
}

fn readinessRetryDelayMs(attempt: u8) u64 {
    const exponent: u6 = @intCast(@min(attempt -| 1, 4));
    return @min(@as(u64, 250) << exponent, 4_000);
}

fn clearReadinessRows(rc: *State, allocator: std.mem.Allocator) void {
    for (rc.repositories.items) |*row| row.deinit(allocator);
    rc.repositories.clearRetainingCapacity();
    for (rc.providers.items) |*row| row.deinit(allocator);
    rc.providers.clearRetainingCapacity();
    rc.repositories_truncated = 0;
    rc.providers_truncated = 0;
}

fn parseManifest(self: anytype, json: []const u8, runtime_id: []const u8) !void {
    const rc = &self.runtime_connections;
    var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, json, .{});
    defer parsed.deinit();
    const result = try jsonRpcResult(parsed.value);
    if (result != .object) return error.InvalidDaemonResponse;
    const default_id = stringField(result.object, "default_repository_id") orelse "";
    const repositories = result.object.get("repositories") orelse return error.InvalidDaemonResponse;
    if (repositories != .array) return error.InvalidDaemonResponse;
    clearReadinessRows(rc, self.allocator);
    for (repositories.array.items) |item| {
        if (item != .object) continue;
        if (rc.repositories.items.len >= MAX_READINESS_ROWS) {
            rc.repositories_truncated += 1;
            continue;
        }
        const repository_id = stringField(item.object, "repository_id") orelse continue;
        const label = stringField(item.object, "label") orelse repository_id;
        var root_path: ?[]const u8 = null;
        var availability: []const u8 = "unbound";
        if (item.object.get("bindings")) |bindings| {
            if (bindings == .array) for (bindings.array.items) |binding| {
                if (binding != .object) continue;
                const binding_runtime = stringField(binding.object, "runtime_id") orelse continue;
                if (!std.mem.eql(u8, binding_runtime, runtime_id)) continue;
                root_path = stringField(binding.object, "root_path");
                availability = stringField(binding.object, "availability") orelse "available";
                break;
            };
        }
        var row: RepositoryRow = .{
            .repository_id = try self.allocator.dupe(u8, repository_id),
            .label = undefined,
            .root_path = null,
            .availability = undefined,
            .is_default = std.mem.eql(u8, repository_id, default_id),
        };
        errdefer self.allocator.free(row.repository_id);
        row.label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(row.label);
        row.availability = try self.allocator.dupe(u8, availability);
        errdefer self.allocator.free(row.availability);
        if (root_path) |value| row.root_path = try self.allocator.dupe(u8, value);
        try rc.repositories.append(self.allocator, row);
    }
}

fn parseProviders(self: anytype, json: []const u8) !void {
    const rc = &self.runtime_connections;
    var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, json, .{});
    defer parsed.deinit();
    const result = try jsonRpcResult(parsed.value);
    if (result != .object) return error.InvalidDaemonResponse;
    const providers = result.object.get("providers") orelse return error.InvalidDaemonResponse;
    if (providers != .array) return error.InvalidDaemonResponse;
    for (rc.providers.items) |*row| row.deinit(self.allocator);
    rc.providers.clearRetainingCapacity();
    rc.providers_truncated = 0;
    for (providers.array.items) |item| {
        if (item != .object) continue;
        if (rc.providers.items.len >= MAX_READINESS_ROWS) {
            rc.providers_truncated += 1;
            continue;
        }
        const label = stringField(item.object, "label") orelse stringField(item.object, "provider") orelse continue;
        var row: ProviderRow = .{
            .label = try self.allocator.dupe(u8, label),
            .state = undefined,
            .authentication = undefined,
            .native_chat = false,
            .terminal_tui = false,
            .mcp = false,
            .lifecycle = false,
            .remediation_label = null,
            .remediation_command = null,
        };
        errdefer self.allocator.free(row.label);
        row.state = try self.allocator.dupe(u8, stringField(item.object, "state") orelse "unknown");
        errdefer self.allocator.free(row.state);
        row.authentication = try self.allocator.dupe(u8, stringField(item.object, "authentication") orelse "unknown");
        errdefer self.allocator.free(row.authentication);
        if (item.object.get("surfaces")) |surfaces| if (surfaces == .object) {
            row.native_chat = boolField(surfaces.object, "native_chat");
            row.terminal_tui = boolField(surfaces.object, "terminal_tui");
            row.mcp = boolField(surfaces.object, "mcp");
            row.lifecycle = boolField(surfaces.object, "lifecycle");
        };
        if (item.object.get("remediation")) |remediation| if (remediation == .object) {
            if (stringField(remediation.object, "label")) |value| row.remediation_label = try self.allocator.dupe(u8, value);
            if (remediation.object.get("command")) |command| if (command == .array) {
                row.remediation_command = try joinStrings(self.allocator, command.array.items);
            };
        };
        errdefer if (row.remediation_label) |value| self.allocator.free(value);
        errdefer if (row.remediation_command) |value| self.allocator.free(value);
        if (stringField(item.object, "provider")) |value| row.provider = try self.allocator.dupe(u8, value);
        errdefer if (row.provider) |value| self.allocator.free(value);
        try rc.providers.append(self.allocator, row);
    }
}

fn joinStrings(allocator: std.mem.Allocator, items: []const std.json.Value) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var wrote = false;
    for (items) |item| {
        if (item != .string) continue;
        if (wrote) try out.writer.writeByte(' ');
        try out.writer.writeAll(item.string);
        wrote = true;
    }
    if (!wrote) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

fn jsonRpcResult(value: std.json.Value) !std.json.Value {
    if (value != .object) return error.InvalidDaemonResponse;
    if (value.object.get("error")) |_| return error.DaemonRequestFailed;
    return value.object.get("result") orelse return error.InvalidDaemonResponse;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn boolField(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn saveFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidProfileLabel => "Enter a name (1–80 printable characters).",
        error.InvalidSshHost => "Enter an SSH alias, hostname, or IP without spaces or shell characters.",
        error.InvalidSshUser => "SSH user may contain letters, digits, '_', '-', and '.'.",
        error.InvalidPort => "Ports must be 1–65535.",
        error.InvalidUrl, error.UrlTooLong => "Enter the control plane as https://host[:port] with no credentials, query, or fragment.",
        error.TooManyProfiles => "The runtime list is full (64).",
        error.UnknownRuntimeProfile => "That runtime no longer exists in the profile store.",
        error.ProfileAccessMismatch => "That runtime uses a different access method.",
        error.CredentialStoreUnavailable => "Could not delete the old keyring credential. The existing runtime settings were kept; unlock the keyring and retry.",
        error.CredentialCleanupIncomplete => "The profile could not be saved, and keyring rollback was incomplete. Retry pairing to replace the staged credential, then remove or forget the runtime if needed.",
        error.WouldBlock, error.Locked => "Another Verde process is editing runtimes. Try again.",
        error.NotDir, error.AccessDenied, error.ReadOnlyFileSystem => "Could not write runtime profiles in Verde's config directory. Check that ~/.config/verde points to a writable directory.",
        error.NoSpaceLeft, error.DiskQuota => "Could not save the runtime profile. Free some disk space and try again.",
        else => "Could not save the runtime profile.",
    };
}

fn pairingFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidGrantId, error.InvalidAccessSecret, error.DeviceLabelRequired, error.DeviceLabelTooLong, error.InvalidDeviceLabel => "Check the grant id, pairing code, and device label.",
        error.UnsupportedRuntimeTransport => "Pairing is available for SSH-forwarded and Direct / Tailnet runtimes.",
        error.ProfileAccessMismatch => "That runtime uses a different access method.",
        error.PairingNotConfirmed, error.PairingGrantMissing => "The exchange has not completed yet.",
        error.PairingIdentityMismatch => "The runtime's identity differs from the saved pin. Forget the device or edit the connection before re-pairing.",
        error.MissingRuntimeCredential => "The exchanged credential was lost. Pair again with a new grant.",
        error.CredentialCleanupIncomplete => "The profile could not be saved, and keyring rollback was incomplete. Retry pairing to replace the staged credential.",
        error.UnknownRuntimeProfile => "That runtime no longer exists in the profile store.",
        error.WouldBlock, error.Locked => "Another Verde process is editing runtimes. Try again.",
        else => "Pairing could not be started.",
    };
}

fn pairingSnapshotFailureMessage(failure: @import("../runtime/manager.zig").Failure) []const u8 {
    return switch (failure) {
        .pairing_rejected => "The runtime refused this grant (expired, revoked, or already used). Mint a new one with `verde-daemon pair create`.",
        .rate_limited => "The runtime is rate limiting pairing from this device. Wait a minute, then try again.",
        .identity => "The exchanged runtime identity does not match the saved pin. Edit the connection or forget the device before re-pairing.",
        .network, .no_loopback_port, .tunnel_spawn, .tunnel_readiness, .tunnel_wait, .tunnel_exited => "The SSH forward to the runtime failed. Check the host, user, and gateway port.",
        .authentication => "The runtime rejected the exchanged device credential.",
        .permission_denied => "This device does not have permission for that action on the runtime.",
        .protocol => "The runtime answered with an invalid pairing response.",
        .resource => "Out of memory while pairing.",
        .missing_credential => "Pairing needs a valid grant or saved device credential.",
        .unsupported_transport => "Pairing needs an SSH relay or Direct / Tailnet HTTPS runtime.",
    };
}

fn resetWizardFields(rc: *State) void {
    @memset(&rc.label_storage, 0);
    @memset(&rc.host_storage, 0);
    @memset(&rc.user_storage, 0);
    @memset(&rc.ssh_port_storage, 0);
    @memset(&rc.gateway_port_storage, 0);
    @memset(&rc.grant_id_storage, 0);
    std.crypto.secureZero(u8, &rc.pairing_code_storage);
    @memset(&rc.device_label_storage, 0);
    // In Direct add mode this buffer may still contain the self-contained
    // Pair link fragment, so clear it as secret staging on every exit/reset.
    std.crypto.secureZero(u8, &rc.control_plane_url_storage);
    rc.label_cursor = 0;
    rc.host_cursor = 0;
    rc.user_cursor = 0;
    rc.ssh_port_cursor = 0;
    rc.gateway_port_cursor = 0;
    rc.grant_id_cursor = 0;
    rc.pairing_code_cursor = 0;
    rc.device_label_cursor = 0;
    rc.control_plane_url_cursor = 0;
    rc.pairing_exchange_started = false;
    rc.agent_expected_runtime_id_len = 0;
}

fn setWizardProfileId(self: anytype, profile_id: ?[]const u8) void {
    const rc = &self.runtime_connections;
    const next = if (profile_id) |value| self.allocator.dupe(u8, value) catch null else null;
    if (rc.wizard_profile_id) |current| self.allocator.free(current);
    rc.wizard_profile_id = next;
}

fn fillZ(storage: anytype, value: []const u8) void {
    @memset(storage, 0);
    const len = @min(value.len, storage.len - 1);
    @memcpy(storage[0..len], value[0..len]);
}

fn setNotice(storage: *[NOTICE_CAPACITY:0]u8, value: []const u8) void {
    fillZ(storage, value);
}

pub fn setCardNotice(self: anytype, value: []const u8) void {
    setNotice(&self.runtime_connections.card_notice_storage, value);
}

// ---------------------------------------------------------------------------
// Tests: pure state/validation seams with no AppState dependency
// ---------------------------------------------------------------------------

test "the add wizard auto-connects only a single machine, once, on first sign-in" {
    var rc: State = .{};
    rc.wizard_open = true;
    rc.wizard_step = .connect_setup;
    rc.wizard_mode = .add;
    try std.testing.expect(!shouldAutoAdopt(&rc, .inventory_loaded));
    var id_buffer = "profile-0123456789abcdef0123456789abcdef".*;
    rc.wizard_profile_id = &id_buffer;
    defer rc.wizard_profile_id = null;
    var row_fields = [_]u8{'x'};
    try rc.connect_runtimes.append(std.testing.allocator, .{ .link_id = &row_fields, .runtime_id = &row_fields, .instance_id = &row_fields, .https_url = &row_fields, .wss_url = &row_fields, .spki_sha256 = &row_fields });
    defer rc.connect_runtimes.deinit(std.testing.allocator);
    try std.testing.expect(shouldAutoAdopt(&rc, .inventory_loaded));
    try std.testing.expect(!shouldAutoAdopt(&rc, .loading_inventory));
    rc.connect_auto_adopted = true;
    try std.testing.expect(!shouldAutoAdopt(&rc, .inventory_loaded));
    rc.connect_auto_adopted = false;
    rc.connect_failure = .bootstrap_rejected;
    try std.testing.expect(!shouldAutoAdopt(&rc, .inventory_loaded));
    rc.connect_failure = null;
    try rc.connect_runtimes.append(std.testing.allocator, rc.connect_runtimes.items[0]);
    try std.testing.expect(!shouldAutoAdopt(&rc, .inventory_loaded));
}

test "readiness state machine serializes manifest before providers" {
    var rc: State = .{};
    try std.testing.expectEqual(ReadinessRequest.manifest, readinessNextRequest(&rc, 0).?);

    rc.manifest_state = .loading;
    try std.testing.expect(readinessNextRequest(&rc, 0) == null);

    rc.manifest_state = .loaded;
    try std.testing.expectEqual(ReadinessRequest.providers, readinessNextRequest(&rc, 0).?);
    rc.providers_state = .loading;
    try std.testing.expect(readinessNextRequest(&rc, 0) == null);

    // A typed terminal manifest error still permits the independent provider
    // inventory, while a transport failure waits for its retry deadline.
    rc.manifest_state = .failed;
    rc.manifest_failure_reason = .workspace_binding_missing;
    rc.providers_state = .idle;
    try std.testing.expectEqual(ReadinessRequest.providers, readinessNextRequest(&rc, 0).?);
    rc.manifest_failure_reason = null;
    rc.manifest_retry.schedule(1_000);
    try std.testing.expect(readinessNextRequest(&rc, 1_249) == null);
    try std.testing.expectEqual(ReadinessRequest.manifest, readinessNextRequest(&rc, 1_250).?);
}

test "row action encoding round-trips every action for the last profile row and account machines" {
    inline for (@typeInfo(RowAction).@"enum".field_values) |field_value| {
        const action: RowAction = @fromBackingInt(@intCast(field_value));
        const decoded = decodeRowAction(encodeRowAction(profile.MAX_PROFILES, action)).?;
        try std.testing.expectEqual(profile.MAX_PROFILES, decoded.row);
        try std.testing.expectEqual(action, decoded.action);
    }
    const machine_row = 2 * connect_accounts.LINK_ROW_STRIDE + 5;
    const decoded_machine = decodeRowAction(encodeRowAction(machine_row, .link_machine)).?;
    try std.testing.expectEqual(RowAction.link_machine, decoded_machine.action);
    try std.testing.expectEqual(@as(usize, 2), decoded_machine.row / connect_accounts.LINK_ROW_STRIDE);
    try std.testing.expectEqual(@as(usize, 5), decoded_machine.row % connect_accounts.LINK_ROW_STRIDE);
    try std.testing.expect(decodeRowAction(255) == null);
}

test "pair grant validation follows the access protocol and reset wipes the code" {
    var rc: State = .{};
    try std.testing.expectEqual(WizardField.grant_id, validatePairGrantForm(&rc).?.field);
    fillZ(&rc.grant_id_storage, "0123456789abcdef0123456789abcdef");
    try std.testing.expectEqual(WizardField.pairing_code, validatePairGrantForm(&rc).?.field);
    fillZ(&rc.pairing_code_storage, repeatString("ab", 32));
    try std.testing.expectEqual(WizardField.device_label, validatePairGrantForm(&rc).?.field);
    fillZ(&rc.device_label_storage, "Laptop");
    try std.testing.expect(validatePairGrantForm(&rc) == null);
    rc.pairing_exchange_started = true;
    resetWizardFields(&rc);
    try std.testing.expect(!rc.pairing_exchange_started);
    for (rc.pairing_code_storage) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try std.testing.expectEqual(@as(usize, 0), rc.fieldValue(.pairing_code).len);
}

test "connect form validation rejects non-https control planes" {
    var rc: State = .{};
    fillZ(&rc.label_storage, "Team plane");
    fillZ(&rc.control_plane_url_storage, "http://connect.example");
    try std.testing.expectEqual(WizardField.control_plane_url, validateConnectForm(&rc).?.field);
    fillZ(&rc.control_plane_url_storage, "https://user@connect.example");
    try std.testing.expectEqual(WizardField.control_plane_url, validateConnectForm(&rc).?.field);
    fillZ(&rc.control_plane_url_storage, "https://connect.example?tenant=one");
    try std.testing.expectEqual(WizardField.control_plane_url, validateConnectForm(&rc).?.field);
    fillZ(&rc.control_plane_url_storage, "  https://connect.example:8443/  ");
    try std.testing.expect(validateConnectForm(&rc) == null);
}

test "pair link default name is the host's first label" {
    var buffer: [URL_CAPACITY]u8 = undefined;
    const grant = &@as([32]u8, @splat('6'));
    const code = &@as([64]u8, @splat('7'));
    try std.testing.expectEqualStrings("richetech", pairLinkDefaultLabel(
        "verde://pair?host=https%3A%2F%2Frichetech.tailc28f01.ts.net&grant_id=" ++ grant ++ "#code=" ++ code,
        &buffer,
    ).?);
    try std.testing.expectEqualStrings("buildbox", pairLinkDefaultLabel(
        "verde://pair?host=https%3A%2F%2Fbuildbox%3A8443&grant_id=" ++ grant ++ "#code=" ++ code,
        &buffer,
    ).?);
    try std.testing.expectEqualStrings("100.64.0.7", pairLinkDefaultLabel(
        "verde://pair?host=https%3A%2F%2F100.64.0.7&grant_id=" ++ grant ++ "#code=" ++ code,
        &buffer,
    ).?);
    try std.testing.expect(pairLinkDefaultLabel("https://richetech.example", &buffer) == null);
    try std.testing.expect(pairLinkDefaultLabel("verde://pair?grant_id=" ++ grant ++ "#code=" ++ code, &buffer) == null);

    // A typed name is never replaced; an empty one is filled from the link.
    var rc: State = .{};
    fillZ(&rc.control_plane_url_storage, "verde://pair?host=https%3A%2F%2Frichetech.tailc28f01.ts.net&grant_id=" ++ grant ++ "#code=" ++ code);
    applyPairLinkDefaultLabel(&rc);
    try std.testing.expectEqualStrings("richetech", rc.fieldValue(.label));
    fillZ(&rc.label_storage, "Office box");
    applyPairLinkDefaultLabel(&rc);
    try std.testing.expectEqualStrings("Office box", rc.fieldValue(.label));
}

test "Pair link import is exact and wipes fragment staging" {
    var rc: State = .{};
    defer rc.deinit(std.testing.allocator);
    const grant = "0123456789abcdef0123456789abcdef";
    const code = repeatString("ab", 32);
    fillZ(&rc.control_plane_url_storage, "verde://pair?host=https%3A%2F%2Fruntime.example&grant_id=" ++ grant ++ "#code=" ++ code);
    try importPairLink(&rc);
    try std.testing.expectEqualStrings("https://runtime.example", rc.fieldValue(.control_plane_url));
    try std.testing.expectEqualStrings(grant, rc.fieldValue(.grant_id));
    try std.testing.expectEqualStrings(code, rc.fieldValue(.pairing_code));
}

test "Pair link rejects query secrets duplicates and non-origin hosts" {
    var rc: State = .{};
    defer rc.deinit(std.testing.allocator);
    const grant = "0123456789abcdef0123456789abcdef";
    const code = repeatString("ab", 32);
    const invalid = [_][]const u8{
        "verde://pair?host=https%3A%2F%2Fruntime.example&grant_id=" ++ grant ++ "&code=" ++ code ++ "#code=" ++ code,
        "verde://pair?host=https%3A%2F%2Fruntime.example&host=https%3A%2F%2Fother.example&grant_id=" ++ grant ++ "#code=" ++ code,
        "verde://pair?host=https%3A%2F%2Fuser%40runtime.example&grant_id=" ++ grant ++ "#code=" ++ code,
        "verde://pair?host=https%3A%2F%2Fruntime.example%2Fpath&grant_id=" ++ grant ++ "#code=" ++ code,
        "https://runtime.example/?grant_id=" ++ grant ++ "#code=" ++ code,
    };
    for (invalid) |value| {
        fillZ(&rc.control_plane_url_storage, value);
        try std.testing.expectError(error.InvalidPairLink, importPairLink(&rc));
    }
}

test "nearby method focus walks rows, refresh, then methods in display order" {
    try std.testing.expectEqual(WizardMethod.connect, METHOD_DISPLAY_ORDER[0]);
    try std.testing.expect(WizardMethod.ssh.advanced());
    try std.testing.expect(std.mem.indexOf(u8, WizardMethod.connect.description(), "later") == null);
    try std.testing.expect(methodFocusEql(.{ .nearby = 1 }, .{ .nearby = 1 }));
    try std.testing.expect(!methodFocusEql(.{ .nearby = 1 }, .{ .nearby = 2 }));
    try std.testing.expect(!methodFocusEql(.{ .method = .pair }, .rescan));
    try std.testing.expectEqualStrings("richetech", runtimeNameFromUrl("https://richetech.tail1.ts.net"));
    try std.testing.expectEqualStrings("cloud", runtimeNameFromUrl("https://cloud.verdeai.dev:8443/x"));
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
