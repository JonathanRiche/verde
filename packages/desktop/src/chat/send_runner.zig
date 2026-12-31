//! UI-independent provider send runner used by daemon-owned chat turns.

const std = @import("std");
const workspace_folders = @import("../workspace/folders.zig");
const harness = @import("../providers/harness.zig");
const image_type = @import("image_type.zig");
const headless = @import("headless");

const log = std.log.scoped(.chat_send_runner);

pub const FastMode = enum { off, on };
pub const AccessMode = enum { supervised, full_access };

pub const Request = struct {
    mid_task_reply: bool = false,
    provider: harness.Provider,
    harness_kind: harness.HarnessKind,
    project_path: []const u8,
    /// Per-thread working-directory override; null follows `project_path`.
    cwd: ?[]const u8 = null,
    prompt: []const u8,
    image_paths: []const []const u8 = &.{},
    provider_thread_id: ?[]const u8 = null,
    /// See `SendPromptRequest.user_message_uuid`.
    user_message_uuid: ?[]const u8 = null,
    thread_title: []const u8 = "",
    model_ref: ?[]const u8 = null,
    reasoning_effort: ?harness.ReasoningEffort = null,
    opencode_reasoning_variant: ?[]const u8 = null,
    cursor_model_params_json: ?[]const u8 = null,
    fast_mode: FastMode = .off,
    access_mode: AccessMode = .full_access,
    /// See `SendPromptRequest.spares_full_access`.
    spares_full_access: bool = false,
};

pub const Result = struct {
    provider_thread_id: []const u8,
    reply_text: []const u8,
};

pub const Sink = struct {
    context: ?*anyopaque = null,
    on_thread_id: ?*const fn (?*anyopaque, []const u8) void = null,
    on_thread_title: ?*const fn (?*anyopaque, []const u8) void = null,
    on_turn_id: ?*const fn (?*anyopaque, []const u8) void = null,
    on_stream_delta: ?*const fn (?*anyopaque, []const u8) void = null,
    on_stream_event: ?*const fn (?*anyopaque, harness.StreamEvent) void = null,
    on_answer_ready: ?*const fn (?*anyopaque, []const u8) void = null,
    on_input_tokens: ?*const fn (?*anyopaque, i64) void = null,
    on_usage: ?*const fn (?*anyopaque, harness.types.TurnUsage) void = null,
    on_failure: ?*const fn (?*anyopaque, []const u8) void = null,
    on_should_stop: ?*const fn (?*anyopaque) bool = null,
    on_user_stop: ?*const fn (?*anyopaque) bool = null,
    on_approval_request: ?*const fn (?*anyopaque, harness.ApprovalRequest) harness.ApprovalDecision = null,
    chat_access: ?*const fn (?*anyopaque) harness.types.ChatAccess = null,
};

pub fn run(allocator: std.mem.Allocator, request: Request, sink: Sink) !Result {
    if (request.harness_kind != .local_cli) return error.UnsupportedHarnessMode;

    var workspace = try workspace_folders.resolve(allocator, request.project_path);
    defer workspace.deinit();
    if (workspace.configured) try workspace_folders.sync(allocator, request.project_path);
    const requested_cwd = request.cwd orelse request.project_path;
    const request_cwd = if (std.mem.eql(u8, requested_cwd, request.project_path)) workspace.cwd else requested_cwd;
    const use_system_prompt_append = request.provider == .antigravity or request.provider == .fx;
    const contextual_prompt = if (workspace.configured and !use_system_prompt_append)
        try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ request.prompt, workspace.context })
    else
        null;
    defer if (contextual_prompt) |value| allocator.free(value);
    try refuseGitsOwn(request.access_mode, request_cwd, workspace.roots);
    // Muse's supervised sandbox only supports one writable root. Preserve its
    // access policy instead of silently disabling the sandbox for extra folders.
    if (request.provider == .muse and request.access_mode == .supervised and workspace.roots.len > 1) {
        if (sink.on_failure) |on_failure| on_failure(sink.context, "Muse in Supervised mode supports only one writable folder. Choose another provider for this multi-folder workspace.");
        return error.ProviderDoesNotSupportAdditionalWorkspaceRoots;
    }

    const provider_config = switch (request.provider) {
        .opencode => harness.ProviderConfig{ .opencode = .{
            .allocator = allocator,
            .working_directory = request_cwd,
            .launch_if_missing = true,
        } },
        .codex => harness.ProviderConfig{ .codex = .{
            .cwd = request_cwd,
            .launch_on_connect = true,
        } },
        .claude => harness.ProviderConfig{ .claude = .{ .cwd = request_cwd } },
        .cursor => harness.ProviderConfig{ .cursor = .{ .cwd = request_cwd, .model = request.model_ref } },
        .pi => harness.ProviderConfig{ .pi = .{ .cwd = request_cwd } },
        .fx => harness.ProviderConfig{ .fx = .{ .cwd = request_cwd, .model = request.model_ref } },
        .grok => harness.ProviderConfig{ .grok = .{ .cwd = request_cwd, .model = request.model_ref } },
        .antigravity => harness.ProviderConfig{ .antigravity = .{ .cwd = request_cwd, .model = request.model_ref } },
        .muse => harness.ProviderConfig{ .muse = .{ .cwd = request_cwd, .model = request.model_ref } },
        .custom_acp => harness.ProviderConfig{ .custom_acp = .{ .cwd = request_cwd, .model = request.model_ref } },
    };

    log.info("send starting provider={s} cwd={s} model_len={d} thread_id_len={d} prompt_len={d}", .{
        @tagName(request.provider),
        request_cwd,
        if (request.model_ref) |model| model.len else 0,
        if (request.provider_thread_id) |thread_id| thread_id.len else 0,
        request.prompt.len,
    });

    var client = try harness.connect(allocator, provider_config);
    defer client.deinit();

    // Stored chat images may lack an extension; provider CLIs type images by
    // name, so each one gets a path whose extension matches its bytes.
    const provider_image_paths = try allocator.alloc([]u8, request.image_paths.len);
    var provider_image_count: usize = 0;
    defer {
        for (provider_image_paths[0..provider_image_count]) |path| allocator.free(path);
        allocator.free(provider_image_paths);
    }
    {
        var threaded = std.Io.Threaded.init_single_threaded;
        for (request.image_paths) |path| {
            provider_image_paths[provider_image_count] = try image_type.providerPathAlloc(allocator, threaded.io(), path);
            provider_image_count += 1;
        }
    }
    const image_attachments = try allocator.alloc(harness.types.ImageAttachment, request.image_paths.len);
    defer allocator.free(image_attachments);
    for (provider_image_paths, 0..) |path, index| image_attachments[index] = .{ .path = path };

    const derived_cursor_params = try cursorParamsAlloc(allocator, request);
    defer if (derived_cursor_params) |json| allocator.free(json);

    const send_result = try client.sendPrompt(allocator, .{
        .thread_id = request.provider_thread_id,
        .thread_title = request.thread_title,
        .prompt = contextual_prompt orelse request.prompt,
        .system_prompt_append = if (workspace.configured and use_system_prompt_append) workspace.context else null,
        .user_message_uuid = request.user_message_uuid,
        .mid_task_reply = request.mid_task_reply,
        .workspace_roots = if (workspace.folders.len > 0) workspace.roots else &.{},
        .image = if (provider_image_paths.len > 0) .{ .path = provider_image_paths[0] } else null,
        .images = image_attachments,
        .cwd = request_cwd,
        .model = request.model_ref,
        .opencode_variant = if (request.provider == .opencode) request.opencode_reasoning_variant else null,
        .cursor_model_params_json = if (request.provider == .cursor) request.cursor_model_params_json orelse derived_cursor_params else null,
        .reasoning_effort = if (request.provider == .opencode and request.opencode_reasoning_variant != null) null else request.reasoning_effort,
        .service_tier = serviceTierForMode(request.provider, request.fast_mode),
        .approval_policy = approvalPolicyForMode(request.access_mode),
        .sandbox_mode = sandboxModeForMode(request.provider, request.access_mode),
        .stream_context = sink.context,
        .on_thread_id = sink.on_thread_id,
        .on_thread_title = sink.on_thread_title,
        .on_turn_id = sink.on_turn_id,
        .on_stream_delta = sink.on_stream_delta,
        .on_stream_event = sink.on_stream_event,
        .on_answer_ready = sink.on_answer_ready,
        .on_input_tokens = sink.on_input_tokens,
        .on_usage = sink.on_usage,
        .on_failure = sink.on_failure,
        .on_should_stop = sink.on_should_stop,
        .on_user_stop = sink.on_user_stop,
        .on_approval_request = sink.on_approval_request,
        .chat_access = sink.chat_access,
        .spares_full_access = request.spares_full_access,
    });

    return .{ .provider_thread_id = send_result.thread_id, .reply_text = send_result.reply_text };
}

fn refuseGitsOwn(access_mode: AccessMode, cwd: []const u8, roots: []const []const u8) error{WorksInGitFolder}!void {
    if (access_mode == .full_access) return;
    if (isGitsOwn(cwd)) return error.WorksInGitFolder;
    for (roots) |folder| if (isGitsOwn(folder)) return error.WorksInGitFolder;
}

/// Whether git keeps its own data in `folder`. An agent that may write there
/// without asking could have git start any program later, outside its limits.
pub fn isGitsOwn(folder: []const u8) bool {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = buffer[0 .. std.Io.Dir.cwd().realPathFile(io, folder, &buffer) catch return false];
    return headless.git_files.belongsToGit(io, real);
}

/// Dynamic model catalog for daemon clients (web/CLI). Connects without
/// launching provider servers, so it only reports models while the provider
/// is reachable (OpenCode server running, cursor-agent/claude CLI installed);
/// callers keep their static fallback tables otherwise.
pub fn listModels(
    allocator: std.mem.Allocator,
    provider: harness.Provider,
    project_path: []const u8,
) ![]harness.ModelInfo {
    const provider_config = switch (provider) {
        .opencode => harness.ProviderConfig{ .opencode = .{
            .allocator = allocator,
            .working_directory = project_path,
            .launch_if_missing = false,
        } },
        .codex => harness.ProviderConfig{ .codex = .{
            .cwd = if (project_path.len == 0) null else project_path,
            .launch_on_connect = true,
        } },
        .claude => harness.ProviderConfig{ .claude = .{ .cwd = project_path } },
        .cursor => harness.ProviderConfig{ .cursor = .{ .cwd = project_path } },
        .pi => harness.ProviderConfig{ .pi = .{ .cwd = project_path } },
        .fx => harness.ProviderConfig{ .fx = .{ .cwd = project_path } },
        .grok => harness.ProviderConfig{ .grok = .{ .cwd = project_path } },
        .antigravity => harness.ProviderConfig{ .antigravity = .{ .cwd = project_path } },
        .muse => harness.ProviderConfig{ .muse = .{ .cwd = project_path } },
        .custom_acp => harness.ProviderConfig{ .custom_acp = .{ .cwd = project_path } },
    };
    var client = try harness.connect(allocator, provider_config);
    defer client.deinit();
    return client.listModels(allocator);
}

/// Construct a provider client for daemon-owned metadata and command RPCs.
/// Callers select whether operations such as imports/slash commands may start
/// a missing provider server; readiness probes always pass false.
pub fn connectProvider(
    allocator: std.mem.Allocator,
    provider: harness.Provider,
    project_path: []const u8,
    launch_if_missing: bool,
) !harness.ProviderClient {
    // No open workspace sends "". A child cannot spawn in an empty directory,
    // so inherit the daemon's cwd instead of failing every readiness probe.
    const cwd: ?[]const u8 = if (project_path.len == 0) null else project_path;
    const provider_config: harness.ProviderConfig = switch (provider) {
        .opencode => .{ .opencode = .{
            .allocator = allocator,
            .working_directory = cwd,
            .launch_if_missing = launch_if_missing,
        } },
        .codex => .{ .codex = .{
            .cwd = cwd,
            .launch_on_connect = launch_if_missing,
        } },
        .claude => .{ .claude = .{ .cwd = cwd } },
        .cursor => .{ .cursor = .{ .cwd = cwd } },
        .pi => .{ .pi = .{ .cwd = cwd } },
        .fx => .{ .fx = .{ .cwd = cwd } },
        .grok => .{ .grok = .{ .cwd = cwd } },
        .antigravity => .{ .antigravity = .{ .cwd = cwd } },
        .muse => .{ .muse = .{ .cwd = cwd } },
        .custom_acp => .{ .custom_acp = .{ .cwd = cwd } },
    };
    return harness.connect(allocator, provider_config);
}

/// Cursor takes effort and speed as model parameters. The desktop composer
/// sends them ready-made; every other sender (agents, phones, queued and
/// resumed turns) carries only the chat's variant and Fast setting.
fn cursorParamsAlloc(allocator: std.mem.Allocator, request: Request) !?[]u8 {
    if (request.provider != .cursor or request.cursor_model_params_json != null) return null;
    const Param = struct { id: []const u8, value: []const u8 };
    var params: [2]Param = undefined;
    var count: usize = 0;
    if (request.opencode_reasoning_variant) |value| {
        params[count] = .{ .id = "effort", .value = value };
        count += 1;
    }
    if (request.fast_mode == .on) {
        params[count] = .{ .id = "fast", .value = "true" };
        count += 1;
    }
    if (count == 0) return null;
    return try std.json.Stringify.valueAlloc(allocator, params[0..count], .{});
}

test "no supervised agent starts in a folder that git keeps its data in" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "repo/.git/hooks", "bare/objects", "bare/refs", "bare/main" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "bare/HEAD", "bare/main/.git" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    try tmp.dir.symLink(io, "repo/.git/hooks", "link", .{ .is_directory = true });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    for ([_]struct { []const u8, bool }{ .{ "repo/.git", true }, .{ "repo/.git/hooks", true }, .{ "bare", true }, .{ "link", true }, .{ "repo", false }, .{ "bare/main", false } }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const folder = try std.fs.path.join(arena, &.{ base, case[0] });
        const refused: anyerror!void = if (case[1]) error.WorksInGitFolder else {};
        try std.testing.expectEqual(refused, refuseGitsOwn(.supervised, folder, &.{}));
        try std.testing.expectEqual(refused, refuseGitsOwn(.supervised, base, &.{ base, folder }));
        try refuseGitsOwn(.full_access, folder, &.{folder});
        // Before anything is started.
        if (case[1]) try std.testing.expectError(error.WorksInGitFolder, run(std.testing.allocator, .{ .provider = .codex, .harness_kind = .local_cli, .project_path = folder, .prompt = "", .access_mode = .supervised }, .{}));
    }
}

test "Cursor turns without composer params still carry the chat's effort and speed" {
    const allocator = std.testing.allocator;
    var request: Request = .{ .provider = .cursor, .harness_kind = .local_cli, .project_path = "/tmp", .prompt = "hi", .model_ref = "grok-4.7-medium" };
    try std.testing.expect(try cursorParamsAlloc(allocator, request) == null);
    request.opencode_reasoning_variant = "high";
    request.fast_mode = .on;
    const json = (try cursorParamsAlloc(allocator, request)).?;
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        \\[{"id":"effort","value":"high"},{"id":"fast","value":"true"}]
    , json);
    request.cursor_model_params_json = "[]";
    try std.testing.expect(try cursorParamsAlloc(allocator, request) == null);
    request.cursor_model_params_json = null;
    request.provider = .opencode;
    try std.testing.expect(try cursorParamsAlloc(allocator, request) == null);
}

fn approvalPolicyForMode(mode: AccessMode) ?harness.ApprovalPolicy {
    return switch (mode) {
        .full_access => .never,
        .supervised => .on_request,
    };
}

fn serviceTierForMode(provider: harness.Provider, fast_mode: FastMode) ?harness.ServiceTier {
    if (provider != .codex and provider != .fx) return null;
    return switch (fast_mode) {
        .on => .fast,
        // Explicitly send `.standard` for Codex so `fast_mode = off` always
        // overrides any `service_tier = "fast"` in ~/.codex/config.toml or a
        // prior turn on the resumed thread.
        .off => if (provider == .codex) .standard else null,
    };
}

fn sandboxModeForMode(provider: harness.Provider, mode: AccessMode) ?harness.SandboxMode {
    if (provider != .codex and provider != .claude and provider != .muse and provider != .antigravity) return null;
    return switch (mode) {
        .full_access => .danger_full_access,
        .supervised => .workspace_write,
    };
}

test "serviceTierForMode explicitly overrides Codex service tier when fast mode is off" {
    try std.testing.expectEqual(@as(?harness.ServiceTier, .standard), serviceTierForMode(.codex, .off));
    try std.testing.expectEqual(@as(?harness.ServiceTier, .fast), serviceTierForMode(.codex, .on));
    try std.testing.expectEqual(@as(?harness.ServiceTier, null), serviceTierForMode(.fx, .off));
    try std.testing.expectEqual(@as(?harness.ServiceTier, .fast), serviceTierForMode(.fx, .on));
    try std.testing.expectEqual(@as(?harness.ServiceTier, null), serviceTierForMode(.claude, .off));
    try std.testing.expectEqual(@as(?harness.ServiceTier, null), serviceTierForMode(.claude, .on));
}
