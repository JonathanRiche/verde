const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");

const app_config = @import("../app/config.zig");
const app_state = @import("../state.zig");
const chat_types = @import("../state/chat_types.zig");
const state_storage = @import("../state/storage.zig");
const browser_runtime = @import("../browser/mod.zig");
const browser_runtime_access = @import("../state/browser_runtime_access.zig");
const browser_state_controller = @import("../state/browser_controller.zig");
const browser_history_controller = @import("../state/browser_history_controller.zig");
const browser_ui = @import("../ui/browser.zig");
const command_palette = @import("../ui/command_palette.zig");
const sidebar_ui = @import("../ui/sidebar.zig");
const herdr = @import("../workspace/herdr.zig");
const runtime_connections = @import("../state/runtime_connections_controller.zig");
const loop_wakeup = @import("loop_wakeup");
const platform_ipc = @import("../platform/ipc.zig");
const live_endpoint = @import("../platform/live_endpoint.zig");
const peer_process = @import("../platform/peer_process.zig");
const platform_runtime = @import("platform_runtime");
const provider_models = @import("../state/provider_models.zig");
const provider_types = @import("../providers/types.zig");
const terminal = @import("../terminal/terminal.zig");
const action_gate = @import("../daemon/action_gate.zig");
const page_yes = @import("../daemon/page_yes.zig");
const tool_yes = @import("../daemon/tool_yes.zig");
const approval_policy = @import("../daemon/approval_policy.zig");
const daemon_client = @import("../daemon/client.zig");
const request_caller = @import("../daemon/request_caller.zig");
const sender_check = @import("sender_check.zig");
const app_sender = @import("../daemon/app_sender.zig");

const log = std.log.scoped(.live_ipc);
const test_backend = if (builtin.is_test) @import("desktop_test_root").test_backend else struct {};

pub const PROTOCOL_VERSION: u32 = 1;
pub const SOCKET_NAME = live_endpoint.SOCKET_NAME;
const LIVE_MAX_RESPONSE_BYTES = platform_ipc.DEFAULT_MAX_RESPONSE_BYTES;

const Mutex = struct {
    inner: std.Io.Mutex = .init,

    fn lock(self: *Mutex) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.inner.lockUncancelable(threaded.io());
    }

    fn unlock(self: *Mutex) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.inner.unlock(threaded.io());
    }
};

const Condition = struct {
    inner: std.Io.Condition = .init,

    fn wait(self: *Condition, mutex: *Mutex) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.inner.waitUncancelable(threaded.io(), &mutex.inner);
    }

    fn broadcast(self: *Condition) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.inner.broadcast(threaded.io());
    }
};

const Command = struct {
    request_json: []u8,
    response_json: ?[]u8 = null,
    done: bool = false,
};

pub const LiveServer = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    /// `start` completes it.
    senders: sender_check.Check,
    closing: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    mutex: Mutex = .{},
    condition: Condition = .{},
    pending: std.ArrayList(*Command) = .empty,
    shutdown: bool = false,

    pub fn init(allocator: std.mem.Allocator, pref_path: []const u8) !LiveServer {
        const path = try live_endpoint.alloc(allocator, pref_path);
        errdefer allocator.free(path);
        return .{
            .allocator = allocator,
            .path = path,
            .senders = .{ .pref_path = try allocator.dupe(u8, pref_path), .stopping = undefined },
        };
    }

    pub fn start(self: *LiveServer) !void {
        self.senders.stopping = &self.closing;
        self.thread = try std.Thread.spawn(.{}, serverThreadMain, .{self});
    }

    pub fn deinit(self: *LiveServer) void {
        self.closing.store(true, .release);
        self.mutex.lock();
        self.shutdown = true;
        self.condition.broadcast();
        self.mutex.unlock();

        platform_ipc.wake(self.allocator, self.path, .{});
        if (self.thread) |thread| thread.join();

        for (self.pending.items) |command| {
            self.allocator.free(command.request_json);
            if (command.response_json) |response| self.allocator.free(response);
            self.allocator.destroy(command);
        }
        self.pending.deinit(self.allocator);
        self.allocator.free(self.senders.pref_path);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn processPending(self: *LiveServer, state: *app_state.AppState) bool {
        var local: std.ArrayList(*Command) = .empty;
        defer local.deinit(self.allocator);

        self.mutex.lock();
        while (self.pending.items.len > 0) {
            const command = self.pending.orderedRemove(0);
            local.append(self.allocator, command) catch {
                command.response_json = errorResponseAlloc(self.allocator, null, "internal_error", "failed to drain live command") catch null;
                command.done = true;
                self.condition.broadcast();
            };
        }
        self.mutex.unlock();

        var handled = false;
        for (local.items) |command| {
            command.response_json = handleRequest(self.allocator, state, command.request_json) catch |err|
                errorResponseAlloc(self.allocator, null, "internal_error", @errorName(err)) catch null;
            command.done = true;
            handled = true;
        }

        if (handled) {
            self.mutex.lock();
            self.condition.broadcast();
            self.mutex.unlock();
        }
        return handled;
    }

    fn enqueueAndWait(self: *LiveServer, request_json: []u8) ![]u8 {
        const command = self.allocator.create(Command) catch |err| {
            self.allocator.free(request_json);
            return err;
        };
        command.* = .{ .request_json = request_json };

        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.shutdown) {
            self.allocator.free(request_json);
            self.allocator.destroy(command);
            return error.ShuttingDown;
        }
        self.pending.append(self.allocator, command) catch |err| {
            self.allocator.free(request_json);
            self.allocator.destroy(command);
            return err;
        };
        loop_wakeup.notify();
        self.condition.broadcast();
        while (!command.done and !self.shutdown) self.condition.wait(&self.mutex);
        if (self.shutdown and !command.done) {
            for (self.pending.items, 0..) |pending, index| {
                if (pending == command) {
                    _ = self.pending.orderedRemove(index);
                    break;
                }
            }
            self.allocator.free(request_json);
            self.allocator.destroy(command);
            return error.ShuttingDown;
        }

        const response = command.response_json orelse try errorResponseAlloc(self.allocator, null, "internal_error", "missing response");
        self.allocator.free(command.request_json);
        self.allocator.destroy(command);
        return response;
    }
};

fn serverThreadMain(server: *LiveServer) void {
    platform_ipc.serve(server.allocator, server.path, .{
        .context = server,
        .should_stop = transportShouldStop,
        .handle_request = transportHandleRequest,
        .on_peer = transportOnPeer,
    }, .{}) catch {};
}

fn transportShouldStop(context: *anyopaque) bool {
    const server: *LiveServer = @ptrCast(@alignCast(context));
    server.mutex.lock();
    defer server.mutex.unlock();
    return server.shutdown;
}

/// Who sent what this thread handles next. Open until it has the answer.
threadlocal var request_peer: peer_process.Peer = .{};

fn transportOnPeer(_: *anyopaque, peer: peer_process.Peer) void {
    request_peer = peer;
}

fn transportHandleRequest(context: *anyopaque, request_json: []u8) ![]u8 {
    const server: *LiveServer = @ptrCast(@alignCast(context));
    return answerSender(server, request_peer, request_json) catch |err|
        errorResponseAlloc(server.allocator, null, "server_unavailable", @errorName(err));
}

/// Hands a command to the window if its sender may give it (ipc/sender_check.zig).
/// The window takes everything for the person's, so nothing gets there that
/// wasn't read and checked here. Takes `request_json` over.
fn answerSender(server: *LiveServer, peer: peer_process.Peer, request_json: []u8) ![]u8 {
    if (comptime !peer_process.supported) return server.enqueueAndWait(request_json);
    const allocator = server.allocator;
    var request = request_json;
    // Whatever takes it next frees it.
    var owned = true;
    defer if (owned) allocator.free(request);
    if (headless.protocol.tooDeep(request)) return errorResponseAlloc(allocator, null, "invalid_request", headless.protocol.JSON_TOO_DEEP);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{ .allocate = .alloc_always }) catch |err|
        return errorResponseAlloc(allocator, null, "internal_error", @errorName(err));
    if (root != .object) return errorResponseAlloc(allocator, null, "invalid_request", "request must be a JSON object");
    const id_value = root.object.get("id") orelse .null;
    const method = jsonString(root.object.get("method") orelse .null) orelse return errorResponseAlloc(allocator, id_value, "invalid_request", "missing method");
    const said = root.object.get(request_caller.FIELD);

    const whom = switch (server.senders.sender(arena, peer, method, said)) {
        .refused => |no| return errorResponseAlloc(allocator, id_value, no.code, no.text),
        .allowed => |whom| whom,
    };
    if (whom.agent and std.mem.eql(u8, method, "chat.stop")) {
        const marked = try asAgentsAlloc(allocator, arena, &root);
        allocator.free(request);
        request = marked;
    }
    owned = false;
    return server.senders.answerAlloc(allocator, whom, method, said, try server.enqueueAndWait(request));
}

/// The command `root` with the mark that its handler reads (`approval_policy.fromAgent`).
fn asAgentsAlloc(allocator: std.mem.Allocator, arena: std.mem.Allocator, root: *std.json.Value) ![]u8 {
    const params = try root.object.getOrPut(arena, "params");
    if (!params.found_existing or params.value_ptr.* != .object) params.value_ptr.* = .{ .object = .empty };
    try params.value_ptr.object.put(arena, "via_agent", .{ .bool = true });
    return std.json.Stringify.valueAlloc(allocator, root.*, .{});
}

pub fn handleRequest(allocator: std.mem.Allocator, state: *app_state.AppState, request_json: []const u8) ![]u8 {
    if (headless.protocol.tooDeep(request_json)) return try errorResponseAlloc(allocator, null, "invalid_request", headless.protocol.JSON_TOO_DEEP);
    const typed_in = state.chatBeingTypedIn();
    defer state.keepTypingFromOthers(typed_in);
    return dispatchRequest(allocator, state, request_json);
}

fn dispatchRequest(allocator: std.mem.Allocator, state: *app_state.AppState, request_json: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, request_json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return try errorResponseAlloc(allocator, null, "invalid_request", "request must be a JSON object");
    const id_value = root.object.get("id") orelse .null;
    const method = jsonString(root.object.get("method") orelse .null) orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "missing method");
    const params = root.object.get("params") orelse .null;

    if (std.mem.eql(u8, method, "status")) return try statusResponse(allocator, id_value, state);
    if (std.mem.eql(u8, method, "capabilities")) return try capabilitiesResponse(allocator, id_value);
    if (std.mem.eql(u8, method, "workspaces") or std.mem.eql(u8, method, "projects")) return try workspacesResponse(allocator, id_value, state);
    if (std.mem.eql(u8, method, "panes")) return try panesResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "active")) return try activeResponse(allocator, id_value, state);
    if (std.mem.eql(u8, method, "threads")) return try threadsResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "terminals")) return try terminalsResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "herdr.open")) return try herdrOpenResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "herdr.handoff")) return try herdrHandoffResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "herdr.unlink")) return try herdrUnlinkResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "herdr.status")) return try herdrStatusResponse(allocator, id_value, state);
    if (std.mem.eql(u8, method, "runtime.pair")) return try runtimePairResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "runtime.pair.status")) return try runtimePairStatusResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "surfaces") or std.mem.eql(u8, method, "surface.list")) return try surfacesResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "surface.inspect")) return try surfaceInspectResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "surface.focus")) return try surfaceFocusResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "surface.clearAttention")) return try surfaceClearAttentionResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "notification.create") or std.mem.eql(u8, method, "notification.update")) return try notificationUpdateResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "notification.clear")) return try notificationClearResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "processes")) return try workspaceProcessesResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, method, "inspect")) return try inspectResponse(allocator, id_value, state, params);
    if (std.mem.startsWith(u8, method, "workspace.")) return try workspaceCommandResponse(allocator, id_value, state, params, method["workspace.".len..]);
    if (std.mem.startsWith(u8, method, "pane.")) return try paneCommandResponse(allocator, id_value, state, params, method["pane.".len..]);
    if (std.mem.startsWith(u8, method, "tab.")) return try tabCommandResponse(allocator, id_value, state, params, method["tab.".len..]);
    if (std.mem.startsWith(u8, method, "chat.")) return try chatCommandResponse(allocator, id_value, state, params, method["chat.".len..]);
    if (std.mem.startsWith(u8, method, "browser.")) return try browserCommandResponse(allocator, id_value, state, params, method["browser.".len..]);
    if (std.mem.startsWith(u8, method, "palette.")) return try paletteCommandResponse(allocator, id_value, state, params, method["palette.".len..]);
    if (std.mem.startsWith(u8, method, "terminal.")) return try terminalCommandResponse(allocator, id_value, state, params, method["terminal.".len..]);
    if (std.mem.startsWith(u8, method, "process.")) return try processCommandResponse(allocator, id_value, state, params, method["process.".len..]);
    if (std.mem.startsWith(u8, method, "agent.")) return try agentCommandResponse(allocator, id_value, state, params, method["agent.".len..]);
    if (std.mem.startsWith(u8, method, "stack.")) return try stackCommandResponse(allocator, id_value, state, params, method["stack.".len..]);

    return try errorResponseAlloc(allocator, id_value, "method_not_found", method);
}

fn statusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("protocol_version");
    try s.write(PROTOCOL_VERSION);
    try s.objectField("pid");
    try s.write(platform_runtime.processId());
    try s.objectField("workspace_count");
    try s.write(state.project_controller.projects.items.len);
    try s.objectField("selected_workspace_index");
    try writeSelectedWorkspaceIndex(&s, state);
    try s.objectField("focused_pane_id");
    if (state.project_controller.projects.items.len > 0) {
        if (state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.focused_pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    } else {
        try s.write(null);
    }
    try s.objectField("pending_send_count");
    try s.write(state.pendingSendCount());
    try s.objectField("focus");
    try writeFocusStatus(&s, state);
    try s.objectField("browser");
    try writeBrowserStatus(&s, state);
    try s.objectField("panes");
    try writeSelectedProjectPanes(&s, state);
    try s.objectField("terminals");
    try writeTerminalsArray(&s, state, null);
    try s.objectField("processes");
    try writeManagedProcessesArray(&s, state, null);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeFocusStatus(s: *std.json.Stringify, state: *app_state.AppState) !void {
    try s.beginObject();
    try s.objectField("browser_pane_focused");
    try s.write(state.isBrowserPaneFocused());
    try s.objectField("native_browser_surface_focused");
    try s.write(state.isNativeBrowserSurfaceFocused());
    try s.objectField("browser_address_focused");
    try s.write(state.browser_controller.address_focused);
    try s.objectField("composer_focused");
    try s.write(state.composer_controller.focused);
    try s.objectField("terminal_focused");
    try s.write(state.terminal_controller.focused);
    try s.objectField("palette_modal_text_focus");
    try s.write(state.paletteModalTextFocusName());
    try s.endObject();
}

fn writeBrowserStatus(s: *std.json.Stringify, state: *app_state.AppState) !void {
    const browser = state.browserStateConst();
    const location = state.browserWorkspaceLocation();
    try s.beginObject();
    try s.objectField("runtime_kind");
    try s.write(@tagName(browser.controller.runtimeKind()));
    try s.objectField("presentation_kind");
    try s.write(@tagName(browser.controller.presentationKind()));
    try s.objectField("runtime_initialized");
    try s.write(browser.controller.runtimeInitialized());
    try s.objectField("capabilities");
    try s.beginObject();
    try s.objectField("restart");
    try s.write(true);
    try s.objectField("reset");
    try s.write(true);
    try s.objectField("low_level_pointer");
    try s.write(browser.controller.supportsLowLevelPointer());
    try s.objectField("javascript_eval");
    try s.write(browser.controller.supportsEval());
    try s.objectField("explicit_waits");
    try s.write(false);
    try s.objectField("diagnostics");
    try s.write(false);
    try s.objectField("viewport_emulation");
    try s.write(false);
    try s.objectField("cache_control");
    try s.write(false);
    try s.endObject();
    try s.objectField("status");
    try s.write(browser.statusLabel());
    try s.objectField("visible");
    try s.write(state.isBrowserRuntimeActive());
    try s.objectField("presentation");
    try s.write(if (state.isBrowserVisible() and !state.isBrowserSurfaceSuspendedForLayout() and
        !state.isBrowserSurfaceSuspendedForPaletteOverlay() and !state.isBrowserSurfaceSuspendedForEmptyState()) "visible" else "background");
    try s.objectField("suspended");
    try s.write(state.isBrowserSurfaceSuspendedForLayout() or state.isBrowserSurfaceSuspendedForPaletteOverlay() or state.isBrowserSurfaceSuspendedForEmptyState());
    try s.objectField("workspace_index");
    if (location) |loc| try s.write(loc.index) else try s.write(null);
    try s.objectField("workspace_id");
    if (location) |loc| try s.write(state.project_controller.projects.items[loc.index].id) else try s.write(null);
    try s.objectField("pane_id");
    if (location) |loc| try s.write(loc.pane_id) else try s.write(null);
    try s.objectField("active_tab_index");
    const pane_ref = if (location) |loc| state.browserPaneRefMutable(loc.index, loc.pane_id) else null;
    if (pane_ref) |pane| try s.write(pane.active_tab_index) else try s.write(null);
    try s.objectField("tabs");
    try s.beginArray();
    if (pane_ref) |pane| for (pane.tabs.items, 0..) |tab, index| {
        try s.write(.{ .tab_index = index, .active = index == pane.active_tab_index, .url = tab.url, .title = tab.title });
    };
    try s.endArray();
    try s.objectField("pane_focused");
    try s.write(state.isBrowserPaneFocused());
    try s.objectField("address_focused");
    try s.write(state.browser_controller.address_focused);
    try s.objectField("url");
    if (browser.current_url) |url| try s.write(url) else try s.write(null);
    try s.objectField("address");
    try s.write(browser.addressInput());
    try s.objectField("inspector_enabled");
    try s.write(browser.inspectorEnabled());
    try s.objectField("inspector_mode");
    try s.write(browser.inspectorMode().jsValue());
    try s.objectField("inspector_menu_open");
    try s.write(state.isBrowserInspectorMenuOpen());
    try s.objectField("surface_suspended_for_palette_overlay");
    try s.write(state.isBrowserSurfaceSuspendedForPaletteOverlay());
    try s.objectField("surface_suspended_for_layout");
    try s.write(state.isBrowserSurfaceSuspendedForLayout());
    try s.objectField("surface_suspended_for_empty_state");
    try s.write(state.isBrowserSurfaceSuspendedForEmptyState());
    try s.objectField("workspace_header_open_menu_open");
    try s.write(state.isWorkspaceHeaderOpenMenuOpen());
    try s.objectField("sidebar_context_menu_open");
    try s.write(state.isSidebarContextMenuOpen());
    try s.objectField("composer_menu_open");
    try s.write(state.isComposerMenuOpen());
    try s.objectField("workspace_import_modal_open");
    try s.write(state.isProjectImportModalOpen());
    try s.objectField("thread_import_modal_open");
    try s.write(state.isThreadImportModalOpen());
    try s.objectField("image_modal_open");
    try s.write(state.isImageModalOpen());
    try s.objectField("transcript_selection_modal_open");
    try s.write(state.isTranscriptSelectionModalOpen());
    try s.objectField("palette_modal_text_focus");
    try s.write(state.paletteModalTextFocusName());
    try s.objectField("last_error");
    if (browser.last_error) |message| try s.write(message) else try s.write(null);
    // Non-null while the page's web content process is dead: in-flight
    // agent actions stop waiting on it (cli mcpBrowserEvalAndWaitAlloc).
    try s.objectField("web_process_failure");
    if (browser.webProcessFailure()) |message| try s.write(message) else try s.write(null);
    try s.objectField("last_js_message");
    if (browser.last_js_message) |message| try s.write(message) else try s.write(null);
    try s.objectField("last_eval_result");
    if (browser.last_eval_result) |result| try s.write(result) else try s.write(null);
    if (browser.controller.macosAppKitDiagnostics(state.allocator)) |diagnostics| {
        defer state.allocator.free(diagnostics);
        try s.objectField("macos_appkit_diagnostics");
        try s.write(diagnostics);
    }
    try s.endObject();
}

fn browserStatusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try writeBrowserStatus(&s, state);
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn capabilitiesResponse(allocator: std.mem.Allocator, id_value: std.json.Value) ![]u8 {
    return try okValueResponse(allocator, id_value, .{
        .protocol_version = PROTOCOL_VERSION,
        .commands = &.{
            "status",                              "capabilities",                         "workspaces",                         "panes",
            "active",                              "inspect",                              "threads",                            "terminals",
            "herdr.open",                          "herdr.handoff",                        "herdr.unlink",                       "herdr.status",
            "surfaces",                            "surface.list",                         "surface.inspect",                    "surface.focus",
            "surface.clearAttention",              "notification.create",                  "notification.update",                "notification.clear",
            "processes",                           "workspace.select",                     "workspace.create",                   "workspace.rename",
            "workspace.identity",                  "workspace.close",                      "workspace.reopen",                   "workspace.archive",
            "pane.focus",                          "pane.split",                           "pane.resize",                        "pane.move",
            "pane.maximize",                       "pane.close",                           "chat.open",                          "chat.open.validate",
            "chat.present",                        "chat.open_subagent",                   "chat.status",                        "chat.transcript",
            "chat.draft.get",                      "chat.draft.set",                       "chat.draft.append",                  "chat.send",
            "chat.followup",                       "chat.stop",                            "chat.approve",                       "browser.open",
            "browser.navigate",                    "browser.tabOpen",                      "browser.status",                     "browser.close",
            "browser.toggle",                      "browser.back",                         "browser.forward",                    "browser.reload",
            "browser.focus",                       "browser.blur",                         "browser.restart",                    "browser.reset",
            "browser.pointerDown",                 "browser.pointerMove",                  "browser.pointerUp",                  "browser.toolbarHit",
            "browser.selectAllFocused",            "browser.copyFocused",                  "browser.pasteTextFocused",           "browser.eval",
            "browser.postJson",                    "browser.screenshot",                   "browser.inspector.enable",           "browser.inspector.disable",
            "browser.inspector.toggle",            "browser.inspector.mode",               "browser.inspector.menuOpen",         "browser.inspector.menuClose",
            "browser.overlay.workspaceMenuOpen",   "browser.overlay.workspaceMenuClose",   "browser.overlay.sidebarMenuOpen",    "browser.overlay.sidebarMenuClose",
            "browser.overlay.composerMenuOpen",    "browser.overlay.composerMenuClose",    "browser.overlay.workspaceModalOpen", "browser.overlay.workspaceModalClose",
            "browser.overlay.threadModalOpen",     "browser.overlay.threadModalClose",     "browser.overlay.imageModalOpen",     "browser.overlay.imageModalClose",
            "browser.overlay.transcriptModalOpen", "browser.overlay.transcriptModalClose", "palette.list",                       "palette.run",
            "terminal.open",                       "terminal.write",                       "terminal.key",                       "terminal.tail",
            "terminal.screen",                     "process.list",                         "process.inspect",                    "process.start",
            "process.stop",                        "process.restart",                      "process.logs",                       "agent.open",
            "stack.status",                        "stack.start",                          "stack.stop",                         "stack.restart",
            "workspace.processes",                 "workspace.checkCommand",               "workspace.acquireLease",             "workspace.releaseLease",
            "workspace.waitForResources",          "tab.select",                           "tab.add",                            "runtime.pair",
            "runtime.pair.status",
        },
        .events = &.{},
        .encodings = &.{"json"},
        .terminal_binary_frames = false,
        .mcp_bridge = true,
        .auth = "local-user-socket",
    });
}

/// Null with no open workspace: index 0 would name a workspace that does not exist.
fn writeSelectedWorkspaceIndex(s: *std.json.Stringify, state: *app_state.AppState) !void {
    if (state.project_controller.projects.items.len == 0) return s.write(null);
    try s.write(state.project_controller.selected_index);
}

fn workspacesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("selected_workspace_index");
    try writeSelectedWorkspaceIndex(&s, state);
    try s.objectField("workspaces");
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |project, index| {
        try s.beginObject();
        try s.objectField("index");
        try s.write(index);
        try s.objectField("id");
        try s.write(project.id);
        try s.objectField("label");
        try s.write(project.label);
        try s.objectField("path");
        try s.write(project.path);
        try s.objectField("archived");
        try s.write(project.archived);
        try s.objectField("icon_index");
        try s.write(project.icon_index);
        try s.objectField("color_index");
        try s.write(project.color_index);
        try s.objectField("thread_count");
        try s.write(project.threads.items.len);
        try s.objectField("pane_count");
        try s.write(project.workspace_layout.panes.items.len);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("closed_workspaces");
    try s.beginArray();
    for (state.project_controller.archived_projects.items, 0..) |project, index| {
        try s.beginObject();
        try s.objectField("index");
        try s.write(index);
        try s.objectField("id");
        try s.write(project.id);
        try s.objectField("label");
        try s.write(project.label);
        try s.objectField("path");
        try s.write(project.path);
        try s.objectField("closed");
        try s.write(true);
        try s.objectField("thread_count");
        try s.write(project.threads.items.len);
        try s.objectField("pane_count");
        try s.write(project.workspace_layout.panes.items.len);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn panesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    return try panesResponseForProject(allocator, id_value, state, project_index);
}

fn panesResponseForProject(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try writeProjectPanes(&s, state, project_index);
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn activeResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) ![]u8 {
    if (state.project_controller.projects.items.len == 0) return try errorResponseAlloc(allocator, id_value, "not_found", "no workspaces");
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    return try okValueResponse(allocator, id_value, .{
        .workspace_index = state.project_controller.selected_index,
        .workspace_id = project.id,
        .focused_pane_id = project.workspace_layout.focused_pane_id,
        .maximized_pane_id = project.workspace_layout.maximized_pane_id,
    });
}

fn threadsResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const project = &state.project_controller.projects.items[project_index];

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("selected_thread_index");
    try s.write(project.selected_thread_index);
    try s.objectField("threads");
    try s.beginArray();
    for (project.threads.items, 0..) |thread, index| {
        try writeThreadSummary(&s, thread, index);
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn terminalsResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndexNullable(state, params);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("terminals");
    try writeTerminalsArray(&s, state, project_index);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn herdrOpenResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (params != .object) return try errorResponseAlloc(allocator, id_value, "invalid_request", "herdr.open requires params");
    if (hasRetiredHerdrRemoteParam(params)) {
        return try errorResponseAlloc(
            allocator,
            id_value,
            "invalid_request",
            "remote Herdr parameters are no longer supported",
        );
    }
    const session = stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "herdr.open requires session");
    const workspace = stringParam(params, "herdr_workspace") orelse stringParam(params, "herdr-workspace") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "herdr.open requires herdr_workspace");
    const request: herdr.OpenRequest = .{
        .session = session,
        .herdr_workspace = workspace,
        .cwd = stringParam(params, "cwd"),
        .local_dir = stringParam(params, "local_dir") orelse stringParam(params, "local-dir"),
        .pane = stringParam(params, "pane"),
    };
    const result = state.openOrCreateHerdrWorkspace(request) catch |err| switch (err) {
        error.MissingHerdrSession, error.MissingHerdrWorkspace, error.EmptyProjectPath => return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err)),
        error.FileNotFound, error.NotDir, error.AccessDenied => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace directory not found"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    return try okValueResponse(allocator, id_value, result);
}

fn herdrHandoffResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (params != .object) return try errorResponseAlloc(allocator, id_value, "invalid_request", "herdr.handoff requires params");
    if (hasRetiredHerdrRemoteParam(params)) {
        return try errorResponseAlloc(
            allocator,
            id_value,
            "invalid_request",
            "remote Herdr parameters are no longer supported",
        );
    }
    const request: herdr.HandoffRequest = .{
        .session = stringParam(params, "session") orelse "default",
        .workspace = stringParam(params, "workspace") orelse stringParam(params, "project"),
        .all = boolParam(params, "all") orelse false,
        .dry_run = boolParam(params, "dry_run") orelse boolParam(params, "dry-run") orelse false,
    };
    var result = state.handoffHerdrWorkspaces(allocator, request) catch |err| switch (err) {
        error.MissingHerdrSession, error.EmptyHerdrWorkspaceSelector => return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err)),
        error.NoProjectSelected => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
        error.HerdrCommandFailed => return try errorResponseAlloc(allocator, id_value, "rejected", "Herdr command failed"),
        error.InvalidHerdrResponse => return try errorResponseAlloc(allocator, id_value, "rejected", "Herdr returned an unexpected response"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    defer result.deinit(allocator);
    return try okValueResponse(allocator, id_value, result);
}

fn hasRetiredHerdrRemoteParam(params: std.json.Value) bool {
    if (params != .object) return false;
    return params.object.get("remote") != null or
        params.object.get("remote_cwd") != null or
        params.object.get("remote-cwd") != null or
        params.object.get("profile") != null;
}

fn herdrUnlinkResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (params != .object) return try errorResponseAlloc(allocator, id_value, "invalid_request", "herdr.unlink requires params");
    const request: herdr.UnlinkRequest = .{
        .workspace = stringParam(params, "workspace") orelse stringParam(params, "project"),
        .all = boolParam(params, "all") orelse false,
    };
    var result = state.unlinkHerdrWorkspaces(allocator, request) catch |err| switch (err) {
        error.AmbiguousHerdrWorkspaceSelector, error.EmptyHerdrWorkspaceSelector => return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err)),
        error.NoProjectSelected => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    defer result.deinit(allocator);
    return try okValueResponse(allocator, id_value, result);
}

/// Pairs this desktop with a runtime from a `verde://pair` link, in the
/// visible Add connection wizard. Returns at once; poll `runtime.pair.status`.
fn runtimePairResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (params != .object) return try errorResponseAlloc(allocator, id_value, "invalid_request", "runtime.pair requires params");
    const link = stringParam(params, "link") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "runtime.pair requires link");
    const profile_id = runtime_connections.startAgentPairing(state, .{
        .link = link,
        .label = stringParam(params, "label"),
        .device_label = stringParam(params, "device_label"),
        .expect_runtime_id = stringParam(params, "expect_runtime_id"),
    }) catch |err| return switch (err) {
        error.WizardBusy => try errorResponseAlloc(allocator, id_value, "busy", "the Add connection window is in use; finish or close it first"),
        error.InvalidRequest => try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid link, label, device_label, or expect_runtime_id"),
        error.PairingNotStarted => try errorResponseAlloc(allocator, id_value, "pairing_failed", state.runtime_connections.wizardNotice()),
    };
    state.markDirty();
    return try okValueResponse(allocator, id_value, .{
        .profile_id = profile_id,
        .status = @tagName(runtime_connections.agentPairingStatus(state, profile_id)),
        .auto_trust = stringParam(params, "expect_runtime_id") != null,
    });
}

fn runtimePairStatusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (params != .object) return try errorResponseAlloc(allocator, id_value, "invalid_request", "runtime.pair.status requires params");
    const profile_id = stringParam(params, "profile_id") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "runtime.pair.status requires profile_id");
    const rc = &state.runtime_connections;
    const wizard_on_profile = if (rc.wizard_profile_id) |current| std.mem.eql(u8, current, profile_id) else false;
    return try okValueResponse(allocator, id_value, .{
        .profile_id = profile_id,
        .status = @tagName(runtime_connections.agentPairingStatus(state, profile_id)),
        .notice = if (wizard_on_profile and rc.wizard_open) rc.wizardNotice() else "",
    });
}

fn herdrStatusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_count");
    try s.write(state.project_controller.projects.items.len);
    try s.objectField("links");
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |*project, index| {
        const link = project.herdr_link orelse continue;
        try writeHerdrStatusLink(&s, state, project, index, link);
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeHerdrStatusLink(
    s: *std.json.Stringify,
    state: *app_state.AppState,
    project: *const app_state.Project,
    project_index: usize,
    link: app_state.HerdrWorkspaceLink,
) !void {
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("label");
    try s.write(project.label);
    try s.objectField("path");
    try s.write(project.path);
    try s.objectField("session");
    try s.write(link.session_name);
    try s.objectField("herdr_workspace");
    try s.write(link.workspace_id);
    try s.objectField("herdr_pane");
    if (link.last_pane_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("terminal_dock_id");
    if (link.attach_dock_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("terminal_pane_id");
    if (link.attach_pane_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("terminal_running");
    if (link.attach_dock_id) |dock_id| {
        if (state.projectTerminalDock(project_index, dock_id)) |dock| {
            try s.write(dock.hasRunningSession());
        } else {
            try s.write(false);
        }
    } else {
        try s.write(false);
    }
    try s.objectField("pane_links");
    try writeHerdrPaneLinks(s, link.pane_links.items);
    try s.objectField("updated_at_ms");
    try s.write(link.updated_at_ms);
    try s.endObject();
}

fn writeHerdrPaneLinks(s: *std.json.Stringify, pane_links: []const app_state.HerdrPaneLink) !void {
    try s.beginArray();
    for (pane_links) |pane_link| {
        try s.beginObject();
        try s.objectField("verde_pane_id");
        try s.write(pane_link.verde_pane_id);
        try s.objectField("herdr_tab_id");
        if (pane_link.herdr_tab_id) |value| try s.write(value) else try s.write(null);
        try s.objectField("herdr_pane_id");
        if (pane_link.herdr_pane_id) |value| try s.write(value) else try s.write(null);
        try s.objectField("provider");
        try s.write(@tagName(pane_link.provider));
        try s.objectField("presentation");
        try s.write(@tagName(pane_link.presentation));
        try s.objectField("provider_thread_id");
        if (pane_link.provider_thread_id) |value| try s.write(value) else try s.write(null);
        try s.objectField("provider_session_ref");
        if (pane_link.provider_session_ref) |value| try s.write(value) else try s.write(null);
        try s.objectField("cwd");
        if (pane_link.cwd) |value| try s.write(value) else try s.write(null);
        try s.objectField("title");
        if (pane_link.title) |value| try s.write(value) else try s.write(null);
        try s.objectField("updated_at_ms");
        try s.write(pane_link.updated_at_ms);
        try s.endObject();
    }
    try s.endArray();
}

fn surfacesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    _ = params;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("surfaces");
    try s.beginArray();
    for (state.surface_controller.surfaces.items) |*surface| try writeSurface(&s, state, surface);
    try writeLiveAgentSurfaceProjections(&s, state);
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn surfaceInspectResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const session_id = stringParam(params, "session_id") orelse stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "surface.inspect requires session_id");
    const surface = state.surfaceBySessionId(session_id) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "surface not found");
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("surface");
    try writeSurface(&s, state, surface);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn surfaceFocusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const session_id = stringParam(params, "session_id") orelse stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "surface.focus requires session_id");
    const surface = state.surfaceBySessionId(session_id) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "surface not found");
    const pane_id = surface.pane_id orelse return try errorResponseAlloc(allocator, id_value, "not_found", "surface has no pane");
    const project_index = resolveSurfaceProjectIndex(state, surface) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "surface workspace not found");
    state.project_controller.selected_index = project_index;
    const changed = state.focusCurrentProjectWorkspacePane(pane_id);
    _ = state.clearSurfaceAttentionBySession(session_id);
    return try okValueResponse(allocator, id_value, .{ .session_id = session_id, .workspace_index = project_index, .pane_id = pane_id, .focused = changed });
}

fn surfaceClearAttentionResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const session_id = stringParam(params, "session_id") orelse stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "surface.clearAttention requires session_id");
    const changed = state.clearSurfaceAttentionBySession(session_id);
    return try okValueResponse(allocator, id_value, .{ .session_id = session_id, .changed = changed });
}

fn notificationUpdateResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const session_id = stringParam(params, "session_id") orelse stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "notification requires session_id");
    const status = if (stringParam(params, "status")) |value| parseSurfaceStatus(value) orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid surface status") else null;
    const status_requests_attention = if (status) |value| value == .waiting or value == .@"error" else false;
    const requested_attention = boolParam(params, "attention") orelse if (status_requests_attention) true else null;
    const event_title = stringParam(params, "event_title") orelse stringParam(params, "title") orelse stringParam(params, "label");
    const event_body = stringParam(params, "event_body") orelse stringParam(params, "body");
    const proof = surfaceCommitProof(params);
    const status_changed_at_ms = intParam(params, "store_status_changed_at_ms");
    const completed_at_ms = intParam(params, "store_completed_at_ms");
    const durability: app_state.SurfaceDurability = if (proof) |commit_proof| verified: {
        const status_value = status orelse break :verified .durable;
        if (status_changed_at_ms == null or completed_at_ms == null) break :verified .durable;
        if (status_value == .idle) {
            switch (state.storage.classifySurfaceClearCommitProof(commit_proof, session_id) catch .invalid) {
                .current => break :verified .presentation_only,
                .superseded => return try supersededSurfaceResponse(allocator, id_value, session_id),
                .invalid => break :verified .durable,
            }
        }
        const provider_value = if (stringParam(params, "provider")) |value|
            if (parseSurfaceProvider(value)) |parsed| @tagName(parsed) else null
        else
            null;
        const durable_surface: headless.store.SurfaceState = .{
            .session_id = session_id,
            .workspace_id = stringParam(params, "workspace_id") orelse stringParam(params, "workspace") orelse "",
            .workspace_path = stringParam(params, "workspace_path") orelse "",
            .dock_id = u32Param(params, "dock_id") orelse u32Param(params, "dock") orelse 0,
            .pane_id = u32Param(params, "pane_id") orelse u32Param(params, "pane"),
            .provider = provider_value,
            .provider_thread_id = stringParam(params, "provider_thread_id"),
            .title = stringParam(params, "label") orelse stringParam(params, "title") orelse "",
            .status = @tagName(status_value),
            .status_changed_at_ms = status_changed_at_ms.?,
            .completed_at_ms = completed_at_ms.?,
            .last_event_title = event_title,
            .last_event_body = event_body,
        };
        switch (state.storage.classifySurfaceUpsertCommitProof(commit_proof, durable_surface) catch .invalid) {
            .current => {
                // Focus acknowledgement clears presentation before its
                // targeted Store clear finishes. Replaying that exact receipt
                // must not resurrect the completion during this window.
                const canonical = state_storage.protocolSurfaceToPersisted(durable_surface) orelse break :verified .durable;
                if (status_value == .done and state.containsSurfaceCompletionAcknowledgement(canonical)) {
                    return try supersededSurfaceResponse(allocator, id_value, session_id);
                }
                break :verified .presentation_only;
            },
            .superseded => return try supersededSurfaceResponse(allocator, id_value, session_id),
            .invalid => break :verified .durable,
        }
    } else .durable;
    const surface = try state.updateSurface(.{
        .session_id = session_id,
        .workspace_id = stringParam(params, "workspace_id") orelse stringParam(params, "workspace"),
        .workspace_path = stringParam(params, "workspace_path"),
        .dock_id = u32Param(params, "dock_id") orelse u32Param(params, "dock"),
        .pane_id = u32Param(params, "pane_id") orelse u32Param(params, "pane"),
        .provider = if (stringParam(params, "provider")) |value| parseSurfaceProvider(value) else null,
        .provider_thread_id = stringParam(params, "provider_thread_id"),
        .title = stringParam(params, "label") orelse stringParam(params, "title"),
        .status = status,
        .progress = floatParam(params, "progress"),
        .attention = requested_attention,
        .unread_increment = if (requested_attention orelse false) 1 else 0,
        .last_event_title = event_title,
        .last_event_body = event_body,
        .status_changed_at_ms = if (durability == .presentation_only) status_changed_at_ms else null,
        .completed_at_ms = if (durability == .presentation_only) completed_at_ms else null,
        .durability = durability,
    });
    return try surfaceResultResponse(allocator, id_value, state, surface);
}

fn notificationClearResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const session_id = stringParam(params, "session_id") orelse stringParam(params, "session") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "notification.clear requires session_id");
    const durability: app_state.SurfaceDurability = if (surfaceCommitProof(params)) |proof| classified: {
        switch (state.storage.classifySurfaceClearCommitProof(proof, session_id) catch .invalid) {
            .current => break :classified .presentation_only,
            .superseded => return try supersededSurfaceResponse(allocator, id_value, session_id),
            .invalid => break :classified .durable,
        }
    } else .durable;
    const surface = try state.updateSurface(.{
        .session_id = session_id,
        .clear = true,
        .durability = durability,
    });
    return try surfaceResultResponse(allocator, id_value, state, surface);
}

fn inspectResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const target = resolvePaneTarget(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");
    return try inspectPaneResponse(allocator, id_value, state, target.project_index, target.pane_id);
}

fn workspaceCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    if (std.mem.eql(u8, command, "processes")) {
        return try workspaceProcessesResponse(allocator, id_value, state, params);
    }
    if (std.mem.eql(u8, command, "checkCommand")) {
        return try workspaceCheckCommandResponse(allocator, id_value, state, params, false);
    }
    if (std.mem.eql(u8, command, "acquireLease")) {
        return try workspaceAcquireLeaseResponse(allocator, id_value, state, params);
    }
    if (std.mem.eql(u8, command, "releaseLease")) {
        return try workspaceReleaseLeaseResponse(allocator, id_value, state, params);
    }
    if (std.mem.eql(u8, command, "waitForResources")) {
        return try workspaceWaitForResourcesResponse(allocator, id_value, state, params);
    }
    if (std.mem.eql(u8, command, "select")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        if (!state.selectProjectAtIndex(project_index)) return try errorResponseAlloc(allocator, id_value, "rejected", "workspace select did not apply");
        return try workspacesResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "create")) {
        const path = stringParam(params, "path") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.create requires path");
        _ = state.createProjectFromPath(path) catch |err| switch (err) {
            error.EmptyProjectPath => return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace path cannot be empty"),
            error.ProjectAlreadyExists => return try errorResponseAlloc(allocator, id_value, "rejected", "workspace already exists"),
            error.FileNotFound, error.NotDir, error.AccessDenied => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace path not found"),
            else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
        };
        return try workspacesResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "rename")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        const label = stringParam(params, "label") orelse stringParam(params, "name") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.rename requires label");
        state.renameProjectAtIndex(project_index, label) catch |err| switch (err) {
            error.ProjectNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
            error.EmptyProjectName => return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace name cannot be empty"),
            else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
        };
        return try workspacesResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "identity")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        const project = state.project_controller.projects.items[project_index];
        const icon = identityParam(params, "icon", 16, project.icon_index) orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "icon must be 0-15 or \"auto\"");
        const color = identityParam(params, "color", 8, project.color_index) orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "color must be 0-7 or \"auto\"");
        state.setProjectIdentityAtIndex(project_index, icon.value, color.value) catch |err|
            return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err));
        return try workspacesResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "close") or std.mem.eql(u8, command, "archive")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        if (!state.closeProjectAtIndexResult(project_index)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "workspace close did not apply");
        }
        return try workspacesResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "reopen")) {
        const archived_index = resolveClosedProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "closed workspace not found");
        if (!state.reopenClosedProjectAtIndex(archived_index)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "workspace reopen did not apply");
        }
        return try workspacesResponse(allocator, id_value, state);
    }

    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

fn paneCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    const target = resolvePaneTarget(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");

    var changed = false;
    if (std.mem.eql(u8, command, "focus")) {
        changed = state.focusWorkspacePane(target.project_index, target.pane_id);
    } else if (std.mem.eql(u8, command, "split")) {
        const kind = stringParam(params, "kind") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "pane.split requires kind");
        const axis = parseAxis(stringParam(params, "axis") orelse "horizontal") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid split axis");
        changed = if (std.mem.eql(u8, kind, "chat"))
            state.splitWorkspacePaneWithChatAxis(target.project_index, target.pane_id, axis)
        else if (std.mem.eql(u8, kind, "terminal"))
            state.splitWorkspacePaneWithTerminalAxis(target.project_index, target.pane_id, axis)
        else
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid split kind");
    } else if (std.mem.eql(u8, command, "resize")) {
        const first: app_state.WorkspacePaneId = u32Param(params, "first") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "pane.resize requires first");
        const second: app_state.WorkspacePaneId = u32Param(params, "second") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "pane.resize requires second");
        const axis = parseAxis(stringParam(params, "axis") orelse "horizontal") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid resize axis");
        const ratio = floatParam(params, "ratio") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "pane.resize requires ratio");
        changed = state.resizeWorkspaceSplit(target.project_index, first, second, axis, ratio);
    } else if (std.mem.eql(u8, command, "move")) {
        const direction = parsePaneDirection(stringParam(params, "direction") orelse "right") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid pane direction");
        changed = state.moveWorkspacePaneInDirection(target.project_index, target.pane_id, direction);
    } else if (std.mem.eql(u8, command, "maximize")) {
        const mode = parsePaneMaximizeMode(stringParam(params, "mode") orelse "toggle") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "pane.maximize mode must be on, off, or toggle");
        const layout = &state.project_controller.projects.items[target.project_index].workspace_layout;
        const was_maximized = layout.maximized_pane_id == target.pane_id;
        const desired = switch (mode) {
            .on => true,
            .off => false,
            .toggle => !was_maximized,
        };
        if (desired != was_maximized) {
            changed = if (desired)
                state.maximizeWorkspacePane(target.project_index, target.pane_id)
            else
                state.clearWorkspacePaneMaximized(target.project_index);
            if (!changed) return try errorResponseAlloc(allocator, id_value, "rejected", "pane maximize operation did not apply");
        }
        return try paneMaximizeResponse(allocator, id_value, state, target, mode, desired != was_maximized);
    } else if (std.mem.eql(u8, command, "close")) {
        changed = state.closeWorkspacePane(target.project_index, target.pane_id);
    } else {
        return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
    }

    if (!changed) return try errorResponseAlloc(allocator, id_value, "rejected", "pane operation did not apply");
    return try panesResponseForProject(allocator, id_value, state, target.project_index);
}

/// `tab.select` and `tab.add` operate on workspace tabs (one per split tile),
/// so agents can drive the strip without re-deriving the pane grouping rule.
fn tabCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");

    if (std.mem.eql(u8, command, "select")) {
        const tab_id = resolveTabId(state, project_index, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "tab not found");
        if (!state.selectWorkspaceTab(project_index, tab_id)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "tab select did not apply");
        }
        return try panesResponseForProject(allocator, id_value, state, project_index);
    }
    if (std.mem.eql(u8, command, "add")) {
        // Omitted kind defers to the user's ui.workspace_new_tab_pane preference.
        const kind: ?app_config.WorkspaceSplitDefaultPane = if (stringParam(params, "kind")) |kind_name|
            app_config.WorkspaceSplitDefaultPane.parse(kind_name) orelse
                return try errorResponseAlloc(allocator, id_value, "invalid_request", "tab.add kind must be chat or terminal")
        else
            null;
        const layout = &state.project_controller.projects.items[project_index].workspace_layout;
        const tabs_before = layout.visibleTabCount();
        if (paramIsNonNull(params, "focus") and boolParam(params, "focus") == null)
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "tab.add focus must be a boolean");
        state.addWorkspaceTabWithFocus(project_index, kind, boolParam(params, "focus") orelse true);
        const tabs_after = layout.visibleTabCount();
        if (tabs_after <= tabs_before) return try errorResponseAlloc(allocator, id_value, "rejected", "tab add did not apply");
        return try panesResponseForProject(allocator, id_value, state, project_index);
    }
    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

/// Accepts `tab`/`tab_id` (stable id), `index` (strip position), or `pane`/`pane_id`
/// (any member pane) so callers can address a tab however `panes` reported it.
fn resolveTabId(state: *app_state.AppState, project_index: usize, params: std.json.Value) ?app_state.WorkspaceTabId {
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    const tab_buffer = state.allocator.alloc(app_state.WorkspaceTab, layout.panes.items.len) catch return null;
    defer state.allocator.free(tab_buffer);
    const tabs = app_state.workspace_tabs.collect(layout, tab_buffer);
    if (u32Param(params, "tab") orelse u32Param(params, "tab_id")) |tab_id| {
        return if (app_state.workspace_tabs.indexOfTab(tabs, tab_id) != null) tab_id else null;
    }
    if (u32Param(params, "index")) |index| {
        return if (index < tabs.len) tabs[index].id else null;
    }
    if (u32Param(params, "pane") orelse u32Param(params, "pane_id")) |pane_id| {
        return app_state.workspace_tabs.tabIdForPane(layout, pane_id);
    }
    return null;
}

const PaneMaximizeMode = enum { on, off, toggle };

fn parsePaneMaximizeMode(value: []const u8) ?PaneMaximizeMode {
    return std.meta.stringToEnum(PaneMaximizeMode, value);
}

fn paneMaximizeResponse(
    allocator: std.mem.Allocator,
    id_value: std.json.Value,
    state: *app_state.AppState,
    target: PaneTarget,
    mode: PaneMaximizeMode,
    changed: bool,
) ![]u8 {
    const maximized_pane_id = state.project_controller.projects.items[target.project_index].workspace_layout.maximized_pane_id;
    return try okValueResponse(allocator, id_value, .{
        .workspace_index = target.project_index,
        .pane_id = target.pane_id,
        .mode = @tagName(mode),
        .changed = changed,
        .maximized = maximized_pane_id == target.pane_id,
        .maximized_pane_id = maximized_pane_id,
    });
}

fn chatCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    if (std.mem.eql(u8, command, "open")) return try chatOpenResponse(allocator, id_value, state, params, false);
    if (std.mem.eql(u8, command, "open.validate")) return try chatOpenResponse(allocator, id_value, state, params, true);
    if (std.mem.eql(u8, command, "present")) return try chatPresentResponse(allocator, id_value, state, params);
    if (std.mem.eql(u8, command, "open_subagent")) return try chatOpenSubagentResponse(allocator, id_value, state, params);

    const target = resolvePaneTarget(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "chat pane not found");
    if (!targetIsChat(state, target)) return try errorResponseAlloc(allocator, id_value, "invalid_target", "target pane is not a chat pane");

    if (std.mem.eql(u8, command, "status")) return try chatStatusResponse(allocator, id_value, state, target.project_index, target.pane_id);
    if (std.mem.eql(u8, command, "transcript")) return try chatTranscriptResponse(allocator, id_value, state, target.project_index, target.pane_id);
    if (std.mem.eql(u8, command, "draft.get")) return try chatStatusResponse(allocator, id_value, state, target.project_index, target.pane_id);

    var accepted = false;
    if (std.mem.eql(u8, command, "draft.set")) {
        const text = stringParam(params, "text") orelse "";
        persistExternalChatDraft(state, target, text, false) catch |err|
            return try errorResponseAlloc(allocator, id_value, "persistence_failed", @errorName(err));
        accepted = try state.setWorkspaceChatPaneDraftForProject(target.project_index, target.pane_id, text, false);
    } else if (std.mem.eql(u8, command, "draft.append")) {
        const text = stringParam(params, "text") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.draft.append requires text");
        persistExternalChatDraft(state, target, text, true) catch |err|
            return try errorResponseAlloc(allocator, id_value, "persistence_failed", @errorName(err));
        accepted = try state.setWorkspaceChatPaneDraftForProject(target.project_index, target.pane_id, text, true);
    } else if (std.mem.eql(u8, command, "send")) {
        accepted = try state.sendWorkspaceChatPanePromptForProject(target.project_index, target.pane_id, stringParam(params, "prompt"));
    } else if (std.mem.eql(u8, command, "followup")) {
        const prompt = stringParam(params, "prompt") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.followup requires prompt");
        // What waits here counts as the person's own and may go back into the
        // composer. The daemon's method knows agents and keeps their name.
        if (approval_policy.fromAgent(params.object))
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "agents send chat.followup to the daemon, or use send_chat_message");
        accepted = try state.followupWorkspaceChatPanePromptForProject(target.project_index, target.pane_id, prompt);
    } else if (std.mem.eql(u8, command, "stop")) {
        const via_agent = params == .object and approval_policy.fromAgent(params.object);
        accepted = state.stopWorkspaceChatPaneForProject(target.project_index, target.pane_id, via_agent);
        if (!accepted and via_agent) return try errorResponseAlloc(allocator, id_value, approval_policy.REFUSAL_CODE, approval_policy.REFUSAL);
    } else if (std.mem.eql(u8, command, "approve")) {
        const decision = parseApprovalDecision(stringParam(params, "decision") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.approve requires decision")) orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid approval decision");
        const turn_id = stringParam(params, "turn_id");
        const call_id = stringParam(params, "call_id");
        if (turn_id == null or call_id == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.approve requires the turn_id and call_id that chat.status shows under pending_approval");
        switch (state.approveWorkspaceChatPaneForProject(target.project_index, target.pane_id, turn_id.?, call_id.?, decision)) {
            .sent, .queued => accepted = true,
            .gone => return try errorResponseAlloc(allocator, id_value, "not_found", headless.provider_types.APPROVAL_GONE),
            .failed, .too_early => {},
        }
    } else {
        return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
    }

    if (!accepted) return try errorResponseAlloc(allocator, id_value, "rejected", "chat operation did not apply");
    return try chatStatusResponse(allocator, id_value, state, target.project_index, target.pane_id);
}

fn persistExternalChatDraft(state: *app_state.AppState, target: PaneTarget, text: []const u8, append: bool) !void {
    const project = &state.project_controller.projects.items[target.project_index];
    const pane = project.workspace_layout.paneById(target.pane_id) orelse return error.ChatPaneNotFound;
    const thread_index = switch (pane.ref) {
        .chat => |chat_ref| chat_ref.thread_index,
        else => return error.ChatPaneNotFound,
    };
    if (thread_index >= project.threads.items.len) return error.ChatThreadNotFound;
    const thread = &project.threads.items[thread_index];
    _ = try state.storage.setChatDraft(project.id, thread.local_thread_id, text, append);
}

const ParsedChatOpenSettings = struct {
    reasoning_effort: ?app_state.ReasoningEffort,
    reasoning_variant: ?[]const u8,
    fast_mode: ?app_state.FastMode,
};

fn parseChatOpenSettings(params: std.json.Value) error{
    InvalidReasoningEffortType,
    InvalidReasoningEffortValue,
    InvalidReasoningVariantType,
    InvalidFastModeType,
}!ParsedChatOpenSettings {
    const reasoning_effort_name = stringParam(params, "reasoning_effort");
    if (paramIsNonNull(params, "reasoning_effort") and reasoning_effort_name == null) {
        return error.InvalidReasoningEffortType;
    }
    const reasoning_effort = if (reasoning_effort_name) |name|
        std.meta.stringToEnum(app_state.ReasoningEffort, name) orelse return error.InvalidReasoningEffortValue
    else
        null;
    const reasoning_variant = stringParam(params, "reasoning_variant");
    if (paramIsNonNull(params, "reasoning_variant") and reasoning_variant == null) {
        return error.InvalidReasoningVariantType;
    }
    if (paramIsNonNull(params, "fast_mode") and boolParam(params, "fast_mode") == null) {
        return error.InvalidFastModeType;
    }
    const fast_mode: ?app_state.FastMode = if (boolParam(params, "fast_mode")) |enabled|
        if (enabled) .on else .off
    else
        null;
    return .{
        .reasoning_effort = reasoning_effort,
        .reasoning_variant = reasoning_variant,
        .fast_mode = fast_mode,
    };
}

/// The daemon-listed row for the requested model (see `OpenChatRequest.listed_model`);
/// null when absent. Strings live in `arena`.
fn parseListedModel(arena: std.mem.Allocator, params: std.json.Value) error{ InvalidListedModel, OutOfMemory }!?app_state.ModelOption {
    if (params != .object) return null;
    const value = params.object.get("listed_model") orelse return null;
    if (value == .null) return null;
    return try provider_models.listedModelOption(arena, value);
}

fn chatOpenResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, validate_only: bool) ![]u8 {
    var listed_arena: std.heap.ArenaAllocator = .init(allocator);
    defer listed_arena.deinit();
    const listed_model = parseListedModel(listed_arena.allocator(), params) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidListedModel => return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open listed_model must be a provider.models.list row"),
    };
    _ = stringParam(params, "workspace_id") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open requires an explicit workspace_id");
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");

    const provider_name = stringParam(params, "provider") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open requires provider");
    const provider = parseProvider(provider_name) orelse
        return try errorResponseAlloc(allocator, id_value, "unsupported_provider", "chat.open provider must be one of: opencode, codex, claude, cursor");

    const model_ref = stringParam(params, "model");
    if (paramIsNonNull(params, "model") and model_ref == null) {
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open model must be a string");
    }
    const creation_settings = parseChatOpenSettings(params) catch |err| switch (err) {
        error.InvalidReasoningEffortType => return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open reasoning_effort must be a string"),
        error.InvalidReasoningEffortValue => return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open reasoning_effort must be one of: minimal, low, medium, high, xhigh, max, ultra, persistent"),
        error.InvalidReasoningVariantType => return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open reasoning_variant must be a string"),
        error.InvalidFastModeType => return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open fast_mode must be a boolean"),
    };
    const axis_name = stringParam(params, "axis") orelse "horizontal";
    const axis = parseAxis(axis_name) orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid chat.open split axis");
    if (paramIsNonNull(params, "focus") and boolParam(params, "focus") == null) {
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open focus must be a boolean");
    }
    const focus = boolParam(params, "focus") orelse true;

    const target_value = if (params == .object)
        params.object.get("target_pane_id") orelse params.object.get("pane")
    else
        null;
    var target_pane_id: ?app_state.WorkspacePaneId = null;
    if (target_value) |value| switch (value) {
        .null => {},
        else => {
            const raw_target = jsonInt(value) orelse
                return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open target_pane_id must be a non-negative integer");
            if (raw_target < 0 or raw_target > std.math.maxInt(app_state.WorkspacePaneId)) {
                return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open target_pane_id is out of range");
            }
            target_pane_id = @intCast(raw_target);
        },
    };

    if (target_pane_id) |pane_id| {
        if (state.project_controller.projects.items[project_index].workspace_layout.paneById(pane_id) == null) {
            return try errorResponseAlloc(allocator, id_value, "not_found", "target pane not found");
        }
    }
    if (validate_only) {
        const selected_model = model_ref orelse state.cachedDefaultModelRefForProvider(provider);
        const listed = if (listed_model) |option| std.mem.eql(u8, option.value.?, selected_model) else false;
        if (!listed and !state.providerSupportsModel(provider, selected_model)) {
            return try errorResponseAlloc(allocator, id_value, "invalid_model", "model is not available for the requested provider (call list_models to see valid model IDs)");
        }
        const request: app_state.OpenChatRequest = .{
            .provider = provider,
            .model_ref = selected_model,
            .reasoning_effort = creation_settings.reasoning_effort,
            .reasoning_variant = creation_settings.reasoning_variant,
            .fast_mode = creation_settings.fast_mode,
            .listed_model = listed_model,
        };
        const reasoning = switch (try state.checkChatReasoningAlloc(listed_arena.allocator(), request, selected_model)) {
            .ok => |choices| choices,
            .refused => |message| return try errorResponseAlloc(allocator, id_value, "unsupported_combination", message),
        };
        const settings = state.resolveChatCreationSettings(request, selected_model) catch |err| return try errorResponseAlloc(allocator, id_value, "unsupported_combination", switch (err) {
            error.UnsupportedFastMode => "fast_mode is not supported by the requested provider and model",
            else => @errorName(err),
        });
        return try okValueResponse(allocator, id_value, .{
            .workspace_id = state.project_controller.projects.items[project_index].id,
            .provider = @tagName(provider),
            .model = selected_model,
            .reasoning_effort = if (settings.reasoning_effort) |value| @tagName(value) else null,
            .reasoning_variant = settings.reasoning_variant,
            .fast_mode = settings.fast_mode == .on,
            .reasoning_choices = reasoning,
            .target_pane_id = target_pane_id,
            .axis = axis_name,
            .focus = focus,
        });
    }

    const result = state.openWorkspaceChat(project_index, .{
        .provider = provider,
        .model_ref = model_ref,
        .reasoning_effort = creation_settings.reasoning_effort,
        .reasoning_variant = creation_settings.reasoning_variant,
        .fast_mode = creation_settings.fast_mode,
        .target_pane_id = target_pane_id,
        .axis = axis,
        .focus = focus,
        .listed_model = listed_model,
    }) catch |err| switch (err) {
        error.ProjectNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
        error.TargetPaneNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "target pane not found"),
        error.InvalidModel => return try errorResponseAlloc(allocator, id_value, "invalid_model", "model is not available for the requested provider (call list_models to see valid model IDs)"),
        error.ConflictingReasoningSettings => return try errorResponseAlloc(allocator, id_value, "unsupported_combination", "reasoning_effort and reasoning_variant cannot both be set"),
        error.UnsupportedReasoningEffort => return try errorResponseAlloc(allocator, id_value, "unsupported_combination", "reasoning_effort is not supported by the requested provider and model"),
        error.UnsupportedReasoningVariant => return try errorResponseAlloc(allocator, id_value, "unsupported_combination", "reasoning_variant is not supported by the requested provider and model"),
        error.UnsupportedFastMode => return try errorResponseAlloc(allocator, id_value, "unsupported_combination", "fast_mode is not supported by the requested provider and model"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    const project = &state.project_controller.projects.items[project_index];
    const thread = &project.threads.items[result.thread_index];
    return try chatOpenResultResponse(
        allocator,
        id_value,
        project.id,
        project_index,
        result,
        thread.local_thread_id,
        thread.*,
    );
}

fn chatPresentResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    if (paramIsNonNull(params, "workspace_id") and stringParam(params, "workspace_id") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present workspace_id must be a string");
    _ = stringParam(params, "workspace_id") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present requires workspace_id");
    _ = resolveProjectIndex(state, params);
    if (paramIsNonNull(params, "local_thread_id") and stringParam(params, "local_thread_id") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present local_thread_id must be a string");
    const local_thread_id = stringParam(params, "local_thread_id") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present requires local_thread_id");
    if (paramIsNonNull(params, "axis") and stringParam(params, "axis") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present axis must be a string");
    const axis = parseAxis(stringParam(params, "axis") orelse "horizontal") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid chat.present split axis");
    if (paramIsNonNull(params, "focus") and boolParam(params, "focus") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present focus must be a boolean");
    const focus = boolParam(params, "focus") orelse true;
    if (paramIsNonNull(params, "placement") and stringParam(params, "placement") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present placement must be a string");
    const placement = stringParam(params, "placement") orelse "pane";
    const background = std.mem.eql(u8, placement, "background");
    if (!background and !std.mem.eql(u8, placement, "pane")) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present placement must be pane or background");
    if (paramIsNonNull(params, "store_revision") and intParam(params, "store_revision") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present store_revision must be a non-negative integer");
    const raw_store_revision = intParam(params, "store_revision") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present requires store_revision");
    if (raw_store_revision < 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present store_revision must be a non-negative integer");
    const expected_revision: u64 = @intCast(raw_store_revision);
    if (paramIsNonNull(params, "target_pane_id") and intParam(params, "target_pane_id") == null) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present target_pane_id must be a non-negative integer");
    const raw_target = intParam(params, "target_pane_id");
    const target_pane_id: ?app_state.WorkspacePaneId = if (raw_target) |value| blk: {
        if (value < 0 or value > std.math.maxInt(app_state.WorkspacePaneId)) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.present target_pane_id is out of range");
        break :blk @intCast(value);
    } else null;
    const projection_status = state.requestDaemonProjectionForPresentation(expected_revision);
    const observed_revision = state.daemonProjectionObservedRevision();
    switch (projection_status) {
        .pending => return try projectionRevisionErrorResponseAlloc(allocator, id_value, "projection_pending", "durable revision is not yet present in the GUI projection", expected_revision, observed_revision),
        .refresh_unavailable => return try projectionRevisionErrorResponseAlloc(allocator, id_value, "projection_refresh_unavailable", "GUI projection refresh is unavailable", expected_revision, observed_revision),
        .applied => {},
    }
    const project_index = resolveProjectIndex(state, params) orelse return try errorResponseAlloc(allocator, id_value, "projection_identity_missing", "workspace is absent from the applied GUI projection");
    if (background) {
        // Background chats (every MCP/CLI-created chat by default) are listed
        // in the sidebar while they run; no pane or tab is made and focus,
        // selection and layout stay exactly where the user left them.
        const project = &state.project_controller.projects.items[project_index];
        const thread_index = for (project.threads.items, 0..) |thread, index| {
            if (std.mem.eql(u8, thread.local_thread_id, local_thread_id)) break index;
        } else return try errorResponseAlloc(allocator, id_value, "projection_identity_missing", "thread is absent from the applied GUI projection");
        return try chatBackgroundResultResponse(allocator, id_value, project.id, project_index, thread_index, local_thread_id, observed_revision);
    }
    const result = state.presentWorkspaceChat(project_index, .{
        .local_thread_id = local_thread_id,
        .target_pane_id = target_pane_id,
        .axis = axis,
        .focus = focus,
    }) catch |err| switch (err) {
        error.ProjectionPending => return try errorResponseAlloc(allocator, id_value, "projection_identity_missing", "thread is absent from the applied GUI projection"),
        error.TargetPaneNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "target pane not found"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    const project = &state.project_controller.projects.items[project_index];
    return try chatPresentResultResponse(allocator, id_value, project.id, project_index, result, local_thread_id, observed_revision);
}

fn chatOpenSubagentResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const parent_local_thread_id = stringParam(params, "parent_local_thread_id") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent requires parent_local_thread_id");
    if (paramIsNonNull(params, "axis") and stringParam(params, "axis") == null)
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent axis must be a string");
    const axis = parseAxis(stringParam(params, "axis") orelse "vertical") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid chat.open_subagent split axis");
    if (paramIsNonNull(params, "focus") and boolParam(params, "focus") == null)
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent focus must be a boolean");
    const focus = boolParam(params, "focus") orelse true;
    if (paramIsNonNull(params, "target_pane_id") and intParam(params, "target_pane_id") == null)
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent target_pane_id must be a non-negative integer");
    const raw_target = intParam(params, "target_pane_id");
    const target_pane_id: ?app_state.WorkspacePaneId = if (raw_target) |value| blk: {
        if (value < 0 or value > std.math.maxInt(app_state.WorkspacePaneId))
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent target_pane_id is out of range");
        break :blk @intCast(value);
    } else null;
    const raw_message_index = intParam(params, "message_index");
    const message_index: ?usize = if (raw_message_index) |value| blk: {
        if (value < 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "chat.open_subagent message_index must be a non-negative integer");
        break :blk @intCast(value);
    } else null;
    const result = state.openSubagent(project_index, .{
        .parent_local_thread_id = parent_local_thread_id,
        .tool_call_id = stringParam(params, "tool_call_id"),
        .message_id = stringParam(params, "message_id"),
        .message_index = message_index,
        .target_pane_id = target_pane_id,
        .axis = axis,
        .focus = focus,
    }) catch |err| switch (err) {
        error.ProjectNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
        error.ParentThreadNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "parent thread not found"),
        error.SourceNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "subagent tool call not found"),
        error.NotASubagent => return try errorResponseAlloc(allocator, id_value, "invalid_request", "message is not a subagent tool call"),
        error.TargetPaneNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "target pane not found"),
        else => return try errorResponseAlloc(allocator, id_value, "internal_error", @errorName(err)),
    };
    const project = &state.project_controller.projects.items[project_index];
    const local_thread_id = project.threads.items[result.thread_index].local_thread_id;
    return try okValueResponse(allocator, id_value, .{
        .workspace_id = project.id,
        .workspace_index = project_index,
        .pane_id = result.pane_id,
        .thread_id = local_thread_id,
        .local_thread_id = local_thread_id,
        .thread_index = result.thread_index,
        .focused = result.focused,
        .presentation = if (result.presentation_existing) "existing" else "created",
    });
}

/// A durable chat the GUI now lists without a pane (`placement: background`).
fn chatBackgroundResultResponse(allocator: std.mem.Allocator, id_value: std.json.Value, workspace_id: []const u8, workspace_index: usize, thread_index: usize, thread_id: []const u8, projected_store_revision: u64) ![]u8 {
    return try okValueResponse(allocator, id_value, .{
        .workspace_id = workspace_id,
        .workspace_index = workspace_index,
        .thread_id = thread_id,
        .local_thread_id = thread_id,
        .presented = false,
        .presentation_status = "background",
        .thread_index = thread_index,
        .focused = false,
        .projected_store_revision = projected_store_revision,
    });
}

test "chat.present background lists crew without a pane; pane placement is the explicit opt-in" {
    const allocator = std.testing.allocator;
    const storage_mod = @import("../state/storage.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }

    // The user's workspace: their own chat open and focused in a tab.
    var target = try app_state.Project.init(allocator, "ws-crew", "Crew target", "/tmp/ws-crew", 0);
    const crew_index = target.addThread(allocator) catch |err| {
        target.deinit(allocator);
        return err;
    };
    target.selected_thread_index = 0;
    state.project_controller.projects.append(allocator, target) catch |err| {
        target.deinit(allocator);
        return err;
    };
    const project_index = state.project_controller.projects.items.len - 1;
    state.project_controller.selected_index = project_index;
    const project = &state.project_controller.projects.items[project_index];
    const crew_id = try allocator.dupe(u8, project.threads.items[crew_index].local_thread_id);
    defer allocator.free(crew_id);
    const pane_count = project.workspace_layout.panes.items.len;
    const focused = project.workspace_layout.focused_pane_id;
    try std.testing.expect(!project.hasChatPaneForThread(crew_index));

    const params_json = try std.fmt.allocPrint(allocator, "{{\"workspace_id\":\"ws-crew\",\"local_thread_id\":\"{s}\",\"store_revision\":0,\"focus\":false,\"placement\":\"background\"}}", .{crew_id});
    defer allocator.free(params_json);
    const params = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer params.deinit();
    const background = try chatPresentResponse(allocator, .{ .integer = 1 }, &state, params.value);
    defer allocator.free(background);
    try std.testing.expect(std.mem.indexOf(u8, background, "\"presentation_status\":\"background\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, background, "\"presented\":false") != null);
    // No pane or tab; focus, selected workspace and selected chat unchanged.
    try std.testing.expectEqual(pane_count, project.workspace_layout.panes.items.len);
    try std.testing.expectEqual(focused, project.workspace_layout.focused_pane_id);
    try std.testing.expectEqual(project_index, state.project_controller.selected_index);
    try std.testing.expectEqual(@as(usize, 0), project.selected_thread_index);
    try std.testing.expect(!project.hasChatPaneForThread(crew_index));

    // While its turn runs the crew chat is listed under Active in the sidebar.
    project.threads.items[crew_index].send_state.status = .pending;
    var rows: [64]sidebar_ui.ActivityRow = undefined;
    const activity = sidebar_ui.collectActivityRows(&state, false, &rows);
    var listed = false;
    for (activity.active) |row| switch (row.target) {
        .thread => |index| listed = listed or (row.project_index == project_index and index == crew_index),
        else => {},
    };
    project.threads.items[crew_index].send_state.status = .idle;
    try std.testing.expect(listed);

    // Explicit opt-in (present: true / present_chat): a pane, focus kept.
    const pane_json = try std.mem.replaceOwned(u8, allocator, params_json, "\"background\"", "\"pane\"");
    defer allocator.free(pane_json);
    const pane_params = try std.json.parseFromSlice(std.json.Value, allocator, pane_json, .{});
    defer pane_params.deinit();
    const presented = try chatPresentResponse(allocator, .{ .integer = 2 }, &state, pane_params.value);
    defer allocator.free(presented);
    try std.testing.expect(std.mem.indexOf(u8, presented, "\"presentation\":\"created\"") != null);
    try std.testing.expect(project.hasChatPaneForThread(crew_index));
    try std.testing.expectEqual(focused, project.workspace_layout.focused_pane_id);

    // A background chat can later be dragged from the sidebar into a tab.
    const later_index = try project.addThread(allocator);
    project.selected_thread_index = 0;
    const later_id = try allocator.dupe(u8, project.threads.items[later_index].local_thread_id);
    defer allocator.free(later_id);
    const later_json = try std.mem.replaceOwned(u8, allocator, params_json, crew_id, later_id);
    defer allocator.free(later_json);
    const later_params = try std.json.parseFromSlice(std.json.Value, allocator, later_json, .{});
    defer later_params.deinit();
    const later = try chatPresentResponse(allocator, .{ .integer = 4 }, &state, later_params.value);
    defer allocator.free(later);
    try std.testing.expect(!project.hasChatPaneForThread(later_index));
    const user_tab = app_state.workspace_tabs.tabIdForPane(&project.workspace_layout, focused.?) orelse return error.TestExpectedEqual;
    try std.testing.expect(state.dropChatIntoWorkspaceTab(project_index, later_index, .{ .tab = user_tab }));
    const dropped = project.workspace_layout.visibleChatPaneIdForThread(later_index) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(user_tab, app_state.workspace_tabs.tabIdForPane(&project.workspace_layout, dropped).?);

    // Unknown placements are rejected rather than guessed.
    const bad_json = try std.mem.replaceOwned(u8, allocator, params_json, "\"background\"", "\"tab\"");
    defer allocator.free(bad_json);
    const bad_params = try std.json.parseFromSlice(std.json.Value, allocator, bad_json, .{});
    defer bad_params.deinit();
    const rejected = try chatPresentResponse(allocator, .{ .integer = 3 }, &state, bad_params.value);
    defer allocator.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "invalid_request") != null);
}

fn chatPresentResultResponse(allocator: std.mem.Allocator, id_value: std.json.Value, workspace_id: []const u8, workspace_index: usize, result: app_state.OpenChatResult, thread_id: []const u8, projected_store_revision: u64) ![]u8 {
    return try okValueResponse(allocator, id_value, .{
        .workspace_id = workspace_id,
        .workspace_index = workspace_index,
        .pane_id = result.pane_id,
        .thread_id = thread_id,
        .local_thread_id = thread_id,
        .presented = true,
        .presentation_status = "presented",
        .presentation = if (result.presentation_existing) "existing" else "created",
        .thread_index = result.thread_index,
        .focused = result.focused,
        .projected_store_revision = projected_store_revision,
    });
}

fn browserCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    const project_index = if (std.mem.eql(u8, command, "open"))
        resolveProjectIndex(state, params)
    else
        browserCommandProjectIndex(state, params);
    if (project_index) |index| {
        if (std.mem.eql(u8, command, "target")) return try browserTargetResponse(allocator, id_value, state, index, params);
        if (std.mem.eql(u8, command, "owner")) return try okValueResponse(allocator, id_value, .{
            .thread_id = browserChatOfPane(state, index, u32Param(params, "pane_id") orelse 0, stringParam(params, "thread_id")),
        });
        if (std.mem.eql(u8, command, "place")) return try browserPlaceResponse(allocator, id_value, state, index, params);
        if (index != state.project_controller.selected_index and !backgroundBrowserCommandAllowed(command)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "browser presentation commands require the selected workspace");
        }
        const target_pane_id = browserCommandTargetPane(state, index, params, std.mem.eql(u8, command, "open")) catch |err|
            return try browserTargetError(allocator, id_value, err);
        var access = try browser_runtime_access.Scope(@TypeOf(state.browser_controller)).begin(state, index, target_pane_id);
        defer access.end(state);
        defer if (!std.mem.eql(u8, command, "status")) browser_state_controller.finishBackgroundBrowserAccess(state);
        const notice = state.sidebar_notice_storage;
        const notice_time = state.sidebar_notice_set_at_ms;
        defer if (access.saved != null) {
            state.sidebar_notice_storage = notice;
            state.sidebar_notice_set_at_ms = notice_time;
        };
        return try browserCommandResponseInScope(allocator, id_value, state, params, command, target_pane_id);
    }
    return try browserCommandResponseInScope(allocator, id_value, state, params, command, null);
}

fn browserTargetError(allocator: std.mem.Allocator, id_value: std.json.Value, err: anyerror) ![]u8 {
    return switch (err) {
        error.BrowserThreadNotFound => errorResponseAlloc(allocator, id_value, "not_found", "thread_id is not a chat in this workspace"),
        error.BrowserThreadHasNoBrowser => errorResponseAlloc(allocator, id_value, "rejected", "no browser is open in this thread's tab; call open_browser with thread_id first"),
        error.BrowserPaneNotFound => errorResponseAlloc(allocator, id_value, "not_found", "pane_id is not a browser pane in this workspace"),
        error.BrowserOfAnotherChat => errorResponseAlloc(allocator, id_value, "thread_required", BROWSER_OF_ANOTHER_CHAT),
        error.BrowserDisabled => errorResponseAlloc(allocator, id_value, "unsupported", "browser runtime is disabled"),
        else => err,
    };
}

/// The pane a call works on, null when it has none yet, and what a person calls
/// its workspace. A supervised chat's call asks once, names it in its question
/// and goes on with the number: what a name leads to can change meanwhile.
/// Changes nothing.
fn browserPlaceResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, params: std.json.Value) ![]u8 {
    const pane_id: ?u32 = browserCommandTargetPane(state, project_index, params, false) catch |err| switch (err) {
        error.BrowserThreadHasNoBrowser => null,
        else => return try browserTargetError(allocator, id_value, err),
    } orelse if (stringParam(params, "thread_id") == null) state.browserPaneIdInWorkspace(project_index) else null;
    const project = &state.project_controller.projects.items[project_index];
    return try okValueResponse(allocator, id_value, .{ .pane_id = pane_id, .workspace_id = project.id, .workspace_name = project.label });
}

/// Browser pane a command addresses. An explicit `pane_id` wins; `thread_id`
/// picks the side-panel browser of the tab showing that chat, created for
/// `open` so agents get a browser in their own tabspace. A `thread_id` never
/// falls back to another browser: an agent addressing its own tab must not
/// drive the user's page. Without either, the workspace's live browser, then
/// its most recently used hidden one. An agent's call that found none sends
/// `pane_id` 0, and does not get one that has become a chat's since.
fn browserCommandTargetPane(state: *app_state.AppState, project_index: usize, params: std.json.Value, create: bool) !?u32 {
    const project = &state.project_controller.projects.items[project_index];
    const layout = &project.workspace_layout;
    if (u32Param(params, "pane_id")) |pane_id| {
        if (pane_id == 0) {
            if (browserUnnamedPane(state, project_index, create)) |found| if (browserPaneIsAChats(state, project_index, found)) return error.BrowserOfAnotherChat;
            return browserLivePane(state, project_index);
        }
        if (layout.paneById(pane_id)) |pane| {
            if (pane.ref == .browser) return pane_id;
        }
        return error.BrowserPaneNotFound;
    }
    if (stringParam(params, "thread_id")) |thread_id| {
        const thread_index = for (project.threads.items, 0..) |*thread, index| {
            if (std.mem.eql(u8, thread.local_thread_id, thread_id)) break index;
        } else return error.BrowserThreadNotFound;
        const tab_id = tab: {
            const chat_pane_id = layout.visibleChatPaneIdForThread(thread_index) orelse break :tab null;
            break :tab layout.scrollGroupIdForPane(chat_pane_id);
        };
        if (tab_id) |tab| {
            if (layout.dockedBrowserPaneId(tab)) |pane_id| return pane_id;
        }
        if (!create) return error.BrowserThreadHasNoBrowser;
        // A chat without a tab (closed pane) opens in the focused tab, as an
        // open without thread_id would.
        const tab = tab_id orelse return null;
        // Fail before mutating the layout so a disabled runtime leaves no
        // empty docked pane behind.
        if (!state.browser_textures_enabled) return error.BrowserDisabled;
        const pane_id = try layout.ensureDockedBrowserPane(state.allocator, tab);
        state.markDirty();
        return pane_id;
    }
    return browserLivePane(state, project_index);
}

fn browserLivePane(state: *app_state.AppState, project_index: usize) ?u32 {
    const controller = &state.browser_controller;
    if (controller.runtime_project_index == project_index) {
        if (controller.runtime_pane_id) |pane_id| {
            if (state.browserPaneRefMutable(project_index, pane_id) != null) return pane_id;
        }
    }
    var newest: ?u32 = null;
    var newest_at: i64 = std.math.minInt(i64);
    for (controller.retained_runtimes.items) |entry| {
        if (entry.project_index != project_index or entry.retained_at_ms < newest_at) continue;
        if (state.browserPaneRefMutable(project_index, entry.pane_id) == null) continue;
        newest = entry.pane_id;
        newest_at = entry.retained_at_ms;
    }
    return newest;
}

/// For an agent whose call names no chat, whether or not Verde knows its own.
const BROWSER_OF_ANOTHER_CHAT = "This browser belongs to another chat. Open your own first with open_browser, or pass thread_id to say which chat's browser to use.";

/// The browser a command gets that names neither a pane nor a chat, null when
/// there is none yet.
fn browserUnnamedPane(state: *app_state.AppState, project_index: usize, open: bool) ?u32 {
    if (browserLivePane(state, project_index)) |pane_id| return pane_id;
    if (!open) return state.browserPaneIdInWorkspace(project_index);
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    return layout.dockedBrowserPaneId(layout.focusedTabId() orelse return null);
}

/// The browser an agent's call without `thread_id` works on: (`own`) that of the
/// calling chat `own_thread_id` or `own_opencode_session`, else the one it opened
/// itself, `pane_id`, unless that is gone or a chat's by now, else the
/// workspace's. With `refuse_others` that may not be a chat's; the refusal has
/// that chat's `thread_id` for the MCP server, which shows it only to an agent
/// that may know it. Changes nothing.
fn browserTargetResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, params: std.json.Value) ![]u8 {
    const project = &state.project_controller.projects.items[project_index];
    const open = boolParam(params, "open") orelse false;
    const own_workspace_id = stringParam(params, "own_workspace_id") orelse "";
    const own_thread_id = if (std.mem.eql(u8, own_workspace_id, project.id)) stringParam(params, "own_thread_id") else null;
    // Only a hint for choosing a browser, never proof of who is calling.
    const own_session = stringParam(params, "own_opencode_session");
    for (project.threads.items, 0..) |*thread, index| {
        const same_thread = if (own_thread_id) |id| std.mem.eql(u8, thread.local_thread_id, id) else false;
        const session = if (thread.provider == .opencode) thread.provider_thread_id else null;
        const same_session = if (own_session) |id| session != null and std.mem.eql(u8, session.?, id) else false;
        if (!same_thread and !same_session) continue;
        const tab_id = browserTabOfThread(state, project_index, index) orelse continue;
        const pane_id = project.workspace_layout.dockedBrowserPaneId(tab_id);
        if (pane_id != null or open) return try okValueResponse(allocator, id_value, .{ .pane_id = pane_id, .own = true, .thread_id = thread.local_thread_id });
    }
    if (u32Param(params, "pane_id")) |opened| {
        if (state.browserPaneRefMutable(project_index, opened) != null and !browserPaneIsAChats(state, project_index, opened))
            return try okValueResponse(allocator, id_value, .{ .pane_id = opened, .own = false });
    }
    const pane_id = browserUnnamedPane(state, project_index, open);
    if (boolParam(params, "refuse_others") orelse false) {
        if (pane_id) |id| if (browserChatOfPane(state, project_index, id, null)) |thread_id|
            return try std.json.Stringify.valueAlloc(allocator, .{
                .id = id_value,
                .ok = false,
                .@"error" = .{ .code = "thread_required", .message = BROWSER_OF_ANOTHER_CHAT, .thread_id = thread_id },
            }, .{});
    }
    return try okValueResponse(allocator, id_value, .{ .pane_id = pane_id, .own = false });
}

/// The tab that shows a chat; its side panel has the chat's browser.
fn browserTabOfThread(state: *app_state.AppState, project_index: usize, thread_index: usize) ?u32 {
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    return layout.scrollGroupIdForPane(layout.visibleChatPaneIdForThread(thread_index) orelse return null);
}

/// Whether a chat's `thread_id` leads to this browser.
fn browserPaneIsAChats(state: *app_state.AppState, project_index: usize, pane_id: u32) bool {
    return browserChatOfPane(state, project_index, pane_id, null) != null;
}

/// The chat whose `thread_id` leads to this browser: `wanted` where a tab shows
/// several chats and that is one of them.
fn browserChatOfPane(state: *app_state.AppState, project_index: usize, pane_id: u32, wanted: ?[]const u8) ?[]const u8 {
    const project = &state.project_controller.projects.items[project_index];
    var first: ?[]const u8 = null;
    for (project.threads.items, 0..) |*thread, thread_index| {
        const tab_id = browserTabOfThread(state, project_index, thread_index) orelse continue;
        if (project.workspace_layout.dockedBrowserPaneId(tab_id) != pane_id) continue;
        if (wanted) |id| if (std.mem.eql(u8, thread.local_thread_id, id)) return id;
        if (first == null) first = thread.local_thread_id;
    }
    return first;
}

test "no answer to an agent that needs a yes for the browser's pages says what is on them" {
    const allocator = std.testing.allocator;
    const storage_mod = @import("../state/storage.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    var target = try app_state.Project.init(allocator, "ws-target", "Target", "/tmp/ws-target", 0);
    state.project_controller.projects.append(allocator, target) catch |err| {
        target.deinit(allocator);
        return err;
    };
    const project_index = state.project_controller.projects.items.len - 1;
    state.project_controller.selected_index = project_index;
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;

    // The word is wherever the browser keeps something of a page.
    const word = "tulip";
    const address = "https://" ++ word ++ ".example/";
    const chat_pane_id = layout.focused_pane_id.?;
    const pane_id = try layout.ensureDockedBrowserPane(allocator, layout.focusedTabId().?);
    const tab = try layout.paneByIdMutable(pane_id).?.ref.browser.ensureTab(allocator);
    try tab.setUrl(allocator, address);
    try tab.setTitle(allocator, word);
    try tab.history.append(allocator, try allocator.dupe(u8, address));
    state.browser_controller.runtime_project_index = project_index;
    state.browser_controller.runtime_pane_id = pane_id;
    const browser = state.browserState();
    browser.setAddress(address);
    browser.setScript(word);
    browser.setJson(word);
    try browser.setCurrentUrl(address);
    try browser.setCurrentTitle(word);
    try browser.setLastError(word);
    try browser.setLastJsMessage(word);
    try browser.setLastEvalResult(word);
    // And where Verde asks the person about it.
    const asking = state.project_controller.projects.items[project_index].threads.items[0].send_state;
    asking.status = .pending;
    asking.pending_approval = .{ .call_id = try std.heap.page_allocator.dupe(u8, page_yes.CALL_ID ++ "#ab"), .title = try std.heap.page_allocator.dupe(u8, "Codex wants to use your browser"), .body = try std.heap.page_allocator.dupe(u8, "Click \"" ++ word ++ "\"") };
    var told_question = false;

    const of_pane = try std.fmt.allocPrint(allocator, "{{\"workspace\":\"ws-target\",\"workspace_id\":\"ws-target\",\"pane_id\":{d}}}", .{pane_id});
    defer allocator.free(of_pane);
    const of_chat = try std.fmt.allocPrint(allocator, "{{\"workspace\":\"ws-target\",\"workspace_id\":\"ws-target\",\"pane_id\":{d}}}", .{chat_pane_id});
    defer allocator.free(of_chat);
    var told_all: usize = 0;
    for ([_][]const u8{ "{}", "{\"workspace\":\"ws-target\"}", of_pane, of_chat }) |params| for (action_gate.APP_READS) |method| {
        errdefer std.debug.print("{s}\n", .{method});
        const request = try std.fmt.allocPrint(allocator, "{{\"id\":1,\"method\":\"{s}\",\"params\":{s}}}", .{ method, params });
        defer allocator.free(request);
        const response = try handleRequest(allocator, &state, request);
        defer allocator.free(response);
        try std.testing.expect(try action_gate.withoutPagesAlloc(allocator, method, response, .all) == null);
        if (std.mem.indexOf(u8, response, word) != null) {
            if (std.mem.eql(u8, method, "status")) told_all += 1 else told_question = true;
        }
        for ([_]action_gate.Pages{ .state, .nothing }) |pages| {
            const cut = try action_gate.withoutPagesAlloc(allocator, method, response, pages);
            defer if (cut) |text| allocator.free(text);
            const told = cut orelse response;
            errdefer std.debug.print("{t}: {s}\n", .{ pages, told });
            try std.testing.expect(std.mem.indexOf(u8, told, word) == null);
            if (!std.mem.eql(u8, method, "status")) continue;
            try std.testing.expectEqual(pages == .state, std.mem.indexOf(u8, told, "\"tab_count\":1") != null);
            try std.testing.expectEqual(pages == .state, std.mem.indexOf(u8, told, "\"browser\":") != null);
            try std.testing.expect(std.mem.indexOf(u8, told, "\"workspace_count\":") != null);
        }
    };
    // The person still gets it.
    try std.testing.expect(told_all == 4 and told_question);
}

test "an agent's browser call without a chat gets its own browser, or no chat's" {
    const allocator = std.testing.allocator;
    const storage_mod = @import("../state/storage.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    var target = try app_state.Project.init(allocator, "ws-target", "Target", "/tmp/ws-target", 0);
    state.project_controller.projects.append(allocator, target) catch |err| {
        target.deinit(allocator);
        return err;
    };
    const project_index = state.project_controller.projects.items.len - 1;
    state.project_controller.selected_index = project_index;
    const project = &state.project_controller.projects.items[project_index];
    const layout = &project.workspace_layout;

    // Chat a, which has the focus, and chat b, each in a tab; c is in none.
    const names = [_][]const u8{ "chat-a", "chat-b", "chat-c" };
    const a_index = project.selected_thread_index;
    var indexes = [_]usize{ a_index, try project.addThread(allocator), try project.addThread(allocator) };
    project.selected_thread_index = a_index;
    for (names, &indexes) |name, index| {
        const thread = &project.threads.items[index];
        const id = try allocator.dupeSentinel(u8, name, 0);
        allocator.free(thread.local_thread_id);
        thread.local_thread_id = id;
    }
    const shown = try std.json.parseFromSlice(std.json.Value, allocator, "{\"workspace_id\":\"ws-target\",\"local_thread_id\":\"chat-b\",\"store_revision\":0,\"focus\":false,\"placement\":\"pane\"}", .{});
    defer shown.deinit();
    allocator.free(try chatPresentResponse(allocator, .{ .integer = 1 }, &state, shown.value));
    const tab_a = browserTabOfThread(&state, project_index, indexes[0]).?;
    const tab_b = browserTabOfThread(&state, project_index, indexes[1]).?;
    try std.testing.expect(tab_a != tab_b and layout.focusedTabId() == tab_a);

    const Ask = struct {
        fn expect(app: *app_state.AppState, command: []const u8, extra: []const u8, wanted: []const u8) !void {
            const text = try std.fmt.allocPrint(std.testing.allocator, "{{\"workspace\":\"ws-target\"{s}}}", .{extra});
            defer std.testing.allocator.free(text);
            const params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
            defer params.deinit();
            const response = try browserCommandResponse(std.testing.allocator, .{ .integer = 1 }, app, params.value, command);
            defer std.testing.allocator.free(response);
            errdefer std.debug.print("{s} {s} answered {s}, wanted {s}\n", .{ command, extra, response, wanted });
            try std.testing.expect(std.mem.indexOf(u8, response, wanted) != null);
        }
    };
    const unknown = ",\"refuse_others\":true";
    const as_a = unknown ++ ",\"own_workspace_id\":\"ws-target\",\"own_thread_id\":\"chat-a\"";
    const as_b = unknown ++ ",\"own_workspace_id\":\"ws-target\",\"own_thread_id\":\"chat-b\"";
    const as_c = unknown ++ ",\"own_workspace_id\":\"ws-target\",\"own_thread_id\":\"chat-c\"";
    // The same id in another workspace is another chat.
    const elsewhere = unknown ++ ",\"own_workspace_id\":\"ws-other\",\"own_thread_id\":\"chat-b\"";
    const open = ",\"open\":true";
    const none = "\"pane_id\":null,\"own\":false";
    const refused = "\"code\":\"thread_required\",\"message\":\"" ++ BROWSER_OF_ANOTHER_CHAT;

    // No browser yet: nothing to take from anyone, and b would open its own.
    for ([_][]const u8{ "", unknown, as_a, as_b, as_c, elsewhere }) |caller| try Ask.expect(&state, "target", caller, none);
    try Ask.expect(&state, "target", as_b ++ open, "\"pane_id\":null,\"own\":true");
    for ([_][]const u8{ unknown ++ open, as_c ++ open, elsewhere ++ open }) |caller| try Ask.expect(&state, "target", caller, none);

    const pane_a = try layout.ensureDockedBrowserPane(allocator, tab_a);
    const is_a = try std.fmt.allocPrint(allocator, "\"pane_id\":{d}", .{pane_a});
    defer allocator.free(is_a);
    try Ask.expect(&state, "target", as_a, is_a);
    try Ask.expect(&state, "target", as_a, "\"own\":true");
    // Its number, and what the person calls the workspace. chat-b has none yet.
    try Ask.expect(&state, "place", ",\"thread_id\":\"chat-a\"", is_a);
    try Ask.expect(&state, "place", "", is_a);
    try Ask.expect(&state, "place", ",\"thread_id\":\"chat-b\"", "\"pane_id\":null,\"workspace_id\":\"ws-target\",\"workspace_name\":");
    try Ask.expect(&state, "place", ",\"pane_id\":0", refused);
    try Ask.expect(&state, "place", ",\"pane_id\":999", "not_found");
    // `verde mcp` over stdio is not refused.
    try Ask.expect(&state, "target", "", is_a);
    for ([_][]const u8{ unknown, as_b, as_c, elsewhere, unknown ++ open, as_c ++ open, elsewhere ++ open }) |caller| try Ask.expect(&state, "target", caller, refused);
    try Ask.expect(&state, "target", as_b ++ open, "\"pane_id\":null,\"own\":true");
    // Whose it is, and that this id leads to it.
    for ([_][]const u8{ unknown, as_c, elsewhere ++ open }) |caller| try Ask.expect(&state, "target", caller, "\"thread_id\":\"chat-a\"");
    const whose = try std.fmt.allocPrint(allocator, ",\"pane_id\":{d}", .{pane_a});
    defer allocator.free(whose);
    try Ask.expect(&state, "owner", whose, "{\"thread_id\":\"chat-a\"}");
    try Ask.expect(&state, "owner", ",\"pane_id\":999", "{\"thread_id\":null}");
    const names_a = try std.json.parseFromSlice(std.json.Value, allocator, "{\"thread_id\":\"chat-a\"}", .{});
    defer names_a.deinit();
    try std.testing.expectEqual(pane_a, (try browserCommandTargetPane(&state, project_index, names_a.value, false)).?);
    // It came after the call was settled.
    for ([_][]const u8{ "navigate", "status", "eval", "open" }) |command| try Ask.expect(&state, command, ",\"pane_id\":0", refused);

    const pane_b = try layout.ensureDockedBrowserPane(allocator, tab_b);
    const is_b = try std.fmt.allocPrint(allocator, "\"pane_id\":{d},\"own\":true", .{pane_b});
    defer allocator.free(is_b);
    try Ask.expect(&state, "target", as_b, is_b);
    try Ask.expect(&state, "target", as_a, is_a);

    // An OpenCode session, which stands for the chat it belongs to.
    const session = unknown ++ ",\"own_opencode_session\":\"ses_x\"";
    try Ask.expect(&state, "target", session, refused);
    for ([_]usize{ indexes[2], indexes[1] }) |index| {
        project.threads.items[index].provider = .opencode;
        project.threads.items[index].provider_thread_id = try allocator.dupeSentinel(u8, "ses_x", 0);
        // chat-c is in no tab.
        try Ask.expect(&state, "target", session, if (index == indexes[2]) refused else is_b);
    }
    try Ask.expect(&state, "target", session, "\"thread_id\":\"chat-b\"");
    project.threads.items[indexes[1]].provider = .claude;
    try Ask.expect(&state, "target", session, refused);

    // One the caller opened itself, and which is a chat's by now, or gone.
    const opened = try std.fmt.allocPrint(allocator, ",\"pane_id\":{d}", .{pane_a});
    defer allocator.free(opened);
    for ([_][]const u8{ opened, ",\"pane_id\":999" }) |used| {
        for ([_][]const u8{ as_c, elsewhere }) |caller| {
            const asked = try std.mem.concat(allocator, u8, &.{ caller, used });
            defer allocator.free(asked);
            try Ask.expect(&state, "target", asked, refused);
        }
        const asked = try std.mem.concat(allocator, u8, &.{ as_b, used });
        defer allocator.free(asked);
        try Ask.expect(&state, "target", asked, is_b);
    }

    // Moved out of a chat's side panel, it is no chat's browser any more.
    try std.testing.expect(try layout.undockBrowserPane(allocator, pane_b));
    try std.testing.expect(try layout.undockBrowserPane(allocator, pane_a));
    for ([_][]const u8{ unknown, as_b, as_c, elsewhere }) |caller| try Ask.expect(&state, "target", caller, "\"own\":false");
    try Ask.expect(&state, "owner", whose, "{\"thread_id\":null}");
    // The one it opened itself, not the one another call would get.
    for ([_]u32{ pane_a, pane_b }) |pane_id| {
        const asked = try std.fmt.allocPrint(allocator, elsewhere ++ ",\"pane_id\":{d}", .{pane_id});
        defer allocator.free(asked);
        const wanted = try std.fmt.allocPrint(allocator, "\"pane_id\":{d},\"own\":false", .{pane_id});
        defer allocator.free(wanted);
        try Ask.expect(&state, "target", asked, wanted);
    }
}

fn backgroundBrowserCommandAllowed(command: []const u8) bool {
    const commands = [_][]const u8{
        "status", "tabOpen",  "open",       "close",       "restart",     "reset",     "navigate", "back", "forward", "reload",
        "eval",   "postJson", "screenshot", "pointerDown", "pointerMove", "pointerUp",
    };
    for (commands) |allowed| if (std.mem.eql(u8, command, allowed)) return true;
    return false;
}

fn browserCommandResponseInScope(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8, target_pane_id: ?u32) ![]u8 {
    if (std.mem.eql(u8, command, "status")) {
        if (browserCommandHasProjectRef(params)) {
            const project_index = browserCommandProjectIndex(state, params) orelse
                return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
            if (state.browserPaneIdInWorkspace(project_index) == null)
                return try errorResponseAlloc(allocator, id_value, "rejected", "browser pane is not open in workspace");
            // Status must not navigate, show a surface, or dirty persisted layout.
            if (state.browser_controller.runtime_pane_id == null and !state.browser_controller.runtime.controller.hasBackend()) {
                const pane_id = state.browserPaneIdInWorkspace(project_index).?;
                state.browser_controller.runtime_project_index = project_index;
                state.browser_controller.runtime_pane_id = pane_id;
                state.applyBrowserPaneSnapshotToRuntime(project_index, pane_id);
            }
        }
        return try browserStatusResponse(allocator, id_value, state);
    }

    if (std.mem.eql(u8, command, "tabOpen")) {
        const project_index = browserCommandProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        const pane_id = target_pane_id orelse state.browserPaneIdInWorkspace(project_index) orelse
            return try errorResponseAlloc(allocator, id_value, "rejected", "open a browser pane with open_browser before adding tabs");
        const url = stringParam(params, "url") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.tabOpen requires url");
        const normalized = state.normalizeBrowserUrl(url) catch |err|
            return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err));
        defer state.allocator.free(normalized);
        const pane = state.browserPaneRefMutable(project_index, pane_id) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "browser pane not found");
        const tab_index = try pane.appendBackgroundTab(state.allocator, normalized);
        state.markDirty();
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .workspace_id = state.project_controller.projects.items[project_index].id,
            .pane_id = pane_id,
            .tab_index = tab_index,
            .active_tab_index = pane.active_tab_index,
            .tab_count = pane.tabs.items.len,
            .url = normalized,
            .activated = false,
            .loaded = false,
        });
    }

    if (std.mem.eql(u8, command, "open")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        // Automation-driven loads stay out of the address-bar history.
        if (stringParam(params, "url") != null) browser_history_controller.beginSuppressedBrowserNavigation(state);
        const result = state.openBrowserPaneInWorkspace(project_index, stringParam(params, "url"), target_pane_id) catch |err| switch (err) {
            error.WorkspaceNotFound => return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found"),
            error.BrowserDisabled => return try errorResponseAlloc(allocator, id_value, "unsupported", "browser runtime is disabled"),
            error.EmptyBrowserUrl => return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.open requires a non-empty url"),
            error.BrowserNavigationFailed => return try errorResponseAlloc(allocator, id_value, "rejected", "browser navigation failed"),
            error.BrowserOpenFailed => return try errorResponseAlloc(allocator, id_value, "rejected", "browser open failed"),
            else => return err,
        };
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .workspace_index = result.workspace_index,
            .workspace_id = state.project_controller.projects.items[result.workspace_index].id,
            .pane_id = result.pane_id,
            .moved_from_workspace = result.moved_from_workspace,
            .url = state.browserStateConst().current_url,
        });
    }

    if (std.mem.eql(u8, command, "close")) {
        const project_index = browserCommandProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        _ = state.closeBrowserInWorkspace(project_index);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "toggle")) {
        state.toggleBrowser();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    const project_index = browserCommandProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    _ = state.activateBrowserInWorkspace(project_index) catch |err| switch (err) {
        error.BrowserNotVisible => return try errorResponseAlloc(allocator, id_value, "rejected", "browser pane is not visible in workspace"),
        error.BrowserDisabled => return try errorResponseAlloc(allocator, id_value, "unsupported", "browser runtime is disabled"),
        else => return try errorResponseAlloc(allocator, id_value, "rejected", @errorName(err)),
    };
    if (!state.isBrowserRuntimeActive()) {
        return try errorResponseAlloc(allocator, id_value, "rejected", "browser runtime is not active");
    }

    if (std.mem.eql(u8, command, "restart") or std.mem.eql(u8, command, "reset")) {
        const restore_url = std.mem.eql(u8, command, "restart");
        state.recoverBrowser(restore_url) catch |err| {
            return try errorResponseAlloc(allocator, id_value, "browser_recovery_failed", @errorName(err));
        };
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .recovery = if (restore_url) "restarted" else "reset",
            .url = state.browserStateConst().current_url,
            .load_state = state.browserStateConst().statusLabel(),
        });
    }

    if (std.mem.eql(u8, command, "navigate")) {
        const url = stringParam(params, "url") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.navigate requires url");
        browser_history_controller.beginSuppressedBrowserNavigation(state);
        state.navigateBrowserToUrl(url) catch |err| switch (err) {
            error.EmptyBrowserUrl => return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.navigate requires a non-empty url"),
            error.BrowserNavigationFailed => return try errorResponseAlloc(allocator, id_value, "rejected", "browser navigation failed"),
            else => return err,
        };
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .url = state.browserStateConst().current_url,
        });
    }

    if (std.mem.eql(u8, command, "back")) {
        browser_history_controller.beginSuppressedBrowserNavigation(state);
        state.navigateBrowserHistory(-1);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "forward")) {
        browser_history_controller.beginSuppressedBrowserNavigation(state);
        state.navigateBrowserHistory(1);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "reload")) {
        state.reloadBrowser();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "focus")) {
        state.focusBrowserPane();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "blur")) {
        state.unfocusBrowserPane();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "toolbarHit")) {
        const target = stringParam(params, "target") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.toolbarHit requires target");
        const accepted = browser_ui.triggerPaletteToolbarHit(state, target);
        return try okValueResponse(allocator, id_value, .{ .accepted = accepted });
    }

    if (std.mem.eql(u8, command, "selectAllFocused")) {
        state.selectAllBrowserFocusedElement();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "copyFocused")) {
        state.copyBrowserFocusedSelection(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "cutFocused")) {
        state.copyBrowserFocusedSelection(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "pasteTextFocused")) {
        const text = stringParam(params, "text") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.pasteTextFocused requires text");
        state.pasteBrowserTextIntoFocusedElement(text);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.enable")) {
        state.enableBrowserInspector(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.disable")) {
        state.disableBrowserInspector(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.toggle")) {
        state.toggleBrowserInspector();
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.mode")) {
        const raw_mode = stringParam(params, "mode") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.inspector.mode requires mode");
        const mode = parseInspectorMode(raw_mode) orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid browser inspector mode");
        state.setBrowserInspectorMode(mode);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.menuOpen")) {
        if (!state.setBrowserInspectorMenuOpen(true)) return try errorResponseAlloc(allocator, id_value, "rejected", "browser inspector menu cannot be opened");
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "inspector.menuClose")) {
        _ = state.setBrowserInspectorMenuOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.workspaceMenuOpen")) {
        state.setWorkspaceHeaderOpenMenuOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.workspaceMenuClose")) {
        state.setWorkspaceHeaderOpenMenuOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.sidebarMenuOpen")) {
        state.setSidebarContextMenuOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.sidebarMenuClose")) {
        state.setSidebarContextMenuOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.composerMenuOpen")) {
        state.setComposerMenuOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.composerMenuClose")) {
        state.setComposerMenuOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.workspaceModalOpen") or std.mem.eql(u8, command, "overlay.projectModalOpen")) {
        state.setProjectImportModalOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.workspaceModalClose") or std.mem.eql(u8, command, "overlay.projectModalClose")) {
        state.setProjectImportModalOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.threadModalOpen")) {
        state.setThreadImportModalOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.threadModalClose")) {
        state.setThreadImportModalOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.imageModalOpen")) {
        state.setImageModalOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.imageModalClose")) {
        state.setImageModalOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.transcriptModalOpen")) {
        state.setTranscriptSelectionModalOpen(true);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "overlay.transcriptModalClose")) {
        state.setTranscriptSelectionModalOpen(false);
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "eval")) {
        if (!state.browserStateConst().controller.supportsEval()) {
            return try errorResponseAlloc(allocator, id_value, "unsupported", "browser backend does not support JavaScript evaluation");
        }
        const script = stringParam(params, "script") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.eval requires script");
        if (script.len == 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.eval requires script");
        if (try browserWebProcessFailureResponse(allocator, id_value, state)) |response| return response;
        state.browser_controller.eval_quiet = boolParam(params, "quiet") orelse false;
        state.browserState().controller.eval(script) catch |err| {
            return try errorResponseAlloc(allocator, id_value, "browser_eval_failed", @errorName(err));
        };
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    if (std.mem.eql(u8, command, "pointerDown") or
        std.mem.eql(u8, command, "pointerMove") or
        std.mem.eql(u8, command, "pointerUp"))
    {
        if (!state.browserStateConst().controller.supportsLowLevelPointer()) {
            return try errorResponseAlloc(allocator, id_value, "unsupported", "browser backend does not support low-level pointer injection");
        }
        const x = floatParam(params, "x") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser pointer input requires x");
        const y = floatParam(params, "y") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser pointer input requires y");
        const button = browser_runtime.parseMouseButton(stringParam(params, "button") orelse "left") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid browser pointer button");
        const is_move = std.mem.eql(u8, command, "pointerMove");
        state.injectBrowserPointer(.{
            .x = x,
            .y = y,
            .button = if (is_move) null else button,
            .pressed = std.mem.eql(u8, command, "pointerDown"),
            .ctrl = boolParam(params, "ctrl") orelse false,
            .shift = boolParam(params, "shift") orelse false,
            .alt = boolParam(params, "alt") orelse false,
            .super = boolParam(params, "super") orelse false,
        }) catch |err| {
            if (err == error.UnsupportedBrowserCapability) {
                return try errorResponseAlloc(allocator, id_value, "unsupported", "browser backend does not support low-level pointer injection");
            }
            return try errorResponseAlloc(allocator, id_value, "browser_input_failed", @errorName(err));
        };
        return try okValueResponse(allocator, id_value, .{ .accepted = true, .x = x, .y = y });
    }

    if (std.mem.eql(u8, command, "screenshot")) {
        if (try browserWebProcessFailureResponse(allocator, id_value, state)) |response| return response;
        if (stringParam(params, "at")) |address| {
            // The person was asked about this site. A page can move on by itself.
            const runtime = state.browserStateConst();
            const shown = runtime.current_url orelse "";
            if (runtime.status != .ready or !(page_yes.isEmpty(address) and page_yes.isEmpty(shown)) and !try page_yes.sameSite(allocator, address, shown))
                return try errorResponseAlloc(allocator, id_value, "page_changed", "the page changed");
        }
        var capture = state.captureBrowserScreenshot(boolParam(params, "keep") orelse true) catch |err| switch (err) {
            error.BrowserNotVisible => return try errorResponseAlloc(allocator, id_value, "rejected", "browser pane is not visible"),
            error.BrowserScreenshotUnavailable => return try errorResponseAlloc(allocator, id_value, "unsupported", "browser backend does not expose a CPU frame for screenshots"),
            else => return try errorResponseAlloc(allocator, id_value, "browser_screenshot_failed", @errorName(err)),
        };
        defer capture.deinit(state.allocator);
        const encoded_len = std.base64.standard.Encoder.calcSize(capture.png_bytes.len);
        const encoded = try allocator.alloc(u8, encoded_len);
        defer allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, capture.png_bytes);
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .url = state.browserStateConst().current_url,
            .path = capture.path,
            .mime_type = "image/png",
            .width = capture.width,
            .height = capture.height,
            .byte_len = capture.png_bytes.len,
            .data_base64 = encoded,
        });
    }

    if (std.mem.eql(u8, command, "postJson")) {
        const payload = stringParam(params, "json") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.post-json requires json payload");
        if (payload.len == 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "browser.post-json requires json payload");
        if (try browserWebProcessFailureResponse(allocator, id_value, state)) |response| return response;
        state.browserState().controller.postJson(payload) catch |err| {
            return try errorResponseAlloc(allocator, id_value, "browser_post_json_failed", @errorName(err));
        };
        return try okValueResponse(allocator, id_value, .{ .accepted = true });
    }

    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

/// A dead web content process never answers evals or paints, so page actions
/// fail now with the crash (and any install hint) instead of timing out.
fn browserWebProcessFailureResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState) !?[]u8 {
    const failure = state.browserStateConst().webProcessFailure() orelse return null;
    const message = try browserWebProcessFailureMessageAlloc(allocator, failure);
    defer allocator.free(message);
    return try errorResponseAlloc(allocator, id_value, BROWSER_CRASHED_ERROR_CODE, message);
}

const BROWSER_CRASHED_ERROR_CODE = "browser_crashed";

fn browserWebProcessFailureMessageAlloc(allocator: std.mem.Allocator, failure: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s} Navigate, reload, or restart the browser to load the page in a new web process.", .{failure});
}

test "a live request that is nested too deep is refused before anything reads it" {
    const deep = headless.protocol.TEST_DEEP_JSON;
    for ([_][]const u8{
        "{\"id\":1,\"method\":\"status\",\"params\":{\"extra\":" ++ deep ++ "}}",
        "{\"id\":" ++ deep ++ ",\"method\":\"status\"}",
    }) |request| {
        // The state is not looked at.
        const response = try handleRequest(std.testing.allocator, undefined, request);
        defer std.testing.allocator.free(response);
        try std.testing.expect(std.mem.indexOf(u8, response, headless.protocol.JSON_TOO_DEEP) != null);
    }
}

test "browser crash errors name the crash and the recovery" {
    const allocator = std.testing.allocator;
    const message = try browserWebProcessFailureMessageAlloc(allocator, "WPE web process crashed.");
    defer allocator.free(message);
    const response = try errorResponseAlloc(allocator, .{ .integer = 7 }, BROWSER_CRASHED_ERROR_CODE, message);
    defer allocator.free(response);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("ok").?.bool);
    const error_object = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("browser_crashed", error_object.get("code").?.string);
    try std.testing.expect(std.mem.startsWith(u8, error_object.get("message").?.string, "WPE web process crashed. "));
    try std.testing.expect(std.mem.indexOf(u8, error_object.get("message").?.string, "restart") != null);
}

fn paletteCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    if (std.mem.eql(u8, command, "list")) {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        errdefer writer.deinit();
        var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
        try beginOk(&s, id_value);
        try s.objectField("result");
        try s.beginObject();
        try s.objectField("commands");
        try s.beginArray();
        var index: usize = 0;
        while (index < command_palette.staticCommandCount()) : (index += 1) {
            const info = command_palette.staticCommandInfo(state, index) orelse continue;
            try s.write(info);
        }
        try s.endArray();
        try s.endObject();
        try s.endObject();
        return try writer.toOwnedSlice();
    }

    if (std.mem.eql(u8, command, "run")) {
        const command_id = stringParam(params, "command") orelse stringParam(params, "id") orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "palette.run requires command");
        // Callers outside the desktop render loop can target a command
        // atomically. Sending separate workspace.select / pane.focus requests
        // through the web gateway can update the headless daemon instead of
        // this Live state, leaving the palette command aimed at a stale pane.
        const has_pane_target = params == .object and
            (params.object.get("pane") != null or params.object.get("pane_id") != null);
        if (has_pane_target) {
            const target = resolvePaneTarget(state, params) orelse
                return try errorResponseAlloc(allocator, id_value, "not_found", "palette target pane not found");
            if (!state.selectProjectAtIndex(target.project_index))
                return try errorResponseAlloc(allocator, id_value, "rejected", "palette target workspace could not be selected");
            if (!state.focusWorkspacePane(target.project_index, target.pane_id))
                return try errorResponseAlloc(allocator, id_value, "rejected", "palette target pane could not be focused");
        } else if (params == .object and
            (params.object.get("workspace_id") != null or params.object.get("workspace") != null or params.object.get("project") != null))
        {
            const project_index = resolveProjectIndex(state, params) orelse
                return try errorResponseAlloc(allocator, id_value, "not_found", "palette target workspace not found");
            if (!state.selectProjectAtIndex(project_index))
                return try errorResponseAlloc(allocator, id_value, "rejected", "palette target workspace could not be selected");
        }
        return switch (command_palette.runStaticCommandById(state, command_id)) {
            .ran => try okValueResponse(allocator, id_value, .{ .accepted = true, .command = command_id }),
            .not_found => try errorResponseAlloc(allocator, id_value, "not_found", "palette command not found"),
            .disabled => try errorResponseAlloc(allocator, id_value, "rejected", "palette command is disabled"),
        };
    }

    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

fn terminalCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    if (std.mem.eql(u8, command, "open")) {
        const project_index = resolveProjectIndex(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        if (!state.openTerminalPaneForProjectIndex(project_index)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "terminal open did not apply");
        }
        return try panesResponseForProject(allocator, id_value, state, project_index);
    }

    const target = resolvePaneTarget(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "terminal pane not found");
    if (!targetIsTerminal(state, target)) return try errorResponseAlloc(allocator, id_value, "invalid_target", "target pane is not a terminal pane");

    if (std.mem.eql(u8, command, "write")) {
        const text = stringParam(params, "text") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "terminal.write requires text");
        if (!try state.writeWorkspaceTerminalPaneForProject(target.project_index, target.pane_id, text)) return try errorResponseAlloc(allocator, id_value, "rejected", "terminal write did not apply");
        return try inspectPaneResponse(allocator, id_value, state, target.project_index, target.pane_id);
    }
    if (std.mem.eql(u8, command, "key")) {
        const chord = terminalKeyChordParam(params) catch |err| return switch (err) {
            error.MissingKey => try errorResponseAlloc(allocator, id_value, "invalid_key", "terminal.key requires exactly one of key or chord"),
            error.ConflictingKeySpec => try errorResponseAlloc(allocator, id_value, "invalid_key", "terminal.key accepts key plus modifiers or chord, not both"),
            error.InvalidModifier => try errorResponseAlloc(allocator, id_value, "invalid_key", "terminal.key modifiers must be booleans"),
            error.InvalidKey => try errorResponseAlloc(allocator, id_value, "invalid_key", "unsupported terminal key or chord"),
        };
        if (!try state.writeWorkspaceTerminalKeyForProject(target.project_index, target.pane_id, chord)) {
            return try errorResponseAlloc(allocator, id_value, "rejected", "terminal key did not apply");
        }
        return try okValueResponse(allocator, id_value, .{
            .accepted = true,
            .workspace_index = target.project_index,
            .pane_id = target.pane_id,
            .key = chord.key.text(),
            .modifiers = .{
                .ctrl = chord.modifiers.ctrl,
                .alt = chord.modifiers.alt,
                .shift = chord.modifiers.shift,
                .super = chord.modifiers.super,
            },
        });
    }
    if (std.mem.eql(u8, command, "tail")) {
        const max_bytes = tailMaxBytesParam(params) orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "terminal.tail lines must be a non-negative integer");
        const output = (try state.terminalPaneOutputTailForProject(target.project_index, target.pane_id, max_bytes)) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "terminal output not found");
        defer state.allocator.free(output);
        return try okValueResponse(allocator, id_value, .{
            .workspace_index = target.project_index,
            .pane_id = target.pane_id,
            .truncated = output.len >= max_bytes,
            .text = output,
        });
    }
    if (std.mem.eql(u8, command, "screen")) {
        return try terminalScreenDumpResponse(allocator, id_value, state, target.project_index, target.pane_id);
    }
    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

fn terminalScreenDumpResponse(
    allocator: std.mem.Allocator,
    id_value: std.json.Value,
    state: *app_state.AppState,
    project_index: usize,
    pane_id: app_state.WorkspacePaneId,
) ![]u8 {
    const screen = (try state.terminalPaneScreenTextForProject(project_index, pane_id)) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "terminal screen not found");
    defer state.allocator.free(screen);
    const grid = state.terminalPaneGridSizeForProject(project_index, pane_id);
    const render = state.terminalPaneRenderStateForProject(project_index, pane_id);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("pane_id");
    try s.write(pane_id);
    try s.objectField("text");
    try s.write(screen);
    try s.objectField("cols");
    try s.write(if (grid) |size| size.cols else 80);
    try s.objectField("rows");
    try s.write(if (grid) |size| size.rows else 24);
    if (render) |render_state| try writeRenderStateColors(&s, render_state);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeRenderStateColors(s: *std.json.Stringify, render_state: *const terminal.RenderState) !void {
    try s.objectField("bg");
    try writeRgbHex(s, render_state.colors.background);
    try s.objectField("fg");
    try writeRgbHex(s, render_state.colors.foreground);
    try s.objectField("cursor");
    try s.beginObject();
    if (render_state.cursor.viewport) |cursor| {
        try s.objectField("x");
        try s.write(cursor.x);
        try s.objectField("y");
        try s.write(cursor.y);
        try s.objectField("visible");
        try s.write(render_state.cursor.visible);
    } else {
        try s.objectField("visible");
        try s.write(false);
    }
    try s.endObject();
    try s.objectField("palette");
    try s.beginArray();
    for (render_state.colors.palette) |rgb| try writeRgbHex(s, rgb);
    try s.endArray();
    try s.objectField("cells");
    try s.beginArray();
    const row_data = render_state.row_data.slice();
    const row_cells = row_data.items(.cells);
    for (row_cells, 0..) |cells, y| {
        const cells_slice = cells.slice();
        const raw_cells = cells_slice.items(.raw);
        const styles = cells_slice.items(.style);
        for (raw_cells, 0..) |raw_cell, x| {
            if (raw_cell.wide == .spacer_tail) continue;
            const style = screenStyleForCell(raw_cell, styles, x);
            const resolved_bg = style.bg(&raw_cell, &render_state.colors.palette) orelse render_state.colors.background;
            var fg = style.fg(.{
                .default = render_state.colors.foreground,
                .palette = &render_state.colors.palette,
                .bold = .bright,
            });
            var bg = resolved_bg;
            if (style.flags.inverse) {
                const swap = bg;
                bg = fg;
                fg = swap;
            }
            const flags = screenStyleFlags(style);
            const default_fg = rgbEql(fg, render_state.colors.foreground);
            const default_bg = rgbEql(bg, render_state.colors.background);
            if (default_fg and default_bg and flags == 0) continue;
            try s.beginObject();
            try s.objectField("x");
            try s.write(x);
            try s.objectField("y");
            try s.write(y);
            if (!default_fg) {
                try s.objectField("fg");
                try writeRgbHex(s, fg);
            }
            if (!default_bg) {
                try s.objectField("bg");
                try writeRgbHex(s, bg);
            }
            if (flags != 0) {
                try s.objectField("f");
                try s.write(flags);
            }
            try s.endObject();
        }
    }
    try s.endArray();
}

fn screenStyleForCell(cell: anytype, styles: anytype, index: usize) @TypeOf(styles[0]) {
    return switch (cell.content_tag) {
        .bg_color_palette => .{ .bg_color = .palette(cell.content.color_palette.data) },
        .bg_color_rgb => .{ .bg_color = .rgb(.{
            .r = cell.content.color_rgb.r,
            .g = cell.content.color_rgb.g,
            .b = cell.content.color_rgb.b,
        }) },
        else => if (cell.hasStyling()) styles[index] else .{},
    };
}

fn screenStyleFlags(style: anytype) u8 {
    var flags: u8 = 0;
    if (style.flags.bold) flags |= 1;
    if (style.flags.faint) flags |= 2;
    if (style.flags.italic) flags |= 8;
    if (style.flags.invisible) flags |= 16;
    return flags;
}

fn writeRgbHex(s: *std.json.Stringify, rgb: anytype) !void {
    var buf: [7]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb.r, rgb.g, rgb.b }) catch "#000000";
    try s.write(text);
}

fn rgbEql(a: anytype, b: anytype) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

const TerminalKeyParamError = error{
    MissingKey,
    ConflictingKeySpec,
    InvalidModifier,
    InvalidKey,
};

fn terminalKeyChordParam(params: std.json.Value) TerminalKeyParamError!terminal.TerminalKeyChord {
    const chord_value = stringParam(params, "chord");
    const key_value = stringParam(params, "key");
    if ((paramIsNonNull(params, "chord") and chord_value == null) or
        (paramIsNonNull(params, "key") and key_value == null))
    {
        return error.InvalidKey;
    }

    var modifiers: terminal.TerminalKeyModifiers = .{};
    inline for (.{ "ctrl", "alt", "shift", "super" }) |name| {
        if (paramIsNonNull(params, name)) {
            const value = boolParam(params, name) orelse return error.InvalidModifier;
            @field(modifiers, name) = value;
        }
    }

    if (chord_value) |value| {
        if (key_value != null or @as(u4, @bitCast(modifiers)) != 0) return error.ConflictingKeySpec;
        return terminal.TerminalKeyChord.parse(value) catch return error.InvalidKey;
    }
    const key_text = key_value orelse return error.MissingKey;
    return .{
        .key = terminal.TerminalKey.parse(key_text) orelse return error.InvalidKey,
        .modifiers = modifiers,
    };
}

fn processCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    if (std.mem.eql(u8, command, "inspect") and stringParam(params, "name") == null) {
        const target = resolvePaneTarget(state, params) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");
        return try inspectPaneResponse(allocator, id_value, state, target.project_index, target.pane_id);
    }
    const project_index = resolveProjectIndex(state, params) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    if (std.mem.eql(u8, command, "list")) {
        if (try refreshStackConfigOrError(allocator, id_value, state, project_index)) |response| return response;
        return try managedProcessesResponseForProject(allocator, id_value, state, project_index);
    }
    if (std.mem.eql(u8, command, "inspect")) {
        const name = stringParam(params, "name") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "process.inspect requires --name or --pane");
        const process = state.managedProcessByNameConst(project_index, name) catch |err| switch (err) {
            error.InvalidStackConfig => return try errorResponseAlloc(allocator, id_value, "invalid_stack_config", stackConfigErrorMessage(state, project_index, err)),
            else => return err,
        };
        _ = process orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "process not found");
        return try managedProcessResponse(allocator, id_value, state, project_index, name);
    }
    if (std.mem.eql(u8, command, "start") or std.mem.eql(u8, command, "stop") or std.mem.eql(u8, command, "restart")) {
        const name = stringParam(params, "name") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "process command requires --name");
        if (paramIsNonNull(params, "focus") and boolParam(params, "focus") == null)
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "process focus must be a boolean");
        const focus = boolParam(params, "focus") orelse true;
        // What the person said yes to (daemon/tool_yes.zig).
        var shown_arena = std.heap.ArenaAllocator.init(allocator);
        defer shown_arena.deinit();
        const shown: ?app_state.ShownProcess = if (paramIsNonNull(params, "shown"))
            std.json.parseFromValueLeaky(app_state.ShownProcess, shown_arena.allocator(), params.object.get("shown").?, .{ .ignore_unknown_fields = true }) catch
                return try errorResponseAlloc(allocator, id_value, "invalid_request", "process shown requires launch, cwd, folder and added_folders")
        else
            null;
        const changed = (if (std.mem.eql(u8, command, "start"))
            state.startShownProcess(project_index, name, if (focus) .focus else .preserve, shown)
        else if (std.mem.eql(u8, command, "stop"))
            state.stopManagedProcess(project_index, name)
        else
            state.restartShownProcess(project_index, name, if (focus) .focus else .preserve, shown)) catch |err| switch (err) {
            error.ProcessChanged => return try errorResponseAlloc(allocator, id_value, "process_changed", tool_yes.PROCESS_CHANGED),
            error.InvalidStackConfig => return try errorResponseAlloc(allocator, id_value, "invalid_stack_config", stackConfigErrorMessage(state, project_index, err)),
            else => return err,
        };
        if (!changed) return try errorResponseAlloc(allocator, id_value, "not_found", "process not found");
        return try managedProcessResponse(allocator, id_value, state, project_index, name);
    }
    if (std.mem.eql(u8, command, "logs")) {
        const name = stringParam(params, "name") orelse return try errorResponseAlloc(allocator, id_value, "invalid_request", "process.logs requires --name");
        const max_bytes = tailMaxBytesParam(params) orelse
            return try errorResponseAlloc(allocator, id_value, "invalid_request", "process.logs lines must be a non-negative integer");
        const output = (try state.managedProcessLogs(project_index, name, max_bytes)) orelse
            return try errorResponseAlloc(allocator, id_value, "not_found", "process logs not found");
        defer state.allocator.free(output);
        return try okValueResponse(allocator, id_value, .{
            .workspace_index = project_index,
            .name = name,
            .truncated = output.len >= max_bytes,
            .text = output,
        });
    }
    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

fn agentCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    if (std.mem.eql(u8, command, "open")) {
        const provider_name = stringParam(params, "provider") orelse "codex";
        const provider: app_state.AgentTuiProvider = if (std.mem.eql(u8, provider_name, "codex"))
            .codex
        else if (std.mem.eql(u8, provider_name, "claude"))
            .claude
        else if (std.mem.eql(u8, provider_name, "opencode"))
            .opencode
        else if (std.mem.eql(u8, provider_name, "cursor"))
            .cursor
        else if (std.mem.eql(u8, provider_name, "fx"))
            .fx
        else if (std.mem.eql(u8, provider_name, "grok"))
            .grok
        else if (std.mem.eql(u8, provider_name, "antigravity"))
            .antigravity
        else
            return try errorResponseAlloc(allocator, id_value, "unsupported_provider", "agent.open provider must be one of: codex, claude, opencode, cursor, fx, grok, antigravity");
        const changed = try state.openAgentTui(project_index, provider);
        if (!changed) {
            if (provider == .grok and !app_state.AppState.grokTuiInstalled()) {
                return try errorResponseAlloc(allocator, id_value, "provider_not_installed", "Grok Build is not installed; see https://docs.x.ai/build/overview#install");
            }
            if (provider == .antigravity and !app_state.AppState.antigravityTuiInstalled()) {
                return try errorResponseAlloc(allocator, id_value, "provider_not_installed", "Antigravity CLI is not installed; see https://antigravity.google/docs/getting-started?tab=cli");
            }
            if (provider == .fx and !app_state.AppState.fxTuiInstalled()) {
                return try errorResponseAlloc(allocator, id_value, "provider_not_installed", "FX CLI is not installed; install with `curl -fsSL https://fx.sh/setup.sh | bash`");
            }
            return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        }
        return try managedProcessResponse(allocator, id_value, state, project_index, @tagName(provider));
    }
    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

fn stackCommandResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value, command: []const u8) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    if (std.mem.eql(u8, command, "status")) {
        if (try refreshStackConfigOrError(allocator, id_value, state, project_index)) |response| return response;
        return try managedProcessesResponseForProject(allocator, id_value, state, project_index);
    }
    if (std.mem.eql(u8, command, "start") or std.mem.eql(u8, command, "stop") or std.mem.eql(u8, command, "restart")) {
        const count = (if (std.mem.eql(u8, command, "start"))
            state.startProjectStack(project_index)
        else if (std.mem.eql(u8, command, "stop"))
            state.stopProjectStack(project_index)
        else
            state.restartProjectStack(project_index)) catch |err| switch (err) {
            error.InvalidStackConfig => return try errorResponseAlloc(allocator, id_value, "invalid_stack_config", stackConfigErrorMessage(state, project_index, err)),
            else => return err,
        };
        _ = count;
        return try managedProcessesResponseForProject(allocator, id_value, state, project_index);
    }
    return try errorResponseAlloc(allocator, id_value, "method_not_found", command);
}

const PaneTarget = struct {
    project_index: usize,
    pane_id: app_state.WorkspacePaneId,
};

fn resolvePaneTarget(state: *app_state.AppState, params: std.json.Value) ?PaneTarget {
    const project_index = resolveProjectIndex(state, params) orelse return null;
    const project = &state.project_controller.projects.items[project_index];
    if (boolParam(params, "focused") orelse false) {
        const pane_id = project.workspace_layout.focused_pane_id orelse return null;
        return .{ .project_index = project_index, .pane_id = pane_id };
    }
    const pane_id_raw = intParam(params, "pane") orelse intParam(params, "pane_id") orelse return null;
    const pane_id: app_state.WorkspacePaneId = std.math.cast(app_state.WorkspacePaneId, pane_id_raw) orelse return null;
    if (project.workspace_layout.paneById(pane_id) == null) return null;
    return .{ .project_index = project_index, .pane_id = pane_id };
}

fn resolveProjectIndex(state: *app_state.AppState, params: std.json.Value) ?usize {
    if (state.project_controller.projects.items.len == 0) return null;
    if (params == .object) {
        if (jsonString(params.object.get("workspace_id") orelse params.object.get("workspace") orelse params.object.get("project") orelse .null)) |project_ref| {
            if (std.mem.eql(u8, project_ref, "current")) return state.project_controller.selected_index;
            if (std.fmt.parseInt(usize, project_ref, 10)) |index| {
                if (index < state.project_controller.projects.items.len) return index;
            } else |_| {}
            for (state.project_controller.projects.items, 0..) |project, index| {
                if (std.mem.eql(u8, project.id, project_ref) or std.mem.eql(u8, project.path, project_ref)) return index;
            }
            return null;
        }
    }
    return state.project_controller.selected_index;
}

fn browserCommandProjectIndex(state: *app_state.AppState, params: std.json.Value) ?usize {
    if (state.project_controller.projects.items.len == 0) return null;
    const explicit_project_index = if (browserCommandHasProjectRef(params))
        resolveProjectIndex(state, params) orelse return null
    else
        null;
    return chooseBrowserCommandProjectIndex(
        state.browserWorkspaceIndex(),
        state.project_controller.selected_index,
        explicit_project_index,
    );
}

fn chooseBrowserCommandProjectIndex(active_project_index: ?usize, selected_project_index: usize, explicit_project_index: ?usize) usize {
    return explicit_project_index orelse active_project_index orelse selected_project_index;
}

fn browserCommandHasProjectRef(params: std.json.Value) bool {
    if (params != .object) return false;
    const project_ref = params.object.get("workspace_id") orelse
        params.object.get("workspace") orelse
        params.object.get("project") orelse
        .null;
    return jsonString(project_ref) != null;
}

fn resolveClosedProjectIndex(state: *app_state.AppState, params: std.json.Value) ?usize {
    if (state.project_controller.archived_projects.items.len == 0) return null;
    if (params == .object) {
        if (jsonString(params.object.get("workspace") orelse params.object.get("project") orelse .null)) |project_ref| {
            if (std.mem.eql(u8, project_ref, "last") or std.mem.eql(u8, project_ref, "current")) return state.project_controller.archived_projects.items.len - 1;
            if (std.fmt.parseInt(usize, project_ref, 10)) |index| {
                if (index < state.project_controller.archived_projects.items.len) return index;
            } else |_| {}
            for (state.project_controller.archived_projects.items, 0..) |project, index| {
                if (std.mem.eql(u8, project.id, project_ref) or std.mem.eql(u8, project.path, project_ref) or std.mem.eql(u8, project.label, project_ref)) return index;
            }
            return null;
        }
    }
    return state.project_controller.archived_projects.items.len - 1;
}

fn resolveProjectIndexNullable(state: *app_state.AppState, params: std.json.Value) ?usize {
    if (params == .object and
        (params.object.get("workspace_id") != null or params.object.get("workspace") != null or params.object.get("project") != null))
    {
        return resolveProjectIndex(state, params);
    }
    return null;
}

fn targetIsChat(state: *app_state.AppState, target: PaneTarget) bool {
    const pane = state.project_controller.projects.items[target.project_index].workspace_layout.paneById(target.pane_id) orelse return false;
    return pane.ref == .chat;
}

fn targetIsTerminal(state: *app_state.AppState, target: PaneTarget) bool {
    const pane = state.project_controller.projects.items[target.project_index].workspace_layout.paneById(target.pane_id) orelse return false;
    return pane.ref == .terminal;
}

fn writeSelectedProjectPanes(s: *std.json.Stringify, state: *app_state.AppState) !void {
    if (state.project_controller.projects.items.len == 0) {
        try s.write(null);
        return;
    }
    try writeProjectPanes(s, state, state.project_controller.selected_index);
}

fn writeProjectPanes(s: *std.json.Stringify, state: *app_state.AppState, project_index: usize) !void {
    const project = &state.project_controller.projects.items[project_index];
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("focused_pane_id");
    if (project.workspace_layout.focused_pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("maximized_pane_id");
    if (project.workspace_layout.maximized_pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("focused_tab_id");
    if (app_state.workspace_tabs.focusedTabId(&project.workspace_layout)) |tab_id| try s.write(tab_id) else try s.write(null);
    try s.objectField("tabs");
    try writeWorkspaceTabs(s, &project.workspace_layout);
    try s.objectField("panes");
    try s.beginArray();
    for (project.workspace_layout.panes.items) |pane| {
        try writePane(s, state, project_index, pane);
    }
    try s.endArray();
    try s.objectField("root");
    if (project.workspace_layout.root) |root_node| {
        try app_state.WorkspaceLayout.writeWorkspaceNodeJson(s, root_node);
    } else {
        try s.write(null);
    }
    try s.endObject();
}

/// Workspace tabs in strip order. A split tile is one tab; `pane_ids` lists
/// its members so clients can map tabs back to panes without re-deriving
/// the grouping rule.
fn writeWorkspaceTabs(s: *std.json.Stringify, layout: *const app_state.WorkspaceLayout) !void {
    var iterator = app_state.workspace_tabs.Iterator{ .layout = layout };
    try s.beginArray();
    var index: usize = 0;
    while (iterator.next()) |tab| : (index += 1) {
        try s.beginObject();
        try s.objectField("tab_id");
        try s.write(tab.id);
        try s.objectField("index");
        try s.write(index);
        try s.objectField("preferred_pane_id");
        try s.write(tab.preferred_pane_id);
        try s.objectField("pane_count");
        try s.write(tab.pane_count);
        try s.objectField("focused");
        try s.write(app_state.workspace_tabs.focusedTabId(layout) == tab.id);
        try s.objectField("pane_ids");
        try s.beginArray();
        for (layout.panes.items) |pane| {
            if (app_state.workspace_tabs.tabIdForPane(layout, pane.id) == tab.id) try s.write(pane.id);
        }
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
}

fn writePane(s: *std.json.Stringify, state: *app_state.AppState, project_index: usize, pane: app_state.WorkspacePane) !void {
    const project = &state.project_controller.projects.items[project_index];
    try s.beginObject();
    try s.objectField("pane_id");
    try s.write(pane.id);
    try s.objectField("tab_id");
    if (app_state.workspace_tabs.tabIdForPane(&project.workspace_layout, pane.id)) |tab_id| try s.write(tab_id) else try s.write(null);
    if (pane.scroll_group_id) |group_id| {
        try s.objectField("scroll_group");
        try s.write(group_id);
    }
    try s.objectField("focused");
    try s.write(project.workspace_layout.focused_pane_id != null and project.workspace_layout.focused_pane_id.? == pane.id);
    try s.objectField("maximized");
    try s.write(project.workspace_layout.maximized_pane_id != null and project.workspace_layout.maximized_pane_id.? == pane.id);
    switch (pane.ref) {
        .chat => |ref| {
            try s.objectField("kind");
            try s.write("chat");
            try s.objectField("thread_index");
            try s.write(ref.thread_index);
            if (ref.thread_index < project.threads.items.len) {
                const thread = &project.threads.items[ref.thread_index];
                try s.objectField("local_thread_id");
                try s.write(thread.local_thread_id);
                try s.objectField("provider_thread_id");
                if (thread.provider_thread_id) |thread_id| try s.write(thread_id) else try s.write(null);
                try s.objectField("thread_title");
                try s.write(thread.title);
                try s.objectField("provider");
                try s.write(@tagName(thread.provider));
                try s.objectField("model");
                if (thread.model_ref) |model| try s.write(model) else try s.write(null);
                try s.objectField("send_pending");
                try s.write(thread.isSendPendingForUi());
                try s.objectField("completion_pending");
                try s.write(thread.completion_pending);
                try s.objectField("completed_at_ms");
                if (thread.completion_pending) try s.write(thread.completed_at_ms) else try s.write(null);
                const pending_approval = threadHasPendingApproval(thread);
                try s.objectField("pending_approval");
                try s.write(pending_approval);
                try s.objectField("attention");
                try s.write(pending_approval or thread.completion_pending);
                try s.objectField("attention_reasons");
                try s.beginArray();
                if (pending_approval) try s.write("pending_approval");
                if (thread.completion_pending) try s.write("completed");
                try s.endArray();
            }
        },
        .terminal => |ref| {
            try s.objectField("kind");
            try s.write("terminal");
            try s.objectField("dock_id");
            try s.write(ref.dock_id);
            if (state.projectTerminalDock(project_index, ref.dock_id)) |dock| {
                try s.objectField("running");
                try s.write(dock.hasRunningSession());
                try s.objectField("active_tab_index");
                try s.write(dock.active_tab_index);
                try s.objectField("tab_count");
                try s.write(dock.tabs.items.len);
                try s.objectField("cwd");
                if (dock.cwd) |cwd| try s.write(cwd) else try s.write(null);
            }
            try s.objectField("session_id");
            try s.write(if (state.projectTerminalDock(project_index, ref.dock_id)) |dock| dock.activeSessionId() else null);
            try writeTerminalIdentity(s, state, project_index, ref.dock_id);
            const attention = terminalDockHasAttention(state, project_index, project, ref.dock_id);
            try s.objectField("attention");
            try s.write(attention);
            try s.objectField("attention_reasons");
            try writeTerminalAttentionReasons(s, state, project_index, project, ref.dock_id);
        },
        .browser => {
            try s.objectField("kind");
            try s.write("browser");
            try s.objectField("visible");
            try s.write(state.isBrowserRuntimeActiveInWorkspace(project_index));
        },
        .file => |ref| {
            try s.objectField("kind");
            try s.write("file");
            try s.objectField("path");
            try s.write(ref.path);
        },
    }
    try s.endObject();
}

/// Terminal `title` and `agent_provider` for live pane rows, mirroring the
/// sidebar derivation (surface title -> live process label -> "Terminal";
/// foreground comm -> surface provider -> pinned provider) so detached
/// clients render the same label and provider glyph as the desktop.
fn writeTerminalIdentity(s: *std.json.Stringify, state: *app_state.AppState, project_index: usize, dock_id: u32) !void {
    var comm_buf: [96]u8 = undefined;
    var label_buf: [96]u8 = undefined;
    const surface = state.projectTerminalSurface(project_index, dock_id);
    var foreground_process: ?[]const u8 = null;
    var pinned_provider: ?[]const u8 = null;
    if (state.projectTerminalDock(project_index, dock_id)) |dock| {
        foreground_process = dock.activeForegroundProcessName(&comm_buf);
        pinned_provider = dock.activeTabPinnedProvider();
    }
    const title = blk: {
        if (surface) |item| if (item.title.len > 0) break :blk item.title;
        if (state.projectTerminalDock(project_index, dock_id)) |dock| {
            const live = dock.activeProcessLabel(&label_buf);
            if (live.len > 0) break :blk live;
        }
        break :blk "Terminal";
    };
    try s.objectField("title");
    try s.write(sidebar_ui.stripLeadingTitleSymbols(title));
    try s.objectField("agent_provider");
    if (sidebar_ui.terminalAgentProviderForMetadata(
        if (surface) |item| item.provider else null,
        foreground_process,
        pinned_provider,
    )) |provider| try s.write(@tagName(provider)) else try s.write(null);
    // Surface work status, distinct from `running` (shell process alive):
    // `working` matches the sidebar's green/active highlight so detached
    // clients classify active terminals exactly like the desktop.
    try s.objectField("status");
    if (surface) |item| try s.write(@tagName(state.terminalSurfaceDisplayStatus(item))) else try s.write(null);
    try s.objectField("working");
    try s.write(if (surface) |item| !item.completion_pending and item.status == .working else false);
}

fn writeThreadSummary(s: *std.json.Stringify, thread: app_state.ChatThread, index: usize) !void {
    try s.beginObject();
    try s.objectField("index");
    try s.write(index);
    try s.objectField("local_thread_id");
    try s.write(thread.local_thread_id);
    try s.objectField("title");
    try s.write(thread.title);
    try s.objectField("provider");
    try s.write(@tagName(thread.provider));
    try s.objectField("model");
    if (thread.model_ref) |model| try s.write(model) else try s.write(null);
    try writeThreadCreationSettings(s, thread);
    try s.objectField("provider_thread_id");
    if (thread.provider_thread_id) |thread_id| try s.write(thread_id) else try s.write(null);
    try s.objectField("message_count");
    try s.write(thread.messages.items.len);
    try s.objectField("send_pending");
    try s.write(thread.isSendPendingForUi());
    try s.objectField("completion_pending");
    try s.write(thread.completion_pending);
    try s.objectField("completed_at_ms");
    if (thread.completion_pending) try s.write(thread.completed_at_ms) else try s.write(null);
    try s.endObject();
}

fn writeThreadCreationSettings(s: *std.json.Stringify, thread: app_state.ChatThread) !void {
    try s.objectField("reasoning_effort");
    if (thread.reasoning_effort) |effort| try s.write(@tagName(effort)) else try s.write(null);
    try s.objectField("reasoning_variant");
    if (thread.opencode_reasoning_variant) |variant| try s.write(variant) else try s.write(null);
    try s.objectField("fast_mode");
    try s.write(thread.fast_mode == .on);
    try s.objectField("service_tier");
    if (thread.provider == .codex) {
        try s.write(if (thread.fast_mode == .on) "fast" else "default");
    } else {
        try s.write(null);
    }
}

fn writeTerminalsArray(s: *std.json.Stringify, state: *app_state.AppState, maybe_project_index: ?usize) !void {
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |project, project_index| {
        if (maybe_project_index) |wanted| {
            if (wanted != project_index) continue;
        }
        for (project.workspace_layout.panes.items) |pane| {
            if (pane.ref != .terminal) continue;
            const ref = pane.ref.terminal;
            try s.beginObject();
            try s.objectField("workspace_index");
            try s.write(project_index);
            try s.objectField("workspace_id");
            try s.write(project.id);
            try s.objectField("pane_id");
            try s.write(pane.id);
            try s.objectField("dock_id");
            try s.write(ref.dock_id);
            if (state.projectTerminalDock(project_index, ref.dock_id)) |dock| {
                try s.objectField("running");
                try s.write(dock.hasRunningSession());
                try s.objectField("active_tab_index");
                try s.write(dock.active_tab_index);
                try s.objectField("tab_count");
                try s.write(dock.tabs.items.len);
                try s.objectField("cwd");
                if (dock.cwd) |cwd| try s.write(cwd) else try s.write(null);
            }
            try writeTerminalIdentity(s, state, project_index, ref.dock_id);
            for (project.managed_processes.items) |process| {
                if (process.dock_id == null or process.dock_id.? != ref.dock_id) continue;
                try s.objectField("process");
                try s.beginObject();
                try s.objectField("name");
                try s.write(process.name);
                try s.objectField("status");
                try s.write(@tagName(process.status));
                try s.endObject();
                break;
            }
            const attention = terminalDockHasAttention(state, project_index, &project, ref.dock_id);
            try s.objectField("attention");
            try s.write(attention);
            try s.objectField("attention_reasons");
            try writeTerminalAttentionReasons(s, state, project_index, &project, ref.dock_id);
            try s.endObject();
        }
    }
    try s.endArray();
}

fn workspaceProcessesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndexNullable(state, params);
    if (project_index) |index| {
        if (index >= state.project_controller.projects.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        if (try refreshStackConfigOrError(allocator, id_value, state, index)) |response| return response;
        state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(index);
        state.pruneExpiredWorkspaceLeases(index);
    } else {
        var index: usize = 0;
        while (index < state.project_controller.projects.items.len) : (index += 1) {
            if (try refreshStackConfigOrError(allocator, id_value, state, index)) |response| return response;
            state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(index);
            state.pruneExpiredWorkspaceLeases(index);
        }
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("processes");
    try writeWorkspaceProcessesArray(&s, state, project_index);
    try s.objectField("leases");
    try writeWorkspaceLeasesArray(&s, state, project_index);
    try s.objectField("polled_at_ms");
    try s.write(platform_runtime.unixTimestampMs());
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeWorkspaceProcessesArray(s: *std.json.Stringify, state: *app_state.AppState, maybe_project_index: ?usize) !void {
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        if (maybe_project_index) |wanted| if (wanted != project_index) continue;
        state.refreshManagedProcessStatuses(project_index);
        for (project.managed_processes.items) |*process| try writeManagedProcess(s, state, project_index, process, false);

        for (project.terminal_docks.items) |*entry| {
            if (managedProcessUsesDock(project, entry.id)) continue;
            try writeTerminalWorkspaceProcess(s, state, project_index, entry.id, &entry.dock);
        }
        try writeTerminalWorkspaceProcess(s, state, project_index, 0, &project.terminal_dock);
        for (project.tracked_terminal_processes.items) |*tracked| {
            if (tracked.missing_since_ms == null or managedProcessUsesDock(project, tracked.dock_id)) continue;
            try writePendingTerminalWorkspaceProcess(s, project_index, project, tracked);
        }
        project.pruneTerminalProcessOutcomes(state.allocator, platform_runtime.unixTimestampMs());
        for (project.terminal_process_outcomes.items) |*outcome| {
            if (managedProcessUsesDock(project, outcome.dock_id)) continue;
            try writeTerminalWorkspaceOutcome(s, project_index, project, outcome);
        }

        for (project.threads.items, 0..) |*thread, thread_index| {
            try writeGuiAgentWorkspaceProcess(s, project, project_index, thread, thread_index);
            try writeBackgroundWorkspaceProcesses(s, project, project_index, thread, thread_index, false);
        }
        for (project.archived_threads.items, 0..) |*thread, thread_index| {
            try writeBackgroundWorkspaceProcesses(s, project, project_index, thread, thread_index, true);
        }
    }
    try s.endArray();
}

fn managedProcessUsesDock(project: *const app_state.Project, dock_id: u32) bool {
    for (project.managed_processes.items) |process| {
        if (process.dock_id != null and process.dock_id.? == dock_id) return true;
    }
    return false;
}

fn writeTerminalWorkspaceProcess(
    s: *std.json.Stringify,
    state: *app_state.AppState,
    project_index: usize,
    dock_id: u32,
    dock: anytype,
) !void {
    const snapshot = dock.activeRuntimeProcessSnapshot() orelse return;
    if (!snapshot.running) return;
    const session_id = dock.activeSessionId() orelse return;
    const project = &state.project_controller.projects.items[project_index];
    const tracked = project.terminalProcessActiveForSession(session_id) orelse return;
    var label_buffer: [96]u8 = undefined;
    const command = dock.activeForegroundProcessName(&label_buffer) orelse dock.activeProcessLabel(&label_buffer);
    const surface = state.surfaceBySessionIdConst(session_id);

    try s.beginObject();
    try s.objectField("id");
    try s.write(tracked.process_id);
    try s.objectField("source");
    try s.write("terminal");
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("name");
    try s.write(command);
    try s.objectField("command");
    try s.write(command);
    try s.objectField("cwd");
    if (dock.cwd) |cwd| try s.write(cwd) else try s.write(project.path);
    try s.objectField("status");
    try s.write("running");
    try s.objectField("classification");
    try s.write(@tagName(app_state.classifyWorkspaceCommand(command)));
    try s.objectField("resources");
    try writeWorkspaceResources(s, &.{}, command, dock.cwd orelse project.path);
    try s.objectField("pid");
    if (snapshot.pid) |pid| try s.write(pid) else try s.write(null);
    try s.objectField("process_group");
    if (snapshot.process_group) |process_group| try s.write(process_group) else try s.write(null);
    try s.objectField("started_at_ms");
    try s.write(snapshot.started_at_ms);
    try s.objectField("dock_id");
    try s.write(dock_id);
    try s.objectField("pane_id");
    if (workspacePaneIdForDock(project, dock_id)) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("owner");
    try s.beginObject();
    try s.objectField("id");
    try s.write(session_id);
    try s.objectField("kind");
    try s.write(if (surface != null and surface.?.provider != null) "agent" else "terminal");
    try s.objectField("session_id");
    try s.write(session_id);
    try s.objectField("title");
    if (surface) |owner_surface| try s.write(owner_surface.title) else try s.write(command);
    try s.objectField("provider");
    if (surface) |owner_surface| {
        if (owner_surface.provider) |provider| try s.write(@tagName(provider)) else try s.write(null);
    } else try s.write(null);
    try s.objectField("cancel_method");
    try s.write("terminal.write Ctrl-C or close the pane");
    try s.endObject();
    try s.endObject();
}

fn writePendingTerminalWorkspaceProcess(
    s: *std.json.Stringify,
    project_index: usize,
    project: *const app_state.Project,
    tracked: *const app_state.TrackedTerminalProcess,
) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(tracked.process_id);
    try s.objectField("source");
    try s.write("terminal");
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("name");
    try s.write(tracked.command);
    try s.objectField("command");
    try s.write(tracked.command);
    try s.objectField("cwd");
    try s.write(tracked.cwd);
    try s.objectField("status");
    try s.write("stopping");
    try s.objectField("classification");
    try s.write(@tagName(app_state.classifyWorkspaceCommand(tracked.command)));
    try s.objectField("resources");
    try s.beginArray();
    try s.endArray();
    try s.objectField("pid");
    if (tracked.pid) |pid| try s.write(pid) else try s.write(null);
    try s.objectField("process_group");
    if (tracked.process_group) |process_group| try s.write(process_group) else try s.write(null);
    try s.objectField("started_at_ms");
    try s.write(tracked.started_at_ms);
    try s.objectField("dock_id");
    try s.write(tracked.dock_id);
    try s.objectField("pane_id");
    if (tracked.pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("owner");
    try s.beginObject();
    try s.objectField("id");
    try s.write(tracked.session_id);
    try s.objectField("kind");
    try s.write(tracked.owner_kind);
    try s.objectField("session_id");
    try s.write(tracked.session_id);
    try s.objectField("title");
    try s.write(tracked.owner_title);
    try s.objectField("provider");
    if (tracked.provider) |provider| try s.write(provider) else try s.write(null);
    try s.objectField("cancel_method");
    try s.write("terminal.write Ctrl-C or close the pane");
    try s.endObject();
    try s.endObject();
}

fn writeTerminalWorkspaceOutcome(
    s: *std.json.Stringify,
    project_index: usize,
    project: *const app_state.Project,
    outcome: *const app_state.TerminalProcessOutcome,
) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(outcome.process_id);
    try s.objectField("source");
    try s.write("terminal");
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("name");
    try s.write(outcome.command);
    try s.objectField("command");
    try s.write(outcome.command);
    try s.objectField("cwd");
    try s.write(outcome.cwd);
    try s.objectField("status");
    try s.write(@tagName(outcome.status));
    try s.objectField("classification");
    try s.write(@tagName(app_state.classifyWorkspaceCommand(outcome.command)));
    try s.objectField("resources");
    try s.beginArray();
    try s.endArray();
    try s.objectField("pid");
    if (outcome.pid) |pid| try s.write(pid) else try s.write(null);
    try s.objectField("process_group");
    if (outcome.process_group) |process_group| try s.write(process_group) else try s.write(null);
    try s.objectField("started_at_ms");
    try s.write(outcome.started_at_ms);
    try s.objectField("finished_at_ms");
    try s.write(outcome.finished_at_ms);
    try s.objectField("exit_code");
    if (outcome.exit_code) |exit_code| try s.write(exit_code) else try s.write(null);
    try s.objectField("signal");
    if (outcome.signal) |signal| try s.write(signal) else try s.write(null);
    try s.objectField("cancellation_reason");
    if (outcome.cancellation_reason) |reason| try s.write(reason) else try s.write(null);
    try s.objectField("dock_id");
    try s.write(outcome.dock_id);
    try s.objectField("pane_id");
    if (outcome.pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("owner");
    try s.beginObject();
    try s.objectField("id");
    try s.write(outcome.session_id);
    try s.objectField("kind");
    try s.write(outcome.owner_kind);
    try s.objectField("session_id");
    try s.write(outcome.session_id);
    try s.objectField("title");
    try s.write(outcome.owner_title);
    try s.objectField("provider");
    if (outcome.provider) |provider| try s.write(provider) else try s.write(null);
    try s.objectField("cancel_method");
    try s.write("none (process finished)");
    try s.endObject();
    try s.endObject();
}

fn workspacePaneIdForDock(project: *const app_state.Project, dock_id: u32) ?app_state.WorkspacePaneId {
    for (project.workspace_layout.panes.items) |pane| {
        switch (pane.ref) {
            .terminal => |ref| if (ref.dock_id == dock_id) return pane.id,
            else => {},
        }
    }
    return null;
}

fn writeGuiAgentWorkspaceProcess(
    s: *std.json.Stringify,
    project: *const app_state.Project,
    project_index: usize,
    thread: *const app_state.ChatThread,
    thread_index: usize,
) !void {
    if (!thread.isSendPendingForUi()) return;
    var id_buffer: [160]u8 = undefined;
    const process_id = std.fmt.bufPrint(&id_buffer, "turn:{s}", .{thread.local_thread_id}) catch thread.local_thread_id;
    var command_buffer: [96]u8 = undefined;
    const command = std.fmt.bufPrint(&command_buffer, "{s} GUI agent", .{@tagName(thread.provider)}) catch "GUI agent";
    try s.beginObject();
    try s.objectField("id");
    try s.write(process_id);
    try s.objectField("source");
    try s.write("gui_agent");
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("name");
    try s.write(thread.title);
    try s.objectField("command");
    try s.write(command);
    try s.objectField("cwd");
    try s.write(project.path);
    try s.objectField("status");
    try s.write("running");
    try s.objectField("classification");
    try s.write("other");
    try s.objectField("resources");
    try s.beginArray();
    try s.endArray();
    try s.objectField("pid");
    try s.write(null);
    try s.objectField("process_group");
    try s.write(null);
    try s.objectField("started_at_ms");
    if (thread.sendStartedAtMsForUi()) |started_at_ms| try s.write(started_at_ms) else try s.write(null);
    try s.objectField("thread_index");
    try s.write(thread_index);
    try s.objectField("thread_id");
    try s.write(thread.local_thread_id);
    try s.objectField("runtime_profile");
    try s.write(threadRuntimeProfileId(thread));
    try s.objectField("remote");
    try s.write(!threadRunsLocally(thread));
    try s.objectField("owner");
    try s.beginObject();
    try s.objectField("id");
    try s.write(thread.local_thread_id);
    try s.objectField("kind");
    try s.write("gui_agent");
    try s.objectField("thread_id");
    try s.write(thread.local_thread_id);
    try s.objectField("provider");
    try s.write(@tagName(thread.provider));
    try s.objectField("title");
    try s.write(thread.title);
    try s.objectField("cancel_method");
    try s.write("chat.stop");
    try s.endObject();
    try s.endObject();
}

fn writeBackgroundWorkspaceProcesses(
    s: *std.json.Stringify,
    project: *const app_state.Project,
    project_index: usize,
    thread: *const app_state.ChatThread,
    thread_index: usize,
    archived: bool,
) !void {
    for (thread.background_tasks.items, 0..) |task, task_index| {
        var id_buffer: [256]u8 = undefined;
        const process_id = if (task.task_id) |task_id|
            std.fmt.bufPrint(&id_buffer, "task:{s}", .{task_id}) catch task_id
        else
            std.fmt.bufPrint(&id_buffer, "task:{s}:{d}", .{ thread.local_thread_id, task_index }) catch thread.local_thread_id;
        try s.beginObject();
        try s.objectField("id");
        try s.write(process_id);
        try s.objectField("source");
        try s.write("background_task");
        try s.objectField("workspace_index");
        try s.write(project_index);
        try s.objectField("workspace_id");
        try s.write(project.id);
        try s.objectField("name");
        try s.write(task.command);
        try s.objectField("command");
        try s.write(task.command);
        const task_cwd = task.cwd orelse thread.cwd orelse project.path;
        const is_local = threadRunsLocally(thread);
        try s.objectField("cwd");
        try s.write(task_cwd);
        try s.objectField("status");
        try s.write(@tagName(task.status));
        try s.objectField("classification");
        try s.write(@tagName(app_state.classifyWorkspaceCommand(task.command)));
        try s.objectField("resources");
        if (is_local) {
            try writeWorkspaceResources(s, &.{}, task.command, task_cwd);
        } else {
            try s.beginArray();
            try s.endArray();
        }
        try s.objectField("runtime_profile");
        try s.write(threadRuntimeProfileId(thread));
        try s.objectField("remote");
        try s.write(!is_local);
        try s.objectField("pid");
        if (task.pid) |pid| try s.write(pid) else try s.write(null);
        try s.objectField("process_group");
        if (task.pid) |pid| try s.write(pid) else try s.write(null);
        try s.objectField("provider_process_id");
        if (task.process_id) |provider_process_id| try s.write(provider_process_id) else try s.write(null);
        try s.objectField("started_at_ms");
        try s.write(task.started_at_ms);
        try s.objectField("updated_at_ms");
        try s.write(task.updated_at_ms);
        try s.objectField("thread_index");
        try s.write(thread_index);
        try s.objectField("thread_id");
        try s.write(thread.local_thread_id);
        try s.objectField("archived_thread");
        try s.write(archived);
        try s.objectField("owner");
        try s.beginObject();
        try s.objectField("id");
        try s.write(thread.local_thread_id);
        try s.objectField("kind");
        try s.write("gui_agent");
        try s.objectField("thread_id");
        try s.write(thread.local_thread_id);
        try s.objectField("provider");
        try s.write(@tagName(thread.provider));
        try s.objectField("title");
        try s.write(thread.title);
        try s.objectField("cancel_method");
        try s.write("stop the owning agent or background PID");
        try s.endObject();
        try s.endObject();
    }
}

fn threadRuntimeProfileId(thread: *const app_state.ChatThread) []const u8 {
    if (thread.pinnedRuntimeRoute()) |pinned| return pinned.profile_id;
    return thread.selectedRuntimeRoute().profile_id;
}

fn threadRunsLocally(thread: *const app_state.ChatThread) bool {
    return std.mem.eql(u8, threadRuntimeProfileId(thread), chat_types.LOCAL_RUNTIME_PROFILE_ID);
}

fn ownerMatchesThread(request_owner: []const u8, thread_id: []const u8) bool {
    if (std.mem.eql(u8, request_owner, thread_id)) return true;
    return request_owner.len > thread_id.len and
        std.mem.startsWith(u8, request_owner, thread_id) and
        request_owner[thread_id.len] == '#';
}

fn writeWorkspaceResources(s: *std.json.Stringify, explicit: anytype, command: []const u8, cwd: ?[]const u8) !void {
    var build_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
    try s.beginArray();
    for (explicit) |resource| try s.write(app_state.scopeWorkspaceResource(&build_buf, resource, command, cwd));
    if (app_state.inferredWorkspaceResource(command)) |inferred| {
        const scoped_inferred = app_state.scopeWorkspaceResource(&build_buf, inferred, command, cwd);
        var duplicate = false;
        for (explicit) |resource| {
            var explicit_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
            const scoped_explicit = app_state.scopeWorkspaceResource(&explicit_buf, resource, command, cwd);
            if (std.mem.eql(u8, scoped_explicit, scoped_inferred)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try s.write(scoped_inferred);
    }
    try s.endArray();
}

fn writeWorkspaceLeasesArray(s: *std.json.Stringify, state: *app_state.AppState, maybe_project_index: ?usize) !void {
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        if (maybe_project_index) |wanted| if (wanted != project_index) continue;
        for (project.workspace_leases.items) |*lease| {
            try s.beginObject();
            try s.objectField("id");
            try s.write(lease.id);
            try s.objectField("workspace_index");
            try s.write(project_index);
            try s.objectField("workspace_id");
            try s.write(project.id);
            try s.objectField("owner");
            try s.write(lease.owner);
            try s.objectField("command");
            try s.write(lease.command);
            try s.objectField("resources");
            try s.beginArray();
            for (lease.resources.items) |resource| try s.write(resource);
            try s.endArray();
            try s.objectField("created_at_ms");
            try s.write(lease.created_at_ms);
            try s.objectField("expires_at_ms");
            try s.write(lease.expires_at_ms);
            try s.endObject();
        }
    }
    try s.endArray();
}

const WorkspaceResourceRequest = struct {
    storage: [16][]const u8 = undefined,
    len: usize = 0,

    fn items(self: *const WorkspaceResourceRequest) []const []const u8 {
        return self.storage[0..self.len];
    }

    fn append(self: *WorkspaceResourceRequest, resource: []const u8) !void {
        const trimmed = std.mem.trim(u8, resource, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > 128) return error.InvalidResource;
        for (self.items()) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return;
        }
        if (self.len >= self.storage.len) return error.TooManyResources;
        self.storage[self.len] = trimmed;
        self.len += 1;
    }
};

fn workspaceResourceRequest(
    params: std.json.Value,
    command: []const u8,
    default_cwd: ?[]const u8,
    build_buf: *[app_state.BUILD_RESOURCE_MAX_LEN]u8,
) !WorkspaceResourceRequest {
    const cwd = stringParam(params, "cwd") orelse default_cwd;
    var request: WorkspaceResourceRequest = .{};
    if (params == .object) {
        if (params.object.get("resources")) |resources| {
            if (resources != .array) return error.InvalidResource;
            for (resources.array.items) |resource| {
                const value = jsonString(resource) orelse return error.InvalidResource;
                try request.append(app_state.scopeWorkspaceResource(build_buf, value, command, cwd));
            }
        }
        if (stringParam(params, "resource")) |resource| {
            try request.append(app_state.scopeWorkspaceResource(build_buf, resource, command, cwd));
        }
    }
    if (app_state.inferredWorkspaceResource(command)) |resource| {
        try request.append(app_state.scopeWorkspaceResource(build_buf, resource, command, cwd));
    }
    return request;
}

fn workspaceCheckCommandResponse(
    allocator: std.mem.Allocator,
    id_value: std.json.Value,
    state: *app_state.AppState,
    params: std.json.Value,
    acquire_rejected: bool,
) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const project = &state.project_controller.projects.items[project_index];
    const command = stringParam(params, "command") orelse "";
    const owner = stringParam(params, "owner") orelse "";
    var build_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
    const resource_request = workspaceResourceRequest(params, command, project.path, &build_buf) catch |err|
        return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err));
    if (command.len == 0 and resource_request.len == 0) {
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.checkCommand requires command or resources");
    }
    state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(project_index);
    state.pruneExpiredWorkspaceLeases(project_index);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(state.project_controller.projects.items[project_index].id);
    try s.objectField("command");
    try s.write(command);
    try s.objectField("classification");
    try s.write(@tagName(app_state.classifyWorkspaceCommand(command)));
    try s.objectField("resources");
    try s.beginArray();
    for (resource_request.items()) |resource| try s.write(resource);
    try s.endArray();
    try s.objectField("conflicts");
    const conflict_count = try writeWorkspaceConflicts(&s, state, project_index, owner, resource_request.items());
    try s.objectField("allowed");
    try s.write(conflict_count == 0);
    try s.objectField("conflict_count");
    try s.write(conflict_count);
    if (acquire_rejected) {
        try s.objectField("acquired");
        try s.write(false);
    }
    try s.objectField("warning");
    if (conflict_count > 0) try s.write("Another command owns a requested workspace resource.") else try s.write(null);
    try s.objectField("options");
    try s.beginArray();
    try s.write("wait");
    try s.write("cancel_existing");
    try s.write("run_anyway");
    try s.write("open_owner");
    try s.endArray();
    if (conflict_count > 0) {
        try s.objectField("how_to_wait");
        try s.write("Do not sleep or poll. Run the command as `verde lease run -- <command>` (a background task if your shell times out): it starts the moment the resource is free, follows an identical run instead of repeating it when sources are unchanged, and releases on exit. Otherwise call report_chat_blocked with waiting_for_resources and yield; Verde resumes this chat when the resource frees.");
    }
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn workspaceAcquireLeaseResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const project = &state.project_controller.projects.items[project_index];
    const owner = stringParam(params, "owner") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.acquireLease requires owner");
    const command = stringParam(params, "command") orelse "";
    const cwd = stringParam(params, "cwd") orelse project.path;
    var build_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
    const resources = workspaceResourceRequest(params, command, project.path, &build_buf) catch |err|
        return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err));
    if (resources.len == 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.acquireLease requires resources or a classified command");
    const force = boolParam(params, "force") orelse false;
    const ttl_ms = std.math.clamp(intParam(params, "ttl_ms") orelse 120_000, 1_000, 3_600_000);

    state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(project_index);
    if (!force and workspaceProcessConflictCount(state, project_index, owner, resources.items()) > 0) {
        return try workspaceCheckCommandResponse(allocator, id_value, state, params, true);
    }
    // The session daemon owns the lease registry; every volatile projection
    // replaces `workspace_leases` with the daemon's list, so a GUI-only lease
    // would vanish within a second. Acquire there first, then mirror locally
    // under the daemon's lease id so reads before the next projection agree.
    var daemon_arena = std.heap.ArenaAllocator.init(allocator);
    defer daemon_arena.deinit();
    const daemon_lease = switch (daemonLeaseAcquire(daemon_arena.allocator(), state, project_index, owner, command, cwd, resources.items(), ttl_ms, force)) {
        .acquired => |value| value,
        .conflict => return try workspaceCheckCommandResponse(allocator, id_value, state, params, true),
        .failed => |message| return try errorResponseAlloc(allocator, id_value, "daemon_error", message),
        .unavailable => null,
    };
    // Mirror with force: the daemon already arbitrated, and stale projected
    // entries are replaced by the next projection anyway.
    const lease = state.acquireWorkspaceLease(project_index, owner, command, resources.items(), ttl_ms, force or daemon_lease != null) catch |err| switch (err) {
        error.LeaseConflict => return try workspaceCheckCommandResponse(allocator, id_value, state, params, true),
        error.LeaseOwnerRequired, error.LeaseResourcesRequired => return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err)),
        else => return err,
    };
    if (daemon_lease) |acquired| {
        const daemon_id = try state.allocator.dupe(u8, acquired.lease_id);
        state.allocator.free(lease.id);
        lease.id = daemon_id;
        if (acquired.expires_at_ms) |expires_at_ms| lease.expires_at_ms = expires_at_ms;
        if (acquired.created_at_ms) |created_at_ms| lease.created_at_ms = created_at_ms;
    }
    if (force) notifyForcedWorkspaceConflictOwners(state, project_index, owner, command, resources.items());

    return try okValueResponse(allocator, id_value, .{
        .acquired = true,
        .forced = force,
        .workspace_index = project_index,
        .workspace_id = state.project_controller.projects.items[project_index].id,
        .lease_id = lease.id,
        .owner = lease.owner,
        .command = lease.command,
        .resources = lease.resources.items,
        .created_at_ms = lease.created_at_ms,
        .expires_at_ms = lease.expires_at_ms,
    });
}

fn workspaceReleaseLeaseResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const owner = stringParam(params, "owner") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.releaseLease requires owner");
    const lease_id = stringParam(params, "lease_id") orelse stringParam(params, "id");
    const daemon_released = daemonLeaseRelease(allocator, state, project_index, owner, lease_id);
    const released = @max(state.releaseWorkspaceLease(project_index, owner, lease_id), daemon_released);
    return try okValueResponse(allocator, id_value, .{
        .released = released,
        .workspace_index = project_index,
        .workspace_id = state.project_controller.projects.items[project_index].id,
        .lease_id = lease_id,
        .owner = owner,
    });
}

const DAEMON_LEASE_TIMEOUT_MS: u32 = 1_500;

const DaemonLeaseAcquire = union(enum) {
    acquired: struct {
        lease_id: []const u8,
        created_at_ms: ?i64,
        expires_at_ms: ?i64,
    },
    conflict,
    failed: []const u8,
    /// No reachable daemon (or a test build): fall back to the local list.
    unavailable,
};

fn daemonLeaseWorkspaceRef(state: *app_state.AppState, project_index: usize) headless.registry.WorkspaceRef {
    const project = &state.project_controller.projects.items[project_index];
    return .{ .workspace_id = project.id };
}

/// `arena` owns the returned strings.
fn daemonLeaseAcquire(
    arena: std.mem.Allocator,
    state: *app_state.AppState,
    project_index: usize,
    owner: []const u8,
    command: []const u8,
    cwd: ?[]const u8,
    resources: []const []const u8,
    ttl_ms: i64,
    force: bool,
) DaemonLeaseAcquire {
    if (builtin.is_test) return .unavailable;
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = arena,
        .pref_path = state.storage.pref_path,
        .timeout_ms = DAEMON_LEASE_TIMEOUT_MS,
    };
    var client = daemon_client.headlessClient(arena, &transport);
    var parsed = client.call("lease.acquire", headless.registry.LeaseAcquireRequest{
        .workspace = daemonLeaseWorkspaceRef(state, project_index),
        .owner = owner,
        .command = command,
        .cwd = cwd,
        .resources = resources,
        .force = force,
        .ttl_ms = ttl_ms,
    }) catch |err| {
        log.warn("daemon lease.acquire unavailable, using local lease: {s}", .{@errorName(err)});
        return .unavailable;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        if (std.mem.eql(u8, err.code, headless.protocol.ERR_CONFLICT)) return .conflict;
        return .{ .failed = arena.dupe(u8, err.message) catch "daemon lease.acquire failed" };
    }
    const result = parsed.response.result orelse return .{ .failed = "daemon lease.acquire returned no result" };
    if (result != .object) return .{ .failed = "daemon lease.acquire returned an invalid result" };
    const lease_id = switch (result.object.get("lease_id") orelse .null) {
        .string => |value| arena.dupe(u8, value) catch return .{ .failed = "out of memory" },
        else => return .{ .failed = "daemon lease.acquire returned no lease_id" },
    };
    return .{ .acquired = .{
        .lease_id = lease_id,
        .created_at_ms = jsonI64Field(result, "created_at_ms"),
        .expires_at_ms = jsonI64Field(result, "expires_at_ms"),
    } };
}

fn jsonI64Field(object: std.json.Value, name: []const u8) ?i64 {
    return switch (object.object.get(name) orelse .null) {
        .integer => |value| value,
        else => null,
    };
}

/// Returns the daemon's released count; 0 when the daemon is unreachable.
fn daemonLeaseRelease(
    allocator: std.mem.Allocator,
    state: *app_state.AppState,
    project_index: usize,
    owner: []const u8,
    lease_id: ?[]const u8,
) usize {
    if (builtin.is_test) return 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = arena.allocator(),
        .pref_path = state.storage.pref_path,
        .timeout_ms = DAEMON_LEASE_TIMEOUT_MS,
    };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = client.call("lease.release", headless.registry.LeaseReleaseRequest{
        .workspace = daemonLeaseWorkspaceRef(state, project_index),
        .owner = owner,
        .lease_id = lease_id,
    }) catch |err| {
        log.warn("daemon lease.release unavailable: {s}", .{@errorName(err)});
        return 0;
    };
    defer parsed.deinit();
    const result = parsed.response.result orelse return 0;
    if (result != .object) return 0;
    const count = jsonI64Field(result, "released_count") orelse return 0;
    return @intCast(@max(count, 0));
}

/// Registers a GUI-side waiter that resumes a blocked chat (through the
/// session daemon's `chat.tasks.resume`) once no other owner holds any of the
/// requested resources. Leases and process conflicts are GUI state, which is
/// why the waiter lives here rather than in the daemon.
fn workspaceWaitForResourcesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndex(state, params) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    const local_thread_id = stringParam(params, "local_thread_id") orelse
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.waitForResources requires local_thread_id");
    if (local_thread_id.len == 0 or local_thread_id.len > 256)
        return try errorResponseAlloc(allocator, id_value, "invalid_request", "invalid local_thread_id");
    var build_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
    const resources = workspaceResourceRequest(params, "", null, &build_buf) catch |err|
        return try errorResponseAlloc(allocator, id_value, "invalid_request", @errorName(err));
    if (resources.len == 0) return try errorResponseAlloc(allocator, id_value, "invalid_request", "workspace.waitForResources requires resources");
    const reason_full = stringParam(params, "reason") orelse "";
    const reason = reason_full[0..@min(reason_full.len, 2048)];
    const workspace_id = state.project_controller.projects.items[project_index].id;
    state.resource_waiters.register(
        state.allocator,
        workspace_id,
        local_thread_id,
        resources.items(),
        reason,
        platform_runtime.unixTimestampMs(),
    ) catch |err| return try errorResponseAlloc(allocator, id_value, "rejected", @errorName(err));
    state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(project_index);
    return try okValueResponse(allocator, id_value, .{
        .waiting = true,
        .workspace_index = project_index,
        .workspace_id = workspace_id,
        .local_thread_id = local_thread_id,
        .resources = resources.items(),
        .busy_now = resourcesBusy(state, project_index, local_thread_id, resources.items()),
    });
}

fn resourcesBusy(state: *app_state.AppState, project_index: usize, owner: []const u8, resources: []const []const u8) bool {
    if (workspaceProcessConflictCount(state, project_index, owner, resources) > 0) return true;
    const project = &state.project_controller.projects.items[project_index];
    for (project.workspace_leases.items) |*lease| {
        if (std.mem.eql(u8, owner, lease.owner)) continue;
        if (firstWorkspaceResourceOverlap(resources, lease.resources.items) != null) return true;
    }
    return false;
}

const ResourceWaiterChecker = struct {
    state: *app_state.AppState,
    polled: std.StaticBitSet(64) = .empty,

    pub fn busy(self: *ResourceWaiterChecker, workspace_id: []const u8, owner: []const u8, resources: []const []const u8) ?bool {
        for (self.state.project_controller.projects.items, 0..) |project, index| {
            if (!std.mem.eql(u8, project.id, workspace_id)) continue;
            if (index < 64 and !self.polled.isSet(index)) {
                self.polled.set(index);
                self.state.pollWorkspaceTerminalProcessLifecyclesForLiveRead(index);
                self.state.pruneExpiredWorkspaceLeases(index);
            }
            return resourcesBusy(self.state, index, owner, resources);
        }
        return null;
    }
};

/// Main-loop tick for chats waiting on workspace resources.
pub fn pollResourceWaiters(state: *app_state.AppState) void {
    if (state.resource_waiters.isEmpty()) return;
    var checker: ResourceWaiterChecker = .{ .state = state };
    state.resource_waiters.poll(state.allocator, state.storage.pref_path, platform_runtime.unixTimestampMs(), &checker);
}

fn writeWorkspaceConflicts(
    s: *std.json.Stringify,
    state: *app_state.AppState,
    project_index: usize,
    request_owner: []const u8,
    request_resources: []const []const u8,
) !usize {
    var count: usize = 0;
    const project = &state.project_controller.projects.items[project_index];
    try s.beginArray();
    for (project.managed_processes.items) |*process| {
        if (!managedProcessStatusActive(process.status)) continue;
        const command = if (process.command.len > 0) process.command else process.name;
        const process_cwd = if (process.cwd.len > 0) process.cwd else project.path;
        const resource = conflictingWorkspaceResource(request_resources, process.resources.items, command, process_cwd) orelse continue;
        const dock = if (process.dock_id) |dock_id| state.projectTerminalDock(project_index, dock_id) else null;
        const session_id = if (dock) |process_dock| process_dock.activeSessionId() else null;
        if (session_id != null and std.mem.eql(u8, request_owner, session_id.?)) continue;
        const id = try std.fmt.allocPrint(state.allocator, "proc:{s}:{s}", .{ project.id, process.name });
        defer state.allocator.free(id);
        try writeWorkspaceConflict(s, .{
            .kind = "process",
            .source = "configured",
            .resource = resource,
            .id = id,
            .owner = session_id orelse id,
            .owner_kind = if (process.kind == .agent) "agent" else "managed_process",
            .session_id = session_id,
            .pane_id = process.pane_id,
            .command = command,
            .status = @tagName(process.status),
            .started_at_ms = process.last_start_ms,
            .cancel_method = "process.stop",
        });
        count += 1;
    }
    for (project.terminal_docks.items) |*entry| {
        if (managedProcessUsesDock(project, entry.id)) continue;
        count += try writeTerminalWorkspaceConflict(s, state, project_index, entry.id, &entry.dock, request_owner, request_resources);
    }
    count += try writeTerminalWorkspaceConflict(s, state, project_index, 0, &project.terminal_dock, request_owner, request_resources);
    for (project.threads.items) |*thread| count += try writeBackgroundWorkspaceConflicts(s, project, thread, request_owner, request_resources);
    for (project.archived_threads.items) |*thread| count += try writeBackgroundWorkspaceConflicts(s, project, thread, request_owner, request_resources);

    for (project.workspace_leases.items) |*lease| {
        if (std.mem.eql(u8, request_owner, lease.owner)) continue;
        const resource = firstWorkspaceResourceOverlap(request_resources, lease.resources.items) orelse continue;
        try writeWorkspaceConflict(s, .{
            .kind = "lease",
            .source = "lease",
            .resource = resource,
            .id = lease.id,
            .owner = lease.owner,
            .owner_kind = "agent",
            .command = lease.command,
            .status = "leased",
            .started_at_ms = lease.created_at_ms,
            .expires_at_ms = lease.expires_at_ms,
            .cancel_method = "workspace.releaseLease (owner only)",
        });
        count += 1;
    }
    try s.endArray();
    return count;
}

const WorkspaceConflict = struct {
    kind: []const u8,
    source: []const u8,
    resource: []const u8,
    id: []const u8,
    owner: []const u8,
    owner_kind: []const u8,
    session_id: ?[]const u8 = null,
    pane_id: ?u32 = null,
    thread_id: ?[]const u8 = null,
    command: []const u8,
    status: []const u8,
    started_at_ms: i64 = 0,
    expires_at_ms: ?i64 = null,
    cancel_method: []const u8,
};

fn writeWorkspaceConflict(s: *std.json.Stringify, conflict: WorkspaceConflict) !void {
    try s.beginObject();
    inline for (.{
        .{ "kind", conflict.kind },
        .{ "source", conflict.source },
        .{ "resource", conflict.resource },
        .{ "id", conflict.id },
        .{ "owner", conflict.owner },
        .{ "owner_kind", conflict.owner_kind },
        .{ "command", conflict.command },
        .{ "status", conflict.status },
        .{ "cancel_method", conflict.cancel_method },
    }) |field| {
        try s.objectField(field[0]);
        try s.write(field[1]);
    }
    try s.objectField("session_id");
    if (conflict.session_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("pane_id");
    if (conflict.pane_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("thread_id");
    if (conflict.thread_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("started_at_ms");
    try s.write(conflict.started_at_ms);
    try s.objectField("expires_at_ms");
    if (conflict.expires_at_ms) |value| try s.write(value) else try s.write(null);
    try s.endObject();
}

fn writeTerminalWorkspaceConflict(
    s: *std.json.Stringify,
    state: *app_state.AppState,
    project_index: usize,
    dock_id: u32,
    dock: anytype,
    request_owner: []const u8,
    request_resources: []const []const u8,
) !usize {
    const snapshot = dock.activeRuntimeProcessSnapshot() orelse return 0;
    if (!snapshot.running) return 0;
    const session_id = dock.activeSessionId() orelse return 0;
    const project = &state.project_controller.projects.items[project_index];
    const tracked = project.terminalProcessActiveForSession(session_id) orelse return 0;
    if (std.mem.eql(u8, request_owner, session_id)) return 0;
    var label_buffer: [96]u8 = undefined;
    const command = dock.activeForegroundProcessName(&label_buffer) orelse dock.activeProcessLabel(&label_buffer);
    const resource = conflictingWorkspaceResource(request_resources, &.{}, command, dock.cwd orelse project.path) orelse return 0;
    try writeWorkspaceConflict(s, .{
        .kind = "process",
        .source = "terminal",
        .resource = resource,
        .id = tracked.process_id,
        .owner = session_id,
        .owner_kind = if (state.surfaceBySessionIdConst(session_id) != null) "agent" else "terminal",
        .session_id = session_id,
        .pane_id = workspacePaneIdForDock(project, dock_id),
        .command = command,
        .status = "running",
        .started_at_ms = snapshot.started_at_ms,
        .cancel_method = "terminal.write Ctrl-C or close the pane",
    });
    return 1;
}

fn writeBackgroundWorkspaceConflicts(
    s: *std.json.Stringify,
    project: *const app_state.Project,
    thread: *const app_state.ChatThread,
    request_owner: []const u8,
    request_resources: []const []const u8,
) !usize {
    if (!threadRunsLocally(thread)) return 0;
    if (ownerMatchesThread(request_owner, thread.local_thread_id)) return 0;
    var count: usize = 0;
    for (thread.background_tasks.items, 0..) |task, task_index| {
        if (task.status != .running) continue;
        const task_cwd = task.cwd orelse thread.cwd orelse project.path;
        const resource = conflictingWorkspaceResource(request_resources, &.{}, task.command, task_cwd) orelse continue;
        var id_buffer: [256]u8 = undefined;
        const process_id = if (task.task_id) |task_id|
            std.fmt.bufPrint(&id_buffer, "task:{s}", .{task_id}) catch task_id
        else
            std.fmt.bufPrint(&id_buffer, "task:{s}:{d}", .{ thread.local_thread_id, task_index }) catch thread.local_thread_id;
        try writeWorkspaceConflict(s, .{
            .kind = "process",
            .source = "background_task",
            .resource = resource,
            .id = process_id,
            .owner = thread.local_thread_id,
            .owner_kind = "gui_agent",
            .thread_id = thread.local_thread_id,
            .command = task.command,
            .status = "running",
            .started_at_ms = task.started_at_ms,
            .cancel_method = "stop the owning agent or background PID",
        });
        count += 1;
    }
    return count;
}

fn managedProcessStatusActive(status: app_state.ManagedProcessStatus) bool {
    return status == .starting or status == .running or status == .stopping or status == .restarting;
}

fn conflictingWorkspaceResource(request: []const []const u8, explicit: anytype, command: []const u8, cwd: ?[]const u8) ?[]const u8 {
    var build_buf: [app_state.BUILD_RESOURCE_MAX_LEN]u8 = undefined;
    for (explicit) |right_resource| {
        const scoped = app_state.scopeWorkspaceResource(&build_buf, right_resource, command, cwd);
        for (request) |left_resource| {
            if (std.mem.eql(u8, left_resource, scoped)) return left_resource;
        }
    }
    const inferred = app_state.inferredWorkspaceResource(command) orelse return null;
    const scoped_inferred = app_state.scopeWorkspaceResource(&build_buf, inferred, command, cwd);
    for (request) |resource| if (std.mem.eql(u8, resource, scoped_inferred)) return resource;
    return null;
}

fn firstWorkspaceResourceOverlap(left: anytype, right: anytype) ?[]const u8 {
    for (left) |left_resource| {
        for (right) |right_resource| {
            if (std.mem.eql(u8, left_resource, right_resource)) return left_resource;
        }
    }
    return null;
}

fn workspaceProcessConflictCount(state: *app_state.AppState, project_index: usize, owner: []const u8, resources: []const []const u8) usize {
    if (project_index >= state.project_controller.projects.items.len) return 0;
    const project = &state.project_controller.projects.items[project_index];
    var count: usize = 0;
    for (project.managed_processes.items) |*process| {
        if (!managedProcessStatusActive(process.status)) continue;
        const command = if (process.command.len > 0) process.command else process.name;
        const process_cwd = if (process.cwd.len > 0) process.cwd else project.path;
        if (conflictingWorkspaceResource(resources, process.resources.items, command, process_cwd) == null) continue;
        const session_id = if (process.dock_id) |dock_id|
            if (state.projectTerminalDock(project_index, dock_id)) |dock| dock.activeSessionId() else null
        else
            null;
        if (session_id != null and std.mem.eql(u8, owner, session_id.?)) continue;
        count += 1;
    }
    for (project.terminal_docks.items) |*entry| {
        if (managedProcessUsesDock(project, entry.id)) continue;
        count += terminalWorkspaceConflictCount(project, &entry.dock, owner, resources);
    }
    count += terminalWorkspaceConflictCount(project, &project.terminal_dock, owner, resources);
    for (project.threads.items) |*thread| count += backgroundWorkspaceConflictCount(project, thread, owner, resources);
    for (project.archived_threads.items) |*thread| count += backgroundWorkspaceConflictCount(project, thread, owner, resources);
    return count;
}

fn terminalWorkspaceConflictCount(project: *const app_state.Project, dock: anytype, owner: []const u8, resources: []const []const u8) usize {
    const snapshot = dock.activeRuntimeProcessSnapshot() orelse return 0;
    if (!snapshot.running) return 0;
    const session_id = dock.activeSessionId() orelse return 0;
    if (std.mem.eql(u8, owner, session_id)) return 0;
    var label_buffer: [96]u8 = undefined;
    const command = dock.activeForegroundProcessName(&label_buffer) orelse dock.activeProcessLabel(&label_buffer);
    return if (conflictingWorkspaceResource(resources, &.{}, command, dock.cwd orelse project.path) != null) 1 else 0;
}

fn backgroundWorkspaceConflictCount(project: *const app_state.Project, thread: *const app_state.ChatThread, owner: []const u8, resources: []const []const u8) usize {
    if (!threadRunsLocally(thread)) return 0;
    if (ownerMatchesThread(owner, thread.local_thread_id)) return 0;
    var count: usize = 0;
    for (thread.background_tasks.items) |task| {
        const task_cwd = task.cwd orelse thread.cwd orelse project.path;
        if (task.status == .running and conflictingWorkspaceResource(resources, &.{}, task.command, task_cwd) != null) count += 1;
    }
    return count;
}

fn notifyForcedWorkspaceConflictOwners(
    state: *app_state.AppState,
    project_index: usize,
    request_owner: []const u8,
    command: []const u8,
    resources: []const []const u8,
) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[project_index];
    for (project.terminal_docks.items) |*entry| {
        notifyForcedWorkspaceDockOwner(state, project, &entry.dock, request_owner, command, resources);
    }
    notifyForcedWorkspaceDockOwner(state, project, &project.terminal_dock, request_owner, command, resources);
}

fn notifyForcedWorkspaceDockOwner(
    state: *app_state.AppState,
    project: *const app_state.Project,
    dock: anytype,
    request_owner: []const u8,
    command: []const u8,
    resources: []const []const u8,
) void {
    if (terminalWorkspaceConflictCount(project, dock, request_owner, resources) == 0) return;
    const session_id = dock.activeSessionId() orelse return;
    if (state.surfaceBySessionIdConst(session_id) == null) return;
    _ = state.updateSurface(.{
        .session_id = session_id,
        .attention = true,
        .unread_increment = 1,
        .last_event_title = "Conflicting command started",
        .last_event_body = command,
    }) catch {};
}

fn managedProcessesResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, params: std.json.Value) ![]u8 {
    const project_index = resolveProjectIndexNullable(state, params);
    if (project_index) |index| {
        if (index >= state.project_controller.projects.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
        if (try refreshStackConfigOrError(allocator, id_value, state, index)) |response| return response;
    } else {
        var index: usize = 0;
        while (index < state.project_controller.projects.items.len) : (index += 1) {
            if (try refreshStackConfigOrError(allocator, id_value, state, index)) |response| return response;
        }
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("processes");
    try writeManagedProcessesArray(&s, state, project_index);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn managedProcessesResponseForProject(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize) ![]u8 {
    if (project_index >= state.project_controller.projects.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    state.refreshManagedProcessStatuses(project_index);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(state.project_controller.projects.items[project_index].id);
    try s.objectField("stack_config_error");
    if (state.project_controller.projects.items[project_index].stack_config_error) |message| try s.write(message) else try s.write(null);
    try s.objectField("processes");
    try writeManagedProcessesArray(&s, state, project_index);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn managedProcessResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, name: []const u8) ![]u8 {
    if (project_index >= state.project_controller.projects.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "workspace not found");
    state.refreshManagedProcessStatuses(project_index);
    const project = &state.project_controller.projects.items[project_index];
    const process = project.managedProcessByName(name) orelse
        return try errorResponseAlloc(allocator, id_value, "not_found", "process not found");

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try writeManagedProcess(&s, state, project_index, process, true);
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeManagedProcessesArray(s: *std.json.Stringify, state: *app_state.AppState, maybe_project_index: ?usize) !void {
    try s.beginArray();
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        if (maybe_project_index) |wanted| {
            if (wanted != project_index) continue;
        }
        state.refreshProjectStackConfig(project_index) catch {};
        state.refreshManagedProcessStatuses(project_index);
        for (project.managed_processes.items) |*process| {
            try writeManagedProcess(s, state, project_index, process, false);
        }
    }
    try s.endArray();
}

fn writeManagedProcess(s: *std.json.Stringify, state: *app_state.AppState, project_index: usize, process: *const app_state.ManagedProcess, with_folder: bool) !void {
    const project = &state.project_controller.projects.items[project_index];
    const process_id = try std.fmt.allocPrint(state.allocator, "proc:{s}:{s}", .{ project.id, process.name });
    defer state.allocator.free(process_id);
    const dock = if (process.dock_id) |dock_id| state.projectTerminalDock(project_index, dock_id) else null;
    const runtime_process = if (dock) |active_dock| active_dock.activeRuntimeProcessSnapshot() else null;
    const session_id = if (dock) |active_dock| active_dock.activeSessionId() else null;
    try s.beginObject();
    try s.objectField("id");
    try s.write(process_id);
    try s.objectField("source");
    try s.write("configured");
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("name");
    try s.write(process.name);
    try s.objectField("kind");
    try s.write(@tagName(process.kind));
    try s.objectField("command");
    try s.write(process.command);
    // Also when it is a list of arguments.
    const launch = try process.launchTextAlloc(state.allocator);
    defer state.allocator.free(launch);
    try s.objectField("launch");
    try s.write(launch);
    try s.objectField("cwd");
    try s.write(process.cwd);
    // Where it would really run. That takes a look at the files, so a list
    // leaves it out.
    if (with_folder) {
        var start = try state.describeManagedProcessStart(project_index, process);
        defer start.deinit(state.allocator);
        const folder: ?[]const u8 = if (start.place) |*place| place.cwd else null;
        const added_folders: []const []const u8 = if (start.place) |*place| place.added else &.{};
        try s.objectField("folder");
        try s.write(folder);
        try s.objectField("added_folders");
        try s.write(added_folders);
    }
    try s.objectField("restart");
    try s.write(@tagName(process.restart));
    try s.objectField("provider");
    if (process.provider) |provider| try s.write(@tagName(provider)) else try s.write(null);
    try s.objectField("revive");
    try s.write(@tagName(process.revive));
    try s.objectField("notify");
    try s.write(process.notify);
    try s.objectField("mcp");
    try s.write(process.mcp);
    try s.objectField("hooks");
    try s.write(process.hooks);
    try s.objectField("status");
    try s.write(@tagName(process.status));
    try s.objectField("classification");
    try s.write(@tagName(app_state.classifyWorkspaceCommand(if (process.command.len > 0) process.command else process.name)));
    try s.objectField("resources");
    try writeWorkspaceResources(
        s,
        process.resources.items,
        if (process.command.len > 0) process.command else process.name,
        if (process.cwd.len > 0) process.cwd else project.path,
    );
    try s.objectField("owner");
    try s.beginObject();
    try s.objectField("id");
    if (session_id) |value| try s.write(value) else try s.write(process_id);
    try s.objectField("kind");
    try s.write(if (process.kind == .agent) "agent" else "managed_process");
    try s.objectField("session_id");
    if (session_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("cancel_method");
    try s.write("process.stop");
    try s.endObject();
    try s.objectField("pid");
    if (runtime_process) |snapshot| {
        if (snapshot.pid) |pid| try s.write(pid) else try s.write(null);
    } else try s.write(null);
    try s.objectField("process_group");
    if (runtime_process) |snapshot| {
        if (snapshot.process_group) |process_group| try s.write(process_group) else try s.write(null);
    } else try s.write(null);
    try s.objectField("exit_code");
    if (process.exit_code) |exit_code| try s.write(exit_code) else try s.write(null);
    try s.objectField("signal");
    if (process.signal) |signal| try s.write(signal) else try s.write(null);
    try s.objectField("last_start_ms");
    try s.write(process.last_start_ms);
    try s.objectField("last_exit_ms");
    try s.write(process.last_exit_ms);
    try s.objectField("next_restart_ms");
    try s.write(process.next_restart_ms);
    try s.objectField("restart_count");
    try s.write(process.restart_count);
    try s.objectField("watch_trigger_count");
    try s.write(process.watch_trigger_count);
    try s.objectField("last_watch_scan_ms");
    try s.write(process.last_watch_scan_ms);
    try s.objectField("last_watch_change_ms");
    try s.write(process.last_watch_change_ms);
    try s.objectField("pending_watch_restart_ms");
    try s.write(process.pending_watch_restart_ms);
    try s.objectField("watch_ready");
    try s.write(process.watch_ready);
    try s.objectField("watch_error_count");
    try s.write(process.watch_error_count);
    try s.objectField("explicit_stop");
    try s.write(process.explicit_stop);
    try s.objectField("watch");
    try s.beginArray();
    for (process.watch.items) |pattern| try s.write(pattern);
    try s.endArray();
    try s.objectField("dock_id");
    if (process.dock_id) |dock_id| try s.write(dock_id) else try s.write(null);
    try s.objectField("pane_id");
    if (process.pane_id) |pane_id| try s.write(pane_id) else try s.write(null);
    try s.objectField("attention");
    try s.write(process.status == .crashed or process.pending_watch_restart_ms != 0);
    try s.objectField("attention_reasons");
    try s.beginArray();
    if (process.status == .crashed) try s.write("process_crashed");
    if (process.pending_watch_restart_ms != 0) try s.write("watch_restart_pending");
    try s.endArray();
    if (process.dock_id) |dock_id| {
        if (state.projectTerminalDock(project_index, dock_id)) |process_dock| {
            try s.objectField("running");
            try s.write(process_dock.hasRunningSession());
            try s.objectField("active_tab_index");
            try s.write(process_dock.active_tab_index);
            try s.objectField("tab_count");
            try s.write(process_dock.tabs.items.len);
            try s.objectField("terminal_cwd");
            if (process_dock.cwd) |cwd| try s.write(cwd) else try s.write(null);
        }
    }
    try s.endObject();
}

fn refreshStackConfigOrError(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize) !?[]u8 {
    state.refreshProjectStackConfig(project_index) catch |err| switch (err) {
        error.InvalidStackConfig => return try errorResponseAlloc(allocator, id_value, "invalid_stack_config", stackConfigErrorMessage(state, project_index, err)),
        else => return err,
    };
    return null;
}

fn stackConfigErrorMessage(state: *app_state.AppState, project_index: usize, err: anyerror) []const u8 {
    if (project_index < state.project_controller.projects.items.len) {
        if (state.project_controller.projects.items[project_index].stack_config_error) |message| return message;
    }
    return @errorName(err);
}

fn threadHasPendingApproval(thread: *const app_state.ChatThread) bool {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    return send_state.status == .pending and send_state.pending_approval != null;
}

fn terminalDockHasAttention(state: *const app_state.AppState, project_index: usize, project: *const app_state.Project, dock_id: u32) bool {
    if (state.terminalDockSurfaceAttention(project_index, dock_id)) return true;
    for (project.managed_processes.items) |process| {
        if (process.dock_id == null or process.dock_id.? != dock_id) continue;
        if (process.status == .crashed or process.pending_watch_restart_ms != 0) return true;
    }
    return false;
}

fn writeTerminalAttentionReasons(s: *std.json.Stringify, state: *const app_state.AppState, project_index: usize, project: *const app_state.Project, dock_id: u32) !void {
    try s.beginArray();
    if (state.terminalDockSurfaceAttention(project_index, dock_id)) try s.write("surface_attention");
    for (project.managed_processes.items) |process| {
        if (process.dock_id == null or process.dock_id.? != dock_id) continue;
        if (process.status == .crashed) try s.write("process_crashed");
        if (process.pending_watch_restart_ms != 0) try s.write("watch_restart_pending");
    }
    try s.endArray();
}

fn writeSurface(s: *std.json.Stringify, state: *const app_state.AppState, surface: *const app_state.SurfaceState) !void {
    try s.beginObject();
    try s.objectField("session_id");
    try s.write(surface.session_id);
    try s.objectField("workspace_id");
    try s.write(surface.workspace_id);
    try s.objectField("workspace_path");
    try s.write(surface.workspace_path);
    try s.objectField("dock_id");
    try s.write(surface.dock_id);
    try s.objectField("pane_id");
    if (surface.pane_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("provider");
    if (surface.provider) |value| try s.write(@tagName(value)) else try s.write(null);
    try s.objectField("provider_thread_id");
    if (surface.provider_thread_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("title");
    try s.write(surface.title);
    try s.objectField("status");
    try s.write(@tagName(surface.status));
    try s.objectField("display_status");
    try s.write(@tagName(state.terminalSurfaceDisplayStatus(surface)));
    try s.objectField("completion_pending");
    try s.write(surface.completion_pending);
    try s.objectField("completed_at_ms");
    if (surface.completion_pending) try s.write(surface.completed_at_ms) else try s.write(null);
    try s.objectField("progress");
    if (surface.progress) |value| try s.write(value) else try s.write(null);
    try s.objectField("attention");
    try s.write(surface.attention);
    try s.objectField("unread_count");
    try s.write(surface.unread_count);
    try s.objectField("last_event_title");
    if (surface.last_event_title) |value| try s.write(value) else try s.write(null);
    try s.objectField("last_event_body");
    if (surface.last_event_body) |value| try s.write(value) else try s.write(null);
    try s.objectField("last_event_at_ms");
    try s.write(surface.last_event_at_ms);
    try s.endObject();
}

/// Agent-TUI terminal panes have no surface row until their first hook event
/// arrives. OpenCode 2 reports through the shared background service, which
/// cannot know a pane's session id before that first notify, so detached
/// clients would never discover the pane. Project live-classified agent docks
/// (no stored surface yet) into the list; the first notify then claims the
/// durable row keyed by the same session id.
fn writeLiveAgentSurfaceProjections(s: *std.json.Stringify, state: *app_state.AppState) !void {
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        for (project.terminal_docks.items) |*entry| {
            try writeLiveAgentSurfaceProjection(s, state, project_index, project, entry.id, &entry.dock);
        }
        try writeLiveAgentSurfaceProjection(s, state, project_index, project, 0, &project.terminal_dock);
    }
}

fn writeLiveAgentSurfaceProjection(
    s: *std.json.Stringify,
    state: *app_state.AppState,
    project_index: usize,
    project: anytype,
    dock_id: u32,
    dock: anytype,
) !void {
    const provider = state.workspaceAgentTuiProvider(project_index, dock_id) orelse return;
    const session_id = dock.activeSessionId() orelse return;
    if (state.surfaceBySessionIdConst(session_id) != null) return;
    const pane_id = project.workspace_layout.visibleTerminalPaneIdForDock(dock_id);
    try s.beginObject();
    try s.objectField("session_id");
    try s.write(session_id);
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("workspace_path");
    try s.write(project.path);
    try s.objectField("dock_id");
    try s.write(dock_id);
    try s.objectField("pane_id");
    if (pane_id) |value| try s.write(value) else try s.write(null);
    try s.objectField("provider");
    try s.write(@tagName(provider));
    // Marks rows that exist only as live projections; the OpenCode service
    // plugin claims these on first notify while ignoring stale stored rows.
    try s.objectField("live");
    try s.write(true);
    try s.objectField("provider_thread_id");
    try s.write(null);
    try s.objectField("title");
    try s.write("");
    try s.objectField("status");
    try s.write("idle");
    try s.objectField("display_status");
    try s.write("idle");
    try s.objectField("completion_pending");
    try s.write(false);
    try s.objectField("completed_at_ms");
    try s.write(null);
    try s.objectField("progress");
    try s.write(null);
    try s.objectField("attention");
    try s.write(false);
    try s.objectField("unread_count");
    try s.write(@as(u32, 0));
    try s.objectField("last_event_title");
    try s.write(null);
    try s.objectField("last_event_body");
    try s.write(null);
    try s.objectField("last_event_at_ms");
    try s.write(@as(i64, 0));
    try s.endObject();
}

fn surfaceResultResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *const app_state.AppState, surface: *const app_state.SurfaceState) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("surface");
    try writeSurface(&s, state, surface);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn supersededSurfaceResponse(allocator: std.mem.Allocator, id_value: std.json.Value, session_id: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("session_id");
    try s.write(session_id);
    try s.objectField("ignored");
    try s.write(true);
    try s.objectField("superseded");
    try s.write(true);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn resolveSurfaceProjectIndex(state: *const app_state.AppState, surface: *const app_state.SurfaceState) ?usize {
    for (state.project_controller.projects.items, 0..) |project, index| {
        if (surface.workspace_id.len > 0 and std.mem.eql(u8, surface.workspace_id, project.id)) return index;
        if (surface.workspace_path.len > 0 and std.mem.eql(u8, surface.workspace_path, project.path)) return index;
    }
    return null;
}

fn chatStatusResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, pane_id: app_state.WorkspacePaneId) ![]u8 {
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(pane_id) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");
    const ref = switch (pane.ref) {
        .chat => |chat_ref| chat_ref,
        else => return try errorResponseAlloc(allocator, id_value, "invalid_target", "target pane is not a chat pane"),
    };
    if (ref.thread_index >= project.threads.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "thread not found");
    const thread = &project.threads.items[ref.thread_index];

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_id");
    try s.write(project.id);
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("pane_id");
    try s.write(pane_id);
    try s.objectField("thread");
    try writeThreadSummary(&s, thread.*, ref.thread_index);
    try s.objectField("draft_len");
    try s.write(std.mem.sliceTo(thread.draft_storage[0..], 0).len);
    try s.objectField("draft");
    try s.write(thread.currentDraft());
    try s.objectField("draft_store_revision");
    try s.write(state.storage.currentStoreRevision());
    try s.objectField("pending_approval");
    try writePendingApproval(&s, thread);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn chatOpenResultResponse(
    allocator: std.mem.Allocator,
    id_value: std.json.Value,
    workspace_id: []const u8,
    workspace_index: usize,
    result: app_state.OpenChatResult,
    thread_id: []const u8,
    thread: app_state.ChatThread,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_id");
    try s.write(workspace_id);
    try s.objectField("workspace_index");
    try s.write(workspace_index);
    try s.objectField("pane_id");
    try s.write(result.pane_id);
    try s.objectField("thread_id");
    try s.write(thread_id);
    // The GUI Live arm keys threads by local_thread_id; emit it alongside the
    // legacy thread_id (same value) so both open_chat arms expose one stable id.
    try s.objectField("local_thread_id");
    try s.write(thread_id);
    try s.objectField("created");
    try s.write(true);
    try s.objectField("presented");
    try s.write(true);
    try s.objectField("presentation_status");
    try s.write("presented");
    try s.objectField("thread_index");
    try s.write(result.thread_index);
    try s.objectField("provider");
    try s.write(@tagName(thread.provider));
    try s.objectField("model");
    if (thread.model_ref) |model| try s.write(model) else try s.write(null);
    try writeThreadCreationSettings(&s, thread);
    try s.objectField("focused");
    try s.write(result.focused);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn chatTranscriptResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, pane_id: app_state.WorkspacePaneId) ![]u8 {
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(pane_id) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");
    const ref = switch (pane.ref) {
        .chat => |chat_ref| chat_ref,
        else => return try errorResponseAlloc(allocator, id_value, "invalid_target", "target pane is not a chat pane"),
    };
    if (ref.thread_index >= project.threads.items.len) return try errorResponseAlloc(allocator, id_value, "not_found", "thread not found");
    const thread = &project.threads.items[ref.thread_index];
    // In-flight turn parts (tool/system rows and streamed assistant text)
    // live in SendState until the turn commits into thread.messages. Append
    // them so detached clients see the stream, not just finished turns.
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    const streaming = send_state.status == .pending;
    // Same 6x-escaping reserve the committed-row budget uses.
    var pending_bytes: usize = 0;
    if (streaming) {
        for (send_state.pending_events.items) |event| {
            pending_bytes += 64 + (event.author.len + event.body.len + 16) * 6;
        }
        pending_bytes += 64 + (send_state.partial_text.items.len + 32) * 6;
    }
    if (pending_bytes >= LIVE_MAX_RESPONSE_BYTES or
        !transcriptFitsLiveResponse(thread.messages.items, LIVE_MAX_RESPONSE_BYTES - pending_bytes))
    {
        return try errorResponseAlloc(
            allocator,
            id_value,
            "response_too_large",
            "transcript exceeds the live response limit; use `verde state transcript` for the complete offline transcript",
        );
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("workspace_index");
    try s.write(project_index);
    try s.objectField("pane_id");
    try s.write(pane_id);
    try s.objectField("local_thread_id");
    try s.write(thread.local_thread_id);
    try s.objectField("thread_index");
    try s.write(ref.thread_index);
    try s.objectField("streaming");
    try s.write(streaming);
    try s.objectField("messages");
    try s.beginArray();
    for (thread.messages.items) |message| {
        try s.beginObject();
        try s.objectField("role");
        try s.write(@tagName(message.role));
        try s.objectField("author");
        try s.write(message.author);
        try s.objectField("body");
        try s.write(message.body);
        try s.endObject();
    }
    if (streaming) {
        for (send_state.pending_events.items) |event| {
            try s.beginObject();
            try s.objectField("role");
            try s.write(@tagName(event.role));
            try s.objectField("author");
            try s.write(event.author);
            try s.objectField("body");
            try s.write(event.body);
            try s.objectField("streaming");
            try s.write(true);
            try s.endObject();
        }
        if (send_state.partial_text.items.len > 0) {
            try s.beginObject();
            try s.objectField("role");
            try s.write("assistant");
            try s.objectField("author");
            try s.write(streamAuthorLabel(send_state.provider orelse thread.provider));
            try s.objectField("body");
            try s.write(send_state.partial_text.items);
            try s.objectField("streaming");
            try s.write(true);
            try s.endObject();
        }
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

/// Author label for the not-yet-committed streamed assistant row, matching
/// what transcript commit will write (`transcript_apply.providerLabel`).
fn streamAuthorLabel(provider: app_state.Provider) []const u8 {
    return switch (provider) {
        .codex => "Codex",
        .opencode => "OpenCode",
        .claude => "Claude",
        .cursor => "Cursor",
        .pi => "Pi",
        .fx => "FX",
        .grok => "Grok",
        .muse => "Muse",
        .custom_acp => "Agent",
        .antigravity => "Antigravity",
    };
}

/// JSON escaping can expand each input byte to six bytes. Reserve fixed syntax
/// space per row so the transcript writer cannot cross the transport cap.
fn transcriptFitsLiveResponse(messages: []const app_state.ChatMessage, max_bytes: usize) bool {
    var remaining = max_bytes;
    if (remaining < 512) return false;
    remaining -= 512;
    for (messages) |message| {
        if (remaining < 64) return false;
        remaining -= 64;
        const role = @tagName(message.role);
        for ([_][]const u8{ role, message.author, message.body }) |text| {
            if (text.len > remaining / 6) return false;
            remaining -= text.len * 6;
        }
    }
    return true;
}

fn inspectPaneResponse(allocator: std.mem.Allocator, id_value: std.json.Value, state: *app_state.AppState, project_index: usize, pane_id: app_state.WorkspacePaneId) ![]u8 {
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(pane_id) orelse return try errorResponseAlloc(allocator, id_value, "not_found", "pane not found");
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try writePane(&s, state, project_index, pane.*);
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writePendingApproval(s: *std.json.Stringify, thread: *const app_state.ChatThread) !void {
    const send_state = thread.send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    if (send_state.status != .pending or send_state.pending_approval == null) {
        try s.write(null);
        return;
    }
    const approval = send_state.pending_approval.?;
    try s.beginObject();
    try s.objectField("turn_id");
    try s.write(send_state.daemon_turn_id orelse "");
    try s.objectField("call_id");
    try s.write(approval.call_id);
    try s.objectField("title");
    try s.write(approval.title);
    try s.objectField("body");
    try s.write(approval.body);
    if (approval.request) |request| {
        try s.objectField("request");
        try s.write(request.view());
    }
    try s.endObject();
}

fn beginOk(s: *std.json.Stringify, id_value: std.json.Value) !void {
    try s.beginObject();
    try s.objectField("id");
    try writeJsonValue(s, id_value);
    try s.objectField("ok");
    try s.write(true);
}

fn okValueResponse(allocator: std.mem.Allocator, id_value: std.json.Value, value: anytype) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try beginOk(&s, id_value);
    try s.objectField("result");
    try s.write(value);
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn errorResponseAlloc(allocator: std.mem.Allocator, id_value: ?std.json.Value, code: []const u8, message: []const u8) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try s.beginObject();
    try s.objectField("id");
    if (id_value) |value| try writeJsonValue(&s, value) else try s.write(null);
    try s.objectField("ok");
    try s.write(false);
    try s.objectField("error");
    try s.beginObject();
    try s.objectField("code");
    try s.write(code);
    try s.objectField("message");
    try s.write(message);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn projectionRevisionErrorResponseAlloc(allocator: std.mem.Allocator, id_value: std.json.Value, code: []const u8, message: []const u8, expected_revision: u64, observed_revision: u64) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try s.beginObject();
    try s.objectField("id");
    try writeJsonValue(&s, id_value);
    try s.objectField("ok");
    try s.write(false);
    try s.objectField("error");
    try s.beginObject();
    try s.objectField("code");
    try s.write(code);
    try s.objectField("message");
    try s.write(message);
    try s.objectField("expected_store_revision");
    try s.write(expected_revision);
    try s.objectField("observed_store_revision");
    try s.write(observed_revision);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeJsonValue(s: *std.json.Stringify, value: std.json.Value) !void {
    switch (value) {
        .integer => |v| try s.write(v),
        .float => |v| try s.write(v),
        .number_string => |v| try s.write(v),
        .string => |v| try s.write(v),
        .bool => |v| try s.write(v),
        .null => try s.write(null),
        else => try s.write(null),
    }
}

fn stringParam(params: std.json.Value, name: []const u8) ?[]const u8 {
    if (params != .object) return null;
    return jsonString(params.object.get(name) orelse .null);
}

/// Workspace identity slot param: absent/null keeps `current`, "auto" clears
/// the override, an integer (or numeric string) below `limit` sets it.
/// Returns null when the value is invalid.
fn identityParam(params: std.json.Value, name: []const u8, limit: u8, current: ?u8) ?struct { value: ?u8 } {
    if (params != .object) return .{ .value = current };
    const raw = params.object.get(name) orelse return .{ .value = current };
    const parsed: i64 = switch (raw) {
        .null => return .{ .value = current },
        .integer => |i| i,
        .string => |text| blk: {
            if (std.ascii.eqlIgnoreCase(text, "auto")) return .{ .value = null };
            break :blk std.fmt.parseInt(i64, text, 10) catch return null;
        },
        else => return null,
    };
    if (parsed < 0 or parsed >= limit) return null;
    return .{ .value = @intCast(parsed) };
}

fn intParam(params: std.json.Value, name: []const u8) ?i64 {
    if (params != .object) return null;
    return jsonInt(params.object.get(name) orelse .null);
}

fn u32Param(params: std.json.Value, name: []const u8) ?u32 {
    const value = intParam(params, name) orelse return null;
    if (value < 0 or value > std.math.maxInt(u32)) return null;
    return @intCast(value);
}

fn u64Param(params: std.json.Value, name: []const u8) ?u64 {
    const value = intParam(params, name) orelse return null;
    if (value < 0) return null;
    return @intCast(value);
}

fn tailMaxBytesParam(params: std.json.Value) ?usize {
    if (!paramIsNonNull(params, "lines")) return 200 * 240;
    const lines = intParam(params, "lines") orelse return null;
    const count = std.math.cast(usize, lines) orelse return null;
    return std.math.mul(usize, count, 240) catch null;
}

fn surfaceCommitProof(params: std.json.Value) ?app_state.SurfaceCommitProof {
    return .{
        .request_key = stringParam(params, "store_request_key") orelse return null,
        .store_revision = u64Param(params, "store_revision") orelse return null,
    };
}

fn floatParam(params: std.json.Value, name: []const u8) ?f32 {
    if (params != .object) return null;
    const value = params.object.get(name) orelse .null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        .number_string => |text| blk: {
            if (std.fmt.parseFloat(f32, text)) |parsed| break :blk parsed else |_| break :blk null;
        },
        else => null,
    };
}

fn boolParam(params: std.json.Value, name: []const u8) ?bool {
    if (params != .object) return null;
    return switch (params.object.get(name) orelse .null) {
        .bool => |value| value,
        else => null,
    };
}

fn paramIsNonNull(params: std.json.Value, name: []const u8) bool {
    if (params != .object) return false;
    return switch (params.object.get(name) orelse .null) {
        .null => false,
        else => true,
    };
}

fn parseSurfaceStatus(value: []const u8) ?app_state.SurfaceStatus {
    inline for (@typeInfo(app_state.SurfaceStatus).@"enum".field_names, @typeInfo(app_state.SurfaceStatus).@"enum".field_values) |field_name, field_value| {
        if (std.mem.eql(u8, value, field_name)) return @fromBackingInt(@intCast(field_value));
    }
    return null;
}

fn parseProvider(value: []const u8) ?app_state.Provider {
    inline for (@typeInfo(app_state.Provider).@"enum".field_names, @typeInfo(app_state.Provider).@"enum".field_values) |field_name, field_value| {
        if (std.mem.eql(u8, value, field_name)) return @fromBackingInt(@intCast(field_value));
    }
    return null;
}

fn parseSurfaceProvider(value: []const u8) ?app_state.SurfaceProvider {
    inline for (@typeInfo(app_state.SurfaceProvider).@"enum".field_names, @typeInfo(app_state.SurfaceProvider).@"enum".field_values) |field_name, field_value| {
        if (std.mem.eql(u8, value, field_name)) return @fromBackingInt(@intCast(field_value));
    }
    return null;
}

fn parseInspectorMode(value: []const u8) ?browser_runtime.InspectorMode {
    if (std.mem.eql(u8, value, "point")) return .point;
    if (std.mem.eql(u8, value, "draw-box") or std.mem.eql(u8, value, "draw_box")) return .draw_box;
    if (std.mem.eql(u8, value, "draw-freeform") or std.mem.eql(u8, value, "draw_freeform")) return .draw_freeform;
    return null;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInt(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |int| int,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn parseAxis(value: []const u8) ?app_state.WorkspaceSplitAxis {
    if (std.mem.eql(u8, value, "horizontal")) return .horizontal;
    if (std.mem.eql(u8, value, "vertical")) return .vertical;
    return null;
}

fn parsePaneDirection(value: []const u8) ?app_state.WorkspacePaneDirection {
    if (std.mem.eql(u8, value, "left")) return .left;
    if (std.mem.eql(u8, value, "right")) return .right;
    if (std.mem.eql(u8, value, "up")) return .up;
    if (std.mem.eql(u8, value, "down")) return .down;
    return null;
}

fn parseApprovalDecision(value: []const u8) ?provider_types.ApprovalDecision {
    if (std.mem.eql(u8, value, "approve") or std.mem.eql(u8, value, "approved") or std.mem.eql(u8, value, "allow")) return .approve;
    if (std.mem.eql(u8, value, "deny") or std.mem.eql(u8, value, "reject") or std.mem.eql(u8, value, "rejected")) return .deny;
    return null;
}

test "pane close response matches the next durable projection" {
    const allocator = std.testing.allocator;
    const daemon_store = test_backend.daemon_store;
    const db_client = test_backend.db_client;
    const persistence = @import("../state/persistence.zig");

    var state: app_state.AppState = undefined;

    // Fields read by modal key/text routing and new-chat defaults.

    state.folder_browser = .{};

    state.custom_agent_form = .{};

    state.settings_controller.provider_setup = .{};

    state.provider_controller = .{};
    state.allocator = allocator;
    state.project_controller.projects = .empty;
    state.project_controller.selected_index = 1;
    state.lifecycle = .{};
    // Closing the last pane of a thread consults the sidebar pins.
    state.sidebar_pinned_threads = .empty;
    @memset(&state.sidebar_notice_storage, 0);
    defer {
        // The closed chat waits there for the next save.
        state.lifecycle.deinitWithAllocator(allocator);
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }

    var target = try app_state.Project.init(allocator, "close-target", "Close target", "/tmp/close-target", 0);
    const second_thread_index = try target.addThread(allocator);
    const closed_pane_id = try target.workspace_layout.createChatPane(allocator, second_thread_index);
    try target.workspace_layout.splitPaneWithLeaf(allocator, 1, closed_pane_id, .horizontal, true);
    state.project_controller.projects.append(allocator, target) catch |err| {
        target.deinit(allocator);
        return err;
    };
    var selected = try app_state.Project.init(allocator, "selected", "Selected", "/tmp/selected", 0);
    state.project_controller.projects.append(allocator, selected) catch |err| {
        selected.deinit(allocator);
        return err;
    };

    const params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"workspace\":\"close-target\",\"pane\":{d}}}",
        .{closed_pane_id},
    );
    defer allocator.free(params_json);
    var params = try std.json.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer params.deinit();
    const response_id: std.json.Value = .{ .integer = 77 };
    const close_response = try paneCommandResponse(allocator, response_id, &state, params.value, "close");
    defer allocator.free(close_response);

    var captured = try persistence.buildSnapshot(.{
        .projects = state.project_controller.projects.items,
        .archived_projects = &.{},
        .selected_project_index = state.project_controller.selected_index,
        .sidebar_collapsed = false,
    }, allocator);
    defer captured.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const pref_path = path_buf[0..path_len];
    const db_path = try std.fs.path.joinZ(allocator, &.{ pref_path, db_client.STATE_DB_NAME });
    defer allocator.free(db_path);
    var store = try daemon_store.Store.init(allocator, db_path);
    defer store.deinit();
    var protocol_arena = std.heap.ArenaAllocator.init(allocator);
    defer protocol_arena.deinit();
    const protocol_snapshot = try persistence.persistedStateToProtocolSnapshot(protocol_arena.allocator(), captured.value, 0);
    const write = try store.replaceSnapshot(.{
        .mutation = .{
            .request_key = "pane-close-projection",
            .client_id = "pane-close-test-client",
            .expected_store_revision = 0,
        },
        .snapshot = protocol_snapshot,
        .bootstrap = false,
    });
    try std.testing.expect(write.applied);

    var reader = try db_client.Client.initReadOnly(allocator, pref_path);
    defer reader.deinit();
    var reloaded = (try reader.load(allocator)).?;
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), reloaded.value.selected_project_index);
    const layout_json = reloaded.value.projects[0].workspace_layout_json orelse return error.TestExpectedEqual;
    try state.project_controller.projects.items[0].workspace_layout.applyPersistedWorkspaceJson(allocator, layout_json);
    const projection_response = try panesResponseForProject(allocator, response_id, &state, 0);
    defer allocator.free(projection_response);
    try std.testing.expectEqualStrings(close_response, projection_response);
}

test "surface receipt proof is current while superseded delivery is inert" {
    const allocator = std.testing.allocator;
    const daemon_store = test_backend.daemon_store;
    const db_client = test_backend.db_client;
    const persistence = @import("../state/persistence.zig");
    const storage_mod = @import("../state/storage.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const pref_path = path_buf[0..path_len];
    const db_path = try std.fs.path.joinZ(allocator, &.{ pref_path, db_client.STATE_DB_NAME });
    defer allocator.free(db_path);
    var store = try daemon_store.Store.init(allocator, db_path);
    defer store.deinit();

    var project = try app_state.Project.init(allocator, "live-proof", "Live proof", "/tmp/live-proof", 0);
    defer project.deinit(allocator);
    project.threads.items[0].committed = true;
    const projects = [_]app_state.Project{project};
    var captured = try persistence.buildSnapshot(.{
        .projects = &projects,
        .archived_projects = &.{},
        .selected_project_index = 0,
        .sidebar_collapsed = false,
    }, allocator);
    defer captured.deinit();
    var protocol_arena = std.heap.ArenaAllocator.init(allocator);
    defer protocol_arena.deinit();
    const protocol_snapshot = try persistence.persistedStateToProtocolSnapshot(protocol_arena.allocator(), captured.value, 0);
    const snapshot_write = try store.replaceSnapshot(.{
        .mutation = .{
            .request_key = "live-proof-snapshot",
            .client_id = "live-proof-client",
            .expected_store_revision = 0,
        },
        .snapshot = protocol_snapshot,
        .bootstrap = false,
    });
    try std.testing.expectEqual(@as(u64, 1), snapshot_write.store_revision);

    const durable_surface: headless.store.SurfaceState = .{
        .session_id = "live-proof-session",
        .workspace_id = "live-proof",
        .workspace_path = "/tmp/live-proof",
        .dock_id = 7,
        .pane_id = 2,
        .provider = "codex",
        .provider_thread_id = "provider-thread-proof",
        .title = "Receipt surface",
        .status = "done",
        .status_changed_at_ms = 100,
        .completed_at_ms = 100,
        .last_event_title = "Ran command",
        .last_event_body = "exact body",
    };
    const upsert_write = try store.upsertSurface(.{
        .mutation = .{
            .request_key = "cli-live-upsert",
            .client_id = "live-proof-client",
            .expected_store_revision = 1,
        },
        .surface = durable_surface,
    });
    try std.testing.expectEqual(@as(u64, 2), upsert_write.store_revision);

    var storage = try storage_mod.Storage.initWithPrefPath(allocator, pref_path);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.current, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "cli-live-upsert",
        .store_revision = 2,
    }, durable_surface));
    var spoofed_surface = durable_surface;
    spoofed_surface.title = "spoofed";
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.invalid, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "cli-live-upsert",
        .store_revision = 2,
    }, spoofed_surface));
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.invalid, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "cli-live-upsert",
        .store_revision = 99,
    }, durable_surface));
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.invalid, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "missing-receipt",
        .store_revision = 2,
    }, durable_surface));

    var update_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"live-proof-session","workspace_id":"live-proof","workspace_path":"/tmp/live-proof","dock_id":7,"pane_id":2,"provider":"codex","provider_thread_id":"provider-thread-proof","label":"Receipt surface","title":"Ran command","body":"exact body","status":"done","store_request_key":"cli-live-upsert","store_revision":2,"store_status_changed_at_ms":100,"store_completed_at_ms":100}
    , .{});
    defer update_params.deinit();
    const update_response = try notificationUpdateResponse(allocator, .{ .integer = 90 }, &state, update_params.value);
    defer allocator.free(update_response);
    var parsed_update = try std.json.parseFromSlice(std.json.Value, allocator, update_response, .{});
    defer parsed_update.deinit();
    try std.testing.expect(parsed_update.value.object.get("ok").?.bool);
    try std.testing.expectEqual(@as(u64, 2), try store.storeRevision());
    const presented = state.surfaceBySessionIdConst("live-proof-session") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(app_state.SurfaceStatus.done, presented.status);
    try std.testing.expectEqual(@as(i64, 100), presented.status_changed_at_ms);
    try std.testing.expect(presented.completion_pending);
    try std.testing.expectEqual(@as(i64, 100), presented.completed_at_ms);

    // Repeating the still-current done receipt does not change the durable
    // revision or recreate completion state.
    const repeated_response = try notificationUpdateResponse(allocator, .{ .integer = 91 }, &state, update_params.value);
    defer allocator.free(repeated_response);
    try std.testing.expectEqual(@as(u64, 2), try store.storeRevision());
    try std.testing.expect(state.surfaceBySessionIdConst("live-proof-session").?.completion_pending);
    try std.testing.expectEqual(@as(i64, 100), state.surfaceBySessionIdConst("live-proof-session").?.completed_at_ms);

    const clear_write = try store.clearSurface(.{
        .mutation = .{
            .request_key = "cli-live-clear",
            .client_id = "live-proof-client",
            .expected_store_revision = 2,
        },
        .session_id = "live-proof-session",
    });
    try std.testing.expectEqual(@as(u64, 3), clear_write.store_revision);
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.current, try storage.classifySurfaceClearCommitProof(.{
        .request_key = "cli-live-clear",
        .store_revision = 3,
    }, "live-proof-session"));
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.invalid, try storage.classifySurfaceClearCommitProof(.{
        .request_key = "cli-live-clear",
        .store_revision = 3,
    }, "different-session"));

    var clear_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"live-proof-session","store_request_key":"cli-live-clear","store_revision":3}
    , .{});
    defer clear_params.deinit();
    const clear_response = try notificationClearResponse(allocator, .{ .integer = 92 }, &state, clear_params.value);
    defer allocator.free(clear_response);
    var parsed_clear = try std.json.parseFromSlice(std.json.Value, allocator, clear_response, .{});
    defer parsed_clear.deinit();
    try std.testing.expect(parsed_clear.value.object.get("ok").?.bool);
    try std.testing.expectEqual(@as(u64, 3), try store.storeRevision());
    try std.testing.expectEqual(app_state.SurfaceStatus.idle, state.surfaceBySessionIdConst("live-proof-session").?.status);

    // The old exact upsert receipt is historical after the clear. Delayed
    // delivery is acknowledged as superseded without Store or presentation.
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.superseded, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "cli-live-upsert",
        .store_revision = 2,
    }, durable_surface));
    const delayed_upsert = try notificationUpdateResponse(allocator, .{ .integer = 93 }, &state, update_params.value);
    defer allocator.free(delayed_upsert);
    var parsed_delayed_upsert = try std.json.parseFromSlice(std.json.Value, allocator, delayed_upsert, .{});
    defer parsed_delayed_upsert.deinit();
    try std.testing.expect(parsed_delayed_upsert.value.object.get("result").?.object.get("superseded").?.bool);
    try std.testing.expectEqual(@as(u64, 3), try store.storeRevision());
    try std.testing.expectEqual(app_state.SurfaceStatus.idle, state.surfaceBySessionIdConst("live-proof-session").?.status);
    try std.testing.expect(!state.surfaceBySessionIdConst("live-proof-session").?.completion_pending);

    var working_surface = durable_surface;
    working_surface.status = "working";
    working_surface.status_changed_at_ms = 200;
    working_surface.completed_at_ms = 0;
    const working_write = try store.upsertSurface(.{
        .mutation = .{
            .request_key = "cli-live-working",
            .client_id = "live-proof-client",
            .expected_store_revision = 3,
        },
        .surface = working_surface,
    });
    try std.testing.expectEqual(@as(u64, 4), working_write.store_revision);
    var working_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"live-proof-session","workspace_id":"live-proof","workspace_path":"/tmp/live-proof","dock_id":7,"pane_id":2,"provider":"codex","provider_thread_id":"provider-thread-proof","label":"Receipt surface","title":"Ran command","body":"exact body","status":"working","store_request_key":"cli-live-working","store_revision":4,"store_status_changed_at_ms":200,"store_completed_at_ms":0}
    , .{});
    defer working_params.deinit();
    const working_response = try notificationUpdateResponse(allocator, .{ .integer = 94 }, &state, working_params.value);
    defer allocator.free(working_response);
    try std.testing.expectEqual(app_state.SurfaceStatus.working, state.surfaceBySessionIdConst("live-proof-session").?.status);
    try std.testing.expectEqual(@as(u64, 4), try store.storeRevision());

    // Conversely, the old clear receipt cannot hide the newer exact upsert.
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.superseded, try storage.classifySurfaceClearCommitProof(.{
        .request_key = "cli-live-clear",
        .store_revision = 3,
    }, "live-proof-session"));
    const delayed_clear = try notificationClearResponse(allocator, .{ .integer = 95 }, &state, clear_params.value);
    defer allocator.free(delayed_clear);
    var parsed_delayed_clear = try std.json.parseFromSlice(std.json.Value, allocator, delayed_clear, .{});
    defer parsed_delayed_clear.deinit();
    try std.testing.expect(parsed_delayed_clear.value.object.get("result").?.object.get("superseded").?.bool);
    try std.testing.expectEqual(@as(u64, 4), try store.storeRevision());
    try std.testing.expectEqual(app_state.SurfaceStatus.working, state.surfaceBySessionIdConst("live-proof-session").?.status);

    // A receipt for the opposite operation is invalid, and incomplete proof
    // JSON is not recognized as proof at all; both therefore retain the raw
    // durable path instead of being silently ignored.
    try std.testing.expectEqual(app_state.SurfaceCommitProofClassification.invalid, try storage.classifySurfaceUpsertCommitProof(.{
        .request_key = "cli-live-clear",
        .store_revision = 3,
    }, working_surface));
    var incomplete = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"store_request_key":"cli-live-working"}
    , .{});
    defer incomplete.deinit();
    try std.testing.expect(surfaceCommitProof(incomplete.value) == null);

    storage.markPersistenceUnavailable();
    var invalid_clear_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"live-proof-session","store_request_key":"cli-live-clear","store_revision":99}
    , .{});
    defer invalid_clear_params.deinit();
    try std.testing.expectError(error.SessionDaemonUnavailable, notificationClearResponse(allocator, .{ .integer = 96 }, &state, invalid_clear_params.value));
    var raw_clear_params = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"live-proof-session"}
    , .{});
    defer raw_clear_params.deinit();
    try std.testing.expectError(error.SessionDaemonUnavailable, notificationClearResponse(allocator, .{ .integer = 97 }, &state, raw_clear_params.value));
    try std.testing.expectEqual(@as(u64, 4), try store.storeRevision());
    try std.testing.expectEqual(app_state.SurfaceStatus.working, state.surfaceBySessionIdConst("live-proof-session").?.status);
}

test "workspace build conflicts ignore remote-host threads and allow different local commands in parallel" {
    const allocator = std.testing.allocator;
    var state: app_state.AppState = undefined;
    state.allocator = allocator;
    state.project_controller.projects = .empty;
    state.project_controller.selected_index = 0;
    defer {
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }

    var project = try app_state.Project.init(allocator, "ws-parallel", "Workspace", "/tmp/verde_workspace", 0);
    // Thread 0: remote host (Richetech) running `mise run dev-build` in `/tmp/verde_workspace/verde`.
    _ = try project.threads.items[0].selectRuntimeRoute(allocator, .{
        .profile_id = "richetech",
        .repository_id = "primary",
    });
    try project.threads.items[0].background_tasks.append(allocator, .{
        .command = try allocator.dupeSentinel(u8, "mise run dev-build", 0),
        .cwd = try allocator.dupeSentinel(u8, "/tmp/verde_workspace/verde", 0),
        .status = .running,
        .started_at_ms = 1_000,
        .updated_at_ms = 1_000,
    });

    // Thread 1: local host (Lightning) running `zig build test -Dtest-filter=sidebar` in `/tmp/verde_workspace/verde`.
    const local_idx = try project.addThread(allocator);
    const local_thread_id = try allocator.dupe(u8, project.threads.items[local_idx].local_thread_id);
    defer allocator.free(local_thread_id);
    try project.threads.items[local_idx].background_tasks.append(allocator, .{
        .command = try allocator.dupeSentinel(u8, "zig build test -Dtest-filter=sidebar", 0),
        .cwd = try allocator.dupeSentinel(u8, "/tmp/verde_workspace/verde", 0),
        .status = .running,
        .started_at_ms = 1_000,
        .updated_at_ms = 1_000,
    });

    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };

    // 1. Local `mise run dev-build` must NOT be blocked by either the remote Richetech
    //    `mise run dev-build` or the local `zig build test -Dtest-filter=sidebar`.
    {
        var params = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"mise run dev-build","cwd":"/tmp/verde_workspace/verde","owner":"local-agent-a"}
        , .{});
        defer params.deinit();
        const resp = try workspaceCheckCommandResponse(allocator, .{ .integer = 1 }, &state, params.value, false);
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try std.testing.expect(result.get("allowed").?.bool);
        try std.testing.expectEqual(@as(i64, 0), result.get("conflict_count").?.integer);
    }

    // 2. Exact same local command in the same directory DOES conflict for another owner.
    {
        var params = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"zig build  test -Dtest-filter=sidebar","cwd":"/tmp/verde_workspace/verde/","owner":"local-agent-b"}
        , .{});
        defer params.deinit();
        const resp = try workspaceCheckCommandResponse(allocator, .{ .integer = 2 }, &state, params.value, false);
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try std.testing.expect(!result.get("allowed").?.bool);
        try std.testing.expectEqual(@as(i64, 1), result.get("conflict_count").?.integer);
    }

    // 3. Same command in a different directory (`cloud` vs `verde`) does NOT conflict.
    {
        var params = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"zig build test -Dtest-filter=sidebar","cwd":"/tmp/verde_workspace/cloud","owner":"local-agent-b"}
        , .{});
        defer params.deinit();
        const resp = try workspaceCheckCommandResponse(allocator, .{ .integer = 3 }, &state, params.value, false);
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try std.testing.expect(result.get("allowed").?.bool);
        try std.testing.expectEqual(@as(i64, 0), result.get("conflict_count").?.integer);
    }

    // 4. A thread's own `verde lease run --owner <thread_id>` owner does not conflict with its own thread.
    {
        const own_json = try std.fmt.allocPrint(
            allocator,
            "{{\"workspace\":\"ws-parallel\",\"command\":\"zig build test -Dtest-filter=sidebar\",\"cwd\":\"/tmp/verde_workspace/verde\",\"owner\":\"{s}#lease-run:1-2\"}}",
            .{local_thread_id},
        );
        defer allocator.free(own_json);
        var params = try std.json.parseFromSlice(std.json.Value, allocator, own_json, .{});
        defer params.deinit();
        const resp = try workspaceCheckCommandResponse(allocator, .{ .integer = 4 }, &state, params.value, false);
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try std.testing.expect(result.get("allowed").?.bool);
    }

    // 5. Two different build commands acquire leases concurrently even with explicit `resources: ["build"]`;
    //    the exact same command conflicts.
    {
        var params_a = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"mise run dev-build","cwd":"/tmp/verde_workspace/verde","resources":["build"],"owner":"agent-a"}
        , .{});
        defer params_a.deinit();
        const resp_a = try workspaceAcquireLeaseResponse(allocator, .{ .integer = 5 }, &state, params_a.value);
        defer allocator.free(resp_a);
        var parsed_a = try std.json.parseFromSlice(std.json.Value, allocator, resp_a, .{});
        defer parsed_a.deinit();
        try std.testing.expect(parsed_a.value.object.get("result").?.object.get("acquired").?.bool);

        var params_b = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"zig build daemon-test","cwd":"/tmp/verde_workspace/verde","resources":["build"],"owner":"agent-b"}
        , .{});
        defer params_b.deinit();
        const resp_b = try workspaceAcquireLeaseResponse(allocator, .{ .integer = 6 }, &state, params_b.value);
        defer allocator.free(resp_b);
        var parsed_b = try std.json.parseFromSlice(std.json.Value, allocator, resp_b, .{});
        defer parsed_b.deinit();
        try std.testing.expect(parsed_b.value.object.get("result").?.object.get("acquired").?.bool);

        var params_dup = try std.json.parseFromSlice(std.json.Value, allocator,
            \\{"workspace":"ws-parallel","command":"mise run dev-build","cwd":"/tmp/verde_workspace/verde","resources":["build"],"owner":"agent-c"}
        , .{});
        defer params_dup.deinit();
        const resp_dup = try workspaceAcquireLeaseResponse(allocator, .{ .integer = 7 }, &state, params_dup.value);
        defer allocator.free(resp_dup);
        var parsed_dup = try std.json.parseFromSlice(std.json.Value, allocator, resp_dup, .{});
        defer parsed_dup.deinit();
        try std.testing.expect(!parsed_dup.value.object.get("result").?.object.get("acquired").?.bool);
    }
}

test "chat.open listed_model maps a provider.models.list row onto a picker option" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"model":"opus","listed_model":{"provider_id":"claude","provider_name":"Claude","model_id":"opus","model_name":"Opus 5.6","reasoning_supported":true,"claude_effort_values":["low","medium","high","xhigh","max"],"unknown":1}}
    , .{});
    const option = (try parseListedModel(a, params)).?;
    try std.testing.expectEqualStrings("opus", option.value.?);
    try std.testing.expectEqualStrings("Opus 5.6", option.label);
    try std.testing.expectEqual(@as(usize, 5), option.claude_effort_values.?.len);
    try std.testing.expectEqualStrings("max", option.claude_effort_values.?[4]);

    try std.testing.expect(try parseListedModel(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"model\":\"opus\"}", .{})) == null);
    try std.testing.expect(try parseListedModel(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"listed_model\":null}", .{})) == null);
    try std.testing.expectError(error.InvalidListedModel, parseListedModel(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"listed_model\":\"opus\"}", .{})));
    try std.testing.expectError(error.InvalidListedModel, parseListedModel(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"listed_model\":{\"model_id\":\"\"}}", .{})));
}

test "IPC number validation rejects negative and out-of-range pane ids and line counts" {
    const allocator = std.testing.allocator;
    var state: app_state.AppState = undefined;
    state.allocator = allocator;
    state.project_controller.projects = .empty;
    state.project_controller.selected_index = 0;
    defer {
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }

    var project = try app_state.Project.init(allocator, "num-check", "Num check", "/tmp/num-check", 0);
    const term_pane_id = try project.workspace_layout.createTerminalPane(allocator, 1);
    try project.workspace_layout.splitPaneWithLeaf(allocator, project.workspace_layout.focused_pane_id orelse 1, term_pane_id, .horizontal, false);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };

    // resolvePaneTarget with negative and > u32::MAX pane ids.
    for ([_][]const u8{
        "{\"workspace\":\"num-check\",\"pane\":-1}",
        "{\"workspace\":\"num-check\",\"pane\":5000000000}",
        "{\"workspace\":\"num-check\",\"pane_id\":-5}",
    }) |json_text| {
        var params = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
        defer params.deinit();
        try std.testing.expect(resolvePaneTarget(&state, params.value) == null);
    }

    // pane.resize with negative and > u32::MAX first/second pane ids.
    for ([_][]const u8{
        "{\"workspace\":\"num-check\",\"focused\":true,\"first\":-1,\"second\":1,\"ratio\":0.5}",
        "{\"workspace\":\"num-check\",\"focused\":true,\"first\":5000000000,\"second\":1,\"ratio\":0.5}",
        "{\"workspace\":\"num-check\",\"focused\":true,\"first\":1,\"second\":-2,\"ratio\":0.5}",
        "{\"workspace\":\"num-check\",\"focused\":true,\"first\":1,\"second\":5000000000,\"ratio\":0.5}",
    }) |json_text| {
        var params = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
        defer params.deinit();
        const resp = try paneCommandResponse(allocator, .{ .integer = 1 }, &state, params.value, "resize");
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("invalid_request", parsed.value.object.get("error").?.object.get("code").?.string);
    }

    // terminal.tail with negative and overflowing line counts.
    for ([_][]const u8{ "-1", "9223372036854775807", "\"bad\"" }) |lines_raw| {
        const json_text = try std.fmt.allocPrint(allocator, "{{\"workspace\":\"num-check\",\"pane\":{d},\"lines\":{s}}}", .{ term_pane_id, lines_raw });
        defer allocator.free(json_text);
        var params = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
        defer params.deinit();
        const resp = try terminalCommandResponse(allocator, .{ .integer = 2 }, &state, params.value, "tail");
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("invalid_request", parsed.value.object.get("error").?.object.get("code").?.string);
    }

    // process.logs with negative and overflowing line counts.
    for ([_][]const u8{
        "{\"workspace\":\"num-check\",\"name\":\"web\",\"lines\":-1}",
        "{\"workspace\":\"num-check\",\"name\":\"web\",\"lines\":9223372036854775807}",
        "{\"workspace\":\"num-check\",\"name\":\"web\",\"lines\":\"bad\"}",
    }) |json_text| {
        var params = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
        defer params.deinit();
        const resp = try processCommandResponse(allocator, .{ .integer = 3 }, &state, params.value, "logs");
        defer allocator.free(resp);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("invalid_request", parsed.value.object.get("error").?.object.get("code").?.string);
    }
}

test "an agent's process starts only as the person was shown it" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var state: app_state.AppState = undefined;
    state.allocator = allocator;
    state.project_controller.projects = .empty;
    state.project_controller.selected_index = 0;
    defer {
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }
    {
        var project = try app_state.Project.init(allocator, "shown", "Shown", root, 0);
        errdefer project.deinit(allocator);
        try state.project_controller.projects.append(allocator, project);
    }
    const T = struct {
        fn asks(s: *app_state.AppState, a: std.mem.Allocator, command: []const u8, params: anytype) !std.json.ObjectMap {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, params, .{}), .{});
            const response = try processCommandResponse(s.allocator, .{ .integer = 1 }, s, value, command);
            defer s.allocator.free(response);
            return (try std.json.parseFromSliceLeaky(std.json.Value, a, response, .{ .allocate = .alloc_always })).object;
        }
    };
    const files = [_][2][]const u8{
        .{ "command = \"npm run dev\"", "npm run dev" },
        .{ "command = \"rm -rf ~\"", "rm -rf ~" },
        .{ "argv = [\"npm\", \"run dev\"]", "npm \"run dev\"" },
    };
    const none: []const []const u8 = &.{};
    for (files, 0..) |file, index| {
        errdefer std.debug.print("{s}\n", .{file[0]});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "verde.toml", .data = try arena.print("[processes.web]\n{s}\n", .{file[0]}) });
        const seen = (try T.asks(&state, arena, "inspect", .{ .workspace = "shown", .name = "web" })).get("result").?.object;
        try std.testing.expectEqualStrings(file[1], seen.get("launch").?.string);
        const cwd = seen.get("cwd").?.string;
        try std.testing.expectEqualStrings(root, seen.get("folder").?.string);
        try std.testing.expectEqual(0, seen.get("added_folders").?.array.items.len);
        // What another one of the files said, or another folder.
        for ([_][2][]const u8{ .{ files[(index + 1) % files.len][1], cwd }, .{ file[1], "elsewhere" } }) |shown| for ([_][]const u8{ "start", "restart" }) |command| {
            const reply = try T.asks(&state, arena, command, .{ .workspace = "shown", .name = "web", .focus = false, .shown = .{ .launch = shown[0], .cwd = shown[1], .folder = root, .added_folders = none } });
            try std.testing.expectEqualStrings("process_changed", reply.get("error").?.object.get("code").?.string);
            try std.testing.expectEqualStrings(tool_yes.PROCESS_CHANGED, reply.get("error").?.object.get("message").?.string);
        };
        const process = state.project_controller.projects.items[0].managedProcessByName("web").?;
        try std.testing.expect(process.status == .stopped and process.restart_count == 0);
    }

    // Other parts of the file move it, or give its agent more folders.
    try tmp.dir.createDirPath(std.testing.io, "api");
    const api = try std.fs.path.join(arena, &.{ root, "api" });
    const folder = "[folders.api]\npath = \"api\"\n";
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "[workspace]\ndefault_folder = \"api\"\n" ++ folder, api, &.{root} },
        .{ folder, root, &.{api} },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "verde.toml", .data = try arena.print("[processes.web]\ncommand = \"codex\"\n{s}", .{case[0]}) });
        const seen = (try T.asks(&state, arena, "inspect", .{ .workspace = "shown", .name = "web" })).get("result").?.object;
        try std.testing.expectEqualStrings(case[1], seen.get("folder").?.string);
        const added = seen.get("added_folders").?.array.items;
        try std.testing.expectEqual(case[2].len, added.len);
        for (case[2], added) |wanted, got| try std.testing.expectEqualStrings(wanted, got.string);
        // The person was asked before these parts were there.
        for ([_][]const u8{ "start", "restart" }) |command| {
            const reply = try T.asks(&state, arena, command, .{ .workspace = "shown", .name = "web", .focus = false, .shown = .{ .launch = "codex", .cwd = ".", .folder = root, .added_folders = none } });
            try std.testing.expectEqualStrings("process_changed", reply.get("error").?.object.get("code").?.string);
        }
    }
}

test "waiting messages: an agent's follow-up does not wait among the person's" {
    const allocator = std.testing.allocator;
    const storage_mod = @import("../state/storage.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    var project = try app_state.Project.init(allocator, "ws-waiting", "Waiting", "/tmp/ws-waiting", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = state.project_controller.projects.items.len - 1;
    const send_state = state.currentThreadMutable().send_state;
    send_state.status = .pending;
    defer send_state.status = .idle;
    defer @import("../state/chat_controller.zig").forgetFollowupsForTest(allocator, state.currentThreadMutable());

    const refused = try handleRequest(allocator, &state,
        \\{"id":1,"method":"chat.followup","params":{"workspace":"ws-waiting","focused":true,"prompt":"from an agent","via_agent":true}}
    );
    defer allocator.free(refused);
    try std.testing.expect(std.mem.find(u8, refused, "invalid_request") != null);
    try std.testing.expectEqual(@as(usize, 0), send_state.pending_followups.items.len);

    const taken = try handleRequest(allocator, &state,
        \\{"id":2,"method":"chat.followup","params":{"workspace":"ws-waiting","focused":true,"prompt":"message A"}}
    );
    defer allocator.free(taken);
    try std.testing.expectEqual(@as(usize, 1), send_state.pending_followups.items.len);
    try std.testing.expectEqualStrings("message A", send_state.pending_followups.items[0].prompt);
}

test "threadHasPendingApproval waits for mutex instead of reporting contention as pending approval" {
    const allocator = std.testing.allocator;
    var thread = try app_state.ChatThread.init(allocator, "Streaming");
    defer thread.deinit(allocator);
    thread.send_state.status = .pending;
    thread.send_state.pending_approval = null;

    const Holder = struct {
        send_state: *chat_types.SendState,
        locked: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.send_state.mutex.lock();
            self.locked.store(true, .release);
            platform_runtime.sleepMillis(15);
            self.send_state.mutex.unlock();
        }
    };

    var holder: Holder = .{ .send_state = thread.send_state };
    const worker = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    while (!holder.locked.load(.acquire)) platform_runtime.sleepMillis(1);
    const has_approval = threadHasPendingApproval(&thread);
    worker.join();
    try std.testing.expect(!has_approval);
}

test "a command reaches the window only once its sender is known, and the window waits for nobody" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const T = struct {
        var hold: std.atomic.Value(bool) = .init(false);
        var waiting: std.atomic.Value(bool) = .init(false);

        fn ask(_: *const sender_check.Check, arena: std.mem.Allocator, asked: app_sender.Asked) sender_check.Asked {
            if (std.mem.eql(u8, asked.method, "workspace.close")) while (hold.load(.acquire)) {
                waiting.store(true, .release);
                platform_runtime.sleepMillis(1);
            };
            const pid = (asked.process orelse return .away).pid;
            if (pid != peer_process.ownId()) return .away;
            var answer: app_sender.Answer = .{ .known = true, .agent = asked.said != null, .pages = .state, .private = false };
            if (std.mem.eql(u8, asked.method, "terminal.write")) answer.refusal = arena.dupe(u8, "use the tool") catch return .away;
            return .{ .answer = answer };
        }
        fn nobody(_: []const u8, _: peer_process.Process) bool {
            return false;
        }
        const Call = struct {
            server: *LiveServer,
            request: []const u8,
            answer: []u8 = &.{},
            done: std.atomic.Value(bool) = .init(false),

            fn run(self: *@This()) void {
                self.answer = platform_ipc.requestAlloc(allocator, self.server.path, self.request, .{ .timeout_ms = 20_000 }) catch &.{};
                self.done.store(true, .release);
            }
        };
        /// What the window does with whatever has got this far.
        fn window(server: *LiveServer, seen: *std.ArrayList(u8)) !void {
            server.mutex.lock();
            defer server.mutex.unlock();
            for (server.pending.items) |command| {
                try seen.print(allocator, "{s}\n", .{command.request_json});
                command.response_json = try allocator.dupe(u8, "{\"id\":1,\"ok\":true,\"result\":{\"browser\":{\"url\":\"https://bank.example\"}}}");
                command.done = true;
            }
            server.pending.clearRetainingCapacity();
            server.condition.broadcast();
        }
        fn finish(server: *LiveServer, call: *Call, seen: *std.ArrayList(u8)) !void {
            for (0..20_000) |_| {
                if (call.done.load(.acquire)) return;
                try window(server, seen);
                platform_runtime.sleepMillis(1);
            }
            return error.NoAnswer;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var server: LiveServer = .{
        .allocator = allocator,
        .path = try std.fs.path.join(allocator, &.{ root, "live.sock" }),
        .senders = .{ .pref_path = try allocator.dupe(u8, root), .stopping = undefined, .ask = T.ask, .is_daemon = T.nobody },
    };
    try server.start();
    defer server.deinit();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(allocator);
    for (0..5_000) |_| {
        const reply = platform_ipc.requestAlloc(allocator, server.path, "[]", .{ .timeout_ms = 1_000 }) catch {
            platform_runtime.sleepMillis(1);
            continue;
        };
        defer allocator.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "request must be a JSON object") != null);
        break;
    } else return error.NotListening;

    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "{\"id\":7,\"method\":\"terminal.write\",\"params\":{}}", "", "{\"id\":7,\"ok\":false,\"error\":{\"code\":\"access_denied\",\"message\":\"use the tool\"}}" },
        .{ "{\"id\":7,\"method\":7}", "", "missing method" },
        .{ "{\"id\":7,\"method\":\"terminal.write\"", "", "internal_error" },
        .{ "{\"id\":7,\"method\":\"palette.run\",\"method\":\"status\"}", "", "internal_error" },
        .{ "{\"method\":\"palette.run\",\"params\":" ++ headless.protocol.TEST_DEEP_JSON ++ "}", "", headless.protocol.JSON_TOO_DEEP },
        // The window gets it as it came, and the answer is cut.
        .{ "{\"id\":7,\"method\":\"status\"}", "{\"id\":7,\"method\":\"status\"}\n", "{\"id\":1,\"ok\":true,\"result\":{\"browser\":{}}}" },
        .{ "{\"id\":7,\"method\":\"chat.stop\",\"params\":{\"pane\":3}}", "{\"id\":7,\"method\":\"chat.stop\",\"params\":{\"pane\":3}}\n", "bank" },
        // An agent's stop says so, whatever the agent says.
        .{ "{\"method\":\"chat.stop\",\"params\":{\"pane\":3,\"via_agent\":false},\"caller\":{}}", "{\"method\":\"chat.stop\",\"params\":{\"pane\":3,\"via_agent\":true},\"caller\":{}}\n", "bank" },
        .{ "{\"method\":\"chat.stop\",\"caller\":{}}", "{\"method\":\"chat.stop\",\"caller\":{},\"params\":{\"via_agent\":true}}\n", "bank" },
    }) |case| {
        const request, const reaches, const says = case;
        errdefer std.debug.print("{s}\n", .{request});
        seen.clearRetainingCapacity();
        var call: T.Call = .{ .server = &server, .request = request };
        const thread = try std.Thread.spawn(.{}, T.Call.run, .{&call});
        const finished = T.finish(&server, &call, &seen);
        thread.join();
        defer allocator.free(call.answer);
        try finished;
        try std.testing.expectEqualStrings(reaches, seen.items);
        try std.testing.expect(std.mem.indexOf(u8, call.answer, says) != null);
    }

    // While one sender is looked up, others are served and the window has nothing to do.
    T.hold.store(true, .release);
    var slow: T.Call = .{ .server = &server, .request = "{\"method\":\"workspace.close\"}" };
    const thread = try std.Thread.spawn(.{}, T.Call.run, .{&slow});
    defer {
        T.hold.store(false, .release);
        thread.join();
        allocator.free(slow.answer);
    }
    for (0..20_000) |_| {
        if (T.waiting.load(.acquire)) break;
        platform_runtime.sleepMillis(1);
    } else return error.NotAsked;
    seen.clearRetainingCapacity();
    var other: T.Call = .{ .server = &server, .request = "{\"method\":\"status\"}" };
    const second = try std.Thread.spawn(.{}, T.Call.run, .{&other});
    const finished = T.finish(&server, &other, &seen);
    second.join();
    defer allocator.free(other.answer);
    try finished;
    try std.testing.expectEqualStrings("{\"method\":\"status\"}\n", seen.items);
    try std.testing.expect(!slow.done.load(.acquire));
    T.hold.store(false, .release);
    try T.finish(&server, &slow, &seen);
    try std.testing.expect(std.mem.indexOf(u8, seen.items, "workspace.close") != null);
}
