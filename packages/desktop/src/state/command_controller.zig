//! Command-palette query, selection, scope, and action-menu state.

const std = @import("std");
const headless = @import("headless");
const keybinds = @import("../app/keybinds.zig");
const daemon_client = @import("../daemon/client.zig");
const loop_wakeup = @import("loop_wakeup");
const runtime_log = @import("../runtime/log.zig");
const provider_models = @import("provider_models.zig");
const state_sync = @import("sync.zig");

const Provider = provider_models.Provider;
const Harness = provider_models.Harness;
const provider_types = headless.provider_types;
const Mutex = state_sync.Mutex;

pub const SlashCommandStatus = enum {
    idle,
    pending,
    completed,
    failed,
};

pub const SlashCommandState = struct {
    mutex: Mutex = .{},
    status: SlashCommandStatus = .idle,
    worker: ?std.Thread = null,
    project_index: usize = 0,
    thread_index: usize = 0,
    provider: Provider = .codex,
    command: provider_types.ProviderSlashCommandId = .usage,
    display_name: ?[]u8 = null,
    started_at_ms: i64 = 0,
    result: ?provider_types.RunSlashCommandResult = null,
    error_message: ?[]u8 = null,
};

pub const PendingSlashCommandDetails = struct {
    provider: Provider,
    command: provider_types.ProviderSlashCommandId,
    display_name: []const u8,
    started_at_ms: i64,
};

pub const SlashCommandWorkerRequest = struct {
    provider: Provider,
    harness: Harness,
    pref_path: []u8,
    project_path: []u8,
    workspace_id: []u8,
    local_thread_id: []u8,
    thread_id: ?[]u8,
    command: provider_types.ProviderSlashCommandId,
    raw_text: []u8,
    args: []u8,
    /// A switch just now may not have been saved in the daemon yet.
    access_mode: []const u8,
};

const ProviderSlashCatalogStatus = enum {
    idle,
    pending,
    completed,
};

const ProviderSlashCatalogRequest = struct {
    provider: Provider,
    pref_path: []u8,
    project_path: []u8,

    fn deinit(self: *ProviderSlashCatalogRequest) void {
        const allocator = std.heap.page_allocator;
        allocator.free(self.pref_path);
        allocator.free(self.project_path);
        allocator.destroy(self);
    }
};

pub const ProviderSlashCatalogState = struct {
    mutex: Mutex = .{},
    status: ProviderSlashCatalogStatus = .idle,
    worker: ?std.Thread = null,
    request: ?*ProviderSlashCatalogRequest = null,
    result: ?[]const provider_types.ProviderSlashCommand = null,
    failed: bool = false,
    cached_provider: ?Provider = null,
    cached_project_path: ?[]u8 = null,
    commands: []const provider_types.ProviderSlashCommand = &.{},
};

fn freeProviderSlashCommands(commands: []const provider_types.ProviderSlashCommand) void {
    const allocator = std.heap.page_allocator;
    for (commands) |command| {
        allocator.free(command.name);
        allocator.free(command.summary);
        allocator.free(command.usage);
    }
    allocator.free(commands);
}

fn providerSlashCatalogWorker(state: *ProviderSlashCatalogState, request: *const ProviderSlashCatalogRequest) void {
    const allocator = std.heap.page_allocator;
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = request.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    const commands = blk: {
        var parsed = client.callProviderSlashList(headless.Capabilities.phase1(), .{
            .provider = providerProtocolTag(request.provider),
            .project_path = request.project_path,
        }) catch break :blk null;
        defer parsed.deinit();
        const response = client.decodeProviderSlashList(&parsed) catch break :blk null;
        if (response.provider != providerProtocolTag(request.provider)) {
            freeProviderSlashCommands(response.commands);
            break :blk null;
        }
        break :blk response.commands;
    };

    state.mutex.lock();
    defer state.mutex.unlock();
    state.result = commands;
    state.failed = commands == null;
    state.status = .completed;
    loop_wakeup.notify();
}

pub fn slashCommandWorker(state: *SlashCommandState, request: *SlashCommandWorkerRequest) void {
    const page_alloc = std.heap.page_allocator;
    defer {
        page_alloc.free(request.project_path);
        page_alloc.free(request.pref_path);
        page_alloc.free(request.workspace_id);
        page_alloc.free(request.local_thread_id);
        if (request.thread_id) |thread_id| page_alloc.free(thread_id);
        page_alloc.free(request.raw_text);
        page_alloc.free(request.args);
        page_alloc.destroy(request);
    }

    runtime_log.trace(
        "slash command worker begin provider={s} command={s} thread_id_len={d}",
        .{ @tagName(request.provider), @tagName(request.command), if (request.thread_id) |thread_id| thread_id.len else 0 },
    );

    var refusal: ?[]u8 = null;
    defer if (refusal) |text| page_alloc.free(text);
    const result = runSlashCommandWorker(page_alloc, request, &refusal);

    state.mutex.lock();
    defer state.mutex.unlock();
    defer loop_wakeup.notify();

    if (result) |payload| {
        runtime_log.trace("slash command worker completed provider={s} command={s}", .{ @tagName(request.provider), @tagName(request.command) });
        state.result = payload;
        state.error_message = null;
        state.status = .completed;
    } else |err| {
        runtime_log.diagnostic("slash command worker failed provider={s} command={s}: {s}", .{ @tagName(request.provider), @tagName(request.command), @errorName(err) });
        state.result = null;
        state.error_message = slashCommandErrorText(page_alloc, request.provider, err, refusal) catch null;
        state.status = .failed;
    }
}

fn runSlashCommandWorker(
    allocator: std.mem.Allocator,
    request: *const SlashCommandWorkerRequest,
    refusal: *?[]u8,
) !provider_types.RunSlashCommandResult {
    if (request.harness != .local_cli) return error.UnsupportedHarnessMode;
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = request.pref_path,
    };
    var client = daemon_client.headlessClient(allocator, &transport);
    var parsed = try client.callProviderSlashRun(headless.Capabilities.phase1(), .{
        .provider = providerProtocolTag(request.provider),
        .project_path = request.project_path,
        .thread_id = request.thread_id,
        .command = request.command,
        .raw_text = request.raw_text,
        .args = request.args,
        .workspace_id = request.workspace_id,
        .local_thread_id = request.local_thread_id,
        .access_mode = request.access_mode,
    });
    defer parsed.deinit();
    if (parsed.response.err) |refused| refusal.* = try allocator.dupe(u8, refused.message);
    const response = try client.decodeProviderSlashRun(&parsed);
    if (response.provider != providerProtocolTag(request.provider)) {
        response.result.deinit(allocator);
        return error.InvalidDaemonResponse;
    }
    return response.result;
}

fn providerProtocolTag(provider: Provider) provider_types.Provider {
    return switch (provider) {
        .opencode => .opencode,
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

/// The daemon answers with a sentence where it can say what happened, and with
/// the name of the error otherwise.
fn slashCommandErrorText(allocator: std.mem.Allocator, provider: Provider, err: anyerror, refusal: ?[]const u8) ![]u8 {
    const text = refusal orelse return formatSlashCommandError(allocator, provider, err);
    if (std.mem.indexOfScalar(u8, text, ' ') != null) return allocator.dupe(u8, text);
    inline for (.{ error.UnsupportedOperation, error.ConnectionClosed, error.NotConnected, error.WebSocketUpgradeRejected, error.FileNotFound }) |known| {
        if (std.mem.eql(u8, text, @errorName(known))) return formatSlashCommandError(allocator, provider, known);
    }
    return formatSlashCommandError(allocator, provider, err);
}

test "a failed slash command says what the daemon said" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { Provider, anyerror, ?[]const u8, []const u8 }{
        .{ .codex, error.RemoteError, "A goal needs full access.", "A goal needs full access." },
        .{ .codex, error.RemoteError, "FileNotFound", "The codex executable was not found on PATH." },
        .{ .grok, error.RemoteError, "UnsupportedOperation", "Grok does not support this slash command yet." },
        .{ .grok, error.RemoteError, "GrokAcpFailed", "Grok slash command failed." },
        .{ .codex, error.NotConnected, null, "Could not connect to Codex app-server." },
    };
    for (cases) |case| {
        const text = try slashCommandErrorText(allocator, case[0], case[1], case[2]);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(case[3], text);
    }
}

fn formatSlashCommandError(allocator: std.mem.Allocator, provider: Provider, err: anyerror) ![]u8 {
    const message: []const u8 = switch (provider) {
        .codex => switch (err) {
            error.CodexRpcFailed => "Codex slash command failed.",
            error.ConnectionClosed => "Codex app-server connection closed.",
            error.NotConnected => "Could not connect to Codex app-server.",
            error.WebSocketUpgradeRejected => "Codex app-server rejected the connection.",
            error.FileNotFound => "The codex executable was not found on PATH.",
            error.UnsupportedOperation => "Codex does not support this slash command yet.",
            else => "Codex slash command failed.",
        },
        .opencode => switch (err) {
            error.UnsupportedOperation => "OpenCode does not support this slash command yet.",
            else => "OpenCode slash command failed.",
        },
        .claude => switch (err) {
            error.UnsupportedOperation => "Claude does not support this slash command yet.",
            else => "Claude slash command failed.",
        },
        .cursor => switch (err) {
            error.UnsupportedOperation => "Cursor does not support this slash command yet.",
            else => "Cursor slash command failed.",
        },
        .pi => switch (err) {
            error.UnsupportedOperation => "Pi does not support this slash command yet.",
            else => "Pi slash command failed.",
        },
        .fx => switch (err) {
            error.UnsupportedOperation => "FX does not support this slash command yet.",
            else => "FX slash command failed.",
        },
        .grok => switch (err) {
            error.UnsupportedOperation => "Grok does not support this slash command yet.",
            else => "Grok slash command failed.",
        },
        .antigravity => switch (err) {
            error.UnsupportedOperation => "Antigravity does not support this slash command yet.",
            else => "Antigravity slash command failed.",
        },
        .muse => switch (err) {
            error.UnsupportedOperation => "Muse does not support this slash command yet.",
            else => "Muse slash command failed.",
        },
        .custom_acp => switch (err) {
            error.UnsupportedOperation => "This agent does not support that slash command.",
            else => "Agent slash command failed.",
        },
    };
    return allocator.dupe(u8, message);
}

pub fn slashCommandFallbackName(command: provider_types.ProviderSlashCommandId) []const u8 {
    return switch (command) {
        .usage => "/usage",
        .goal => "/goal",
        .compact => "/compact",
        .review => "/review",
        .shell => "/shell",
        .custom => "/command",
    };
}

pub const PaletteMode = enum {
    /// Ctrl+Shift+P launcher: commands, threads, workspaces.
    commands,
    /// Sidebar workspace switcher popover anchored under the rail trigger.
    workspaces,
    /// "Start from GitHub issue…": the workspace's issues (issue_controller).
    issues,
};

/// Keyboard zones of the issue picker. `list` is the search field plus the
/// rows (arrows move rows, typing edits the query); the rest are Tab stops
/// in visual order. Filters and repositories are tab lists: one stop, arrows
/// move between choices.
pub const IssueFocus = enum { list, filters, repos, refresh, retry, settings };

pub const ActivityFilter = enum {
    review,
    needs_input,
    failed,

    pub fn label(self: ActivityFilter) []const u8 {
        return switch (self) {
            .review => "To review",
            .needs_input => "Needs input",
            .failed => "Failed",
        };
    }
};

pub const State = struct {
    activity_filter: ?ActivityFilter = null,
    open: bool = false,
    mode: PaletteMode = .commands,
    scope_project: ?usize = null,
    query_storage: [256:0]u8 = std.mem.zeroes([256:0]u8),
    cursor: usize = 0,
    selected: usize = 0,
    action_menu_open: bool = false,
    action_selected: usize = 0,
    /// Workspace switcher: the "Closed Workspaces" group is expanded. Starts
    /// collapsed on every open; a non-empty query shows matches regardless.
    switcher_closed_expanded: bool = false,
    /// Issue picker keyboard zone and whether its ring shows (keyboard only).
    issue_focus: IssueFocus = .list,
    issue_focus_visible: bool = false,
    keyboard_config: ?*const keybinds.NativeKeyboardConfig = null,
    provider_slash_catalog: ProviderSlashCatalogState = .{},

    pub fn begin(self: *State, scope_project: ?usize) void {
        self.open = true;
        self.mode = .commands;
        self.scope_project = scope_project;
        self.activity_filter = null;
        self.query_storage[0] = 0;
        self.cursor = 0;
        self.selected = 0;
        self.action_menu_open = false;
        self.action_selected = 0;
        self.issue_focus = .list;
        self.issue_focus_visible = false;
    }

    pub fn close(self: *State) void {
        self.open = false;
        self.action_menu_open = false;
    }

    pub fn query(self: *const State) []const u8 {
        return std.mem.sliceTo(self.query_storage[0..], 0);
    }

    pub fn queryBuffer(self: *State) [:0]u8 {
        return self.query_storage[0 .. self.query_storage.len - 1 :0];
    }
};

pub fn pollProviderSlashCatalog(self: anytype) void {
    const catalog = &self.command_controller.provider_slash_catalog;
    catalog.mutex.lock();
    if (catalog.status != .completed) {
        catalog.mutex.unlock();
        return;
    }
    const worker = catalog.worker.?;
    const request = catalog.request.?;
    const result = catalog.result;
    const failed = catalog.failed;
    catalog.worker = null;
    catalog.request = null;
    catalog.result = null;
    catalog.failed = false;
    catalog.status = .idle;
    catalog.mutex.unlock();
    worker.join();

    if (!failed) {
        if (catalog.cached_provider != null) freeProviderSlashCommands(catalog.commands);
        if (catalog.cached_project_path) |path| std.heap.page_allocator.free(path);
        catalog.commands = result.?;
        catalog.cached_provider = request.provider;
        catalog.cached_project_path = std.heap.page_allocator.dupe(u8, request.project_path) catch null;
        if (catalog.cached_project_path == null) {
            freeProviderSlashCommands(catalog.commands);
            catalog.commands = &.{};
            catalog.cached_provider = null;
        }
        self.markDirty();
    } else if (result) |commands| {
        freeProviderSlashCommands(commands);
    }
    request.deinit();
}

/// Drops the cached catalog so the next slash input refetches it. ACP agents
/// advertise their command lists during session setup, so a finished turn
/// may have taught the daemon new commands.
pub fn invalidateProviderSlashCatalog(self: anytype) void {
    const catalog = &self.command_controller.provider_slash_catalog;
    if (catalog.cached_provider == null) return;
    freeProviderSlashCommands(catalog.commands);
    if (catalog.cached_project_path) |path| std.heap.page_allocator.free(path);
    catalog.commands = &.{};
    catalog.cached_project_path = null;
    catalog.cached_provider = null;
}

pub fn ensureProviderSlashCatalog(self: anytype) bool {
    self.pollProviderSlashCatalog();
    if (self.project_controller.projects.items.len == 0 or
        self.project_controller.selected_index >= self.project_controller.projects.items.len)
    {
        return false;
    }
    const provider = self.currentThread().provider;
    const project_path = self.currentProject().path;
    const catalog = &self.command_controller.provider_slash_catalog;
    if (catalog.cached_provider == provider and catalog.cached_project_path != null and
        std.mem.eql(u8, catalog.cached_project_path.?, project_path))
    {
        return true;
    }

    catalog.mutex.lock();
    defer catalog.mutex.unlock();
    // A list that arrived since the poll above is taken over by the next one.
    if (catalog.status != .idle) return false;
    const allocator = std.heap.page_allocator;
    const request = allocator.create(ProviderSlashCatalogRequest) catch return false;
    request.* = .{
        .provider = provider,
        .pref_path = allocator.dupe(u8, self.storage.pref_path) catch {
            allocator.destroy(request);
            return false;
        },
        .project_path = undefined,
    };
    request.project_path = allocator.dupe(u8, project_path) catch {
        allocator.free(request.pref_path);
        allocator.destroy(request);
        return false;
    };
    catalog.request = request;
    catalog.status = .pending;
    catalog.worker = std.Thread.spawn(.{}, providerSlashCatalogWorker, .{ catalog, request }) catch {
        catalog.request = null;
        catalog.status = .idle;
        request.deinit();
        return false;
    };
    return false;
}

pub fn providerSlashCommands(self: anytype) []const provider_types.ProviderSlashCommand {
    const catalog = &self.command_controller.provider_slash_catalog;
    if (self.project_controller.projects.items.len == 0 or catalog.cached_provider != self.currentThread().provider) return &.{};
    const project_path = catalog.cached_project_path orelse return &.{};
    if (!std.mem.eql(u8, project_path, self.currentProject().path)) return &.{};
    return catalog.commands;
}

pub fn finishProviderSlashCatalog(self: anytype) void {
    const catalog = &self.command_controller.provider_slash_catalog;
    catalog.mutex.lock();
    const worker = catalog.worker;
    catalog.mutex.unlock();
    if (worker) |thread| thread.join();
    catalog.mutex.lock();
    const request = catalog.request;
    const result = catalog.result;
    catalog.worker = null;
    catalog.request = null;
    catalog.result = null;
    catalog.status = .idle;
    catalog.mutex.unlock();
    if (request) |value| value.deinit();
    if (result) |commands| freeProviderSlashCommands(commands);
    if (catalog.cached_provider != null) freeProviderSlashCommands(catalog.commands);
    if (catalog.cached_project_path) |path| std.heap.page_allocator.free(path);
    catalog.commands = &.{};
    catalog.cached_project_path = null;
    catalog.cached_provider = null;
}

/// Opens the global or project-scoped command palette and transfers text focus.
pub fn openCommandPalette(self: anytype, scope_project: ?usize) void {
    self.command_controller.begin(scope_project);
    self.refreshPaletteHistory();
    self.modal_text_selection_anchor = null;
    self.palette_modal_text_focus = .command_palette;
    self.closeSidebarContextMenu();
    self.workspace_header_open_menu_open = false;
    self.workspace_header_open_menu_pane_id = null;
    self.blurPaletteComposer();
    self.noteInteraction();
    self.markDirty();
}

/// Opens the sidebar workspace switcher (palette in `.workspaces` mode).
pub fn openWorkspaceSwitcher(self: anytype) void {
    self.command_controller.begin(null);
    self.command_controller.mode = .workspaces;
    self.command_controller.switcher_closed_expanded = false;
    self.modal_text_selection_anchor = null;
    self.palette_modal_text_focus = .command_palette;
    self.closeSidebarContextMenu();
    self.workspace_header_open_menu_open = false;
    self.workspace_header_open_menu_pane_id = null;
    self.blurPaletteComposer();
    self.noteInteraction();
    self.markDirty();
}

/// Switches the palette (open or not) to the issue picker for the selected
/// workspace and fetches its list.
pub fn openIssuePalette(self: anytype) void {
    if (self.project_controller.projects.items.len == 0) return;
    if (self.issuesUnavailableReason()) |reason| {
        self.setSidebarNotice(reason);
        return;
    }
    self.command_controller.begin(null);
    self.command_controller.mode = .issues;
    self.modal_text_selection_anchor = null;
    self.palette_modal_text_focus = .command_palette;
    self.closeSidebarContextMenu();
    self.workspace_header_open_menu_open = false;
    self.workspace_header_open_menu_pane_id = null;
    self.blurPaletteComposer();
    self.openIssuePicker();
    self.noteInteraction();
    self.markDirty();
}

pub fn closeCommandPalette(self: anytype) void {
    if (!self.command_controller.open) return;
    if (self.command_controller.mode == .issues) self.closeIssuePicker();
    self.command_controller.close();
    self.clearPaletteHistory();
    if (self.palette_modal_text_focus == .command_palette) self.palette_modal_text_focus = .none;
    self.modal_text_selection_anchor = null;
    self.markDirty();
}

pub fn commandPaletteQuery(self: anytype) []const u8 {
    return self.command_controller.query();
}

pub fn commandPaletteQueryBuffer(self: anytype) [:0]u8 {
    return self.command_controller.queryBuffer();
}
